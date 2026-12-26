import Foundation

/// Measured on an M5 with dense text. Sharpness is in quantizer steps, where lower is sharper, and costs are in bytes per pixel at the roughest one.
struct Measured {
  let sharpest, sharpestMoving, readable: Int
  let newContent, sharpening: Double
  /// So many steps sharper make a frame about twice as big.
  let doubling: Double
  /// The share of a frame's size that the next one costs again at the same sharpness, although nothing changed.
  let settling: Double
  /// Below so many kbps, scaled pictures with fewer pixels cost less than the Mac's own. In H.264 they never do, because scrolling them takes too much.
  let slow: Double
}

extension VideoCodec {
  var measured: Measured {
    switch self {
    case .h264: Measured(sharpest: 26, sharpestMoving: 30, readable: 36, newContent: 0.0157, sharpening: 0.024, doubling: 8.7, settling: 0, slow: 0)
    case .hevc: Measured(sharpest: 26, sharpestMoving: 30, readable: 37, newContent: 0.0141, sharpening: 0.0197, doubling: 8.3, settling: 0.65, slow: 2000)
    }
  }
}

/// A big change goes out rough at once, and the still frames after it sharpen it.
public final class Pacer {
  static let roughest = 51 // for both codecs
  // Milliseconds of the link one frame may fill.
  private static let movingBudget = 35.0, stillBudget = 50.0, maxBacklog = 15.0

  private let lock = NSLock()
  private var rate = 125.0 // bytes per ms
  private var backlog = 0.0, backlogAt = 0.0
  private var pixels = 0.0
  private var changed = 0.0, lastMove = -Double.infinity
  private var shown = roughest // quality of the picture now on the other device
  private var measured = VideoCodec.h264.measured
  private var contentCost = VideoCodec.h264.measured.newContent, detailCost = VideoCodec.h264.measured.sharpening
  private var unsettled = 0.0 // bytes per pixel that the next frame costs on top at the same sharpness
  private var isUneven = false // a small part changed and is rougher than `shown`, which the rest keeps
  private var isSlow = false, turning: Double? // since when the link has looked the other way
  /// Comes on the encoder's thread, which must not wait.
  var onSlow: (Bool) -> Void = { _ in }
  private var asked: (quality: Int, from: Int, changed: Double, pixels: Double, unsettled: Double)?

  public init() {}

  func use(_ codec: VideoCodec) {
    lock.withLock {
      measured = codec.measured
      (contentCost, detailCost, unsettled) = (measured.newContent, measured.sharpening, 0)
    }
  }

  func setRate(kbps: Double, now: Double = nowMs()) {
    lock.withLock { rate = max(kbps, 30) / 8 }
    judge(now)
  }

  /// WebRTC starts low on every link and dips now and then, and each switch costs a complete picture.
  private func judge(_ now: Double) {
    let news: Bool? = lock.withLock {
      guard isSlow ? rate * 8 >= measured.slow * 1.5 : rate * 8 < measured.slow else { turning = nil; return nil }
      let since = turning ?? now
      turning = since
      guard now - since >= (isSlow ? 5000 : 1000) else { return nil }
      (isSlow, turning) = (!isSlow, nil)
      return isSlow
    }
    if let news { onSlow(news) }
  }

  /// Share of the picture (0...1) that differs from the last frame. Adds up until a frame is encoded.
  func note(changed share: Double) { lock.withLock { changed = min(1, changed + share) } }

  var isSharp: Bool { lock.withLock { changed == 0 && shown <= measured.sharpest && !isUneven } }

  /// The picture can be read already, and one step sharper would hold up the answer to the next key.
  var isPolishing: Bool {
    lock.withLock {
      changed == 0 && !isUneven && shown > measured.sharpest && shown <= measured.readable
        && detailCost * (size(shown - 1) - size(shown)) * pixels > Self.movingBudget * rate
    }
  }

  /// Milliseconds until the link has room for another frame.
  func wait(now: Double) -> Double {
    lock.withLock { drain(now); return max(0, backlog / rate - Self.maxBacklog) }
  }

  func nextQuality(pixels: Double, now: Double) -> Int {
    judge(now)
    return lock.withLock {
      self.pixels = pixels
      let isStill = changed == 0
      // Already sharp: the roughest quality costs next to nothing and changes nothing.
      if isStill && shown <= measured.sharpest && !isUneven { return Self.roughest }
      // After a pause we cannot know what is coming, so expect a completely new picture.
      if !isStill && now - lastMove > 100 { contentCost = measured.newContent }
      if changed > 0.3 { detailCost = measured.sharpening }
      let budget = (isStill ? Self.stillBudget : Self.movingBudget) * rate / pixels
      let next = isUneven && shown <= measured.readable ? shown : shown - 1
      let range = isStill ? measured.sharpest...max(measured.sharpest, next) : measured.sharpestMoving...Self.roughest
      let quality = range.first {
        // The encoder works on the whole picture, so parts that stand still get sharpened, and paid for, too.
        changed * contentCost * size($0) + detailCost * max(0, size($0) - size(shown)) + (isStill ? 0 : settling(at: $0)) <= budget
      } ?? range.upperBound
      asked = (quality, shown, changed, pixels, settling(at: quality))
      if !isStill { lastMove = now }
      isUneven = measured.settling > 0 && !isStill && changed < 0.1 && quality > shown
      if !isUneven { shown = quality }
      changed = 0
      return quality
    }
  }

  func sent(bytes: Int, isKey: Bool, now: Double) {
    lock.withLock {
      drain(now)
      backlog += Double(bytes)
      guard let asked, !isKey else { return }
      self.asked = nil
      let cost = Double(bytes) / asked.pixels, sharpened = max(0, size(asked.quality) - size(asked.from))
      unsettled = measured.settling * max(0, cost - asked.changed * contentCost * size(asked.quality))
      if asked.changed == 0 {
        if sharpened > 0 { detailCost = (detailCost + cost / sharpened) / 2 }
      } else {
        let seen = max(0, cost - detailCost * sharpened - asked.unsettled) / (asked.changed * size(asked.quality))
        contentCost = min(measured.newContent, (contentCost + seen) / 2)
      }
    }
  }

  /// Frame size relative to the roughest quality.
  private func size(_ quality: Int) -> Double { pow(2, Double(Self.roughest - quality) / measured.doubling) }

  /// Halves with about every two steps rougher (measured).
  private func settling(at quality: Int) -> Double { unsettled * pow(2, -Double(max(0, quality - shown)) / 2) }

  private func drain(_ now: Double) {
    backlog = max(0, backlog - (now - backlogAt) * rate)
    backlogAt = now
  }
}

/// Milliseconds on a clock that never jumps.
public func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
