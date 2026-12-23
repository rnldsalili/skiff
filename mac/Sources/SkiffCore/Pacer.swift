import Foundation

/// Decides how rough each frame must be so that nothing ever waits in line.
/// A big change goes out rough at once, and the following still frames sharpen it.
/// Shared by the feed, which asks when it may send, and the encoder, which asks for a quality and reports sizes.
public final class Pacer {
  static let sharpest = 26, sharpestMoving = 30, readable = 36, roughest = 51 // H.264 quantizer steps: lower is sharper
  // Milliseconds of the link one frame may fill.
  private static let movingBudget = 35.0, stillBudget = 50.0, maxBacklog = 15.0
  // Bytes per pixel at the roughest quality, measured on an M5 with dense text.
  private static let newContent = 0.0157, sharpening = 0.024

  private let lock = NSLock()
  private var rate = 125.0 // bytes per ms
  private var backlog = 0.0, backlogAt = 0.0
  private var pixels = 0.0 // of the last frame
  private var changed = 0.0, lastMove = -Double.infinity
  private var shown = roughest // quality of the picture now on the other device
  private var contentCost = newContent, detailCost = sharpening // learned as frames are encoded
  private var asked: (quality: Int, from: Int, changed: Double, pixels: Double)?

  public init() {}

  func setRate(kbps: Double) { lock.withLock { rate = max(kbps, 30) / 8 } }

  /// Share of the picture (0...1) that differs from the last frame. Adds up until a frame is encoded.
  func note(changed share: Double) { lock.withLock { changed = min(1, changed + share) } }

  var isSharp: Bool { lock.withLock { changed == 0 && shown <= Self.sharpest } }

  /// Whether the still picture can be read already, and one step sharper would hold up the answer to the next key on this link.
  var isPolishing: Bool {
    lock.withLock {
      changed == 0 && shown > Self.sharpest && shown <= Self.readable
        && detailCost * (size(shown - 1) - size(shown)) * pixels > Self.movingBudget * rate
    }
  }

  /// Milliseconds until the link has room for another frame.
  func wait(now: Double) -> Double {
    lock.withLock { drain(now); return max(0, backlog / rate - Self.maxBacklog) }
  }

  func nextQuality(pixels: Double, now: Double) -> Int {
    lock.withLock {
      self.pixels = pixels
      let isStill = changed == 0
      // Already sharp: the roughest quality costs next to nothing and changes nothing.
      if isStill && shown <= Self.sharpest { return Self.roughest }
      // After a pause we cannot know what is coming, so expect a completely new picture.
      if !isStill && now - lastMove > 100 { contentCost = Self.newContent }
      if changed > 0.3 { detailCost = Self.sharpening }
      let budget = (isStill ? Self.stillBudget : Self.movingBudget) * rate / pixels
      let range = isStill ? Self.sharpest...max(Self.sharpest, shown - 1) : Self.sharpestMoving...Self.roughest
      let quality = range.first {
        // The encoder works on the whole picture, so parts that stand still get sharpened, and paid for, too.
        changed * contentCost * size($0) + detailCost * max(0, size($0) - size(shown)) <= budget
      } ?? range.upperBound
      asked = (quality, shown, changed, pixels)
      if !isStill { lastMove = now }
      changed = 0
      shown = quality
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
      if asked.changed == 0 {
        if sharpened > 0 { detailCost = (detailCost + cost / sharpened) / 2 }
      } else {
        let seen = max(0, cost - detailCost * sharpened) / (asked.changed * size(asked.quality))
        contentCost = min(Self.newContent, (contentCost + seen) / 2)
      }
    }
  }

  /// Frame size relative to the roughest quality. Doubles about every 8.7 steps (measured).
  private func size(_ quality: Int) -> Double { pow(2, Double(Self.roughest - quality) / 8.7) }

  private func drain(_ now: Double) {
    backlog = max(0, backlog - (now - backlogAt) * rate)
    backlogAt = now
  }
}

/// Milliseconds on a clock that never jumps.
public func nowMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
