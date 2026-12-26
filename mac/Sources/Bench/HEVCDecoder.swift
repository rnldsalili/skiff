import SkiffCore
import VideoToolbox
import WebRTC

/// Stands in for an Android device that can decode HEVC, which WebRTC on the Mac cannot.
final class BothDecoders: NSObject, RTCVideoDecoderFactory {
  private let h264 = RTCVideoDecoderFactoryH264()
  func supportedCodecs() -> [RTCVideoCodecInfo] { [VideoCodec.hevc.info] + h264.supportedCodecs() }
  func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? { info.name == VideoCodec.hevc.info.name ? HEVCDecoder() : h264.createDecoder(info) }
}

final class HEVCDecoder: NSObject, RTCVideoDecoder {
  private var session: VTDecompressionSession?, format: CMFormatDescription?, callback: RTCVideoDecoderCallback?

  func setCallback(_ callback: @escaping RTCVideoDecoderCallback) { self.callback = callback }
  func startDecode(withNumberOfCores cores: Int32) -> Int { 0 }
  func implementationName() -> String { "Bench HEVC" }
  func release() -> Int {
    if let session { VTDecompressionSessionWaitForAsynchronousFrames(session); VTDecompressionSessionInvalidate(session) }
    (session, format) = (nil, nil)
    return 0
  }

  func decode(_ image: RTCEncodedImage, missingFrames: Bool, codecSpecificInfo: RTCCodecSpecificInfo?, renderTimeMs: Int64) -> Int {
    let units = Self.units(image.buffer), sets = units.filter { (32...34).contains($0[$0.startIndex] >> 1 & 63) }
    if sets.count == 3 { start(sets) }
    guard let session, let format else { return -1 }
    var data = Data()
    for unit in units where !(32...34).contains(unit[unit.startIndex] >> 1 & 63) {
      withUnsafeBytes(of: UInt32(unit.count).bigEndian) { data.append(contentsOf: $0) }
      data.append(unit)
    }
    var block: CMBlockBuffer?, sample: CMSampleBuffer?, size = data.count
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    guard let block else { return -1 }
    data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }
    CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
    guard let sample else { return -1 }
    let (tag, time) = (image.rotation, image.timeStamp)
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil) { [callback] status, _, pixels, _, _ in
      guard status == noErr, let pixels else { return }
      let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: tag, timeStampNs: 0)
      frame.timeStamp = Int32(bitPattern: time)
      callback?(frame)
    }
    return status == noErr ? 0 : -1
  }

  private func start(_ sets: [Data]) {
    let bytes = sets.map { [UInt8]($0) }
    var new: CMFormatDescription?
    bytes[0].withUnsafeBufferPointer { a in bytes[1].withUnsafeBufferPointer { b in bytes[2].withUnsafeBufferPointer { c in
      _ = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3, parameterSetPointers: [a.baseAddress!, b.baseAddress!, c.baseAddress!], parameterSetSizes: bytes.map(\.count), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &new)
    } } }
    guard let new, session == nil || !CMFormatDescriptionEqual(new, otherFormatDescription: format) else { return }
    _ = release()
    format = new
    let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    VTDecompressionSessionCreate(allocator: nil, formatDescription: new, decoderSpecification: nil, imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &session)
    if let session { VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
  }

  /// The parts between start codes.
  private static func units(_ data: Data) -> [Data] {
    var starts: [(code: Int, unit: Int)] = [], at = 0
    let bytes = [UInt8](data)
    while at + 3 <= bytes.count {
      guard bytes[at] == 0, bytes[at + 1] == 0, bytes[at + 2] == 1 else { at += 1; continue }
      starts.append((at > 0 && bytes[at - 1] == 0 ? at - 1 : at, at + 3))
      at += 3
    }
    return starts.indices.map { Data(bytes[starts[$0].unit..<($0 + 1 < starts.count ? starts[$0 + 1].code : bytes.count)]) }.filter { !$0.isEmpty }
  }
}
