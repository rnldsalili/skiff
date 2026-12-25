import AppKit
import SkiffCore

/// Usage: Bench control <code, or - if the folder already joined> <folder> <the demo host's folder> [hold [a port of the host to open here]]
@MainActor func runControl(code: String, folder: URL, hostFolder: URL, hold: Bool) async -> Never {
  var failures = 0
  func check(_ name: String, within seconds: Double, _ isDone: () -> Bool) async {
    let began = nowMs()
    while !isDone(), nowMs() - began < seconds * 1000 { try? await Task.sleep(for: .milliseconds(20)) }
    let isGood = isDone()
    if !isGood { failures += 1 }
    print(isGood ? "ok  " : "FAIL", name, String(format: "(%.0f ms)", nowMs() - began))
  }

  func check(_ name: String, _ isDone: () -> Bool) async { await check(name, within: 10, isDone) }

  let fleet = Fleet(folder: folder)
  fleet.need(.window, true)
  if code != "-" { do { try await fleet.join(PairingCode(code)) } catch { print("FAIL join:", error.localizedDescription); exit(1) } }
  await check("joined, and trusts the host") { fleet.devices.contains { $0.isReady && fleet.isTrusted($0.id) } }
  guard let mac = fleet.devices.first(where: { $0.isReady && fleet.isTrusted($0.id) }) else { print("no Mac to control:", fleet.note ?? ""); exit(1) }

  let link = MacLink(fleet: fleet, mac: mac.id)
  var status = MacLink.Status.connecting, size = CGSize.zero, displays: [MacLink.Shown] = [], shown = 0, note = "", clip: String?, terminal = "", shells: [MacLink.Shell] = [], shell = 0, packets = 0
  var frame: (width: Int, height: Int, tag: Int)?, sent: String?
  var answers: [Int: (isGood: Bool, text: String)] = [:]
  let lock = NSLock()
  link.onStatus = { status = $0; print("     status", $0) }
  link.onScreen = { size = $0; _ = $1 }
  link.onDisplays = { (shown, displays) = ($0, $1) }
  link.onAnswer = { answers[$0] = ($1, $2 ?? "") }
  link.onNote = { note = $0; print("     note", $0) }
  link.onClipboard = { text, _ in clip = text }
  link.onTerminal = { terminal += String(decoding: $0, as: UTF8.self) }
  link.onTerminals = { shells = $0 }
  link.onTerminalShown = { if !$1 { (shell, terminal) = ($0, "") }; _ = $2 }
  link.onSound = { packet in lock.withLock { packets += packet.count > 4 ? 1 : 0 } }
  link.onFrame = { frame = (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0), $1) }
  link.start()
  await check("connects", within: 20) { status == .connected }
  await check("hears about both displays") { displays.map(\.name) == ["Built-in Display", "Studio Display"] && shown == 1 && size == CGSize(width: 1512, height: 982) }
  link.look(at: Viewport(id: 1, x: 0, y: 0, w: 1512, h: 982, pw: 756, ph: 490))
  await check("gets the picture it asked for") { frame.map { $0 == (756, 490, 1) } == true }
  await check("shows as in use") { fleet.device(mac.id)?.busy == fleet.id }

  link.choose(display: 2)
  await check("switches to the other display") { shown == 2 && size == CGSize(width: 1280, height: 720) }
  link.look(at: Viewport(id: 2, x: 0, y: 0, w: 1280, h: 720, pw: 640, ph: 360))
  await check("gets that display’s picture") { frame.map { $0 == (640, 360, 2) } == true }
  link.button("left", isDown: true, at: CGPoint(x: 10, y: 20), clicks: 1, modifiers: [], number: 1)
  link.button("left", isDown: false, at: CGPoint(x: 10, y: 20), clicks: 1, modifiers: [], number: 2)

  var touches: [String: (place: CGRect, isTapped: Bool)] = [:], isShaped: Bool?
  link.onTouch = { touches[$0] = ($1, $2) }
  link.onShape = { isShaped = $0 }
  let button = CGRect(x: 1280 - 422, y: 402, width: 80, height: 80)
  link.tap(at: CGPoint(x: button.minX - 6, y: button.midY), reach: 12, number: 10, held: 0.06)
  await check("a tap just beside a button lands on it") { touches["hit"].map { button.contains($0.place.origin) } == true && touches["caret"] == nil }
  link.tap(at: CGPoint(x: 1280 - 300, y: 720 - 45), reach: 12, number: 12, held: 0.06)
  await check("a tap into a text field says where the text goes") { touches["caret"]?.isTapped == true }
  let caret = touches["caret"]?.place.minX ?? 0
  link.type("ab")
  await check("and typing moves that") { touches["caret"].map { $0.place.minX > caret + 15 && !$0.isTapped } == true }
  link.shape(CGSize(width: 600, height: 1100))
  await check("shows a display in the phone’s shape") { isShaped == true && size == CGSize(width: 600, height: 1100) && displays.count == 3 }
  link.look(at: Viewport(id: 3, x: 0, y: 0, w: 600, h: 1100, pw: 600, ph: 1100))
  await check("gets its picture") { frame.map { $0 == (600, 1100, 3) } == true }
  link.shape(nil)
  await check("and takes it away again") { isShaped == false && displays.count == 2 && shown == 1 }

  link.askForClipboard()
  await check("says when the clipboard is empty") { note.contains("no copied text") || clip != nil }
  try? link.give(clipboard: "Grüße 👋 from Bench")
  link.askForClipboard()
  await check("copies text there and back") { clip == "Grüße 👋 from Bench" }

  link.hear(true)
  await check("hears sound") { lock.withLock { packets } >= 40 }
  link.hear(false)
  try? await Task.sleep(for: .milliseconds(500))
  let before = lock.withLock { packets }
  try? await Task.sleep(for: .milliseconds(300))
  let after = lock.withLock { packets }
  await check("goes quiet again", within: 0) { before == after }

  let file = folder.appending(path: "Bench file.bin"), bytes = Data((0..<3_000_001).map { _ in UInt8.random(in: 0...255) })
  try? bytes.write(to: file)
  for turn in ["a file", "it again, without replacing the first"] {
    sent = nil
    link.send([file]) { _, _ in } onDone: { sent = $0 }
    await check("sends \(turn)", within: 30) { sent != nil }
    print("     " + (sent ?? ""))
    let name = sent?.split(whereSeparator: "“”".contains).first.map(String.init) ?? ""
    await check("which arrives intact", within: 1) { (try? Data(contentsOf: hostFolder.appending(path: "Downloads/\(name)"))) == bytes }
  }

  await checkFiles(link, hostFolder: hostFolder, check)
  await checkWeb(link, check)

  link.openTerminal(cols: 80, rows: 24)
  await check("opens a terminal") { !terminal.isEmpty }
  link.write(Data("echo $((6*7))x\n".utf8))
  await check("runs a command") { terminal.contains("42x") }
  let first = shell
  link.openTerminal(0, cols: 80, rows: 24)
  link.write(Data("echo $((6*8))x\n".utf8))
  await check("types into a second one at once") { shell != first && shells.count == 2 && terminal.contains("48x") && !terminal.contains("42x") }
  let second = shell
  link.openTerminal(first, cols: 80, rows: 24)
  await check("finds the first as it was") { shell == first && terminal.contains("42x") }
  link.endTerminal(second)
  await check("closes the second") { shells.map(\.id) == [first] }
  link.openTerminal(second, cols: 80, rows: 24)
  link.write(Data("echo $((6*9))x\n".utf8))
  try? await Task.sleep(for: .milliseconds(500))
  link.type(in: first)
  link.write(Data("echo $((6*11))x\n".utf8))
  await check("keeps typing meant for a closed one out of the first") { shell == first && terminal.contains("66x") && !terminal.contains("54x") }
  link.confirm(1, typedIn: first)
  link.confirm(2, typedIn: second)
  await check("says whether typing arrived") { answers[1]?.isGood == true && answers[2]?.isGood == false }

  link.keepStill(3, of: CGRect(x: 100, y: 50, width: 600, height: 400))
  link.draw(["2000,2000 8000,2000 8000,8000 2000,8000 2000,2000"], onStill: 3)
  link.draw([], onStill: 4)
  await check("keeps a sharp picture with what was drawn on it") { answers[3]?.isGood == true }
  await check("but only the one that was taken") { answers[4]?.isGood == false }
  let path = answers[3]?.text ?? ""
  print("     " + path)
  let picture = NSImage(contentsOfFile: path.replacingOccurrences(of: "\\", with: ""))?.representations.first
  await check("in the Mac’s full sharpness", within: 0) { picture?.pixelsWide == 1200 && picture?.pixelsHigh == 800 }
  link.write(Data("\u{1b}[200~ls -l \(path)\u{1b}[201~".utf8))
  link.write(Data("\r".utf8))
  await check("under a path that the terminal understands") { terminal.contains("-rw-------") }
  link.leaveTerminal()
  link.showMissionControl()

  if hold {
    let site = CommandLine.arguments.last.flatMap(UInt16.init).map { Far(link, to: $0) }
    try? await Task.sleep(for: .milliseconds(300))
    if let site { print("the host’s website is at http://localhost:\(site.port)/") }
    print(failures == 0 ? "holding" : "holding after \(failures) failures")
    while true {
      try? await Task.sleep(for: .milliseconds(100))
      if case .ended(let why) = status { print("ended:", why); exit(0) }
      if case .busy(let name) = status { print("busy:", name); exit(0) }
    }
  }
  link.close()
  await check("frees the Mac when it leaves") { fleet.device(mac.id)?.busy == "" }
  print(failures == 0 ? "all passed" : "\(failures) failed")
  exit(failures == 0 ? 0 : 1)
}
