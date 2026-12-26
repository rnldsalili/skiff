// Usage: Bench <kbps> <round trip ms> <loss %> [builtin, or hevc] [bulk: a download at the same time, or flood: one that holds nothing back], or Bench host, control, shape, devices, rescue or touch
import AppKit
import SkiffCore
import WebRTC

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
if arguments.count == 4, arguments[1] == "window" { runTestWindow(x: Double(arguments[2])!, y: Double(arguments[3])!) }
if arguments.count == 2, arguments[1] == "touch" { runTouch() }
if arguments.count > 3, arguments[1] == "shape" { await runShape(code: arguments[2], folder: URL(filePath: arguments[3])) }
if arguments.count > 4 {
  if arguments[1] == "host" { runDemoHost(url: arguments[2], setup: arguments[3], folder: URL(filePath: arguments[4]), showsScreen: arguments.contains("screen")) }
  if arguments[1] == "devices" { await runDevices(url: arguments[2], setup: arguments[3], folder: URL(filePath: arguments[4])) }
  if arguments[1] == "rescue" { await runRescue(url: arguments[2], setup: arguments[3], folder: URL(filePath: arguments[4]), ssh: arguments.count > 6 ? (Int(arguments[5])!, try String(contentsOfFile: arguments[6], encoding: .utf8)) : nil) }
  if arguments[1] == "control" { await runControl(code: arguments[2], folder: URL(filePath: arguments[3]), hostFolder: URL(filePath: arguments[4]), hold: arguments.contains("hold")) }
}
let kbps = Double(arguments[1])!, roundTrip = Double(arguments[2])!, loss = Double(arguments[3])! / 100
let builtin = arguments.contains("builtin"), hevc = arguments.contains("hevc")
let (W, H) = (1080, 2280)

final class Hop {
  let fd = socket(AF_INET, SOCK_DGRAM, 0)
  private(set) var port: UInt16 = 0
  var target = sockaddr_in()
  var exit: Hop!
  private var free = 0.0
  private(set) var bytes = 0
  init() {
    var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET)
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size); getsockname(fd, $0, &size) } }
    port = UInt16(bigEndian: address.sin_port)
  }
  func run() {
    let later = DispatchQueue(label: "hop", qos: .userInteractive)
    Thread.detachNewThread { [self] in
      var buffer = [UInt8](repeating: 0, count: 2048)
      while true {
        let count = recv(fd, &buffer, buffer.count, 0)
        guard count > 0 else { continue }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e6
        free = max(free, now)
        if Double.random(in: 0..<1) < loss || free - now > 300 { continue } // lost, or the router's 300 ms queue is full
        free += Double(count + 28) * 8 / kbps
        bytes += count
        let packet = Array(buffer[0..<count])
        later.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: UInt64((free + roundTrip / 2) * 1e6))) { [self] in
          withUnsafePointer(to: &target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = sendto(exit.fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
      }
    }
  }
}

final class Peer: NSObject, RTCPeerConnectionDelegate {
  var pc: RTCPeerConnection!, uplink: Uplink?, onCandidate: ((RTCIceCandidate) -> Void)?, onTrack: ((RTCVideoTrack) -> Void)?, onChannel: ((RTCDataChannel) -> Void)?
  func peerConnection(_ p: RTCPeerConnection, didGenerate c: RTCIceCandidate) { onCandidate?(c) }
  func peerConnection(_ p: RTCPeerConnection, didStartReceivingOn t: RTCRtpTransceiver) { (t.receiver.track as? RTCVideoTrack).map { onTrack?($0) } }
  func peerConnection(_ p: RTCPeerConnection, didChangeLocalCandidate l: RTCIceCandidate, remoteCandidate r: RTCIceCandidate, lastReceivedMs: Int32, changeReason: String) { uplink?.moved() }
  func peerConnection(_ p: RTCPeerConnection, didChange s: RTCSignalingState) {}
  func peerConnection(_ p: RTCPeerConnection, didAdd s: RTCMediaStream) {}
  func peerConnection(_ p: RTCPeerConnection, didRemove s: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ p: RTCPeerConnection) {}
  func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceConnectionState) {}
  func peerConnection(_ p: RTCPeerConnection, didChange s: RTCIceGatheringState) {}
  func peerConnection(_ p: RTCPeerConnection, didRemove c: [RTCIceCandidate]) {}
  func peerConnection(_ p: RTCPeerConnection, didOpen d: RTCDataChannel) { onChannel?(d) }
}

let now = { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
final class Sink: NSObject, RTCVideoRenderer {
  let lock = NSLock()
  var got: [(at: Double, frame: Int, tag: Int)] = [], last: [UInt8]?, history: [(Double, [UInt8])] = []
  func setSize(_ size: CGSize) {}
  func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame, let pixels = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer else { return }
    let at = now(), y = luma(pixels), row = CVPixelBufferGetWidth(pixels)
    let id = (0..<16).reduce(0) { $0 | (y[16 * row + $1 * 32 + 16] > 128 ? 1 << $1 : 0) }
    lock.withLock { got.append((at, id, frame.rotation.rawValue / 90)); last = y; if id >= 420 { history.append((at, y)) } }
  }
}
func luma(_ p: CVPixelBuffer) -> [UInt8] {
  CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
  let w = CVPixelBufferGetWidth(p), h = CVPixelBufferGetHeight(p), stride = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
  var out = [UInt8](repeating: 0, count: w * h)
  let base = CVPixelBufferGetBaseAddressOfPlane(p, 0)!
  for r in 0..<h { out.withUnsafeMutableBytes { _ = memcpy($0.baseAddress! + r * w, base + r * stride, w) } }
  // The decoder answers in full range, the source is in video range.
  if CVPixelBufferGetPixelFormatType(p) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange { for i in out.indices { out[i] = UInt8(16 + Int(out[i]) * 219 / 255) } }
  return out
}
func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
  var sum = 0; for i in 0..<min(a.count, b.count) { let d = Int(a[i]) - Int(b[i]); sum += d * d }
  return sum == 0 ? 99 : 10 * log10(255 * 255 * Double(a.count) / Double(sum))
}

let page: CGImage = {
  let c = CGContext(data: nil, width: W * 2, height: H * 3, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
  for side in 0..<2 {
    c.setFillColor(side == 0 ? CGColor(gray: 0.12, alpha: 1) : CGColor(gray: 0.97, alpha: 1)); c.fill(CGRect(x: side * W, y: 0, width: W, height: H * 3))
    let font = CTFontCreateWithName((side == 0 ? "Menlo" : "Helvetica") as CFString, 26, nil)
    for i in 0..<(H * 3 / 38) {
      let text = "\(i) func handle_\(i * 7919 % 1000 + side)(x: Int) -> Result { cache[\(i * 104729 % 9999)] ?? fetch() }"
      let color = side == 0 ? [NSColor.systemTeal, .systemOrange, .white, .systemGreen][i % 4].cgColor : NSColor.black.cgColor
      c.textPosition = CGPoint(x: side * W + 20, y: i * 38 + 10)
      CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): color])), c)
    }
  }
  return c.makeImage()!
}()
func screen(_ id: Int, side: Int, scroll: Int, typed: Int) -> CVPixelBuffer {
  var p: CVPixelBuffer?
  CVPixelBufferCreate(nil, W, H, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
  CVPixelBufferLockBaseAddress(p!, []); defer { CVPixelBufferUnlockBaseAddress(p!, []) }
  let c = CGContext(data: CVPixelBufferGetBaseAddress(p!), width: W, height: H, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(p!), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
  c.draw(page, in: CGRect(x: -side * W, y: -scroll, width: W * 2, height: H * 3))
  c.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.9, alpha: 1)); c.fill(CGRect(x: 20, y: 700, width: typed * 14, height: 26))
  for b in 0..<16 { c.setFillColor(CGColor(gray: id >> b & 1 == 1 ? 1 : 0, alpha: 1)); c.fill(CGRect(x: b * 32, y: H - 32, width: 32, height: 32)) }
  return p!
}

_ = webRTCSettings
let pacer = Pacer()
let factory = builtin
  ? RTCPeerConnectionFactory(encoderFactory: RTCVideoEncoderFactoryH264(), decoderFactory: RTCVideoDecoderFactoryH264())
  : RTCPeerConnectionFactory(encoderFactory: EncoderFactory(pacer: pacer), decoderFactory: hevc ? BothDecoders() : RTCVideoDecoderFactoryH264())
let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan
let none = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
let mac = Peer(), phone = Peer(), toPhone = Hop(), toMac = Hop(), sink = Sink()
(toPhone.exit, toMac.exit) = (toMac, toPhone)
for p in [mac, phone] { p.pc = factory.peerConnection(with: config, constraints: none, delegate: p) }
func route(_ from: Peer, _ to: Peer, standIn: Hop) {
  var used = false
  from.onCandidate = { c in
    var f = c.sdp.split(separator: " ").map(String.init)
    guard !used, f[2].lowercased() == "udp", f[4].contains("."), f[7] == "host" else { return }
    used = true
    standIn.target.sin_family = sa_family_t(AF_INET); standIn.target.sin_port = in_port_t(UInt16(f[5])!).bigEndian; inet_pton(AF_INET, f[4], &standIn.target.sin_addr)
    f[5] = String(standIn.port)
    to.pc.add(RTCIceCandidate(sdp: f.joined(separator: " "), sdpMLineIndex: c.sdpMLineIndex, sdpMid: c.sdpMid)) { _ in }
  }
}
route(mac, phone, standIn: toMac); route(phone, mac, standIn: toPhone)
toPhone.run(); toMac.run()

let source = factory.videoSource(forScreenCast: true)
let feed = ScreenFeed(output: source, pacer: pacer)
mac.uplink = Uplink(mac.pc, showing: factory.videoTrack(with: source, trackId: "screen"))
let load = arguments.contains("bulk") || arguments.contains("flood") ? Load(from: mac, to: phone, isPaced: arguments.contains("bulk")) : nil
var track: RTCVideoTrack?
phone.onTrack = { track = $0; $0.add(sink) }
let offer = try await mac.pc.offer(for: none)
try await mac.pc.setLocalDescription(offer); try await phone.pc.setRemoteDescription(offer)
let answer = try await phone.pc.answer(for: none)
try await phone.pc.setLocalDescription(answer); try await mac.pc.setRemoteDescription(answer)
while mac.pc.connectionState != .connected { try await Task.sleep(nanoseconds: 5_000_000) }
mac.uplink?.opened()
load?.start()

var sent: [Double] = []
let jump = 420
var scrolled = 0
for i in 0..<jump + 1 {
  if i == 180 { scrolled = toPhone.bytes }
  let p = i < 180 ? screen(i, side: 0, scroll: i * 12, typed: 0) : i < jump ? screen(i, side: 0, scroll: 2160, typed: (i - 180) / 6) : screen(i, side: 1, scroll: 0, typed: 0)
  if i == 0 { feed.look(at: Viewport(id: 1, x: 0, y: 0, w: Double(W), h: Double(H), pw: W, ph: H)) }
  if i == jump { feed.look(at: Viewport(id: 2, x: 0, y: 0, w: Double(W), h: Double(H), pw: W, ph: H)) }
  if i >= 180, i < jump, i % 6 == 0 { feed.expectChange() }
  if i < 180 || i % 6 == 0 { load?.flow.makeRoom() }
  if i < 180 || i >= jump || i % 6 == 0 { feed.show(p, scale: 1, dirty: i >= 180 && i < jump ? [CGRect(x: 0, y: H - 726, width: W, height: 26), CGRect(x: 0, y: 0, width: 512, height: 32)] : nil); sent.append(now()) } else { sent.append(0) }
  try await Task.sleep(nanoseconds: 16_000_000)
}
try await Task.sleep(nanoseconds: 1_500_000_000)
let settled = toPhone.bytes
try await Task.sleep(nanoseconds: 1_000_000_000)

func stats() async -> String {
  let v = await mac.pc.statistics().statistics.values
  let out = v.first { $0.type == "outbound-rtp" }?.values as? [String: NSObject] ?? [:], pair = v.first { $0.type == "candidate-pair" && $0.values["nominated"] as? Bool == true }?.values as? [String: NSObject] ?? [:]
  let into = await phone.pc.statistics().statistics.values.first { $0.type == "inbound-rtp" }?.values as? [String: NSObject] ?? [:]
  func n(_ d: [String: NSObject], _ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }
  let codec = v.first { $0.id == out["codecId"] as? String }?.values["mimeType"] as? String ?? "no codec"
  return codec + String(format: ", estimate %.0f kbps, encoder target %.0f, encoded %.0f, keys %.0f, resent packets %.0f, full pictures asked %.0f, freezes %.0f, buffer wait %.0f ms", n(pair, "availableOutgoingBitrate") / 1000, n(out, "targetBitrate") / 1000, n(out, "framesEncoded"), n(out, "keyFramesEncoded"), n(out, "retransmittedPacketsSent"), n(out, "pliCount"), n(into, "freezeCount"), 1000 * n(into, "jitterBufferDelay") / max(1, n(into, "jitterBufferEmittedCount")))
}
let got = sink.lock.withLock { sink.got }
func report(_ name: String, _ range: Range<Int>) {
  var first: [Int: Double] = [:]
  for g in got where range.contains(g.frame) && first[g.frame] == nil { first[g.frame] = g.at }
  let delays = first.compactMap { sent[$0.key] > 0 ? $0.value - sent[$0.key] : nil }.sorted()
  let times = first.values.sorted(), gap = zip(times.dropFirst(), times).map { $0 - $1 }.max() ?? 0
  guard let last = delays.last else { return print(name, "nothing arrived") }
  print(String(format: "  %@ frames %d | delay p50 %.0f p95 %.0f max %.0f ms | longest gap %.0f ms", name, delays.count, delays[delays.count / 2], delays[Int(Double(delays.count) * 0.95)], last, gap))
}
/// Frames that never went out also count here, by the later one that showed their key.
func reportKeys(_ range: Range<Int>) {
  let delays = range.filter { sent[$0] > 0 }.compactMap { key in got.first { $0.frame >= key }.map { $0.at - sent[key] } }.sorted()
  guard let last = delays.last else { return }
  print(String(format: "  every key %d | delay p50 %.0f mean %.0f p95 %.0f max %.0f ms", delays.count, delays[delays.count / 2], delays.reduce(0, +) / Double(delays.count), delays[Int(Double(delays.count) * 0.95)], last))
}
print("\(builtin ? "built-in" : "low-latency") encoder, \(Int(kbps)) kbps, \(Int(roundTrip)) ms round trip, \(loss * 100)% loss")
report("scroll ", 60..<180); report("typing ", 200..<jump); reportKeys(200..<jump); report("jump   ", jump..<jump + 1)
let still = { () -> [UInt8] in let v = Viewport(id: 0, x: 0, y: 0, w: Double(W), h: Double(H), pw: W, ph: H); return luma(feed.preview(screen(jump, side: 1, scroll: 0, typed: 0), v)!) }()
print("  " + (await stats()) + ", sent \(scrolled / 1000) KB until the scrolling ended")
if let load { print("  " + load.report()) }
print("  sharpness after the jump: " + sink.history.prefix(14).map { String(format: "%.0fms %.1fdB", $0.0 - sent[jump], psnr($0.1, still)) }.joined(separator: ", "))
if let final = sink.last { print(String(format: "  sharpness of the still page %.1f dB | viewport tag on it %d (want 2) | idle traffic %.0f kbps", psnr(final, still), got.last!.tag, Double(toPhone.bytes - settled) * 8 / 1000)) }
exit(0)
