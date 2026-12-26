import AppKit
import SkiffCore

/// The four colored squares are its buttons and the box at the bottom is its text field.
private final class DemoOutline: Outline {
  private let lock = NSLock()
  private var display = Display(id: 0, name: "", frame: .zero, scale: 1), letters = 0, hasFocus = false

  static func buttons(on size: CGSize) -> [CGRect] { (0..<4).map { CGRect(x: size.width - 422 + Double($0) * 90, y: 402, width: 80, height: 80) } }
  static func field(on size: CGSize) -> CGRect { CGRect(x: size.width - 422, y: size.height - 60, width: 350, height: 30) }

  func set(_ display: Display, letters: Int) { lock.withLock { (self.display, self.letters) = (display, letters) } }
  func clicked(at point: CGPoint) { lock.withLock { hasFocus = global(Self.field(on: display.frame.size)).contains(point) } }
  private func global(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: display.frame.minX, dy: display.frame.minY) }

  func aim(at point: CGPoint, reach: Double) -> Aim {
    lock.withLock {
      let buttons = Self.buttons(on: display.frame.size).map(global)
      if buttons.contains(where: { $0.contains(point) }) { return Aim(landing: nil, isOnControl: true) }
      let near = buttons.map { CGPoint(x: min(max(point.x, $0.minX + 5), $0.maxX - 5), y: min(max(point.y, $0.minY + 5), $0.maxY - 5)) }
        .first { hypot($0.x - point.x, $0.y - point.y) < reach + 5 }
      return Aim(landing: near, isOnControl: near != nil)
    }
  }

  func text() -> TextPlace? {
    lock.withLock {
      let field = global(Self.field(on: display.frame.size))
      return hasFocus ? TextPlace(field: field, caret: CGRect(x: field.minX + 8 + Double(letters) * 10, y: field.minY + 5, width: 1, height: 20)) : nil
    }
  }
}

/// Usage: Bench host <url> <setup secret> <folder> [screen]. Clicks and typing never reach this Mac, but its terminal is a real shell here.
/// With `screen` it shows this Mac's real displays, and can really add one in the phone's shape.
func runDemoHost(url: String, setup: String, folder: URL, showsScreen: Bool) -> Never {
  let displays = [
    Display(id: 1, name: "Built-in Display", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), scale: 2),
    Display(id: 2, name: "Studio Display", frame: CGRect(x: 1512, y: -200, width: 1280, height: 720), scale: 2),
  ]
  let queue = DispatchQueue(label: "demo"), environment = ProcessInfo.processInfo.environment
  var shown = displays[0], show: ((CVPixelBuffer, Double, [CGRect]?) -> Void)?
  var typed = "", log = "waiting for input", pointer = CGPoint.zero, scrolled = 0.0
  let outline = DemoOutline()
  func draw() {
    outline.set(shown, letters: typed.count)
    let points = shown.frame.size, (width, height) = (Int(points.width * 2), Int(points.height * 2)), isFirst = shown.id == 1
    var p: CVPixelBuffer?
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
    CVPixelBufferLockBaseAddress(p!, []); defer { CVPixelBufferUnlockBaseAddress(p!, []) }
    let c = CGContext(data: CVPixelBufferGetBaseAddress(p!), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(p!), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    c.scaleBy(x: 2, y: 2)
    c.setFillColor(isFirst ? CGColor(red: 0.13, green: 0.22, blue: 0.33, alpha: 1) : CGColor(red: 0.35, green: 0.16, blue: 0.3, alpha: 1)); c.fill(CGRect(origin: .zero, size: points))
    let page = CGRect(x: 60, y: 60, width: points.width - 512, height: points.height - 202)
    c.setFillColor(CGColor(gray: 0.97, alpha: 1)); c.fill(page)
    func text(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ color: NSColor) {
      c.textPosition = CGPoint(x: x, y: points.height - y)
      CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color])), c)
    }
    text("Skiff test desktop, \(shown.name)", 60, 50, 24, .white)
    for i in 0..<Int((page.height - 30) / 15.5) { let row = i + Int(scrolled / 16); text("\(row)  The quick brown fox jumps over the lazy dog, line \(row * 7919 % 1000).", 80, 170 + Double(i) * 15.5, 12, i % 5 == 0 ? .systemBlue : .black) }
    let side = page.maxX + 30
    text("typed: \(typed)", side, 200, 18, .white); text(log, side, 240, 14, .white)
    for (i, color) in [NSColor.systemRed, .systemGreen, .systemBlue, .systemYellow].enumerated() { c.setFillColor(color.cgColor); c.fill(CGRect(x: side + Double(i) * 90, y: points.height - 482, width: 80, height: 80)) }
    let field = DemoOutline.field(on: points)
    c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(CGRect(x: field.minX, y: points.height - field.maxY, width: field.width, height: field.height))
    c.textPosition = CGPoint(x: field.minX + 8, y: points.height - field.maxY + 9)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: typed + "|", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 16.6, weight: .regular), .foregroundColor: NSColor.black])), c)
    let spot = CGPoint(x: pointer.x - shown.frame.minX, y: points.height - pointer.y + shown.frame.minY)
    c.setStrokeColor(NSColor.systemPink.cgColor); c.setLineWidth(3); c.strokeEllipse(in: CGRect(x: spot.x - 12, y: spot.y - 12, width: 24, height: 24))
    show?(p!, 2, nil)
  }

  let fleet = Fleet(folder: folder), host = SkiffHost(fleet: fleet)
  var window: TestWindowProcess?
  if showsScreen {
    window = try? TestWindowProcess(x: 60, y: 60)
    window?.tell("sink")
    host.desk.frontApp = { window?.id }
    print("window", window?.places()["window"] ?? .zero)
  } else { host.desk.outline = outline }
  if !showsScreen { host.desk.demo = .init(displays: displays) { display, callback in queue.async { (shown, show) = (display, callback); draw() } } }
  host.desk.post = { event in
    let copy = event.type, at = event.location, clicks = event.getIntegerValueField(.mouseEventClickState)
    let dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1), flags = event.flags.rawValue & 0x1e0000
    let characters = copy == .keyDown ? NSEvent(cgEvent: event)?.characters ?? "" : ""
    queue.async {
      if copy == .scrollWheel { scrolled = max(0, scrolled - dy) } else if copy != .keyDown && copy != .keyUp { pointer = at }
      if copy == .leftMouseDown { outline.clicked(at: at) }
      if copy == .keyDown { typed = (characters == "\u{7f}" ? String(typed.dropLast()) : typed + characters).suffix(24).description }
      if copy != .keyUp && copy != .mouseMoved { log = "event \(copy.rawValue) at \(Int(at.x)),\(Int(at.y)) clicks \(clicks) flags \(String(flags, radix: 16))"; print(log, characters.debugDescription, "dy", dy) }
      draw()
    }
  }
  let clipboard = NSPasteboard(name: .init("app.skiff.demo.\(ProcessInfo.processInfo.processIdentifier)"))
  host.desk.clipboard = clipboard
  host.desk.downloads = folder.appending(path: "Downloads")
  host.desk.pictures = folder.appending(path: "Pictures of the screen")
  host.desk.home = folder
  host.desk.lock = { print("lock") }
  host.desk.mission = { print("mission") }
  host.desk.openBrowser = { onDone in print("browser"); onDone(window?.id ?? getpid()) }
  // SSH=<port> and SSH_KEY=<public key file> say where a stand-in for a locked Mac listens on this one.
  if let port = environment["SSH"].flatMap(Int.init), let key = environment["SSH_KEY"].flatMap({ try? String(contentsOfFile: $0, encoding: .utf8) }) { host.desk.neighborhood = loopback(ssh: (port, key), wake: 40_009) }
  host.locksAfterwards = true
  host.patience = 5
  host.onState = { print("state", $0) }
  host.onConnected = { print("connected", $0) }

  func invite() { if let code = fleet.openInvite() { print("code", code.text) } }
  fleet.onJoined = { print("joined", $0); invite() }
  var changes = clipboard.changeCount, isInviting = false
  Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
    if !isInviting, fleet.isOnline { isInviting = true; invite() }
    if clipboard.changeCount != changes { changes = clipboard.changeCount; print("clipboard", clipboard.string(forType: .string) ?? "") }
  }
  Timer.scheduledTimer(withTimeInterval: 540, repeats: true) { _ in invite() }
  Thread.detachNewThread {
    while let line = readLine() {
      DispatchQueue.main.async {
        switch line {
        case "disconnect": host.disconnect()
        case "quit": host.willQuit(); exit(0)
        case "off": host.stop()
        case "on": host.start()
        case "approve": fleet.requests.forEach { fleet.approve($0.id) }
        case "remove": fleet.devices.forEach { fleet.remove($0.id) }
        default: if line.hasPrefix("clip ") { Clipboard.put(String(line.dropFirst(5)), on: clipboard); changes = clipboard.changeCount }
        }
      }
    }
  }
  Task {
    do { try await fleet.create(on: .init(url: url, setup: setup)) } catch { print("couldn’t create a group:", error.localizedDescription); exit(1) }
    host.start()
  }
  NSApplication.shared.setActivationPolicy(.prohibited)
  NSApplication.shared.run()
  exit(0)
}
