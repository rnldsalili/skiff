import SkiffCore
import SwiftUI

struct Welcome: View {
  let model: Model
  @State private var code = ""

  var body: some View {
    if model.isPaired {
      Harbor(title: "Your Mac is paired", note: nil, warning: model.note) {
        SailButton("Connect") { Task { await model.connect() } }
        QuietButton("Forget this Mac") { model.forget() }
      }
    } else {
      Harbor(title: "Pair with your Mac", note: "On the Mac you want to control, click the sailboat in the menu bar, choose Pair a Device and click Copy Code.", warning: model.note) {
        SecureField("Paste the code here", text: $code).textFieldStyle(.plain).font(.system(size: 15)).foregroundStyle(Color.ink)
          .padding(14).background(Color.sail, in: .rect(cornerRadius: 12)).colorScheme(.light).onSubmit { model.pair(code) }
        SailButton("Pair") { model.pair(code) }.disabled(code.isEmpty)
      }
    }
  }
}

struct SessionView: View {
  let session: Session
  let model: Model

  var body: some View {
    ZStack(alignment: .bottom) {
      if session.inTerminal { Hosted(view: session.terminal.view).padding(6).background(Color(hex: 0x081722)) } // the color in terminal.html
      else { Hosted(view: session.screen).background(.black) }
      if session.hasPicture || session.inTerminal {
        if let message { Toast(message: message, isWaiting: session.note == nil) }
      } else {
        switch session.status {
        case .macOffline: Harbor(title: "Waiting for your Mac", note: "It’s asleep, offline or not running Skiff. This connects by itself when it’s back.", isAnchored: true) { cancel }
        case .connected: Harbor(title: "Connected", note: session.note ?? "Waiting for the picture…") { cancel }
        default: Harbor(title: "Connecting to your Mac", note: nil) { cancel }
        }
      }
    }
    .navigationSubtitle(session.status == .connected ? session.stats : "Not connected")
    .toolbar {
      if session.status == .connected || session.hasPicture {
        if !session.inTerminal {
          if !AXIsProcessTrusted() {
            Button("Allow ⌘Tab", systemImage: "command") { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
              .help("Shortcuts like ⌘Tab and ⌘Space stay on this Mac until you allow Skiff Remote under Accessibility")
          }
          Button("Fit Window", systemImage: "arrow.up.left.and.arrow.down.right.rectangle") { session.screen.fitWindow() }
            .help("Reshape the other Mac’s front window to fit this one. Click again to put it back")
        }
        Button(session.inTerminal ? "Screen" : "Terminal", systemImage: session.inTerminal ? "desktopcomputer" : "terminal") { session.inTerminal.toggle() }
          .help(session.inTerminal ? "Show the screen" : "Open a shell, which stays quick on a bad connection")
        Button("Disconnect", systemImage: "xmark") { model.end() }.help("Disconnect")
      }
    }
    .onChange(of: session.status) { _, status in
      if status == .notPaired { model.end("Your Mac no longer accepts this pairing. Forget it and paste the new code.") }
      if status == .replaced { model.end("Another device connected to your Mac.") }
    }
    // Without a picture the note says what the Mac still needs, so it stays.
    .task(id: session.note) {
      guard session.note != nil, session.hasPicture || session.inTerminal else { return }
      try? await Task.sleep(for: .seconds(5))
      if !Task.isCancelled { session.note = nil }
    }
  }

  private var cancel: some View { SailButton("Cancel") { model.end() } }

  private var message: String? {
    if let note = session.note { return note }
    return switch session.status {
    case .connecting: "Connecting to your Mac…"
    case .macOffline: "Your Mac went offline. This reconnects by itself."
    default: nil
    }
  }
}

/// Puts one long-lived AppKit view in the window.
private struct Hosted: NSViewRepresentable {
  let view: NSView
  func makeNSView(context: Context) -> NSView { view }
  func updateNSView(_ view: NSView, context: Context) {}
}

private struct Toast: View {
  let message: String, isWaiting: Bool

  var body: some View {
    HStack(spacing: 10) {
      if isWaiting { ProgressView().controlSize(.small) }
      Text(message)
    }
    .padding(.horizontal, 18).padding(.vertical, 12).foregroundStyle(Color(hex: 0xDCE8ED))
    .background(Color(hex: 0x1F3C4D), in: .rect(cornerRadius: 14)).colorScheme(.dark).padding(20)
  }
}

/// A boat on the sea. Text goes in the sky, buttons go in the water.
private struct Harbor<Controls: View>: View {
  let title: String, note: String?
  var warning: String?, isAnchored = false
  @ViewBuilder let controls: Controls
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var isStill

  var body: some View {
    GeometryReader { space in
      let shore = space.size.height - 200, side = min(shore, space.size.width * 0.44)
      Sea(shore: shore) {
        Boat(isAnchored: isAnchored).frame(width: side, height: side)
          .phaseAnimator(isStill ? [0] : [-2.0, 2.0]) { $0.rotationEffect(.degrees($1), anchor: .bottom) } animation: { _ in .easeInOut(duration: 3) }
          .position(x: space.size.width * 0.73, y: shore + 42 - side / 2)
      }
      VStack(alignment: .leading, spacing: 10) {
        Text(title).font(.system(size: 34, weight: .bold))
        if let note { Text(note).font(.system(size: 15)) }
        if let warning { Text(warning).font(.system(size: 15)).foregroundStyle(Color(hex: scheme == .dark ? 0xFFB59C : 0x9E2A0A)) }
      }
      .foregroundStyle(scheme == .dark ? Color(hex: 0xE3EEF2) : .ink).frame(width: space.size.width * 0.42, alignment: .leading).padding(.horizontal, 32).padding(.top, 64)
      VStack(spacing: 10) { controls }.frame(width: 320).padding(.leading, 32).padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
    .ignoresSafeArea()
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar) // the sky goes up behind the title bar
  }
}

/// The boat from Look.kt, in a 100 by 100 square.
private struct Boat: View {
  let isAnchored: Bool

  var body: some View {
    Canvas { canvas, size in
      canvas.scaleBy(x: size.width / 100, y: size.height / 100)
      func shape(_ from: (Double, Double), _ draw: (inout Path) -> Void) -> Path { Path { $0.move(to: CGPoint(x: from.0, y: from.1)); draw(&$0); $0.closeSubpath() } }
      func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }
      if !isAnchored {
        canvas.fill(shape((53, 7)) { $0.addCurve(to: at(79, 68), control1: at(65, 26), control2: at(75, 46)); $0.addLine(to: at(53, 68)) }, with: .color(.sail))
        canvas.fill(shape((46.5, 16)) { $0.addCurve(to: at(20, 68), control1: at(41, 36), control2: at(32, 54)); $0.addLine(to: at(46.5, 68)) }, with: .color(.sail))
        canvas.draw(Text("⌘").font(.system(size: 17, weight: .medium)).foregroundStyle(Color.hull), at: at(62.5, 54))
      }
      canvas.fill(Path(CGRect(x: 49, y: 4, width: 1.8, height: 74)), with: .color(isAnchored ? .sail : .hull))
      canvas.fill(shape((11, 75)) {
        $0.addLine(to: at(89, 75)); $0.addCurve(to: at(68, 95), control1: at(86, 88), control2: at(79, 95))
        $0.addLine(to: at(32, 95)); $0.addCurve(to: at(11, 75), control1: at(21, 95), control2: at(14, 88))
      }, with: .color(.hull))
      canvas.fill(Path(CGRect(x: 13.6, y: 79, width: 72.8, height: 2.6)), with: .color(.sail))
    }
    .accessibilityHidden(true)
  }
}

private struct SailButton: View {
  let title: String, action: () -> Void
  @Environment(\.isEnabled) private var isEnabled
  init(_ title: String, action: @escaping () -> Void) { (self.title, self.action) = (title, action) }

  var body: some View {
    Button(action: action) {
      Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(isEnabled ? Color.ink : .sail.opacity(0.7)).frame(maxWidth: .infinity).padding(.vertical, 13)
        .background(Color.sail.opacity(isEnabled ? 1 : 0.25), in: .rect(cornerRadius: 12)).contentShape(.rect)
    }
    .buttonStyle(.plain).keyboardShortcut(.defaultAction)
  }
}

private struct QuietButton: View {
  let title: String, action: () -> Void
  init(_ title: String, action: @escaping () -> Void) { (self.title, self.action) = (title, action) }
  var body: some View { Button(title, action: action).buttonStyle(.plain).foregroundStyle(Color.sail).padding(6) }
}
