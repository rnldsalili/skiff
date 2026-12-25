import Foundation

/// One login shell that outlives connections, so a dropped connection never kills running work.
final class Terminal {
  struct State: Equatable {
    var path = NSHomeDirectory(), command: String?, needsUser = false, hasEnded = false
    var folder: String { path == NSHomeDirectory() ? "~" : (path as NSString).lastPathComponent }
  }

  private let queue = DispatchQueue(label: "app.skiff.terminal")
  private let writing = DispatchQueue(label: "app.skiff.typing") // a shell that waits for us to read takes no input, so this must not hold up reading
  private var master: Int32 = -1, shell: pid_t = 0, reader: DispatchSourceRead?, isClosed = false
  private static let launching = NSLock() // or a shell started at the same moment would inherit this one's terminal and keep it open
  private var recent = Data(), isAnswering = false
  private var send: ((Data) -> Void)?
  private var missed: (alert: Alert, at: Date)?
  private(set) lazy var watcher = Watcher(queue: queue)
  /// Called on the terminal's own queue, and only while nobody looks at the terminal.
  var onAlert: (Alert) -> Void = { _ in }
  /// Called on the terminal's own queue.
  var onState: (State) -> Void = { _ in }
  private(set) var state = State() { didSet { if state != oldValue { onState(state) } } }

  init(in path: String? = nil) {
    if let path { state.path = path }
    // Any output can ask, and answers that nobody reads would pile up.
    watcher.answer = { [weak self] in
      guard let self, !isAnswering else { return }
      isAnswering = true
      write($0) { [weak self] in self?.queue.async { [weak self] in self?.isAnswering = false } }
    }
    watcher.onAlert = { [weak self] alert in
      guard let self else { return }
      if send == nil { tell(alert) } else { missed = (alert, Date()) }
    }
    watcher.onLook = { [weak self] path, command in
      guard let self else { return }
      state = State(path: path ?? state.path, command: command, needsUser: state.needsUser)
    }
  }

  private func tell(_ alert: Alert) {
    state.needsUser = true
    onAlert(alert)
  }

  /// `send` may block. That pauses the shell instead of filling memory when the link is slow. `around` is called before and after the old output.
  func attach(cols: Int, rows: Int, around: @escaping (_ isLive: Bool) -> Void = { _ in }, send: @escaping (Data) -> Void) {
    queue.async { [self] in
      guard !isClosed else { return }
      if master < 0 { launch() }
      resizeNow(cols, rows)
      around(false)
      if !recent.isEmpty { send(recent) }
      if watcher.marksPaste { send(Data("\u{1b}[?2004h".utf8)) } // the program may have said so before the oldest output that is left
      around(true)
      (self.send, missed) = (send, nil)
      state.needsUser = false
    }
  }

  /// If the connection was lost, `heard` says when the other device last gave a sign of life. It can't have seen what came later.
  func detach(heard: Date? = nil) {
    queue.async { [self] in
      if send != nil, let heard, let missed, missed.at > heard { tell(missed.alert) }
      (send, missed) = (nil, nil)
    }
  }

  /// Ends what runs in it, like closing a window of the Mac's own Terminal.
  func end() {
    queue.async { [self] in
      (isClosed, send) = (true, nil)
      guard master >= 0 else { return }
      let front = tcgetpgrp(master)
      if front > 0, front != shell { kill(-front, SIGHUP) }
      kill(shell, SIGHUP)
      reader?.cancel(); reader = nil; master = -1
      watcher.stop()
      DispatchQueue.global().async { [shell] in waitpid(shell, nil, 0) }
    }
  }

  func resize(cols: Int, rows: Int) { queue.async { self.resizeNow(cols, rows) } }

  func write(_ data: Data, then: @escaping () -> Void = {}) {
    writing.async { [self] in
      defer { then() }
      let shell = queue.sync { fcntl(master, F_DUPFD_CLOEXEC, 0) } // ours, so it can't close and turn into another file while we write
      guard shell >= 0 else { return }
      defer { close(shell) }
      data.withUnsafeBytes { bytes in
        var at = 0
        while at < bytes.count {
          let count = Darwin.write(shell, bytes.baseAddress! + at, bytes.count - at)
          if count > 0 { at += count } else if errno != EINTR { return }
        }
      }
    }
  }

  /// Whether what was written so far reached a shell that still runs.
  func confirm(_ then: @escaping (Bool) -> Void) {
    writing.async { [self] in then(queue.sync { master >= 0 && !isClosed }) }
  }

  private func resizeNow(_ cols: Int, _ rows: Int) {
    var size = winsize(ws_row: UInt16(min(max(rows, 5), 500)), ws_col: UInt16(min(max(cols, 10), 500)), ws_xpixel: 0, ws_ypixel: 0)
    _ = ioctl(master, TIOCSWINSZ, &size)
  }

  private func launch() {
    let program = getpwuid(getuid()).flatMap { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
    var environment = ProcessInfo.processInfo.environment
    environment["TERM"] = "xterm-256color"
    environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
    // Everything is allocated before the fork: the child may only make async-signal-safe calls.
    let path = strdup(program), folder = strdup(state.path), home = strdup(NSHomeDirectory())
    let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("-" + (program as NSString).lastPathComponent), nil]
    let variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0)=\($1)") } + [nil]
    Self.launching.lock()
    let child = forkpty(&master, nil, nil, nil)
    if child == 0 {
      if chdir(folder) != 0 { chdir(home) }
      execve(path, arguments, variables)
      _exit(127)
    }
    if child > 0 { _ = fcntl(master, F_SETFD, FD_CLOEXEC) }
    Self.launching.unlock()
    (arguments + variables + [path, folder, home]).forEach { free($0) }
    guard child > 0 else { master = -1; return }
    recent = Data()
    shell = child
    state.hasEnded = false
    let reader = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
    reader.setEventHandler { [weak self] in self?.read(child) }
    reader.setCancelHandler { [master] in close(master) }
    reader.resume()
    self.reader = reader
    watcher.start(shell: child, terminal: master)
  }

  private func read(_ child: pid_t) {
    var buffer = [UInt8](repeating: 0, count: 16384), waiting = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
    var count = Darwin.read(master, &buffer, buffer.count)
    // macOS hands out 1 KB at a time, and each message costs the other device a script call.
    while count > 0, count < buffer.count, poll(&waiting, 1, 0) == 1 {
      let more = buffer.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress! + count, $0.count - count) }
      if more <= 0 { break }
      count += more
    }
    guard count > 0 else {
      reader?.cancel(); reader = nil; master = -1
      watcher.stop()
      var status: Int32 = 0
      waitpid(child, &status, 0)
      state = State(path: state.path, hasEnded: true)
      send?(Data("\r\n[Shell ended. Reopen the terminal to start a new one.]\r\n".utf8))
      return
    }
    let data = Data(buffer[0..<count])
    recent = (recent + data).suffix(65536)
    send?(data)
    watcher.read(data)
  }
}
