import AppKit
import ScreenCaptureKit

/// Captures the main display. macOS only delivers an image when something changed, so a still screen costs nothing.
final class Screen: NSObject, SCStreamOutput, SCStreamDelegate {
  private let onImage: (CVPixelBuffer, Double, [CGRect]?) -> Void
  private let onSize: (CGSize, Double) -> Void
  private let queue = DispatchQueue(label: "skiff.capture", qos: .userInteractive)
  private var stream: SCStream?, observer: NSObjectProtocol?, running: Task<Void, Never>?
  private var scale = 1.0

  init(onSize: @escaping (CGSize, Double) -> Void, onImage: @escaping (CVPixelBuffer, Double, [CGRect]?) -> Void) {
    (self.onSize, self.onImage) = (onSize, onImage)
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
    guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first
    else { throw CocoaError(.featureUnsupported) }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    scale = Double(filter.pointPixelScale)
    let config = SCStreamConfiguration()
    config.width = Int(filter.contentRect.width * scale)
    config.height = Int(filter.contentRect.height * scale)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.colorSpaceName = CGColorSpace.sRGB
    config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    config.queueDepth = 5 // the feed holds on to one
    config.showsCursor = false // the other device draws its own, without waiting for us
    let stream = SCStream(filter: filter, configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    try Task.checkCancellation()
    self.stream = stream
    onSize(filter.contentRect.size, scale)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
    guard info?[.status] as? Int == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer else { return }
    let dirty = (info?[.dirtyRects] as? [CFDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
    onImage(image, scale, dirty)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    Task { @MainActor in if self.stream === stream { self.restart() } }
  }
}
