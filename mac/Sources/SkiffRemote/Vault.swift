import LocalAuthentication
import Security
import SkiffCore

/// Keeps the pairing in the Keychain, and opens it only after Touch ID or your password.
enum Vault {
  private static let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "dev.skiff.remote", kSecAttrAccount: "pairing"]

  static var isPaired: Bool { SecItemCopyMatching(item as CFDictionary, nil) == errSecSuccess }

  static func save(_ pairing: Pairing) throws {
    forget()
    try check(SecItemAdd(item.merging([kSecValueData: Data(pairing.code.utf8)]) { $1 } as CFDictionary, nil))
  }

  static func load() async throws -> Pairing? {
    let context = LAContext()
    context.touchIDAuthenticationAllowableReuseDuration = 300 // no second prompt right after you unlocked this Mac
    try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "connect to your other Mac")
    var data: CFTypeRef?
    let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &data)
    if status == errSecItemNotFound { return nil }
    try check(status)
    return (data as? Data).flatMap { Pairing(code: String(decoding: $0, as: UTF8.self)) }
  }

  static func forget() { SecItemDelete(item as CFDictionary) }

  private static func check(_ status: OSStatus) throws {
    if status != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }
}
