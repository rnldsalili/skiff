import Foundation
import SkiffCore

/// `Bench devices <url> <setup secret> <folder>`: pairs, signs in and removes four devices that all live in this process.
@MainActor func runDevices(url: String, setup: String, folder: URL) async -> Never {
  var failures = 0
  func check(_ name: String, within seconds: Double = 10, _ isDone: () -> Bool) async {
    let began = Date()
    while !isDone(), -began.timeIntervalSinceNow < seconds { try? await Task.sleep(for: .milliseconds(20)) }
    let isGood = isDone()
    if !isGood { failures += 1 }
    print(isGood ? "ok  " : "FAIL", name)
  }
  func post(_ path: String, _ body: Data, session: String = "") async throws -> Data {
    var request = URLRequest(url: URL(string: "http" + url.dropFirst(2) + path)!)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("Bearer \(session)", forHTTPHeaderField: "Authorization")
    let (data, response) = try await URLSession.shared.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode ?? 0 < 300 else { throw Problem(String(decoding: data, as: UTF8.self)) }
    return data
  }
  func given(_ page: URL, _ name: String) -> String { String(page.fragment()!.dropFirst(name.count + 1)) }

  /// Does what the account page does after a sign-in there. Its session comes from `member`'s account page instead of a passkey.
  func signIn(_ new: Fleet, throughPageOf member: Fleet) async throws {
    let page = try new.startSignIn(on: .init(url: url, setup: nil)), link = given(try await member.accountPage(), "link")
    struct Opened: Decodable { let session: String }
    let session = try JSONDecoder().decode(Opened.self, from: await post("/v2/session", JSONEncoder().encode(["code": link]))).session
    let text = given(page, "join").replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    _ = try await post("/v2/account/requests", Data(base64Encoded: text.padding(toLength: (text.count + 3) / 4 * 4, withPad: "=", startingAt: 0))!, session: session)
  }

  let names = ["first", "second", "third", "fourth"], fleets = names.map { Fleet(folder: folder.appending(path: $0)) }
  let (first, second, third, fourth) = (fleets[0], fleets[1], fleets[2], fleets[3])
  fleets.forEach { $0.need(.window, true) }
  do {
    let stranger = Fleet(folder: folder.appending(path: "stranger")), isOpen = await Fleet.Server(url: url, setup: nil).takesAccounts()
    try? await stranger.create(on: .init(url: url, setup: nil))
    await check("the server says whether strangers can create an account", within: 0) { stranger.isMember == isOpen }
    try await stranger.deleteAccount()
    let server = Fleet.Server(url: url, setup: setup)
    async let twice: Void = first.create(on: server)
    try await first.create(on: server)
    try await twice
    let group = first.id
    await check("the first device is online") { first.isOnline && first.check.count == 24 }
    try await Task.sleep(for: .seconds(1))
    await check("and set up only once", within: 0) { first.isMember && first.id == group && first.note == nil }
    try await Task.sleep(for: .milliseconds(300))
    guard let code = first.openInvite() else { print("FAIL no code"); exit(1) }
    try await Task.sleep(for: .milliseconds(300))
    try await second.join(code)
    await check("a code is enough to trust each other") { first.isTrusted(second.id) && second.isTrusted(first.id) && second.approver == nil }

    try await signIn(third, throughPageOf: second)
    let shown = third.signingIn
    await check("a sign-in asks the others, with the code that the new device shows") { shown != nil && first.requests.first.map { Fleet.check($0.id) } == shown && second.requests.count == 1 }
    await check("and waits") { third.isPending }
    first.approve(first.requests[0])
    await check("the new device then asks who let it in") { third.approver?.id == first.id && first.approved != nil }
    await check("with the code that this one shows", within: 0) { Fleet.check(third.approver!.id) == first.check }
    await check("and trusts nobody yet", within: 0) { third.devices.count == 2 && !third.devices.contains { third.isTrusted($0.id) } && third.openInvite() == nil }
    let restarted = Fleet(folder: folder.appending(path: "third"))
    await check("also after a restart", within: 0) { !restarted.isTrusted(first.id) }
    third.confirm(third.approver!)
    await check("after confirming, everyone trusts everyone") { third.approver == nil && third.isTrusted(first.id) && third.isTrusted(second.id) && second.isTrusted(third.id) }

    try await signIn(fourth, throughPageOf: first)
    await check("a second sign-in asks too") { !second.requests.isEmpty }
    second.approve(second.requests[0])
    await check("and is let in") { fourth.approver?.id == second.id && first.devices.count == 3 }
    fourth.leave(because: "mismatch")
    await check("a device that finds another code leaves", within: 5) { !fourth.isMember && fourth.note == "mismatch" && first.devices.count == 2 }

    let lost = third.id
    first.need(.window, false)
    await check("offline") { !first.isOnline }
    first.remove(lost)
    await check("removing works at once without the server", within: 0) { !first.isTrusted(lost) && first.devices.map(\.id) == [second.id] }
    await check("and is remembered", within: 0) { !Fleet(folder: folder.appending(path: "first")).isTrusted(lost) }
    await check("while the server doesn’t know yet", within: 0) { third.isMember && second.isTrusted(lost) }
    first.need(.window, true)
    await check("which it learns later") { !third.isMember && second.devices.map(\.id) == [first.id] && !second.isTrusted(lost) }
    try await first.deleteAccount()
    await check("deleting the account ends it for all") { !first.isMember && !second.isMember }
  } catch { failures += 1; print("FAIL", error.localizedDescription) }
  print(failures == 0 ? "all passed" : "\(failures) failed")
  exit(failures == 0 ? 0 : 1)
}
