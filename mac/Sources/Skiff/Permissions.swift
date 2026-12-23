import AppKit

/// What macOS has to allow before another device can see and control this Mac.
@MainActor enum Permissions {
  /// macOS tells a running app about this one only after it was opened again.
  static var hasScreen: Bool { CGPreflightScreenCaptureAccess() }
  static var hasAccessibility: Bool { AXIsProcessTrusted() }

  /// macOS shows its own question only the first time, so this opens the settings too.
  static func askForScreen() {
    CGRequestScreenCaptureAccess()
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
  }

  static func askForAccessibility() {
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
  }
}

/// Waits for this copy to quit, because macOS would only bring it to the front.
@MainActor func reopenSkiff() throws {
  try Process.run(URL(filePath: "/bin/sh"), arguments: ["-c", "while kill -0 $0 2>/dev/null; do sleep 0.2; done; open \"$1\"", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path])
  NSApp.terminate(nil)
}
