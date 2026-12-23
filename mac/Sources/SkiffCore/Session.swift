import AppKit
import IOKit.pwr_mgt
import WebRTC

/// One connected device: a phone, a tablet or another Mac. Created on the main thread and closed there.
final class Session: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
  let id: String
  private(set) var isConnected = false
  var onChange: (_ ended: Bool) -> Void = { _ in }

  private let signal: (Signal) -> Void
  private let terminal: Terminal
  private let pacer = Pacer(), input = Input()
  private let work = DispatchQueue(label: "skiff.input", qos: .userInteractive)
  private let factory: RTCPeerConnectionFactory
  private let feed: ScreenFeed
  private var peer: RTCPeerConnection!
  private var control: RTCDataChannel!, pointer: RTCDataChannel!, shell: RTCDataChannel!
  private var screen: Screen?
  private var displayAwake: Assertion?
  private var size = CGSize.zero
  private var early: [RTCIceCandidate]? = [] // candidates that arrive before the answer
  private var isClosed = false
  private let demo: (size: CGSize, start: (@escaping (CVPixelBuffer, Double, [CGRect]?) -> Void) -> Void, post: (CGEvent) -> Void)?
  private static let noConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

  init(
    id: String, ice: [RTCIceServer], terminal: Terminal,
    demo: (size: CGSize, start: (@escaping (CVPixelBuffer, Double, [CGRect]?) -> Void) -> Void, post: (CGEvent) -> Void)?,
    signal: @escaping (Signal) -> Void
  ) {
    (self.id, self.terminal, self.demo, self.signal) = (id, terminal, demo, signal)
    factory = RTCPeerConnectionFactory(encoderFactory: EncoderFactory(pacer: pacer), decoderFactory: nil)
    let source = factory.videoSource(forScreenCast: true)
    feed = ScreenFeed(output: source, pacer: pacer)
    super.init()
    if let demo { input.post = demo.post }

    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    config.bundlePolicy = .maxBundle
    config.continualGatheringPolicy = .gatherContinually
    config.iceServers = ice
    peer = factory.peerConnection(with: config, constraints: Self.noConstraints, delegate: self)
    let direction = RTCRtpTransceiverInit()
    direction.direction = .sendOnly
    let sender = peer.addTransceiver(with: factory.videoTrack(with: source, trackId: "screen"), init: direction)?.sender
    if let parameters = sender?.parameters {
      parameters.encodings.forEach { $0.maxBitrateBps = 40_000_000; $0.maxFramerate = 60 }
      parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
      sender?.parameters = parameters
    }
    _ = peer.setBweMinBitrateBps(100_000, currentBitrateBps: 1_500_000, maxBitrateBps: 40_000_000)
    let loose = RTCDataChannelConfiguration()
    loose.isOrdered = false; loose.maxRetransmits = 0 // a late pointer position is worthless
    control = peer.dataChannel(forLabel: "control", configuration: RTCDataChannelConfiguration())
    pointer = peer.dataChannel(forLabel: "pointer", configuration: loose)
    shell = peer.dataChannel(forLabel: "terminal", configuration: RTCDataChannelConfiguration())
    for channel in [control, pointer, shell] { channel?.delegate = self }
  }

  func offer() {
    peer.offer(for: Self.noConstraints) { [weak self] offer, _ in
      guard let self, let offer else { return }
      peer.setLocalDescription(offer) { _ in }
      signal(Signal(k: "offer", s: id, sdp: offer.sdp))
    }
    // A device that said hello and then vanished should not hold this open.
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in if self?.isConnected == false { self?.close() } }
  }

  func received(_ message: Signal) {
    if message.k == "answer", let sdp = message.sdp {
      peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak self] error in
        if let error { NSLog("Skiff: bad answer: \(error)") }
        DispatchQueue.main.async {
          self?.early?.forEach { self?.peer.add($0) { _ in } }
          self?.early = nil
        }
      }
    } else if message.k == "ice", let sdp = message.sdp {
      let candidate = RTCIceCandidate(sdp: sdp, sdpMLineIndex: message.line ?? 0, sdpMid: message.mid)
      if early != nil { early?.append(candidate) } else { peer.add(candidate) { _ in } }
    }
  }

  func close() {
    guard !isClosed else { return }
    isClosed = true
    isConnected = false
    MainActor.assumeIsolated { screen?.stop() }
    feed.stop()
    terminal.detach()
    work.async { [input] in input.releaseAll() }
    peer.close()
    displayAwake = nil
    onChange(true)
  }

  /// Runs when the other device says it is listening. Anything sent before that can get lost.
  private func opened() {
    guard !isClosed, !isConnected else { return }
    isConnected = true
    var activity = IOPMAssertionID(0)
    IOPMAssertionDeclareUserActivity("Skiff remote control" as CFString, kIOPMUserActiveLocal, &activity) // wakes the display
    displayAwake = Assertion(kIOPMAssertionTypePreventUserIdleDisplaySleep)
    if let demo {
      sized(demo.size, 2)
      demo.start { [feed] image, scale, dirty in feed.show(image, scale: scale, dirty: dirty) }
    } else {
      screen = Screen { [weak self] in self?.sized($0, $1) } onImage: { [feed] image, scale, dirty in feed.show(image, scale: scale, dirty: dirty) }
      MainActor.assumeIsolated { screen?.start() }
      if !AXIsProcessTrusted() { say(Message(t: "note", s: "Allow Skiff under Accessibility on your Mac to control it.")) }
      if !CGPreflightScreenCaptureAccess() { say(Message(t: "note", s: "Allow Skiff under Screen Recording on your Mac to see it.")) }
    }
    onChange(false)
  }

  private func sized(_ size: CGSize, _ scale: Double) {
    self.size = size
    let cursor = CGEvent(source: nil)?.location ?? .zero
    say(Message(t: "screen", x: cursor.x, y: cursor.y, w: size.width, h: size.height, pw: Int(size.width * scale)))
  }

  private func say(_ message: Message) {
    guard let data = try? JSONEncoder().encode(message) else { return }
    if trace { print("  say", String(decoding: data, as: UTF8.self)) }
    control.sendData(RTCDataBuffer(data: data, isBinary: false))
  }

  private func handle(_ m: Message) {
    let point = CGPoint(x: min(max(m.x ?? 0, 0), max(size.width - 1, 0)), y: min(max(m.y ?? 0, 0), max(size.height - 1, 0)))
    switch m.t {
    case "move": input.move(to: point, number: m.n)
    case "down", "up": input.button(m.b, isDown: m.t == "down", at: point, clicks: m.c ?? 1, modifiers: m.m ?? [], number: m.n)
    case "scroll": input.scroll(dx: m.x ?? 0, dy: m.y ?? 0)
    case "text": input.type(m.s ?? "")
    case "key": input.key(m.s ?? "", modifiers: m.m ?? [])
    case "code": if let code = m.c.flatMap(CGKeyCode.init(exactly:)) { input.key(code: code, isDown: m.on == true, modifiers: m.m ?? []) }
    case "ready": DispatchQueue.main.async { [weak self] in self?.opened() }
    case "ping": say(Message(t: "pong", at: m.at))
    case "view":
      if let n = m.n, let x = m.x, let y = m.y, let w = m.w, let h = m.h, let pw = m.pw, let ph = m.ph {
        feed.look(at: Viewport(id: n, x: x, y: y, w: w, h: h, pw: pw, ph: ph))
      }
    case "fit":
      DispatchQueue.main.async { [self] in
        let frame = demo != nil ? CGRect(x: 60, y: 142, width: 400, height: 400 / (m.w ?? 1)) : MainActor.assumeIsolated { input.fitWindow(aspect: m.w ?? 0) }
        if let frame { say(Message(t: "window", x: frame.minX, y: frame.minY, w: frame.width, h: frame.height)) }
        else { say(Message(t: "note", s: "This window can't be resized.")) }
      }
    case "terminal":
      let isOpen = m.on == true
      feed.setPaused(isOpen) // nobody is looking at the video
      guard isOpen else { return terminal.detach() }
      terminal.attach(cols: Int(m.w ?? 80), rows: Int(m.h ?? 24)) { [weak shell] data in
        for start in stride(from: 0, to: data.count, by: 16384) {
          while let shell, shell.readyState == .open, shell.bufferedAmount > 262_144 { usleep(10_000) }
          shell?.sendData(RTCDataBuffer(data: data.dropFirst(start).prefix(16384), isBinary: true))
        }
      }
    case "resize": terminal.resize(cols: Int(m.w ?? 80), rows: Int(m.h ?? 24))
    default: break
    }
  }

  // MARK: WebRTC callbacks, on its own threads

  func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    if channel.label == "terminal" { return terminal.write(buffer.data) }
    guard let message = try? JSONDecoder().decode(Message.self, from: buffer.data) else { return }
    if trace { print("  got", String(decoding: buffer.data, as: UTF8.self)) }
    work.async { [weak self] in self?.handle(message) }
  }

  func dataChannelDidChangeState(_ channel: RTCDataChannel) {
    if trace { print("  channel", channel.label, channel.channelId, channel.readyState.rawValue) }
    guard channel.label == "control" else { return }
    if channel.readyState == .closed { DispatchQueue.main.async { [weak self] in self?.close() } }
  }

  func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
    signal(Signal(k: "ice", s: id, sdp: candidate.sdp, mid: candidate.sdpMid, line: candidate.sdpMLineIndex))
  }

  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
    if state == .failed || state == .closed { DispatchQueue.main.async { [weak self] in self?.close() } }
  }

  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
  func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
  func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
  func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {}
}
