import AppKit
import Carbon.HIToolbox

/// Turns touches, clicks and typing from the other device into Mac events.
final class Input {
  /// Replaced in tests, so they never touch the real screen.
  var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
  private let source = CGEventSource(stateID: .hidSystemState)
  private var held: [CGMouseButton] = [], clicks = 1, clickFlags = CGEventFlags(), lastPointer = -1
  private var heldKeys = Set<CGKeyCode>()
  private var restX = 0.0, restY = 0.0 // parts of a point not scrolled yet
  private var fitted: (window: AXUIElement, before: CGRect)?

  static let named: [String: CGKeyCode] = [
    "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "left": 123, "right": 124, "down": 125, "up": 126,
    "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
  ]
  private static let modifiers: [String: CGEventFlags] = [
    "cmd": .maskCommand, "shift": .maskShift, "alt": .maskAlternate, "ctrl": .maskControl, "caps": .maskAlphaShift,
  ]
  private static func flags(_ names: [String]) -> CGEventFlags { names.compactMap { modifiers[$0] }.reduce(CGEventFlags()) { $0.union($1) } }
  private static let mouse: [CGMouseButton: (down: CGEventType, up: CGEventType, drag: CGEventType)] = [
    .left: (.leftMouseDown, .leftMouseUp, .leftMouseDragged), .right: (.rightMouseDown, .rightMouseUp, .rightMouseDragged),
    .center: (.otherMouseDown, .otherMouseUp, .otherMouseDragged),
  ]

  /// Moves can arrive late or out of order, so an older one never overrides a newer one.
  private func isNewest(_ number: Int?) -> Bool {
    guard let number, number > lastPointer else { return false }
    lastPointer = number
    return true
  }

  func move(to point: CGPoint, number: Int?) {
    guard isNewest(number) else { return }
    mouse(held.last.flatMap { Self.mouse[$0]?.drag } ?? .mouseMoved, point, held.last ?? .left)
  }

  func button(_ name: String?, isDown: Bool, at point: CGPoint, clicks count: Int, modifiers: [String] = [], number: Int?) {
    lastPointer = max(lastPointer, number ?? 0)
    let button: CGMouseButton = name == "right" ? .right : name == "middle" ? .center : .left
    if isDown {
      mouse(.mouseMoved, point, button)
      held.removeAll { $0 == button }
      held.append(button)
      (clicks, clickFlags) = (min(max(count, 1), 3), Self.flags(modifiers))
      mouse(Self.mouse[button]!.down, point, button)
    } else if held.contains(button) {
      mouse(Self.mouse[button]!.up, point, button)
      held.removeAll { $0 == button }
    }
  }

  func scroll(dx: Double, dy: Double) {
    // macOS scrolls whole points, so slow scrolling has to add up.
    func take(_ value: Double, _ rest: inout Double) -> Int32 {
      rest += value.isFinite ? min(max(value, -5000), 5000) : 0
      let whole = rest.rounded(.towardZero)
      rest -= whole
      return Int32(whole)
    }
    let x = take(dx, &restX), y = take(dy, &restY)
    guard x != 0 || y != 0 else { return }
    CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0).map(post)
  }

  /// A lost connection must not leave a button or key held down on the Mac.
  func releaseAll() {
    for button in held { mouse(Self.mouse[button]!.up, CGEvent(source: nil)?.location ?? .zero, button) }
    held = []
    for code in heldKeys { key(code: code, isDown: false, modifiers: []) }
    lastPointer = -1
  }

  private func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton) {
    guard point.x.isFinite, point.y.isFinite,
      let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
    if type != .mouseMoved {
      event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
      event.flags.formUnion(clickFlags)
    }
    post(event)
  }

  func type(_ text: String) {
    let layout = DispatchQueue.main.sync(execute: Self.layout)
    for character in text.prefix(10_000) {
      if character == "\n" { press(36, []) }
      else if character == "\t" { press(48, []) }
      // Real key codes also work in password fields and on the lock screen, where plain text may not.
      else if let key = layout[character] { press(key.code, key.flags) }
      else { press(0, [], text: String(character)) }
    }
  }

  func key(_ name: String, modifiers names: [String]) {
    let flags = Self.flags(names)
    if let code = Self.named[name] { return press(code, flags) }
    guard let character = name.first, name.count == 1 else { return }
    let layout = DispatchQueue.main.sync(execute: Self.layout)
    guard let key = Self.place(of: character, in: layout) else { return }
    press(key.code, key.flags.union(flags))
  }

  typealias Layout = [Character: (code: CGKeyCode, flags: CGEventFlags)]
  /// The keys of a US keyboard, in the order of their codes.
  private static let latin = Array("asdfhgzxcv§bqweryt123465=97-80]ou[ip\rlj'k;\\,/nm.\t `")

  /// On layouts without Latin letters, such as Russian, shortcuts are where a US keyboard has them.
  static func place(of character: Character, in layout: Layout) -> (code: CGKeyCode, flags: CGEventFlags)? {
    let small = Character(character.lowercased())
    return layout[character] ?? layout[small] ?? latin.firstIndex(of: small).map { (CGKeyCode($0), []) }
  }

  /// One physical key on another Mac's keyboard going down or up.
  func key(code: CGKeyCode, isDown: Bool, modifiers names: [String]) {
    guard code < 128, let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown) else { return }
    event.flags = event.flags.subtracting(Self.flags(Array(Self.modifiers.keys))).union(Self.flags(names)) // keeps what macOS marks arrows with
    if isDown, !heldKeys.insert(code).inserted { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
    if !isDown { heldKeys.remove(code) }
    post(event)
  }

  private func press(_ code: CGKeyCode, _ flags: CGEventFlags, text: String? = nil) {
    for isDown in [true, false] {
      guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown) else { continue }
      event.flags = flags
      if let text { event.keyboardSetUnicodeString(stringLength: text.utf16.count, unicodeString: Array(text.utf16)) }
      post(event)
    }
  }

  /// Which key types which character on the keyboard layout in use. Must run on the main thread.
  static func layout() -> Layout {
    guard let input = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
      let property = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
    let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    var map: [Character: (CGKeyCode, CGEventFlags)] = [:]
    data.withUnsafeBytes { bytes in
      let keyboard = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress!
      for (state, flags) in [(0, CGEventFlags()), (shiftKey, .maskShift), (optionKey, .maskAlternate), (shiftKey | optionKey, [.maskShift, .maskAlternate])] {
        for code in UInt16(0)..<51 { // the letter, number and symbol keys
          var dead: UInt32 = 0, length = 0, characters = [UniChar](repeating: 0, count: 4)
          let status = UCKeyTranslate(
            keyboard, code, UInt16(kUCKeyActionDown), UInt32(state >> 8), UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &length, &characters)
          guard status == noErr, length > 0 else { continue }
          let text = String(utf16CodeUnits: characters, count: length)
          if text.count == 1, let character = text.first, character >= " ", map[character] == nil { map[character] = (code, flags) }
        }
      }
    }
    return map
  }

  /// Resizes the front window to the other device's shape, on the display it shows, and says where it ended up. A second call puts it back.
  @MainActor func fitWindow(aspect: Double, on display: Int, of app: pid_t? = NSWorkspace.shared.frontmostApplication?.processIdentifier) -> CGRect? {
    guard aspect.isFinite, aspect > 0.1, aspect < 10, let app, let main = NSScreen.screens.first,
      let screen = NSScreen.screens.first(where: { $0.displayID == display }) else { return nil }
    let element = AXUIElementCreateApplication(app)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &value) == .success, let value else { return nil }
    let window = value as! AXUIElement
    guard let before = frame(of: window) else { return nil }
    if let fitted, CFEqual(fitted.window, window) {
      self.fitted = nil
      setFrame(of: window, fitted.before)
      return frame(of: window)
    }
    let free = screen.visibleFrame // counts y from the bottom, windows count from the top
    let width = min(free.width, free.height * aspect), height = min(free.height, width / aspect)
    fitted = (window, before)
    setFrame(of: window, CGRect(x: free.minX, y: main.frame.maxY - free.maxY, width: width, height: height))
    return frame(of: window)
  }

  private func frame(of window: AXUIElement) -> CGRect? {
    var origin: CFTypeRef?, size: CFTypeRef?, rect = CGRect.zero
    guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &origin) == .success,
      AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success else { return nil }
    AXValueGetValue(origin as! AXValue, .cgPoint, &rect.origin)
    AXValueGetValue(size as! AXValue, .cgSize, &rect.size)
    return rect
  }

  private func setFrame(of window: AXUIElement, _ rect: CGRect) {
    var (origin, size) = (rect.origin, rect.size)
    // Size, place, size again: macOS limits the first size to what fits at the old place.
    for (name, value) in [
      (kAXSizeAttribute, AXValueCreate(.cgSize, &size)), (kAXPositionAttribute, AXValueCreate(.cgPoint, &origin)),
      (kAXSizeAttribute, AXValueCreate(.cgSize, &size)),
    ] { if let value { AXUIElementSetAttributeValue(window, name as CFString, value) } }
  }
}
