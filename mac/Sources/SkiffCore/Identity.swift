import CryptoKit
import Foundation

public struct Problem: LocalizedError {
  public let errorDescription: String?
  public init(_ text: String) { errorDescription = text }
}

extension Error {
  /// What to tell the user. Only our own sentences are fit for that, so anything else goes to the log.
  public func plain(_ otherwise: String) -> String {
    if let problem = self as? Problem { return problem.localizedDescription }
    NSLog("Skiff: \(self)")
    return otherwise
  }
}

/// On Macs with a Secure Enclave the private key never leaves it, so a copied file is useless elsewhere.
struct DeviceKey: Codable {
  let key: String
  private let secret: Data, isInEnclave: Bool
  var id: String { Self.id(of: key)! }

  init() {
    // The default only works while the screen is unlocked, and this Mac must answer while it is locked too.
    let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil)!
    if SecureEnclave.isAvailable, let made = try? SecureEnclave.P256.Signing.PrivateKey(accessControl: access) {
      self.init(public: made.publicKey, secret: made.dataRepresentation, isInEnclave: true)
    } else { self.init(P256.Signing.PrivateKey()) }
  }

  init(_ made: P256.Signing.PrivateKey) { self.init(public: made.publicKey, secret: made.rawRepresentation, isInEnclave: false) }

  private init(public key: P256.Signing.PublicKey, secret: Data, isInEnclave: Bool) {
    (self.key, self.secret, self.isInEnclave) = (key.x963Representation.base64EncodedString(), secret, isInEnclave)
  }

  func sign(_ text: String) throws -> String {
    let data = Data(text.utf8)
    let signature = isInEnclave ? try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: secret).signature(for: data)
      : try P256.Signing.PrivateKey(rawRepresentation: secret).signature(for: data)
    return signature.derRepresentation.base64EncodedString()
  }

  /// Nobody can put another key under an existing id.
  static func id(of key: String) -> String? {
    guard let data = Data(base64Encoded: key), data.count == 65, (try? P256.Signing.PublicKey(x963Representation: data)) != nil else { return nil }
    return String(hex(SHA256.hash(data: data)).prefix(32))
  }

  static func isSigned(_ text: String, _ signature: String, by key: String) -> Bool {
    guard let data = Data(base64Encoded: key), let key = try? P256.Signing.PublicKey(x963Representation: data),
      let der = Data(base64Encoded: signature), let signature = try? P256.Signing.ECDSASignature(derRepresentation: der) else { return false }
    return key.isValidSignature(signature, for: Data(text.utf8))
  }
}

func isId(_ text: String) -> Bool { text.count == 32 && text.allSatisfy { "0123456789abcdef".contains($0) } }
func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
func randomBytes(_ count: Int) -> Data { SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) } }
func base64url(_ data: Data) -> String {
  data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

func unbase64url(_ text: String) -> Data? {
  let bare = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "=", with: "")
  return Data(base64Encoded: bare + String(repeating: "=", count: (4 - bare.count % 4) % 4))
}

public struct PairingCode: Equatable {
  let url: String, group: String, inviter: String, secret: String

  init(url: String, group: String, inviter: String, secret: String = hex(randomBytes(16))) {
    (self.url, self.group, self.inviter, self.secret) = (url, group, inviter, secret)
  }

  public init(_ text: String) throws {
    let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "|")
    if parts[0] == "skiff1" { throw Problem("That code comes from an older Skiff. Update Skiff on the other Mac, then copy a new code.") }
    guard parts.count == 5, parts[0] == "skiff2", let url = URL(string: parts[1]), ["ws", "wss"].contains(url.scheme), url.host() != nil,
      !parts[1].hasSuffix("/"), parts[2...].allSatisfy(isId) else {
      throw Problem("That isn’t a Skiff code. On the other Mac, click the sailboat in the menu bar, choose Pair a Device and click Copy Code.")
    }
    self.init(url: parts[1], group: parts[2], inviter: parts[3], secret: parts[4])
  }

  public var text: String { "skiff2|\(url)|\(group)|\(inviter)|\(secret)" }

  /// The Worker only learns this, so it cannot let itself in.
  var invite: String { hex(SHA256.hash(data: Data("skiff2|invite|\(secret)".utf8))) }

  func proof(for id: String) -> String {
    hex(HMAC<SHA256>.authenticationCode(for: Data("skiff2|join|\(group)|\(id)".utf8), using: SymmetricKey(data: Data(secret.utf8))))
  }
}

/// Kept here, because the Worker must not be able to add a device.
struct Trust: Codable, Equatable {
  /// Public keys by id. Empty while no listed device has the id we were told to trust.
  private(set) var trusted: [String: String] = [:]
  private(set) var dropped: Set<String> = []
  /// After signing in, only the Worker says who let this device in, so nobody is trusted before the user has compared the codes.
  private(set) var isUnconfirmed = false

  init(inviter: String? = nil, isUnconfirmed: Bool = false) {
    if let inviter { trusted[inviter] = "" }
    self.isUnconfirmed = isUnconfirmed
  }

  mutating func confirm(_ approver: String) { trusted[approver] = ""; isUnconfirmed = false }
  mutating func drop(_ id: String) { trusted[id] = nil; dropped.insert(id) }

  func key(of id: String) -> String? { trusted[id].flatMap { $0.isEmpty ? nil : $0 } }

  mutating func update(listed keys: [String: String], adds: [Vouch], me: (id: String, key: String), group: String) {
    if isUnconfirmed { return }
    let listed = keys.filter { $0.key != me.id && DeviceKey.id(of: $0.value) == $0.key }
    for (id, key) in listed where trusted[id] == "" { trusted[id] = key }
    var isDone = false
    while !isDone {
      isDone = true
      for add in adds where listed[add.id] != nil && trusted[add.id] == nil && !dropped.contains(add.id) {
        guard let signer = add.by == me.id ? me.key : key(of: add.by), DeviceKey.isSigned(Vouch.text(group, add.id), add.sig, by: signer) else { continue }
        trusted[add.id] = listed[add.id]
        isDone = false
      }
    }
    for id in trusted.keys where listed[id] == nil { drop(id) }
  }
}

struct Vouch: Codable, Equatable {
  let id: String
  var by = ""
  let sig: String
  static func text(_ group: String, _ id: String) -> String { "skiff2|add|\(group)|\(id)" }
}
