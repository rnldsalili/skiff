import AVFoundation
import Accelerate
import ScreenCaptureKit

private let pcm = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
private let opus: AVAudioFormat = {
  var description = AudioStreamBasicDescription(
    mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
  return AVAudioFormat(streamDescription: &description)!
}()

/// Turns sound into packets of 20 ms, each behind a counter.
final class SoundEncoder {
  private let converter = AVAudioConverter(from: pcm, to: opus)!
  private var counter: UInt32 = 0, silent = 0

  init() { converter.bitRate = 128_000 }

  func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
    // A second of silence is worth one line of traffic, an hour of it is not.
    silent = Self.isSilent(buffer) ? silent + Int(buffer.frameLength) : 0
    guard silent < 48_000 else { return [] }
    var packets: [Data] = [], isTaken = false
    while true {
      let out = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: converter.maximumOutputPacketSize)
      converter.convert(to: out, error: nil) { _, status in
        status.pointee = isTaken ? .noDataNow : .haveData
        defer { isTaken = true }
        return isTaken ? nil : buffer
      }
      guard out.packetCount > 0 else { return packets }
      packets.append(withUnsafeBytes(of: counter.bigEndian) { Data($0) } + Data(bytes: out.data, count: Int(out.byteLength)))
      counter &+= 1
    }
  }

  private static func isSilent(_ buffer: AVAudioPCMBuffer) -> Bool {
    guard let channels = buffer.floatChannelData else { return false }
    return (0..<Int(buffer.format.channelCount)).allSatisfy { var peak: Float = 0; vDSP_maxmgv(channels[$0], 1, &peak, vDSP_Length(buffer.frameLength)); return peak == 0 }
  }
}

/// Everything this Mac plays, except what Skiff itself plays.
final class Sound: NSObject, SCStreamOutput, SCStreamDelegate {
  private let onPacket: (Data) -> Void, onFailure: () -> Void
  private let isTone: Bool
  private let queue = DispatchQueue(label: "app.skiff.sound", qos: .userInteractive)
  private let encoder = SoundEncoder()
  private var stream: SCStream?, timer: DispatchSourceTimer?, running: Task<Void, Never>?

  init(isTone: Bool, onPacket: @escaping (Data) -> Void, onFailure: @escaping () -> Void) {
    (self.isTone, self.onPacket, self.onFailure) = (isTone, onPacket, onFailure)
  }

  func start() {
    if isTone { return hum() }
    running = Task { @MainActor in
      // Locking, sleeping and display changes can all end a capture, so keep trying until it is back.
      for attempt in 1... {
        do { return try await open() } catch {
          NSLog("Skiff: sound capture failed: \(error)")
          if attempt == 3, !Task.isCancelled { onFailure() }
        }
        try? await Task.sleep(for: .seconds(1))
        if Task.isCancelled { return }
      }
    }
  }

  @MainActor private func open() async throws {
    guard let display = try await SCShareableContent.current.displays.first else { throw CocoaError(.featureUnsupported) }
    let config = SCStreamConfiguration()
    (config.width, config.height) = (2, 2) // a stream needs a picture, but nobody looks at this one
    config.minimumFrameInterval = CMTime(value: 10, timescale: 1)
    config.capturesAudio = true
    config.excludesCurrentProcessAudio = true
    (config.sampleRate, config.channelCount) = (48_000, 2)
    let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
    try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
    try await stream.startCapture()
    if Task.isCancelled { return try await stream.stopCapture() }
    self.stream = stream
  }

  func stop() {
    running?.cancel()
    timer?.cancel()
    let old = stream; stream = nil
    Task { try? await old?.stopCapture() }
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .audio, let format = sample.formatDescription.map(AVAudioFormat.init(cmAudioFormatDescription:)), format == pcm else { return }
    try? sample.withAudioBufferList { list, _ in
      if let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer) { encoder.encode(buffer).forEach(onPacket) }
    }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    Task { @MainActor in if self.stream === stream { self.stream = nil; self.start() } }
  }

  /// 440 Hz, for the demo host.
  private func hum() {
    var at = 0
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(20))
    timer.setEventHandler { [encoder, onPacket] in encoder.encode(Self.tone(from: &at)).forEach(onPacket) }
    timer.resume()
    self.timer = timer
  }

  static func tone(from at: inout Int, frames: Int = 960) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    for frame in 0..<frames {
      let value = sinf(Float(at % 48_000) * 2 * .pi * 440 / 48_000) * 0.2
      for channel in 0..<2 { buffer.floatChannelData![channel][frame] = value }
      at += 1
    }
    return buffer
  }
}

/// Packets may arrive late, twice or never. Late ones are useless: their moment has passed.
struct SoundOrder {
  private var last: UInt32?

  /// The packet without its counter, and how many before it are missing. Nil if it is too late or not a packet.
  mutating func take(_ packet: Data) -> (sound: Data, missing: Int)? {
    guard packet.count > 4 else { return nil }
    let counter = packet.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    let step = last.map { Int(Int32(bitPattern: counter &- $0)) } ?? 1
    // Five seconds back means that the other side started over.
    if step <= 0, step > -250 { return nil }
    last = counter
    return (Data(packet.dropFirst(4)), max(step - 1, 0))
  }
}

final class SoundDecoder {
  private let converter = AVAudioConverter(from: opus, to: pcm)!

  func decode(_ packet: Data) -> AVAudioPCMBuffer? {
    let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: packet.count)
    packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
    (input.packetCount, input.byteLength) = (1, UInt32(packet.count))
    input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
    let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 5760)! // the longest packet Opus knows
    var isTaken = false
    let status = converter.convert(to: out, error: nil) { _, status in
      status.pointee = isTaken ? .noDataNow : .haveData
      defer { isTaken = true }
      return isTaken ? nil : input
    }
    return status != .error && out.frameLength > 0 ? out : nil
  }
}

/// Plays the other Mac's sound a moment late, so that small gaps between packets are not heard.
public final class SoundPlayer {
  private static let early = 3, most = 10 // packets of 20 ms waiting: before we start, and before we skip some to catch up
  private let queue = DispatchQueue(label: "app.skiff.player", qos: .userInteractive)
  private let engine = AVAudioEngine(), node = AVAudioPlayerNode()
  private let decoder = SoundDecoder()
  private var order = SoundOrder(), waiting = 0, isStopped = false, observer: NSObjectProtocol?

  public init() {
    engine.attach(node)
    engine.connect(node, to: engine.mainMixerNode, format: pcm)
    // Headphones that come or go stop the engine.
    observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
      self?.queue.async { self?.node.stop(); self?.waiting = 0 }
    }
  }

  public func play(_ packet: Data) {
    queue.async { [self] in
      guard !isStopped, let (data, missing) = order.take(packet), let sound = decoder.decode(data) else { return }
      if !engine.isRunning { do { try engine.start() } catch { return NSLog("Skiff: no sound: \(error)") } }
      // Silence in place of a lost packet keeps the ones behind it on time.
      for _ in 0..<min(missing, Self.early) { schedule(Self.silence) }
      schedule(sound)
      if waiting >= Self.early, !node.isPlaying { node.play() }
    }
  }

  private static let silence: AVAudioPCMBuffer = {
    let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960)!
    buffer.frameLength = 960
    for channel in 0..<2 { vDSP_vclr(buffer.floatChannelData![channel], 1, 960) }
    return buffer
  }()

  private func schedule(_ buffer: AVAudioPCMBuffer) {
    guard waiting < Self.most else { return }
    waiting += 1
    node.scheduleBuffer(buffer) { [weak self] in
      self?.queue.async {
        guard let self, self.waiting > 0 else { return }
        self.waiting -= 1
        if self.waiting == 0 { self.node.pause() }
      }
    }
  }

  public func stop() {
    queue.async { [self] in
      isStopped = true
      node.stop(); engine.stop()
      observer.map(NotificationCenter.default.removeObserver)
    }
  }
}
