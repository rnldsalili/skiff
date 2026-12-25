import Foundation

/// What another Mac needs to wake this one or to unlock its disk. Only the device it was made for can use it.
struct RescueCard: Codable, Equatable {
  let id: String, to: String, nets: [Network]
  /// False if “Wake for network access” is off.
  let wakes: Bool
  /// Empty unless macOS would let this user unlock the disk over the network after a restart. The keys prove then that it is this Mac.
  let user: String, keys: [String]

  static func text(_ group: String, _ card: String) -> String { "skiff2|rescue|\(group)|\(card)" }

  /// It ends up in a command and in a file that a program reads.
  var isSound: Bool {
    nets.count <= 8 && keys.count <= 4 && user.count <= 255 && (user.isEmpty || user.wholeMatch(of: #/[A-Za-z0-9_.][A-Za-z0-9_.\-]*/#) != nil)
      && keys.allSatisfy { $0.count < 2000 && $0.wholeMatch(of: #/(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256) [A-Za-z0-9+/=]+/#) != nil }
  }
}

/// Tests put stand-ins here.
public struct Neighborhood {
  public var networks: () -> [Network] = Network.all
  public var wakes: () -> Bool = { WakeSetting.isOn(in: output(of: "/usr/bin/pmset", ["-g", "custom"]) ?? "") }
  public var login: () -> (user: String, keys: [String])? = DiskUnlock.login
  public var ssh = "/usr/bin/ssh", sshPort = 22, wakePort: UInt16 = 9
  public init() {}
}

enum WakeSetting {
  /// Laptops have one setting for each source of power, and only the one for mains power can work.
  static func isOn(in settings: String) -> Bool {
    let mains = settings.components(separatedBy: "AC Power:").last ?? ""
    return mains.split(separator: "\n").contains { $0.split(separator: " ") == ["womp", "1"] }
  }
}

/// Nil if it failed.
func output(of program: String, _ arguments: [String]) -> String? {
  let process = Process(), pipe = Foundation.Pipe()
  (process.executableURL, process.arguments, process.standardOutput, process.standardError) = (URL(filePath: program), arguments, pipe, FileHandle.nullDevice)
  guard (try? process.run()) != nil else { return nil }
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
}

/// Wakes or unlocks another Mac of this account for a device that both trust. Use it on the main thread.
final class Rescue {
  private let fleet: Fleet, place: Neighborhood
  private let queue = DispatchQueue(label: "app.skiff.rescue", qos: .userInitiated)
  private var isBusy = false

  init(fleet: Fleet, place: Neighborhood) { (self.fleet, self.place) = (fleet, place) }

  func card(for device: String, then: @escaping (_ card: String, _ signature: String) -> Void) {
    let id = fleet.id
    queue.async { [place, weak fleet] in
      let nets = Array(place.networks().prefix(8)), wakes = place.wakes(), login = place.login()
      func card(_ user: String, _ keys: [String]) -> RescueCard { RescueCard(id: id, to: device, nets: nets, wakes: wakes, user: user, keys: keys) }
      let whole = card(login?.user ?? "", login?.keys ?? [])
      guard let data = try? JSONEncoder().encode(whole.isSound ? whole : card("", [])) else { return }
      let text = String(decoding: data, as: UTF8.self)
      DispatchQueue.main.async { if let signature = fleet?.seal(text) { then(text, signature) } }
    }
  }

  /// Nil unless a Mac that this one trusts wrote it for exactly this device.
  func open(_ text: String?, _ signature: String?, for device: String) -> RescueCard? {
    guard let text, let signature, let card = try? JSONDecoder().decode(RescueCard.self, from: Data(text.utf8)), card.isSound, card.to == device, card.id != fleet.id,
      fleet.isSealed(text, signature, by: card.id) else { return nil }
    return card
  }

  /// Answers with one word that the other device puts into a sentence.
  func serve(_ m: Message, for device: String, answer: @escaping (Message) -> Void) {
    func reply(_ word: String) { answer(Message(t: "errand", s: word, on: word == "sent" || word == "unlocked")) }
    guard let card = open(m.s, m.b, for: device) else { return reply("untrusted") }
    guard !isBusy else { return reply("busy") }
    isBusy = true
    let password = m.t == "unlock" ? m.m?.first ?? "" : nil
    queue.async { [weak self, place] in
      let word: String
      if let password { word = DiskUnlock.unlock(card, password: password, from: place).rawValue }
      else {
        switch MagicPacket.send(to: card.nets.map(\.mac), on: place.networks(), port: place.wakePort) {
        case .sent: word = "sent"
        case .offline: word = "offline"
        case .blocked: word = "blocked"
        }
      }
      DispatchQueue.main.async {
        self?.isBusy = false
        reply(word)
      }
    }
  }
}
