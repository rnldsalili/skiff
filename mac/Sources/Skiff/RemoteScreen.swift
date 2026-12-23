import AppKit
import SkiffCore

/// Shows the other Mac and passes on this one's mouse, trackpad and keyboard. Zooming is drawn here at once; the other Mac catches up.
@MainActor final class RemoteScreen: NSView {
  var onFiles: ([URL]) -> Void = { _ in }
  private let link: MacLink
  private var camera = Camera(), views = Views()
  private let picture = CALayer()
  private var frameShown: CVPixelBuffer?, frameArea: CGRect? // the newest video frame and the part of the Mac it shows
  private var asked: Viewport?, isAsking = false
  private var density = 2.0 // the other Mac's pixels per point
  private var number = 0
  private var keys = Set<UInt16>()
  private var monitor: Any?, tap: CFMachPort?, watchers: [NSObjectProtocol] = []

  init(link: MacLink) {
    self.link = link
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    layer?.addSublayer(picture)
    picture.contentsGravity = .resize
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    registerForDraggedTypes([.fileURL])
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel("The other Mac’s screen")
  }
  required init?(coder: NSCoder) { fatalError("not used") }

  func setMac(_ size: CGSize, pixelsAcross: Int) {
    density = Double(pixelsAcross) / size.width
    camera.setMac(size)
    views.startOver()
    asked = nil
    place()
    ask()
  }

  func show(_ area: CGRect) { camera.show(area); changed() }
  func fitWindow() { link.fitWindow(aspect: bounds.width / bounds.height) }

  func show(_ pixels: CVPixelBuffer, tag: Int) {
    frameArea = views.arrived(tag) ?? frameArea
    frameShown = pixels // keeps the decoder from reusing it while it is on screen
    place()
  }

  private func place() {
    guard let frameShown, let frameArea else { return }
    let seen = camera.seen, scale = camera.scale
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    picture.contents = CVPixelBufferGetIOSurface(frameShown)?.takeUnretainedValue()
    picture.frame = CGRect(
      x: (frameArea.minX - seen.minX) * scale, y: bounds.height - (frameArea.maxY - seen.minY) * scale,
      width: frameArea.width * scale, height: frameArea.height * scale)
    CATransaction.commit()
  }

  /// Redraws from what we already have, then asks the other Mac for the sharp version, at most 20 times a second.
  private func changed() {
    place()
    guard !isAsking else { return }
    isAsking = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.isAsking = false; self?.ask() }
  }

  private func ask() {
    guard camera.isReady, !inLiveResize, let window else { return } // every new size costs a complete picture, so wait for the last one
    let (width, height) = (bounds.width * window.backingScaleFactor, bounds.height * window.backingScaleFactor)
    // Never more pixels than the other Mac has itself, or than its video encoder takes.
    let shrink = min(1, density / (camera.fit * window.backingScaleFactor), 4096 / max(width, height), (4096 * 2304 / (width * height)).squareRoot())
    let seen = camera.seen
    var view = Viewport(id: asked?.id ?? 0, x: seen.minX, y: seen.minY, w: seen.width, h: seen.height, pw: Int(width * shrink) & ~1, ph: Int(height * shrink) & ~1)
    guard view != asked else { return }
    guard let id = views.ask(seen) else { return changed() }
    view.id = id
    asked = view
    link.look(at: view)
  }

  override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); camera.setRoom(size); changed() }
  override func viewDidEndLiveResize() { super.viewDidEndLiveResize(); changed() }
  override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); changed() }

  // MARK: mouse and trackpad

  private func point(_ event: NSEvent) {
    let spot = convert(event.locationInWindow, from: nil)
    camera.point(CGPoint(x: spot.x, y: bounds.height - spot.y))
    changed()
    number += 1
  }

  private func move(_ event: NSEvent) { point(event); link.move(to: camera.pointer, number: number) }
  private func button(_ name: String, _ isDown: Bool, _ event: NSEvent) {
    point(event)
    link.button(name, isDown: isDown, at: camera.pointer, clicks: event.clickCount, modifiers: Self.names(event.modifierFlags), number: number)
  }

  override func mouseMoved(with event: NSEvent) { move(event) }
  override func mouseDragged(with event: NSEvent) { move(event) }
  override func rightMouseDragged(with event: NSEvent) { move(event) }
  override func otherMouseDragged(with event: NSEvent) { move(event) }
  override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); button("left", true, event) }
  override func mouseUp(with event: NSEvent) { button("left", false, event) }
  override func rightMouseDown(with event: NSEvent) { button("right", true, event) }
  override func rightMouseUp(with event: NSEvent) { button("right", false, event) }
  override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { button("middle", true, event) } }
  override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { button("middle", false, event) } }

  override func scrollWheel(with event: NSEvent) {
    let step = event.hasPreciseScrollingDeltas ? 1.0 : 10 // a wheel counts lines
    link.scroll(dx: event.scrollingDeltaX * step, dy: event.scrollingDeltaY * step)
  }

  override func magnify(with event: NSEvent) {
    let spot = convert(event.locationInWindow, from: nil)
    camera.pinch(1 + event.magnification, at: CGPoint(x: spot.x, y: bounds.height - spot.y))
    changed()
  }

  // MARK: files dropped here

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }
  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    guard let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty else { return false }
    onFiles(files)
    return true
  }

  // MARK: keyboard

  override var acceptsFirstResponder: Bool { true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    watchers.forEach(NotificationCenter.default.removeObserver)
    watchers = []
    monitor.map(NSEvent.removeMonitor)
    monitor = nil
    stopTap()
    guard let window else { return forgetKeys() }
    // Sees keys before the menus do, and the release of keys pressed with ⌘, which macOS tells nobody else about.
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in self?.pass(event) == true ? nil : event }
    for (name, isKey) in [(NSWindow.didBecomeKeyNotification, true), (NSWindow.didResignKeyNotification, false)] {
      watchers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { if isKey { self?.startTap() } else { self?.stopTap(); self?.forgetKeys() } }
      })
    }
    if window.isKeyWindow { startTap() }
    window.makeFirstResponder(self)
  }

  /// With permission, takes the keys that macOS would otherwise use itself, such as ⌘Tab and ⌘Space.
  private func startTap() {
    guard tap == nil, AXIsProcessTrusted() else { return }
    let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
    tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
      let screen = Unmanaged<RemoteScreen>.fromOpaque(context!).takeUnretainedValue()
      let isTaken = MainActor.assumeIsolated {
        if type == .tapDisabledByTimeout, let tap = screen.tap { CGEvent.tapEnable(tap: tap, enable: true) }
        return [.keyDown, .keyUp, .flagsChanged].contains(type) && NSEvent(cgEvent: event).map(screen.pass) == true
      }
      return isTaken ? nil : Unmanaged.passUnretained(event)
    }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    if let tap { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes) }
  }

  private func stopTap() { tap.map(CFMachPortInvalidate); tap = nil }

  /// Sends a key to the other Mac. Returns false if it is meant for this one.
  private func pass(_ event: NSEvent) -> Bool {
    guard let window, window.isKeyWindow, window.firstResponder === self else { return false }
    var isDown = event.type == .keyDown
    if event.type == .flagsChanged {
      guard let flag = Self.modifierKeys[event.keyCode] else { return false }
      isDown = event.modifierFlags.contains(flag) && !keys.contains(event.keyCode)
    }
    if isDown { keys.insert(event.keyCode) } else if keys.remove(event.keyCode) == nil { return true } // pressed before we had the keyboard
    link.key(code: event.keyCode, isDown: isDown, modifiers: Self.names(event.modifierFlags))
    return true
  }

  /// Keys released while another window has the keyboard would otherwise stay down on the other Mac.
  func forgetKeys() {
    for code in keys { link.key(code: code, isDown: false, modifiers: []) }
    keys = []
  }

  private static let modifierKeys: [UInt16: NSEvent.ModifierFlags] = [
    54: .command, 55: .command, 56: .shift, 60: .shift, 58: .option, 61: .option, 59: .control, 62: .control,
  ]
  private static let names: [(name: String, flag: NSEvent.ModifierFlags)] = [
    ("cmd", .command), ("shift", .shift), ("alt", .option), ("ctrl", .control), ("caps", .capsLock),
  ]
  private static func names(_ flags: NSEvent.ModifierFlags) -> [String] {
    names.filter { flags.contains($0.flag) }.map(\.name)
  }
}
