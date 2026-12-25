import CryptoKit
import Foundation
import Network
import SkiffCore

typealias Check = @MainActor (_ name: String, _ seconds: Double, _ isDone: () -> Bool) async -> Void

/// Browses the host's folder and gets a file, as the phone does.
@MainActor func checkFiles(_ link: MacLink, hostFolder: URL, _ check: Check) async {
  let lock = NSLock(), bytes = Data((0..<20_000_000).map { _ in UInt8.random(in: 0...255) }), name = "Größe “10” \n👋.bin"
  var words: [[String: Any]] = [], got = Data(), total: UInt64 = 0
  var send: ((Data, Bool) -> Bool)?
  let answers = DispatchQueue(label: "answers")
  await check("may open the new channels", 5) { link.can.contains("browse") && link.can.contains("web") }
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

/// Listens on a port of its own and carries what arrives there to a port of the host, as the phone does.
final class Far {
  private final class Line { let socket: NWConnection; var credit = 262_144, waiting: [Data] = [], hasEnded = false; init(_ socket: NWConnection) { self.socket = socket } }
  private let queue = DispatchQueue(label: "far"), target: UInt16, listener: NWListener
  private var lines: [UInt32: Line] = [:], next: UInt32 = 1, total: UInt64 = 0, send: ((Data, Bool) -> Bool)?
  private(set) var ports: [Int] = []
  var port: UInt16 { listener.port?.rawValue ?? 0 }

  init(_ link: MacLink, to target: UInt16, on port: NWEndpoint.Port = .any) {
    self.target = target
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
    listener = try! NWListener(using: parameters)
    listener.newConnectionHandler = { [unowned self] in accept($0) }
    send = link.open("web") { [weak self] data, isBinary in self?.queue.async { self?.take(data, isBinary) } }
    listener.start(queue: queue)
  }

  func askForPorts() -> Bool { send?(Data("{\"k\":\"ports\"}".utf8), false) == true }
  private func tell(_ kind: UInt8, _ number: UInt32, _ rest: Data = Data()) { _ = send?(Data([kind]) + big(number) + rest, true) }
  private func big<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

  private func accept(_ socket: NWConnection) {
    let number = next, line = Line(socket)
    next += 1
    lines[number] = line
    tell(1, number, big(target))
    socket.start(queue: queue)
    read(number, line)
  }

  private func read(_ number: UInt32, _ line: Line) {
    line.socket.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isLast, error in
      guard let self, lines[number] === line else { return }
      if let data { line.credit -= data.count; tell(2, number, data) }
      if isLast { line.hasEnded = true; return tell(3, number) }
      if error != nil { lines[number] = nil; return tell(4, number) }
      if line.credit >= 16_384 { read(number, line) } else { line.hasEnded = false; queue.asyncAfter(deadline: .now() + 0.01) { self.resume(number, line) } }
    }
  }

  private func resume(_ number: UInt32, _ line: Line) {
    guard lines[number] === line else { return }
    if line.credit >= 16_384 { read(number, line) } else { queue.asyncAfter(deadline: .now() + 0.01) { [weak self] in self?.resume(number, line) } }
  }

  private func take(_ data: Data, _ isBinary: Bool) {
    guard isBinary else { return ports = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["ports"].flatMap { ($0 as? [[String: Any]])?.compactMap { $0["port"] as? Int } } ?? [] }
    let kind = data[0], number = data[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, rest = Data(data.dropFirst(5))
    if kind == 2 { total += UInt64(rest.count); tell(6, 0, big(total)) }
    guard let line = lines[number] else { return }
    switch kind {
    case 2: line.socket.send(content: rest, completion: .contentProcessed { [weak self] _ in self?.tell(5, number, self!.big(UInt32(rest.count))) })
    case 3: line.socket.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    case 4: lines[number] = nil; line.socket.forceCancel()
    case 5: line.credit += rest.reduce(0) { $0 << 8 | Int($1) }
    default: break
    }
  }
}

@MainActor func checkWeb(_ link: MacLink, _ check: Check) async {
  let site = Process(), port = UInt16.random(in: 20_000...50_000), page = String(repeating: "0123456789abcdef", count: 500_000)
  site.executableURL = URL(filePath: "/usr/bin/env")
  // With a WebSocket that sends back what it gets, by hand, because Node brings no server for them.
  site.arguments = ["node", "-e", """
    const { createHash } = require("crypto"), page = "0123456789abcdef".repeat(500000)
    const server = require("http").createServer((ask, answer) => {
      if (ask.url === "/moved") { answer.writeHead(302, { location: "http://localhost:" + ask.headers.host.split(":")[1] + "/cookie", "set-cookie": "a=1" }); return answer.end() }
      if (ask.url === "/cookie") return answer.end(ask.headers.cookie || "none")
      if (ask.method === "POST") { const hash = createHash("sha256"); ask.on("data", (d) => hash.update(d)); return ask.on("end", () => answer.end(hash.digest("hex"))) }
      answer.end(page)
    })
    server.on("upgrade", (ask, socket) => {
      const key = createHash("sha1").update(ask.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64")
      socket.write("HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: " + key + "\\r\\n\\r\\n")
      socket.on("data", (d) => { const mask = d.subarray(2, 6), text = Buffer.from(d.subarray(6).map((b, i) => b ^ mask[i % 4])); if ((d[0] & 15) === 1) socket.write(Buffer.concat([Buffer.from([129, text.length]), text])) })
    })
    server.listen(\(port), "::1")
    """]
  try? site.run()
  defer { site.terminate() }
  let far = Far(link, to: port)
  await check("finds the website on the Mac", 10) { far.askForPorts() && far.ports.contains(Int(port)) }
  let base = "http://localhost:\(far.port)"
  func load(_ path: String, _ body: Data? = nil) async -> String? {
    var request = URLRequest(url: URL(string: base + path)!)
    if let body { (request.httpMethod, request.httpBody) = ("POST", body) }
    return (try? await URLSession.shared.data(for: request)).map { String(decoding: $0.0, as: UTF8.self) }
  }
  let all = await withTaskGroup(of: String?.self) { group in
    for _ in 0..<5 { group.addTask { await load("/") } }
    return await group.reduce(into: [String?]()) { $0.append($1) }
  }
  await check("loads a page of 8 MB five times at once", 0) { all == Array(repeating: page, count: 5) }
  let moved = await load("/moved")
  await check("follows a redirect and keeps the cookie", 0) { moved == "a=1" }
  let upload = Data((0..<5_000_000).map { _ in UInt8.random(in: 0...255) }), hash = await load("/", upload)
  await check("uploads 5 MB", 0) { hash == SHA256.hash(data: upload).map { String(format: "%02x", $0) }.joined() }
  let socket = URLSession.shared.webSocketTask(with: URL(string: "ws://localhost:\(far.port)/")!)
  socket.resume()
  try? await socket.send(.string("Grüße"))
  let echo = try? await socket.receive()
  await check("talks over a WebSocket", 0) { if case .string("Grüße") = echo { true } else { false } }
  socket.cancel()
}
