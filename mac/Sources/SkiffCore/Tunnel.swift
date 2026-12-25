import Foundation
import Network

/// Carries connections from another device to programs on this Mac. The other side only ever names a port, so nothing but this Mac itself can be reached.
///
/// Each binary message is a kind, the number of the connection (4 bytes) and the rest. `credit` says how many more bytes the sender has room for,
/// and `got` how many bytes of `data` messages have arrived on the whole channel.
final class Tunnel {
  enum Kind: UInt8 { case open = 1, data, end, reset, credit, got }
  static let most = 100, room = 262_144

  struct Port: Codable, Equatable { let port: Int, name: String, folder: String? }
  private struct Words: Codable { var k: String; var ports: [Port]? }

  private final class Line {
    let number: UInt32, port: NWEndpoint.Port
    var socket: NWConnection?, isReady = false, early: [Data] = []
    var credit = Tunnel.room, piece: Data?, isQueued = false
    var unread = 0, owed = 0 // bytes from the other device that the program hasn't taken, and that it took but wasn't told about
    var hasEnded = false, otherHasEnded = false // no more from the program, no more from the other device
    init(_ number: UInt32, _ port: NWEndpoint.Port) { (self.number, self.port) = (number, port) }
  }

  private let queue = DispatchQueue(label: "app.skiff.tunnel", qos: .utility)
  private let flow: Flow, lane = Flow.Lane(), send: (_ data: Data, _ isBinary: Bool) -> Bool
  private var lines: [UInt32: Line] = [:], ready: [Line] = [], isWaiting = false, isClosed = false

  init(flow: Flow, send: @escaping (_ data: Data, _ isBinary: Bool) -> Bool) { (self.flow, self.send) = (flow, send) }

  func take(_ data: Data, isBinary: Bool) {
    queue.async { [self] in
      guard !isClosed else { return }
      if isBinary { return handle(data) }
      if let words = try? JSONDecoder().decode(Words.self, from: data), words.k == "ports", let answer = try? JSONEncoder().encode(Words(k: "ports", ports: Self.listening())) { _ = send(answer, false) }
    }
  }

  func close() {
    queue.async { [self] in
      isClosed = true
      lines.values.forEach { $0.socket?.cancel() }
      (lines, ready) = ([:], [])
      flow.end(lane)
    }
  }

  static func message(_ kind: Kind, _ number: UInt32, _ rest: Data = Data()) -> Data { Data([kind.rawValue]) + bytes(number) + rest }
  static func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
  private static func number(_ data: Data) -> UInt64 { data.reduce(0) { $0 << 8 | UInt64($1) } }

  private func handle(_ data: Data) {
    guard data.count >= 5, let kind = Kind(rawValue: data[data.startIndex]) else { return }
    let number = UInt32(Self.number(data.dropFirst().prefix(4))), rest = data.dropFirst(5)
    if kind == .got { if rest.count == 8 { flow.got(Int64(truncatingIfNeeded: Self.number(rest)), on: lane) }; return pump() }
    if kind == .open {
      guard lines[number] == nil, lines.count < Self.most, rest.count == 2, let port = NWEndpoint.Port(rawValue: UInt16(Self.number(rest))), port != .any else { return tell(.reset, number) }
      let line = Line(number, port)
      lines[number] = line
      return connect(line, to: [.ipv4(.loopback), .ipv6(.loopback)])
    }
    guard let line = lines[number] else { return }
    switch kind {
    case .data:
      line.unread += rest.count
      guard !line.otherHasEnded, line.unread + line.owed <= Self.room else { return drop(line) }
      if line.isReady { write(Data(rest), to: line) } else { line.early.append(Data(rest)) }
    case .end:
      line.otherHasEnded = true
      if line.isReady { finish(line) }
    case .reset: drop(line, tells: false)
    case .credit:
      line.credit = min(line.credit + Int(clamping: Self.number(rest.prefix(4))), Self.room)
      queueUp(line)
      pump()
    case .open, .got: break
    }
  }

  private func tell(_ kind: Kind, _ number: UInt32, _ rest: Data = Data()) { _ = send(Self.message(kind, number, rest), true) }

  private func drop(_ line: Line, tells: Bool = true) {
    guard lines[line.number] === line else { return }
    lines[line.number] = nil
    line.socket?.stateUpdateHandler = nil
    line.socket?.forceCancel()
    if tells { tell(.reset, line.number) }
  }

  /// Some programs only listen on one of the two addresses that mean this computer.
  private func connect(_ line: Line, to hosts: [NWEndpoint.Host]) {
    guard let host = hosts.first else { return drop(line) }
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let parameters = NWParameters(tls: nil, tcp: tcp)
    parameters.requiredInterfaceType = .loopback
    parameters.preferNoProxies = true
    let socket = NWConnection(host: host, port: line.port, using: parameters)
    line.socket = socket
    socket.stateUpdateHandler = { [weak self, weak line, weak socket] state in
      guard let self, let line, let socket, lines[line.number] === line, line.socket === socket else { return }
      switch state {
      case .ready:
        line.isReady = true
        line.early.forEach { self.write($0, to: line) }
        line.early = []
        if line.otherHasEnded { finish(line) }
        read(line)
      case .waiting, .failed:
        if line.isReady { return drop(line) }
        socket.stateUpdateHandler = nil
        socket.cancel()
        connect(line, to: Array(hosts.dropFirst()))
      default: break
      }
    }
    socket.start(queue: queue)
  }

  private func write(_ data: Data, to line: Line) {
    line.socket?.send(content: data, completion: .contentProcessed { [weak self, weak line] error in
      guard let self, let line, lines[line.number] === line else { return }
      if error != nil { return drop(line) }
      line.unread -= data.count
      line.owed += data.count
      if line.owed >= Self.room / 4 { tell(.credit, line.number, Self.bytes(UInt32(line.owed))); line.owed = 0 }
    })
  }

  private func finish(_ line: Line) {
    line.socket?.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self, weak line] _ in if let line { self?.leaveIfDone(line) } })
  }

  private func leaveIfDone(_ line: Line) {
    guard line.hasEnded, line.otherHasEnded, lines[line.number] === line else { return }
    lines[line.number] = nil
    line.socket?.cancel()
  }

  /// Holds one piece of each connection at most. Until that is on its way, the program itself has to wait.
  private func read(_ line: Line) {
    line.socket?.receive(minimumIncompleteLength: 1, maximumLength: flow.piece) { [weak self, weak line] data, _, isLast, error in
      guard let self, let line, lines[line.number] === line else { return }
      line.piece = data
      if isLast { line.hasEnded = true }
      if error != nil, !isLast { return drop(line) }
      if data == nil, !isLast { return read(line) }
      queueUp(line)
      pump()
    }
  }

  private func queueUp(_ line: Line) {
    guard !line.isQueued, line.piece.map({ $0.count <= line.credit }) ?? line.hasEnded else { return }
    line.isQueued = true
    ready.append(line)
  }

  /// One piece from each in turn, so that a big download doesn't hold up the others.
  private func pump() {
    while let line = ready.first {
      if let piece = line.piece, lines[line.number] === line {
        guard flow.take(piece.count, on: lane) else {
          if !isWaiting { // files may be using the line, and nobody says when they are done
            isWaiting = true
            queue.asyncAfter(deadline: .now() + 0.005) { [weak self] in self?.isWaiting = false; self?.pump() }
          }
          return
        }
        line.piece = nil
        line.credit -= piece.count
        tell(.data, line.number, piece)
      }
      ready.removeFirst()
      line.isQueued = false
      guard lines[line.number] === line else { continue }
      if line.hasEnded { tell(.end, line.number); leaveIfDone(line) } else { read(line) }
    }
  }

  // MARK: What listens here

  /// Programs of this user that wait for connections on this Mac, those that were started in a folder first.
  static func listening() -> [Port] {
    var ids = [pid_t](repeating: 0, count: 8192), found: [Int: (port: Port, isLikely: Bool)] = [:]
    let count = Int(proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &ids, Int32(ids.count * MemoryLayout<pid_t>.stride))) / MemoryLayout<pid_t>.stride
    for id in ids.prefix(max(0, count)) where id > 0 && id != getpid() {
      let ports = ports(of: id)
      if ports.isEmpty || isPartOfMacOS(id) { continue }
      let folder = Watcher.path(of: id).flatMap { $0 == "/" ? nil : $0 }
      for port in ports where found[port] == nil {
        found[port] = (Port(port: port, name: Watcher.name(of: id), folder: folder.map { $0 == NSHomeDirectory() ? "~" : ($0 as NSString).lastPathComponent }), folder != nil)
      }
    }
    return found.values.sorted { ($0.isLikely ? 0 : 1, $0.port.port) < ($1.isLikely ? 0 : 1, $1.port.port) }.prefix(200).map(\.port)
  }

  private static func isPartOfMacOS(_ process: pid_t) -> Bool {
    var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let count = Int(proc_pidpath(process, &path, UInt32(path.count)))
    let program = String(decoding: path.prefix(max(0, count)), as: UTF8.self)
    return ["/System/", "/usr/libexec/", "/usr/sbin/"].contains { program.hasPrefix($0) }
  }

  static func ports(of process: pid_t) -> Set<Int> {
    let size = proc_pidinfo(process, PROC_PIDLISTFDS, 0, nil, 0), each = MemoryLayout<proc_fdinfo>.stride
    guard size > 0 else { return [] }
    var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / each), ports: Set<Int> = []
    let got = proc_pidinfo(process, PROC_PIDLISTFDS, 0, &files, size)
    for file in files.prefix(max(0, Int(got)) / each) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
      var info = socket_fdinfo()
      let size = Int32(MemoryLayout<socket_fdinfo>.size)
      guard proc_pidfdinfo(process, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size, info.psi.soi_kind == Int32(SOCKINFO_TCP),
        info.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
      let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport)))
      if port > 0 { ports.insert(port) }
    }
    return ports
  }
}
