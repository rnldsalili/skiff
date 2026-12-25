import CryptoKit
import XCTest
@testable import SkiffCore

/// Takes what a `FileGiver` sends, as a device on the other end does.
private final class Taker {
  let flow = Flow()
  private(set) var giver: FileGiver!
  private let lock = NSLock()
  private var answers: [FileGiver.Answer] = [], bytes = Data(), total: UInt64 = 0
  var isDeaf = false
  var onPiece: (Int) -> Void = { _ in }

  init(home: URL, terminal: @escaping @autoclosure () -> String? = nil) {
    giver = FileGiver(home: home, terminal: terminal, flow: flow) { [weak self] data, isBinary in
      guard let self else { return false }
      XCTAssertLessThan(data.count, 262_144)
      if !isBinary { lock.withLock { self.answers.append(try! JSONDecoder().decode(FileGiver.Answer.self, from: data)) }; return true }
      let (count, sum) = lock.withLock { self.bytes += data; self.total += UInt64(data.count); return (self.bytes.count, self.total) }
      if !isDeaf { giver.take(withUnsafeBytes(of: sum.bigEndian) { Data($0) }, isBinary: true) }
      onPiece(count)
      return true
    }
  }

  func ask(_ ask: FileGiver.Ask) { giver.take(try! JSONEncoder().encode(ask), isBinary: false) }

  func answer(_ id: Int, _ kinds: Set<String>, within seconds: Double = 10) -> FileGiver.Answer? {
    let end = Date() + seconds
    while Date() < end {
      if let found = lock.withLock({ answers.first { $0.id == id && kinds.contains($0.k) } }) { return found }
      usleep(1_000)
    }
    return nil
  }

  func get(_ path: String, _ id: Int, from: Int64? = nil, v: String? = nil) -> (last: FileGiver.Answer?, start: FileGiver.Answer?, bytes: Data) {
    lock.withLock { bytes = Data() }
    ask(.init(k: "get", id: id, path: path, from: from, v: v))
    let last = answer(id, ["end", "failed"])
    return (last, answer(id, ["file"], within: 0.01), lock.withLock { bytes })
  }
}

final class FileGiverTests: XCTestCase {
  private var folder: URL!, taker: Taker!
  private let files = FileManager.default

  override func setUp() {
    folder = URL(filePath: realpath(files.temporaryDirectory.path, nil).map { String(cString: $0) }!).appending(path: "skiff-files-\(UUID().uuidString)")
    try! files.createDirectory(at: folder, withIntermediateDirectories: true)
    taker = Taker(home: folder)
  }

  override func tearDown() {
    taker.giver.close()
    try? files.removeItem(at: folder)
  }

  private func write(_ name: String, _ bytes: Data = Data("x".utf8)) -> String {
    let url = folder.appending(path: name)
    try! bytes.write(to: url)
    return url.path
  }

  private func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

  private func list(_ path: String, _ id: Int, all: Bool? = nil, from: Int64? = nil) -> FileGiver.Answer {
    taker.ask(.init(k: "list", id: id, path: path, from: from, all: all))
    return taker.answer(id, ["list", "failed"])!
  }

  func testRefusedFoldersDontUseUpThePlaces() {
    let answer = DispatchSemaphore(value: 0)
    taker = Taker(home: folder, terminal: { answer.wait(); return nil }())
    for round in 0..<2 {
      let ids = (1...10).map { round * 10 + $0 }
      ids.forEach { taker.ask(.init(k: "list", id: $0)) }
      XCTAssertEqual(taker.answer(ids[9], ["list", "failed"])?.k, "failed")
      ids.prefix(8).forEach { _ in answer.signal() }
      XCTAssertEqual(ids.map { taker.answer($0, ["list", "failed"])?.k }, Array(repeating: "list", count: 8) + ["failed", "failed"])
    }
  }

  func testStartsWithTheUsualPlacesAndTheTerminalsFolder() {
    try! files.createDirectory(at: folder.appending(path: "Downloads"), withIntermediateDirectories: true)
    taker = Taker(home: folder, terminal: "/private/tmp")
    taker.ask(.init(k: "list", id: 1))
    let items = taker.answer(1, ["list"])!.items!
    XCTAssertEqual(items.map(\.name), ["tmp", "Home", "Downloads"])
    XCTAssertEqual(items.map(\.path), ["/private/tmp", folder.path, folder.path + "/Downloads"])
    XCTAssertEqual(items[0].kind, .terminal)
  }

  func testShowsWhatEachThingIs() throws {
    for name in ["b folder", "App.app/Contents"] { try files.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true) }
    let odd = "10 \"quotes\"\n\\ und Grüße 👋 \u{202E}gpj.exe"
    _ = write("file 2.txt", Data(count: 7)); _ = write("file 10.txt"); _ = write(odd); _ = write(".hidden")
    try files.createSymbolicLink(atPath: folder.appending(path: "to folder").path, withDestinationPath: "b folder")
    try files.createSymbolicLink(atPath: folder.appending(path: "nowhere").path, withDestinationPath: "gone")
    try files.createSymbolicLink(atPath: folder.appending(path: "round").path, withDestinationPath: "round")
    XCTAssertEqual(mkfifo(folder.appending(path: "pipe").path, 0o600), 0)
    let alias = try folder.appending(path: "b folder").bookmarkData(options: .suitableForBookmarkFile)
    try URL.writeBookmarkData(alias, to: folder.appending(path: "zz alias"))

    let answer = list(folder.path, 1), items = answer.items!
    XCTAssertEqual(items.map(\.name), ["App.app", "b folder", "to folder", odd, "file 2.txt", "file 10.txt", "nowhere", "pipe", "round", "zz alias"])
    XCTAssertEqual(items.map(\.kind), [.package, .folder, .folder, .file, .file, .file, .broken, .other, .broken, .folder])
    XCTAssertEqual(items[4].size, 7)
    XCTAssertEqual(answer.more, false)
    XCTAssertEqual(answer.up, folder.deletingLastPathComponent().path)
    XCTAssertTrue(list(folder.path, 2, all: true).items!.contains { $0.name == ".hidden" })
    XCTAssertEqual(list(folder.path + "/to folder", 3).path, folder.path + "/b folder", "a link shows where it leads")
    XCTAssertEqual(list(folder.path + "/zz alias", 4).path, folder.path + "/b folder")
    XCTAssertEqual(taker.get(folder.path + "/" + odd, 5).bytes, Data("x".utf8))
  }

  func testAHugeFolderComesInPieces() {
    let long = String(repeating: "\u{1}", count: 240) // each takes six bytes in a message
    for n in 0..<1_300 { _ = write("\(long)\(n)", Data()) }
    var names: [String] = [], from: Int64 = 0, id = 0, more = true
    while more {
      id += 1
      let answer = list(folder.path, id, from: from)
      XCTAssertLessThanOrEqual(answer.items!.count, FileGiver.page)
      names += answer.items!.map(\.name)
      (from, more) = (answer.from!, answer.more!)
    }
    XCTAssertEqual(Set(names).count, 1_300)
    XCTAssertEqual(names.count, 1_300)
    XCTAssertEqual(list(folder.path, 99, from: .max).items, [])
    XCTAssertEqual(list(folder.path, 100, from: -5).items?.isEmpty, false)
  }

  func testSaysWhyAFolderStaysClosed() throws {
    let closed = folder.appending(path: "closed")
    try files.createDirectory(at: closed, withIntermediateDirectories: true, attributes: [.posixPermissions: 0])
    XCTAssertTrue(list(closed.path, 1).why!.contains("isn’t allowed"))
    XCTAssertTrue(list(folder.path + "/gone", 2).why!.contains("isn’t there"))
    for (n, bad) in ["", "relative", "../..", "/tmp\0/x"].enumerated() { XCTAssertNotNil(list(bad, 10 + n).why, bad) }
  }

  func testFilesArriveWhole() {
    let bytes = Data((0..<3_000_001).map { _ in UInt8.random(in: 0...255) }), path = write("big.bin", bytes)
    let whole = taker.get(path, 1)
    XCTAssertEqual(whole.start?.size, 3_000_001)
    XCTAssertEqual(whole.bytes, bytes)
    XCTAssertEqual(whole.last?.hash, hex(bytes))

    let rest = taker.get(path, 2, from: 1_234_567, v: whole.start?.v)
    XCTAssertEqual(rest.start?.from, 1_234_567)
    XCTAssertEqual(rest.bytes, bytes.dropFirst(1_234_567), "it goes on where it stopped")
    XCTAssertEqual(rest.last?.hash, hex(bytes), "and the check still covers all of it")

    _ = write("big.bin", bytes + [1])
    let new = taker.get(path, 3, from: 1_234_567, v: whole.start?.v)
    XCTAssertEqual(new.start?.from, 0, "a file that changed meanwhile starts over")
    XCTAssertEqual(new.last?.hash, hex(bytes + [1]))
    XCTAssertEqual(taker.get(write("empty", Data()), 4).last?.hash, hex(Data()))
  }

  func testAProgramMayGoOnWriting() throws {
    let bytes = Data(repeating: 7, count: 2_000_000), path = write("log", bytes)
    var isDone = false
    taker.onPiece = { _ in
      guard !isDone else { return }
      isDone = true
      let log = FileHandle(forWritingAtPath: path)!
      try! log.write(contentsOf: Data(repeating: 9, count: 1_500_000))
    }
    let got = taker.get(path, 1)
    XCTAssertEqual(got.last?.hash, hex(bytes))
    XCTAssertEqual(got.bytes, bytes)
    XCTAssertFalse(try files.contentsOfDirectory(atPath: files.temporaryDirectory.path).contains { $0.hasPrefix("skiff-") && $0.count == 42 }, "the copy is gone")
  }

  func testWhatIsNoFileIsRefusedAtOnce() {
    let pipe = folder.appending(path: "pipe").path
    mkfifo(pipe, 0o600)
    XCTAssertNotNil(taker.get(pipe, 1).last?.why)
    XCTAssertTrue(taker.get(folder.path, 2).last!.why!.contains("Compress"))
    XCTAssertNotNil(taker.get("/dev/zero", 3).last?.why)
  }

  func testStopsWhenAskedAndSendsNoMoreThanFits() {
    let path = write("big.bin", Data(count: 20_000_000))
    taker.isDeaf = true
    var most = 0
    taker.onPiece = { most = $0 }
    taker.ask(.init(k: "get", id: 1, path: path))
    XCTAssertNotNil(taker.answer(1, ["file"]))
    usleep(200_000)
    XCTAssertLessThan(most, 65_536, "nobody said that anything arrived")
    taker.ask(.init(k: "stop", id: 1))
    usleep(50_000)
    taker.ask(.init(k: "get", id: 2, path: write("small")))
    XCTAssertNotNil(taker.answer(2, ["file"]), "the next one gets its turn")
    XCTAssertNil(taker.answer(1, ["end", "failed"], within: 0.1))
  }

  func testNonsenseIsIgnored() {
    for text in ["", "{", "[]", "{\"k\":\"get\"}", "{\"k\":\"list\",\"id\":\"x\"}", "{\"k\":\"rm\",\"id\":1,\"path\":\"/\"}"] { taker.giver.take(Data(text.utf8), isBinary: false) }
    for bytes in [Data(), Data([1]), Data(repeating: 255, count: 8), Data(count: 100)] { taker.giver.take(bytes, isBinary: true) }
    XCTAssertEqual(taker.get(write("a"), 1).bytes, Data("x".utf8))
  }
}

final class FlowTests: XCTestCase {
  /// A line that passes on `rate` bytes a millisecond, `way` milliseconds long.
  private func run(rate: Double, way: Double, for time: Double, flow: Flow = Flow()) -> (speed: Double, wait: Double) {
    let lane = Flow.Lane()
    var line: [(end: Int64, at: Double)] = [], free = 0.0, total: Int64 = 0, longest = 0.0, now = 0.0, late: Int64 = 0
    while now < time {
      while let first = line.first, first.at <= now { flow.got(first.end, on: lane, now: now); line.removeFirst() }
      while flow.take(flow.piece, on: lane, now: now) {
        let size = flow.piece
        total += Int64(size)
        free = max(free, now) + Double(size) / rate
        if now > time / 2 { longest = max(longest, free - now); late += Int64(size) }
        line.append((total, free + way))
      }
      now += 1
    }
    flow.end(lane)
    return (Double(late) / (time / 2) / rate, longest)
  }

  func testFillsALineWithoutMakingOthersWait() {
    for (name, rate, way) in [("slow", 190.0, 80.0), ("usual", 2_500, 40), ("fast", 12_500, 10)] {
      let (speed, wait) = run(rate: rate, way: way, for: 30_000)
      XCTAssertGreaterThan(speed, 0.5, name)
      XCTAssertLessThan(wait, 130, name)
    }
  }

  func testALongerWayIsLearned() {
    let flow = Flow()
    _ = run(rate: 2_500, way: 5, for: 5_000, flow: flow)
    XCTAssertGreaterThan(run(rate: 2_500, way: 200, for: 60_000, flow: flow).speed, 0.3)
  }

  func testMakesRoomForTheUserOnASlowLine() {
    let flow = Flow(), lane = Flow.Lane()
    for (total, at) in [(2_048, 10.0), (4_096, 30)] { XCTAssertTrue(flow.take(2_048, on: lane, now: 0)); flow.got(Int64(total), on: lane, now: at) }
    flow.makeRoom(now: 1_000)
    XCTAssertTrue(flow.take(2_048, on: lane, now: 1_000), "never stops for good")
    XCTAssertFalse(flow.take(2_048, on: lane, now: 1_100))
    XCTAssertTrue(flow.take(2_048, on: lane, now: 1_260))
    XCTAssertFalse(flow.take(2_048, on: lane, now: 1_300))
    XCTAssertTrue(flow.take(2_048, on: lane, now: 1_600), "goes on when the user pauses")
    XCTAssertTrue(flow.take(2_048, on: lane, now: 1_601))
  }

  func testLiesAboutWhatArrivedChangeNothing() {
    let flow = Flow(), lane = Flow.Lane()
    while flow.take(2_048, on: lane, now: 0) {}
    for total in [Int64.max, .min, -1, 0] { flow.got(total, on: lane, now: 1) }
    XCTAssertFalse(flow.take(2_048, on: lane, now: 1))
    flow.end(lane)
    flow.end(lane)
    XCTAssertTrue(flow.take(2_048, on: Flow.Lane(), now: 1), "a closed channel gives its share back")
  }
}
