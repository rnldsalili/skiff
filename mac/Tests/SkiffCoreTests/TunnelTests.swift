import Network
import XCTest
@testable import SkiffCore

/// The other end of a `Tunnel`, which says that everything arrived and, unless told otherwise, that it was read.
private final class Far {
  let flow = Flow()
  private(set) var tunnel: Tunnel!
  private let lock = NSLock()
  private var got: [UInt32: Data] = [:], ended: Set<UInt32> = [], reset: Set<UInt32> = [], credit: [UInt32: Int] = [:], total: UInt64 = 0, words: [Data] = []
  var reads = true

  init() {
    tunnel = Tunnel(flow: flow) { [weak self] data, isBinary in self?.take(data, isBinary); return true }
  }

  private func take(_ data: Data, _ isBinary: Bool) {
    lock.lock(); defer { lock.unlock() }
    guard isBinary else { words.append(data); return }
    XCTAssertLessThan(data.count, 65_536)
    let number = data[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, rest = Data(data.dropFirst(5))
    switch Tunnel.Kind(rawValue: data[0])! {
    case .data:
      got[number, default: Data()] += rest
      total += UInt64(rest.count)
      tunnel.take(Tunnel.message(.got, 0, Tunnel.bytes(total)), isBinary: true)
      if reads { tunnel.take(Tunnel.message(.credit, number, Tunnel.bytes(UInt32(rest.count))), isBinary: true) }
    case .end: ended.insert(number)
    case .reset: reset.insert(number)
    case .credit: credit[number, default: 0] += rest.reduce(0) { $0 << 8 | Int($1) }
    case .open, .got: XCTFail("the Mac never sends this")
    }
  }

  func open(_ number: UInt32, _ port: UInt16) { tunnel.take(Tunnel.message(.open, number, Tunnel.bytes(port)), isBinary: true) }
  func send(_ number: UInt32, _ data: Data) { tunnel.take(Tunnel.message(.data, number, data), isBinary: true) }
  func end(_ number: UInt32) { tunnel.take(Tunnel.message(.end, number), isBinary: true) }
  func bytes(_ number: UInt32) -> Data { lock.withLock { got[number] ?? Data() } }
  func credit(_ number: UInt32) -> Int { lock.withLock { credit[number] ?? 0 } }
  func hasEnded(_ number: UInt32) -> Bool { lock.withLock { ended.contains(number) } }
  func isReset(_ number: UInt32) -> Bool { lock.withLock { reset.contains(number) } }
  var answers: [Data] { lock.withLock { words } }
}

/// Sends back what it gets, or if `greeting` is set, says that and hangs up.
private final class Server {
  let port: UInt16
  private let listener: NWListener, queue = DispatchQueue(label: "server"), lock = NSLock()
  private var all: [NWConnection] = []
  var count: Int { lock.withLock { all.count } }
  var open: Int { lock.withLock { all.filter { $0.state == .ready }.count } }

  init(on host: NWEndpoint.Host = .ipv4(.loopback), reads: Bool = true, greeting: Data? = nil) {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: host, port: .any)
    listener = try! NWListener(using: parameters)
    let isUp = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { if $0 == .ready { isUp.signal() } }
    listener.newConnectionHandler = { _ in }
    let listener = listener, queue = queue
    var add: (NWConnection) -> Void = { _ in }
    listener.newConnectionHandler = { add($0) }
    listener.start(queue: queue)
    isUp.wait()
    port = listener.port!.rawValue
    add = { [weak self] socket in
      self?.lock.withLock { self?.all.append(socket) }
      socket.start(queue: queue)
      if let greeting { return socket.send(content: greeting, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in }) }
      func echo() {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isLast, error in
          if isLast { return socket.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in }) }
          guard let data, error == nil else { return socket.cancel() }
          socket.send(content: data, completion: .contentProcessed { _ in echo() })
        }
      }
      if reads { echo() }
    }
  }

  deinit { listener.cancel(); all.forEach { $0.cancel() } }
}

final class TunnelTests: XCTestCase {
  private let far = Far()
  override func tearDown() { far.tunnel.close() }

  private func wait(_ text: String, for seconds: Double = 10, _ isDone: () -> Bool) {
    let end = Date() + seconds
    while !isDone(), Date() < end { usleep(1_000) }
    XCTAssertTrue(isDone(), text)
  }

  func testCarriesBothWaysAndClosesCleanly() {
    for host in [NWEndpoint.Host.ipv4(.loopback), .ipv6(.loopback)] {
      let server = Server(on: host), far = Far(), bytes = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
      far.open(1, server.port)
      for start in stride(from: 0, to: bytes.count, by: 16_384) { far.send(1, bytes[start..<min(start + 16_384, bytes.count)]) }
      wait("comes back from \(host)") { far.bytes(1).count == bytes.count }
      XCTAssertEqual(far.bytes(1), bytes)
      XCTAssertGreaterThan(far.credit(1), 100_000)
      XCTAssertFalse(far.hasEnded(1))
      far.end(1)
      wait("the server hangs up after us") { far.hasEnded(1) }
      far.tunnel.close()
    }
  }

  func testTheLastWordsArriveWhenTheProgramHangsUp() {
    let page = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 / 7) }), server = Server(greeting: page)
    far.open(5, server.port)
    wait("ends") { far.hasEnded(5) }
    XCTAssertEqual(far.bytes(5), page)
    XCTAssertFalse(far.isReset(5))
  }

  func testAReaderThatStopsHoldsUpOnlyItself() {
    let server = Server(greeting: Data(count: 5_000_000)), small = Server(greeting: Data("hi".utf8))
    far.reads = false
    far.open(1, server.port)
    wait("sends as much as there is room for") { far.bytes(1).count > Tunnel.room - 16_384 }
    usleep(100_000)
    XCTAssertLessThanOrEqual(far.bytes(1).count, Tunnel.room)
    far.open(2, small.port)
    wait("others go on") { far.hasEnded(2) }
    XCTAssertFalse(far.hasEnded(1))
  }

  func testSendingPastTheLimitEndsTheConnection() {
    let server = Server(reads: false)
    far.open(1, server.port)
    for _ in 0..<20 { far.send(1, Data(count: 16_384)) }
    wait("is cut off") { far.isReset(1) }
  }

  func testNothingListening() {
    let port = Server().port
    far.open(1, port)
    far.send(1, Data("GET / HTTP/1.1\r\n\r\n".utf8))
    wait("says so") { far.isReset(1) }
  }

  func testThereIsALimitToConnections() {
    let server = Server()
    for number in 1...UInt32(Tunnel.most) + 1 { far.open(number, server.port) }
    wait("refuses one too many") { far.isReset(UInt32(Tunnel.most) + 1) }
    XCTAssertFalse(far.isReset(1))
    wait("the others are open") { server.open == Tunnel.most }
    far.tunnel.close()
    wait("and all end with the session") { server.open == 0 }
  }

  func testNonsenseIsIgnored() {
    let server = Server()
    for bytes in [Data(), Data([1]), Data([1, 0, 0, 0, 1]), Data([1, 0, 0, 0, 1, 0, 0]), Data([1, 0, 0, 0, 1, 0, 80, 1]), Data([2, 0, 0, 0, 9, 1]), Data([5, 0, 0, 0, 9, 255, 255, 255, 255]), Data([6, 0, 0, 0, 0, 1]), Data([99, 0, 0, 0, 1])] {
      far.tunnel.take(bytes, isBinary: true)
    }
    for text in ["", "{}", "{\"k\":1}", "{\"k\":\"connect\",\"host\":\"example.com\"}"] { far.tunnel.take(Data(text.utf8), isBinary: false) }
    far.open(3, server.port)
    far.open(3, server.port)
    wait("a number can't be used twice") { far.isReset(3) }
  }

  func testFindsWhatListens() throws {
    let server = Process(), port = Int.random(in: 20_000...50_000)
    server.executableURL = URL(filePath: "/usr/bin/env")
    server.arguments = ["perl", "-MIO::Socket::INET", "-e", "$s = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1:\(port)') or die; sleep 60"]
    server.currentDirectoryURL = FileManager.default.temporaryDirectory
    try server.run()
    defer { server.terminate() }
    // It is Apple's own perl, which would be left out of the list for the user, so this looks one step below it.
    wait("sees it") { Tunnel.ports(of: server.processIdentifier).contains(port) }
    far.tunnel.take(Data("{\"k\":\"ports\"}".utf8), isBinary: false)
    wait("answers") { far.answers.first.map { String(decoding: $0, as: UTF8.self).contains("\"k\":\"ports\"") } == true }
  }
}
