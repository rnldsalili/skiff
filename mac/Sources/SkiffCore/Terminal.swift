import Foundation

/// One login shell that outlives connections, so a dropped connection never kills running work.
final class Terminal {
  private let queue = DispatchQueue(label: "app.skiff.terminal")
  private let writing = DispatchQueue(label: "app.skiff.typing") // a shell that waits for us to read takes no input, so this must not hold up reading
  private var master: Int32 = -1, reader: DispatchSourceRead?
  private var recent = Data()
  private var send: ((Data) -> Void)?
  private var missed: (alert: Alert, at: Date)?
  private(set) lazy var watcher = Watcher(queue: queue)
  /// Called on the terminal's own queue, and only while nobody looks at the terminal.
  var onAlert: (Alert) -> Void = { _ in }

  init() {
    watcher.answer = { [weak self] in self?.write($0) }
    watcher.onAlert = { [weak self] alert in
      guard let self else { return }
      if send == nil { onAlert(alert) } else { missed = (alert, Date()) }
    }
  }

  /// `send` may block. That pauses the shell instead of filling memory when the link is slow.
  func attach(cols: Int, rows: Int, send: @escaping (Data) -> Void) {
    queue.async { [self] in
      if master < 0 { launch() }
      resizeNow(cols, rows)
      if !recent.isEmpty { send(recent) }
      (self.send, missed) = (send, nil)
    }
  }

  /// If the connection was lost, `heard` says when the other device last gave a sign of life. It can't have seen what came later.
  func detach(heard: Date? = nil) {
    queue.async { [self] in
      if send != nil, let heard, let missed, missed.at > heard { onAlert(missed.alert) }
      (send, missed) = (nil, nil)
    }
  }

  func resize(cols: Int, rows: Int) { queue.async { self.resizeNow(cols, rows) } }

  func write(_ data: Data) {
    writing.async { [self] in
      let shell = queue.sync { dup(master) } // ours, so it can't close and turn into another file while we write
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

  private func resizeNow(_ cols: Int, _ rows: Int) {
    var size = winsize(ws_row: UInt16(min(max(rows, 5), 500)), ws_col: UInt16(min(max(cols, 10), 500)), ws_xpixel: 0, ws_ypixel: 0)
    _ = ioctl(master, TIOCSWINSZ, &size)
  }

  private func launch() {
    let shell = getpwuid(getuid()).flatMap { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
    var environment = ProcessInfo.processInfo.environment
    environment["TERM"] = "xterm-256color"
    environment["LANG"] = environment["LANG"] ?? "en_US.UTF-8"
    // Everything is allocated before the fork: the child may only make async-signal-safe calls.
    let path = strdup(shell), home = strdup(NSHomeDirectory())
    let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("-" + (shell as NSString).lastPathComponent), nil]
    let variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0)=\($1)") } + [nil]
    let child = forkpty(&master, nil, nil, nil)
    if child == 0 {
      chdir(home)
      execve(path, arguments, variables)
      _exit(127)
    }
    (arguments + variables + [path, home]).forEach { free($0) }
    guard child > 0 else { master = -1; return }
    recent = Data()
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
      send?(Data("\r\n[Shell ended. Reopen the terminal to start a new one.]\r\n".utf8))
      return
    }
    let data = Data(buffer[0..<count])
    recent = (recent + data).suffix(65536)
    send?(data)
    watcher.read(data)
  }
}
