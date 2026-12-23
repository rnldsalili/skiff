import SkiffCore
import SwiftUI

@main
struct RemoteApp: App {
  @State private var model = Model()

  var body: some Scene {
    Window("Skiff Remote", id: "remote") {
      Group { if let session = model.session { SessionView(session: session, model: model) } else { Welcome(model: model) } }
        .frame(minWidth: 640, minHeight: 440)
        .windowToolbarFullScreenVisibility(.onHover)
    }
    .defaultSize(width: 1200, height: 800)
  }
}

@MainActor @Observable final class Model {
  private(set) var isPaired = Vault.isPaired
  private(set) var note: String?
  private(set) var session: Session?

  func pair(_ code: String) {
    guard let pairing = Pairing(code: code) else { return note = "That isn’t a Skiff code. On the other Mac, open the Skiff menu, choose Pair a Device and click Copy Code." }
    do {
      try Vault.save(pairing)
      isPaired = true
      open(pairing)
    } catch { note = "Couldn’t save the pairing: \(error.localizedDescription)" }
  }

  func connect() async {
    note = nil
    do {
      guard let pairing = try await Vault.load() else { return forget("Pair this Mac again.") }
      open(pairing)
    } catch { note = "Couldn’t open the saved pairing: \(error.localizedDescription)" }
  }

  func forget(_ reason: String? = nil) {
    Vault.forget()
    isPaired = false
    note = reason
  }

  func end(_ reason: String? = nil) {
    session?.close()
    session = nil
    note = reason
  }

  private func open(_ pairing: Pairing) {
    note = nil
    session = Session(pairing)
  }
}
