import CryptoKit
import Foundation

/// Where to reach the phones that want alerts. These go through each phone's push service, which can't read them. Use it on the main thread.
final class Alerts {
  struct Phone: Codable, Equatable {
    let url: String, key: Data, secret: Data

    init?(url: String, key: String, secret: String) {
      guard let address = URL(string: url), address.scheme == "https", address.host() != nil, let key = unbase64url(key), let secret = unbase64url(secret),
        secret.count == 16, (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil else { return nil }
      (self.url, self.key, self.secret) = (url, key, secret)
    }
  }

  private struct Book: Codable { var key = P256.Signing.PrivateKey().rawRepresentation, phones: [String: Phone] = [:] }

  private let file: URL
  private var book: Book, newest: [Int: Int] = [:]

  init(folder: URL) {
    file = folder.appending(path: "alerts.json")
    book = (try? JSONDecoder().decode(Book.self, from: Data(contentsOf: file))) ?? Book()
  }

  /// The push service only takes messages for a phone from whoever has the private half.
  var key: String { (try? P256.Signing.PrivateKey(rawRepresentation: book.key)).map { base64url($0.publicKey.x963Representation) } ?? "" }
  func reaches(_ id: String) -> Bool { book.phones[id] != nil }

  func set(_ phone: Phone?, for id: String) {
    guard book.phones[id] != phone else { return }
    book.phones[id] = phone
    do {
      let fresh = file.appendingPathExtension("new")
      try? FileManager.default.removeItem(at: fresh)
      guard FileManager.default.createFile(atPath: fresh.path, contents: try JSONEncoder().encode(book), attributes: [.posixPermissions: 0o600]),
        Darwin.rename(fresh.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    } catch { NSLog("Skiff: could not save who gets alerts: \(error)") }
  }

  func forget(where isGone: (String) -> Bool) { for id in book.phones.keys where isGone(id) { set(nil, for: id) } }

  func send(_ alert: Alert, from mac: String, terminal: Int) {
    guard let text = try? JSONEncoder().encode(["title": alert.title, "text": alert.text, "mac": mac, "terminal": String(terminal)]) else { return }
    let number = newest[terminal, default: 0] + 1
    newest[terminal] = number
    for (id, phone) in book.phones {
      Task { @MainActor in
        if await !deliver(text, topic: topic(terminal), to: phone, while: { self.newest[terminal] == number }), book.phones[id] == phone { set(nil, for: id) }
      }
    }
  }

  /// A newer alert replaces one from the same terminal that is still on its way. The push service only sees that they belong together.
  private func topic(_ terminal: Int) -> String {
    String(base64url(Data(HMAC<SHA256>.authenticationCode(for: Data("terminal \(terminal)".utf8), using: SymmetricKey(data: book.key)))).prefix(32))
  }

  /// False if the phone can't be reached there any more.
  private func deliver(_ text: Data, topic: String, to phone: Phone, while isNewest: @MainActor () -> Bool) async -> Bool {
    for wait in [0, 5, 60] {
      try? await Task.sleep(for: .seconds(wait))
      guard await isNewest() else { return true }
      do {
        var request = URLRequest(url: URL(string: phone.url)!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = try Self.seal(text, for: phone, paddedTo: 2048)
        for (name, value) in ["Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream", "TTL": "43200", "Urgency": "high", "Topic": topic, "Authorization": try authorization(for: request.url!)] {
          request.setValue(value, forHTTPHeaderField: name)
        }
        let status = (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) { return true }
        NSLog("Skiff: the push service answered \(status)")
        if status == 404 || status == 410 { return false }
        if status != 429, status < 500 { return true }
      } catch { NSLog("Skiff: could not send an alert: \(error)") }
    }
    return true
  }

  /// RFC 8292.
  private func authorization(for url: URL) throws -> String {
    let origin = "https://\(url.host()!)" + (url.port.map { ":\($0)" } ?? "")
    let claims = "{\"aud\":\"\(origin)\",\"exp\":\(Int(Date().timeIntervalSince1970) + 43_200)}"
    let text = base64url(Data("{\"typ\":\"JWT\",\"alg\":\"ES256\"}".utf8)) + "." + base64url(Data(claims.utf8))
    let signature = try P256.Signing.PrivateKey(rawRepresentation: book.key).signature(for: Data(text.utf8)).rawRepresentation
    return "vapid t=\(text).\(base64url(signature)), k=\(key)"
  }

  /// RFC 8291. Padding hides from the push service how long the text is.
  static func seal(_ text: Data, for phone: Phone, paddedTo length: Int = 0, own: P256.KeyAgreement.PrivateKey = .init(), salt: Data = randomBytes(16)) throws -> Data {
    let mine = own.publicKey.x963Representation
    let shared = try own.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: phone.key))
    let input = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: phone.secret, sharedInfo: Data("WebPush: info\0".utf8) + phone.key + mine, outputByteCount: 32)
    func derive(_ purpose: String, _ count: Int) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data("Content-Encoding: \(purpose)\0".utf8), outputByteCount: count) }
    let nonce = try AES.GCM.Nonce(data: derive("nonce", 12).withUnsafeBytes { Data($0) })
    let box = try AES.GCM.seal(text + [2] + Data(count: max(0, length - text.count)), using: derive("aes128gcm", 16), nonce: nonce)
    return salt + [0, 0, 16, 0, UInt8(mine.count)] + mine + box.ciphertext + box.tag // records of 4096 bytes, of which this is the only one
  }
}
