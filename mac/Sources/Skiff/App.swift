import AppKit
import ServiceManagement
import SkiffCore
import SwiftUI

@main
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private var host: SkiffHost?, state = SkiffHost.State.offline, window: NSWindow?

  static func main() {
    let app = NSApplication.shared, delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    show(.offline)
    guard let pairing = Pairing.load() else { return alert("Skiff isn't set up yet", "Run setup.sh in the Skiff folder first.") }
    if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    if !AXIsProcessTrusted() { askForAccessibility() }
    let host = SkiffHost(pairing: pairing)
    host.onState = { [weak self] in self?.show($0) }
    host.start()
    self.host = host
  }

  private func show(_ state: SkiffHost.State) {
    self.state = state
    let (symbol, text) = switch state {
    case .offline: ("sailboat", "Offline")
    case .waiting: ("sailboat", "Ready to connect")
    case .connected: ("sailboat.fill", "A device is controlling this Mac")
    }
    item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Skiff: \(text)")
    item.button?.contentTintColor = state == .connected ? .systemOrange : nil
    item.button?.appearsDisabled = state == .offline
    item.button?.toolTip = text
  }

  /// Built each time it opens, so permissions are always current.
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    menu.addItem(withTitle: item.button?.toolTip ?? "", action: nil, keyEquivalent: "")
    if state == .connected { add(menu, "Disconnect", "xmark.circle", #selector(disconnect)) }
    menu.addItem(.separator())
    if !CGPreflightScreenCaptureAccess() { add(menu, "Allow Screen Recording…", "exclamationmark.triangle", #selector(allowScreen)) }
    if !AXIsProcessTrusted() { add(menu, "Allow Accessibility…", "exclamationmark.triangle", #selector(askForAccessibility)) }
    if host != nil { add(menu, "Pair a Device…", "qrcode", #selector(pair)) }
    add(menu, "Open at Login", "power", #selector(toggleLogin)).state = SMAppService.mainApp.status == .enabled ? .on : .off
    menu.addItem(.separator())
    menu.addItem(withTitle: "Quit Skiff", action: #selector(NSApplication.terminate), keyEquivalent: "q")
  }

  @discardableResult private func add(_ menu: NSMenu, _ title: String, _ symbol: String, _ action: Selector) -> NSMenuItem {
    let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
    entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    entry.target = self
    return entry
  }

  @objc private func disconnect() { host?.disconnect() }
  @objc private func askForAccessibility() {
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
  }
  @objc private func allowScreen() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
  }
  @objc private func toggleLogin() {
    do { try SMAppService.mainApp.status == .enabled ? SMAppService.mainApp.unregister() : SMAppService.mainApp.register() }
    catch { alert("Couldn't change this setting", error.localizedDescription) }
  }

  @objc private func pair() {
    guard let code = Pairing.load()?.code else { return }
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: PairView.size), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
    let content = NSHostingView(rootView: PairView(code: code))
    content.safeAreaRegions = [] // the sky goes up behind the title bar
    window.contentView = content
    window.title = "Pair a Device"
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.isReleasedWhenClosed = false
    window.sharingType = .none // keeps the code out of screenshots and recordings
    window.center()
    self.window = window
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
  }

  private func alert(_ title: String, _ detail: String) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    NSApp.activate()
    alert.runModal()
  }
}
