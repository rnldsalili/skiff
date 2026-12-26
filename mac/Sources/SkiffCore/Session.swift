import AppKit
import IOKit.pwr_mgt
import WebRTC
import os

/// Created on the main thread and closed there.
final class Session: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
  /// The other device learns the reasons that are ours, so that it knows not to come back by itself.
  enum End: String { case closed, lost, taken, ended, off, busy, update }

  let id: String, controller: Fleet.Device
  private(set) var isConnected = false
  /// The other device only wants something done for another Mac, so nothing here is shown or controlled.
  private(set) var isErrand = false
  var onConnected: () -> Void = {}
  var onAway: (Bool) -> Void = { _ in }
  private(set) var isAway = false
  var onEnd: (End, _ wasConnected: Bool) -> Void = { _, _ in }

  private let signal: (Signal) -> Void
  private let terminals: Terminals, alerts: Alerts, stills: Stills, rescue: Rescue
  private var desk: Desk
  private let pacer = Pacer(), input = Input(), files: FileReceiver
  private let flow = Flow()
  private let pipes = OSAllocatedUnfairLock<[String: Pipe]?>(uncheckedState: nil) // nil while the other device may not open any
  private let work = DispatchQueue(label: "app.skiff.input", qos: .userInteractive)
  private let factory: RTCPeerConnectionFactory
  private let feed: ScreenFeed
  private var peer: RTCPeerConnection!, uplink: Uplink!, line: TerminalLine!
  private var channels: [String: RTCDataChannel] = [:]
  private var screen: Screen?, sound: Sound?
  private var phoneDisplay: PhoneDisplay?
  private let touch: Touch
  private var displayAwake: Assertion?, awayLimit: DispatchWorkItem?
  private let heard = OSAllocatedUnfairLock(initialState: Date())
  private let shown = OSAllocatedUnfairLock<Display?>(initialState: nil) // set on the main thread, read by the input queue
  private var early: [RTCIceCandidate]? = [] // candidates that arrive before the answer
  private var isClosed = false
  private var isListening = false // only on the work queue
  private static let noConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

  init(id: String, controller: Fleet.Device, ice: [RTCIceServer], terminals: Terminals, alerts: Alerts, stills: Stills, rescue: Rescue, desk: Desk, signal: @escaping (Signal) -> Void) {
    (self.id, self.controller, self.terminals, self.alerts, self.stills, self.rescue, self.desk, self.signal) = (id, controller, terminals, alerts, stills, rescue, desk, signal)
    factory = RTCPeerConnectionFactory(encoderFactory: EncoderFactory(pacer: pacer), decoderFactory: nil)
    let source = factory.videoSource(forScreenCast: true)
    feed = ScreenFeed(output: source, pacer: pacer)
    files = FileReceiver(folder: desk.downloads)
    touch = Touch(outline: desk.outline)
    super.init()
    input.post = desk.post
    pacer.onSlow = { [weak self] isSlow in DispatchQueue.main.async { self?.say(Message(t: "slow", on: isSlow)) } }

    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    config.bundlePolicy = .maxBundle
    config.continualGatheringPolicy = .gatherContinually
    config.iceServers = ice
    peer = factory.peerConnection(with: config, constraints: Self.noConstraints, delegate: self)
    uplink = Uplink(peer, showing: factory.videoTrack(with: source, trackId: "screen"))
    let loose = RTCDataChannelConfiguration()
    loose.isOrdered = false; loose.maxRetransmits = 0 // a late pointer position or piece of sound is worthless
    for (label, config) in [("control", RTCDataChannelConfiguration()), ("pointer", loose), ("terminal", RTCDataChannelConfiguration()), ("sound", loose), ("files", RTCDataChannelConfiguration())] {
      channels[label] = peer.dataChannel(forLabel: label, configuration: config)
    }
    channels.values.forEach { $0.delegate = self }
    line = TerminalLine(terminals) { [weak shell = channels["terminal"]] in shell.map { $0.readyState == .open && $0.bufferedAmount > 65_536 } ?? false }
      send: { [weak shell = channels["terminal"]] in shell?.sendData(RTCDataBuffer(data: $0, isBinary: $1)) }
    touch.onLanding = { [weak self] point, number in
      if let at = self?.shown.withLock({ $0 })?.local(point) { self?.say(Message(t: "hit", n: number, x: at.x, y: at.y)) }
    }
    touch.onText = { [weak self] place, isTapped in
      guard let self, let display = shown.withLock({ $0 }), display.frame.intersects(place) else { return }
      let area = display.local(place)
      say(Message(t: "caret", x: area.minX, y: area.minY, w: area.width, h: area.height, on: isTapped))
    }
    files.reply = { [weak shell = channels["files"]] in _ = shell?.sendData(RTCDataBuffer(data: $0, isBinary: false)) }
  }

  func offer() {
    peer.offer(for: Self.noConstraints) { [weak self] offer, _ in
      guard let self, let offer else { return }
      peer.setLocalDescription(offer) { _ in }
      signal(Signal(k: "offer", s: id, v: Fleet.version, sdp: offer.sdp))
    }
    // A device that said hello and then vanished should not hold this open.
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in if self?.isConnected == false { self?.end(.lost) } }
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

  func end(_ why: End) {
    guard !isClosed else { return }
    isClosed = true
    let wasConnected = isConnected
    isConnected = false
    if why != .closed, why != .lost { // both ways, because the direct line may be gone already
      say(Message(t: "bye", s: why.rawValue))
      signal(Signal(k: "bye", s: id, why: why.rawValue))
    }
    MainActor.assumeIsolated { screen?.stop(); phoneDisplay?.close() }
    touch.set(false)
    sound?.stop()
    feed.stop()
    files.drop()
    let open = pipes.withLockUnchecked { all in defer { all = nil }; return all }
    open?.values.forEach { $0.close() }
    if wasConnected { terminals.listen(nil) }
    line.close(heard: why == .lost ? heard.withLock { $0 } : nil)
    work.async { [input] in input.releaseAll() }
    channels.values.forEach { $0.delegate = nil }
    displayAwake = nil
    awayLimit?.cancel()
    // Closing right away would lose the goodbye.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [peer, feed, factory] in peer?.close(); _ = (feed, factory) }
    onEnd(why, wasConnected)
  }

  /// Runs on the first message, which the other device sends once it is listening, so nothing works before this Mac shows who is connected.
  private func opened(isErrand: Bool) {
    guard !isClosed, !isConnected else { return }
    (isConnected, self.isErrand) = (true, isErrand)
    if isErrand { return onConnected() }
    uplink.opened()
    keepDisplayAwake()
    if desk.demo == nil {
      let screen = Screen { [weak self] in self?.show($0, of: $1) } onImage: { [feed] image, scale, dirty in feed.show(image, scale: scale, dirty: dirty) }
      self.screen = screen
      MainActor.assumeIsolated { screen.start() }
      if !ControlPermission.isGiven { note("To control your Mac, allow Skiff on it under System Settings > Privacy & Security > \(ControlPermission.name)\(ControlPermission.canBePartial ? ", for all apps" : "").") }
      if !CGPreflightScreenCaptureAccess() { note("To see your Mac’s screen, allow Skiff on it under System Settings > Privacy & Security > Screen & System Audio Recording.") }
    } else { choose(nil) }
    pipes.withLockUnchecked { $0 = [:] }
    say(Message(t: "alerts", s: alerts.key, on: alerts.reaches(controller.id)))
    say(Message(t: "can", m: ["typed", "still", "away", "browser"] + Pipe.labels))
    rescue.card(for: controller.id) { [weak self] in self?.say(Message(t: "card", b: $1, s: $0)) }
    terminals.listen { [weak self] in self?.say(Message(t: "terminals", d: $0)) }
    // Whoever doesn't know these never asks for them.
    if PhoneDisplay.isPossible { say(Message(t: "shape", on: false)) }
    say(Message(t: "touch"))
    onConnected()
  }

  private func keepDisplayAwake() {
    var activity = IOPMAssertionID(0)
    IOPMAssertionDeclareUserActivity("Skiff remote control" as CFString, kIOPMUserActiveLocal, &activity) // wakes the display
    displayAwake = Assertion(kIOPMAssertionTypePreventUserIdleDisplaySleep)
  }

  /// The other device ends this itself after `seconds`, unless it is asleep or its clock stood still. Nil when it is back.
  private func leaveAlone(for seconds: Int?) {
    guard !isClosed, isConnected, !isErrand else { return }
    isAway = seconds != nil
    MainActor.assumeIsolated { phoneDisplay?.isWatched = !isAway }
    onAway(isAway)
    awayLimit?.cancel()
    guard let seconds else { return keepDisplayAwake() }
    displayAwake = Assertion(kIOPMAssertionTypePreventUserIdleSystemSleep)
    let limit = DispatchWorkItem { [weak self] in self?.end(.closed) }
    awayLimit = limit
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(min(max(seconds, 0), 3600) + 15), execute: limit)
  }

  private func choose(_ id: Int?) {
    guard let demo = desk.demo else { return MainActor.assumeIsolated { screen?.choose(id) } }
    guard let display = Display.pick(id, from: demo.displays) else { return }
    show(display, of: demo.displays)
    demo.start(display) { [feed] image, scale, dirty in feed.show(image, scale: scale, dirty: dirty) }
  }

  /// Main thread. Nil takes the display away again.
  private func shape(_ size: CGSize?) {
    guard !isClosed, isConnected else { return }
    if var demo = desk.demo {
      demo.displays.removeAll { $0.id == Self.demoDisplay }
      if let size { demo.displays.insert(Display(id: Self.demoDisplay, name: "Skiff Display", frame: CGRect(origin: CGPoint(x: 4000, y: 0), size: size), scale: 2), at: 0) }
      desk.demo = demo
      say(Message(t: "shape", on: size != nil))
      return choose(nil)
    }
    MainActor.assumeIsolated { extraDisplay().set(size) }
  }

  @MainActor private func extraDisplay() -> PhoneDisplay {
    if let phoneDisplay { return phoneDisplay }
    let new = PhoneDisplay(frontApp: desk.frontApp) { [weak self] isOn, hasFailed in
      self?.say(Message(t: "shape", on: isOn))
      if hasFailed { self?.note("Your Mac couldn’t add a display in this shape. Try again.") }
    } onShow: { [weak self] in self?.choose($0) }
    phoneDisplay = new
    return new
  }

  /// Main thread. The phone's display may be there already, still be on its way or never come.
  private func openBrowser() {
    guard !isClosed, isConnected else { return }
    if desk.demo?.displays.contains(where: { $0.id == Self.demoDisplay }) == true { choose(Self.demoDisplay) }
    MainActor.assumeIsolated { phoneDisplay?.show() }
    desk.openBrowser { [weak self] app in
      DispatchQueue.main.async {
        guard let self, !self.isClosed else { return }
        guard let app else { return self.note("Your Mac couldn’t open its browser. Try again.") }
        MainActor.assumeIsolated { self.extraDisplay().call(app) }
      }
    }
  }
  private static let demoDisplay = 1000

  /// The display goes with Skiff, but the windows on it would keep its size.
  func willQuit() { MainActor.assumeIsolated { phoneDisplay?.closeNow() } }

  /// Main thread.
  private func show(_ display: Display, of all: [Display]) {
    MainActor.assumeIsolated { phoneDisplay?.isInSight = display.id == phoneDisplay?.id }
    shown.withLock { $0 = display }
    let cursor = display.local(CGEvent(source: nil)?.location ?? .zero)
    say(Message(t: "displays", n: display.id, d: all.map { .init(n: $0.id, s: $0.name, w: $0.frame.width, h: $0.frame.height) }))
    say(Message(t: "screen", x: cursor.x, y: cursor.y, w: display.frame.width, h: display.frame.height, pw: Int(display.frame.width * display.scale)))
  }

  private func say(_ message: Message) {
    guard let data = try? JSONEncoder().encode(message) else { return }
    if trace { print("  say", String(decoding: data, as: UTF8.self)) }
    channels["control"]?.sendData(RTCDataBuffer(data: data, isBinary: false))
  }

  private func note(_ text: String) { say(Message(t: "note", s: text)) }

  private func switchSound(_ isOn: Bool) {
    sound?.stop()
    sound = nil
    guard isOn, !isClosed, let channel = channels["sound"] else { return }
    let sound = Sound(isTone: desk.demo != nil) { packet in
      if channel.readyState == .open, channel.bufferedAmount < 16_384 { channel.sendData(RTCDataBuffer(data: packet, isBinary: true)) }
    } onFailure: { [weak self] in self?.note("Your Mac’s sound isn’t available. On your Mac, check that Skiff is allowed under System Settings > Privacy & Security > Screen & System Audio Recording.") }
    self.sound = sound
    sound.start()
  }

  private func sendClipboard() {
    guard let text = desk.clipboard.string(forType: .string), !text.isEmpty else { return note("There’s no copied text on your Mac. Copy some there first.") }
    guard Clipboard.fits(text) else { return note("The text copied on your Mac is too long to send. Copy a shorter part.") }
    say(Message(t: "clip", s: text, on: Clipboard.isSecret(desk.clipboard)))
  }

  /// First which part of the screen to keep, and later what to draw on it, or that the user changed their mind.
  private func still(_ m: Message) {
    guard let id = m.c else { return }
    if m.on == true {
      return stills.save(id, for: controller.id, strokes: m.m ?? []) { [weak self] result in
        let path = Result { try Stills.typed(result.get().path) ?? { throw Problem("Your Mac couldn’t save the picture. Try again.") }() }
        switch path {
        case .success(let path): self?.say(Message(t: "still", c: id, s: path, on: true))
        case .failure(let error): self?.say(Message(t: "still", c: id, s: error.plain("Your Mac couldn’t save the picture. Try again."), on: false))
        }
      }
    }
    if m.on == false { return stills.forget(id, for: controller.id) }
    stills.hold(id, for: controller.id) { [feed] in feed.still(of: CGRect(x: m.x ?? .nan, y: m.y ?? .nan, width: m.w ?? .nan, height: m.h ?? .nan)) }
  }

  /// Devices that know several terminals say so by asking for one on the terminal's own channel.
  private func handle(_ m: Message, isNamed: Bool = false) {
    let display = shown.withLock { $0 }
    let point = display?.global(x: m.x ?? 0, y: m.y ?? 0) ?? .zero
    func cells(_ size: Double?, _ usual: Double) -> Int { Int(min(max(size ?? usual, 0), 1000)) }
    if ["down", "up", "scroll", "text", "key", "code"].contains(m.t) { feed.expectChange() }
    if ["move", "down", "up", "scroll", "text", "key", "code"].contains(m.t) { flow.makeRoom() }
    if ["text", "key", "code"].contains(m.t) { touch.typed() }
    switch m.t {
    case "move": input.move(to: point, number: m.n)
    case "down", "up":
      let isDown = m.t == "down", spot = isDown ? touch.down(at: point, isTap: m.on == true, clicks: m.c ?? 1, number: m.n ?? 0) : touch.up(at: point)
      input.button(m.b, isDown: isDown, at: spot, clicks: m.c ?? 1, modifiers: m.m ?? [], number: m.n)
    case "aim": touch.aim(at: point, reach: m.w ?? 0)
    case "touch": touch.set(m.on == true)
    case "shape":
      let size = m.on == true ? PhoneDisplay.size(m.w, m.h) : nil
      if size != nil || m.on != true { DispatchQueue.main.async { [weak self] in self?.shape(size) } }
    case "scroll": input.scroll(dx: m.x ?? 0, dy: m.y ?? 0)
    case "text": input.type(m.s ?? "")
    case "key": input.key(m.s ?? "", modifiers: m.m ?? [])
    case "code": if let code = m.c.flatMap(CGKeyCode.init(exactly:)) { input.key(code: code, isDown: m.on == true, modifiers: m.m ?? []) }
    case "ping": say(Message(t: "pong", at: m.at))
    case "view":
      if let n = m.n, let x = m.x, let y = m.y, let w = m.w, let h = m.h, let pw = m.pw, let ph = m.ph {
        feed.look(at: Viewport(id: n, x: x, y: y, w: w, h: h, pw: pw, ph: ph))
      }
    case "fit":
      DispatchQueue.main.async { [self] in
        guard let display else { return }
        let frame = desk.demo != nil ? CGRect(x: 60, y: 142, width: 400, height: 400 / (m.w ?? 1))
          : MainActor.assumeIsolated { input.fitWindow(aspect: m.w ?? 0, on: display.id) }.map(display.local)
        if let frame { say(Message(t: "window", x: frame.minX, y: frame.minY, w: frame.width, h: frame.height)) }
        else { note("The size of this window can’t be changed.") }
      }
    case "terminal":
      let isOpen = m.on == true
      feed.setPaused(isOpen)
      guard isOpen else { return line.leave() }
      if !line.open(m.n, cols: cells(m.w, 80), rows: cells(m.h, 24), isNamed: isNamed, request: m.c) { note("You have \(Terminals.most) terminals open. Close one first.") }
    case "away": // over the terminal's channel, so that it can't arrive after a terminal that was opened later
      let isAway = m.on == true
      feed.setHidden(isAway)
      if isAway { line.leave(); input.releaseAll() }
      DispatchQueue.main.async { [weak self] in self?.leaveAlone(for: isAway ? m.n ?? 0 : nil) }
    case "wake", "unlock":
      DispatchQueue.main.async { [weak self, rescue, controller] in rescue.serve(m, for: controller.id) { self?.say($0) } }
    case "type": if let number = m.n { line.type(in: number) }
    case "typed":
      let answer = { [weak self] in _ = self?.say(Message(t: "typed", c: m.c, on: $0)) }
      if let number = m.n { line.confirm(number, answer) } else { answer(true) }
    case "still": still(m)
    case "close": if let number = m.n { terminals.close(number) }
    case "resize": line.resize(cols: cells(m.w, 80), rows: cells(m.h, 24))
    case "display": DispatchQueue.main.async { [weak self] in self?.choose(m.n) }
    case "do": if m.s == "mission" { DispatchQueue.main.async(execute: desk.mission) } else if m.s == "lock" { desk.lock() }
    case "browser": DispatchQueue.main.async { [weak self] in self?.openBrowser() }
    case "getclip": DispatchQueue.main.async { [weak self] in self?.sendClipboard() }
    case "clip": if let text = m.s { DispatchQueue.main.async { [desk] in Clipboard.put(text, on: desk.clipboard) } }
    case "sound": DispatchQueue.main.async { [weak self] in self?.switchSound(m.on == true) }
    case "alerts":
      let phone = m.on == true && m.m?.count == 2 ? Alerts.Phone(url: m.s ?? "", key: m.m![0], secret: m.m![1]) : nil
      DispatchQueue.main.async { [alerts, controller] in alerts.set(phone, for: controller.id) }
    case "bye": DispatchQueue.main.async { [weak self] in self?.end(.closed) }
    default: break
    }
  }

  // WebRTC calls all of these on its own threads.

  func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    work.async { [weak self] in
      guard let self else { return }
      let message = buffer.isBinary ? nil : try? JSONDecoder().decode(Message.self, from: buffer.data)
      if !isListening { DispatchQueue.main.sync { self.opened(isErrand: message?.t == "errand"); self.isListening = self.isConnected } }
      guard isListening else { return }
      heard.withLock { $0 = Date() }
      if isErrand {
        if let message, ["ping", "wake", "unlock", "bye"].contains(message.t) { handle(message) }
        return
      }
      if channel.label == "terminal", buffer.isBinary { flow.makeRoom(); return line.write(buffer.data) }
      if channel.label == "files" { return files.take(buffer.data, isBinary: buffer.isBinary) }
      guard let message else { return }
      if trace, message.t != "unlock" { print("  got", String(decoding: buffer.data, as: UTF8.self)) }
      handle(message, isNamed: channel.label == "terminal")
    }
  }

  func dataChannelDidChangeState(_ channel: RTCDataChannel) {
    if trace { print("  channel", channel.label, channel.channelId, channel.readyState.rawValue) }
    guard channel.label == "control" else { return }
    if channel.readyState == .closed { DispatchQueue.main.async { [weak self] in self?.end(.lost) } }
  }

  func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
    signal(Signal(k: "ice", s: id, sdp: candidate.sdp, mid: candidate.sdpMid, line: candidate.sdpMLineIndex))
  }

  func peerConnection(_ peer: RTCPeerConnection, didChangeLocalCandidate local: RTCIceCandidate, remoteCandidate remote: RTCIceCandidate, lastReceivedMs: Int32, changeReason: String) {
    uplink.moved()
  }

  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
    if state == .failed || state == .closed { DispatchQueue.main.async { [weak self] in self?.end(.lost) } }
  }

  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
  func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
  func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
  func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {
    let label = channel.label
    let (isWelcome, old) = pipes.withLockUnchecked { all -> (Bool, Pipe?) in
      guard all != nil, let pipe = Pipe(channel, flow: flow, home: desk.home, terminal: { [terminals] in terminals.folder }) else { return (false, nil) }
      pipe.onClosed = { [weak self, weak pipe] in self?.pipes.withLockUnchecked { if $0?[label] === pipe { $0?[label] = nil } } }
      return (true, all?.updateValue(pipe, forKey: label))
    }
    old?.close()
    if !isWelcome { channel.close() }
  }
}
