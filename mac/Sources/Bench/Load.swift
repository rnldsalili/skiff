import Foundation
import SkiffCore
import WebRTC

/// A big download beside the picture, and a key every 50 ms that tells how long the way there and back takes meanwhile.
final class Load: NSObject, RTCDataChannelDelegate {
  private let bulk: RTCDataChannel, keys: RTCDataChannel, isPaced: Bool, lane = Flow.Lane(), lock = NSLock()
  let flow = Flow()
  private var far: [RTCDataChannel] = [], arrived: Int64 = 0, trips: [Double] = [], began = 0.0

  init(from mac: Peer, to phone: Peer, isPaced: Bool) {
    self.isPaced = isPaced
    bulk = mac.pc.dataChannel(forLabel: "bulk", configuration: RTCDataChannelConfiguration())!
    keys = mac.pc.dataChannel(forLabel: "keys", configuration: RTCDataChannelConfiguration())!
    super.init()
    (bulk.delegate, keys.delegate) = (self, self)
    phone.onChannel = { [unowned self] channel in channel.delegate = self; lock.withLock { far.append(channel) } }
  }

  func start() {
    began = nowMs()
    Thread.detachNewThread { [self] in
      while true {
        let count = isPaced ? flow.piece : 16_384
        guard bulk.readyState == .open, isPaced ? flow.take(count, on: lane) : bulk.bufferedAmount < 262_144 else { usleep(2_000); continue }
        bulk.sendData(RTCDataBuffer(data: Data(count: count), isBinary: true))
      }
    }
    Thread.detachNewThread { [self] in
      while true {
        usleep(50_000)
        if let key = lock.withLock({ far.first { $0.label == "keys" } }), key.readyState == .open { key.sendData(RTCDataBuffer(data: withUnsafeBytes(of: nowMs()) { Data($0) }, isBinary: true)) }
      }
    }
  }

  func dataChannelDidChangeState(_ channel: RTCDataChannel) {}
  func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    let data = buffer.data
    if channel === bulk { flow.got(data.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }, on: lane) }
    else if channel === keys { DispatchQueue.global().async { channel.sendData(buffer) } }
    else if channel.label == "keys" { lock.withLock { trips.append(nowMs() - data.withUnsafeBytes { $0.loadUnaligned(as: Double.self) }) } }
    else {
      let total = lock.withLock { arrived += Int64(data.count); return arrived }
      DispatchQueue.global().async { channel.sendData(RTCDataBuffer(data: withUnsafeBytes(of: total) { Data($0) }, isBinary: true)) }
    }
  }

  func report() -> String {
    let (total, trips) = lock.withLock { (arrived, trips.sorted()) }
    guard !trips.isEmpty else { return "no key arrived" }
    return String(format: "download %.0f kbps | a key there and back p50 %.0f p95 %.0f max %.0f ms", Double(total) * 8 / (nowMs() - began), trips[trips.count / 2], trips[trips.count * 95 / 100], trips.last!)
  }
}
