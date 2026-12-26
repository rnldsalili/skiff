import AppKit
import IOKit.pwr_mgt
import WebRTC

struct Message: Codable {
  var t: String
  var n: Int?, x: Double?, y: Double?, w: Double?, h: Double?, pw: Int?, ph: Int?
  var b: String?, c: Int?, s: String?, m: [String]?, at: Double?, on: Bool?, d: [Shown]?
  struct Shown: Codable, Equatable { let n: Int, s: String, w: Double, h: Double; var b: String?, on: Bool? }
}

/// WebRTC reads its settings once per process, so the ones for hosting and for viewing go in together:
/// send without smoothing, never drop frames for it, show them on arrival, and don't test a fast link for even more speed while nothing moves.
public let webRTCSettings: Void = RTCInitFieldTrialDictionary([
  "WebRTC-ForceSendPlayoutDelay": "min_ms:0,max_ms:0", "WebRTC-FrameDropper": "Disabled", "WebRTC-ForcePlayoutDelay": "min_ms:0,max_ms:0",
  "WebRTC-Bwe-ProbingConfiguration": "skip_if_est_larger_than_fraction_of_max:0.8",
])

public final class Uplink {
  private let peer: RTCPeerConnection
  private var most = 100_000_000 // after `init`, only WebRTC's own thread uses it

  public init(_ peer: RTCPeerConnection, showing screen: RTCVideoTrack) {
    self.peer = peer
    let direction = RTCRtpTransceiverInit()
    direction.direction = .sendOnly
    let sender = peer.addTransceiver(with: screen, init: direction)?.sender
    if let parameters = sender?.parameters {
      parameters.encodings.forEach { $0.maxBitrateBps = NSNumber(value: most); $0.maxFramerate = 60 }
      parameters.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainResolution.rawValue)
      sender?.parameters = parameters
    }
    adjust(start: 1_500_000)
  }

  /// Answers this quick come from the same network or a very good one, where the first picture need not start as rough.
  public func opened() {
    peer.statistics { [weak self] report in
      if let trip = report.route?.values["currentRoundTripTime"] as? Double, trip < 0.02 { self?.adjust(start: 4_000_000) }
    }
  }

  /// The other device's addresses, which tell a relay from the rest, can arrive after its first packets, so this waits.
  public func moved() {
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
      self?.peer.statistics { report in
        self?.most = report.isRelayed ? 40_000_000 : 100_000_000 // the server's owner pays for the relay, and publish.sh says how much that can be
        self?.adjust()
      }
    }
  }

  /// WebRTC forgets a limit that is left out.
  private func adjust(start: Int? = nil) {
    peer.setBweMinBitrateBps(100_000, currentBitrateBps: start.map(NSNumber.init(value:)), maxBitrateBps: NSNumber(value: most))
  }
}

extension RTCStatisticsReport {
  var route: RTCStatistics? { (statistics.values.first { $0.type == "transport" }?.values["selectedCandidatePairId"] as? String).flatMap { statistics[$0] } }
  var isRelayed: Bool { ["localCandidateId", "remoteCandidateId"].contains { (route?.values[$0] as? String).flatMap { statistics[$0] }?.values["candidateType"] as? String == "relay" } }
}

/// Tests put stand-ins here, so they never touch the real things.
public struct Desk {
  public struct Demo {
    public var displays: [Display], start: (_ display: Display, @escaping (CVPixelBuffer, Double, [CGRect]?) -> Void) -> Void
    public init(displays: [Display], start: @escaping (_ display: Display, @escaping (CVPixelBuffer, Double, [CGRect]?) -> Void) -> Void) { (self.displays, self.start) = (displays, start) }
  }

  public var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
  public var clipboard = NSPasteboard.general
  public var downloads = URL.downloadsDirectory
  /// Not in backups, and without a space, which some programs trip over.
  public var pictures = URL.cachesDirectory.appending(path: "app.skiff.mac/pictures")
  public var home = URL.homeDirectory
  /// ⌃⌘Q. Looking up the key needs the main thread, so this must not run on it.
  public var lock: () -> Void = { DispatchQueue.global().async { Input().key("q", modifiers: ["cmd", "ctrl"]) } }
  public var mission: () -> Void = { NSWorkspace.shared.open(URL(filePath: "/System/Applications/Mission Control.app")) }
  /// Answers on any thread, with nothing if no browser opened.
  public var openBrowser: (_ onDone: @escaping (_ app: pid_t?) -> Void) -> Void = Browser.open
  public var outline: Outline = SystemOutline()
  /// The app that the user is in, whose window goes along to the phone's display.
  public var frontApp: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
  public var demo: Demo?
  public var neighborhood = Neighborhood()
  public init() {}
}

/// Use it on the main thread.
public final class SkiffHost {
  public enum State: Equatable { case off, offline, waiting, connected(String) }
  public var onState: (State) -> Void = { _ in }
  public var onConnected: (String) -> Void = { _ in }
  public var locksAfterwards = false
  public var patience = 30.0
  public var desk = Desk()

  private let fleet: Fleet
  private let terminals = Terminals(first: .random(in: 1...1_000_000) * 1000), alerts: Alerts
  private lazy var stills = Stills(folder: desk.pictures)
  private var session: Session?
  private var awake: Assertion?, sleepWatch: SleepWatch?
  private lazy var rescue = Rescue(fleet: fleet, place: desk.neighborhood)
  private var lockLater: DispatchWorkItem?
  public private(set) var isAllowed = false

  public init(fleet: Fleet) {
    self.fleet = fleet
    alerts = Alerts(folder: fleet.folder)
    _ = webRTCSettings
    fleet.toHost = { [weak self] in self?.received(from: $0, $1, ice: $2) }
    fleet.onChange[ObjectIdentifier(self)] = { [weak self] in self?.checkFleet() }
    terminals.onAlert = { alert, number, folder in
      DispatchQueue.main.async { [weak self] in
        guard let self, isAllowed else { return }
        alerts.send(alert, from: [fleet.name, folder].compactMap { $0 }.joined(separator: " · "), terminal: number)
      }
    }
  }

  public func start() {
    guard !isAllowed else { return }
    isAllowed = true
    awake = Assertion(kIOPMAssertionTypePreventSystemSleep) // only holds on mains power
    _ = stills // deletes old pictures
    sleepWatch = SleepWatch { [weak self] in self?.woke() }
    fleet.need(.control, true)
    report()
  }

  public func stop() {
    guard isAllowed else { return }
    isAllowed = false
    session?.end(.off)
    stills.clear()
    lockLater?.cancel()
    (awake, sleepWatch) = (nil, nil)
    fleet.need(.control, false)
    report()
  }

  /// A Mac that was woken over the network falls asleep again within seconds, so this leaves the other device time to connect.
  private func woke() {
    fleet.woke()
    guard SleepWatch.isOnMains else { return }
    let staying = Assertion(kIOPMAssertNetworkClientActive)
    DispatchQueue.main.asyncAfter(deadline: .now() + 120) { withExtendedLifetime(staying) {} }
  }

  public func disconnect() { session?.end(.ended) }

  public func willQuit() { session?.willQuit() }

  private func report() {
    onState(!isAllowed ? .off : session?.isConnected == true ? .connected(session!.controller.name) : fleet.isCurrent ? .waiting : .offline)
  }

  private func checkFleet() {
    if let session, !fleet.isTrusted(session.controller.id) { session.end(.ended) }
    alerts.forget { !self.fleet.isTrusted($0) }
    report()
  }

  private func received(from device: Fleet.Device, _ signal: Signal, ice: [RTCIceServer]?) {
    guard signal.k == "hello" else {
      if signal.s == session?.id, device.id == session?.controller.id { session?.received(signal) }
      return
    }
    func refuse(_ why: Session.End) { fleet.signal(Signal(k: "bye", s: signal.s, why: why.rawValue), to: device.id) }
    guard isAllowed else { return refuse(.off) }
    guard signal.v ?? 0 >= Fleet.version else { return refuse(.update) }
    if let session, session.controller.id != device.id {
      if signal.take != true { return refuse(.busy) }
      session.end(.taken)
    } else { session?.end(.lost) }
    let new = Session(id: signal.s, controller: device, ice: ice ?? [], terminals: terminals, alerts: alerts, stills: stills, rescue: rescue, desk: desk) { [fleet] signal in
      if Thread.isMainThread { fleet.signal(signal, to: device.id) } else { DispatchQueue.main.async { fleet.signal(signal, to: device.id) } }
    }
    new.onConnected = { [weak self, weak new] in
      guard let self, let new, session === new else { return }
      if !new.isErrand { lockLater?.cancel() }
      fleet.busy = device.id
      onConnected(device.name)
      report()
    }
    new.onAway = { [weak self, weak new] isAway in
      guard let self, session === new else { return }
      lockLater?.cancel()
      if isAway { lockSoon() }
    }
    new.onEnd = { [weak self, weak new] why, wasConnected in
      guard let self, session === new else { return }
      session = nil
      fleet.busy = ""
      if wasConnected, let new, !new.isErrand { lockIfWanted(after: why, wasAway: new.isAway) }
      report()
    }
    session = new
    new.offer()
  }

  private func lockIfWanted(after why: Session.End, wasAway: Bool) {
    guard why == .closed || why == .lost else { lockLater?.cancel(); return }
    guard !wasAway else { return } // it is locked by now or soon will be, and someone may have unlocked it since
    if why == .lost { lockSoon() } else if locksAfterwards { desk.lock() }
  }

  private func lockSoon() {
    guard locksAfterwards else { return }
    let item = DispatchWorkItem { [weak self] in if self?.locksAfterwards == true { self?.desk.lock() } }
    lockLater = item
    DispatchQueue.main.asyncAfter(deadline: .now() + patience, execute: item)
  }
}

final class Assertion {
  private var id = IOPMAssertionID(0)
  init(_ type: String) { IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Skiff remote control" as CFString, &id) }
  deinit { IOPMAssertionRelease(id) }
}
