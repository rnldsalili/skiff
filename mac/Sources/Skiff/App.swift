import AppKit
import ServiceManagement
import SkiffCore
import SwiftUI
import UserNotifications

@main
@MainActor final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
  private static let allowsControl = "allowsControl", locksAfterwards = "locksAfterwards"
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let fleet = Fleet()
  private lazy var host = SkiffHost(fleet: fleet)
  private lazy var model = Model(fleet: fleet)
  private var state = SkiffHost.State.off, updater: Updater?
  private var controlWindow: NSWindow?, pairWindow: NSWindow?, requestWindow: NSWindow?

  static func main() {
    let app = NSApplication.shared, delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.mainMenu = mainMenu()
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    show(.off)
    host.onState = { [weak self] in self?.show($0) }
    host.onConnected = { [weak self] in self?.announce($0) }
    host.locksAfterwards = UserDefaults.standard.bool(forKey: Self.locksAfterwards)
    fleet.onGone = { [weak self] in self?.gone() }
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.fleet.woke() } }
    watchRequests()
    updater = Updater()
    if UserDefaults.standard.bool(forKey: Self.allowsControl), fleet.isMember { allow() }
  }

  /// Opening Skiff again from the Finder is the only way in when the menu bar is too full to show the sailboat.
  func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
    if !hasVisibleWindows { control() }
    return true
  }

  private func show(_ state: SkiffHost.State) {
    self.state = state
    var isConnected = false
    let text: String
    switch state {
    case .off: text = "This Mac can’t be controlled"
    case .offline: text = fleet.isPending || fleet.approver != nil ? "Waiting for approval" : "Offline"
    case .waiting: text = "Ready to connect"
    case .connected(let name): (text, isConnected) = ("\(name) is controlling this Mac", true)
    }
    item.button?.image = NSImage(systemSymbolName: isConnected ? "sailboat.fill" : "sailboat", accessibilityDescription: "Skiff: \(text)")
    item.button?.contentTintColor = isConnected ? .systemOrange : nil
    item.button?.appearsDisabled = state == .offline
    item.button?.toolTip = text
  }

  // MARK: menu bar

  /// Built each time it opens, so permissions are always current.
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    menu.addItem(withTitle: item.button?.toolTip ?? "", action: nil, keyEquivalent: "")
    if case .connected = state { add(menu, "Disconnect", "xmark.circle", #selector(disconnect)) }
    if host.isAllowed {
      if !CGPreflightScreenCaptureAccess() { add(menu, "Allow Screen Recording…", "exclamationmark.triangle", #selector(allowScreen)) }
      if !AXIsProcessTrusted() { add(menu, "Allow Accessibility…", "exclamationmark.triangle", #selector(askForAccessibility)) }
    }
    if !fleet.requests.isEmpty { add(menu, "A Device Wants to Join…", "person.badge.plus", #selector(showRequests)) }
    menu.addItem(.separator())
    add(menu, "Control Another Mac…", "macwindow", #selector(control))
    if fleet.isMember ? !fleet.isPending && fleet.approver == nil : Fleet.Server.find() != nil { add(menu, "Pair a Device…", "qrcode", #selector(pair)) }
    menu.addItem(.separator())
    add(menu, "Allow This Mac to Be Controlled", "cursorarrow.rays", #selector(toggleControl)).state = host.isAllowed ? .on : .off
    add(menu, "Lock When a Device Disconnects", "lock", #selector(toggleLock)).state = host.locksAfterwards ? .on : .off
    add(menu, "Open at Login", "power", #selector(toggleLogin)).state = SMAppService.mainApp.status == .enabled ? .on : .off
    menu.addItem(.separator())
    if let updater {
      let title = updater.newer.map { "Update to Skiff \($0.version)…" } ?? "Check for Updates…"
      if !updater.isBusy { add(menu, title, "arrow.down.circle", #selector(update)) } else { menu.addItem(withTitle: "Updating…", action: nil, keyEquivalent: "") }
    }
    menu.addItem(withTitle: "Quit Skiff", action: #selector(NSApplication.terminate), keyEquivalent: "")
  }

  @discardableResult private func add(_ menu: NSMenu, _ title: String, _ symbol: String, _ action: Selector) -> NSMenuItem {
    let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
    entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    entry.target = self
    return entry
  }

  /// Without it, shortcuts such as ⌘V would do nothing in our windows. ⌘Q only closes the window, so that this Mac stays reachable.
  private func mainMenu() -> NSMenu {
    let bar = NSMenu()
    func submenu(_ title: String, _ entries: [(String, Selector, String, NSEvent.ModifierFlags)]) {
      let menu = NSMenu(title: title)
      for (title, action, key, flags) in entries { menu.addItem(withTitle: title, action: action, keyEquivalent: key).keyEquivalentModifierMask = flags }
      bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
    }
    submenu("Skiff", [
      ("About Skiff", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), "", []), ("Hide Skiff", #selector(NSApplication.hide(_:)), "h", .command),
      ("Close Skiff’s Window", #selector(NSWindow.performClose(_:)), "q", .command),
    ])
    submenu("Edit", [
      ("Undo", Selector(("undo:")), "z", .command), ("Redo", Selector(("redo:")), "z", [.command, .shift]), ("Cut", #selector(NSText.cut(_:)), "x", .command),
      ("Copy", #selector(NSText.copy(_:)), "c", .command), ("Paste", #selector(NSText.paste(_:)), "v", .command), ("Select All", #selector(NSText.selectAll(_:)), "a", .command),
    ])
    submenu("Window", [
      ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", .command), ("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
      ("Close", #selector(NSWindow.performClose(_:)), "w", .command),
    ])
    return bar
  }

  // MARK: being controlled

  @objc private func disconnect() { host.disconnect() }

  @objc private func toggleControl() {
    if host.isAllowed {
      host.stop()
      UserDefaults.standard.set(false, forKey: Self.allowsControl)
    } else {
      Task {
        guard await makeGroup() else { return }
        UserDefaults.standard.set(true, forKey: Self.allowsControl)
        allow()
      }
    }
  }

  private func allow() {
    host.start()
    if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    if !AXIsProcessTrusted() { askForAccessibility() }
    UNUserNotificationCenter.current().delegate = self
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
  }

  /// Makes this Mac the first of a new group, if it is in none.
  private func makeGroup() async -> Bool {
    if fleet.isMember { return true }
    guard let server = Fleet.Server.find() else {
      alert("Skiff isn’t set up on this Mac", "Do you use Skiff on another Mac already? Then choose Control Another Mac here and paste that Mac’s code. If this is your first Mac, run setup.sh in the Skiff folder first.")
      return false
    }
    do { try await fleet.create(on: server) } catch { alert("Couldn’t set up this Mac", error.plain("Try again in a few minutes.")) }
    return fleet.isMember
  }

  private func gone() {
    model.end()
    host.stop()
    UserDefaults.standard.set(false, forKey: Self.allowsControl)
    pairWindow?.close()
  }

  private func announce(_ name: String) {
    let content = UNMutableNotificationContent()
    content.title = "\(name) connected"
    content.body = "It can see and control this Mac."
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "app.skiff.connected", content: content, trigger: nil))
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner] }

  @objc private func askForAccessibility() {
    AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
  }
  @objc private func allowScreen() {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
  }
  @objc private func toggleLock() {
    host.locksAfterwards.toggle()
    UserDefaults.standard.set(host.locksAfterwards, forKey: Self.locksAfterwards)
  }
  @objc private func toggleLogin() {
    do { try SMAppService.mainApp.status == .enabled ? SMAppService.mainApp.unregister() : SMAppService.mainApp.register() }
    catch { alert("Couldn’t change this setting", error.plain("You can also change it under System Settings > General > Login Items & Extensions.")) }
  }

  // MARK: updates

  @objc private func update() {
    guard let updater else { return }
    Task {
      if updater.newer == nil, let (title, detail) = await updater.check() { return alert(title, detail) }
      guard let newer = updater.newer else { return }
      let question = NSAlert()
      question.messageText = "Update to Skiff \(newer.version)?"
      question.informativeText = "Skiff closes and opens again, which disconnects your other devices. macOS may then ask again whether Skiff may see and control this Mac, so do this while you’re sitting at it."
      question.addButton(withTitle: "Update")
      question.addButton(withTitle: "Not Now")
      guard await ask(question) == .alertFirstButtonReturn else { return }
      do { try await updater.install() } catch { alert("Skiff wasn’t updated", error.plain("Try again later.")) }
    }
  }

  // MARK: windows

  private func window<Content: View>(_ title: String, _ size: NSSize, _ style: NSWindow.StyleMask, _ content: Content, bridging: NSHostingSceneBridgingOptions = []) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: style.union([.titled, .closable, .fullSizeContentView]), backing: .buffered, defer: false)
    let hosting = NSHostingController(rootView: content)
    hosting.sceneBridgingOptions = bridging
    hosting.sizingOptions = []
    window.contentViewController = hosting
    window.setContentSize(size)
    window.title = title
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.center()
    return window
  }

  @objc private func control() {
    if controlWindow == nil {
      let window = window("Skiff", NSSize(width: 1200, height: 800), [.resizable, .miniaturizable], ControlView(model: model), bridging: [.toolbars, .title])
      window.contentMinSize = NSSize(width: 640, height: 440)
      window.collectionBehavior = .fullScreenPrimary
      window.setFrameAutosaveName("control")
      controlWindow = window
      model.isShown = true
      fleet.need(.window, true)
      NSApp.setActivationPolicy(.regular)
    }
    NSApp.activate()
    controlWindow?.makeKeyAndOrderFront(nil)
  }

  @objc private func pair() {
    Task {
      guard await makeGroup() else { return }
      if pairWindow == nil {
        fleet.need(.pairing, true)
        let window = window("Pair a Device", PairView.size, [], PairView(fleet: fleet))
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.sharingType = .none // keeps the code out of screenshots and recordings
        pairWindow = window
      }
      NSApp.activate()
      pairWindow?.makeKeyAndOrderFront(nil)
    }
  }

  @objc private func showRequests() {
    if requestWindow == nil {
      requestWindow = window("New Device", RequestsView.size, [], RequestsView(fleet: fleet))
      requestWindow?.level = .floating
    }
    NSApp.activate()
    requestWindow?.makeKeyAndOrderFront(nil)
  }

  /// Opens the window as soon as a device asks, and closes it once all are answered.
  private func watchRequests() {
    let count = withObservationTracking { fleet.requests.count + (fleet.approved == nil ? 0 : 1) } onChange: { DispatchQueue.main.async { [weak self] in self?.watchRequests() } }
    if count == 0 { requestWindow?.close() } else if requestWindow == nil { showRequests() }
  }

  func windowWillClose(_ notification: Notification) {
    switch notification.object as? NSWindow {
    case controlWindow where controlWindow != nil:
      model.isShown = false
      model.end()
      fleet.cancelSignIn()
      controlWindow = nil
      fleet.need(.window, false)
      NSApp.setActivationPolicy(.accessory)
    case pairWindow where pairWindow != nil:
      fleet.closeInvite()
      pairWindow = nil
      fleet.need(.pairing, false)
    default: (requestWindow, fleet.approved) = (nil, nil)
    }
  }

  func window(_ window: NSWindow, willUseFullScreenPresentationOptions options: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
    [.fullScreen, .autoHideToolbar, .autoHideMenuBar, .autoHideDock]
  }

  private func alert(_ title: String, _ detail: String) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    Task { await ask(alert) }
  }

  /// Runs outside of the main queue. An open alert would hold that up, and with it every connection to this Mac.
  @discardableResult private func ask(_ alert: NSAlert) async -> NSApplication.ModalResponse {
    await withCheckedContinuation { answered in
      RunLoop.main.perform { MainActor.assumeIsolated { NSApp.activate(); answered.resume(returning: alert.runModal()) } }
    }
  }
}
