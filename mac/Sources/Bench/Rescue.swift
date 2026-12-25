import AppKit
import SkiffCore

/// Nothing leaves this Mac: the signal to wake up and the SSH connection go to itself.
func loopback(ssh: (port: Int, key: String)?, wake: UInt16) -> Neighborhood {
  var place = Neighborhood()
  place.networks = { [Network(mac: "02:00:00:00:00:01", ip: "127.0.0.1", bits: 32)] }
  place.wakes = { true }
  place.login = { ssh.map { ("tester", [$0.key.split(whereSeparator: \.isWhitespace).prefix(2).joined(separator: " ")]) } }
  place.sshPort = ssh?.port ?? 1
  place.wakePort = wake
  return place
}

/// Usage: Bench rescue <url> <setup secret> <folder> [<port of a fake locked Mac's SSH> <its public host key>]. The password there is “open sesame”.
@MainActor func runRescue(url: String, setup: String, folder: URL, ssh: (port: Int, key: String)?) async -> Never {
  var failures = 0
  func check(_ name: String, within seconds: Double = 20, _ isDone: () -> Bool) async {
    let began = nowMs()
    while !isDone(), nowMs() - began < seconds * 1000 { try? await Task.sleep(for: .milliseconds(20)) }
    let isGood = isDone()
    if !isGood { failures += 1 }
    print(isGood ? "ok  " : "FAIL", name, String(format: "(%.0f ms)", nowMs() - began))
  }

  let listener = socket(AF_INET, SOCK_DGRAM, 0)
  var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
  (address.sin_family, address.sin_addr.s_addr) = (sa_family_t(AF_INET), UInt32(0x7F00_0001).bigEndian)
  withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = (bind(listener, $0, size), getsockname(listener, $0, &size)) } }
  let lock = NSLock()
  var packets: [Data] = []
  Thread.detachNewThread {
    var buffer = [UInt8](repeating: 0, count: 2048)
    while true { let count = recv(listener, &buffer, buffer.count, 0); lock.withLock { packets.append(Data(buffer[0..<max(0, count)])) } }
  }

  let place = loopback(ssh: ssh, wake: UInt16(bigEndian: address.sin_port))
  let names = ["helper", "sleeper", "viewer"], fleets = names.map { Fleet(folder: folder.appending(path: $0)) }, (helper, sleeper, viewer) = (fleets[0], fleets[1], fleets[2])
  let hosts = fleets.prefix(2).map { SkiffHost(fleet: $0) }
  var locks = 0, connections: [String] = [], states: [SkiffHost.State] = [.off, .off]
  for (index, host) in hosts.enumerated() {
    let picture = blankPicture()
    host.desk.demo = .init(displays: [Display(id: 1, name: "Display", frame: CGRect(x: 0, y: 0, width: 640, height: 360), scale: 1)]) { $1(picture, 1, nil) }
    host.desk.post = { _ in }
    host.desk.lock = { DispatchQueue.main.async { locks += 1 } }
    host.desk.neighborhood = place
    host.locksAfterwards = true
    host.patience = 3
    host.onConnected = { connections.append($0) }
    host.onState = { states[index] = $0 }
  }
  [sleeper, viewer].forEach { $0.need(.window, true) }

  do {
    try await helper.create(on: .init(url: url, setup: setup))
    hosts[0].start()
    await check("the first Mac is online") { helper.isOnline }
    for other in [sleeper, viewer] {
      try await Task.sleep(for: .milliseconds(300))
      guard let code = helper.openInvite() else { print("FAIL no code"); exit(1) }
      try await Task.sleep(for: .milliseconds(300))
      try await other.join(code)
      await check("another joins") { helper.isTrusted(other.id) && other.isTrusted(helper.id) }
    }
    hosts[1].start()
    await check("the viewer trusts both") { [helper, sleeper].allSatisfy { mac in viewer.isTrusted(mac.id) && viewer.device(mac.id)?.isReady == true } && helper.isTrusted(sleeper.id) }
  } catch { print("FAIL", error.localizedDescription); exit(1) }

  func connect(to mac: Fleet, isErrand: Bool = false) -> (link: MacLink, status: () -> MacLink.Status, frames: () -> Int) {
    let link = MacLink(fleet: viewer, mac: mac.id, isErrand: isErrand)
    var status = MacLink.Status.connecting, frames = 0
    link.onStatus = { status = $0 }
    link.onFrame = { _, _ in frames += 1 }
    link.start()
    return (link, { status }, { frames })
  }

  let first = connect(to: sleeper)
  var card: (String, String)?, terminal = "", shown = 0
  first.link.onCard = { card = ($0, $1) }
  first.link.onTerminal = { terminal += String(decoding: $0, as: UTF8.self) }
  first.link.onTerminalShown = { if !$1 { terminal = "" }; shown = $0; _ = $2 }
  await check("connects") { first.status() == .connected }
  await check("learns how to wake that Mac") { card != nil }
  first.link.look(at: Viewport(id: 1, x: 0, y: 0, w: 640, h: 360, pw: 640, ph: 360))
  await check("sees its picture") { first.frames() > 0 }
  first.link.openTerminal(cols: 80, rows: 24)
  await check("opens a terminal") { !terminal.isEmpty }
  first.link.leaveAlone(for: 60)
  try? await Task.sleep(for: .seconds(1))
  let before = first.frames()
  try? await Task.sleep(for: .seconds(3))
  await check("gets no picture while it is away", within: 0) { first.frames() == before && first.status() == .connected && states[1] == .connected(viewer.name) }
  await check("the Mac locks soon after it left") { locks == 1 }
  first.link.comeBack()
  first.link.openTerminal(shown, cols: 80, rows: 24)
  first.link.write(Data("echo $((6*7))x\n".utf8))
  await check("finds its terminal again") { terminal.contains("42x") }
  first.link.leaveTerminal()
  await check("and the picture") { first.frames() > before }
  first.link.leaveAlone(for: 60)
  first.link.comeBack()
  try? await Task.sleep(for: .seconds(4))
  await check("doesn’t lock if it is soon back", within: 0) { locks == 1 }
  first.link.leaveAlone(for: 0)
  await check("the Mac ends it if it stays away too long, and locks once", within: 25) { locks == 2 && states[1] != .connected(viewer.name) }
  first.link.close()

  func errand(_ name: String, _ expected: String, _ ask: (MacLink) -> Void) async {
    let visit = connect(to: helper, isErrand: true)
    var word: String?
    visit.link.onErrand = { word = $0 }
    await check("\(name): reaches the helper") { visit.status() == .connected }
    ask(visit.link)
    await check("\(name): hears “\(expected)”", within: 60) { word == expected }
    if word != expected { print("     instead:", word ?? "nothing") }
    visit.link.close()
    await check("\(name): leaves") { states[0] == .waiting }
  }
  guard let card else { exit(1) }
  await errand("wake", "sent") { $0.wake(card.0, card.1) }
  let magic = Data(repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in [2, 0, 0, 0, 0, 1] as [UInt8] }
  await check("the signal arrives", within: 1) { lock.withLock { packets.count >= 2 && packets.allSatisfy { $0 == magic } } }
  await errand("a changed card", "untrusted") { $0.wake(card.0.replacingOccurrences(of: "02:00", with: "04:00"), card.1) }
  if ssh != nil {
    await errand("a wrong password", "refused") { $0.unlock(card.0, card.1, password: "wrong") }
    await errand("the right one", "unlocked") { $0.unlock(card.0, card.1, password: "open sesame") }
  } else { await errand("no SSH there", "absent") { $0.unlock(card.0, card.1, password: "x") } }
  await check("the helper shows each visit, but doesn’t lock", within: 0) { locks == 2 && connections.count >= 4 }

  _ = try? await helper.deleteAccount()
  print(failures == 0 ? "all passed" : "\(failures) failed")
  exit(failures == 0 ? 0 : 1)
}

private func blankPicture() -> CVPixelBuffer {
  var picture: CVPixelBuffer?
  CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &picture)
  return picture!
}
