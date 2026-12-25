import Foundation
import WebRTC
import os

/// Use it on the main thread.
public final class MacLink: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, RTCVideoRenderer {
  public enum Status: Equatable { case connecting, macOffline, connected, busy(by: String), ended(String) }
  public struct Shown: Identifiable, Equatable { public let id: Int, name: String }
  /// A terminal on the other Mac, with the folder it is in and what it runs.
  public struct Shell: Identifiable, Equatable {
    public let id: Int, folder: String, command: String?, needsUser: Bool
    public var name: String { [command, folder].compactMap { $0 }.joined(separator: " · ") }
  }

  public var onStatus: (Status) -> Void = { _ in }
  /// In points, and in pixels across.
  public var onScreen: (CGSize, Int) -> Void = { _, _ in }
  public var onDisplays: (_ shown: Int, _ all: [Shown]) -> Void = { _, _ in }
  public var onWindow: (CGRect) -> Void = { _ in }
  /// Answers `confirm` and `draw`. The text is a path or what went wrong.
  public var onAnswer: (_ request: Int, _ isGood: Bool, _ text: String?) -> Void = { _, _, _ in }
  public var onNote: (String) -> Void = { _ in }
  /// Whether the other Mac shows a display in the shape that was asked for. It says so first when it can.
  public var onShape: (_ isOn: Bool) -> Void = { _ in }
  /// What the other Mac says about a finger's tap: where it landed ("hit"), or where text goes ("caret").
  public var onTouch: (_ kind: String, _ place: CGRect, _ isTapped: Bool) -> Void = { _, _, _ in }
  public var onClipboard: (_ text: String, _ isSecret: Bool) -> Void = { _, _ in }
  public var onTerminal: (Data) -> Void = { _ in }
  public var onTerminals: ([Shell]) -> Void = { _ in }
  /// Which terminal the following output belongs to, before and after its old output, and which request this answers.
  public var onTerminalShown: (_ id: Int, _ isLive: Bool, _ request: Int?) -> Void = { _, _, _ in }
  /// What another Mac needs to wake or unlock the connected one.
  public var onCard: (_ card: String, _ signature: String) -> Void = { _, _ in }
  /// How it went, in one word.
  public var onErrand: (String) -> Void = { _ in }
  /// False if the other Mac's Skiff is too old for several.
  public private(set) var knowsTerminals = false
  /// The channels that the other Mac lets this device open.
  public private(set) var can: [String] = []
  /// Called on a background thread.
  public var onSound: (Data) -> Void { get { heard.withLockUnchecked { $0 } } set { heard.withLockUnchecked { $0 = newValue } } }
  private let heard = OSAllocatedUnfairLock<(Data) -> Void>(uncheckedState: { _ in })
  public var onStats: (_ text: String, _ isLate: Bool) -> Void = { _, _ in }
  /// With the low two bits of the request it answers.
  public var onFrame: (CVPixelBuffer, Int) -> Void = { _, _ in }

  private let fleet: Fleet, mac: String, isErrand: Bool
  private let factory: RTCPeerConnectionFactory
  private var ice: [RTCIceServer] = [], isLimited = false
  private var peer: RTCPeerConnection?, channels: [String: RTCDataChannel] = [:], track: RTCVideoTrack?
  private var sender: FileSender?
  private var id = ""
  private var early: [RTCIceCandidate]? // candidates that arrive before the offer is in place
  private var isOpen = false, isClosed = false
  private var awaitsClipboard = false
  private var mayTake = true // only right after the user asked for this Mac may it push another device out
  private var timer: Timer?
  private var roundTrip = 0.0, lastPong = 0.0, lastBytes = 0.0, lastBytesAt = 0.0
  private static let noConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

  /// An errand only asks this Mac to do something for another one.
  public init(fleet: Fleet, mac: String, isErrand: Bool = false) {
    (self.fleet, self.mac, self.isErrand) = (fleet, mac, isErrand)
    _ = webRTCSettings
    factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: RTCVideoDecoderFactoryH264())
    super.init()
  }

  public func start() {
    fleet.toLink = { [weak self] from, signal in if let self, from == mac { received(signal) } }
    fleet.onIce = { [weak self] in self?.ice = $0; self?.isLimited = $1 }
    fleet.onAbsent = { [weak self] id in if let self, id == mac, !isOpen, !isClosed { away() } }
    fleet.onChange[ObjectIdentifier(self)] = { [weak self] in self?.consider() }
    onStatus(.connecting)
    consider()
  }

  public func close() {
    guard !isClosed else { return }
    if isOpen { send(Message(t: "bye", s: "closed")) }
    finish()
  }

  private func finish() {
    isClosed = true
    fleet.onChange[ObjectIdentifier(self)] = nil
    let (peer, factory) = (peer, factory)
    peer?.delegate = nil
    self.peer = nil
    drop()
    // Closing right away would lose the goodbye.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { peer?.close(); _ = factory }
  }

  private func end(_ status: Status) {
    finish()
    onStatus(status)
  }

  private func send(_ message: Message, on channel: String = "control") {
    guard let data = try? JSONEncoder().encode(message) else { return }
    _ = send(data, on: channel, isBinary: false)
  }

  private func send(_ data: Data, on channel: String, isBinary: Bool) -> Bool {
    guard let target = channels[channel], target.readyState == .open else { return false }
    return target.sendData(RTCDataBuffer(data: data, isBinary: isBinary))
  }

  public func move(to point: CGPoint, number: Int) { send(Message(t: "move", n: number, x: point.x, y: point.y), on: "pointer") }
  public func button(_ name: String, isDown: Bool, at point: CGPoint, clicks: Int, modifiers: [String], number: Int) {
    send(Message(t: isDown ? "down" : "up", n: number, x: point.x, y: point.y, b: name, c: clicks, m: modifiers))
  }
  public func scroll(dx: Double, dy: Double) { send(Message(t: "scroll", x: dx, y: dy)) }
  public func key(code: UInt16, isDown: Bool, modifiers: [String]) { send(Message(t: "code", c: Int(code), m: modifiers, on: isDown)) }
  public func look(at view: Viewport) { send(Message(t: "view", n: view.id, x: view.x, y: view.y, w: view.w, h: view.h, pw: view.pw, ph: view.ph)) }
  public func fitWindow(aspect: Double) { send(Message(t: "fit", w: aspect)) }
  /// 0 opens another one, and nil the one used last.
  public func openTerminal(_ id: Int? = nil, cols: Int, rows: Int, request: Int? = nil) { toTerminal(Message(t: "terminal", n: id, w: Double(cols), h: Double(rows), c: request, on: true)) }
  /// Needed when the Mac shows another terminal than the one asked for. Until then it drops what is typed.
  public func type(in id: Int) { toTerminal(Message(t: "type", n: id)) }
  public func leaveTerminal() { toTerminal(Message(t: "terminal", on: false)) }
  public func resizeTerminal(cols: Int, rows: Int) { toTerminal(Message(t: "resize", w: Double(cols), h: Double(rows))) }
  public func endTerminal(_ id: Int) { toTerminal(Message(t: "close", n: id)) }
  /// On the channel that typing takes, so that no key can end up in another terminal. Older Macs would type it into their only one.
  private func toTerminal(_ message: Message) { send(message, on: knowsTerminals ? "terminal" : "control") }
  public func write(_ data: Data) { _ = send(data, on: "terminal", isBinary: true) }
  /// Asks whether what was typed so far went to that terminal.
  public func confirm(_ request: Int, typedIn id: Int) { toTerminal(Message(t: "typed", n: id, c: request)) }
  public func keepStill(_ request: Int, of area: CGRect) { send(Message(t: "still", x: area.minX, y: area.minY, w: area.width, h: area.height, c: request)) }
  public func draw(_ strokes: [String], onStill request: Int) { send(Message(t: "still", c: request, m: strokes, on: true)) }
  public func choose(display: Int) { send(Message(t: "display", n: display)) }
  public func leaveAlone(for seconds: Int) { toTerminal(Message(t: "away", n: seconds, on: true)) }
  public func comeBack() { toTerminal(Message(t: "away", on: false)) }
  public func wake(_ card: String, _ signature: String) { send(Message(t: "wake", b: signature, s: card)) }
  public func unlock(_ card: String, _ signature: String, password: String) { send(Message(t: "unlock", b: signature, s: card, m: [password])) }
  /// Taps the way an Android device does, which a Mac has no use for except in tests.
  public func tap(at point: CGPoint, reach: Double, number: Int, held: TimeInterval) {
    send(Message(t: "touch", on: true))
    send(Message(t: "aim", x: point.x, y: point.y, w: reach))
    DispatchQueue.main.asyncAfter(deadline: .now() + held) { [weak self] in
      self?.send(Message(t: "down", n: number, x: point.x, y: point.y, b: "left", c: 1, on: true))
      self?.send(Message(t: "up", n: number + 1, x: point.x, y: point.y, b: "left", c: 1, on: true))
    }
  }
  public func type(_ text: String) { send(Message(t: "text", s: text)) }
  public func shape(_ size: CGSize?) { send(Message(t: "shape", w: size.map { Double($0.width) }, h: size.map { Double($0.height) }, on: size != nil)) }
  public func showMissionControl() { send(Message(t: "do", s: "mission")) }
  public func lock() { send(Message(t: "do", s: "lock")) }
  public func hear(_ isOn: Bool) { send(Message(t: "sound", on: isOn)) }
  public func askForClipboard() { awaitsClipboard = true; send(Message(t: "getclip")) }
  public func give(clipboard text: String) throws {
    guard Clipboard.fits(text) else { throw Problem("The text you copied is too long to send. Copy a shorter part.") }
    send(Message(t: "clip", s: text))
  }

  public func send(_ files: [URL], onProgress: @escaping (_ name: String, _ share: Double) -> Void, onDone: @escaping (String) -> Void) {
    guard let sender else { return onDone("Connect first, then send files.") }
    sender.send(files, onProgress: onProgress, onDone: onDone)
  }

  /// `onMessage` is called on a background thread.
  public func open(_ label: String, onMessage: @escaping (_ data: Data, _ isBinary: Bool) -> Void) -> ((_ data: Data, _ isBinary: Bool) -> Bool)? {
    guard can.contains(label), let channel = peer?.dataChannel(forLabel: label, configuration: RTCDataChannelConfiguration()) else { return nil }
    let ear = Ear(onMessage)
    channel.delegate = ear
    return { data, isBinary in withExtendedLifetime(ear) { channel.readyState == .open && channel.sendData(RTCDataBuffer(data: data, isBinary: isBinary)) } }
  }

  private final class Ear: NSObject, RTCDataChannelDelegate {
    private let onMessage: (Data, Bool) -> Void
    init(_ onMessage: @escaping (Data, Bool) -> Void) { self.onMessage = onMessage }
    func dataChannelDidChangeState(_ channel: RTCDataChannel) {}
    func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) { onMessage(buffer.data, buffer.isBinary) }
  }

  private func drop() {
    timer?.invalidate(); timer = nil
    track?.remove(self); track = nil
    sender?.stop(); sender = nil
    channels.values.forEach { $0.delegate = nil }
    channels = [:]
    knowsTerminals = false
    can = []
    peer?.delegate = nil; peer?.close(); peer = nil
    id = ""
    isOpen = false
  }

  /// What the Worker says after this starts the next attempt.
  private func retry() {
    guard !isClosed else { return }
    drop()
    onStatus(.connecting)
    fleet.reconnect()
  }

  private func consider() {
    guard !isClosed else { return }
    guard fleet.isTrusted(mac) else { return end(.ended("That Mac is no longer one of your devices. Pair it again to use it.")) }
    guard !isOpen, fleet.isCurrent, let target = fleet.device(mac) else { return } // an open connection goes on without the Worker
    guard target.isReady else { return away() }
    if id.isEmpty { hello() }
  }

  private func away() {
    mayTake = false
    drop()
    onStatus(.macOffline)
  }

  private func hello() {
    onStatus(.connecting)
    id = UUID().uuidString
    early = []
    fleet.signal(Signal(k: "hello", s: id, v: Fleet.version, take: mayTake), to: mac, isCall: true)
    mayTake = false
    after(20, while: id) { link in
      guard !link.isOpen else { return }
      if link.isLimited { link.onNote("These two networks don’t let your devices connect directly, and today’s time for going around that is used up. Put both on the same Wi-Fi, or try again tomorrow.") }
      link.retry()
    }
  }

  private func received(_ signal: Signal) {
    guard !isClosed, !id.isEmpty, signal.s == id else { return }
    switch signal.k {
    case "offer": if let sdp = signal.sdp, peer == nil { answer(sdp) }
    case "ice":
      guard let sdp = signal.sdp else { return }
      let candidate = RTCIceCandidate(sdp: sdp, sdpMLineIndex: signal.line ?? 0, sdpMid: signal.mid)
      if early != nil { early?.append(candidate) } else { peer?.add(candidate) { _ in } }
    case "bye": goodbye(signal.why)
    default: break
    }
  }

  private func goodbye(_ why: String?) {
    guard !isClosed else { return }
    let name = fleet.device(mac)?.name ?? "The other Mac", other = fleet.device(fleet.device(mac)?.busy ?? "")?.name ?? "Another device"
    switch why {
    case "busy": end(.busy(by: other))
    case "taken": end(.ended("Another device is controlling \(name) now."))
    case "off": end(.ended("\(name) can’t be controlled right now. Turn on Allow This Mac to Be Controlled in its Skiff menu."))
    case "update": end(.ended("\(name) has a newer Skiff. Update Skiff on this Mac."))
    default: end(.ended("\(name) disconnected."))
    }
  }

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
            link.fleet.signal(Signal(k: "answer", s: mine, sdp: answer.sdp), to: link.mac)
          }
        }
      }
    }
  }

  private func opened() {
    guard !isOpen else { return }
    isOpen = true
    lastPong = nowMs()
    send(Message(t: isErrand ? "errand" : "ready"))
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
      let isRelayed = report.isRelayed
      self?.after(from: peer) { link in
        let now = nowMs()
        let kbps = link.lastBytes > 0 && bytes >= link.lastBytes ? (bytes - link.lastBytes) * 8 / (now - link.lastBytesAt) : 0
        (link.lastBytes, link.lastBytesAt) = (bytes, now)
        if silent >= 3 { return link.onStats("Your Mac hasn’t answered for \(silent) seconds", true) }
        let speed = kbps >= 1000 ? String(format: "%.1f Mbps", kbps / 1000) : "\(Int(kbps)) kbps"
        let quality = link.roundTrip < 100 ? "Good" : link.roundTrip < 250 ? "Slow" : "Very slow"
        link.onStats("\(quality) connection · \(Int(link.roundTrip)) ms · \(speed)\(isRelayed ? " · through Cloudflare" : "")", false)
      }
    }
  }

  func handle(_ m: Message) {
    switch m.t {
    case "pong": lastPong = nowMs(); roundTrip = lastPong - (m.at ?? lastPong)
    case "screen": if let w = m.w, let h = m.h, w > 0, h > 0 { onScreen(CGSize(width: w, height: h), m.pw ?? Int(w)) }
    case "window": if let x = m.x, let y = m.y, let w = m.w, let h = m.h { onWindow(CGRect(x: x, y: y, width: w, height: h)) }
    case "displays": if let n = m.n, let all = m.d { onDisplays(n, all.map { Shown(id: $0.n, name: $0.s) }) }
    case "terminals":
      knowsTerminals = true
      onTerminals((m.d ?? []).map { Shell(id: $0.n, folder: $0.s, command: $0.b, needsUser: $0.on == true) })
    case "can": can = m.m ?? []
    case "clip": if awaitsClipboard, let text = m.s { awaitsClipboard = false; onClipboard(text, m.on == true) }
    case "typed", "still": if let request = m.c { onAnswer(request, m.on == true, m.s) }
    case "card": onCard(m.s ?? "", m.b ?? "")
    case "errand": onErrand(m.s ?? "")
    case "note": onNote(m.s ?? "")
    case "shape": onShape(m.on == true)
    case "hit", "caret": if let x = m.x, let y = m.y { onTouch(m.t, CGRect(x: x, y: y, width: m.w ?? 0, height: m.h ?? 0), m.on == true) }
    case "bye": goodbye(m.s)
    default: break
    }
  }

  // WebRTC calls all of these on its own threads.

  public func setSize(_ size: CGSize) {}
  public func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame, let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
    let tag = frame.rotation.rawValue / 90
    DispatchQueue.main.async { [weak self] in if let self, isOpen { onFrame(pixels, tag) } }
  }

  public func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    if channel.label == "sound" { return onSound(buffer.data) }
    DispatchQueue.main.async { [weak self] in
      guard let self, channels[channel.label] === channel else { return }
      if channel.label == "terminal", buffer.isBinary { onTerminal(buffer.data) }
      else if channel.label == "files" { sender?.received(buffer.data) }
      else if let message = try? JSONDecoder().decode(Message.self, from: buffer.data) {
        if channel.label != "terminal" { handle(message) } else if let id = message.n { onTerminalShown(id, message.on == true, message.c) }
      }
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
      if channel.label == "files" {
        link.sender = FileSender { channel.readyState == .open && channel.sendData(RTCDataBuffer(data: $0, isBinary: $1)) } waiting: { channel.bufferedAmount }
      }
      if channel.label == "control", channel.readyState == .open { link.opened() }
    }
  }

  public func peerConnection(_ peer: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {
    guard let track = transceiver.receiver.track as? RTCVideoTrack else { return }
    after(from: peer) { $0.track = track; track.add($0) }
  }

  public func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
    after(from: peer) { $0.fleet.signal(Signal(k: "ice", s: $0.id, sdp: candidate.sdp, mid: candidate.sdpMid, line: candidate.sdpMLineIndex), to: $0.mac) }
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
