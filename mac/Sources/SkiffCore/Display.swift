import AppKit

/// One of this Mac's displays. The other device counts from the top left corner of the one it shows; macOS counts from the main display's.
public struct Display: Equatable {
  public let id: Int, name: String, frame: CGRect, scale: Double
  public init(id: Int, name: String, frame: CGRect, scale: Double) { (self.id, self.name, self.frame, self.scale) = (id, name, frame, scale) }

  /// Positions off the display are pulled back to its edge.
  func global(x: Double, y: Double) -> CGPoint {
    func keep(_ value: Double, _ size: Double) -> Double { value.isFinite ? min(max(value, 0), max(size - 1, 0)) : 0 }
    return CGPoint(x: frame.minX + keep(x, frame.width), y: frame.minY + keep(y, frame.height))
  }

  func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - frame.minX, y: point.y - frame.minY) }
  func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -frame.minX, dy: -frame.minY) }

  /// The one asked for, or the main one if that was unplugged.
  static func pick(_ id: Int?, from displays: [Display]) -> Display? { displays.first { $0.id == id } ?? displays.first }

  /// The main display comes first.
  @MainActor static var all: [Display] {
    NSScreen.screens.map { Display(id: $0.displayID, name: $0.localizedName, frame: CGDisplayBounds(CGDirectDisplayID($0.displayID)), scale: $0.backingScaleFactor) }
  }
}

extension NSScreen {
  var displayID: Int { (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0 }
}
