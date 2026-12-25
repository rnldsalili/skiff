import ApplicationServices
import Foundation

/// To use the mouse, the keyboard and other apps' windows.
public enum ControlPermission {
  public static var isGiven: Bool { check(isAsking: false) }
  public static func ask() { _ = check(isAsking: true) }

  public static var name: String { name(on: ProcessInfo.processInfo.operatingSystemVersion) }

  static func name(on system: OperatingSystemVersion) -> String {
    switch (system.majorVersion, system.minorVersion) {
    case (..<27, _): "Accessibility"
    case (27, ..<3): "Device Control and Data Access"
    default: "System & App Protection Override"
    }
  }

  /// Since macOS 27.3 people can allow it for some apps only. macOS then still calls Skiff trusted, but drops clicks and keys for the rest.
  public static let canBePartial = allApps != nil

  private static let allApps: [CFString: Any]? = {
    guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"), let value = constant("kAXTrustedCheckTargetAllApplications") else { return nil }
    return [key: value]
  }()

  /// Looked up by name, so that Skiff also builds with an Xcode from before macOS 27.3.
  private static func constant(_ name: String) -> CFString? {
    let everywhere = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    return dlsym(everywhere, name)?.assumingMemoryBound(to: CFString.self).pointee
  }

  private static func check(isAsking: Bool) -> Bool {
    var options = allApps ?? [:]
    options[kAXTrustedCheckOptionPrompt.takeUnretainedValue()] = isAsking
    return AXIsProcessTrustedWithOptions(options as CFDictionary)
  }
}
