import AppKit
import os

/// What smart touch asks about the screen. None of the answers carries text. Points count from the main display's top left corner.
public protocol Outline {
  func aim(at point: CGPoint, reach: Double) -> Aim
  /// The text that has the keyboard, if it can be edited.
  func text() -> TextPlace?
}

public struct Aim: Equatable {
  /// Where a tap should land instead, or nil to leave it alone.
  public var landing: CGPoint?
  /// Whether a control other than a text field is right there.
  public var isOnControl: Bool
  public static let exact = Aim(landing: nil, isOnControl: false)
  public init(landing: CGPoint?, isOnControl: Bool) { (self.landing, self.isOnControl) = (landing, isOnControl) }

  /// Between two that are about as far away nobody can tell which one was meant.
  static func nearest(_ distances: [Double], reach: Double) -> Int? {
    guard let best = distances.indices.min(by: { distances[$0] < distances[$1] }), distances[best] <= reach else { return nil }
    return distances.indices.allSatisfy { $0 == best || distances[best] <= 0.6 * distances[$0] } ? best : nil
  }
}

public struct TextPlace: Equatable {
  public var field: CGRect, caret: CGRect?
  public init(field: CGRect, caret: CGRect?) { (self.field, self.caret) = (field, caret) }
}

/// Asks the apps through macOS's accessibility interface. Any of them can hang, so never use this on the main thread or the input queue.
public final class SystemOutline: Outline {
  static let farthest = 14.0 // points
  private static let patience: Float = 0.2, most = 0.15 // seconds, for one answer and for all of them
  private static let targets: Set<String> = [
    kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXDisclosureTriangleRole, kAXColorWellRole,
    kAXTextFieldRole, kAXComboBoxRole, kAXMenuItemRole, kAXMenuBarItemRole, kAXDockItemRole, "AXLink",
  ]
  private static let texts: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
  /// Only holds other things. Text, pictures, drawing areas, sliders and everything unknown stay as exact as the user is.
  private static let backgrounds: Set<String> = [
    kAXWindowRole, kAXToolbarRole, kAXGroupRole, kAXSplitGroupRole, kAXTabGroupRole, kAXRadioGroupRole, kAXSheetRole, kAXMenuBarRole, kAXListRole, "AXPopover", "AXWebArea",
  ]

  private let system = AXUIElementCreateSystemWide(), app: AXUIElement?, hasArrow: () -> Bool

  /// Tests look for text in one `app` only, and leave the pointer where it is.
  public init(app: pid_t? = nil, hasArrow: @escaping () -> Bool = SystemOutline.hasArrow) {
    (self.app, self.hasArrow) = (app.map(AXUIElementCreateApplication), hasArrow)
    AXUIElementSetMessagingTimeout(system, Self.patience) // for every element in this process that has no limit of its own
  }

  /// Drawing areas often don't tell what they are, but their pointer is a cross or a brush. AppKit only knows it on the main thread, which may be busy.
  public static func hasArrow() -> Bool {
    let answer = OSAllocatedUnfairLock(initialState: false), isDone = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
      let isArrow = NSCursor.currentSystem.map { $0.image.tiffRepresentation == NSCursor.arrow.image.tiffRepresentation } ?? true
      answer.withLock { $0 = isArrow }
      isDone.signal()
    }
    return isDone.wait(timeout: .now() + 0.05) == .success && answer.withLock { $0 }
  }

  private struct Part {
    let element: AXUIElement, role: String, subrole: String, isEnabled: Bool, parent: AXUIElement?, frame: CGRect
  }

  private func part(_ element: AXUIElement) -> Part? {
    let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXParentAttribute, kAXPositionAttribute, kAXSizeAttribute]
    var list: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &list) == .success, let values = list as? [AnyObject], values.count == names.count,
      let role = values[0] as? String else { return nil }
    func isValue(_ value: AnyObject, _ type: AXValueType) -> Bool { CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType(value as! AXValue) == type }
    var frame = CGRect.zero
    if isValue(values[4], .cgPoint), isValue(values[5], .cgSize) {
      AXValueGetValue(values[4] as! AXValue, .cgPoint, &frame.origin)
      AXValueGetValue(values[5] as! AXValue, .cgSize, &frame.size)
    }
    return Part(element: element, role: role, subrole: values[1] as? String ?? "", isEnabled: values[2] as? Bool ?? true,
      parent: CFGetTypeID(values[3]) == AXUIElementGetTypeID() ? (values[3] as! AXUIElement) : nil, frame: frame)
  }

  private func element(at point: CGPoint) -> AXUIElement? {
    var found: AXUIElement?
    return AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success ? found : nil
  }

  /// The control that this belongs to, such as the button around a picture.
  private func control(around part: Part) -> Part? {
    var now = part
    for _ in 0..<4 {
      if Self.targets.contains(now.role) { return now }
      guard !Self.backgrounds.subtracting([kAXGroupRole]).contains(now.role), let parent = now.parent.flatMap(self.part) else { return nil }
      now = parent
    }
    return nil
  }

  /// Whether what was tapped directly holds the control. A tap on something else that only happens to be near, such as a drawing, was meant for that.
  private func holds(_ ground: Part, _ control: Part) -> Bool {
    var parent = control.parent
    for level in 0..<5 {
      guard let now = parent else { return false }
      if CFEqual(now, ground.element) { return level == 0 || ground.role != kAXWindowRole }
      parent = part(now)?.parent
    }
    return false
  }

  public func aim(at point: CGPoint, reach: Double) -> Aim {
    let began = nowMs()
    guard let ground = element(at: point).flatMap(part) else { return .exact }
    if let control = control(around: ground) { return Aim(landing: nil, isOnControl: !Self.texts.contains(control.role)) }
    let reach = min(reach, Self.farthest)
    guard reach >= 1, Self.backgrounds.contains(ground.role), hasArrow() else { return .exact }
    var seen = [ground.element], found: [(control: Part, spot: CGPoint, distance: Double)] = []
    // A little further than it may go, to notice a second one that is about as near.
    for (radius, steps) in [(3.0, 8), (6, 8), (10, 12), (14, 16), (18, 16)] where radius < reach + 5 {
      for step in 0..<steps {
        guard nowMs() - began < Self.most * 1000 else { return .exact }
        let angle = Double(step) / Double(steps) * 2 * .pi, spot = CGPoint(x: point.x + radius * cos(angle), y: point.y + radius * sin(angle))
        guard let element = element(at: spot), !seen.contains(where: { CFEqual($0, element) }) else { continue }
        seen.append(element)
        guard let control = part(element).flatMap(control), !found.contains(where: { CFEqual($0.control.element, control.element) }) else { continue }
        found.append((control, spot, Self.distance(from: point, to: control.frame) ?? radius))
      }
    }
    guard let index = Aim.nearest(found.map(\.distance), reach: reach), case let best = found[index], best.control.isEnabled, holds(ground, best.control) else { return .exact }
    let inside = Self.inside(best.control.frame, near: point)
    let isSame = element(at: inside).flatMap(part).flatMap(control).map { CFEqual($0.element, best.control.element) } == true
    return Aim(landing: isSame ? inside : best.spot, isOnControl: !Self.texts.contains(best.control.role))
  }

  /// Nil if the point is within the frame, which then says nothing: the frame of a link over two lines covers more than the link.
  static func distance(from point: CGPoint, to frame: CGRect) -> Double? {
    guard frame.width > 0, frame.height > 0, !frame.contains(point) else { return nil }
    return hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
  }

  static func inside(_ frame: CGRect, near point: CGPoint) -> CGPoint {
    let core = frame.insetBy(dx: min(5, frame.width / 3), dy: min(5, frame.height / 3))
    return CGPoint(x: min(max(point.x, core.minX), core.maxX), y: min(max(point.y, core.minY), core.maxY))
  }

  public func text() -> TextPlace? {
    guard let element: AXUIElement = value(kAXFocusedUIElementAttribute, of: app ?? system), let part = part(element), Self.texts.contains(part.role), part.isEnabled else { return nil }
    var canEdit = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &canEdit) == .success, canEdit.boolValue else { return nil }
    // In a password field, the caret would tell how long the password is.
    let caret = part.subrole == kAXSecureTextFieldSubrole ? nil : caret(in: element).flatMap { Self.isPlausible($0, in: part.frame) ? $0 : nil }
    return TextPlace(field: part.frame, caret: caret)
  }

  static func isPlausible(_ caret: CGRect, in field: CGRect) -> Bool {
    (4...200).contains(caret.height) && field.insetBy(dx: -8, dy: -8).contains(CGPoint(x: caret.midX, y: caret.midY))
  }

  private func caret(in element: AXUIElement) -> CGRect? {
    if let selected: AXValue = value(kAXSelectedTextRangeAttribute, of: element) {
      var range = CFRange()
      guard AXValueGetValue(selected, .cfRange, &range), range.location >= 0 else { return nil }
      let end = range.location + range.length, last = max(end - 1, 0)
      let letter = bounds(CFRange(location: last, length: 1), in: element)
      if let rect = bounds(CFRange(location: end, length: 0), in: element), rect.height > 0 {
        // AppKit reports an empty range one line too high, and a letter where it is.
        let shift = letter.flatMap { letter in bounds(CFRange(location: last, length: 0), in: element).map { letter.minY - $0.minY } } ?? 0
        return CGRect(x: rect.minX, y: rect.minY + shift, width: 1, height: rect.height)
      }
      if end > 0, let letter, letter.height > 0 { return CGRect(x: letter.maxX, y: letter.minY, width: 1, height: letter.height) }
    }
    // Web pages in Safari count in markers instead.
    guard let marker: CFTypeRef = value("AXSelectedTextMarkerRange", of: element), let rect = bounds("AXBoundsForTextMarkerRange", marker, in: element), rect.height > 0 else { return nil }
    return CGRect(x: rect.maxX, y: rect.minY, width: 1, height: rect.height)
  }

  private func bounds(_ range: CFRange, in element: AXUIElement) -> CGRect? {
    var range = range
    return AXValueCreate(.cfRange, &range).flatMap { bounds(kAXBoundsForRangeParameterizedAttribute, $0, in: element) }
  }

  private func bounds(_ name: String, _ range: CFTypeRef, in element: AXUIElement) -> CGRect? {
    var answer: CFTypeRef?, rect = CGRect.zero
    guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, range, &answer) == .success, let answer, CFGetTypeID(answer) == AXValueGetTypeID(),
      AXValueGetValue(answer as! AXValue, .cgRect, &rect) else { return nil }
    return rect
  }

  private func value<Value>(_ name: String, of element: AXUIElement) -> Value? {
    var answer: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &answer) == .success, let answer else { return nil }
    if Value.self == AXUIElement.self, CFGetTypeID(answer) != AXUIElementGetTypeID() { return nil }
    if Value.self == AXValue.self, CFGetTypeID(answer) != AXValueGetTypeID() { return nil }
    return (answer as! Value)
  }
}
