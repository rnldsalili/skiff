import WebRTC
import XCTest
@testable import SkiffCore

/// The other end of a session, in the same process.
private final class Phone: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
  var toMac: (Signal) -> Void = { _ in }
  private(set) var heard: [Message] = [] // only on the main thread
  private let factory = RTCPeerConnectionFactory()
  private lazy var peer = factory.peerConnection(with: RTCConfiguration(), constraints: Self.none, delegate: self)!
  private var control: RTCDataChannel?
  private static let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

  func received(_ signal: Signal) {
    guard let sdp = signal.sdp else { return }
    if signal.k == "ice" { return peer.add(RTCIceCandidate(sdp: sdp, sdpMLineIndex: signal.line ?? 0, sdpMid: signal.mid)) { _ in } }
    peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: sdp)) { [self] _ in
      peer.answer(for: Self.none) { [self] answer, _ in
        peer.setLocalDescription(answer!) { [self] _ in toMac(Signal(k: "answer", s: signal.s, sdp: answer!.sdp)) }
      }
    }
  }

  func say(_ message: Message) { control?.sendData(RTCDataBuffer(data: try! JSONEncoder().encode(message), isBinary: false)) }
  func close() { peer.close() }

  func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    if let message = try? JSONDecoder().decode(Message.self, from: buffer.data) { DispatchQueue.main.async { self.heard.append(message) } }
  }
  func dataChannelDidChangeState(_ channel: RTCDataChannel) { if channel.readyState == .open { say(Message(t: "ready")) } }
  func peerConnection(_ peer: RTCPeerConnection, didOpen channel: RTCDataChannel) {
    guard channel.label == "control" else { return }
    control = channel
    channel.delegate = self
    if channel.readyState == .open { say(Message(t: "ready")) }
  }
  func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) { toMac(Signal(k: "ice", s: "", sdp: candidate.sdp, mid: candidate.sdpMid, line: candidate.sdpMLineIndex)) }
  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
  func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
  func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
  func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}

final class BrowserTests: XCTestCase {
  func testThePhoneAsksForTheBrowser() throws {
    _ = webRTCSettings
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let controller = try JSONDecoder().decode(Fleet.Device.self, from: Data(#"{"id":"phone","key":"","name":"Phone","kind":"android","v":2,"online":true,"host":false,"busy":"","seen":0}"#.utf8))
    var asked = 0, answer: pid_t? = getpid(), desk = Desk()
    let real = [Display(id: 1, name: "One", frame: CGRect(x: 0, y: 0, width: 640, height: 360), scale: 1), Display(id: 2, name: "Two", frame: CGRect(x: 640, y: 0, width: 800, height: 600), scale: 1)]
    desk.demo = .init(displays: real) { _, _ in }
    desk.clipboard = NSPasteboard(name: .init(folder.lastPathComponent))
    (desk.downloads, desk.pictures, desk.home) = (folder, folder, folder)
    desk.openBrowser = { onDone in asked += 1; onDone(answer) }
    let fleet = Fleet(folder: folder), phone = Phone()
    let session = Session(id: "s", controller: controller, ice: [], terminals: Terminals(), alerts: Alerts(folder: folder), stills: Stills(folder: folder), rescue: Rescue(fleet: fleet, place: Neighborhood()), desk: desk) { phone.received($0) }
    phone.toMac = { signal in DispatchQueue.main.async { session.received(signal) } }
    defer { session.end(.closed); phone.close() }
    func expect(_ what: String, _ isDone: () -> Bool) {
      let end = Date(timeIntervalSinceNow: 10)
      while !isDone(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
      XCTAssertTrue(isDone(), what)
    }
    func shown() -> Int? { phone.heard.last { $0.t == "displays" }?.n }

    session.offer()
    expect("the Mac says that it can") { phone.heard.contains { $0.t == "can" && $0.m?.contains("browser") == true } }
    phone.say(Message(t: "display", n: 2))
    expect("shows the second display") { shown() == 2 }
    phone.say(Message(t: "browser"))
    expect("opens the browser") { asked == 1 }
    phone.say(Message(t: "shape", w: 600, h: 1100, on: true))
    expect("adds the phone's display") { shown() == 1000 }
    phone.say(Message(t: "display", n: 2))
    expect("shows the second one again") { shown() == 2 }
    phone.say(Message(t: "browser"))
    expect("goes back to the phone's display for the browser") { asked == 2 && shown() == 1000 }
    XCTAssertFalse(phone.heard.contains { $0.t == "note" })
    answer = nil
    phone.say(Message(t: "browser"))
    expect("says that it didn't open") { phone.heard.last { $0.t == "note" }?.s?.contains("browser") == true }
  }

  func testOnlyTheBrowserThatWasAskedForLeavesFullScreen() {
    func step(minimized: Bool = false, full: Bool = false, here: Bool = false, called: Bool = true) -> Windows.Step { Windows.step(isMinimized: minimized, isFull: full, isHere: here, isCalled: called) }
    XCTAssertEqual(step(), .take)
    XCTAssertEqual(step(minimized: true), .wait, "it is still on its way out of the Dock")
    XCTAssertEqual(step(full: true), .leaveFullScreen)
    XCTAssertEqual(step(full: true, called: false), .take, "which leaves a full screen window alone")
    XCTAssertEqual(step(full: true, here: true), .take, "the user made it full on the phone's display")
  }
}
