import XCTest
@testable import SkiffCore

final class RescueTests: XCTestCase {
  private let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB"
  private let home = Network(mac: "02:00:00:00:00:0a", ip: "192.168.1.20", bits: 24)

  private func card(user: String = "sam", nets: [Network]? = nil, keys: [String]? = nil) -> RescueCard {
    RescueCard(id: String(repeating: "a", count: 32), to: String(repeating: "b", count: 32), nets: nets ?? [home], wakes: true, user: user, keys: keys ?? [key])
  }

  func testNetworksKnowTheirNeighbors() {
    XCTAssertTrue(home.contains("192.168.1.255"))
    for other in ["192.168.2.20", "8.8.8.8", "", "192.168.1.20; true", "fe80::1"] { XCTAssertFalse(home.contains(other), other) }
    XCTAssertFalse(Network(mac: home.mac, ip: home.ip, bits: 0).contains("8.8.8.8"), "a card can't claim the whole internet")
    XCTAssertEqual(home.broadcast?.sin_addr.s_addr, UInt32(0xC0A8_01FF).bigEndian)
    for bits in [-1, 0, 32, 99] { XCTAssertNotNil(Network(mac: home.mac, ip: home.ip, bits: bits).broadcast) }
    XCTAssertNil(Network(mac: home.mac, ip: "nonsense", bits: 24).broadcast)
    for network in Network.all() { XCTAssertNotNil(MagicPacket.bytes(for: network.mac)); XCTAssertNotNil(network.broadcast) }
  }

  func testTheSignalToWakeUp() {
    XCTAssertEqual(MagicPacket.bytes(for: "02:00:00:00:00:0a"), Data(repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in [2, 0, 0, 0, 0, 10] as [UInt8] })
    for bad in ["", "02:00:00:00:00", "02:00:00:00:00:0a:0b", "02:00:00:00:00:zz", "2:0:0:0:0:a", ":::::"] { XCTAssertNil(MagicPacket.bytes(for: bad), bad) }
    XCTAssertEqual(MagicPacket.send(to: [home.mac], on: [], port: 9), .offline)
    XCTAssertEqual(MagicPacket.send(to: ["nonsense"], on: [home], port: 9), .offline)
  }

  func testOnlySoundCardsAreRead() {
    XCTAssertTrue(card().isSound)
    XCTAssertTrue(card(user: "", keys: []).isSound)
    for user in ["-oProxyCommand=x", "a b", "a\nb", "ä"] { XCTAssertFalse(card(user: user).isSound, user) }
    for bad in ["ssh-ed25519 AAAA\n* ssh-rsa BBBB", "@cert-authority * ssh-rsa AAAA", "ssh-ed25519", "ssh-dss AAAA", key + " comment"] { XCTAssertFalse(card(keys: [bad]).isSound, bad) }
    XCTAssertFalse(card(nets: Array(repeating: home, count: 9)).isSound)
  }

  func testWhetherAMacWakesForTheNetwork() {
    XCTAssertTrue(WakeSetting.isOn(in: "Battery Power:\n womp                 0\nAC Power:\n powernap 1\n womp                 1\n"))
    XCTAssertFalse(WakeSetting.isOn(in: "Battery Power:\n womp                 1\nAC Power:\n womp                 0\n"))
    XCTAssertTrue(WakeSetting.isOn(in: "AC Power:\n womp 1"))
    XCTAssertFalse(WakeSetting.isOn(in: ""))
  }

  func testItIsOnlyLookedForNearby() {
    let seen = "? (192.168.1.77) at 2:0:0:0:0:a on en0 ifscope [ethernet]\n? (192.168.1.78) at 2:0:0:0:0:b on en0 ifscope [ethernet]\n? (10.9.9.9) at 2:0:0:0:0:a on en7 [ethernet]\n? (192.168.1.79) at (incomplete) on en0"
    XCTAssertEqual(DiskUnlock.addresses(of: card(), on: [home], neighbors: seen), ["192.168.1.77", "192.168.1.20"])
    XCTAssertEqual(DiskUnlock.addresses(of: card(nets: [Network(mac: home.mac, ip: "8.8.8.8", bits: 24)]), on: [home], neighbors: ""), [])
  }

  private func talk(_ parts: String...) -> [DiskUnlock.Talk.Step] {
    var talk = DiskUnlock.Talk()
    return parts.map { talk.heard(Data($0.utf8)) }
  }

  func testThePasswordOnlyGoesToALockedMac() {
    let locked = "This system is locked. To unlock it, use a local\r\naccount name and password.\r\n", ask = "(sam@192.168.1.20) Password: "
    XCTAssertEqual(talk(locked, ask), [.wait, .answer])
    XCTAssertEqual(talk(ask), [.end(.open)])
    XCTAssertEqual(talk(locked, ask, "\r\nSystem successfully unlocked.\r\n"), [.wait, .answer, .end(.unlocked)])
    XCTAssertEqual(talk(locked + ask, "\r\n(sam@192.168.1.20) Password: "), [.answer, .end(.refused)], "it is never given twice")
    XCTAssertEqual(talk(locked + ask, "\r\nsam@192.168.1.20: Permission denied (publickey,password)."), [.answer, .end(.refused)])
    XCTAssertEqual(talk(locked + ask, "\r\nsam is temporarily unavailable\r\n"), [.answer, .end(.later)])
  }

  func testWhyALineEnded() {
    func end(_ text: String) -> DiskUnlock.Outcome { var talk = DiskUnlock.Talk(); _ = talk.heard(Data(text.utf8)); return talk.ended() }
    XCTAssertEqual(end("ssh: connect to host 192.168.1.20 port 22: Connection refused"), .absent)
    XCTAssertEqual(end("@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @\r\nHost key verification failed.\r\n"), .stranger)
    XCTAssertEqual(end("No ED25519 host key is known for mac and you have requested strict checking."), .stranger)
    XCTAssertEqual(end("This system is locked.\r\nPassword: "), .unsure)
  }

  func testPasswordsThatAKeyboardCouldNotType() {
    for good in ["open sesame", "Grüße 👋", "~.;$(x)"] { XCTAssertTrue(DiskUnlock.isTypable(good), good) }
    for bad in ["", "a\nb", "a\u{3}", "\u{4}", "a\u{7f}", String(repeating: "x", count: 256)] { XCTAssertFalse(DiskUnlock.isTypable(bad), bad.debugDescription) }
  }

  /// A stand-in for `ssh` that behaves like it on its terminal, and writes down how it was started.
  func testThePasswordIsNowhereToBeSeen() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "skiff-test-\(UUID().uuidString)"), log = folder.appending(path: "log")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let program = folder.appending(path: "ssh")
    try """
      #!/bin/sh
      { echo "$@"; env; } > '\(log.path)'
      stty -echo < /dev/tty
      printf 'This system is locked.\\r\\n(sam@mac) Password: ' > /dev/tty
      read -r password < /dev/tty
      [ "$password" = 'open sesame' ] && echo 'System successfully unlocked.' > /dev/tty || echo 'Permission denied' > /dev/tty
      """.write(to: program, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
    var place = Neighborhood()
    (place.networks, place.ssh) = ({ [self.home] }, program.path)
    XCTAssertEqual(DiskUnlock.unlock(card(), password: "open sesame", from: place), .unlocked)
    let started = try String(contentsOf: log, encoding: .utf8)
    XCTAssertTrue(started.contains("StrictHostKeyChecking=yes") && started.contains("-l sam") && started.contains("-- 192.168.1.20 true"), started)
    XCTAssertFalse(started.contains("sesame"))
    XCTAssertEqual(DiskUnlock.unlock(card(), password: "wrong", from: place), .refused)
    XCTAssertEqual(DiskUnlock.unlock(card(), password: "a\nb", from: place), .password)
    XCTAssertEqual(DiskUnlock.unlock(card(keys: []), password: "x", from: place), .absent)
    place.networks = { [] }
    XCTAssertEqual(DiskUnlock.unlock(card(), password: "x", from: place), .absent)
  }

  func testAMacNoticesThatItSlept() {
    var asleep = 5.0, wakes = 0
    let woke = expectation(description: "woke"), watch = SleepWatch(asleep: { asleep }, every: 1) { wakes += 1; woke.fulfill() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { asleep = 100 }
    wait(for: [woke], timeout: 5)
    RunLoop.main.run(until: Date() + 2.5)
    XCTAssertEqual(wakes, 1)
    withExtendedLifetime(watch) {}
  }
}
