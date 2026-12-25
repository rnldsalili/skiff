import Foundation

struct Alert: Equatable { let title: String, text: String }

/// Notices when a program in the terminal needs the user, and when a long command ends. Use it on the terminal's queue.
final class Watcher {
  var patience = 10.0, pause = 1.0
  var onAlert: (Alert) -> Void = { _ in }
  var answer: (Data) -> Void = { _ in }
  /// The shell's folder and what it runs, soon after each output and once more when it has been quiet.
  var onLook: (_ path: String?, _ command: String?) -> Void = { _, _ in }

  private enum Place { case text, escape, mode, report, ending }
  private struct Command { let name: String, began: Date; var leader: pid_t = 0, status: Int?, hasReported = false }

  /// Whether the program told the terminal to mark pasted text, so that line breaks in it don't count as Return.
  private(set) var marksPaste = false

  private let queue: DispatchQueue
  private var place = Place.text, report: [UInt8] = []
  private var records: [String: String] = [:], waiting: (id: String, alert: Alert, number: Int)?, waits = 0, lastAlert = Date.distantPast
  private var command: Command?
  private let exits = kqueue(), exitSource: DispatchSourceRead
  private var shell: pid_t = 0, terminal: Int32 = -1, isLooking = false, hasNews = false, looks = 0

  init(queue: DispatchQueue) {
    self.queue = queue
    exitSource = DispatchSource.makeReadSource(fileDescriptor: exits, queue: queue)
    exitSource.setEventHandler { [weak self] in self?.commandExited() }
    exitSource.setCancelHandler { [exits] in close(exits) }
    exitSource.resume()
  }

  deinit { exitSource.cancel() }

  func start(shell: pid_t, terminal: Int32) { (self.shell, self.terminal) = (shell, terminal) }
  func stop() { (shell, terminal, command, waiting, records, place, marksPaste) = (0, -1, nil, nil, [:], .text, false) }

  func read(_ data: Data) {
    data.withUnsafeBytes { bytes in
      var at = 0
      while at < bytes.count {
        let byte = bytes[at]
        switch place {
        case .text:
          guard let escape = memchr(bytes.baseAddress! + at, 0x1b, bytes.count - at) else { return }
          at = UnsafeRawPointer(escape) - bytes.baseAddress!
          place = .escape
        case .escape:
          if byte == UInt8(ascii: "]") { (place, report) = (.report, []) } else if byte == UInt8(ascii: "[") { (place, report) = (.mode, []) }
          else if byte != 0x1b { place = .text }
          if byte == UInt8(ascii: "c") { marksPaste = false }
        case .mode:
          if byte == 0x1b { place = .escape } else if (0x40...0x7e).contains(byte) || report.count >= 64 { place = .text; modeChanged(byte) } else { report.append(byte) }
        case .report:
          if byte == 0x07 { finishReport() } else if byte == 0x1b { place = .ending }
          else if byte == 0x18 || byte == 0x1a || report.count >= 4096 { place = .text } else { report.append(byte) }
        case .ending:
          if byte == UInt8(ascii: "\\") { finishReport() } else { place = .escape; continue }
        }
        at += 1
      }
    }
    lookSoon()
  }

  private func modeChanged(_ last: UInt8) {
    guard last == UInt8(ascii: "h") || last == UInt8(ascii: "l"), report.first == UInt8(ascii: "?") else { return }
    if report.dropFirst().split(separator: UInt8(ascii: ";")).contains(where: { $0.elementsEqual("2004".utf8) }) { marksPaste = last == UInt8(ascii: "h") }
  }

  private func finishReport() {
    place = .text
    let parts = String(decoding: report, as: UTF8.self).split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 2 else { return }
    switch parts[0] {
    case "7501":
      if parts[1].trimmingCharacters(in: .whitespaces) == "?" { answer(Data("\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1b}\\".utf8)) } else { changed(parts[1]) }
    case "9" where parts[1].prefixMatch(of: #/[0-9]+(;|$)/#) == nil: notified(parts[1]) // those with a number show progress
    case "777":
      let words = parts[1].split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
      if words.count == 3, words[0] == "notify" { notified(words[2].isEmpty ? words[1] : "\(words[1]): \(words[2])") }
    default: break
    }
  }

  /// The Program Status Protocol: https://www.superlogical.com/rex/docs/build/program-status
  private func changed(_ text: String) {
    var pairs: [String: String] = [:]
    for pair in text.split(separator: ":") {
      guard let equals = pair.firstIndex(of: "=") else { continue }
      pairs[pair[..<equals].trimmingCharacters(in: .whitespaces)] = pair[pair.index(after: equals)...].trimmingCharacters(in: .whitespaces)
    }
    let id = pairs["id"] ?? ""
    guard let state = pairs["state"], ["idle", "working", "done", "blocked", "error", "clear"].contains(state), let message = Self.decoded(pairs["msg"] ?? "") else { return }
    let record = [state, pairs["kind"] ?? "", message].joined(separator: "\n")
    guard record != records[id] else { return }
    if waiting?.id == id || state == "clear" { waiting = nil }
    if state == "clear" { return records = id.isEmpty ? [:] : records.filter { $0.key != id && !$0.key.hasPrefix(id + "/") } }
    if records.count >= 256 { records = [:] }
    records[id] = record
    let app = pairs["app"].map(Self.name) ?? command?.name ?? "A program"
    switch state {
    case "working": command?.hasReported = false
    case "blocked":
      let titles = ["permission": "\(app) needs your permission", "question": "\(app) has a question", "auth": "\(app) needs you to sign in"]
      raise(titles[pairs["kind"] ?? ""] ?? "\(app) is waiting for you", message, id)
    case "done" where id.isEmpty: report("\(app) is done", message)
    case "error" where id.isEmpty: report("\(app) ran into a problem", message)
    default: break // a program is idle after the user stopped it, and its tasks end while it goes on
    }
  }

  private func report(_ title: String, _ text: String) {
    command?.hasReported = true
    raise(title, text, "")
  }

  private func notified(_ text: String) {
    if records.isEmpty, !text.isEmpty { raise(command?.name ?? "Terminal", text, "") }
  }

  /// Waits a moment, because a program may go on by itself, and never sends more than one in ten seconds.
  private func raise(_ title: String, _ text: String, _ id: String) {
    let alert = Alert(title: Self.shown(title, 100), text: Self.shown(text, 600))
    if let waiting { return self.waiting = (id, alert, waiting.number) }
    waits += 1
    waiting = (id, alert, waits)
    queue.asyncAfter(deadline: .now() + max(pause, lastAlert.timeIntervalSinceNow + 10)) { [weak self, waits] in
      guard let self, let waiting, waiting.number == waits else { return }
      (self.waiting, lastAlert) = (nil, Date())
      onAlert(waiting.alert)
    }
  }

  private func lookSoon() {
    guard !isLooking else { return hasNews = true }
    isLooking = true
    queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      guard let self else { return }
      isLooking = false
      look()
      if hasNews { hasNews = false; lookSoon() } else { lookLater() }
    }
  }

  /// A silent command may start well after the last output, because the shell runs its own hooks first.
  private func lookLater() {
    looks += 1
    queue.asyncAfter(deadline: .now() + 2) { [weak self, looks] in if let self, looks == self.looks, !isLooking { look() } }
  }

  /// A shell hands the terminal to the command it runs and takes it back at the end.
  private func look() {
    let front = terminal < 0 ? -1 : tcgetpgrp(terminal)
    guard front > 0 else { return }
    defer { onLook(Self.path(of: shell), command?.name) }
    if front != shell {
      var now = command ?? Command(name: Self.name(of: front), began: Date())
      if now.leader != front {
        now.leader = front
        var event = kevent(ident: UInt(front), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: NOTE_EXIT | UInt32(NOTE_EXITSTATUS), data: 0, udata: nil)
        kevent(exits, &event, 1, nil, 0, nil)
      }
      now.status = nil // the rest of a pipeline still runs, so how its first program ended says nothing
      command = now
    } else if let ended = command {
      (command, records) = (nil, [:])
      let seconds = Date().timeIntervalSince(ended.began)
      guard seconds >= patience, !ended.hasReported else { return }
      let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
      let time = Duration.seconds(seconds.rounded()).formatted(.units(allowed: units, width: .wide).locale(Locale(identifier: "en_US")))
      raise("\(ended.name) \(ended.status ?? 0 == 0 ? "finished" : "failed")", "After \(time)", "")
    }
  }

  private func commandExited() {
    var event = kevent(), now = timespec()
    while kevent(exits, nil, 0, &event, 1, &now) == 1 { if event.ident == UInt(command?.leader ?? 0) { command?.status = event.data } }
    lookSoon()
  }

  private static func name(_ app: String) -> String { ["claude-code": "Claude", "claude": "Claude", "codex": "Codex"][app] ?? app }

  private static func path(of process: pid_t) -> String? {
    var info = proc_vnodepathinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(process, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
    return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }

  static func name(of process: pid_t) -> String {
    var query = [CTL_KERN, KERN_PROCARGS2, process], size = 0
    guard sysctl(&query, 3, nil, &size, nil, 0) == 0, size > 4 else { return "The command" }
    var bytes = [UInt8](repeating: 0, count: size)
    guard sysctl(&query, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return "The command" }
    let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
    let rest = bytes[4..<size].drop { $0 != 0 }.drop { $0 == 0 } // the path comes first
    return name(from: rest.split(separator: 0, maxSplits: count, omittingEmptySubsequences: false).prefix(count).map { String(decoding: $0, as: UTF8.self) })
  }

  /// At most two plain words, because options and addresses can hold passwords.
  static func name(from arguments: [String]) -> String {
    func last(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "" }
    var words = arguments.first.map { $0.split(separator: " ").map(String.init) + arguments.dropFirst() } ?? []
    if words.count > 1, words[1].contains("/"), !words[1].contains("://"), last(words[0]).wholeMatch(of: #/-?(node|bun|deno|ruby|perl|bash|zsh|sh|[Pp]ython[0-9.]*)/#) != nil { words.removeFirst() }
    guard let program = words.first.map(last), !program.isEmpty else { return "The command" }
    if words.count > 1, words[1].wholeMatch(of: #/[a-z][a-z0-9:_-]{0,20}/#) != nil { return "\(name(program)) \(words[1])" }
    return name(program)
  }

  /// nil if the protocol says to drop the whole report.
  private static func decoded(_ text: String) -> String? {
    let bare = text.replacingOccurrences(of: "=", with: "")
    guard text.utf8.count <= 2732, let data = Data(base64Encoded: bare + String(repeating: "=", count: (4 - bare.count % 4) % 4)), let decoded = String(data: data, encoding: .utf8),
      !decoded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
    return decoded
  }

  /// Without characters that nobody sees or that turn the text around, because any program can write here.
  private static func shown(_ text: String, _ most: Int) -> String {
    var bytes = 0
    return String(String.UnicodeScalarView(text.unicodeScalars.filter { ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
      .prefix { bytes += $0.utf8.count; return bytes <= most }))
  }
}
