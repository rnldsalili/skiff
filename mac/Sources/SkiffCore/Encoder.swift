import Foundation
import VideoToolbox
import WebRTC

/// H.264 through Apple's low-latency encoder mode, which WebRTC's built-in encoder does not turn on.
public final class LowLatencyEncoder: NSObject, RTCVideoEncoder {
  private var session: VTCompressionSession?
  private var callback: RTCVideoEncoderCallback?
  private var width: Int32 = 0, height: Int32 = 0
  private let pacer: Pacer
  init(pacer: Pacer) { self.pacer = pacer }

  public func setCallback(_ callback: RTCVideoEncoderCallback?) { self.callback = callback }
  public func implementationName() -> String { "Skiff VideoToolbox" }
  /// nil keeps the picture size fixed: on a slow link we lose frames per second, not readable text.
  public func scalingSettings() -> RTCVideoEncoderQpThresholds? { nil }
  public var resolutionAlignment: Int { 2 }
  public var applyAlignmentToAllSimulcastLayers: Bool { false }
  public var supportsNativeHandle: Bool { true }

  public func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
    _ = release()
    width = Int32(settings.width); height = Int32(settings.height)
    let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
    let status = VTCompressionSessionCreate(
      allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
      imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
      compressionSessionOut: &session)
    guard status == noErr, let session else { return -1 }
    let properties: [CFString: Any] = [
      kVTCompressionPropertyKey_RealTime: true,
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_ConstrainedHigh_AutoLevel,
      kVTCompressionPropertyKey_ExpectedFrameRate: 60,
      kVTCompressionPropertyKey_AverageBitRate: 100_000_000, // out of the way: Pacer sets the quality of every frame
      kVTCompressionPropertyKey_MaxKeyFrameInterval: 1_000_000, // only when the other device asks for one
      kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
      kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
      kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ]
    guard VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr else { return -1 }
    _ = setBitrate(settings.startBitrate, framerate: 60)
    return VTCompressionSessionPrepareToEncodeFrames(session) == noErr ? 0 : -1
  }

  public func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
    if trace { print("    rate", bitrateKbit, framerate) }
    pacer.setRate(kbps: Double(bitrateKbit))
    return 0
  }

  public func encode(_ frame: RTCVideoFrame, codecSpecificInfo: RTCCodecSpecificInfo?, frameTypes: [NSNumber]) -> Int {
    guard let session, let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return -1 }
    let wantsKey = frameTypes.contains { $0.uintValue == RTCFrameType.videoFrameKey.rawValue }
    if wantsKey { pacer.note(changed: 1) } // a complete picture starts rough, so it needs sharpening again
    let quality = pacer.nextQuality(pixels: Double(width) * Double(height), now: nowMs())
    let options: [CFString: Any] = [kVTEncodeFrameOptionKey_ForceKeyFrame: wantsKey, kVTEncodeFrameOptionKey_BaseFrameQP: quality]
    let started = Date().timeIntervalSince1970
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: pixels, presentationTimeStamp: CMTime(value: frame.timeStampNs, timescale: 1_000_000_000),
      duration: .invalid, frameProperties: options as CFDictionary, infoFlagsOut: nil
    ) { [callback, pacer, width, height] status, _, sample in
      guard status == noErr, let sample, let (data, isKey) = annexB(sample) else { return } // the encoder skipped it
      pacer.sent(bytes: data.count, isKey: isKey, now: nowMs())
      let image = RTCEncodedImage()
      image.buffer = data
      image.encodedWidth = width; image.encodedHeight = height
      image.timeStamp = UInt32(bitPattern: frame.timeStamp)
      image.captureTimeMs = frame.timeStampNs / 1_000_000
      image.encodeStartMs = Int64(started * 1000); image.encodeFinishMs = Int64(Date().timeIntervalSince1970 * 1000)
      image.rotation = frame.rotation
      image.frameType = isKey ? .videoFrameKey : .videoFrameDelta
      image.contentType = .screenshare
      if trace { print(String(format: "    enc %.0f %@ %d B q%d %.1f ms", started * 1000, isKey ? "KEY" : "p", data.count, quality, (Date().timeIntervalSince1970 - started) * 1000)) }
      let info = RTCCodecSpecificInfoH264()
      info.packetizationMode = .nonInterleaved
      _ = callback?(image, info)
    }
    return status == noErr ? 0 : -1
  }

  public func release() -> Int {
    if let session {
      VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
      VTCompressionSessionInvalidate(session)
    }
    session = nil
    return 0
  }
}

/// Set TRACE=1 to print every message and frame.
let trace = ProcessInfo.processInfo.environment["TRACE"] != nil

/// VideoToolbox writes length-prefixed units; WebRTC wants start codes, with the parameter sets before each key frame.
private func annexB(_ sample: CMSampleBuffer) -> (Data, Bool)? {
  guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
  let start: [UInt8] = [0, 0, 0, 1]
  let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
  let isKey = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
  var out = Data(capacity: CMBlockBufferGetDataLength(block) + 128)
  if isKey {
    for index in 0..<2 {
      var pointer: UnsafePointer<UInt8>?, size = 0
      guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
        format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer else { return nil }
      out.append(contentsOf: start); out.append(pointer, count: size)
    }
  }
  var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
  guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes) == noErr else { return nil }
  var at = 0
  while at + 4 <= bytes.count {
    let size = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
    guard size > 0, at + 4 + size <= bytes.count else { return nil }
    out.append(contentsOf: start); out.append(contentsOf: bytes[at + 4..<at + 4 + size])
    at += 4 + size
  }
  return (out, isKey)
}

public final class EncoderFactory: NSObject, RTCVideoEncoderFactory {
  /// Constrained High, level 5.2: 4096 by 2304 pixels at 56 frames per second.
  public static let codec = RTCVideoCodecInfo(
    name: "H264", parameters: ["profile-level-id": "640c34", "packetization-mode": "1", "level-asymmetry-allowed": "1"])
  private let pacer: Pacer
  public init(pacer: Pacer) { self.pacer = pacer }
  public func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? { LowLatencyEncoder(pacer: pacer) }
  public func supportedCodecs() -> [RTCVideoCodecInfo] { [Self.codec] }
}
