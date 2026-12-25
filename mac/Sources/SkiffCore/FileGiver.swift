import CryptoKit
import Foundation

/// Shows another device the folders of this Mac and gives it files. The user's terminal could do the same, so nothing is off limits here but what macOS protects.
final class FileGiver {
  struct Item: Codable, Equatable {
    enum Kind: String, Codable { case folder, package, file, terminal, other, broken }
    var name: String, kind: Kind
    var path: String?, size: Int64?, at: Int64?, cloud: Bool?
  }

  struct Ask: Codable {
    var k: String
    var id: Int?, path: String?, from: Int64?, v: String?, all: Bool?
  }

  struct Answer: Codable {
    var k: String, id: Int
    var path: String?, up: String?, items: [Item]?, more: Bool?, why: String?
    var size: Int64?, v: String?, from: Int64?, hash: String?
  }

  static let page = 500, most = 100_000
  private let home: String, terminal: () -> String?, send: (_ data: Data, _ isBinary: Bool) -> Bool
  private let flow: Flow, lane = Flow.Lane()
  private let looking = DispatchQueue(label: "app.skiff.folders", qos: .userInitiated, attributes: .concurrent) // macOS may hold one up until the user answers its question
  private let giving = DispatchQueue(label: "app.skiff.giver", qos: .utility)
  private let lock = NSLock()
  // Only with the lock:
  private var looks = 0, wanted: Int?, isClosed = false, last: (path: String, all: Bool, names: [String])?

  init(home: URL, terminal: @escaping () -> String?, flow: Flow, send: @escaping (_ data: Data, _ isBinary: Bool) -> Bool) {
    (self.home, self.terminal, self.flow, self.send) = (home.path, terminal, flow, send)
  }

  func take(_ data: Data, isBinary: Bool) {
    if isBinary {
      if data.count == 8 { flow.got(Int64(truncatingIfNeeded: data.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }), on: lane) }
      return
    }
    guard let ask = try? JSONDecoder().decode(Ask.self, from: data), let id = ask.id else { return }
    switch ask.k {
    case "list": look(ask, id)
    case "get":
      lock.withLock { wanted = id }
      giving.async { [self] in
        do { try give(ask, id) } catch is CancellationError {} catch { say(Answer(k: "failed", id: id, why: error.plain("Your Mac couldn’t read it. Try again."))) }
      }
    case "stop": lock.withLock { if wanted == id { wanted = nil } }
    default: break
    }
  }

  func close() {
    lock.withLock { (isClosed, wanted) = (true, nil) }
    flow.end(lane)
  }

  private func say(_ answer: Answer) { if let data = try? JSONEncoder().encode(answer) { _ = send(data, false) } }

  // MARK: Folders

  private func look(_ ask: Ask, _ id: Int) {
    guard lock.withLock({ looks < 8 ? { looks += 1; return true }() : false }) else {
      return say(Answer(k: "failed", id: id, why: "Your Mac is still busy with other folders. Look at its screen: it may be asking you something."))
    }
    let done = DispatchSemaphore(value: 0)
    looking.async { [self] in
      var answer: Answer
      do { answer = try ask.path.map { try list($0, all: ask.all == true, from: Int(clamping: ask.from ?? 0)) } ?? places() } catch {
        answer = Answer(k: "failed", id: id, why: error.plain("Your Mac couldn’t open this folder."))
      }
      answer.id = id
      lock.withLock { looks -= 1 }
      done.signal()
      say(answer)
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
      if done.wait(timeout: .now()) == .timedOut { self?.say(Answer(k: "slow", id: id)) }
    }
  }

  private func places() -> Answer {
    var items = [Item(name: "Home", kind: .folder, path: home)]
    if let folder = terminal() { items.insert(Item(name: (folder as NSString).lastPathComponent, kind: .terminal, path: folder), at: 0) }
    for (name, path) in [("Desktop", "Desktop"), ("Documents", "Documents"), ("Downloads", "Downloads"), ("Pictures", "Pictures"), ("Movies", "Movies"), ("iCloud Drive", "Library/Mobile Documents/com~apple~CloudDocs")] {
      var info = stat()
      if stat("\(home)/\(path)", &info) == 0 { items.append(Item(name: name, kind: .folder, path: "\(home)/\(path)")) }
    }
    return Answer(k: "list", id: 0, items: items)
  }

  func list(_ asked: String, all: Bool, from: Int) throws -> Answer {
    let path = try Self.resolved(asked)
    let old = from > 0 ? lock.withLock { last } : nil
    let names: [String]
    if let old, old.path == path, old.all == all { names = old.names } else {
      names = try Self.names(in: path, all: all)
      lock.withLock { last = (path, all, names) }
    }
    var items: [Item] = [], bytes = 0, next = max(0, from)
    while next < names.count, items.count < Self.page {
      let item = Self.item(names[next], in: path)
      bytes += (try? JSONEncoder().encode(item).count) ?? 0
      if bytes > 150_000, !items.isEmpty { break } // a message holds 256 KB at most
      items.append(item)
      next += 1
    }
    return Answer(k: "list", id: 0, path: path, up: path == "/" ? nil : (path as NSString).deletingLastPathComponent, items: items, more: next < names.count, from: Int64(next))
  }

  /// Folders first, each group in Finder's order.
  private static func names(in path: String, all: Bool) throws -> [String] {
    guard let folder = opendir(path) else { throw problem(errno) }
    defer { closedir(folder) }
    var folders: [String] = [], files: [String] = []
    errno = 0
    while folders.count + files.count < most, let entry = readdir(folder) {
      let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) } }
      if name == "." || name == ".." || !all && name.hasPrefix(".") { continue }
      var isFolder = entry.pointee.d_type == DT_DIR
      if entry.pointee.d_type == DT_LNK || entry.pointee.d_type == DT_UNKNOWN {
        var info = stat()
        isFolder = stat(join(path, name), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
      }
      if isFolder { folders.append(name) } else { files.append(name) }
      errno = 0
    }
    if errno != 0, folders.isEmpty, files.isEmpty { throw problem(errno) }
    func sorted(_ names: [String]) -> [String] { names.count > 20_000 ? names.sorted() : names.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    return sorted(folders) + sorted(files)
  }

  private static func item(_ name: String, in folder: String) -> Item {
    let path = join(folder, name)
    var info = stat()
    guard stat(path, &info) == 0 else { return Item(name: name, kind: .broken) }
    if info.st_mode & S_IFMT == S_IFREG, isAlias(path) {
      guard let target = try? resolved(path), stat(target, &info) == 0 else { return Item(name: name, kind: .broken) }
    }
    let at = Int64(info.st_mtimespec.tv_sec), isInCloud = info.st_flags & UInt32(SF_DATALESS) != 0 ? true : nil
    switch info.st_mode & S_IFMT {
    case S_IFREG: return Item(name: name, kind: .file, size: info.st_size, at: at, cloud: isInCloud)
    case S_IFDIR:
      let isPackage = !(name as NSString).pathExtension.isEmpty && (try? URL(filePath: path).resourceValues(forKeys: [.isPackageKey]).isPackage) == true
      return Item(name: name, kind: isPackage ? .package : .folder, at: at)
    default: return Item(name: name, kind: .other)
    }
  }

  private static func join(_ folder: String, _ name: String) -> String { folder == "/" ? "/\(name)" : "\(folder)/\(name)" }

  /// Finder's own kind of link, which looks like a file to everything else.
  private static func isAlias(_ path: String) -> Bool {
    var info = [UInt8](repeating: 0, count: 32)
    return getxattr(path, "com.apple.FinderInfo", &info, 32, 0, 0) == 32 && info[8] & 0x80 != 0
  }

  private static func resolved(_ path: String) throws -> String {
    guard path.hasPrefix("/"), !path.utf8.contains(0), let real = realpath(path, nil) else { throw problem(path.hasPrefix("/") ? errno : ENOENT) }
    defer { free(real) }
    let plain = String(cString: real)
    guard isAlias(plain) else { return plain }
    guard let target = try? URL(resolvingAliasFileAt: URL(filePath: plain), options: [.withoutUI, .withoutMounting]) else { throw problem(ENOENT) }
    return target.path
  }

  private static func problem(_ code: Int32) -> Problem {
    switch code {
    case EPERM: Problem("macOS doesn’t let Skiff open this. On your Mac, allow it under System Settings > Privacy & Security > Files & Folders, or turn on Full Disk Access for Skiff there.")
    case EACCES: Problem("Your user on this Mac isn’t allowed to open this.")
    case ENOENT, ENOTDIR: Problem("It isn’t there any more. Go back and look again.")
    case ELOOP: Problem("This link leads nowhere.")
    case ETIMEDOUT, ENETDOWN, ENETUNREACH, ENOTCONN: Problem("Your Mac couldn’t get it from iCloud or the network. Check its internet connection, then try again.")
    default: Problem("Your Mac couldn’t open this (\(String(cString: strerror(code)))).")
    }
  }

  // MARK: Files

  private func check(_ id: Int) throws { if lock.withLock({ wanted != id }) { throw CancellationError() } }

  private func give(_ ask: Ask, _ id: Int) throws {
    try check(id)
    let path = try Self.resolved(ask.path ?? "")
    var file = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC) // or a pipe would block until someone writes to it
    guard file >= 0 else { throw Self.problem(errno) }
    defer { Darwin.close(file) }
    var info = stat()
    guard fstat(file, &info) == 0 else { throw Self.problem(errno) }
    guard info.st_mode & S_IFMT != S_IFDIR else { throw Problem("Skiff can’t send folders. On your Mac, right-click it, choose Compress, and get the file that this makes.") }
    guard info.st_mode & S_IFMT == S_IFREG else { throw Problem("This isn’t a file that can be sent.") }
    _ = fcntl(file, F_SETFL, 0)
    if info.st_flags & UInt32(SF_DATALESS) != 0 {
      say(Answer(k: "cloud", id: id))
      try download(path, id)
      guard fstat(file, &info) == 0 else { throw Self.problem(errno) }
    }
    let version = Self.version(info), size = info.st_size
    let isFrozen: Bool
    if let copy = Self.frozen(file) { Darwin.close(file); (file, isFrozen) = (copy, true) } else { isFrozen = false }
    let from = ask.v == version ? min(max(ask.from ?? 0, 0), size) : 0
    say(Answer(k: "file", id: id, size: size, v: version, from: from))

    var hash = SHA256(), at: Int64 = 0
    while at < size {
      try check(id)
      let count = at < from ? Int(min(from - at, 1_048_576)) : min(flow.piece, Int(clamping: size - at))
      var piece = Data(count: count)
      let got = piece.withUnsafeMutableBytes { pread(file, $0.baseAddress!, count, at) }
      if got < 0, errno == EINTR { continue }
      guard got >= 0 else { throw Self.problem(errno) }
      guard got > 0 else { throw Self.changed }
      piece.count = got
      hash.update(data: piece)
      if at >= from {
        while !flow.take(got, on: lane) { try check(id); usleep(3_000) }
        guard send(piece, true) else { throw CancellationError() }
      }
      at += Int64(got)
    }
    if !isFrozen { guard fstat(file, &info) == 0, Self.version(info) == version else { throw Self.changed } }
    try check(id)
    say(Answer(k: "end", id: id, hash: hash.finalize().map { String(format: "%02x", $0) }.joined()))
  }

  private static let changed = Problem("It changed while it was being sent. Try again.")

  private static func version(_ info: stat) -> String { "\(info.st_ino).\(info.st_size).\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)" }

  /// A copy that takes no time or space on APFS, so that a program can go on writing to the file.
  private static func frozen(_ file: Int32) -> Int32? {
    let copy = FileManager.default.temporaryDirectory.appending(path: "skiff-\(UUID().uuidString)").path
    guard fclonefileat(file, AT_FDCWD, copy, 0) == 0 else { return nil }
    defer { unlink(copy) }
    let opened = open(copy, O_RDONLY | O_CLOEXEC)
    return opened >= 0 ? opened : nil
  }

  /// The first read makes macOS download all of it and only returns after that, so it gets a thread that a cancelled transfer can leave behind.
  private func download(_ path: String, _ id: Int) throws {
    let done = DispatchSemaphore(value: 0)
    var failure: Int32 = 0
    Thread.detachNewThread {
      let file = open(path, O_RDONLY | O_CLOEXEC)
      var byte: UInt8 = 0
      if file < 0 || read(file, &byte, 1) < 0 { failure = errno }
      if file >= 0 { Darwin.close(file) }
      done.signal()
    }
    while done.wait(timeout: .now() + 0.2) == .timedOut { try check(id) }
    if failure != 0 { throw Self.problem(failure == EPERM || failure == EACCES || failure == ENOENT ? failure : ETIMEDOUT) }
  }
}
