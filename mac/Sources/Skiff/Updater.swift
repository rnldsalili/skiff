import AppKit
import SkiffCore

/// Looks for a newer Skiff once a day. Only published builds have one, because only they know a server and the key that signs releases.
@MainActor final class Updater {
  private let server: String, key: String
  private let build = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
  private(set) var newer: Release?
  private(set) var isBusy = false
  private var timer: Timer?

  init?() {
    guard let server = Bundle.main.infoDictionary?["SkiffServer"] as? String, let key = Bundle.main.infoDictionary?["SkiffReleaseKey"] as? String else { return nil }
    (self.server, self.key) = (server, key)
    timer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { [weak self] _ in Task { @MainActor in try? await self?.look() } }
    timer?.tolerance = 3600
    Task { try? await look() }
  }

  private func look() async throws { newer = try await Release.newest(on: server, after: build) }

  /// What the menu item does. Returns a title and a detail to show, or nil if there is nothing to say.
  func check() async -> (String, String)? {
    isBusy = true
    defer { isBusy = false }
    do { try await look() } catch { return ("Couldn’t look for updates", error.plain("Check your internet connection, then try again.")) }
    return newer == nil ? ("Skiff is up to date", "You have the newest version.") : nil
  }

  func install() async throws {
    guard let newer else { return }
    isBusy = true
    defer { isBusy = false }
    let app = Bundle.main.bundleURL
    try await newer.install(from: server, key: key, over: app)
    // Waits for this copy to quit, because macOS would only bring it to the front.
    try Process.run(URL(filePath: "/bin/sh"), arguments: ["-c", "while kill -0 $0 2>/dev/null; do sleep 0.2; done; open \"$1\"", String(ProcessInfo.processInfo.processIdentifier), app.path])
    NSApp.terminate(nil)
  }
}
