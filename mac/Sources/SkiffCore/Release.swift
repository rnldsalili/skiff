import CryptoKit
import Foundation

/// A newer Skiff that the server offers. The key built into this app decides whether it is genuine, not the server.
public struct Release: Decodable, Equatable {
  public let build: Int, version: String
  let url: String, sha256: String, sig: String

  /// Returns nil if this build is the newest.
  public static func newest(on server: String, after build: Int) async throws -> Release? {
    struct Feed: Decodable { let mac: Release? }
    guard let url = URL(string: Fleet.web(server) + "/releases.json") else { return nil }
    let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    switch (response as? HTTPURLResponse)?.statusCode {
    case 200: return try JSONDecoder().decode(Feed.self, from: data).mac.flatMap { $0.build > build ? $0 : nil }
    case 404: return nil // nothing published yet
    default: throw Problem("Skiff’s service has a problem right now. Try again in a few minutes.")
    }
  }

  /// Fetches the update and puts it in the place of `app`, which goes on running until it is restarted.
  public func install(from server: String, key: String, over app: URL) async throws {
    // macOS runs an app that was opened where it was downloaded from a copy that can't change.
    var place = statfs()
    if statfs(app.path, &place) == 0, place.f_flags & UInt32(MNT_RDONLY) != 0 { throw Problem("Quit Skiff, move it to your Applications folder and open it there. Then it can update itself.") }
    guard let url = URL(string: url, relativeTo: URL(string: Fleet.web(server))) else { throw Problem("The update couldn’t be downloaded. Try again later.") }
    let (file, response) = try await URLSession.shared.download(from: url)
    defer { try? FileManager.default.removeItem(at: file) }
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Problem("The update couldn’t be downloaded. Try again later.") }
    try replace(app, with: file, key: key)
  }

  func replace(_ app: URL, with zip: URL, key: String) throws {
    let hash = hex(SHA256.hash(data: try Data(contentsOf: zip, options: .mappedIfSafe)))
    guard hash == sha256, DeviceKey.isSigned("skiff2|release|mac|\(build)|\(hash)", sig, by: key) else { throw Problem("Skiff couldn’t confirm that this update is safe, so it wasn’t installed. Try again later.") }
    let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let ditto = try Process.run(URL(filePath: "/usr/bin/ditto"), arguments: ["-x", "-k", zip.path, folder.path])
    ditto.waitUntilExit()
    let fresh = folder.appending(path: "Skiff.app")
    func info(_ app: URL) -> NSDictionary? { NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")) }
    guard ditto.terminationStatus == 0, let new = info(fresh), let old = info(app), let id = old["CFBundleIdentifier"] as? String,
      new["CFBundleIdentifier"] as? String == id, new["CFBundleVersion"] as? String == String(build) else { throw Problem("The update is damaged, so it wasn’t installed. Try again later.") }
    _ = try FileManager.default.replaceItemAt(app, withItemAt: fresh)
  }
}
