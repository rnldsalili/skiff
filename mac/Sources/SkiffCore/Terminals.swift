import Foundation

/// The shells of this Mac, which outlive connections.
final class Terminals {
  static let most = 10

  private let queue = DispatchQueue(label: "app.skiff.terminals")
  private var all: [(number: Int, terminal: Terminal, state: Terminal.State)] = []
  private var next: Int, last = 0
  private var told: [Message.Shown]?, listener: (([Message.Shown]) -> Void)?
  /// With the terminal's number, and its folder if there are others. Called on a background queue, and only while nobody looks at that terminal.
  var onAlert: (_ alert: Alert, _ number: Int, _ folder: String?) -> Void = { _, _, _ in }

  /// Skiff starts at another number each time, or an old alert would open a terminal that has nothing to do with it.
  init(first: Int = 1) { next = first }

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
      for old in all where old.state.hasEnded && old.number != last { remove(old.number) }
      tell()
      return (chosen.number, chosen.terminal)
    }
  }

  /// Where the one used last is, or nil if there is none.
  var folder: String? { queue.sync { (all.first { $0.number == last } ?? all.last)?.state.path } }

  func close(_ number: Int) {
    queue.async { [self] in
      remove(number)
      tell()
    }
  }

  /// It may have started a new shell since it said that the old one ended.
  private func remove(_ number: Int) {
    all.first { $0.number == number }?.terminal.end()
    all.removeAll { $0.number == number }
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
    if state.hasEnded, all.count > 1 { remove(number) }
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
  // Only with the lock:
  private var turn = 0, shown: (number: Int, terminal: Terminal)?, isHeld = false, knowsNames = false, isClosed = false

  init(_ terminals: Terminals, isFull: @escaping () -> Bool, send: @escaping (_ data: Data, _ isBinary: Bool) -> Void) {
    (self.terminals, self.isFull, self.send) = (terminals, isFull, send)
  }

  /// Devices that only know one terminal can't read the Mac's words here. The others get their `request` back, to tell an old answer from a new one.
  /// False if there are too many terminals, and then the one from before is shown again.
  func open(_ wanted: Int?, cols: Int, rows: Int, isNamed: Bool, request: Int? = nil) -> Bool {
    if !isNamed, lock.withLock({ knowsNames }) { return true } // it came late, over another channel
    guard let next = terminals.show(wanted) else {
      if wanted != nil { _ = open(nil, cols: cols, rows: rows, isNamed: isNamed, request: request) }
      return false
    }
    lock.withLock {
      guard !isClosed else { return }
      if isNamed { knowsNames = true }
      isHeld = wanted ?? 0 != 0 && wanted != next.number
      let mine = turn(to: next)
      next.terminal.attach(cols: cols, rows: rows) { [weak self] isLive in
        guard isNamed, let words = try? JSONEncoder().encode(Message(t: "terminal", n: next.number, c: request, on: isLive)) else { return }
        self?.put(words, isBinary: false, mine)
      } send: { [weak self] in self?.put($0, isBinary: true, mine) }
    }
    return true
  }

  /// If the terminal it asked for is gone, a device sees another one, but typing only reaches that one once the device has said its number.
  func type(in number: Int) { lock.withLock { if shown?.number == number { isHeld = false } } }

  func write(_ data: Data) { lock.withLock { isHeld ? nil : shown?.terminal }?.write(data) }
  /// Whether what was typed so far went to that terminal.
  func confirm(_ number: Int, _ then: @escaping (Bool) -> Void) {
    guard let terminal = lock.withLock({ !isHeld && shown?.number == number ? shown?.terminal : nil }) else { return then(false) }
    terminal.confirm(then)
  }

  func resize(cols: Int, rows: Int) { lock.withLock { shown?.terminal }?.resize(cols: cols, rows: rows) }
  func leave() { lock.withLock { _ = turn(to: nil) } }

  func close(heard: Date?) {
    lock.withLock {
      _ = turn(to: nil, heard: heard)
      isClosed = true
    }
  }

  /// From here on the terminal shown before can't send any more, even if it is still waiting for room.
  private func turn(to next: (number: Int, terminal: Terminal)?, heard: Date? = nil) -> Int {
    turn += 1
    shown?.terminal.detach(heard: heard)
    shown = next
    return turn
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
