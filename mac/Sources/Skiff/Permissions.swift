import AppKit

/// What macOS has to allow before another device can see and control this Mac.
@MainActor enum Permissions {
  /// macOS tells a running app about this one only after it was opened again.
  static var hasScreen: Bool { CGPreflightScreenCaptureAccess() }
  static var hasAccessibility: Bool { AXIsProcessTrusted() }

  /// macOS shows its own question only the first time, so this opens the settings too.
  static func askForScreen() {
    forgetOldBuild("ScreenCapture")
    CGRequestScreenCaptureAccess()
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
  }

  static func askForAccessibility() {
    forgetOldBuild("Accessibility")
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
  }

  private static var forgotten: Set<String> = []

  /// What an earlier build was allowed stays switched on in System Settings, but doesn't count for this one and can't be allowed again.
  /// Once per launch, because a second time could undo what the user has just allowed.
  private static func forgetOldBuild(_ service: String) {
    guard forgotten.insert(service).inserted, let id = Bundle.main.bundleIdentifier else { return }
    // macOS may quit an app whose permission is taken away, so this opens it again then.
    let script = "tccutil reset \"$1\" \"$2\"; sleep 0.5; kill -0 $0 2>/dev/null || open \"$3\""
    do { try Process.run(URL(filePath: "/bin/sh"), arguments: ["-c", script, String(ProcessInfo.processInfo.processIdentifier), service, id, Bundle.main.bundleURL.path]).waitUntilExit() }
    catch { NSLog("Skiff: could not reset \(service): \(error)") }
  }
}

/// Waits for this copy to quit, because macOS would only bring it to the front.
@MainActor func reopenSkiff() throws {
  try Process.run(URL(filePath: "/bin/sh"), arguments: ["-c", "while kill -0 $0 2>/dev/null; do sleep 0.2; done; open \"$1\"", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path])
  NSApp.terminate(nil)
}
