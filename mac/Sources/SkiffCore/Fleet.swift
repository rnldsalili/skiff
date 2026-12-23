import CryptoKit
import Foundation
import Observation
import WebRTC

/// What the two devices tell each other through Cloudflare while connecting. Signed, so nobody in between can swap in their own keys.
struct Signal: Codable {
  var k: String, s: String
  var v: Int?, take: Bool?, sdp: String?, mid: String?, line: Int32?, why: String?
}

/// This Mac's place in the group of its owner's devices, and its line to the Worker. Use it on the main thread.
@Observable public final class Fleet {
  /// Signals and messages of this version and up are understood.
  static let version = 2

  public struct Device: Decodable, Identifiable, Equatable {
    public let id: String, key: String, name: String, kind: String
    let v: Int
    public let online: Bool, host: Bool, busy: String, seen: Double
    /// Something can connect to it now.
    public var isReady: Bool { online && host }
  }

  /// Another device that signed in and waits for a yes.
  public struct Request: Decodable, Identifiable, Equatable {
    public let id: String, name: String
    let invite: String, proof: String
  }

  private struct News: Decodable {
    let k: String
    var pending: Bool?, me: String?, by: String?, devices: [Device]?, adds: [Vouch]?, requests: [Request]?
    var from: String?, body: String?, sig: String?, ice: [Server]?, limited: Bool?, to: String?, code: String?
    struct Server: Decodable { let urls: [String], username: String?, credential: String? }
    enum CodingKeys: String, CodingKey { case k, pending, me = "self", by, devices, adds, requests, from, body, sig, ice, limited, to, code }
    var servers: [RTCIceServer]? { ice?.map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) } }
  }

  private struct Frame: Encodable {
    var k: String
    var on: Bool?, by: String?, invite: String?, id: String?, adds: [[String: String]]?, name: String?, to: String?, body: String?, sig: String?, call: Bool?
  }

  private struct Membership: Codable {
    let url: String, group: String, token: String, key: DeviceKey, name: String
    var trust: Trust
  }

  public enum Need { case control, window, pairing }

  public private(set) var isMember = false
  /// Another device still has to let this one in.
  public private(set) var isPending = false
  public private(set) var isOnline = false
  public private(set) var name = ""
  public private(set) var devices: [Device] = [] // the others
  public private(set) var requests: [Request] = []
  private var trusted: Set<String> = []
  /// Who let this Mac in after a sign-in, until the user has compared the codes. No device is trusted before that.
  public private(set) var approver: Device?
  /// The name of a device that signed in and was let in here. Its user now compares this Mac's code.
  public var approved: String?
  /// Why this Mac is not in a group, or cannot reach it.
  public var note: String?
  /// The code to compare while a sign-in in the browser is going on.
  public private(set) var signingIn: String?

  /// This Mac left the group, or was removed from it.
  @ObservationIgnored public var onGone: () -> Void = {}
  /// A device joined with one of our codes.
  @ObservationIgnored public var onJoined: (String) -> Void = { _ in }
  @ObservationIgnored var onChange: [ObjectIdentifier: () -> Void] = [:]
  @ObservationIgnored var toHost: (_ from: Device, Signal, [RTCIceServer]?) -> Void = { _, _, _ in }
  @ObservationIgnored var toLink: (_ from: String, Signal) -> Void = { _, _ in }
  @ObservationIgnored var onIce: ([RTCIceServer], _ isLimited: Bool) -> Void = { _, _ in }
  @ObservationIgnored var onAbsent: (String) -> Void = { _ in }

  @ObservationIgnored private let folder: URL
  @ObservationIgnored private var membership: Membership? { didSet { isMember = membership != nil } }
  @ObservationIgnored private var latest: News?
  @ObservationIgnored private var meeting: Meeting?
  @ObservationIgnored private var needs: Set<Need> = []
  @ObservationIgnored private var hasState = false
  @ObservationIgnored private var invite: PairingCode?
  @ObservationIgnored private var joining: Set<String> = []
  @ObservationIgnored private var links: [CheckedContinuation<String?, Never>] = []
  @ObservationIgnored private var signIn: Task<Void, Never>?
  @ObservationIgnored private var creating: Task<Void, Error>?

  public init(folder: URL = .applicationSupportDirectory.appending(path: "Skiff")) {
    self.folder = folder
    guard let data = try? Data(contentsOf: file) else { return }
    if let saved = try? JSONDecoder().decode(Membership.self, from: data) { (membership, isMember, name) = (saved, true, saved.name); keep(saved.trust) }
    else { NSLog("Skiff: device.json is damaged"); note = "Skiff no longer knows this Mac’s other devices. Pair this Mac again." }
  }

  private var file: URL { folder.appending(path: "device.json") }
  public var id: String { membership?.key.id ?? "" }
  public var url: String { membership?.url ?? "" }
  public func device(_ id: String) -> Device? { devices.first { $0.id == id } }
  public func isTrusted(_ id: String) -> Bool { trusted.contains(id) }
  public static func check(_ id: String) -> String { stride(from: 0, to: 20, by: 4).map { id.uppercased().dropFirst($0).prefix(4) }.joined(separator: "\u{A0}") }
  public var check: String { Self.check(id) }

  private func save() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let fresh = folder.appending(path: "device.json.new")
    try? FileManager.default.removeItem(at: fresh)
    guard FileManager.default.createFile(atPath: fresh.path, contents: try JSONEncoder().encode(membership), attributes: [.posixPermissions: 0o600]),
      Darwin.rename(fresh.path, file.path) == 0 else { throw Problem("Skiff couldn’t save its settings. Check that this Mac has free space, then try again.") }
  }

  private func keep(_ trust: Trust) {
    trusted = Set(trust.trusted.keys.filter { trust.key(of: $0) != nil })
    guard membership?.trust != trust else { return }
    membership?.trust = trust
    do { try save() } catch { note = error.plain("Skiff couldn’t save its settings. Check that this Mac has free space.") }
  }

  // MARK: being in a group

  /// What setup.sh leaves on the Mac it ran on: where the Worker is, and the secret that lets us create a group there.
  public struct Server: Decodable {
    public let url: String, setup: String?
    public init(url: String, setup: String?) { (self.url, self.setup) = (url, setup) }

    public static func find(in folder: URL = .applicationSupportDirectory.appending(path: "Skiff")) -> Server? {
      if let data = try? Data(contentsOf: folder.appending(path: "config.json")), let made = try? JSONDecoder().decode(Server.self, from: data), made.setup != nil { return made }
      return published
    }

    /// Whether this Mac can start an account there. If nobody answers, trying it tells the user why it fails.
    public func takesAccounts() async -> Bool {
      struct Info: Decodable { let open: Bool }
      if setup != nil { return true }
      guard let data = try? await Fleet.ask("GET", url, "/v2/info"), let info = try? JSONDecoder().decode(Info.self, from: data) else { return true }
      return info.open
    }

    /// Only published builds know a Worker of their own.
    public static let published = (Bundle.main.infoDictionary?["SkiffServer"] as? String).map { Server(url: $0, setup: nil) }
  }

  private struct Applicant: Codable { let id: String, key: String, name: String, kind: String, token: String; var invite: String?, proof: String? }

  private func fresh(url: String, group: String, trust: Trust) -> Membership {
    let name = (Host.current().localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)
    return Membership(url: url, group: group, token: base64url(randomBytes(32)), key: DeviceKey(), name: name.isEmpty ? "Mac" : String(name), trust: trust)
  }

  private func applicant(_ new: Membership) -> Applicant {
    Applicant(id: new.key.id, key: new.key.key, name: new.name, kind: "mac", token: hex(SHA256.hash(data: Data(new.token.utf8))))
  }

  @MainActor public func create(on server: Server) async throws {
    guard membership == nil else { return }
    let task = creating ?? Task { @MainActor in
      defer { creating = nil }
      let new = fresh(url: server.url, group: hex(randomBytes(16)), trust: Trust()), path = "/v2/groups/\(new.group)"
      _ = try await Self.ask("POST", new.url, path, token: server.setup, body: applicant(new))
      do { try begin(new) } catch { _ = try? await Self.ask("DELETE", new.url, path, token: new.token); throw error }
    }
    creating = task
    try await task.value
  }

  @MainActor public func join(_ code: PairingCode) async throws {
    guard code.inviter != id else { throw Problem("That is this Mac’s own code. Paste it on the other Mac instead.") }
    if let membership {
      throw Problem(membership.group == code.group ? "This Mac and the other one are already paired." : "This Mac is already paired with other devices. To pair it with new ones, choose Remove This Mac under My devices first.")
    }
    let new = fresh(url: code.url, group: code.group, trust: Trust(inviter: code.inviter))
    var body = applicant(new)
    (body.invite, body.proof) = (code.invite, code.proof(for: body.id))
    _ = try await Self.ask("POST", new.url, "/v2/groups/\(new.group)/requests", body: body)
    try begin(new, isPending: true)
  }

  /// Returns the page to open. Once the user has signed in there, one of their devices still has to approve this one.
  @MainActor public func startSignIn(on server: Server) throws -> URL {
    let new = fresh(url: server.url, group: "", trust: Trust(isUnconfirmed: true))
    signingIn = Self.check(new.key.id)
    note = nil
    signIn?.cancel()
    signIn = Task { @MainActor [weak self] in
      struct Found: Decodable { let group: String }
      for _ in 0..<300 {
        try? await Task.sleep(for: .seconds(2))
        guard let self, !Task.isCancelled else { return }
        guard let data = try? await Self.ask("GET", new.url, "/v2/joins/\(new.key.id)", token: new.token), let found = try? JSONDecoder().decode(Found.self, from: data), isId(found.group) else { continue }
        guard !Task.isCancelled else { return }
        signingIn = nil
        do { try begin(Membership(url: new.url, group: found.group, token: new.token, key: new.key, name: new.name, trust: new.trust), isPending: true) }
        catch { note = error.plain("This Mac couldn’t be added. Try again.") }
        return
      }
      self?.cancelSignIn()
      self?.note = "Nobody signed in, so Skiff stopped waiting. Try again."
    }
    return try Self.page(server.url, "join=\(base64url(JSONEncoder().encode(applicant(new))))")
  }

  public func cancelSignIn() { signIn?.cancel(); signIn = nil; signingIn = nil }

  private func begin(_ new: Membership, isPending: Bool = false) throws {
    guard membership == nil else { throw Problem("This Mac was paired with other devices in the meantime.") }
    cancelSignIn()
    membership = new
    do { try save() } catch { membership = nil; throw error }
    (self.isPending, name, note) = (isPending, new.name, nil)
    reconsider()
  }

  /// The user compared the codes, and this device did let us in.
  public func confirm(_ approver: Device) {
    guard var trust = membership?.trust, let latest else { return }
    trust.confirm(approver.id)
    keep(trust)
    learned(latest)
  }

  public func leave(because reason: String? = nil) {
    if isPending == false { send(Frame(k: "remove", id: id)) }
    // Gives the message a moment to get out before the line closes.
    let line = meeting
    meeting = nil
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { line?.stop() }
    forget(reason)
  }

  @MainActor public func deleteAccount() async throws {
    guard let membership else { return }
    _ = try await Self.ask("DELETE", membership.url, "/v2/groups/\(membership.group)", token: membership.token)
    forget("Your account was deleted.")
  }

  private static let removed = "This Mac was removed from your devices. To use it with them again, pair it again."

  private func forget(_ reason: String?) {
    guard membership != nil else { return }
    membership = nil
    try? FileManager.default.removeItem(at: file)
    (isPending, isOnline, hasState, devices, requests, trusted, invite, joining) = (false, false, false, [], [], [], nil, [])
    (approver, approved, latest) = (nil, nil, nil)
    note = reason
    links.forEach { $0.resume(returning: nil) }; links = []
    reconsider()
    onChange.values.forEach { $0() }
    onGone()
  }

  /// The same server for a browser: `ws` becomes `http`, `wss` becomes `https`.
  static func web(_ url: String) -> String { "http" + url.dropFirst(2) }

  private static let unreachable = "Skiff can’t reach its service. Check your internet connection, then try again."

  private static func ask(_ method: String, _ url: String, _ path: String, token: String? = nil, body: Encodable? = nil) async throws -> Data {
    guard let base = URL(string: web(url) + path) else { throw Problem("Something is wrong with this copy of Skiff. Install it again.") }
    var request = URLRequest(url: base, timeoutInterval: 20)
    request.httpMethod = method
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body { request.httpBody = try JSONEncoder().encode(body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    let data: Data, response: URLResponse
    do { (data, response) = try await URLSession.shared.data(for: request) } catch { throw Problem(error.plain(unreachable)) }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
      struct Failure: Decodable { let error: String }
      throw Problem((try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "Skiff’s service has a problem right now. Try again in a few minutes.")
    }
    return data
  }

  private static func page(_ url: String, _ fragment: String) throws -> URL {
    guard let page = URL(string: web(url) + "/account#" + fragment) else { throw Problem("Something is wrong with this copy of Skiff. Install it again.") }
    return page
  }

  // MARK: the line to the Worker

  /// The line is only open while something needs it.
  public func need(_ need: Need, _ isNeeded: Bool) {
    if isNeeded { needs.insert(need) } else { needs.remove(need) }
    if need == .control { send(Frame(k: "host", on: isNeeded)) }
    reconsider()
  }

  /// Says that nobody but `id` can connect without taking over.
  @ObservationIgnored var busy = "" { didSet { if busy != oldValue { send(Frame(k: "busy", by: busy)) } } }

  private func reconsider() {
    guard let membership, !needs.isEmpty else {
      meeting?.stop(); meeting = nil
      (isOnline, hasState) = (false, false)
      return
    }
    guard meeting == nil else { return }
    let new = Meeting { [weak self] in
      let isHost = DispatchQueue.main.sync { self?.needs.contains(.control) == true }
      var request = URLRequest(url: URL(string: "\(membership.url)/v2/groups/\(membership.group)/socket?v=\(Self.version)&host=\(isHost ? 1 : 0)")!, timeoutInterval: 15)
      request.setValue("Bearer \(membership.token)", forHTTPHeaderField: "Authorization")
      return request
    } onText: { text in
      DispatchQueue.main.async { [weak self] in self?.received(text) }
    } onOnline: { online in
      DispatchQueue.main.async { [weak self] in self?.went(online) }
    } onRefused: { refusal in
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        switch refusal {
        case .tooOld: note = "This version of Skiff is too old. Update Skiff to connect again."
        case .removed: meeting = nil; forget(isPending ? "This Mac wasn’t added, because your other device declined it." : Self.removed)
        }
      }
    }
    meeting = new
    new.start()
  }

  /// Meets the Worker again from the start, for example because the old line may be dead.
  func reconnect() { hasState = false; meeting?.reconnectNow() }
  /// After the Mac slept.
  public func woke() { if meeting != nil { reconnect() } }

  private func went(_ online: Bool) {
    guard meeting != nil, isOnline != online else { return }
    isOnline = online
    if !online { hasState = false }
    onChange.values.forEach { $0() }
  }

  /// Whether what we know about the other devices is current.
  var isCurrent: Bool { isOnline && hasState && !isPending && approver == nil }

  private func send(_ frame: Frame) {
    guard let data = try? JSONEncoder().encode(frame) else { return }
    meeting?.send(String(decoding: data, as: UTF8.self))
  }

  func signal(_ signal: Signal, to id: String, isCall: Bool = false) {
    guard let membership, let data = try? JSONEncoder().encode(signal) else { return }
    let body = String(decoding: data, as: UTF8.self)
    do {
      let signature = try membership.key.sign("skiff2|signal|\(membership.group)|\(self.id)|\(id)|\(body)")
      send(Frame(k: "to", to: id, body: body, sig: signature, call: isCall ? true : nil))
    } catch { NSLog("Skiff: could not sign: \(error)") }
  }

  private func received(_ text: String) {
    guard let membership, meeting != nil else { return }
    let news: News
    do { news = try JSONDecoder().decode(News.self, from: Data(text.utf8)) } catch { return NSLog("Skiff: unreadable news: \(error)") }
    went(true)
    switch news.k {
    case "state":
      if news.pending == true { isPending = true } else { learned(news) }
    case "from":
      guard let from = news.from, let body = news.body, let sender = device(from), let key = membership.trust.key(of: from),
        DeviceKey.isSigned("skiff2|signal|\(membership.group)|\(from)|\(membership.key.id)|\(body)", news.sig ?? "", by: key),
        let signal = try? JSONDecoder().decode(Signal.self, from: Data(body.utf8)) else { return }
      toHost(sender, signal, news.servers)
      toLink(from, signal)
    case "ice": onIce(news.servers ?? [], news.limited == true)
    case "gone": if let to = news.to { onAbsent(to) }
    case "link": if !links.isEmpty { links.removeFirst().resume(returning: news.code) }
    default: break
    }
  }

  private func learned(_ news: News) {
    guard let membership, let all = news.devices else { return }
    let me = membership.key.id
    guard all.contains(where: { $0.id == me }) else { return forget(Self.removed) }
    latest = news
    var trust = membership.trust
    trust.update(listed: Dictionary(all.map { ($0.id, $0.key) }) { first, _ in first }, adds: news.adds ?? [], me: (me, membership.key.key), group: membership.group)
    keep(trust)
    // The Worker may have missed that we removed one.
    for device in all where trust.dropped.contains(device.id) { send(Frame(k: "remove", id: device.id)) }
    devices = all.filter { $0.id != me && !trust.dropped.contains($0.id) }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    approver = trust.isUnconfirmed ? devices.first { $0.id == news.by } : nil
    if trust.isUnconfirmed, approver == nil { return leave(because: "The device that approved this Mac was removed. Sign in again.") }
    if let mine = all.first(where: { $0.id == me }) { name = mine.name }
    let isFirst = !hasState
    (isPending, hasState) = (false, true)
    if isFirst, !busy.isEmpty { send(Frame(k: "busy", by: busy)) }
    answer(trust.isUnconfirmed ? [] : news.requests ?? [])
    for id in joining where trusted.contains(id) { joining.remove(id); onJoined(device(id)?.name ?? "The device") }
    onChange.values.forEach { $0() }
  }

  // MARK: letting others in

  /// A new code. It replaces the last one, and works until it is used, closed or ten minutes old.
  public func openInvite() -> PairingCode? {
    guard let membership, !isPending, approver == nil else { return nil }
    let new = PairingCode(url: membership.url, group: membership.group, inviter: membership.key.id)
    invite = new
    send(Frame(k: "invite", invite: new.invite))
    return new
  }

  public func closeInvite() { invite = nil; send(Frame(k: "invite", invite: "")) }

  private func answer(_ all: [Request]) {
    requests = all.filter { $0.invite.isEmpty && $0.proof.isEmpty }
    for request in all where !request.invite.isEmpty && !joining.contains(request.id) {
      guard let invite, request.invite == invite.invite else { continue }
      if request.proof == invite.proof(for: request.id) { self.invite = nil; joining.insert(request.id); approve(request.id) } else { decline(request.id) }
    }
  }

  public func approve(_ request: Request) { approve(request.id); approved = request.name }

  /// Vouches for the new device, and for every other one, so that it learns whom to trust.
  public func approve(_ id: String) {
    guard let membership else { return }
    do {
      let adds = try Set(membership.trust.trusted.keys).union([id]).sorted().map { ["id": $0, "sig": try membership.key.sign(Vouch.text(membership.group, $0))] }
      send(Frame(k: "approve", id: id, adds: adds))
    } catch { note = error.plain("The device couldn’t be approved. Try again.") }
  }

  public func decline(_ id: String) { send(Frame(k: "decline", id: id)) }
  /// Takes effect here at once, even while the Worker can't be reached.
  public func remove(_ id: String) {
    guard var trust = membership?.trust else { return }
    trust.drop(id)
    keep(trust)
    devices.removeAll { $0.id == id }
    onChange.values.forEach { $0() }
    send(Frame(k: "remove", id: id))
  }
  public func rename(_ id: String, to name: String) {
    let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
    if !name.isEmpty { send(Frame(k: "rename", id: id, name: name)) }
  }

  /// The page where the user manages the account and adds a passkey, already signed in.
  @MainActor public func accountPage() async throws -> URL {
    guard isCurrent else { throw Problem(Self.unreachable) }
    let code = await withCheckedContinuation { (waiting: CheckedContinuation<String?, Never>) in
      links.append(waiting)
      send(Frame(k: "link"))
      DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
        guard let self, !links.isEmpty else { return }
        links.removeFirst().resume(returning: nil)
      }
    }
    guard let code else { throw Problem(Self.unreachable) }
    return try Self.page(url, "link=\(code)")
  }
}
