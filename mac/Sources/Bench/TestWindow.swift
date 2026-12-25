import AppKit
import SkiffCore
import WebKit

/// What `Bench touch` and `Bench shape` look at instead of the user's own windows: `Bench window <x> <y>`, told what to do on its input.
@MainActor final class TestWindow: NSObject, WKNavigationDelegate {
  private final class Drawing: NSView {
    override func draw(_ dirty: NSRect) { NSColor.white.setFill(); bounds.fill() }
  }

  private let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 460, height: 420), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
  private var views: [String: NSView] = [:]
  private let web = WKWebView(frame: CGRect(x: 230, y: 20, width: 210, height: 260))

  init(at place: CGPoint) {
    super.init()
    func add(_ name: String, _ view: NSView, _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
      view.frame = CGRect(x: x, y: y, width: w, height: h)
      views[name] = view
      window.contentView!.addSubview(view)
    }
    func button(_ title: String) -> NSButton { let button = NSButton(title: title, target: nil, action: nil); button.isBordered = false; button.wantsLayer = true; button.layer?.backgroundColor = NSColor.systemTeal.cgColor; return button }
    add("alone", button("Alone"), 40, 360, 60, 20)
    add("left", button("Left"), 140, 360, 40, 20)
    add("right", button("Right"), 192, 360, 40, 20)
    add("field", NSTextField(string: "Some words"), 20, 310, 180, 22)
    add("secret", NSSecureTextField(string: "not a real one"), 20, 270, 180, 22)
    let text = NSTextView()
    text.string = (1...6).map { "Line \($0) of the text" }.joined(separator: "\n")
    add("area", text, 20, 120, 180, 120)
    add("drawing", Drawing(), 20, 20, 120, 80)
    add("beside", button("Tool"), 146, 50, 40, 20)
    window.contentView!.addSubview(web)
    web.navigationDelegate = self
    web.loadHTMLString("""
      <body style="font:14px system-ui;margin:10px"><p>Words before <a id=link href="#x">a link</a></p><canvas id=canvas width=80 height=40 style="border:1px solid"></canvas>
      <p><input id=input value="typed" size=12></p><div id=editable contenteditable style="border:1px solid;height:40px">edit me</div></body>
      """, baseURL: nil)
    window.title = "Skiff Bench"
    window.level = .floating
    window.isReleasedWhenClosed = false
    window.setFrameTopLeftPoint(CGPoint(x: place.x, y: NSScreen.screens[0].frame.maxY - place.y))
    window.orderFrontRegardless()
  }

  func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.report() }
  }

  /// Where everything is, counted from the top left corner of the main display.
  private func report() {
    let height = NSScreen.screens[0].frame.maxY
    func flip(_ rect: CGRect) -> [Double] { [rect.minX, height - rect.maxY, rect.width, rect.height] }
    var places = views.mapValues { flip(window.convertToScreen($0.convert($0.bounds, to: nil))) }
    places["window"] = flip(window.frame)
    let origin = flip(window.convertToScreen(web.convert(web.bounds, to: nil)))
    web.evaluateJavaScript("Object.fromEntries(['link','canvas','input','editable'].map(id => { const r = document.getElementById(id).getBoundingClientRect(); return [id, [r.x, r.y, r.width, r.height]] }))") { result, _ in
      for (name, rect) in result as? [String: [Double]] ?? [:] { places["web " + name] = [origin[0] + rect[0], origin[1] + rect[1], rect[2], rect[3]] }
      print(String(decoding: try! JSONEncoder().encode(places), as: UTF8.self))
    }
  }

  func obey(_ line: String) {
    let words = line.split(separator: " ").map(String.init)
    switch words.first {
    case "where": report()
    case "sink": window.level = .normal // macOS doesn't count a floating one as an ordinary window
    case "hang": Thread.sleep(forTimeInterval: 2)
    case "focus":
      if words[1] == "web" { window.makeFirstResponder(web); web.evaluateJavaScript("document.getElementById('\(words[2])').focus()") } else { window.makeFirstResponder(views[words[1]]) }
    case "type": (window.firstResponder as? NSTextView)?.insertText(words[1], replacementRange: NSRange(location: NSNotFound, length: 0))
    default: break
    }
  }
}

func runTestWindow(x: Double, y: Double) -> Never {
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  let window = MainActor.assumeIsolated { TestWindow(at: CGPoint(x: x, y: y)) }
  Thread.detachNewThread {
    while let line = readLine() { DispatchQueue.main.async { window.obey(line) } }
    exit(0) // whoever started it is gone
  }
  app.run()
  exit(0)
}

/// The other end of it.
final class TestWindowProcess {
  private let process = Process(), input = Pipe(), output = Pipe()
  var id: pid_t { process.processIdentifier }

  init(x: Double, y: Double) throws {
    process.executableURL = URL(filePath: CommandLine.arguments[0])
    process.arguments = ["window", "\(x)", "\(y)"]
    (process.standardInput, process.standardOutput) = (input, output)
    try process.run()
  }

  func tell(_ line: String) { input.fileHandleForWriting.write(Data((line + "\n").utf8)) }

  func places() -> [String: CGRect] {
    var line = Data()
    while let byte = try? output.fileHandleForReading.read(upToCount: 1), byte != Data("\n".utf8) { line += byte }
    return ((try? JSONDecoder().decode([String: [Double]].self, from: line)) ?? [:]).mapValues { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
  }

  func stop() { process.terminate() }
}

/// Usage: Bench touch. Shows a small window for a few seconds. The terminal it runs in needs the permission to control the Mac.
func runTouch() -> Never {
  guard ControlPermission.isGiven, let window = try? TestWindowProcess(x: 60, y: 60) else { print("allow this terminal to control the Mac first: \(ControlPermission.name)"); exit(1) }
  var hasArrow = true
  let outline = SystemOutline(app: window.id, hasArrow: { hasArrow }), places = window.places()
  var failures = 0, times: [Double] = []
  func check(_ name: String, _ isGood: Bool, _ detail: Any = "") { if !isGood { failures += 1 }; print(isGood ? "ok  " : "FAIL", name, detail) }
  func aim(_ point: CGPoint, _ reach: Double = 12) -> Aim {
    let began = nowMs(), aim = outline.aim(at: point, reach: reach)
    times.append(nowMs() - began)
    return aim
  }
  func place(_ name: String) -> CGRect { places[name] ?? .zero }
  func at(_ name: String, _ dx: Double, _ dy: Double) -> CGPoint { let rect = place(name); return CGPoint(x: rect.midX + dx, y: rect.midY + dy) }

  _ = aim(at("web link", 0, 0)) // a web page only starts to answer when it is asked for the first time
  usleep(200_000)
  times = []
  let below = at("alone", 0, 16) // 6 points under it
  check("just under a button lands on it", aim(below).landing.map(place("alone").contains) == true)
  check("but not from further away than asked", aim(below, 4) == .exact)
  check("on the button nothing changes", aim(at("alone", 0, 0)) == Aim(landing: nil, isOnControl: true))
  check("between two buttons nothing changes", aim(CGPoint(x: (place("left").maxX + place("right").minX) / 2, y: place("left").midY)) == .exact)
  check("nearer to one of them it lands there", aim(CGPoint(x: place("left").maxX + 3, y: place("left").midY)).landing.map(place("left").contains) == true)
  check("in text nothing changes", aim(at("area", 0, 0)) == .exact)
  hasArrow = false
  check("in a drawing nothing changes, even next to a button", aim(CGPoint(x: place("drawing").maxX - 2, y: place("beside").midY)) == .exact)
  hasArrow = true
  check("under a link lands on it", aim(at("web link", 0, 14)).landing.map(place("web link").insetBy(dx: -2, dy: -3).contains) == true)
  check("on a web page’s drawing nothing changes", aim(at("web canvas", 0, 18)) == .exact)

  func text(_ focus: String) -> TextPlace? { window.tell("focus " + focus); usleep(400_000); return outline.text() }
  let field = text("field"), secret = text("secret"), area = text("area"), input = text("web input"), editable = text("web editable")
  check("finds the caret in a field", field.map { text in text.caret.map { text.field.contains($0) } == true } == true, field as Any)
  check("in a password field only the field", secret != nil && secret?.caret == nil, secret as Any)
  check("in a text, on its last line", area.map { text in text.caret.map { abs($0.maxY - text.field.maxY) < 2 } == true } == true, area as Any)
  check("in a web form", input?.caret != nil, input as Any)
  check("in editable text on a web page", editable?.caret != nil, editable as Any)
  check("nothing when a button has the keyboard", { window.tell("focus alone"); usleep(300_000); return outline.text() == nil }())

  let usual = times.sorted()
  print(String(format: "     looking around takes p50 %.1f ms, longest %.1f ms", usual[usual.count / 2], usual.last!))
  window.tell("hang")
  usleep(100_000)
  let began = nowMs(), stuck = outline.aim(at: below, reach: 12)
  check("an app that hangs is given up", stuck == .exact && nowMs() - began < 450, String(format: "after %.0f ms", nowMs() - began))
  window.stop()
  print(failures == 0 ? "all passed" : "\(failures) failed")
  exit(failures == 0 ? 0 : 1)
}
