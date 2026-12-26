import AppKit

/// The web browser that the user chose for this Mac.
enum Browser {
  /// Like a click on its icon in the Dock: it comes to the front, brings back a minimized window, and opens a new one only if it has none.
  static func open(_ onDone: @escaping (_ app: pid_t?) -> Void) {
    // Only finds out which app it is. Nothing visits the address.
    guard let browser = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://localhost")!) else { return onDone(nil) }
    NSWorkspace.shared.openApplication(at: browser, configuration: .init()) { app, error in
      if let error { NSLog("Skiff: the browser didn’t open: \(error)") }
      onDone(app?.processIdentifier)
    }
  }
}
