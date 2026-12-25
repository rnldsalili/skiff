import Foundation

/// The shells of this Mac, which outlive connections.
final class Terminals {
  static let most = 10

  private let queue = DispatchQueue(label: "app.skiff.terminals")
  private var all: [(number: Int, terminal: Terminal, state: Terminal.State)] = []
  private var next = 1, last = 0
  private var told: [Message.Shown]?, listener: (([Message.Shown]) -> Void)?
  /// With the terminal's number, and its folder if there are others. Called on a background queue, and only while nobody looks at that terminal.
  var onAlert: (_ alert: Alert, _ number: Int, _ folder: String?) -> Void = { _, _, _ in }

  /// `listener` hears about every change, on a background queue.
  func listen(_ listener: (([Message.Shown]) -> Void)?) {
    queue.async { [self] in
      (self.listener, told) = (listener, nil)
      tell()
    }
  }

  /// 0 opens another one in the same folder. If that number is gone, or nil, it's the one that was used last. Returns nil if there are too many.
  func show(_ number: Int?) -> (number: Int, terminal: Terminal)? {
    queue.sync {
      let usual = all.first { $0.number == last } ?? all.last
      guard let chosen = number == 0 ? add(in: usual?.state.path) : all.first(where: { $0.number == number }) ?? usual ?? add(in: nil) else { return nil }
      last = chosen.number
      all.removeAll { $0.state.hasEnded && $0.number != last }
      tell()
      return (chosen.number, chosen.terminal)
    }
  }

  func close(_ number: Int) {
    queue.async { [self] in
      all.first { $0.number == number }?.terminal.end()
      all.removeAll { $0.number == number }
      tell()
    }
  }

  private func add(in path: String?) -> (number: Int, terminal: Terminal, state: Terminal.State)? {
    guard all.count < Self.most else { return nil }
    let number = next, terminal = Terminal(in: path)
    next += 1
    terminal.onAlert = { [weak self] alert in
      self?.queue.async { [weak self] in
        guard let self, let state = all.first(where: { $0.number == number })?.state else { return }
        onAlert(alert, number, all.count > 1 ? state.folder : nil)
      }
    }
    terminal.onState = { [weak self] state in self?.queue.async { [weak self] in self?.changed(number, state) } }
    all.append((number, terminal, terminal.state))
    return all.last
  }

  private func changed(_ number: Int, _ state: Terminal.State) {
    guard let index = all.firstIndex(where: { $0.number == number }) else { return }
    all[index].state = state
    if state.hasEnded, all.count > 1 { all.remove(at: index) }
    tell()
  }

  private func tell() {
    let list = all.map { Message.Shown(n: $0.number, s: $0.state.folder, w: 0, h: 0, b: $0.state.command, on: $0.state.needsUser) }
    guard list != told else { return }
    told = list
    listener?(list)
  }
}

/// What one connected device sees and types. The Mac's words and the terminal's output share a channel, so that neither can overtake the other.
final class TerminalLine {
  private let terminals: Terminals, isFull: () -> Bool, send: (_ data: Data, _ isBinary: Bool) -> Void
  private let lock = NSLock()
  private var turn = 0, terminal: Terminal?, isClosed = false // only with the lock

  init(_ terminals: Terminals, isFull: @escaping () -> Bool, send: @escaping (_ data: Data, _ isBinary: Bool) -> Void) {
    (self.terminals, self.isFull, self.send) = (terminals, isFull, send)
  }

  /// Devices that only know one terminal can't read the Mac's words here. False if there are too many terminals, and then the one from before is shown again.
  func open(_ number: Int?, cols: Int, rows: Int, isNamed: Bool) -> Bool {
    guard let (number, next) = terminals.show(number) else {
      if number != nil { _ = open(nil, cols: cols, rows: rows, isNamed: isNamed) }
      return false
    }
    guard let mine = turn(to: next) else { return true }
    next.attach(cols: cols, rows: rows) { [weak self] isLive in
      guard isNamed, let words = try? JSONEncoder().encode(Message(t: "terminal", n: number, on: isLive)) else { return }
      self?.put(words, isBinary: false, mine)
    } send: { [weak self] in self?.put($0, isBinary: true, mine) }
    return true
  }

  func write(_ data: Data) { lock.withLock { terminal }?.write(data) }
  func resize(cols: Int, rows: Int) { lock.withLock { terminal }?.resize(cols: cols, rows: rows) }
  func leave() { _ = turn(to: nil) }

  func close(heard: Date?) {
    _ = turn(to: nil, heard: heard)
    lock.withLock { isClosed = true }
  }

  /// From here on the terminal shown before can't send any more, even if it is still waiting for room.
  private func turn(to next: Terminal?, heard: Date? = nil) -> Int? {
    let before: Terminal?, mine: Int
    lock.lock()
    if isClosed { lock.unlock(); return nil }
    turn += 1
    (before, terminal, mine) = (terminal, next, turn)
    lock.unlock()
    before?.detach(heard: heard)
    return mine
  }

  private func put(_ data: Data, isBinary: Bool, _ mine: Int) {
    for start in stride(from: 0, to: data.count, by: 16384) {
      while lock.withLock({ turn == mine }), isFull() { usleep(2_000) }
      let isMine = lock.withLock {
        if turn == mine { send(Data(data.dropFirst(start).prefix(16384)), isBinary) }
        return turn == mine
      }
      if !isMine { return }
    }
  }
}
