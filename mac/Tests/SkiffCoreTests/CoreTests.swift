import AppKit
import XCTest
@testable import SkiffCore

final class CoreTests: XCTestCase {
  let pairing = Pairing(url: "wss://example.test", secret: Data(0..<32))

  /// The same values are checked in the Android tests, which proves both sides agree.
  func testPairingMatchesAndroid() throws {
    XCTAssertEqual(pairing.room, "b9522effed6db2bb2af305d35c76e2a0ca52a03b243b87ee44922937dbf73a7a")
    let sealed = try pairing.seal(Data("hi".utf8), from: "mac")
    XCTAssertEqual(pairing.open(sealed, from: "mac"), Data("hi".utf8))
    XCTAssertNil(pairing.open(sealed, from: "phone"), "a message sent back to its sender must not open")
    XCTAssertNil(pairing.open("AAAA" + sealed.dropFirst(4), from: "mac"))
    XCTAssertEqual(Pairing(code: " \(pairing.code)\n")?.room, pairing.room)
    let secret = pairing.secret.base64EncodedString()
    for bad in ["", "https://example.com", "skiff1|wss://a|AAAA", "skiff1|javascript:x|\(secret)", "skiff1|wss://|\(secret)", "skiff2|wss://a|\(secret)"] { XCTAssertNil(Pairing(code: bad), bad) }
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

  func testPacerSendsRoughThenSharpens() {
    let pacer = Pacer(), pixels = 1080.0 * 2280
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
