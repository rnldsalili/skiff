import Foundation

/// Which part of the other Mac's screen a window shows, and where the pointer is.
public struct Camera {
  public private(set) var mac = CGSize.zero, room = CGSize.zero // the other Mac's screen and our window, in points
  public private(set) var scale = 1.0 // window points per Mac point
  public private(set) var origin = CGPoint.zero // the Mac point in the top left corner of the window
  public private(set) var pointer = CGPoint.zero
  private var last = CGPoint.zero // where our own pointer was in the window

  public init() {}

  public var isReady: Bool { mac.width > 0 && room.width > 0 && room.height > 0 }
  public var seen: CGRect { CGRect(origin: origin, size: CGSize(width: room.width / scale, height: room.height / scale)) }
  public var fit: Double { min(room.width / mac.width, room.height / mac.height) }

  public mutating func setMac(_ size: CGSize) {
    guard size != mac else { return } // back after a dropped connection: keep the zoom
    mac = size
    showAll()
  }

  public mutating func setRoom(_ size: CGSize) { room = size; showAll() }

  private mutating func showAll() {
    guard isReady else { return }
    scale = fit
    settle()
  }

  public mutating func show(_ area: CGRect) {
    guard isReady, area.width > 0, area.height > 0 else { return }
    scale = max(fit, min(room.width / area.width, room.height / area.height, Self.most))
    origin = area.origin
    settle()
  }

  /// Zooms so that the Mac point under the pointer stays under it.
  public mutating func pinch(_ factor: Double, at focus: CGPoint) {
    guard isReady else { return }
    let spot = CGPoint(x: origin.x + focus.x / scale, y: origin.y + focus.y / scale)
    scale = max(fit, min(scale * factor, Self.most))
    origin = CGPoint(x: spot.x - focus.x / scale, y: spot.y - focus.y / scale)
    settle()
  }

  /// Follows our own pointer. Near an edge the view slides along, and reaches the Mac's edge when the pointer reaches the window's.
  public mutating func point(_ spot: CGPoint) {
    guard isReady else { return }
    let spot = CGPoint(x: min(max(spot.x, 0), room.width), y: min(max(spot.y, 0), room.height))
    origin.x = Self.slide(origin.x, from: last.x, to: spot.x, room: room.width, most: mac.width - room.width / scale)
    origin.y = Self.slide(origin.y, from: last.y, to: spot.y, room: room.height, most: mac.height - room.height / scale)
    last = spot
    settle()
    pointer = CGPoint(x: min(max(origin.x + spot.x / scale, 0), mac.width - 1), y: min(max(origin.y + spot.y / scale, 0), mac.height - 1))
  }

  private static func slide(_ now: Double, from: Double, to: Double, room: Double, most: Double) -> Double {
    let zone = room / 4
    if to > from, to > room - zone { let start = max(from, room - zone); return now + (most - now) * (to - start) / (room - start) }
    if to < from, to < zone { let start = min(from, zone); return now - now * (start - to) / start }
    return now
  }

  private mutating func settle() {
    func keep(_ at: Double, _ mac: Double, _ seen: Double) -> Double { mac <= seen ? (mac - seen) / 2 : min(max(at, 0), mac - seen) }
    origin = CGPoint(x: keep(origin.x, mac.width, room.width / scale), y: keep(origin.y, mac.height, room.height / scale))
    last = CGPoint(x: min(last.x, room.width), y: min(last.y, room.height))
  }

  private static let most = 6.0
}

/// Remembers which part of the Mac each video frame shows. A frame carries only two bits of its request number,
/// so at most three requests may be unanswered at a time.
public struct Views {
  private var areas = [CGRect?](repeating: nil, count: 4), asked = 0, shown = 0

  public init() {}

  public mutating func ask(_ area: CGRect) -> Int? {
    guard asked - shown < 3 else { return nil }
    asked += 1
    areas[asked & 3] = area
    return asked
  }

  /// A new connection never answers the old one's requests.
  public mutating func startOver() { shown = asked }

  public mutating func arrived(_ tag: Int) -> CGRect? {
    shown = asked - ((asked - tag) & 3)
    return areas[tag]
  }
}
