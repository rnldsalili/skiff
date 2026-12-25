import SkiffCore
import SwiftUI
import WebKit

@MainActor @Observable final class Session {
  let mac: Fleet.Device
  private(set) var status = MacLink.Status.connecting
  private(set) var stats = ""
  private(set) var hasPicture = false
  private(set) var displays: [MacLink.Shown] = []
  private(set) var display = 0
  private(set) var sending: (name: String, share: Double)?
  var note: String?
  var inTerminal = false { didSet { if inTerminal { attachTerminal() } else { link.leaveTerminal() } } }
  /// Empty if the other Mac's Skiff is too old for several.
  private(set) var shells: [MacLink.Shell] = []
  private(set) var shell: Int?
  var isHearing = false { didSet { switchSound() } }
  let screen: RemoteScreen
  @ObservationIgnored private var page: TerminalPage?
  @ObservationIgnored private var knowsShells = false
  @ObservationIgnored private let link: MacLink
  @ObservationIgnored private var player: SoundPlayer?

  init(fleet: Fleet, mac: Fleet.Device) {
    self.mac = mac
    link = MacLink(fleet: fleet, mac: mac.id)
    screen = RemoteScreen(link: link)
    link.onStatus = { [weak self] status in
      guard let self else { return }
      self.status = status
      if status == .connected { knowsShells = false; attachTerminal(); if isHearing { switchSound() } } else { screen.forgetKeys() }
    }
    link.onStats = { [weak self] text, _ in self?.stats = text }
    link.onNote = { [weak self] in self?.note = $0 }
    link.onScreen = { [weak self] size, pixels in self?.hasPicture = true; self?.screen.setMac(size, pixelsAcross: pixels) }
    link.onDisplays = { [weak self] in self?.display = $0; self?.displays = $1 }
    link.onWindow = { [weak self] in self?.screen.show($0) }
    link.onFrame = { [weak self] in self?.screen.show($0, tag: $1) }
    link.onTerminal = { [weak self] in self?.terminal.put($0) }
    link.onTerminals = { [weak self] in self?.list($0) }
    link.onTerminalShown = { [weak self] id, isLive in
      if !isLive { self?.shell = id }
      self?.terminal.tell(isLive ? "live()" : "replay()")
    }
    link.onClipboard = { [weak self] text, isSecret in
      Clipboard.put(text, isSecret: isSecret)
      self?.note = "Copied from \(mac.name). Paste it here with ⌘V."
    }
    screen.onFiles = { [weak self] in self?.send($0) }
    link.start()
  }

  var terminal: TerminalPage {
    if let page { return page }
    let new = TerminalPage(link: link) { [weak self] in self?.attachTerminal() }
    page = new
    return new
  }

  func close() {
    page?.close()
    player?.stop()
    link.close()
  }

  private func list(_ now: [MacLink.Shell]) {
    let (isFirst, before) = (!knowsShells, shells)
    (knowsShells, shells) = (true, now)
    guard inTerminal else { return }
    if isFirst { attachTerminal() }
    else if !before.isEmpty, now.isEmpty { inTerminal = false }
    else if let index = before.firstIndex(where: { $0.id == shell }), !now.contains(where: { $0.id == shell }) { show(now[min(index, now.count - 1)].id) }
  }

  func show(_ shell: Int) { self.shell = shell; attachTerminal() }
  func openShell() { attachTerminal(0) }
  func end(_ shell: Int) { link.endTerminal(shell) }

  private func attachTerminal(_ wanted: Int? = nil) {
    guard inTerminal, status == .connected, let size = terminal.size else { return }
    terminal.tell(knowsShells ? "leave()" : "clear()") // the Mac replays the recent output
    terminal.tell("term.focus()")
    link.openTerminal(wanted ?? shell, cols: size.cols, rows: size.rows)
  }

  /// A new player each time, because the other Mac's packet counter starts over.
  private func switchSound() {
    player?.stop()
    player = isHearing ? SoundPlayer() : nil
    link.onSound = { [player] in player?.play($0) }
    link.hear(isHearing)
  }

  func choose(_ display: Int) { link.choose(display: display) }
  func showMissionControl() { link.showMissionControl() }
  func lock() { link.lock() }
  func getClipboard() { link.askForClipboard() }

  func sendClipboard() {
    guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return note = "There’s no copied text on this Mac. Copy some first." }
    do {
      try link.give(clipboard: text)
      note = "Copied to \(mac.name). Paste it there with ⌘V."
    } catch { note = error.plain("The text wasn’t copied. Try again.") }
  }

  func pickFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.prompt = "Send"
    panel.message = "Choose files to put in the Downloads folder of \(mac.name)."
    panel.begin { [weak self] in if $0 == .OK { self?.send(panel.urls) } }
  }

  private func send(_ files: [URL]) {
    link.send(files) { [weak self] in self?.sending = ($0, $1) } onDone: { [weak self] in self?.sending = nil; self?.note = $0 }
  }
}

@MainActor final class TerminalPage: NSObject, WKScriptMessageHandler {
  let view: WKWebView
  private(set) var size: (cols: Int, rows: Int)?
  private let link: MacLink, onReady: () -> Void

  init(link: MacLink, onReady: @escaping () -> Void) {
    (self.link, self.onReady) = (link, onReady)
    let config = WKWebViewConfiguration()
    let bridge = """
      const post = (kind) => (...values) => webkit.messageHandlers.skiff.postMessage({ kind, values });
      window.skiff = { hasKeyboard: true, ready: post("ready"), resize: post("resize"), write: post("write") };
      """
    config.userContentController.addUserScript(WKUserScript(source: bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    view = Page(frame: .zero, configuration: config)
    super.init()
    view.underPageBackgroundColor = NSColor(Color(hex: 0x081722))
    config.userContentController.add(self, name: "skiff")
    let page = Bundle.main.url(forResource: "terminal", withExtension: "html", subdirectory: "terminal")! // build.sh puts it there
    view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
  }

  private final class Page: WKWebView {
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
  }

  func put(_ data: Data) { view.evaluateJavaScript("put('\(data.base64EncodedString())')") }
  func tell(_ script: String) { view.evaluateJavaScript(script) }
  func close() { view.configuration.userContentController.removeAllScriptMessageHandlers() }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let body = message.body as? [String: Any], let values = body["values"] as? [Any] else { return }
    if body["kind"] as? String == "write", let text = values.first as? String { return link.write(Data(text.utf8)) }
    guard let cols = values.first as? Int, let rows = values.last as? Int else { return }
    let isFirst = size == nil
    size = (cols, rows)
    if isFirst { onReady() } else { link.resizeTerminal(cols: cols, rows: rows) }
  }
}
