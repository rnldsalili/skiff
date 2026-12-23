import Foundation
import Network

/// Keeps this Mac in touch with the Cloudflare Worker, reconnecting until it is stopped.
final class Meeting {
  enum Refusal { case removed, tooOld }

  private let request: () -> URLRequest
  private let onText: (String) -> Void
  private let onOnline: (Bool) -> Void
  private let onRefused: (Refusal) -> Void
  private var task: URLSessionWebSocketTask?
  private var loop: Task<Void, Never>?
  private let answered = Flag()
  private let network = NWPathMonitor()
  private var interfaces: [String]?

  /// Everything is reported on background threads.
  init(request: @escaping () -> URLRequest, onText: @escaping (String) -> Void, onOnline: @escaping (Bool) -> Void, onRefused: @escaping (Refusal) -> Void) {
    (self.request, self.onText, self.onOnline, self.onRefused) = (request, onText, onOnline, onRefused)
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
        let end = await self?.stayConnected()
        guard !Task.isCancelled else { return }
        self?.onOnline(false)
        switch end {
        case .refused(let refusal): self?.onRefused(refusal); return
        case .replaced: pause = 30 // another copy of Skiff uses this membership, and hurrying would only push it out
        default: pause = Date().timeIntervalSince(began) > 30 ? 1 : min(pause * 2, 30)
        }
        try? await Task.sleep(for: .seconds(pause))
      }
    }
  }

  /// After sleep the old socket is dead but does not know it yet.
  func reconnectNow() { task?.cancel(); connect() }

  func stop() { loop?.cancel(); task?.cancel(); network.cancel() }

  func send(_ text: String) { task?.send(.string(text)) { _ in } }

  private enum End { case lost, replaced, refused(Refusal) }

  private func stayConnected() async -> End {
    let task = URLSession.shared.webSocketTask(with: request())
    // On the main thread, like cancelling. Otherwise an attempt that was just cancelled could still put its dead socket here.
    guard await MainActor.run(body: { if !Task.isCancelled { self.task = task }; return !Task.isCancelled }) else { return .lost }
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
      guard case .string(let text) = message, !Task.isCancelled else { continue }
      if text == "pong" { answered.value = true; onOnline(true) } else { onText(text) }
    }
    switch ((task.response as? HTTPURLResponse)?.statusCode, task.closeCode.rawValue) {
    case (401, _), (_, 4001): return .refused(.removed)
    case (410, _): return .refused(.tooOld)
    case (_, 4000): return .replaced
    default: return .lost
    }
  }

  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = true
    var value: Bool { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
  }
}
