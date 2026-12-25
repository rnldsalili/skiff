import XCTest
@testable import SkiffCore

final class PhoneDisplayTests: XCTestCase {
  func testOnlyRealShapesBecomeADisplay() {
    XCTAssertEqual(PhoneDisplay.size(601.9, 1101), CGSize(width: 600, height: 1100))
    for (width, height) in [(nil, 600), (600, nil), (.nan, 600), (600, .infinity), (-600, 600), (1, 600), (600, 50_000)] as [(Double?, Double?)] { XCTAssertNil(PhoneDisplay.size(width, height)) }
    XCTAssertEqual(PhoneDisplay.place(beside: [CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 1512, y: -200, width: 1280, height: 720), CGRect(x: -800, y: 0, width: 800, height: 600)]), CGPoint(x: 2792, y: -200))
    XCTAssertEqual(PhoneDisplay.place(beside: []), .zero, "a Mac without a monitor")
  }
}
