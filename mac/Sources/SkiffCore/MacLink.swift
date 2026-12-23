import Foundation
import WebRTC

/// The viewing end of a connection. To the Worker it is the "phone", whichever device it runs on. Use it on the main thread.
public final class MacLink: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, RTCVideoRenderer {
  public enum Status { case connecting, macOffline, connected, notPaired, replaced }
  public var onStatus: (Status) -> Void = { _ in }
  /// The size of the other Mac's screen, in points and in pixels across.
  public var onScreen: (CGSize, Int) -> Void = { _, _ in }
  public var onWindow: (CGRect) -> Void = { _ in }
  public var onNote: (String) -> Void = { _ in }
  public var onTerminal: (Data) -> Void = { _ in }
  public var onStats: (_ text: String, _ isLate: Bool) -> Void = { _, _ in }
  /// A picture and the low two bits of the request it answers.
  public var onFrame: (CVPixelBuffer, Int) -> Void = { _, _ in }

  private let pairing: Pairing
  private let factory: RTCPeerConnectionFactory
  private var meeting: Meeting!
  private var ice: [RTCIceServer] = []
  private var peer: RTCPeerConnection?, channels: [String: RTCDataChannel] = [:], track: RTCVideoTrack?
  private var id = ""
  private var early: [RTCIceCandidate]? // candidates that arrive before the offer is in place
  private var isOpen = false, isClosed = false
  private var timer: Timer?
  private var roundTrip = 0.0, lastPong = 0.0, lastBytes = 0.0, lastBytesAt = 0.0
  private static let noConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

  public init(pairing: Pairing) {
    self.pairing = pairing
    RTCInitFieldTrialDictionary(["WebRTC-ForcePlayoutDelay": "min_ms:0,max_ms:0"]) // show frames on arrival
    factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: RTCVideoDecoderFactoryH264())
    super.init()
    meeting = Meeting(pairing: pairing, role: "phone") { text in
      DispatchQueue.main.async { [weak self] in self?.received(text) }
    } onOnline: { _ in }
    meeting.onRefused = { refusal in
      DispatchQueue.main.async { [weak self] in
        guard let self, !isClosed else { return }
        drop()
        onStatus(refusal == .replaced ? .replaced : .notPaired)
      }
    }
  }

  public func start() { onStatus(.connecting); meeting.start() }

  public func close() { isClosed = true; meeting.stop(); drop() }

  // MARK: sending

  private func send(_ message: Message, on channel: String = "control") {
    guard let data = try? JSONEncoder().encode(message) else { return }
    send(data, on: channel, isBinary: false)
  }

  private func send(_ data: Data, on channel: String, isBinary: Bool) {
    guard let target = channels[channel], target.readyState == .open else { return }
    target.sendData(RTCDataBuffer(data: data, isBinary: isBinary))
  }

  public func move(to point: CGPoint, number: Int) { send(Message(t: "move", n: number, x: point.x, y: point.y), on: "pointer") }
  public func button(_ name: String, isDown: Bool, at point: CGPoint, clicks: Int, modifiers: [String], number: Int) {
    send(Message(t: isDown ? "down" : "up", n: number, x: point.x, y: point.y, b: name, c: clicks, m: modifiers))
  }
  public func scroll(dx: Double, dy: Double) { send(Message(t: "scroll", x: dx, y: dy)) }
  public func key(code: UInt16, isDown: Bool, modifiers: [String]) { send(Message(t: "code", c: Int(code), m: modifiers, on: isDown)) }
  public func look(at view: Viewport) { send(Message(t: "view", n: view.id, x: view.x, y: view.y, w: view.w, h: view.h, pw: view.pw, ph: view.ph)) }
  public func fitWindow(aspect: Double) { send(Message(t: "fit", w: aspect)) }
  public func openTerminal(cols: Int, rows: Int) { send(Message(t: "terminal", w: Double(cols), h: Double(rows), on: true)) }
  public func closeTerminal() { send(Message(t: "terminal", on: false)) }
  public func resizeTerminal(cols: Int, rows: Int) { send(Message(t: "resize", w: Double(cols), h: Double(rows))) }
  public func write(_ data: Data) { send(data, on: "terminal", isBinary: true) }

  // MARK: connecting

  private func drop() {
    timer?.invalidate(); timer = nil
    track?.remove(self); track = nil
    channels.values.forEach { $0.delegate = nil }
    channels = [:]
    peer?.delegate = nil; peer?.close(); peer = nil
    id = ""
    isOpen = false
  }

  /// Meets the Mac again from the start, which also brings fresh logins for the relay.
  private func retry() {
    drop()
    onStatus(.connecting)
    meeting.reconnectNow()
  }

  private func received(_ text: String) {
    guard !isClosed else { return }
    if text.hasPrefix("{") { // from the Worker itself
      guard let news = try? JSONDecoder().decode(Relay.self, from: Data(text.utf8)) else { return }
      if let servers = news.servers { ice = servers }
      if news.mac == true { hello() } else if news.mac == false, !isOpen { drop(); onStatus(.macOffline) } // the Worker says when it is back
      return
    }
    guard let data = pairing.open(text, from: "mac"), let signal = try? JSONDecoder().decode(Signal.self, from: data), signal.s == id else { return }
    if signal.k == "offer", let sdp = signal.sdp { answer(sdp) }
    if signal.k == "ice", let sdp = signal.sdp {
      let candidate = RTCIceCandidate(sdp: sdp, sdpMLineIndex: signal.line ?? 0, sdpMid: signal.mid)
      if early != nil { early?.append(candidate) } else { peer?.add(candidate) { _ in } }
    }
  }

  private func signal(_ signal: Signal) {
    guard let data = try? JSONEncoder().encode(signal), let text = try? pairing.seal(data, from: "phone") else { return }
    meeting.send(text)
  }

  private func hello() {
    if isOpen { return } // one of us only lost the line to Cloudflare
    drop()
    onStatus(.connecting)
    id = UUID().uuidString
    early = []
    signal(Signal(k: "hello", s: id))
    after(20, while: id) { if !$0.isOpen { $0.retry() } }
  }

  /// Runs later on the main thread, unless that connection is gone by then.
  private func after(_ seconds: Double = 0, while mine: String, _ body: @escaping (MacLink) -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
      if let self, !mine.isEmpty, id == mine { body(self) }
    }
  }

  /// WebRTC reports on its own threads. News from a connection we already dropped is ignored.
  private func after(from source: RTCPeerConnection, _ body: @escaping (MacLink) -> Void) {
    DispatchQueue.main.async { [weak self] in if let self, peer === source { body(self) } }
  }

  private func answer(_ offer: String) {
    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    config.bundlePolicy = .maxBundle
    config.continualGatheringPolicy = .gatherContinually // survives a change of network
    config.iceServers = ice
    guard let peer = factory.peerConnection(with: config, constraints: Self.noConstraints, delegate: self) else { return retry() }
    self.peer = peer
    let mine = id
    peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer)) { [weak self] error in
      self?.after(while: mine) { link in
        if let error { NSLog("Skiff: bad offer: \(error)"); return link.after(1, while: mine) { $0.retry() } }
        link.early?.forEach { peer.add($0) { _ in } }
        link.early = nil
        peer.answer(for: Self.noConstraints) { answer, _ in
          link.after(while: mine) { link in
            guard let answer else { return link.retry() }
            peer.setLocalDescription(answer) { _ in }
            link.signal(Signal(k: "answer", s: mine, sdp: answer.sdp))
          }
        }
      }
    }
  }

  private func opened() {
    guard !isOpen else { return }
    isOpen = true
    lastPong = nowMs()
    send(Message(t: "ready"))
    onStatus(.connected)
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.measure() }
    timer?.fire()
  }

  private func measure() {
    let silent = Int((nowMs() - lastPong) / 1000)
    if silent >= 8 { return retry() }
    send(Message(t: "ping", at: nowMs()))
    guard let peer else { return }
    peer.statistics { [weak self] report in
      let all = report.statistics
      let bytes = (all.values.first { $0.type == "inbound-rtp" }?.values["bytesReceived"] as? NSNumber)?.doubleValue ?? 0
      let pair = (all.values.first { $0.type == "transport" }?.values["selectedCandidatePairId"] as? String).flatMap { all[$0] }
      let isRelayed = ["localCandidateId", "remoteCandidateId"].contains { (pair?.values[$0] as? String).flatMap { all[$0] }?.values["candidateType"] as? String == "relay" }
      self?.after(from: peer) { link in
        let now = nowMs()
        let kbps = link.lastBytes > 0 && bytes >= link.lastBytes ? (bytes - link.lastBytes) * 8 / (now - link.lastBytesAt) : 0
        (link.lastBytes, link.lastBytesAt) = (bytes, now)
        if silent >= 3 { return link.onStats("No answer from your Mac for \(silent) seconds", true) }
        let speed = kbps >= 1000 ? String(format: "%.1f Mbps", kbps / 1000) : "\(Int(kbps)) kbps"
        link.onStats("\(Int(link.roundTrip)) ms · \(speed) · \(isRelayed ? "relay" : "direct")", false)
      }
    }
  }

  private func handle(_ m: Message) {
    switch m.t {
    case "pong": lastPong = nowMs(); roundTrip = lastPong - (m.at ?? lastPong)
    case "screen": if let w = m.w, let h = m.h, w > 0, h > 0 { onScreen(CGSize(width: w, height: h), m.pw ?? Int(w)) }
    case "window": if let x = m.x, let y = m.y, let w = m.w, let h = m.h { onWindow(CGRect(x: x, y: y, width: w, height: h)) }
    case "note": onNote(m.s ?? "")
    default: break
    }
  }

  // MARK: WebRTC callbacks, on its own threads

  public func setSize(_ size: CGSize) {}
  public func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame, let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
    let tag = frame.rotation.rawValue / 90
    DispatchQueue.main.async { [weak self] in if let self, isOpen { onFrame(pixels, tag) } }
  }

  public func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    DispatchQueue.main.async { [weak self] in
      guard let self, channels[channel.label] === channel else { return }
      if channel.label == "terminal" { onTerminal(buffer.data) }
      else if let message = try? JSONDecoder().decode(Message.self, from: buffer.data) { handle(message) }
    }
  }

  public func dataChannelDidChangeState(_ channel: RTCDataChannel) {
    DispatchQueue.main.async { [weak self] in
      guard let self, channel.label == "control", channels["control"] === channel else { return }
      if channel.readyState == .open { opened() } else if channel.readyState == .closed { retry() }
    }
  }

  public func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {
    channel.delegate = self
    after(from: peer) { link in
      link.channels[channel.label] = channel
      if channel.label == "control", channel.readyState == .open { link.opened() }
    }
  }

  public func peerConnection(_ peer: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
    guard let track = transceiver.receiver.track as? RTCVideoTrack else { return }
    after(from: peer) { $0.track = track; track.add($0) }
  }

  public func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
    after(from: peer) { $0.signal(Signal(k: "ice", s: $0.id, sdp: candidate.sdp, mid: candidate.sdpMid, line: candidate.sdpMLineIndex)) }
  }

  public func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
    after(from: peer) { link in
      if state == .failed { link.retry() }
      // Short gaps often heal by themselves.
      if state == .disconnected { link.after(4, while: link.id) { if $0.peer?.connectionState != .connected { $0.retry() } } }
    }
  }

  public func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
  public func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  public func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  public func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
  public func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
  public func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
  public func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}
