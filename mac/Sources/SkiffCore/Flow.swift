import Foundation

/// What WebRTC crams into the network for a file or a website delays the picture and every key as well.
/// So this only lets out as much as arrives without a wait, like the background transfers of RFC 6817.
public final class Flow {
  /// The bytes on one channel, whose other end keeps saying how many it got.
  public final class Lane {
    fileprivate var sent: Int64 = 0, got: Int64 = 0, marks: [(end: Int64, at: Double)] = []
    public init() {}
  }

  static let least = 8_192.0, most = 4_194_304.0
  private static let patience = 20.0 // ms that this may add to the way there
  private let lock = NSLock()
  // Only with the lock:
  private(set) var window = 32_768.0
  private var underway: Int64 = 0, usual = Double.infinity, isStarting = true, isFull = false, lastCut = 0.0, lows: [Double] = [], lastUse = -Double.infinity, lastTake = -Double.infinity

  public init() {}

  /// Small on a slow line, where a key would have to wait for a whole one.
  public var piece: Int { lock.withLock { min(max(Int(window / 8), 2_048), 16_384) } }

  /// The user is moving or typing something. A slow line has no room for more than what they see of that.
  public func makeRoom(now: Double = nowMs()) { lock.withLock { lastUse = now } }

  /// False if it has to wait.
  public func take(_ count: Int, on lane: Lane, now: Double = nowMs()) -> Bool {
    lock.withLock {
      guard underway == 0 || Double(underway) + Double(count) <= window else { isFull = true; return false }
      if now - lastUse < 500, !isStarting, window < 65_536, now - lastTake < 250 { return false }
      lastTake = now
      underway += Int64(count)
      lane.sent += Int64(count)
      lane.marks.append((lane.sent, now))
      return true
    }
  }

  public func got(_ total: Int64, on lane: Lane, now: Double = nowMs()) {
    lock.withLock {
      guard total > lane.got, total <= lane.sent else { return }
      let news = total - lane.got
      lane.got = total
      underway -= news
      let done = lane.marks.prefix { $0.end <= total }
      lane.marks.removeFirst(done.count)
      guard let delay = done.last.map({ now - $0.at }) else { return }
      usual = min(usual, delay)
      lows = window <= Self.least ? lows + [delay] : []
      if lows.count == 8 { (usual, lows) = (lows.min()!, []) } // so little can't be what fills the line, so the way got longer
      let wait = delay - usual
      if wait > Self.patience / 2 { isStarting = false }
      if wait > Self.patience * 2 {
        if now - lastCut > delay { (window, lastCut) = (window / 2, now) }
      } else if isFull {
        window += isStarting ? Double(news) : 16_384 * (Self.patience - wait) / Self.patience * Double(news) / window
      }
      window = min(max(window, Self.least), Self.most)
      if window > Double(underway) + 16_384 { isFull = false }
    }
  }

  /// What was underway on a closed channel never gets an answer.
  public func end(_ lane: Lane) {
    lock.withLock {
      underway -= lane.sent - lane.got
      lane.got = lane.sent
      lane.marks = []
    }
  }
}
