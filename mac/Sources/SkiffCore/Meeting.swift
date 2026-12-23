import Foundation
import Network

/// Keeps this Mac in touch with the Cloudflare Worker, reconnecting until it is stopped.
final class Meeting {
  /// Called instead of reconnecting when the Worker sends us away for good. Without it, we keep trying.
  var onRefused: ((Refusal) -> Void)?
  enum Refusal { case wrongPairing, replaced }

  private let pairing: Pairing, role: String
  private let onText: (String) -> Void
  private let onOnline: (Bool) -> Void
  private var task: URLSessionWebSocketTask?
  private var loop: Task<Void, Never>?
  private let answered = Flag()
  private let network = NWPathMonitor()
  private var interfaces: [String]?

  init(pairing: Pairing, role: String, onText: @escaping (String) -> Void, onOnline: @escaping (Bool) -> Void) {
    (self.pairing, self.role, self.onText, self.onOnline) = (pairing, role, onText, onOnline)
  }

  func start() {
    connect()
    // A new network leaves the old socket hanging, so do not wait for a missed keepalive.
    network.pathUpdateHandler = { [weak self] path in
      let now = path.availableInterfaces.map(\.name)
      guard let self, path.status == .satisfied, now != interfaces else { return }
      if interfaces != nil { reconnectNow() }
      interfaces = now
    }
    network.start(queue: .main)
  }

  private func connect() {
    loop?.cancel()
    loop = Task { [weak self] in
      var pause = 1.0
      while !Task.isCancelled {
        let began = Date()
        let refusal = await self?.stayConnected()
        guard !Task.isCancelled else { return }
        self?.onOnline(false)
        if let refusal, let onRefused = self?.onRefused { return onRefused(refusal) }
        pause = Date().timeIntervalSince(began) > 30 ? 1 : min(pause * 2, 30)
        try? await Task.sleep(for: .seconds(pause))
      }
    }
  }

  /// The old socket can be dead without knowing it, for example after sleep.
  func reconnectNow() { task?.cancel(); connect() }

  func stop() { loop?.cancel(); task?.cancel(); network.cancel() }

  func send(_ text: String) { task?.send(.string(text)) { _ in } }

  private func stayConnected() async -> Refusal? {
    guard let url = URL(string: pairing.url)?.appending(path: role) else { return nil }
    var request = URLRequest(url: url, timeoutInterval: 15)
    request.setValue("Bearer \(pairing.room)", forHTTPHeaderField: "Authorization")
    let task = URLSession.shared.webSocketTask(with: request)
    self.task = task
    task.resume()
    answered.value = true
    let keepalive = Task { [answered] in
      while !Task.isCancelled {
        if !answered.value { return task.cancel() }
        answered.value = false
        try await task.send(.string("ping"))
        try await Task.sleep(for: .seconds(25))
      }
    }
    defer { keepalive.cancel(); task.cancel() }
    while !Task.isCancelled, let message = try? await task.receive() {
      guard case .string(let text) = message else { continue }
      if text == "pong" { answered.value = true; onOnline(true) } else { onText(text) }
    }
    if (task.response as? HTTPURLResponse)?.statusCode == 401 { return .wrongPairing }
    return task.closeCode.rawValue == 4000 ? .replaced : nil
  }

  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = true
    var value: Bool { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
  }
}
