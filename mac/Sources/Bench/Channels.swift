import CryptoKit
import Foundation
import SkiffCore

typealias Check = @MainActor (_ name: String, _ seconds: Double, _ isDone: () -> Bool) async -> Void

/// Browses the host's folder and gets a file, as the phone does.
@MainActor func checkFiles(_ link: MacLink, hostFolder: URL, _ check: Check) async {
  let lock = NSLock(), bytes = Data((0..<20_000_000).map { _ in UInt8.random(in: 0...255) }), name = "Größe “10” \n👋.bin"
  var words: [[String: Any]] = [], got = Data(), total: UInt64 = 0
  var send: ((Data, Bool) -> Bool)?
  let answers = DispatchQueue(label: "answers")
  await check("may open the new channel", 5) { link.can.contains("browse") }
  send = link.open("browse") { data, isBinary in
    guard isBinary else { return lock.withLock { words.append((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]) } }
    let sum = lock.withLock { got += data; total += UInt64(data.count); return total }
    answers.async { _ = send?(withUnsafeBytes(of: sum.bigEndian) { Data($0) }, true) }
  }
  func ask(_ words: [String: Any]) -> Bool { send?(try! JSONSerialization.data(withJSONObject: words), false) == true }
  func answer(_ id: Int, _ kind: String) -> [String: Any]? { lock.withLock { words.first { $0["id"] as? Int == id && $0["k"] as? String == kind } } }

  let folder = hostFolder.appending(path: "Browse")
  try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  try? bytes.write(to: folder.appending(path: name))
  await check("asks for the places", 5) { ask(["k": "list", "id": 1]) }
  await check("which are the home folder and more", 5) { (answer(1, "list")?["items"] as? [[String: Any]])?.contains { $0["name"] as? String == "Home" } == true }
  _ = ask(["k": "list", "id": 2, "path": folder.path])
  await check("sees the file with the odd name", 5) { (answer(2, "list")?["items"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == [name] }
  _ = ask(["k": "get", "id": 3, "path": "\(folder.path)/\(name)"])
  await check("gets 20 MB", 40) { answer(3, "end") != nil }
  let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  await check("which arrive intact", 0) { lock.withLock { got } == bytes && answer(3, "end")?["hash"] as? String == hash }
}
