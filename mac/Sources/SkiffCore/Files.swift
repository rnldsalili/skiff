import Foundation
import CoreServices

/// What both ends say about a file. Its bytes travel between `file` and `end`.
private struct Note: Codable {
  var k: String
  var name: String?, size: Int64?, why: String?
}

/// Saves files from the other device, one at a time. Until a file is complete it has a hidden, temporary name.
final class FileReceiver {
  var reply: (Data) -> Void = { _ in }
  private let folder: URL
  private let queue = DispatchQueue(label: "app.skiff.files")
  private var part: (handle: FileHandle, url: URL, name: String, size: Int64, got: Int64)?

  private static let locked = Problem("Your Mac didn’t let Skiff save to its Downloads folder. On your Mac, allow it under System Settings > Privacy & Security > Files & Folders.")

  init(folder: URL) { self.folder = folder }

  func take(_ data: Data, isBinary: Bool) {
    queue.async { [self] in
      do {
        if isBinary { return try add(data) }
        guard let note = try? JSONDecoder().decode(Note.self, from: data) else { return }
        switch note.k {
        case "file": try open(name: note.name ?? "", size: note.size ?? -1)
        case "end": try finish()
        case "cancel": discard()
        default: break
        }
      } catch {
        discard()
        say(Note(k: "failed", why: error.plain("Your Mac couldn’t save it. Try again.")))
      }
    }
  }

  /// The connection ended.
  func drop() { queue.async { self.discard() } }

  private func say(_ note: Note) { if let data = try? JSONEncoder().encode(note) { reply(data) } }

  private func open(name: String, size: Int64) throws {
    discard()
    guard size >= 0 else { throw Problem("Something is wrong with this file. Try again.") }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < size {
      throw Problem("There isn’t enough free space on your Mac.")
    }
    let url = folder.appending(path: ".\(UUID().uuidString).skiffpart")
    guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Self.locked }
    part = (try FileHandle(forWritingTo: url), url, Self.safe(name), size, 0)
  }

  private func add(_ data: Data) throws {
    guard let part else { return } // what was still on its way after a failure
    guard part.got + Int64(data.count) <= part.size else { throw Problem("The file changed while it was being sent. Try again.") }
    try part.handle.write(contentsOf: data)
    self.part!.got += Int64(data.count)
  }

  private func finish() throws {
    guard let done = part else { return }
    guard done.got == done.size else { throw Problem("Only a part of the file arrived. Try again.") }
    try done.handle.close()
    var url = done.url, values = URLResourceValues()
    values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Skiff", kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
    try? url.setResourceValues(values)
    let name = done.name as NSString
    for number in 1..<10_000 {
      let ending = name.pathExtension.isEmpty ? "" : ".\(name.pathExtension)"
      let free = number == 1 ? done.name : "\(name.deletingPathExtension) \(number)\(ending)"
      if renamex_np(done.url.path, folder.appending(path: free).path, UInt32(RENAME_EXCL)) == 0 {
        part = nil
        return say(Note(k: "saved", name: free))
      }
      if errno != EEXIST { break }
    }
    throw Self.locked
  }

  private func discard() {
    guard let part else { return }
    try? part.handle.close()
    try? FileManager.default.removeItem(at: part.url)
    self.part = nil
  }

  /// A plain name that stays in the folder, shows up in Finder, and leaves room for a number.
  static func safe(_ name: String) -> String {
    let last = name.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? ""
    let clean = String(String.UnicodeScalarView(last.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })).replacingOccurrences(of: ":", with: "-")
    var plain = String(clean.trimmingCharacters(in: .whitespaces).drop { $0 == "." })
    let ending = (plain as NSString).pathExtension
    while plain.utf8.count > 200 {
      let stem = (plain as NSString).deletingPathExtension
      plain = stem.count > 1 && !ending.isEmpty && ending.utf8.count < 20 ? "\(stem.dropLast()).\(ending)" : String(plain.dropLast())
    }
    return plain.isEmpty ? "File" : plain
  }
}

/// Sends files to the other device, one after the other.
public final class FileSender {
  private let queue = DispatchQueue(label: "app.skiff.sender")
  private let push: (Data, _ isBinary: Bool) -> Bool, waiting: () -> UInt64
  private let answered = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var answer: Note?, isStopped = false

  init(push: @escaping (Data, _ isBinary: Bool) -> Bool, waiting: @escaping () -> UInt64) { (self.push, self.waiting) = (push, waiting) }

  /// Reports on the main thread: how far a file is, then a sentence about how it went.
  func send(_ files: [URL], onProgress: @escaping (_ name: String, _ share: Double) -> Void, onDone: @escaping (String) -> Void) {
    for file in files {
      queue.async { [self] in
        let name = file.lastPathComponent
        let result: String
        do {
          let saved = try send(file) { share in DispatchQueue.main.async { onProgress(name, share) } }
          result = "“\(saved)” is in the other Mac’s Downloads folder."
        } catch { result = "“\(name)” wasn’t sent. \(error.plain("Skiff couldn’t open it."))" }
        DispatchQueue.main.async { onDone(result) }
      }
    }
  }

  func received(_ data: Data) {
    guard let note = try? JSONDecoder().decode(Note.self, from: data) else { return }
    lock.withLock { answer = note }
    answered.signal()
  }

  func stop() { lock.withLock { isStopped = true }; answered.signal() }

  private static let lost = Problem("The connection was lost. Try again once you’re connected.")

  private func say(_ note: Note) throws {
    guard let data = try? JSONEncoder().encode(note), push(data, false) else { throw Self.lost }
  }

  /// Throws if the other device gave up on the file.
  private func check() throws {
    let (note, isStopped) = lock.withLock { (answer, self.isStopped) }
    if isStopped { throw Self.lost }
    if let note, note.k == "failed" { throw Problem(note.why ?? "") }
  }

  private func send(_ file: URL, onProgress: (Double) -> Void) throws -> String {
    lock.withLock { answer = nil }
    while answered.wait(timeout: .now()) == .success {}
    try check()
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true, let size = values.fileSize else { throw Problem("Skiff can’t send folders. Right-click the folder, choose Compress, and send the file that this makes.") }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    try say(Note(k: "file", name: file.lastPathComponent, size: Int64(size)))
    var sent = 0, percent = -1
    while true {
      let piece: Data
      do { piece = try handle.read(upToCount: 16_384) ?? Data() } catch { try say(Note(k: "cancel")); throw error }
      if piece.isEmpty { break }
      while waiting() > 262_144 - 16_384 { try check(); usleep(5_000) }
      try check()
      guard push(piece, true) else { throw Self.lost }
      sent += piece.count
      let now = size > 0 ? min(100, sent * 100 / size) : 100
      if now != percent { percent = now; onProgress(Double(now) / 100) }
    }
    try say(Note(k: "end"))
    guard answered.wait(timeout: .now() + 120) == .success else { throw Problem("The other Mac didn’t say that it arrived. Look in its Downloads folder.") }
    try check()
    return lock.withLock { answer?.name } ?? file.lastPathComponent
  }
}
