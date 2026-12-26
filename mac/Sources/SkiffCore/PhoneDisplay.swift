import AppKit
import VirtualDisplay

/// An extra display in the shape of the other device. It never becomes the main one, because macOS would then move and resize every window.
@MainActor final class PhoneDisplay {
  nonisolated static var isPossible: Bool { VirtualDisplay.isPossible }

  /// Nil for a size that no phone or tablet would ask for.
  nonisolated static func size(_ width: Double?, _ height: Double?) -> CGSize? {
    guard let width, let height, width.isFinite, height.isFinite, (320...2048).contains(width), (320...2048).contains(height) else { return nil }
    return CGSize(width: Double(Int(width) & ~1), height: Double(Int(height) & ~1))
  }

  /// Right of all the others, which stay where they are.
  nonisolated static func place(beside others: [CGRect]) -> CGPoint {
    others.max { $0.maxX < $1.maxX }.map { CGPoint(x: $0.maxX, y: $0.minY) } ?? .zero
  }

  private let windows = Windows(), frontApp: () -> pid_t?
  private let onChange: (_ isOn: Bool, _ hasFailed: Bool) -> Void, onShow: (_ id: Int?) -> Void
  private var shown: (display: VirtualDisplay, size: CGSize)?
  private var wanted: CGSize?, isWorking = false, isClosed = false
  private var observer: NSObjectProtocol?
  /// Windows only follow the user while the user can see where they go.
  var isInSight = false
  var isWatched = true {
    didSet {
      guard isWatched != oldValue else { return }
      if !isWatched { Task { await windows.putBack() } } else { bringWindow() }
    }
  }

  init(frontApp: @escaping () -> pid_t?, onChange: @escaping (_ isOn: Bool, _ hasFailed: Bool) -> Void, onShow: @escaping (_ id: Int?) -> Void) {
    (self.frontApp, self.onChange, self.onShow) = (frontApp, onChange, onShow)
  }

  var id: Int? { shown.map { Int($0.display.displayID) } }

  func show() {
    guard let id, !isInSight else { return }
    isInSight = true
    onShow(id)
  }

  /// The user asked for this app here. If it is in front already, macOS doesn't say that it became active.
  func call(_ app: pid_t) {
    windows.call(app)
    bringWindow(of: app)
  }

  func set(_ size: CGSize?) {
    wanted = size
    guard !isWorking, !isClosed else { return }
    isWorking = true
    Task {
      while shown?.size != wanted, !isClosed {
        if let wanted { await open(wanted) } else { await turnOff() }
      }
      isWorking = false
    }
  }

  private func turnOff() async {
    await windows.putBack()
    drop()
    onChange(false, false)
    if isInSight { isInSight = false; onShow(nil) }
  }

  func close() {
    guard !isClosed else { return }
    isClosed = true
    Task { await windows.putBack(); drop() }
  }

  /// For when Skiff quits, which removes the display before anything asynchronous gets to run.
  func closeNow() {
    isClosed = true
    windows.putBackNow()
    drop()
  }

  private func drop() {
    observer.map(NSWorkspace.shared.notificationCenter.removeObserver)
    (observer, shown) = (nil, nil)
  }

  private func open(_ size: CGSize) async {
    // A display that changes its size later can't be removed any more, so each size gets a new one.
    let others = Self.active()
    let new = await Task.detached { VirtualDisplay(name: "Skiff Display", width: UInt32(size.width), height: UInt32(size.height)) }.value
    guard let new, await setUp(new, size, beside: others) else {
      guard !isClosed else { return }
      if wanted == size { wanted = shown?.size }
      return onChange(shown != nil, true)
    }
    guard !isClosed else { return }
    let old = id
    shown = (new, size)
    onChange(true, false)
    if old == nil || isInSight { isInSight = true; onShow(id) } // the user may be looking at a real one meanwhile
    if let old { _ = await Self.wait { !NSScreen.screens.contains { $0.displayID == old } } }
    if observer == nil { watchApps() }
    try? await Task.sleep(for: .milliseconds(300)) // the menu bar has to get here first
    guard let area = area else { return }
    await windows.refit(to: area)
    bringWindow()
  }

  nonisolated static func active() -> [(id: CGDirectDisplayID, frame: CGRect)] {
    var all = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
    CGGetActiveDisplayList(32, &all, &count)
    return all.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
  }

  private static func wait(_ isDone: () -> Bool) async -> Bool {
    for _ in 0..<60 { if isDone() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
    return false
  }

  private func setUp(_ display: VirtualDisplay, _ size: CGSize, beside others: [(id: CGDirectDisplayID, frame: CGRect)]) async -> Bool {
    let id = display.displayID
    // For narrow displays, macOS chooses a mode with tiny text.
    let isSharp = { (mode: CGDisplayMode) in mode.width == Int(size.width) && mode.height == Int(size.height) && mode.pixelWidth == mode.width * 2 }
    var sharp: CGDisplayMode?
    guard await Self.wait({
      let all = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]
      sharp = all?.first(where: isSharp)
      return sharp != nil
    }) else { return false }
    let place = Self.place(beside: others.map(\.frame))
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success else { return false }
    CGConfigureDisplayWithDisplayMode(config, id, sharp, nil)
    CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
    CGConfigureDisplayOrigin(config, id, Int32(place.x), Int32(place.y))
    // macOS may remember another arrangement for these displays together.
    for other in others { CGConfigureDisplayOrigin(config, other.id, Int32(other.frame.minX), Int32(other.frame.minY)) }
    guard CGCompleteDisplayConfiguration(config, .forAppOnly) == .success else { return false } // macOS undoes this when Skiff ends, even in a crash
    return await Self.wait { NSScreen.screens.contains { $0.displayID == Int(id) && $0.frame.size == size && $0.backingScaleFactor == 2 } }
  }

  /// The part below the menu bar, counted from the top left corner of the main display.
  private var area: CGRect? {
    guard let id, let main = NSScreen.screens.first, let free = NSScreen.screens.first(where: { $0.displayID == id })?.visibleFrame else { return nil }
    return CGRect(x: free.minX, y: main.frame.maxY - free.maxY, width: free.width, height: free.height)
  }

  private func bringWindow(of app: pid_t? = nil) { if isInSight, isWatched, let area, let app = app ?? frontApp(), app != getpid() { windows.bring(from: app, to: area) } }

  private func watchApps() {
    observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.bringWindow() }
    }
  }
}

/// Brings the window that the user turns to onto the phone's display and remembers where it was. Other apps can be slow to answer, so this has its own queue.
final class Windows {
  private struct Moved { let window: AXUIElement, display: CGDirectDisplayID, place: CGRect, wasFull: Bool; var size = CGSize.zero }
  private let queue = DispatchQueue(label: "app.skiff.windows", qos: .userInitiated)
  // Only on the queue. `called` is the app that the user asked for with a button, and `sought` the one whose window isn't here yet.
  private var moved: [Moved] = [], latest = 0, area = CGRect.zero, called: pid_t?, sought: pid_t?

  /// From now on this app gets more time to open a window, and its window comes even out of full screen.
  func call(_ app: pid_t) { queue.async { [self] in (called, sought) = (app, nil) } }

  func bring(from app: pid_t, to area: CGRect) {
    queue.async { [self] in
      self.area = area
      guard app != sought else { return }
      latest += 1
      sought = app
      look(for: app, turn: latest, after: app == called ? [0.4, 1, 1, 2, 2, 4, 4] : [0.4, 1, 2])
    }
  }

  enum Step: Equatable { case take, wait, leaveFullScreen }

  static func step(isMinimized: Bool, isFull: Bool, isHere: Bool, isCalled: Bool) -> Step {
    if isMinimized { return .wait }
    return isFull && isCalled && !isHere ? .leaveFullScreen : .take
  }

  /// An app that was just opened has no window yet, and one that was minimized is still on its way out of the Dock.
  private func look(for app: pid_t, turn: Int, after waits: [Double], leaving full: AXUIElement? = nil) {
    guard turn == latest else { return }
    var full = full, pause = 0.0
    if let window = focusedWindow(of: app), let frame = frame(of: window) {
      switch Self.step(isMinimized: isOn("AXMinimized", window), isFull: isOn(Self.fullScreen, window), isHere: isHere(frame), isCalled: app == called) {
      case .take:
        sought = nil
        return take(window, frame, wasFull: full.map { CFEqual($0, window) } == true)
      case .leaveFullScreen:
        AXUIElementSetAttributeValue(window, Self.fullScreen as CFString, kCFBooleanFalse)
        (full, pause) = (window, 1.5) // macOS moves the window itself until its animation is over
      case .wait: break
      }
    }
    guard let wait = waits.first else { sought = nil; return }
    queue.asyncAfter(deadline: .now() + max(wait, pause)) { [weak self] in self?.look(for: app, turn: turn, after: Array(waits.dropFirst()), leaving: full) }
  }

  private static let fullScreen = "AXFullScreen"

  private func isOn(_ attribute: String, _ window: AXUIElement) -> Bool {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(window, attribute as CFString, &value)
    return value as? Bool == true
  }

  private func isHere(_ frame: CGRect) -> Bool { area.contains(CGPoint(x: frame.midX, y: frame.midY)) }

  private func take(_ window: AXUIElement, _ frame: CGRect, wasFull: Bool) {
    guard !isHere(frame), isMovable(window) else { return }
    var index = moved.firstIndex { CFEqual($0.window, window) }
    if index == nil, let display = Self.display(of: frame) {
      moved.append(Moved(window: window, display: display, place: frame.offsetBy(dx: -CGDisplayBounds(display).minX, dy: -CGDisplayBounds(display).minY), wasFull: wasFull))
      index = moved.count - 1
    }
    if let index { fit(index) }
  }

  private func fit(_ index: Int) {
    let window = moved[index].window
    setFrame(of: window, area)
    if frame(of: window)?.size != area.size { // for a moment, the app still limits the window to the display it comes from
      usleep(150_000)
      setFrame(of: window, area)
    }
    moved[index].size = frame(of: window)?.size ?? .zero // some windows only get so small
  }

  /// macOS moves windows by itself when a display goes, but leaves them their size. The user may have moved others back on purpose.
  private func isOurs(_ one: Moved) -> Bool {
    guard let now = frame(of: one.window) else { return false }
    return now.size == one.size || Self.display(of: now) == Self.display(of: area)
  }

  private func isMovable(_ window: AXUIElement) -> Bool {
    var kind: CFTypeRef?
    AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &kind)
    return [kAXStandardWindowSubrole, kAXDialogSubrole].contains(kind as? String) && !isOn(Self.fullScreen, window)
  }

  /// Where most of it is.
  private static func display(of frame: CGRect) -> CGDirectDisplayID? {
    let shares = PhoneDisplay.active().map { let part = $0.frame.intersection(frame); return (id: $0.id, share: part.width * part.height) }
    return shares.filter { $0.share > 0 }.max { $0.share < $1.share }?.id
  }

  /// After the phone turned, the windows get the new shape.
  func refit(to area: CGRect) async {
    await withCheckedContinuation { done in
      queue.async { [self] in
        let ours = moved.indices.filter { isOurs(moved[$0]) }
        self.area = area
        ours.forEach(fit)
        done.resume()
      }
    }
  }

  func putBack() async { await withCheckedContinuation { done in queue.async { [self] in restore(); done.resume() } } }

  func putBackNow() {
    let done = DispatchSemaphore(value: 0)
    queue.async { [self] in restore(); done.signal() }
    _ = done.wait(timeout: .now() + 1.5) // an app that hangs must not keep Skiff from quitting
  }

  private func restore() {
    latest += 1
    sought = nil
    for one in moved where CGDisplayIsActive(one.display) != 0 && isOurs(one) {
      setFrame(of: one.window, one.place.offsetBy(dx: CGDisplayBounds(one.display).minX, dy: CGDisplayBounds(one.display).minY))
      if one.wasFull { AXUIElementSetAttributeValue(one.window, Self.fullScreen as CFString, kCFBooleanTrue) }
    }
    moved = []
  }
}
