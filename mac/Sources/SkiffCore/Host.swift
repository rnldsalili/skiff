import AppKit
import IOKit.pwr_mgt
import WebRTC

/// Everything the two devices say to each other once connected, except video and terminal bytes.
struct Message: Codable {
  var t: String
  var n: Int?, x: Double?, y: Double?, w: Double?, h: Double?, pw: Int?, ph: Int?
  var b: String?, c: Int?, s: String?, m: [String]?, at: Double?, on: Bool?
}

/// What travels sealed through Cloudflare while connecting.
struct Signal: Codable {
  var k: String, s: String
  var sdp: String?, mid: String?, line: Int32?
}

/// What the Worker itself says: how to get through to each other, and whether the Mac is there.
struct Relay: Decodable {
  struct Server: Decodable { let urls: [String], username: String?, credential: String? }
  let ice: [Server]?, mac: Bool?
  var servers: [RTCIceServer]? { ice?.map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) } }
}

public final class SkiffHost {
  public enum State { case offline, waiting, connected }
  public var onState: (State) -> Void = { _ in }

  /// For tests: shows this instead of the real screen, and passes events here instead of to the Mac.
  public var demo: (size: CGSize, start: (@escaping (CVPixelBuffer, Double, [CGRect]?) -> Void) -> Void, post: (CGEvent) -> Void)?

  private let pairing: Pairing
  private let terminal = Terminal()
  private var meeting: Meeting!
  private var ice: [RTCIceServer] = []
  private var session: Session?
  private var isOnline = false
  private var awake = Assertion(kIOPMAssertionTypePreventSystemSleep) // only holds on mains power

  public init(pairing: Pairing) {
    self.pairing = pairing
    // The other device must show frames on arrival instead of smoothing them out.
    RTCInitFieldTrialDictionary(["WebRTC-ForceSendPlayoutDelay": "min_ms:0,max_ms:0", "WebRTC-FrameDropper": "Disabled"])
    meeting = Meeting(pairing: pairing, role: "mac") { text in
      DispatchQueue.main.async { [weak self] in self?.received(text) }
    } onOnline: { online in
      DispatchQueue.main.async { [weak self] in self?.isOnline = online; self?.report() }
    }
  }

  public func start() {
    meeting.start()
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
      self?.meeting.reconnectNow()
    }
  }

  public func disconnect() { session?.close() }

  private func report() { onState(session?.isConnected == true ? .connected : isOnline ? .waiting : .offline) }

  private func received(_ text: String) {
    if text.hasPrefix("{") { // from the Worker itself
      if let servers = (try? JSONDecoder().decode(Relay.self, from: Data(text.utf8)))?.servers { ice = servers }
      return
    }
    guard let data = pairing.open(text, from: "phone"), let signal = try? JSONDecoder().decode(Signal.self, from: data) else { return }
    if signal.k == "hello" {
      session?.close()
      let new = Session(id: signal.s, ice: ice, terminal: terminal, demo: demo) { [weak self] signal in
        guard let self, let data = try? JSONEncoder().encode(signal), let text = try? pairing.seal(data, from: "mac") else { return }
        meeting.send(text)
      }
      new.onChange = { [weak self, weak new] ended in
        DispatchQueue.main.async {
          if ended, let self, self.session === new { self.session = nil }
          self?.report()
        }
      }
      session = new
      new.offer()
    } else if signal.s == session?.id {
      session?.received(signal)
    }
  }
}

/// Asks macOS not to sleep for as long as this exists.
final class Assertion {
  private var id = IOPMAssertionID(0)
  init(_ type: String) { IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Skiff remote control" as CFString, &id) }
  deinit { IOPMAssertionRelease(id) }
}
