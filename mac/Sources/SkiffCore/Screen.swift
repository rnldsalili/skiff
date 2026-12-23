import AppKit
import ScreenCaptureKit

/// Captures one display. macOS only delivers an image when something changed, so a still screen costs nothing.
final class Screen: NSObject, SCStreamOutput, SCStreamDelegate {
  private let onImage: (CVPixelBuffer, Double, [CGRect]?) -> Void
  private let onDisplay: (_ shown: Display, _ all: [Display]) -> Void
  private let queue = DispatchQueue(label: "app.skiff.capture", qos: .userInteractive)
  private var stream: SCStream?, observer: NSObjectProtocol?, running: Task<Void, Never>?
  private var scale = 1.0, isNew = false // whether the next image is a display's first
  private var wanted: Int?

  init(onDisplay: @escaping (_ shown: Display, _ all: [Display]) -> Void, onImage: @escaping (CVPixelBuffer, Double, [CGRect]?) -> Void) {
    (self.onDisplay, self.onImage) = (onDisplay, onImage)
  }

  @MainActor func start() {
    observer = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.restart() } }
    restart()
  }

  @MainActor func stop() {
    observer.map(NotificationCenter.default.removeObserver)
    observer = nil
    running?.cancel(); running = nil
    let old = stream; stream = nil
    Task { try? await old?.stopCapture() }
  }

  @MainActor func choose(_ id: Int?) {
    wanted = id
    if observer != nil { restart() }
  }

  @MainActor private func restart() {
    let old = stream; stream = nil
    running?.cancel()
    running = Task { @MainActor in
      try? await old?.stopCapture()
      // Locking, sleeping and display changes can all end a capture, so keep trying until it is back.
      while !Task.isCancelled {
        do { return try await open() } catch { NSLog("Skiff: screen capture failed: \(error)") }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  @MainActor private func open() async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let all = Display.all
    guard let display = Display.pick(wanted, from: all), let source = content.displays.first(where: { Int($0.displayID) == display.id })
    else { throw CocoaError(.featureUnsupported) }
    let filter = SCContentFilter(display: source, excludingWindows: [])
    let scale = Double(filter.pointPixelScale)
    let config = SCStreamConfiguration()
    config.width = Int(filter.contentRect.width * scale)
    config.height = Int(filter.contentRect.height * scale)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.colorSpaceName = CGColorSpace.sRGB
    config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    config.queueDepth = 5 // the feed holds on to one
    config.showsCursor = false // the other device draws its own, without waiting for us
    queue.sync { (self.scale, isNew) = (scale, true) }
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    do { try Task.checkCancellation() } catch { try? await stream.stopCapture(); throw error }
    self.stream = stream
    onDisplay(Display(id: display.id, name: display.name, frame: CGRect(origin: display.frame.origin, size: filter.contentRect.size), scale: scale), all)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
    guard info?[.status] as? Int == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer else { return }
    let dirty = isNew ? nil : (info?[.dirtyRects] as? [CFDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
    isNew = false
    onImage(image, scale, dirty)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    Task { @MainActor in if self.stream === stream { self.restart() } }
  }
}
