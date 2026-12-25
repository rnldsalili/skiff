import SkiffCore
import SwiftUI

struct ControlView: View {
  let model: Model

  var body: some View {
    Group {
      if let session = model.session { SessionView(session: session, model: model).id(ObjectIdentifier(session)) }
      else {
        Group {
          if !model.fleet.isMember { Welcome(model: model) }
          else if model.fleet.isPending { Waiting(model: model) }
          else if let approver = model.fleet.approver { Confirming(fleet: model.fleet, approver: approver) }
          else if let step = model.step { BeingControlled(model: model, step: step) }
          else { DevicesView(model: model) }
        }.navigationTitle("Skiff").navigationSubtitle("")
      }
    }
    .background { TitleBar(isClear: !(model.session.map { $0.hasPicture || $0.inTerminal } ?? false)) }
  }
}

/// SwiftUI's toolbarBackgroundVisibility does nothing in a window that AppKit made.
private struct TitleBar: NSViewRepresentable {
  let isClear: Bool
  func makeNSView(context: Context) -> NSView { NSView() }
  func updateNSView(_ view: NSView, context: Context) { DispatchQueue.main.async { view.window?.titlebarAppearsTransparent = isClear } }
}

private struct Welcome: View {
  let model: Model
  @State private var code = ""
  @State private var server = Fleet.Server.find()
  @State private var canCreate = false

  var body: some View {
    if let check = model.fleet.signingIn {
      Harbor(title: "Sign in in your browser", note: "A device you already use then asks about this Mac. Approve it there if it shows the same code: \(check)") { SailButton("Cancel") { model.fleet.cancelSignIn() } }
    } else {
      Harbor(
        title: "Welcome to Skiff", note: "Do you already use Skiff on another Mac? Click the sailboat in its menu bar, choose Pair a Device and click Copy Code. Then paste the code here.\(first)",
        warning: model.note ?? model.fleet.note
      ) {
        SecureField("Paste the code here", text: $code).textFieldStyle(.plain).font(.system(size: 15)).foregroundStyle(Color.ink)
          .padding(14).background(Color.sail, in: .rect(cornerRadius: 12)).colorScheme(.light).onSubmit { model.pair(code) }
        SailButton("Pair") { model.pair(code) }.disabled(code.isEmpty || model.isWorking)
        HStack {
          if isPublished { QuietButton("Sign In") { model.signIn() } }
          if canCreate { QuietButton(isPublished ? "Create Account" : "This Is My First Mac") { model.createAccount() } }
        }.disabled(model.isWorking)
      }
      .task { canCreate = await server?.takesAccounts() ?? false }
    }
  }

  private var isPublished: Bool { Fleet.Server.published != nil }
  private var first: String { server != nil ? "" : "\n\nIs this your first Mac? Run setup.sh in the Skiff folder first." }
}

private struct Waiting: View {
  let model: Model

  var body: some View {
    Harbor(title: "Waiting for approval", note: "A device you already use asks about this Mac. Approve it there if it shows the same code: \(model.fleet.check)", warning: model.note ?? model.fleet.note) {
      SailButton("Cancel") { model.fleet.leave() }
    }
  }
}

private struct Confirming: View {
  let fleet: Fleet, approver: Fleet.Device

  var body: some View {
    Harbor(title: "One last check", note: "“\(approver.name)” approved this Mac. To make sure that nobody else did, look at “\(approver.name)” now. Does it show this code?\n\n\(Fleet.check(approver.id))", warning: fleet.note) {
      SailButton("It Matches") { fleet.confirm(approver) }
      QuietButton("It Doesn’t Match") { fleet.leave(because: "This Mac wasn’t added, because someone else may have approved it. Before you sign in again, open your account page and remove every device you don’t know.") }
    }
  }
}

private struct BeingControlled: View {
  let model: Model, step: Model.Step

  var body: some View {
    switch step {
    case .question:
      Harbor(title: "Let your other devices control this Mac?", note: "They can then see its screen, use its mouse and keyboard, and open a terminal. You can change this at any time: click the sailboat in the menu bar.", warning: model.fleet.note) {
        SailButton("Allow") { model.onAnswer(true) }
        QuietButton("Not Now") { model.onAnswer(false) }
      }
    case .permissions:
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        let hasScreen = Permissions.hasScreen, hasControl = ControlPermission.isGiven, isDone = hasScreen && hasControl
        Harbor(title: isDone ? "This Mac is ready" : "Two things to allow", note: isDone ? "Your other devices can now connect to it." : "Turn on Skiff in System Settings for each of these. Then reopen Skiff here, because macOS only tells it about the screen after that.", warning: model.note) {
          HStack(spacing: 14) {
            SailButton(isDone ? "Done" : "Reopen Skiff") { if isDone { model.step = nil } else { model.reopen() } }.frame(width: 240)
            if !isDone { QuietButton("Later") { model.step = nil } }
          }
        } content: {
          VStack(spacing: 8) {
            Card(symbol: "cursorarrow.click", title: ControlPermission.name, detail: "To use this Mac’s mouse and keyboard\(ControlPermission.canBePartial ? ". Allow all apps, not only some" : "")") { permission(hasControl, Permissions.askForControl) }
            Card(symbol: "rectangle.inset.filled.badge.record", title: "Screen & System Audio Recording", detail: "To see this Mac’s screen and hear its sound") { permission(hasScreen, Permissions.askForScreen) }
          }
        }
      }
    }
  }

  @ViewBuilder private func permission(_ isGiven: Bool, _ ask: @escaping () -> Void) -> some View {
    if isGiven { Label("Allowed", systemImage: "checkmark.circle.fill") } else { Button("Allow…", action: ask) }
  }
}

private struct DevicesView: View {
  let model: Model
  @State private var renamed: Fleet.Device?
  @State private var removed: Fleet.Device?
  @State private var asked: Approval?
  @State private var name = ""
  @State private var isLeaving = false
  @State private var isDeleting = false
  private var fleet: Fleet { model.fleet }

  var body: some View {
    Harbor(title: "My devices", note: note, warning: model.note ?? fleet.note) {
      HStack(spacing: 14) {
        QuietButton("Remove This Mac…") { isLeaving = true }
        QuietButton("Account Page…") { model.openAccountPage() }.disabled(!fleet.isOnline)
        QuietButton("Delete Account…") { isDeleting = true }.disabled(!fleet.isOnline)
      }
    } content: {
      ScrollView {
        VStack(spacing: 8) {
          ForEach(fleet.requests) { request in
            Card(symbol: "person.badge.plus", title: request.name, detail: "Wants to join your devices. Approve it only if you just signed in on it yourself.") {
              Button("Decline") { fleet.decline(request.id) }
              Button("Approve…") { asked = Approval(id: request.id, name: request.name) { fleet.approve(request) } }
            }
          }
          ForEach(fleet.devices) { device in
            Card(symbol: device.kind == "mac" ? "laptopcomputer" : "iphone", title: device.name, detail: status(of: device)) {
              if !fleet.isTrusted(device.id) { Button("Approve…") { asked = Approval(id: device.id, name: device.name) { fleet.approve(device.id) } } }
              else if device.kind == "mac", device.isReady { Button(isTaken(device) ? "Take Over" : "Connect") { Task { await model.connect(to: device) } } }
              Menu("Options", systemImage: "ellipsis") {
                Button("Rename…") { (name, renamed) = (device.name, device) }
                Button("Remove…", role: .destructive) { removed = device }
              }.menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
            }
          }
        }
      }.scrollBounceBehavior(.basedOnSize)
    }
    .asks(about: $asked)
    .alert("Rename \(renamed?.name ?? "")", isPresented: Binding { renamed != nil } set: { if !$0 { renamed = nil } }, presenting: renamed) { device in
      TextField("Name", text: $name)
      Button("Rename") { fleet.rename(device.id, to: name) }
      Button("Cancel", role: .cancel) {}
    }
    .alert("Remove \(removed?.name ?? "")?", isPresented: Binding { removed != nil } set: { if !$0 { removed = nil } }, presenting: removed) { device in
      Button("Remove", role: .destructive) { fleet.remove(device.id) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in Text("It can no longer connect to your Macs, and is disconnected if it’s in use now. Passkeys that you added on it stop working too. To use it again, pair it again.") }
    .alert("Remove this Mac from your devices?", isPresented: $isLeaving) {
      Button("Remove", role: .destructive) { fleet.leave() }
      Button("Cancel", role: .cancel) {}
    } message: { Text("It can then no longer control your other Macs or be controlled, until you pair it again.") }
    .alert("Delete your account?", isPresented: $isDeleting) {
      Button("Delete", role: .destructive) { model.deleteAccount() }
      Button("Cancel", role: .cancel) {}
    } message: { Text("This disconnects all of your devices and deletes everything that Skiff’s service knows about you, including your passkeys. To use Skiff again, you start from the beginning.") }
  }

  private var note: String? {
    if !fleet.isOnline { return "Connecting…" }
    let mine = "This Mac is “\(fleet.name)”. Its check code is \(fleet.check)."
    return fleet.devices.isEmpty ? "\(mine) To add another device, click the sailboat in the menu bar and choose Pair a Device." : mine
  }

  private func isTaken(_ device: Fleet.Device) -> Bool { !device.busy.isEmpty && device.busy != fleet.id }

  private func status(of device: Fleet.Device) -> String {
    if !fleet.isTrusted(device.id) { return "Not approved yet" }
    if isTaken(device) { return "In use by \(fleet.device(device.busy)?.name ?? "another device")" }
    if device.online { return device.kind != "mac" || device.host ? "Online" : "Online, but can’t be controlled. Turn that on in its Skiff menu" }
    return device.seen > 0 ? "Last seen \(Date(timeIntervalSince1970: device.seen / 1000).formatted(.relative(presentation: .named)))" : "Offline"
  }
}

/// The code that people compare belongs to this device, whatever the list shows by then.
struct Approval { let id: String, name: String, approve: () -> Void }

extension View {
  func asks(about asked: Binding<Approval?>) -> some View {
    alert("Approve “\(asked.wrappedValue?.name ?? "")”?", isPresented: Binding { asked.wrappedValue != nil } set: { if !$0 { asked.wrappedValue = nil } }, presenting: asked.wrappedValue) { one in
      Button("Approve", action: one.approve)
      Button("Cancel", role: .cancel) {}
    } message: { Text("It can then control your Macs. Approve it only if it’s yours, and it shows this code:\n\n\(Fleet.check($0.id))") }
  }
}

private struct Card<Actions: View>: View {
  let symbol: String, title: String, detail: String
  @ViewBuilder let actions: Actions

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: symbol).font(.system(size: 20)).frame(width: 28).foregroundStyle(Color.hull).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
        Text(detail).font(.system(size: 12)).foregroundStyle(Color.ink.opacity(0.75)).fixedSize(horizontal: false, vertical: true)
      }.accessibilityElement(children: .combine)
      Spacer(minLength: 4)
      actions
    }
    .padding(.horizontal, 14).padding(.vertical, 10).foregroundStyle(Color.ink).background(Color.sail, in: .rect(cornerRadius: 12)).colorScheme(.light)
  }
}

private struct Tabs: View {
  let session: Session
  @State private var closing: MacLink.Shell?

  var body: some View {
    HStack(spacing: 4) {
      ScrollViewReader { scroll in
        ScrollView(.horizontal) {
          HStack(spacing: 4) { ForEach(session.shells) { tab($0).id($0.id) } }.padding(.horizontal, 6)
        }
        .scrollIndicators(.never)
        .onChange(of: session.shell) { _, shown in withAnimation { scroll.scrollTo(shown) } }
      }
      Button("New Terminal", systemImage: "plus") { session.openShell() }
        .labelStyle(.iconOnly).buttonStyle(.plain).keyboardShortcut("t").padding(.trailing, 12).help("Open another terminal in the same folder (⌘T)")
    }
    .frame(height: 34).foregroundStyle(.white).background(Color(hex: 0x0c1e2a))
    .confirmationDialog("Close this terminal?", isPresented: Binding { closing != nil } set: { if !$0 { closing = nil } }, presenting: closing) { shell in
      Button("Close", role: .destructive) { session.end(shell.id) }
    } message: { Text("\($0.command ?? "A program") is still running in it and will be stopped.") }
  }

  private func tab(_ shell: MacLink.Shell) -> some View {
    let isShown = shell.id == session.shell
    return HStack(spacing: 6) {
      Button { session.show(shell.id) } label: {
        HStack(spacing: 6) {
          if shell.needsUser { Circle().fill(Color(hex: 0xf0592b)).frame(width: 7, height: 7).accessibilityLabel("Has news") }
          Text(shell.name).lineLimit(1).frame(maxWidth: 200).fixedSize(horizontal: true, vertical: false).opacity(isShown ? 1 : 0.65)
        }.contentShape(.rect)
      }.accessibilityAddTraits(isShown ? .isSelected : [])
      if isShown {
        Button("Close Terminal", systemImage: "xmark") { if shell.command == nil { session.end(shell.id) } else { closing = shell } }
          .labelStyle(.iconOnly).imageScale(.small).opacity(0.65).help("Close this terminal")
      }
    }
    .buttonStyle(.plain).font(.callout).padding(.horizontal, 10).padding(.vertical, 5).background(isShown ? Color(hex: 0x1f3c4d) : .clear, in: .rect(cornerRadius: 7))
  }
}

struct SessionView: View {
  let session: Session
  let model: Model

  var body: some View {
    ZStack(alignment: .bottom) {
      if session.inTerminal {
        VStack(spacing: 0) {
          if !session.shells.isEmpty { Tabs(session: session) }
          Hosted(view: session.terminal.view).padding(6)
        }.background(Color(hex: 0x081722)) // the color in terminal.html
      }
      else { Hosted(view: session.screen).background(.black) }
      if session.hasPicture || session.inTerminal {
        if let message { Toast(message: message, isWaiting: session.note == nil) }
      } else {
        switch session.status {
        case .macOffline: Harbor(title: "Waiting for \(session.mac.name)", note: "It’s asleep, offline or can’t be controlled right now. This connects by itself when it’s back.", isAnchored: true) { cancel }
        case .connected: Harbor(title: "Connected", note: session.note ?? "Waiting for the picture…") { cancel }
        default: Harbor(title: "Connecting to \(session.mac.name)", note: session.note) { cancel }
        }
      }
    }
    .navigationTitle(session.mac.name)
    .navigationSubtitle(session.status == .connected ? session.stats : "Not connected")
    .toolbar {
      if !others.isEmpty {
        Menu("Switch Mac", systemImage: "macbook.and.iphone") {
          ForEach(others) { mac in Button(mac.name) { Task { await model.connect(to: mac) } } }
        }.help("Leave this Mac and control another one")
      }
      if session.status == .connected || session.hasPicture {
        if !session.inTerminal {
          if session.displays.count > 1 {
            Menu("Display", systemImage: "display.2") {
              ForEach(session.displays) { display in Toggle(display.name, isOn: Binding { display.id == session.display } set: { _ in session.choose(display.id) }) }
            }.help("Show another display of the other Mac")
          }
          if !ControlPermission.isGiven {
            Button("Allow ⌘Tab", systemImage: "command") { ControlPermission.ask() }
              .help("Shortcuts like ⌘Tab and ⌘Space stay on this Mac until you allow Skiff under \(ControlPermission.name)")
          }
          Button("Fit Window", systemImage: "arrow.up.left.and.arrow.down.right.rectangle") { session.screen.fitWindow() }
            .help("Reshape the other Mac’s front window to fit this one. Click again to put it back")
        }
        Toggle("Sound", systemImage: session.isHearing ? "speaker.wave.2.fill" : "speaker.slash", isOn: Bindable(session).isHearing)
          .help(session.isHearing ? "Mute the other Mac here" : "Hear the other Mac here")
        Button("Send Clipboard", systemImage: "arrow.up.doc.on.clipboard") { session.sendClipboard() }.help("Copy the text on this Mac’s clipboard to the other Mac")
        Button("Get Clipboard", systemImage: "arrow.down.doc") { session.getClipboard() }.help("Copy the text on the other Mac’s clipboard to this one")
        Menu("More", systemImage: "ellipsis.circle") {
          Button("Send Files…", systemImage: "arrow.up.doc") { session.pickFiles() }
          Button("Mission Control", systemImage: "rectangle.3.group") { session.showMissionControl() }
          Button("Lock Screen", systemImage: "lock") { session.lock() }
        }
        Button(session.inTerminal ? "Screen" : "Terminal", systemImage: session.inTerminal ? "desktopcomputer" : "terminal") { session.inTerminal.toggle() }
          .help(session.inTerminal ? "Show the screen" : "Type commands instead of using the screen. This stays quick on a bad connection")
        Button("Disconnect", systemImage: "xmark") { model.end() }.help("Disconnect")
      }
    }
    .onChange(of: session.status) { _, status in
      if case .ended(let reason) = status { model.end(reason) }
      if case .busy(let name) = status { model.end("\(session.mac.name) is in use by \(name). You can take over.") }
    }
    // Without a picture the note says what the Mac still needs, so it stays.
    .task(id: session.note) {
      guard session.note != nil, session.hasPicture || session.inTerminal else { return }
      try? await Task.sleep(for: .seconds(5))
      if !Task.isCancelled { session.note = nil }
    }
  }

  private var others: [Fleet.Device] { model.fleet.devices.filter { $0.kind == "mac" && $0.isReady && $0.id != session.mac.id && model.fleet.isTrusted($0.id) } }

  private var cancel: some View { SailButton("Cancel") { model.end() } }

  private var message: String? {
    if let note = session.note { return note }
    if let file = session.sending { return "Sending “\(file.name)”, \(Int(file.share * 100))%" }
    return switch session.status {
    case .connecting: "Connecting to \(session.mac.name)…"
    case .macOffline: "\(session.mac.name) went offline. This reconnects by itself."
    default: nil
    }
  }
}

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

private struct Harbor<Controls: View, Content: View>: View {
  let title: String, note: String?
  let warning: String?, isAnchored: Bool
  let controls: Controls, content: Content
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var isStill

  init(title: String, note: String?, warning: String? = nil, isAnchored: Bool = false, @ViewBuilder controls: () -> Controls, @ViewBuilder content: () -> Content = { EmptyView() }) {
    (self.title, self.note, self.warning, self.isAnchored, self.controls, self.content) = (title, note, warning, isAnchored, controls(), content())
  }

  var body: some View {
    GeometryReader { space in
      let isList = Content.self != EmptyView.self
      let shore = space.size.height - (isList ? 130 : 200), side = min(shore, space.size.width * (isList ? 0.36 : 0.44))
      let text = isList ? min(max(space.size.width * 0.5, 440), space.size.width - 64) : space.size.width * 0.42
      Sea(shore: shore) {
        Boat(isAnchored: isAnchored).frame(width: side, height: side)
          .phaseAnimator(isStill ? [0] : [-2.0, 2.0]) { $0.rotationEffect(.degrees($1), anchor: .bottom) } animation: { _ in .easeInOut(duration: 3) }
          .position(x: space.size.width * (isList ? 0.79 : 0.73), y: shore + 42 - side / 2)
          .animation(nil, value: space.size) // else the rocking also moves the boat slowly to its place in a new window
      }
      VStack(alignment: .leading, spacing: 10) {
        Text(title).font(.system(size: 34, weight: .bold))
        if let note { Text(note).font(.system(size: 15)) }
        if let warning { Text(warning).font(.system(size: 15)).foregroundStyle(Color(hex: scheme == .dark ? 0xFFB59C : 0x9E2A0A)) }
        content.padding(.top, 6)
      }
      .foregroundStyle(scheme == .dark ? Color(hex: 0xE3EEF2) : .ink).frame(width: text, alignment: .leading)
      .padding(.horizontal, 32).padding(.top, 64).frame(maxHeight: isList ? shore : nil, alignment: .top)
      VStack(spacing: 10) { controls }.frame(width: isList ? nil : 320).padding(.leading, 32).padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
    .ignoresSafeArea()
  }
}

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
