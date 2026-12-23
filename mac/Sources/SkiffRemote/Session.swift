import SkiffCore
import SwiftUI
import WebKit

/// Everything that lives from Connect to Disconnect.
@MainActor @Observable final class Session {
  private(set) var status = MacLink.Status.connecting
  private(set) var stats = ""
  private(set) var hasPicture = false
  var note: String?
  var inTerminal = false { didSet { if inTerminal { attachTerminal() } else { link.closeTerminal() } } }
  let screen: RemoteScreen
  @ObservationIgnored private(set) lazy var terminal = TerminalPage(link: link) { [weak self] in self?.attachTerminal() }
  @ObservationIgnored private let link: MacLink

  init(_ pairing: Pairing) {
    link = MacLink(pairing: pairing)
    screen = RemoteScreen(link: link)
    link.onStatus = { [weak self] status in
      self?.status = status
      if status == .connected { self?.attachTerminal() } else { self?.screen.forgetKeys() }
    }
    link.onStats = { [weak self] text, _ in self?.stats = text }
    link.onNote = { [weak self] in self?.note = $0 }
    link.onScreen = { [weak self] size, pixels in self?.hasPicture = true; self?.screen.setMac(size, pixelsAcross: pixels) }
    link.onWindow = { [weak self] in self?.screen.show($0) }
    link.onFrame = { [weak self] in self?.screen.show($0, tag: $1) }
    link.onTerminal = { [weak self] in self?.terminal.put($0) }
    link.start()
  }

  func close() {
    if inTerminal { terminal.close() }
    link.close()
  }

  /// Waits for the page to know its size, so programs draw correctly from the start.
  private func attachTerminal() {
    guard inTerminal, status == .connected, let size = terminal.size else { return }
    terminal.clear() // the Mac replays the recent output
    link.openTerminal(cols: size.cols, rows: size.rows)
  }
}

/// The same terminal page as on Android, which here also does the typing.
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

  /// Takes the keyboard as soon as it appears.
  private final class Page: WKWebView {
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
  }

  func put(_ data: Data) { view.evaluateJavaScript("put('\(data.base64EncodedString())')") }
  func clear() { view.evaluateJavaScript("term.reset(); term.focus()") }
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
