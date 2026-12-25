import CoreImage
import WebRTC

public struct Viewport: Codable, Equatable {
  /// The low two bits travel with each video frame.
  public var id: Int
  /// Mac screen points, origin at the top left. May reach past the screen edges, which show black.
  public var x, y, w, h: Double
  /// In pixels.
  public var pw, ph: Int

  public init(id: Int, x: Double, y: Double, w: Double, h: Double, pw: Int, ph: Int) {
    (self.id, self.x, self.y, self.w, self.h, self.pw, self.ph) = (id, x, y, w, h, pw, ph)
  }

  var isValid: Bool {
    [x, y, w, h].allSatisfy { $0.isFinite && abs($0) < 100_000 } && w >= 1 && h >= 1
      && (64...4096).contains(pw) && (64...4096).contains(ph)
  }
}

public final class ScreenFeed {
  private let capturer: RTCVideoCapturer
  private let output: RTCVideoCapturerDelegate
  private let queue = DispatchQueue(label: "app.skiff.feed", qos: .userInteractive)
  private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false, .highQualityDownsample: true])
  private var pool: CVPixelBufferPool?, poolSize = (0, 0)
  private var latest: CVPixelBuffer?, scale = 1.0, view: Viewport?, isPaused = false, isHidden = false
  private let pacer: Pacer
  private var next: DispatchWorkItem?, lastChange = 0.0, lastInput = -Double.infinity

  public init(output: RTCVideoCapturerDelegate, pacer: Pacer) {
    self.output = output
    self.pacer = pacer
    capturer = RTCVideoCapturer(delegate: output)
  }

  /// `scale` is pixels per point, `dirty` is in pixels.
  public func show(_ image: CVPixelBuffer, scale: Double, dirty: [CGRect]? = nil) {
    queue.async {
      let isFirst = self.latest == nil // macOS reports no changes for the first image
      self.latest = image; self.scale = scale
      guard let view = self.view else { return }
      let seen = CGRect(x: view.x * scale, y: view.y * scale, width: view.w * scale, height: view.h * scale)
      let area = dirty.map { $0.reduce(0) { let part = $1.intersection(seen); return $0 + part.width * part.height } }
      let share = isFirst ? 1 : area.map { $0 / (seen.width * seen.height) } ?? 1
      if share > 0 { self.changed(share) }
    }
  }

  public func look(at view: Viewport) {
    guard view.isValid else { return }
    queue.async { self.view = view; self.changed(1) }
  }

  public func setPaused(_ paused: Bool) {
    queue.async { self.isPaused = paused; paused ? self.next?.cancel() : self.changed(1) }
  }

  /// Straight from macOS, so without the losses of video. `area` is in points, and what lies outside the screen is left out.
  func still(of area: CGRect) -> CGImage? {
    queue.sync {
      guard let latest, [area.minX, area.minY, area.width, area.height].allSatisfy({ $0.isFinite && abs($0) < 100_000 }) else { return nil }
      let whole = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(latest), height: CVPixelBufferGetHeight(latest))
      let part = CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale).integral.intersection(whole)
      guard part.width >= 16, part.height >= 16 else { return nil }
      // Core Image counts y upwards from the bottom.
      let flipped = CGRect(x: part.minX, y: whole.height - part.maxY, width: part.width, height: part.height)
      return context.createCGImage(CIImage(cvPixelBuffer: latest, options: [.colorSpace: NSNull()]), from: flipped, format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: false)
    }
  }

  /// While the other device shows something else entirely, whatever else it looks at.
  func setHidden(_ hidden: Bool) {
    queue.async { self.isHidden = hidden; hidden ? self.next?.cancel() : self.changed(1) }
  }

  public func expectChange() { queue.async { self.lastInput = nowMs() } }

  public func stop() { queue.sync { next?.cancel(); latest = nil; view = nil } }

  private func changed(_ share: Double) {
    guard latest != nil, view != nil else { return }
    pacer.note(changed: share)
    lastChange = nowMs()
    schedule(after: 0)
  }

  private func schedule(after delay: Double) {
    next?.cancel()
    guard !isPaused, !isHidden else { return }
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      let wait = pacer.wait(now: nowMs())
      if wait > 0 { return schedule(after: wait) }
      let calm = nowMs() - lastInput
      if calm < 400, pacer.isPolishing { return schedule(after: 400 - calm) }
      send()
      // Once sharp, one tiny frame per second gives WebRTC something to answer with if the other device asks for a fresh picture.
      let quiet = nowMs() - lastChange
      schedule(after: quiet < 60 ? 70 - quiet : pacer.isSharp ? 1000 : 16)
    }
    next = item
    queue.asyncAfter(deadline: .now() + delay / 1000, execute: item)
  }

  private func send() {
    guard let latest, let view, let pixels = crop(latest, to: view) else { return }
    // WebRTC carries a rotation with every frame. We never rotate, so it tells the other device which viewport this is.
    let tag = RTCVideoRotation(rawValue: (view.id & 3) * 90)!
    let now = Int64(DispatchTime.now().uptimeNanoseconds)
    output.capturer(capturer, didCapture: RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: tag, timeStampNs: now))
  }

  public func preview(_ image: CVPixelBuffer, _ view: Viewport) -> CVPixelBuffer? { queue.sync { crop(image, to: view) } }

  private func crop(_ image: CVPixelBuffer, to view: Viewport) -> CVPixelBuffer? {
    let (width, height) = (view.pw & ~1, view.ph & ~1)
    if pool == nil || poolSize != (width, height) {
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:],
      ]
      pool = nil
      CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
      poolSize = (width, height)
    }
    var out: CVPixelBuffer?
    guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return nil }
    for (key, value) in [
      (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
      (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
      (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
    ] { CVBufferSetAttachment(out, key, value, .shouldPropagate) }
    // Core Image counts y upwards from the bottom.
    let zoom = CGAffineTransform(scaleX: Double(width) / (view.w * scale), y: Double(height) / (view.h * scale))
    let bottom = Double(CVPixelBufferGetHeight(image)) - (view.y + view.h) * scale
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let picture = CIImage(cvPixelBuffer: image, options: [.colorSpace: NSNull()])
      .transformed(by: CGAffineTransform(translationX: -view.x * scale, y: -bottom).concatenating(zoom))
      .composited(over: CIImage(color: .black)).cropped(to: bounds)
    context.render(picture, to: out, bounds: bounds, colorSpace: nil)
    return out
  }
}
