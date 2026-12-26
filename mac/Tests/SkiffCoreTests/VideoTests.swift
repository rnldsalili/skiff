import CoreVideo
import WebRTC
import XCTest
@testable import SkiffCore

final class VideoTests: XCTestCase {
  private static let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

  private final class Offers: NSObject, RTCVideoEncoderFactory {
    let codecs: [VideoCodec]
    init(_ codecs: [VideoCodec]) { self.codecs = codecs }
    func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? { nil }
    func supportedCodecs() -> [RTCVideoCodecInfo] { codecs.map(\.info) }
  }

  private final class Accepts: NSObject, RTCVideoDecoderFactory {
    let codecs: [VideoCodec]
    init(_ codecs: [VideoCodec]) { self.codecs = codecs }
    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? { nil }
    func supportedCodecs() -> [RTCVideoCodecInfo] { codecs.map(\.info) }
  }

  private func requireHEVC() throws { try XCTSkipUnless(VideoCodec.encodable.contains(.hevc), "this Mac has no low-latency HEVC encoder") }

  private func types(_ data: Data, _ codec: VideoCodec) -> [UInt8] {
    let bytes = [UInt8](data)
    return bytes.indices.dropLast(4).filter { bytes[$0..<$0 + 4].elementsEqual([0, 0, 0, 1]) }.map { codec == .hevc ? bytes[$0 + 4] >> 1 & 63 : bytes[$0 + 4] & 31 }
  }

  func testKeyFramesCarryTheirParameterSets() throws {
    try requireHEVC()
    for (codec, sets, key) in [(VideoCodec.h264, [7, 8] as [UInt8], [5] as Set<UInt8>), (.hevc, [32, 33, 34], [19, 20])] {
      let encoder = LowLatencyEncoder(codec, pacer: Pacer()), settings = RTCVideoEncoderSettings()
      (settings.width, settings.height, settings.startBitrate) = (640, 480, 5000)
      var images: [RTCEncodedImage] = []
      let arrived = expectation(description: "frames"); arrived.expectedFulfillmentCount = 3
      encoder.setCallback { image, _ in images.append(image); arrived.fulfill(); return true }
      XCTAssertEqual(encoder.startEncode(with: settings, numberOfCores: 1), 0)
      var pixels: CVPixelBuffer?
      CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
      for (n, type) in [RTCFrameType.videoFrameKey, .videoFrameDelta, .videoFrameKey].enumerated() {
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels!), rotation: ._270, timeStampNs: Int64(n) * 16_000_000)
        XCTAssertEqual(encoder.encode(frame, codecSpecificInfo: nil, frameTypes: [NSNumber(value: type.rawValue)]), 0)
      }
      wait(for: [arrived], timeout: 5)
      _ = encoder.release()
      XCTAssertEqual(images.map(\.frameType), [.videoFrameKey, .videoFrameDelta, .videoFrameKey])
      XCTAssertTrue(images.allSatisfy { $0.rotation == ._270 }, "this is how the viewport's number travels")
      for image in [images[0], images[2]] {
        let found = types(image.buffer, codec)
        XCTAssertEqual(Array(found.prefix(sets.count)), sets)
        XCTAssertFalse(key.isDisjoint(with: found))
      }
      XCTAssertTrue(Set(types(images[1].buffer, codec)).isDisjoint(with: key.union(sets)))
    }
  }

  /// What the Mac sends after both sides agreed, best first.
  private func agreed(mac: RTCVideoEncoderFactory, other: [VideoCodec]) async throws -> [String] {
    let sending = RTCPeerConnectionFactory(encoderFactory: mac, decoderFactory: nil), receiving = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: Accepts(other))
    let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan
    let from = sending.peerConnection(with: config, constraints: Self.none, delegate: nil)!, to = receiving.peerConnection(with: config, constraints: Self.none, delegate: nil)!
    defer { from.close(); to.close() }
    let uplink = Uplink(from, showing: sending.videoTrack(with: sending.videoSource(forScreenCast: true), trackId: "screen"))
    defer { withExtendedLifetime(uplink) {} }
    let offer = try await from.offer(for: Self.none)
    try await from.setLocalDescription(offer); try await to.setRemoteDescription(offer)
    let answer = try await to.answer(for: Self.none)
    try await to.setLocalDescription(answer); try await from.setRemoteDescription(answer)
    return from.transceivers[0].sender.parameters.codecs.map(\.name).filter { $0.hasPrefix("H26") }
  }

  func testOlderDevicesAndMacsGoOnWithH264() async throws {
    try requireHEVC()
    let new = EncoderFactory(pacer: Pacer())
    let both = try await agreed(mac: new, other: [.hevc, .h264]), swapped = try await agreed(mac: new, other: [.h264, .hevc])
    XCTAssertEqual(both, ["H265", "H264"])
    XCTAssertEqual(swapped.first, "H265")
    let olderDevice = try await agreed(mac: new, other: [.h264]), olderMac = try await agreed(mac: Offers([.h264]), other: [.hevc, .h264])
    XCTAssertEqual(olderDevice, ["H264"])
    XCTAssertEqual(olderMac, ["H264"])
  }
}
