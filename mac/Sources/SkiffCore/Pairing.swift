import CryptoKit
import Foundation

/// The one secret that the two devices share, plus where they meet. Written by setup.sh.
public struct Pairing: Codable {
  public let url: String
  public let secret: Data

  public static let file = URL.applicationSupportDirectory.appending(path: "Skiff/config.json")
  public static func load() -> Pairing? {
    guard let pairing = try? JSONDecoder().decode(Pairing.self, from: Data(contentsOf: file)), pairing.secret.count == 32 else { return nil }
    return pairing
  }

  public init(url: String, secret: Data) { (self.url, self.secret) = (url, secret) }

  /// Reads what the other Mac's pairing window gives out, or returns nil if it is something else.
  public init?(code: String) {
    let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "|")
    guard parts.count == 3, parts[0] == "skiff1", let url = URL(string: parts[1]), ["ws", "wss"].contains(url.scheme), url.host() != nil,
      let secret = Data(base64Encoded: parts[2]), secret.count == 32 else { return nil }
    self.init(url: parts[1], secret: secret)
  }

  /// What the QR code holds.
  public var code: String { "skiff1|\(url)|\(secret.base64EncodedString())" }

  private func derive(_ purpose: String) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: Data(purpose.utf8), using: SymmetricKey(data: secret)))
  }

  /// Lets us into the meeting point. Cloudflare sees this one, and cannot work back to the secret.
  var room: String { derive("room").map { String(format: "%02x", $0) }.joined() }

  /// Sealed messages carry the encryption fingerprints, so nobody in between can swap in their own.
  func seal(_ message: Data, from sender: String) throws -> String {
    try AES.GCM.seal(message, using: SymmetricKey(data: derive("signal")), authenticating: Data(sender.utf8)).combined!.base64EncodedString()
  }

  func open(_ text: String, from sender: String) -> Data? {
    guard let data = Data(base64Encoded: text), let box = try? AES.GCM.SealedBox(combined: data) else { return nil }
    return try? AES.GCM.open(box, using: SymmetricKey(data: derive("signal")), authenticating: Data(sender.utf8))
  }
}
