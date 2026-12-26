import AppKit
import CryptoKit
import WebRTC
import XCTest
@testable import SkiffCore

final class CoreTests: XCTestCase {
  /// The terminals run the user's real shell, whose history and settings are none of our business.
  override class func setUp() {
    let empty = FileManager.default.temporaryDirectory.appending(path: "skiff-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    setenv("ZDOTDIR", empty.path, 1)
    setenv("HISTFILE", empty.appending(path: "history").path, 1)
  }

  // The same values are checked in the Android and Worker tests, which proves that all sides agree.
  let group = "00112233445566778899aabbccddeeff"
  let a = DeviceKey(try! P256.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: "g9gj3paXdoInTj0CznFsuIhbxdVQMzNCA2ASaqZkNes=")!))
  let b = DeviceKey(try! P256.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: "rSDXgQZrNl9tVir59FSoNla+ZdpYgqHZBImJxc6OYAY=")!))

  func testIdentityMatchesTheOtherPlatforms() throws {
    XCTAssertEqual(a.key, "BHc9iDjtJE8yIf1Y0SXkcmcqF5rpWT6h3oCxxXOgYvzJRX2b2zmt8mkA+mOX426YsXwAOUdrMpIDrW2TAz91EW4=")
    XCTAssertEqual(a.id, "f2e579e7b14256fbdf2dce4d95c2e9d0")
    XCTAssertEqual(b.id, "a4827f67d51950384bdbbaf2f812aa2b")
    XCTAssertEqual(Fleet.check(a.id), "F2E5\u{A0}79E7\u{A0}B142\u{A0}56FB\u{A0}DF2D")
    let add = "MEYCIQDTd5OlcXI9WKX0g/izwfOKPctr+21mZHkCZAwGI+3iswIhAN2EC744sWJVk/OXSf8FO7Ar5PGFey7oLUCfkJkQMHri"
    XCTAssertTrue(DeviceKey.isSigned(Vouch.text(group, b.id), add, by: a.key))
    XCTAssertFalse(DeviceKey.isSigned(Vouch.text(group, b.id), add, by: b.key))
    XCTAssertFalse(DeviceKey.isSigned(Vouch.text(group, a.id), add, by: a.key))
    XCTAssertTrue(DeviceKey.isSigned("skiff2|signal|\(group)|\(a.id)|\(b.id)|" + #"{"k":"hello","s":"test","v":2}"#, "MEQCICDFnTZnE+iDU1FCvVsHo9E/StiapQaif6KsuodouDLgAiAce8fKyaZM0hJe7q5aVd4XO+eVlRYdYnyF85hK3Iv3Rw==", by: a.key))
    XCTAssertTrue(DeviceKey.isSigned("skiff2|release|mac|42|" + String(repeating: "ab", count: 32), "MEQCIFfQFPePfrXR5u/6awkLOrfWuZv8JUOo72A8vGWhOqPxAiAGTt/K5vYzdBCEIS0QpgOSPaf3PZbBCakGgiGX1Zoljg==", by: a.key))
    let fresh = DeviceKey(), saved = try JSONDecoder().decode(DeviceKey.self, from: JSONEncoder().encode(fresh))
    XCTAssertTrue(DeviceKey.isSigned("x", try saved.sign("x"), by: fresh.key))
    XCTAssertNil(DeviceKey.id(of: "AAAA"))
  }

  func testPairingCodes() throws {
    let text = "skiff2|wss://example.test|00112233445566778899aabbccddeeff|f2e579e7b14256fbdf2dce4d95c2e9d0|0123456789abcdef0123456789abcdef"
    let code = try PairingCode(" \(text)\n")
    XCTAssertEqual(code.text, text)
    XCTAssertEqual(code.invite, "869a8cd7c30db73efa7f017fc99c92c2ef5fb4f1bf145ac615f4ddec2853464d")
    XCTAssertEqual(code.proof(for: b.id), "2ea3f1d090468775123f99b22b830dc868fe3e4ee240e5759171aeab4593d669")
    for bad in ["", "https://example.com", text.replacingOccurrences(of: "skiff2", with: "skiff3"), text.replacingOccurrences(of: "wss", with: "javascript"), text + "00", text.uppercased(), text.replacingOccurrences(of: ".test", with: ".test/")] {
      XCTAssertThrowsError(try PairingCode(bad), bad)
    }
    XCTAssertThrowsError(try PairingCode("skiff1|wss://a|AAAA")) { XCTAssertTrue($0.localizedDescription.contains("older Skiff"), $0.localizedDescription) }
  }

  private func vouch(_ by: DeviceKey, for id: String) -> Vouch { Vouch(id: id, by: by.id, sig: try! by.sign(Vouch.text(group, id))) }

  func testTrustFollowsSignedWordsOnly() {
    let me = DeviceKey(P256.Signing.PrivateKey()), c = DeviceKey(P256.Signing.PrivateKey()), stranger = DeviceKey(P256.Signing.PrivateKey())
    func list(_ devices: DeviceKey...) -> [String: String] { Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0.key) }) }
    var trust = Trust(inviter: a.id)
    XCTAssertNil(trust.key(of: a.id), "nobody has shown the inviter's key yet")
    let chain = [vouch(b, for: c.id), vouch(a, for: b.id), vouch(stranger, for: stranger.id), Vouch(id: stranger.id, by: a.id, sig: vouch(stranger, for: stranger.id).sig)]
    trust.update(listed: list(me, a, b, c, stranger), adds: chain, me: (me.id, me.key), group: group)
    XCTAssertEqual(Set(trust.trusted.keys), [a.id, b.id, c.id])
    XCTAssertEqual(trust.key(of: a.id), a.key)

    let before = trust
    trust.update(listed: list(me, a, c), adds: chain, me: (me.id, me.key), group: group)
    XCTAssertEqual(Set(trust.trusted.keys), [a.id, c.id], "b was removed")
    trust.update(listed: list(me, a, b, c), adds: chain, me: (me.id, me.key), group: group)
    XCTAssertNil(trust.key(of: b.id), "a removed device never comes back")

    var late = before
    late.update(listed: list(me, b, c, stranger), adds: chain + [vouch(a, for: stranger.id)], me: (me.id, me.key), group: group)
    XCTAssertNotNil(late.key(of: stranger.id), "what a said before it was removed still counts for a device that was offline")
    XCTAssertNil(late.key(of: a.id))

    var swapped = Trust(inviter: a.id)
    swapped.update(listed: [a.id: stranger.key, me.id: me.key], adds: [], me: (me.id, me.key), group: group)
    XCTAssertNil(swapped.key(of: a.id), "a key that doesn't match its id is no key")

    var signedIn = Trust(isUnconfirmed: true)
    signedIn.update(listed: list(me, a, b), adds: [vouch(a, for: b.id), vouch(me, for: a.id)], me: (me.id, me.key), group: group)
    XCTAssertEqual(signedIn, Trust(isUnconfirmed: true), "nobody counts before the user has compared the codes")
    signedIn.confirm(a.id)
    signedIn.update(listed: list(me, a, b, stranger), adds: [vouch(a, for: b.id)], me: (me.id, me.key), group: group)
    XCTAssertEqual(Set(signedIn.trusted.keys), [a.id, b.id])
    signedIn.drop(b.id)
    signedIn.update(listed: list(me, a, b), adds: [vouch(a, for: b.id)], me: (me.id, me.key), group: group)
    XCTAssertEqual(Set(signedIn.trusted.keys), [a.id], "removed here, even if the others don't know yet")
  }

  func testClipboardTextMustFitInOneMessage() {
    XCTAssertTrue(Clipboard.fits(String(repeating: "a", count: 200_000)))
    XCTAssertFalse(Clipboard.fits(String(repeating: "\t", count: 190_000)), "each takes two bytes on the way")
  }

  func testAClipboardOnlyComesWhenAskedFor() {
    let link = MacLink(fleet: Fleet(folder: folder), mac: a.id)
    var got: [String] = []
    link.onClipboard = { text, _ in got.append(text) }
    link.handle(Message(t: "clip", s: "unasked"))
    link.askForClipboard()
    link.handle(Message(t: "clip", s: "asked"))
    link.handle(Message(t: "clip", s: "again"))
    XCTAssertEqual(got, ["asked"])
  }

  func testOnlyOurOwnSentencesReachTheUser() async {
    XCTAssertEqual(Problem("Ours.").plain("Other."), "Ours.")
    XCTAssertEqual(URLError(.cannotConnectToHost).plain("Other."), "Other.")
    let fleet = Fleet(folder: folder)
    do { try await fleet.create(on: .init(url: "ws://localhost:1", setup: nil)); XCTFail("created") }
    catch { XCTAssertTrue(error.localizedDescription.contains("internet connection"), error.localizedDescription) }
  }

  @MainActor func testAnAnsweredRequestsTimeoutLeavesTheNextOneWaiting() async throws {
    let answers = Answers()
    let first = await answers.next(within: 0.2) { answers.arrived("first") }
    XCTAssertEqual(first, "first")
    let second = await answers.next(within: 5) { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { answers.arrived("second") } }
    XCTAssertEqual(second, "second")
    let unanswered = await answers.next(within: 0.1) {}
    XCTAssertNil(unanswered)
  }

  func testPermissionTextsNameThePlaceInThisSystem() {
    func name(_ major: Int, _ minor: Int) -> String { ControlPermission.name(on: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)) }
    XCTAssertEqual([name(15, 6), name(26, 5)], ["Accessibility", "Accessibility"])
    XCTAssertEqual([name(27, 0), name(27, 2)], ["Device Control and Data Access", "Device Control and Data Access"])
    XCTAssertEqual([name(27, 3), name(28, 0)], ["System & App Protection Override", "System & App Protection Override"])
  }

  func testDisplaysKeepTheirOwnCoordinates() {
    let main = Display(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2)
    let left = Display(id: 2, name: "Left", frame: CGRect(x: -1920, y: -98, width: 1920, height: 1080), scale: 1)
    XCTAssertEqual(left.global(x: 10, y: 20), CGPoint(x: -1910, y: -78))
    XCTAssertEqual(left.global(x: 99_999, y: -5), CGPoint(x: -1, y: -98), "stays on this display")
    XCTAssertEqual(left.global(x: .infinity, y: .nan), CGPoint(x: -1920, y: -98))
    XCTAssertEqual(left.local(CGPoint(x: -1910, y: -78)), CGPoint(x: 10, y: 20))
    XCTAssertEqual(left.local(CGRect(x: -1920, y: 0, width: 5, height: 6)), CGRect(x: 0, y: 98, width: 5, height: 6))
    XCTAssertEqual(Display.pick(2, from: [main, left]), left)
    XCTAssertEqual(Display.pick(3, from: [main, left]), main, "an unplugged display falls back to the main one")
    XCTAssertNil(Display.pick(nil, from: []))
  }

  private var folder: URL!
  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }
  override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

  private func receive(_ parts: [Any], drop: Bool = false) -> String {
    let receiver = FileReceiver(folder: folder), done = expectation(description: "answered")
    var answers: [String] = []
    receiver.reply = { answers.append(String(decoding: $0, as: UTF8.self)) }
    for part in parts { if let text = part as? String { receiver.take(Data(text.utf8), isBinary: false) } else { receiver.take(part as! Data, isBinary: true) } }
    if drop { receiver.drop() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { done.fulfill() }
    wait(for: [done], timeout: 5)
    return answers.joined(separator: " ")
  }
  private var saved: [String] { try! FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }

  func testFilesArriveUnderSafeNamesAndNeverReplaceOthers() throws {
    for name in ["a.txt", "../../a.txt"] { XCTAssertTrue(receive([#"{"k":"file","name":"\#(name)","size":4}"#, Data("he".utf8), Data("yo".utf8), #"{"k":"end"}"#]).contains("saved")) }
    XCTAssertEqual(saved, ["a 2.txt", "a.txt"])
    XCTAssertEqual(try String(contentsOf: folder.appending(path: "a 2.txt"), encoding: .utf8), "heyo")
    XCTAssertNotNil(try folder.appending(path: "a.txt").resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
    XCTAssertEqual(FileReceiver.safe("..\\.hidden:\u{7}x"), "hidden-x")
    XCTAssertEqual(FileReceiver.safe("/"), "File")
    XCTAssertEqual(FileReceiver.safe("..."), "File")
    let long = FileReceiver.safe(String(repeating: "é", count: 300) + ".pdf")
    XCTAssertTrue(long.utf8.count <= 200 && long.hasSuffix("é.pdf"), long)
    XCTAssertTrue(receive([#"{"k":"file","name":"empty","size":0}"#, #"{"k":"end"}"#]).contains("saved"))
  }

  func testIncompleteFilesLeaveNothingBehind() {
    let start = #"{"k":"file","name":"a","size":4}"#, end = #"{"k":"end"}"#
    XCTAssertTrue(receive([start, Data([1]), end]).contains("Only a part"))
    XCTAssertTrue(receive([start, Data([1, 2, 3, 4, 5]), Data([6]), end]).contains("changed while"))
    XCTAssertEqual(receive([start, Data([1]), #"{"k":"cancel"}"#, end]), "")
    XCTAssertEqual(receive([start, Data([1])], drop: true), "")
    XCTAssertTrue(receive([#"{"k":"file","name":"a","size":9000000000000000}"#]).contains("space"))
    XCTAssertEqual(saved, [])
  }

  func testSenderAndReceiverAgree() throws {
    let source = folder.appending(path: "source.bin"), bytes = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0) }), done = expectation(description: "sent")
    try bytes.write(to: source)
    done.expectedFulfillmentCount = 2
    let receiver = FileReceiver(folder: folder.appending(path: "in"))
    let sender = FileSender { receiver.take($0, isBinary: $1); return true } waiting: { 0 }
    receiver.reply = sender.received
    var shares: [Double] = [], results: [String] = []
    sender.send([source, folder]) { shares.append($1) } onDone: { results.append($0); done.fulfill() }
    wait(for: [done], timeout: 5)
    XCTAssertEqual(try Data(contentsOf: folder.appending(path: "in/source.bin")), bytes)
    XCTAssertEqual(shares.last, 1)
    XCTAssertTrue(results[1].contains("Compress"), results[1])
  }

  private func image(_ width: Int, _ height: Int) -> CGImage {
    let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return c.makeImage()!
  }
  private func save(_ stills: Stills, _ id: Int, for device: String = "phone", _ strokes: [String] = []) -> Result<URL, Error> {
    let done = expectation(description: "answered")
    var answer: Result<URL, Error>!
    stills.save(id, for: device, strokes: strokes) { answer = $0; done.fulfill() }
    wait(for: [done], timeout: 5)
    return answer
  }

  func testAPictureForTheAgentIsPrivateAndCarriesTheDrawing() throws {
    let place = folder.appending(path: "pictures"), stills = Stills(folder: place)
    stills.hold(7, for: "phone") { self.image(400, 200) }
    XCTAssertThrowsError(try save(stills, 8).get(), "another request")
    XCTAssertThrowsError(try save(stills, 7, for: "other").get(), "another device")
    XCTAssertThrowsError(try save(stills, 7, ["1,2 x,3"]).get())
    let file = try save(stills, 7, ["1000,2000 9000,2000", "5000,8000"]).get()
    XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL.path, place.standardizedFileURL.path)
    func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
    XCTAssertEqual(try mode(file), 0o600)
    XCTAssertEqual(try mode(place), 0o700)
    let picture = NSBitmapImageRep(data: try Data(contentsOf: file))!
    XCTAssertEqual([picture.pixelsWide, picture.pixelsHigh], [400, 200])
    func red(_ x: Int, _ y: Int) -> Bool { picture.colorAt(x: x, y: y)!.redComponent > 0.8 }
    XCTAssertTrue(red(200, 40), "the line near the top")
    XCTAssertTrue(red(200, 160), "a single dot")
    XCTAssertFalse(red(200, 100))
    XCTAssertNotEqual(try save(stills, 7).get(), file, "again, if the answer got lost")
    stills.hold(9, for: "phone") { self.image(20, 20) }
    stills.forget(9, for: "other")
    stills.forget(9, for: "phone")
    XCTAssertThrowsError(try save(stills, 9).get(), "the user changed their mind")
  }

  func testOldPicturesAreDeletedAndNothingElse() throws {
    for index in 0..<Stills.most + 5 {
      let url = folder.appending(path: "screen-\(index).png")
      try Data([1]).write(to: url)
      try FileManager.default.setAttributes([.modificationDate: Date() - Double(index) * 60], ofItemAtPath: url.path)
    }
    try FileManager.default.setAttributes([.modificationDate: Date() - 8 * 86_400], ofItemAtPath: folder.appending(path: "screen-0.png").path)
    let other = folder.appending(path: "mine.png")
    try Data([1]).write(to: other)
    try FileManager.default.setAttributes([.modificationDate: Date() - 30 * 86_400], ofItemAtPath: other.path)
    let stills = Stills(folder: folder)
    XCTAssertThrowsError(try save(stills, 1).get()) // waits for the cleaning
    XCTAssertEqual(saved.count, Stills.most + 1)
    XCTAssertTrue(saved.contains("mine.png") && saved.contains("screen-1.png") && !saved.contains("screen-0.png") && !saved.contains("screen-54.png"))
  }

  func testDrawingsFromTheOtherDeviceAreChecked() {
    XCTAssertEqual(Stills.lines(["0,0 10000,5000", ""])?.map(\.count), [2])
    for bad in ["10001,0", "-1,0", "1", "1,2,3", "nan,1", "1.5,2", "99999999999999999999,1"] { XCTAssertNil(Stills.lines([bad]), bad) }
    XCTAssertNil(Stills.lines([String(repeating: "1,1 ", count: 20_001)]))
    XCTAssertNil(Stills.lines(Array(repeating: "1,1", count: 1001)))
  }

  func testPathsAreSafeToType() {
    XCTAssertEqual(Stills.typed("/Users/me/Library/Caches/a-1.png"), "/Users/me/Library/Caches/a-1.png")
    XCTAssertEqual(Stills.typed("/Users/Zoë B$(id)'`;/a.png"), "/Users/Zoë\\ B\\$\\(id\\)\\'\\`\\;/a.png")
    XCTAssertNil(Stills.typed("/Users/a\nb/c.png"))
    XCTAssertNil(Stills.typed("/Users/a\u{1b}[201~/c.png"))
  }

  func testAStillHasEveryPixelOfTheChosenPart() {
    _ = webRTCSettings
    let factory = RTCPeerConnectionFactory(), feed = ScreenFeed(output: factory.videoSource(forScreenCast: true), pacer: Pacer())
    XCTAssertNil(feed.still(of: CGRect(x: 0, y: 0, width: 100, height: 100)), "no picture yet")
    var pixels: CVPixelBuffer?
    CVPixelBufferCreate(nil, 200, 100, kCVPixelFormatType_32BGRA, nil, &pixels)
    CVPixelBufferLockBaseAddress(pixels!, [])
    let row = CVPixelBufferGetBytesPerRow(pixels!), base = CVPixelBufferGetBaseAddress(pixels!)!
    for y in 0..<100 { for x in 0..<200 { base.storeBytes(of: x >= 100 && y < 50 ? 0xffff0000 : 0xff0000ff, toByteOffset: y * row + x * 4, as: UInt32.self) } }
    CVPixelBufferUnlockBaseAddress(pixels!, [])
    feed.show(pixels!, scale: 2)
    let corner = feed.still(of: CGRect(x: 50, y: -10, width: 80, height: 35)).map(NSBitmapImageRep.init(cgImage:))
    XCTAssertEqual([corner?.pixelsWide, corner?.pixelsHigh], [100, 50], "only what is on the screen")
    for (x, y) in [(0, 0), (99, 49)] { XCTAssertGreaterThan(corner?.colorAt(x: x, y: y)?.redComponent ?? 0, 0.9) }
    XCTAssertNil(feed.still(of: CGRect(x: Double.nan, y: 0, width: 10, height: 10)))
    XCTAssertNil(feed.still(of: CGRect(x: 0, y: 0, width: Double.infinity, height: 10)))
    XCTAssertNil(feed.still(of: CGRect(x: 900, y: 0, width: 50, height: 50)))
  }

  func testAnUnscaledPartKeepsEveryPixel() {
    _ = webRTCSettings
    let factory = RTCPeerConnectionFactory(), feed = ScreenFeed(output: factory.videoSource(forScreenCast: true), pacer: Pacer())
    var pixels: CVPixelBuffer?
    CVPixelBufferCreate(nil, 400, 300, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
    CVPixelBufferLockBaseAddress(pixels!, [])
    let row = CVPixelBufferGetBytesPerRow(pixels!), base = CVPixelBufferGetBaseAddress(pixels!)!
    func isWhite(_ x: Int, _ y: Int) -> Bool { x < 400 && y < 300 && (x * 7 + y * 13) % 5 < 2 }
    for y in 0..<300 { for x in 0..<400 { base.storeBytes(of: isWhite(x, y) ? 0xffffffff : 0xff000000, toByteOffset: y * row + x * 4, as: UInt32.self) } }
    CVPixelBufferUnlockBaseAddress(pixels!, [])
    feed.show(pixels!, scale: 2)
    // Starts at pixel 101, 51 and reaches past the lower edge, as when buttons cover the end of the phone's screen.
    let part = feed.preview(pixels!, Viewport(id: 1, x: 50.5, y: 25.5, w: 128, h: 150, pw: 256, ph: 300))!
    CVPixelBufferLockBaseAddress(part, .readOnly); defer { CVPixelBufferUnlockBaseAddress(part, .readOnly) }
    let light = CVPixelBufferGetBaseAddressOfPlane(part, 0)!.assumingMemoryBound(to: UInt8.self), across = CVPixelBufferGetBytesPerRowOfPlane(part, 0)
    var wrong = 0
    for y in 0..<300 { for x in 0..<256 where abs(Int(light[y * across + x]) - (isWhite(x + 101, y + 51) ? 235 : 16)) > 2 { wrong += 1 } }
    XCTAssertEqual(wrong, 0)
  }

  func testSoundSurvivesTheTripAndLatePacketsDoNot() {
    let encoder = SoundEncoder(), decoder = SoundDecoder()
    var at = 0, order = SoundOrder(), packets: [Data] = []
    // macOS delivers pieces that don't line up with 20 ms
    for _ in 0..<40 { packets += encoder.encode(Sound.tone(from: &at, frames: 1024)) }
    XCTAssertTrue((41...43).contains(packets.count), "\(packets.count)")
    XCTAssertTrue(packets.allSatisfy { $0.count < 1200 }, "one packet must fit in one datagram")
    let heard = packets.compactMap { order.take($0)?.sound }.compactMap(decoder.decode)
    XCTAssertEqual(heard.count, packets.count)
    let last = heard.last!, loudest = (0..<Int(last.frameLength)).map { abs(last.floatChannelData![0][$0]) }.max()!
    XCTAssertEqual(loudest, 0.2, accuracy: 0.05)
    XCTAssertNil(order.take(packets[3]), "late")
    XCTAssertNil(order.take(packets.last!), "twice")
    XCTAssertNil(order.take(Data([0, 0, 0])))
    var wrapping = SoundOrder()
    XCTAssertNotNil(wrapping.take(Data([255, 255, 255, 255, 1])))
    XCTAssertEqual(wrapping.take(Data([0, 0, 0, 0, 1]))?.missing, 0, "the counter starts over after a few years")
    XCTAssertEqual(wrapping.take(Data([0, 0, 0, 3, 1]))?.missing, 2)
    XCTAssertNil(wrapping.take(Data([0, 0, 0, 2, 1])))
    XCTAssertNotNil(wrapping.take(Data([0, 0, 8, 0, 1])))
    XCTAssertEqual(wrapping.take(Data([0, 0, 0, 0, 1]))?.missing, 0, "the sound was switched off and on")
  }

  func testOnlyGenuineUpdatesReplaceTheApp() throws {
    func app(_ place: String, id: String, build: Int) throws -> URL {
      let app = folder.appending(path: "\(place)/Skiff.app")
      try FileManager.default.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
      try (["CFBundleIdentifier": id, "CFBundleVersion": String(build)] as NSDictionary).write(to: app.appending(path: "Contents/Info.plist"))
      return app
    }
    func release(_ build: Int, _ app: URL, signedBy key: DeviceKey) throws -> (Release, URL) {
      let zip = folder.appending(path: "\(UUID().uuidString).zip")
      try Process.run(URL(filePath: "/usr/bin/ditto"), arguments: ["-c", "-k", "--keepParent", app.path, zip.path]).waitUntilExit()
      let hash = hex(SHA256.hash(data: try Data(contentsOf: zip)))
      return (Release(build: build, version: "2", url: "", sha256: hash, sig: try key.sign("skiff2|release|mac|\(build)|\(hash)")), zip)
    }
    let installed = try app("installed", id: "app.skiff.mac", build: 1)
    func build() -> String? { NSDictionary(contentsOf: installed.appending(path: "Contents/Info.plist"))?["CFBundleVersion"] as? String }
    let (forged, zip) = try release(2, app("new", id: "app.skiff.mac", build: 2), signedBy: b)
    XCTAssertThrowsError(try forged.replace(installed, with: zip, key: a.key))
    let (other, otherZip) = try release(2, app("other", id: "com.example", build: 2), signedBy: a)
    XCTAssertThrowsError(try other.replace(installed, with: otherZip, key: a.key))
    let (old, oldZip) = try release(3, app("old", id: "app.skiff.mac", build: 2), signedBy: a)
    XCTAssertThrowsError(try old.replace(installed, with: oldZip, key: a.key), "an old app under a new number")
    XCTAssertEqual(build(), "1")
    let (real, realZip) = try release(2, app("new", id: "app.skiff.mac", build: 2), signedBy: a)
    try real.replace(installed, with: realZip, key: a.key)
    XCTAssertEqual(build(), "2")
  }

  func testAnAppInAReadOnlyPlaceSaysWhatToDo() async {
    let release = Release(build: 2, version: "2", url: "/x", sha256: "", sig: "")
    do { try await release.install(from: "ws://localhost:1", key: "", over: URL(filePath: "/System/Applications/Calculator.app")); XCTFail("installed") }
    catch { XCTAssertTrue(error.localizedDescription.contains("Applications folder"), error.localizedDescription) }
  }

  func testCameraShowsEverythingThenFollowsThePointer() {
    var camera = Camera()
    camera.setRoom(CGSize(width: 1000, height: 1000)); camera.setMac(CGSize(width: 1500, height: 1000))
    XCTAssertEqual(camera.seen, CGRect(x: 0, y: -250, width: 1500, height: 1500), "whole and centred")
    camera.point(CGPoint(x: 500, y: 0))
    XCTAssertEqual(camera.pointer, CGPoint(x: 750, y: 0), "above the picture is its top edge")
    camera.pinch(3, at: CGPoint(x: 500, y: 500))
    XCTAssertEqual(camera.seen, CGRect(x: 500, y: 250, width: 500, height: 500), "the spot under the pointer stays put")
    camera.point(CGPoint(x: 500, y: 500)); camera.point(CGPoint(x: 700, y: 500))
    XCTAssertEqual(camera.seen.minX, 500, "the middle does not slide the view")
    var last = camera.pointer.x
    for x in stride(from: 710.0, through: 1000, by: 10) { camera.point(CGPoint(x: x, y: 500)); XCTAssertGreaterThan(camera.pointer.x, last); last = camera.pointer.x }
    XCTAssertEqual(camera.seen.maxX, 1500, accuracy: 0.001)
    XCTAssertEqual(camera.pointer.x, 1499)
    camera.point(CGPoint(x: 0, y: 500))
    XCTAssertEqual(camera.pointer.x, 0, accuracy: 0.001, "and back in one jump")
    camera.pinch(0.001, at: .zero)
    XCTAssertEqual(camera.scale, camera.fit)
  }

  private func record(_ body: (Input) -> Void) -> [CGEvent] {
    let input = Input()
    var events: [CGEvent] = []
    input.post = { events.append($0) }
    // Typing looks up the keyboard layout on the main thread, so it has to be free.
    let done = expectation(description: "typed")
    withoutActuallyEscaping(body) { body in
      DispatchQueue.global().async { body(input); done.fulfill() }
      wait(for: [done], timeout: 5)
    }
    return events
  }

  func testTypingProducesTheRightCharacters() {
    let text = "aA1!/~ é你"
    let events = record { $0.type(text) }
    let typed = events.filter { $0.type == .keyDown }.compactMap { NSEvent(cgEvent: $0)?.characters }.joined()
    XCTAssertEqual(typed, text)
    XCTAssertEqual(events.count, text.count * 2)
  }

  func testShortcut() {
    let event = record { $0.key("c", modifiers: ["cmd"]) }.first
    XCTAssertEqual(event.flatMap { NSEvent(cgEvent: $0) }?.charactersIgnoringModifiers, "c")
    XCTAssertEqual(event?.flags.contains(.maskCommand), true)
    XCTAssertTrue(record { $0.key("nonsense", modifiers: []) }.isEmpty)
    XCTAssertEqual("aQz1=§`".map { Input.place(of: $0, in: [:])?.code }, [0, 12, 6, 18, 24, 10, 50], "a layout without Latin letters")
    XCTAssertEqual(Input.place(of: "q", in: ["q": (0, [])])?.code, 0, "French")
  }

  func testAnotherMacsKeysAreHeldAndReleased() {
    let events = record { input in
      input.key(code: 55, isDown: true, modifiers: ["cmd"])
      input.key(code: 123, isDown: true, modifiers: ["cmd"])
      input.key(code: 123, isDown: true, modifiers: ["cmd"])
      input.key(code: 123, isDown: false, modifiers: ["cmd"])
      input.key(code: 999, isDown: true, modifiers: [])
      input.releaseAll()
    }
    XCTAssertEqual(events.map(\.type), [.flagsChanged, .keyDown, .keyDown, .keyUp, .flagsChanged])
    XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventAutorepeat) }, [0, 0, 1, 0, 0])
    XCTAssertEqual(events.map { $0.flags.contains(.maskCommand) }, [true, true, true, true, false])
    XCTAssertTrue(events[1].flags.contains(.maskNumericPad), "macOS marks arrows this way")
  }

  func testSlowScrollingAddsUpAndClicksCarryModifiers() {
    let events = record { input in
      for _ in 0..<10 { input.scroll(dx: 0, dy: 0.3) }
      input.button("middle", isDown: true, at: .zero, clicks: 1, modifiers: ["cmd"], number: 1)
      input.button("middle", isDown: false, at: .zero, clicks: 1, number: 2)
    }
    let scrolled = events.filter { $0.type == .scrollWheel }.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }
    XCTAssertTrue([2, 3].contains(scrolled.reduce(0, +)), "\(scrolled)")
    XCTAssertEqual(events.suffix(3).map(\.type), [.mouseMoved, .otherMouseDown, .otherMouseUp])
    XCTAssertTrue(events.last!.flags.contains(.maskCommand))
  }

  func testTwoButtonsAtOnceAreBothReleased() {
    let events = record { input in
      for (name, isDown) in [("left", true), ("right", true), ("right", false), ("left", false)] { input.button(name, isDown: isDown, at: .zero, clicks: 1, number: nil) }
      input.releaseAll()
    }
    XCTAssertEqual(events.map(\.type).filter { $0 != .mouseMoved }, [.leftMouseDown, .rightMouseDown, .rightMouseUp, .leftMouseUp])
  }

  func testLateMovesAreDroppedAndButtonsNeverStick() {
    let events = record { input in
      input.move(to: CGPoint(x: 10, y: 10), number: 5)
      input.move(to: CGPoint(x: 1, y: 1), number: 4)
      input.button("left", isDown: true, at: CGPoint(x: 20, y: 20), clicks: 2, number: 6)
      input.move(to: CGPoint(x: 30, y: 30), number: 7)
      input.releaseAll()
      input.releaseAll()
    }
    XCTAssertEqual(events.map(\.type), [.mouseMoved, .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
    XCTAssertEqual(events[0].location, CGPoint(x: 10, y: 10))
    XCTAssertEqual(events[2].getIntegerValueField(.mouseEventClickState), 2)
  }

  func testPacerSendsRoughThenSharpens() { VideoCodec.allCases.forEach(sendsRoughThenSharpens) }
  private func sendsRoughThenSharpens(_ codec: VideoCodec) {
    let pacer = Pacer(), pixels = 1080.0 * 2280
    pacer.use(codec)
    pacer.setRate(kbps: 1000)
    pacer.note(changed: 1)
    XCTAssertEqual(pacer.nextQuality(pixels: pixels, now: 1000), Pacer.roughest)
    pacer.sent(bytes: 36_000, isKey: false, now: 1000)
    XCTAssertGreaterThan(pacer.wait(now: 1000), 200, "a full link must hold back the next frame")
    XCTAssertEqual(pacer.wait(now: 1400), 0)
    var now = 1400.0, last = Pacer.roughest
    while !pacer.isSharp {
      let quality = pacer.nextQuality(pixels: pixels, now: now)
      XCTAssertLessThan(quality, last)
      pacer.sent(bytes: 10_000, isKey: false, now: now)
      (last, now) = (quality, now + 100)
    }
    XCTAssertEqual(pacer.nextQuality(pixels: pixels, now: now), Pacer.roughest, "a sharp, still picture costs nothing")
  }

  func testOnlyExpensivePolishingWaitsForTyping() { VideoCodec.allCases.forEach(onlyExpensivePolishingWaits) }
  private func onlyExpensivePolishingWaits(_ codec: VideoCodec) {
    let pacer = Pacer(), pixels = 1080.0 * 2280
    pacer.use(codec)
    var now = 0.0
    func sharpen(to quality: Int) {
      while pacer.nextQuality(pixels: pixels, now: now) > quality { now += 1000 }
    }
    pacer.setRate(kbps: 1500)
    pacer.note(changed: 1)
    sharpen(to: codec.measured.readable + 1)
    XCTAssertFalse(pacer.isPolishing, "text comes first until it can be read")
    sharpen(to: codec.measured.readable)
    XCTAssertTrue(pacer.isPolishing)
    pacer.note(changed: 0.01)
    XCTAssertFalse(pacer.isPolishing, "what was typed never waits")
    _ = pacer.nextQuality(pixels: pixels, now: now)
    pacer.setRate(kbps: 40_000)
    XCTAssertFalse(pacer.isPolishing, "a fast link has room for both")
    pacer.setRate(kbps: 1500)
    sharpen(to: codec.measured.sharpest)
    XCTAssertFalse(pacer.isPolishing, "nothing left to do")
  }

  func testAKeyDoesNotPayForThePictureAroundItInHEVC() {
    let pacer = Pacer(), pixels = 1080.0 * 2280
    pacer.use(.hevc)
    pacer.setRate(kbps: 1500)
    pacer.note(changed: 1)
    var now = 0.0, shown = pacer.nextQuality(pixels: pixels, now: now)
    while shown > VideoCodec.hevc.measured.readable {
      now += 1000
      shown = pacer.nextQuality(pixels: pixels, now: now)
      pacer.sent(bytes: 25_000, isKey: false, now: now)
    }
    XCTAssertTrue(pacer.isPolishing)
    pacer.note(changed: 0.01)
    XCTAssertGreaterThan(pacer.nextQuality(pixels: pixels, now: now + 10), shown)
    pacer.sent(bytes: 1000, isKey: false, now: now + 10)
    XCTAssertFalse(pacer.isPolishing, "what was typed is still rough")
    XCTAssertEqual(pacer.nextQuality(pixels: pixels, now: now + 1000), shown, "the rest never got rougher")
    XCTAssertTrue(pacer.isPolishing)
    pacer.setRate(kbps: 100_000)
    while !pacer.isSharp { now += 1000; _ = pacer.nextQuality(pixels: pixels, now: now); pacer.sent(bytes: 200_000, isKey: false, now: now) }
    pacer.setRate(kbps: 1500)
    pacer.note(changed: 0.01)
    XCTAssertGreaterThan(pacer.nextQuality(pixels: pixels, now: now + 10), VideoCodec.hevc.measured.sharpest)
    XCTAssertFalse(pacer.isSharp)
    XCTAssertEqual(pacer.nextQuality(pixels: pixels, now: now + 1000), VideoCodec.hevc.measured.sharpest)
    XCTAssertTrue(pacer.isSharp)
  }

  func testOnlyALinkThatStaysSlowGetsFewerPixels() {
    let pacer = Pacer()
    var said: [Bool] = []
    pacer.onSlow = { said.append($0) }
    pacer.use(.hevc)
    pacer.setRate(kbps: 1400, now: 0)
    pacer.setRate(kbps: 8000, now: 500)
    pacer.setRate(kbps: 1400, now: 900)
    pacer.setRate(kbps: 1500, now: 1800)
    XCTAssertEqual(said, [], "every link starts low, and any can dip")
    _ = pacer.nextQuality(pixels: 1200 * 2400, now: 1900)
    XCTAssertEqual(said, [true], "even if the estimate doesn't change again")
    pacer.setRate(kbps: 2500, now: 2000)
    pacer.setRate(kbps: 2500, now: 60_000)
    pacer.setRate(kbps: 3500, now: 61_000)
    pacer.setRate(kbps: 2500, now: 65_000)
    pacer.setRate(kbps: 3500, now: 65_500)
    pacer.setRate(kbps: 3500, now: 70_400)
    XCTAssertEqual(said, [true], "it has to be clearly faster for a while")
    pacer.setRate(kbps: 3500, now: 70_500)
    XCTAssertEqual(said, [true, false])
  }

  func testH264KeepsTheMacsPixelsOnASlowLink() {
    let pacer = Pacer()
    var said: [Bool] = []
    pacer.onSlow = { said.append($0) }
    for now in stride(from: 0.0, to: 10_000, by: 500) { pacer.setRate(kbps: 300, now: now) }
    XCTAssertEqual(said, [])
    pacer.use(.hevc)
    for now in [10_000.0, 11_000] { pacer.setRate(kbps: 300, now: now) }
    pacer.use(.h264)
    for now in [11_500.0, 16_500] { pacer.setRate(kbps: 300, now: now) }
    XCTAssertEqual(said, [true, false])
  }

  func testPacerForgetsHEVCWhenH264TakesOver() {
    let fresh = Pacer(), used = Pacer()
    used.use(.hevc)
    used.setRate(kbps: 1000)
    used.note(changed: 1)
    _ = used.nextQuality(pixels: 1080 * 2280, now: 0)
    used.sent(bytes: 1000, isKey: false, now: 0)
    used.use(.h264)
    for pacer in [fresh, used] { pacer.setRate(kbps: 10_000); pacer.note(changed: 0.2) }
    XCTAssertEqual(fresh.nextQuality(pixels: 1080 * 2280, now: 50), used.nextQuality(pixels: 1080 * 2280, now: 50))
  }

  func testHeavyTerminalOutputArrivesWholeInFewMessages() {
    let terminal = Terminal(), done = expectation(description: "printed")
    done.assertForOverFulfill = false
    var output = Data(), messages = 0
    terminal.attach(cols: 80, rows: 24) { output += $0; messages += 1; if output.suffix($0.count + 6).contains(Data("end=42".utf8)) { done.fulfill() } }
    terminal.write(Data("seq 100000 150000; echo end=$((6*7))\n".utf8))
    wait(for: [done], timeout: 10)
    let lines = String(decoding: output, as: UTF8.self).components(separatedBy: "\r\n").compactMap { $0.count == 6 ? Int($0) : nil }
    XCTAssertEqual(lines, Array(100_000...150_000))
    XCTAssertLessThan(messages, output.count / 1024)
    terminal.write(Data("exit\n".utf8))
  }

  func testALongPasteDoesNotFreezeTheTerminal() {
    let terminal = Terminal(), started = expectation(description: "started"), done = expectation(description: "echoed")
    started.assertForOverFulfill = false; done.assertForOverFulfill = false
    var output = Data()
    terminal.attach(cols: 80, rows: 24) {
      output += $0
      let text = String(decoding: output, as: UTF8.self)
      if text.contains("go=42") { started.fulfill() }
      if text.contains("the end") { done.fulfill() }
    }
    terminal.write(Data("echo go=$((6*7)); cat\n".utf8))
    wait(for: [started], timeout: 10)
    terminal.write(Data((String(repeating: "a pasted line\n", count: 2_000) + "the end\n").utf8))
    wait(for: [done], timeout: 10)
    terminal.write(Data("\u{4}exit\n".utf8))
  }

  func testAlertsAreSealedAsTheStandardSays() throws {
    let phone = try XCTUnwrap(Alerts.Phone(url: "https://push.example/a", key: "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4", secret: "BTBZMqHH6r4Tts7J_aSIgg"))
    let own = try P256.KeyAgreement.PrivateKey(rawRepresentation: XCTUnwrap(unbase64url("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw")))
    let sealed = try Alerts.seal(Data("When I grow up, I want to be a watermelon".utf8), for: phone, own: own, salt: XCTUnwrap(unbase64url("DGv6ra1nlYgDCS1FRnbzlw")))
    XCTAssertEqual(base64url(sealed), "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
    XCTAssertEqual(try Alerts.seal(Data("a".utf8), for: phone, paddedTo: 2048).count, try Alerts.seal(Data("much longer".utf8), for: phone, paddedTo: 2048).count)
  }

  func testAlertsRememberTheirPhones() throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let key = base64url(P256.KeyAgreement.PrivateKey().publicKey.x963Representation), secret = base64url(randomBytes(16))
    XCTAssertNil(Alerts.Phone(url: "http://push.example/a", key: key, secret: secret), "not encrypted on the way")
    XCTAssertNil(Alerts.Phone(url: "https://push.example/a", key: "BCVx", secret: secret))
    let alerts = Alerts(folder: folder)
    for id in ["a", "b"] { alerts.set(Alerts.Phone(url: "https://push.example/\(id)", key: key, secret: secret), for: id) }
    alerts.forget { $0 == "a" }
    let again = Alerts(folder: folder)
    XCTAssertEqual([again.reaches("a"), again.reaches("b")], [false, true])
    XCTAssertEqual(again.key, alerts.key)
    XCTAssertEqual(unbase64url(again.key)?.count, 65)
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.appending(path: "alerts.json").path)[.posixPermissions] as? Int, 0o600)
  }

  /// Runs `body` on a watcher and returns the alerts that come within `seconds`.
  private func alerts(within seconds: Double = 0.3, _ body: (Watcher) -> Void) -> [Alert] {
    let queue = DispatchQueue(label: "test"), watcher = Watcher(queue: queue)
    var all: [Alert] = []
    watcher.pause = 0.1
    watcher.onAlert = { all.append($0) }
    queue.sync { body(watcher) }
    Thread.sleep(forTimeInterval: seconds)
    return queue.sync { all }
  }

  private func status(_ state: String, _ message: String = "", kind: String? = nil, id: String? = nil) -> Data {
    Data("text\u{1b}]7501;state=\(state):app=claude-code\(kind.map { ":kind=\($0)" } ?? "")\(id.map { ":id=\($0)" } ?? ""):msg=\(Data(message.utf8).base64EncodedString())\u{1b}\\more".utf8)
  }

  func testProgramsThatNeedTheUserRaiseAnAlert() {
    XCTAssertEqual(alerts { $0.read(self.status("blocked", "Run npm test?", kind: "permission")) }, [Alert(title: "Claude needs your permission", text: "Run npm test?")])
    XCTAssertEqual(alerts { watcher in self.status("done", "Fixed").forEach { watcher.read(Data([$0])) } }, [Alert(title: "Claude is done", text: "Fixed")], "split anywhere")
    XCTAssertEqual(alerts { $0.read(self.status("working")); $0.read(self.status("idle")) }, [], "the user stopped it")
    XCTAssertEqual(alerts { $0.read(self.status("done", id: "tests")); $0.read(self.status("error", id: "build")) }, [], "it goes on after its tasks end")
    XCTAssertEqual(alerts { $0.read(self.status("blocked")); $0.read(self.status("working")) }, [], "went on by itself")
    XCTAssertEqual(alerts { $0.read(self.status("blocked", id: "a")); $0.read(self.status("working", id: "b")) }.count, 1, "another part of it still waits")
    XCTAssertEqual(alerts { $0.read(self.status("done", "1")); $0.read(self.status("error", "2")) }.map(\.text), ["2"], "the latest counts")
  }

  func testAnAlertAlwaysWaitsAMoment() {
    let queue = DispatchQueue(label: "test"), watcher = Watcher(queue: queue)
    var all: [Alert] = []
    watcher.pause = 0.5
    watcher.onAlert = { all.append($0) }
    queue.sync { watcher.read(status("blocked", "1")); watcher.read(status("working")) }
    Thread.sleep(forTimeInterval: 0.3)
    queue.sync { watcher.read(status("blocked", "2")) }
    Thread.sleep(forTimeInterval: 0.4)
    XCTAssertEqual(queue.sync { all }, [], "the first one's time is up, the second one's isn't")
    Thread.sleep(forTimeInterval: 0.4)
    XCTAssertEqual(queue.sync { all }.map(\.text), ["2"])
  }

  func testAlertsFromOtherSequences() {
    XCTAssertEqual(alerts { $0.read(Data("\u{1b}]9;Turn complete\u{7}".utf8)) }.map(\.text), ["Turn complete"])
    XCTAssertEqual(alerts { $0.read(Data("\u{1b}]777;notify;Build;all; good\u{7}".utf8)) }.map(\.text), ["Build: all; good"])
    XCTAssertEqual(alerts { $0.read(Data("\u{1b}]9;4;1;50\u{7}\u{1b}]0;title\u{7}\u{1b}[31mred\u{7}".utf8)) }, [])
    XCTAssertEqual(alerts { $0.read(Data("\u{1b}]9;safe\u{202e}\u{200b}ly\u{7}".utf8)) }.map(\.text), ["safely"])
    XCTAssertEqual(alerts { $0.read(self.status("done", "two\nlines")) }, [], "the protocol says to drop these")
    XCTAssertEqual(alerts { $0.read(Data("\u{1b}]9;\(String(repeating: "x", count: 5000))\u{7}\u{1b}]9;next\u{7}".utf8)) }.map(\.text), ["next"])
  }

  func testWatcherSaysThatItUnderstandsStatuses() {
    var answered = Data()
    _ = alerts(within: 0) { $0.answer = { answered += $0 }; $0.read(Data("\u{1b}]7501;?\u{1b}\\".utf8)) }
    XCTAssertEqual(String(decoding: answered, as: UTF8.self), "\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1b}\\")
  }

  func testCommandNamesLeaveOutWhatCouldBeSecret() {
    let names = [
      ["npm test"], ["node", "/opt/homebrew/bin/npm", "run"], ["/usr/bin/make"], ["cargo", "build", "--release"], ["mysql", "-psecret"], ["curl", "https://me:secret@example.com"],
      ["/bin/bash", "./deploy.sh", "production"], ["claude"], ["export", "KEY=abc"], [], ["-zsh"],
    ].map(Watcher.name(from:))
    XCTAssertEqual(names, ["npm test", "npm run", "make", "cargo build", "mysql", "curl", "deploy.sh production", "Claude", "export", "The command", "-zsh"])
  }

  /// What the terminal reports about `command`, which nobody watches.
  private func alert(after command: String, isLost: Bool = false) -> Alert? {
    let terminal = Terminal(), ready = expectation(description: "ready"), told = expectation(description: command)
    ready.assertForOverFulfill = false; told.assertForOverFulfill = false
    var output = Data(), alert: Alert?
    (terminal.watcher.patience, terminal.watcher.pause) = (0.5, 0.1)
    terminal.onAlert = { alert = $0; told.fulfill() }
    terminal.attach(cols: 80, rows: 24) { output += $0; if String(decoding: output, as: UTF8.self).contains("go=42") { ready.fulfill() } }
    terminal.write(Data("echo go=$((6*7))\n".utf8))
    wait(for: [ready], timeout: 10)
    terminal.write(Data((command + "\n").utf8))
    if isLost {
      let heard = Date()
      Thread.sleep(forTimeInterval: 2.5)
      XCTAssertNil(alert, "somebody is looking")
      terminal.detach(heard: heard)
    } else { terminal.detach() }
    wait(for: [told], timeout: 10)
    terminal.write(Data("exit\n".utf8))
    return alert
  }

  func testASilentCommandIsNoticedWhenReturnComesLate() {
    let terminal = Terminal(), ready = expectation(description: "ready"), told = expectation(description: "told")
    ready.assertForOverFulfill = false
    var output = Data(), alert: Alert?
    (terminal.watcher.patience, terminal.watcher.pause) = (0.5, 0.1)
    terminal.onAlert = { alert = $0; told.fulfill() }
    terminal.attach(cols: 80, rows: 24) { output += $0; if String(decoding: output, as: UTF8.self).contains("go=42") { ready.fulfill() } }
    terminal.write(Data("preexec() { /bin/sleep 0.1 }; echo go=$((6*7))\n".utf8))
    wait(for: [ready], timeout: 10)
    terminal.detach()
    Thread.sleep(forTimeInterval: 2.5)
    terminal.write(Data("sleep 3".utf8))
    Thread.sleep(forTimeInterval: 0.28)
    terminal.write(Data("\n".utf8))
    wait(for: [told], timeout: 10)
    XCTAssertEqual(alert?.title, "sleep finished")
    terminal.write(Data("exit\n".utf8))
  }

  func testLongCommandsSayHowTheyEnded() { XCTAssertEqual(alert(after: "sleep 1"), Alert(title: "sleep finished", text: "After 1 second")) }
  func testFailedCommandsSaySo() { XCTAssertEqual(alert(after: "/bin/sh -c 'sleep 1; exit 3'")?.title, "sh failed") }
  func testAPipelinesFirstProgramDoesNotDecide() { XCTAssertEqual(alert(after: "/usr/bin/false | sleep 1")?.title.hasSuffix("finished"), true) }
  func testWhatHappenedAfterTheLineWentDeadIsNotLost() { XCTAssertEqual(alert(after: "sleep 1", isLost: true)?.title, "sleep finished") }

  /// Stands in for a device: what it shows, and in which terminal the Mac says that is.
  private final class Viewer {
    let lock = NSLock()
    var text = "", number = 0, isLive = false, isFull = false
    private(set) lazy var line = { (terminals: Terminals) in
      TerminalLine(terminals, isFull: { [unowned self] in lock.withLock { isFull } }) { [unowned self] data, isBinary in
        lock.withLock {
          if isBinary { text += String(decoding: data, as: UTF8.self); return }
          let words = try! JSONDecoder().decode(Message.self, from: data)
          if words.on == false { text = "" }
          (number, isLive) = (words.n!, words.on == true)
        }
      }
    }
    func sees(_ part: String) -> Bool { lock.withLock { isLive && text.contains(part) } }
  }

  private func wait(_ what: String, seconds: Double = 10, until isTrue: () -> Bool) {
    let end = Date() + seconds
    while !isTrue(), Date() < end { usleep(10_000) }
    XCTAssertTrue(isTrue(), what)
  }

  private func several(_ body: (Terminals, Viewer, TerminalLine, _ list: @escaping () -> [Message.Shown]) -> Void) {
    let terminals = Terminals(), viewer = Viewer(), line = viewer.line(terminals), lock = NSLock()
    var list: [Message.Shown] = []
    terminals.listen { new in lock.withLock { list = new } }
    body(terminals, viewer, line) { lock.withLock { list } }
    for shown in lock.withLock({ list }) { terminals.close(shown.n) }
    wait("all closed") { lock.withLock { list.isEmpty } }
    line.close(heard: nil)
  }

  func testEachTerminalKeepsItsOwnShell() {
    several { terminals, viewer, line, list in
      XCTAssertTrue(line.open(nil, cols: 80, rows: 24, isNamed: true))
      line.write(Data("cd /usr/bin; name=first; echo go=$((6*7))\n".utf8))
      wait("the first runs") { viewer.sees("go=42") }
      wait("is called after its folder") { list().map(\.s) == ["bin"] }
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      line.write(Data("echo $name-$((6*7))-$PWD\n".utf8)) // typed before the Mac has answered
      wait("the second starts in the same folder, without the first one's variable") { viewer.sees("\r\n-42-/usr/bin") }
      XCTAssertEqual(viewer.lock.withLock { viewer.number }, 2)
      XCTAssertTrue(line.open(1, cols: 80, rows: 24, isNamed: true))
      line.write(Data("echo $name-$((6*7))\n".utf8))
      wait("back in the first") { viewer.sees("first-42") && viewer.sees("go=42") }
      line.write(Data("exit\n".utf8))
      wait("a shell that ended is gone") { list().map(\.n) == [2] }
      XCTAssertTrue(line.open(1, cols: 80, rows: 24, isNamed: true))
      wait("so another one takes its place") { viewer.lock.withLock { viewer.number } == 2 }
      line.write(Data("echo stray-$((6*7))\n".utf8))
      line.type(in: 1)
      line.write(Data("echo stray-$((6*7))\n".utf8))
      line.type(in: 2)
      line.write(Data("echo meant-$((6*7))\n".utf8))
      wait("which the device has to know before it types there") { viewer.sees("meant-42") }
      XCTAssertFalse(viewer.sees("stray"))
    }
  }

  func testABusyTerminalNeverWritesIntoAnotherOne() {
    several { terminals, viewer, line, _ in
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      line.write(Data("while :; do echo noise; done\n".utf8))
      wait("it is busy") { viewer.sees("noise\r\nnoise") }
      viewer.lock.withLock { viewer.isFull = true }
      usleep(200_000)
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      viewer.lock.withLock { viewer.isFull = false }
      line.write(Data("echo calm=$((6*7))\n".utf8))
      wait("the other one answers") { viewer.sees("calm=42") }
      usleep(200_000)
      XCTAssertFalse(viewer.sees("noise"))
      for number in [1, 2, 1, 2, 1, 2] { XCTAssertTrue(line.open(number, cols: 80, rows: 24, isNamed: true)) }
      wait("it ends where the user stopped") { viewer.sees("calm=42") }
      usleep(200_000)
      XCTAssertFalse(viewer.sees("noise"))
      XCTAssertEqual(viewer.lock.withLock { viewer.number }, 2)
    }
  }

  func testAMessageIsConfirmedOnlyForTheTerminalItWentTo() {
    several { terminals, viewer, line, list in
      func arrived(_ number: Int) -> Bool {
        let done = expectation(description: "answer")
        var answer = false
        line.confirm(number) { answer = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return answer
      }
      XCTAssertFalse(arrived(1))
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      line.write(Data("printf 'a\\033[?1;2004hb'; exec sleep 60\n".utf8))
      wait("it runs") { viewer.sees("\u{1b}[?1;2004hb") }
      XCTAssertTrue(arrived(1))
      XCTAssertFalse(arrived(2))
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      XCTAssertFalse(arrived(1), "it is no longer the one that is shown")
      XCTAssertTrue(line.open(1, cols: 80, rows: 24, isNamed: true))
      wait("the mark for pasted text comes again after the old output") { viewer.lock.withLock { viewer.isLive && viewer.text.hasSuffix("\u{1b}[?2004h") } }
      terminals.close(1)
      wait("it is closed") { list().map(\.n) == [2] }
      XCTAssertFalse(arrived(1))
    }
  }

  func testWatcherKnowsWhenPastedTextIsMarked() {
    let watcher = Watcher(queue: .main)
    for (text, expected) in [("\u{1b}[?2004h", true), ("\u{1b}[?25l\u{1b}[31m", true), ("\u{1b}[?1;20", true), ("04l", false), ("\u{1b}[2004h", false), ("\u{1b}[?12004h", false), ("\u{1b}[?2004;1h", true), ("\u{1b}c", false)] {
      watcher.read(Data(text.utf8))
      XCTAssertEqual(watcher.marksPaste, expected, text.debugDescription)
    }
  }

  func testClosingATerminalEndsWhatRunsInIt() {
    several { terminals, viewer, line, list in
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true)) // its shell must not keep the first one's terminal open
      XCTAssertTrue(line.open(1, cols: 80, rows: 24, isNamed: true))
      line.write(Data("/bin/sh -c 'echo pid=$$; sleep 60; true'\n".utf8))
      wait("it runs") { viewer.lock.withLock { viewer.text.firstMatch(of: #/pid=(\d+)/#) } != nil }
      wait("and is named") { list().first?.b == "sh" }
      let running = viewer.lock.withLock { viewer.text.firstMatch(of: #/pid=(\d+)/#).flatMap { pid_t($0.1) } } ?? 0
      XCTAssertEqual(kill(running, 0), 0)
      terminals.close(1)
      wait("it was ended") { kill(running, 0) != 0 }
      wait("and is no longer listed") { list().map(\.n) == [2] }
    }
  }

  func testATerminalOutOfSightAsksForTheUser() {
    let told = expectation(description: "alert")
    var about: (Alert, Int, String?)?
    several { terminals, viewer, line, list in
      terminals.onAlert = { about = ($0, $1, $2); told.fulfill() }
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      line.write(Data("cd /usr/lib; sleep 0.5; printf '\\033]9;Look here\\007'\n".utf8))
      XCTAssertTrue(line.open(0, cols: 80, rows: 24, isNamed: true))
      wait(for: [told], timeout: 10)
      XCTAssertEqual(about?.0.text, "Look here")
      XCTAssertEqual(about?.1, 1)
      XCTAssertEqual(about?.2, "lib")
      wait("it is marked") { list().map(\.on) == [true, false] }
      XCTAssertTrue(line.open(1, cols: 80, rows: 24, isNamed: true))
      wait("until the user looks") { list().map(\.on) == [false, false] }
    }
  }

  func testOlderDevicesSeeOneTerminalAndNoneOfTheMacsWords() {
    let terminals = Terminals(), seen = expectation(description: "output")
    seen.assertForOverFulfill = false
    var output = "", words = 0
    let line = TerminalLine(terminals, isFull: { false }) { data, isBinary in
      if !isBinary { words += 1 }
      output += String(decoding: data, as: UTF8.self)
      if output.contains("go=42") { seen.fulfill() }
    }
    XCTAssertTrue(line.open(nil, cols: 80, rows: 24, isNamed: false))
    line.write(Data("echo go=$((6*7))\n".utf8))
    wait(for: [seen], timeout: 10)
    line.leave()
    XCTAssertEqual(terminals.show(nil)?.number, 1)
    XCTAssertEqual(words, 0)
    terminals.close(1)
  }

  func testThereIsALimitToTerminals() {
    let terminals = Terminals()
    for _ in 0..<Terminals.most { XCTAssertNotNil(terminals.show(0)) }
    XCTAssertNil(terminals.show(0))
    XCTAssertEqual(terminals.show(3)?.number, 3)
    let viewer = Viewer(), line = viewer.line(terminals)
    XCTAssertFalse(line.open(0, cols: 80, rows: 24, isNamed: true))
    wait("the one from before is shown again") { viewer.lock.withLock { viewer.isLive && viewer.number == 3 } }
    line.close(heard: nil)
    terminals.close(3)
  }

  func testTerminalRunsCommandsAndReplays() {
    let terminal = Terminal(), seen = expectation(description: "output"), replayed = expectation(description: "replay")
    seen.assertForOverFulfill = false; replayed.assertForOverFulfill = false
    var output = Data()
    terminal.attach(cols: 77, rows: 20) { output += $0; if String(decoding: output, as: UTF8.self).contains("size=20 77") { seen.fulfill() } }
    terminal.write(Data("echo size=$(stty size)\n".utf8))
    wait(for: [seen], timeout: 10)
    terminal.detach()
    terminal.attach(cols: 77, rows: 20) { if String(decoding: $0, as: UTF8.self).contains("size=20 77") { replayed.fulfill() } }
    wait(for: [replayed], timeout: 5)
    terminal.write(Data("exit\n".utf8))
  }
}
