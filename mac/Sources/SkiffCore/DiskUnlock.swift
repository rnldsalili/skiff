import Foundation

/// After a restart, a Mac with FileVault waits for a password before macOS starts. Since macOS 26 it also takes one over SSH, see `man apple_ssh_and_filevault`.
enum DiskUnlock {
  enum Outcome: String { case unlocked, unsure, refused, later, open, absent, stranger, password }

  /// Reads what the other Mac says and decides when the password may go out.
  struct Talk {
    enum Step: Equatable { case wait, answer, end(Outcome) }
    private var text = "", hasAnswered = false

    mutating func heard(_ data: Data) -> Step {
      text = String((text + String(decoding: data, as: UTF8.self).lowercased()).suffix(8192))
      let isAsked = text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("password:")
      if hasAnswered {
        if text.contains("successfully unlocked") { return .end(.unlocked) }
        if text.contains("temporarily unavailable") { return .end(.later) }
        return isAsked || text.contains("permission denied") ? .end(.refused) : .wait
      }
      guard isAsked else { return .wait }
      guard text.contains("system is locked") else { return .end(.open) } // macOS is running, so the password has no business there
      (text, hasAnswered) = ("", true)
      return .answer
    }

    /// The Mac may cut the line to start macOS before it says that it worked.
    func ended() -> Outcome {
      if hasAnswered { return .unsure }
      if text.contains("host key verification failed") || text.contains("host key is known") { return .stranger }
      return text.contains("permission denied") ? .open : .absent
    }
  }

  static func login() -> (user: String, keys: [String])? {
    var isAppleSilicon: Int32 = 0, size = MemoryLayout<Int32>.size
    sysctlbyname("hw.optional.arm64", &isAppleSilicon, &size, nil, 0)
    guard isAppleSilicon == 1, ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0)),
      output(of: "/usr/bin/fdesetup", ["isactive"]) != nil,
      output(of: "/bin/launchctl", ["print-disabled", "system"])?.contains(#""com.openssh.sshd" => enabled"#) == true else { return nil }
    let keys = keys(in: URL(filePath: "/etc/ssh")), start = URL(filePath: "/System/Volumes/Preboot")
    let copies = (try? FileManager.default.contentsOfDirectory(at: start, includingPropertiesForKeys: nil)) ?? []
    // The locked Mac can't read its usual keys. It has a copy of them, but only once Remote Login was used.
    guard !keys.isEmpty, copies.contains(where: { Self.keys(in: $0.appending(path: "var/db/sshd")) == keys }) else { return nil }
    return (NSUserName(), keys)
  }

  private static func keys(in folder: URL) -> [String] {
    ["ed25519", "ecdsa", "rsa"].compactMap { kind in
      (try? String(contentsOf: folder.appending(path: "ssh_host_\(kind)_key.pub"), encoding: .utf8))?.split(separator: " ").prefix(2).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  /// macOS reads it as a typed line, where these would do something else.
  static func isTypable(_ password: String) -> Bool { (1...255).contains(password.utf8.count) && password.utf8.allSatisfy { $0 >= 32 && $0 != 127 } }

  /// Blocks for up to two minutes.
  static func unlock(_ card: RescueCard, password: String, from place: Neighborhood) -> Outcome {
    guard isTypable(password) else { return .password }
    guard !card.user.isEmpty, !card.keys.isEmpty else { return .absent }
    let folder = FileManager.default.temporaryDirectory.appending(path: "skiff-\(UUID().uuidString)"), known = folder.appending(path: "known")
    defer { try? FileManager.default.removeItem(at: folder) }
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try Data(card.keys.map { "mac \($0)\n" }.joined().utf8).write(to: known)
    } catch { return .absent }
    var worst = Outcome.absent
    for address in addresses(of: card, on: place.networks(), neighbors: output(of: "/usr/sbin/arp", ["-an"]) ?? "") {
      let outcome = ask(place.ssh, arguments(user: card.user, address: address, port: place.sshPort, known: known.path), password)
      if outcome != .absent, outcome != .stranger { return outcome }
      if outcome == .stranger { worst = outcome }
    }
    return worst
  }

  /// Where the Mac was last, and where this Mac has seen its adapter since. Only on networks that this Mac is on itself.
  static func addresses(of card: RescueCard, on networks: [Network], neighbors: String) -> [String] {
    func adapter(_ text: some StringProtocol) -> [UInt8?] { text.split(separator: ":").map { UInt8($0, radix: 16) } } // arp leaves out zeros
    let own = card.nets.map { adapter($0.mac) }
    let seen = neighbors.matches(of: #/\(([0-9.]+)\) at ([0-9a-f:]+) /#).filter { own.contains(adapter($0.output.2)) }.map { String($0.output.1) }
    var all: [String] = []
    for address in seen + card.nets.map(\.ip) where !all.contains(address) && networks.contains(where: { $0.contains(address) }) { all.append(address) }
    return Array(all.prefix(4))
  }

  /// Nothing from this user's own SSH settings counts, no key of theirs is offered, and a Mac with other keys than expected never gets to ask.
  static func arguments(user: String, address: String, port: Int, known: String) -> [String] {
    let options = [
      "StrictHostKeyChecking=yes", "UserKnownHostsFile=\(known)", "GlobalKnownHostsFile=/dev/null", "HostKeyAlias=mac", "UpdateHostKeys=no", "VerifyHostKeyDNS=no",
      "PreferredAuthentications=keyboard-interactive,password", "NumberOfPasswordPrompts=1", "PubkeyAuthentication=no", "GSSAPIAuthentication=no", "HostbasedAuthentication=no",
      "IdentityAgent=none", "ForwardAgent=no", "ClearAllForwardings=yes", "PermitLocalCommand=no", "ControlPath=none", "ConnectTimeout=6", "ServerAliveInterval=5",
      "ServerAliveCountMax=3", "LogLevel=INFO",
    ]
    return ["-F", "/dev/null", "-T", "-e", "none", "-p", String(port), "-l", user] + options.flatMap { ["-o", $0] } + ["--", address, "true"]
  }

  /// SSH asks for the password on a terminal. This way it never appears in the list of programs, in a file or in their environment.
  static func ask(_ program: String, _ arguments: [String], _ password: String, patience: Double = 45) -> Outcome {
    var master: Int32 = -1
    // Everything is allocated before the fork: the child may only make async-signal-safe calls.
    func copies(_ texts: [String]) -> [UnsafeMutablePointer<CChar>?] { texts.map { strdup($0) } + [nil] }
    let path = strdup(program), list = copies([program] + arguments), variables = copies(["LANG=C", "PATH=/usr/bin:/bin", "HOME=/var/empty"])
    Terminal.launching.lock()
    let child = forkpty(&master, nil, nil, nil)
    if child == 0 {
      execve(path, list, variables)
      _exit(127)
    }
    if child > 0 { _ = fcntl(master, F_SETFD, FD_CLOEXEC) }
    Terminal.launching.unlock()
    (list + variables + [path]).forEach { free($0) }
    guard child > 0 else { return .absent }
    defer {
      close(master)
      kill(child, SIGKILL)
      waitpid(child, nil, 0)
    }
    var talk = Talk(), buffer = [UInt8](repeating: 0, count: 4096), until = nowMs() + patience * 1000
    while nowMs() < until {
      var waiting = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
      guard poll(&waiting, 1, 500) > 0 else { continue }
      let count = read(master, &buffer, buffer.count)
      guard count > 0 else { return talk.ended() }
      switch talk.heard(Data(buffer[0..<count])) {
      case .wait: continue
      case .end(let outcome): return outcome
      case .answer:
        let line = Array(password.utf8) + [10]
        guard write(master, line, line.count) == line.count else { return .unsure }
        until = nowMs() + patience * 1000
      }
    }
    return talk.ended()
  }
}
