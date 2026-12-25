import Foundation
import WebRTC

/// A channel that the other device opened, after this Mac said that it `can`.
final class Pipe: NSObject, RTCDataChannelDelegate {
  static let labels = ["browse", "web"]
  var onClosed: () -> Void = {}
  private let channel: RTCDataChannel, take: (_ data: Data, _ isBinary: Bool) -> Void, stop: () -> Void

  /// nil if this Mac knows no such channel.
  init?(_ channel: RTCDataChannel, flow: Flow, home: URL, terminal: @escaping () -> String?) {
    let send = { [weak channel] (data: Data, isBinary: Bool) in channel?.readyState == .open && channel?.sendData(RTCDataBuffer(data: data, isBinary: isBinary)) == true }
    self.channel = channel
    switch channel.label {
    case "browse":
      let giver = FileGiver(home: home, terminal: terminal, flow: flow, send: send)
      (take, stop) = (giver.take, giver.close)
    case "web":
      let tunnel = Tunnel(flow: flow, send: send)
      (take, stop) = (tunnel.take, tunnel.close)
    default: return nil
    }
    super.init()
    channel.delegate = self
  }

  func close() {
    channel.delegate = nil
    stop()
    channel.close()
  }

  func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) { take(buffer.data, buffer.isBinary) }

  func dataChannelDidChangeState(_ channel: RTCDataChannel) {
    guard channel.readyState == .closed else { return }
    stop()
    onClosed()
  }
}
