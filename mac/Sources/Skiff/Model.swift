import LocalAuthentication
import SkiffCore
import SwiftUI

/// What the control window shows: how to get into a group, the devices in it, or a session with one of them.
@MainActor @Observable final class Model {
  /// What is left to decide or allow before other devices can control this Mac.
  enum Step { case question, permissions }

  let fleet: Fleet
  var step: Step?
  @ObservationIgnored var onAnswer: (_ isAllowed: Bool) -> Void = { _ in }
  private(set) var session: Session?
  private(set) var isWorking = false
  var note: String?
  @ObservationIgnored var isShown = false

  init(fleet: Fleet) { self.fleet = fleet }

  /// Asks for Touch ID or your password first, because the other Mac opens to whoever sits here.
  func connect(to mac: Fleet.Device) async {
    note = nil
    let context = LAContext()
    context.touchIDAuthenticationAllowableReuseDuration = 300 // no second prompt right after you unlocked this Mac
    do { try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "control \(mac.name)") } catch { return note = error.plain("Skiff has to check that it’s you before it connects. Try again.") }
    guard isShown else { return } // the window was closed meanwhile
    session?.close()
    session = Session(fleet: fleet, mac: mac)
  }

  func end(_ reason: String? = nil) {
    session?.close()
    session = nil
    note = reason
  }

  func pair(_ code: String) { attempt { try await self.fleet.join(PairingCode(code)) } }
  func createAccount() { attempt { if let server = Fleet.Server.find() { try await self.fleet.create(on: server) } } }
  func signIn() { attempt { if let server = Fleet.Server.published { NSWorkspace.shared.open(try self.fleet.startSignIn(on: server)) } } }
  func openAccountPage() { attempt { NSWorkspace.shared.open(try await self.fleet.accountPage()) } }
  func deleteAccount() { attempt { try await self.fleet.deleteAccount() } }

  func reopen() { attempt { try reopenSkiff() } }

  private func attempt(_ body: @escaping () async throws -> Void) {
    note = nil
    isWorking = true
    Task {
      do { try await body() } catch { note = error.plain("Something went wrong. Try again.") }
      isWorking = false
    }
  }
}
