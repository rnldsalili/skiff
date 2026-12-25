import XCTest
@testable import SkiffCore

final class TouchTests: XCTestCase {
  private final class Screen: Outline {
    var answer = Aim.exact, wait = 0.0, place: TextPlace?
    let lock = NSLock()
    private(set) var aims = 0, looks = 0
    func aim(at point: CGPoint, reach: Double) -> Aim { lock.withLock { aims += 1 }; Thread.sleep(forTimeInterval: wait); return answer }
    func text() -> TextPlace? { lock.withLock { looks += 1; return place } }
  }

  private let screen = Screen(), here = CGPoint(x: 10, y: 10), button = CGPoint(x: 20, y: 10)
  private lazy var touch = Touch(outline: screen)

  private func tap(_ point: CGPoint, aimsFirst: Bool = true, isTap: Bool = true, clicks: Int = 1) -> CGPoint {
    if aimsFirst { touch.aim(at: point, reach: 12); usleep(30_000) }
    let spot = touch.down(at: point, isTap: isTap, clicks: clicks, number: 7)
    XCTAssertEqual(touch.up(at: point), isTap ? spot : point, "it goes up where it went down")
    return spot
  }

  func testATapGoesToTheButtonNextToIt() {
    screen.answer = Aim(landing: button, isOnControl: true)
    var told: [CGPoint] = []
    touch.onLanding = { point, number in told.append(point); XCTAssertEqual(number, 7) }
    XCTAssertEqual(tap(here), here, "off until the phone asks for it")
    touch.set(true)
    XCTAssertEqual(tap(here), button)
    XCTAssertEqual(tap(here, clicks: 2), button, "a double tap stays on one spot")
    XCTAssertEqual(tap(CGPoint(x: 11, y: 10), aimsFirst: false), CGPoint(x: 11, y: 10), "nobody looked around there")
    XCTAssertEqual(tap(here, isTap: false), here, "a drag, a pen and a mouse are exact")
    touch.set(false)
    XCTAssertEqual(tap(here), here)
    XCTAssertEqual(told, [button, button])
  }

  func testTheSecondTapOfTwoIsAsExactAsTheFirst() {
    touch.set(true)
    XCTAssertEqual(tap(here), here)
    screen.answer = Aim(landing: button, isOnControl: true)
    XCTAssertEqual(tap(here, clicks: 2), here)
  }

  func testNoClickWaitsForASlowApp() {
    touch.set(true)
    (screen.answer, screen.wait) = (Aim(landing: button, isOnControl: true), 0.5)
    touch.aim(at: here, reach: 12)
    let began = nowMs()
    XCTAssertEqual(touch.down(at: here, isTap: true, clicks: 1, number: 1), here)
    XCTAssertLessThan(nowMs() - began, 20)
  }

  private func texts(_ body: () -> Void, for seconds: Double) -> [(place: CGRect, isTapped: Bool)] {
    let lock = NSLock()
    var all: [(CGRect, Bool)] = []
    touch.onText = { place, isTapped in lock.withLock { all.append((place, isTapped)) } }
    body()
    Thread.sleep(forTimeInterval: seconds)
    return lock.withLock { all }
  }

  func testOnlyATapIntoTextOpensTheKeyboard() {
    touch.set(true)
    let field = CGRect(x: 0, y: 0, width: 100, height: 20), caret = CGRect(x: 40, y: 2, width: 1, height: 16)
    screen.place = TextPlace(field: field, caret: caret)
    let tapped = texts({ _ = tap(here) }, for: 0.2)
    XCTAssertEqual(tapped.map(\.place), [caret])
    XCTAssertEqual(tapped.map(\.isTapped), [true])
    XCTAssertTrue(texts({ _ = tap(CGPoint(x: 10, y: 200)) }, for: 1.2).isEmpty, "the keyboard is somewhere else")
    XCTAssertTrue(texts({ _ = tap(here, isTap: false) }, for: 0.2).isEmpty)
    screen.answer = Aim(landing: nil, isOnControl: true)
    XCTAssertTrue(texts({ _ = tap(here) }, for: 0.2).isEmpty, "a button inside the field")
  }

  func testTypingTellsWhereTheTextIsWithoutAskingForEveryLetter() {
    touch.set(true)
    let field = CGRect(x: 0, y: 0, width: 100, height: 20)
    screen.place = TextPlace(field: field, caret: nil)
    let typed = texts({ for _ in 0..<40 { touch.typed(); usleep(5000) } }, for: 1)
    XCTAssertEqual(typed.map(\.place), [field], "once, because it didn’t move")
    XCTAssertEqual(typed.map(\.isTapped), [false])
    XCTAssertLessThan(screen.looks, 7)
    touch.set(false)
    let before = screen.looks
    touch.typed()
    usleep(200_000)
    XCTAssertEqual(screen.looks, before)
  }

  func testTheNearestOnlyCountsIfItIsClear() {
    XCTAssertEqual(Aim.nearest([9, 3, 20], reach: 12), 1)
    XCTAssertNil(Aim.nearest([5, 6], reach: 12), "Save or Don’t Save?")
    XCTAssertNil(Aim.nearest([13], reach: 12))
    XCTAssertNil(Aim.nearest([], reach: 12))
    XCTAssertEqual(SystemOutline.distance(from: CGPoint(x: 0, y: 0), to: CGRect(x: 3, y: 4, width: 9, height: 9)), 5)
    XCTAssertNil(SystemOutline.distance(from: CGPoint(x: 5, y: 5), to: CGRect(x: 3, y: 4, width: 9, height: 9)))
    XCTAssertEqual(SystemOutline.inside(CGRect(x: 10, y: 10, width: 60, height: 9), near: CGPoint(x: 0, y: 0)), CGPoint(x: 15, y: 13))
    XCTAssertFalse(SystemOutline.isPlausible(CGRect(x: 0, y: 0, width: 1, height: 0), in: CGRect(x: 0, y: 0, width: 50, height: 20)))
    XCTAssertFalse(SystemOutline.isPlausible(CGRect(x: 0, y: 900, width: 1, height: 14), in: CGRect(x: 0, y: 0, width: 50, height: 20)))
  }
}
