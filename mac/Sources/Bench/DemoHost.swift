import AppKit
import SkiffCore

/// `Bench host <url> <secret in base64>`: the real host with a made-up desktop. Clicks and typing never reach this Mac, but opening the terminal starts a real shell on it.
func runDemoHost() -> Never {
  let host = SkiffHost(pairing: Pairing(url: CommandLine.arguments[2], secret: Data(base64Encoded: CommandLine.arguments[3])!))
  let points = CGSize(width: 1512, height: 982)
  let queue = DispatchQueue(label: "demo")
  var show: ((CVPixelBuffer, Double, [CGRect]?) -> Void)?
  var typed = "", log = "waiting for input", pointer = CGPoint.zero, scrolled = 0.0
  func draw() {
    var p: CVPixelBuffer?
    CVPixelBufferCreate(nil, 3024, 1964, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
    CVPixelBufferLockBaseAddress(p!, []); defer { CVPixelBufferUnlockBaseAddress(p!, []) }
    let c = CGContext(data: CVPixelBufferGetBaseAddress(p!), width: 3024, height: 1964, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(p!), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    c.scaleBy(x: 2, y: 2)
    c.setFillColor(CGColor(red: 0.13, green: 0.22, blue: 0.33, alpha: 1)); c.fill(CGRect(origin: .zero, size: points))
    c.setFillColor(CGColor(gray: 0.97, alpha: 1)); c.fill(CGRect(x: 60, y: 60, width: 1000, height: 780))
    func text(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ color: NSColor) {
      c.textPosition = CGPoint(x: x, y: points.height - y)
      CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color])), c)
    }
    text("Skiff test desktop", 60, 50, 24, .white)
    for i in 0..<48 { let row = i + Int(scrolled / 16); text("\(row)  The quick brown fox jumps over the lazy dog, line \(row * 7919 % 1000).", 80, 170 + Double(i) * 15.5, 12, i % 5 == 0 ? .systemBlue : .black) }
    text("typed: \(typed)", 1090, 200, 18, .white); text(log, 1090, 240, 14, .white)
    for (i, color) in [NSColor.systemRed, .systemGreen, .systemBlue, .systemYellow].enumerated() { c.setFillColor(color.cgColor); c.fill(CGRect(x: 1090 + i * 90, y: 500, width: 80, height: 80)) }
    c.setStrokeColor(NSColor.systemPink.cgColor); c.setLineWidth(3); c.strokeEllipse(in: CGRect(x: pointer.x - 12, y: points.height - pointer.y - 12, width: 24, height: 24))
    show?(p!, 2, nil)
  }
  host.demo = (points, { callback in queue.async { show = callback; draw() } }, { event in
    let copy = event.type, at = event.location, clicks = event.getIntegerValueField(.mouseEventClickState)
    let dy = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1), flags = event.flags.rawValue & 0x1e0000
    let characters = copy == .keyDown ? NSEvent(cgEvent: event)?.characters ?? "" : ""
    queue.async {
      if copy == .scrollWheel { scrolled = max(0, scrolled - dy) } else if copy != .keyDown && copy != .keyUp { pointer = at }
      if copy == .keyDown { typed = (characters == "\u{7f}" ? String(typed.dropLast()) : typed + characters).suffix(24).description }
      if copy != .keyUp && copy != .mouseMoved { log = "event \(copy.rawValue) at \(Int(at.x)),\(Int(at.y)) clicks \(clicks) flags \(String(flags, radix: 16))"; print(log, characters.debugDescription, "dy", dy) }
      draw()
    }
  })
  host.onState = { print("state", $0) }
  host.start()
  NSApplication.shared.setActivationPolicy(.prohibited)
  NSApplication.shared.run()
  exit(0)
}
