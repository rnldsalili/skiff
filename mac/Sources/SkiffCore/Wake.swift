import Foundation
import IOKit.ps
import IOKit.pwr_mgt

/// A wired or Wi-Fi network that a Mac is on. `mac` is the address of its adapter there, which listens for the signal to wake up.
public struct Network: Codable, Equatable {
  let mac: String, ip: String, bits: Int
  public init(mac: String, ip: String, bits: Int) { (self.mac, self.ip, self.bits) = (mac, ip, bits) }

  static func number(_ ip: String) -> UInt32? {
    var address = in_addr()
    return inet_pton(AF_INET, ip, &address) == 1 ? UInt32(bigEndian: address.s_addr) : nil
  }

  private var mask: UInt32 { bits >= 32 ? .max : bits <= 0 ? 0 : ~(.max >> UInt32(bits)) }

  func contains(_ ip: String) -> Bool {
    guard bits >= 8, let own = Self.number(self.ip), let other = Self.number(ip) else { return false }
    return own & mask == other & mask
  }

  var broadcast: sockaddr_in? {
    guard let own = Self.number(ip) else { return nil }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = (own | ~mask).bigEndian
    return address
  }

  public static func all() -> [Network] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return [] }
    defer { freeifaddrs(first) }
    var adapters: [String: String] = [:], found: [(name: String, ip: String, bits: Int)] = []
    for entry in sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
      let name = String(cString: entry.ifa_name), flags = Int32(bitPattern: entry.ifa_flags)
      // Others belong to virtual machines, VPNs and AirDrop.
      guard name.hasPrefix("en"), flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_BROADCAST != 0, let address = entry.ifa_addr else { continue }
      if Int32(address.pointee.sa_family) == AF_LINK {
        address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { link in
          guard link.pointee.sdl_alen == 6 else { return }
          let start = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)! + Int(link.pointee.sdl_nlen)
          adapters[name] = UnsafeRawBufferPointer(start: UnsafeRawPointer(link) + start, count: 6).map { String(format: "%02x", $0) }.joined(separator: ":")
        }
      } else if Int32(address.pointee.sa_family) == AF_INET, let mask = entry.ifa_netmask {
        func number(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 { pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr } }
        var ip = in_addr(s_addr: number(address)), text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &ip, &text, socklen_t(text.count))
        found.append((name, String(cString: text), number(mask).nonzeroBitCount))
      }
    }
    return found.compactMap { one in adapters[one.name].map { Network(mac: $0, ip: one.ip, bits: one.bits) } }
  }
}

enum MagicPacket {
  enum Outcome { case sent, offline, blocked }

  static func bytes(for adapter: String) -> Data? {
    let parts = adapter.split(separator: ":", omittingEmptySubsequences: false), address = parts.compactMap { $0.count == 2 ? UInt8($0, radix: 16) : nil }
    guard parts.count == 6, address.count == 6 else { return nil }
    return Data(repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in address }
  }

  /// Blocks for about two seconds, because a sleeping adapter can miss one.
  static func send(to adapters: [String], on networks: [Network], port: UInt16) -> Outcome {
    let packets = adapters.compactMap(bytes), targets = networks.compactMap(\.broadcast)
    guard !packets.isEmpty, !targets.isEmpty else { return .offline }
    let line = socket(AF_INET, SOCK_DGRAM, 0)
    guard line >= 0 else { return .blocked }
    defer { close(line) }
    var yes: Int32 = 1, hasSent = false
    setsockopt(line, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
    for turn in 0..<5 {
      if turn > 0 { usleep(500_000) }
      for var target in targets {
        target.sin_port = port.bigEndian
        for packet in packets {
          let count = withUnsafePointer(to: &target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
            packet.withUnsafeBytes { sendto(line, $0.baseAddress, $0.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size)) }
          } }
          if count == packet.count { hasSent = true }
        }
      }
    }
    return hasSent ? .sent : .blocked
  }
}

/// Notices that this Mac slept, also when it only woke for the network, which macOS doesn't tell apps.
final class SleepWatch {
  private let timer = DispatchSource.makeTimerSource(queue: .main)

  init(asleep: @escaping () -> Double = SleepWatch.asleep, every seconds: Int = 10, onWake: @escaping () -> Void) {
    var last = asleep()
    // Clock time goes on during sleep, so this is due the moment the Mac wakes.
    timer.schedule(wallDeadline: .now() + .seconds(seconds), repeating: .seconds(seconds), leeway: .seconds(1))
    timer.setEventHandler {
      let now = asleep()
      if now - last > 2 { onWake() }
      last = now
    }
    timer.resume()
  }

  deinit { timer.cancel() }

  /// Seconds that this Mac has slept since it started.
  static func asleep() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 - Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
  static var isOnMains: Bool { IOPSGetTimeRemainingEstimate() == kIOPSTimeRemainingUnlimited }
}
