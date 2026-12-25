import AppKit
import SkiffCore

/// Usage: Bench shape <code> <folder>, with `Bench host … screen`. Really adds a display to that Mac for a few seconds, twice.
@MainActor func runShape(code: String, folder: URL) async -> Never {
  var failures = 0
  func check(_ name: String, within seconds: Double = 5, _ isDone: () -> Bool) async {
    let began = nowMs()
    while !isDone(), nowMs() - began < seconds * 1000 { try? await Task.sleep(for: .milliseconds(20)) }
    let isGood = isDone()
    if !isGood { failures += 1 }
    print(isGood ? "ok  " : "FAIL", name, String(format: "(%.0f ms)", nowMs() - began))
  }
  func online() -> [CGRect] {
    var all = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
    CGGetOnlineDisplayList(32, &all, &count)
    return all.prefix(Int(count)).map(CGDisplayBounds)
  }
  /// So that nothing of the user's moves unnoticed.
  func otherWindows() -> [String: String] {
    let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
    return Dictionary(all.filter { $0[kCGWindowLayer] as? Int == 0 && $0[kCGWindowName] as? String != "Skiff Bench" }.map { ("\($0[kCGWindowNumber] ?? 0)", "\($0[kCGWindowOwnerName] ?? "") \(CGRect(dictionaryRepresentation: $0[kCGWindowBounds] as! CFDictionary)!)") }) { $1 }
  }
  func testWindow() -> CGRect? {
    let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
    return all.filter { $0[kCGWindowName] as? String == "Skiff Bench" }.compactMap { ($0[kCGWindowBounds] as? [String: Any]).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) } }.first
  }

  let others = otherWindows(), before = online(), window = testWindow(), fleet = Fleet(folder: folder)
  fleet.need(.window, true)
  do { try await fleet.join(PairingCode(code)) } catch { print("FAIL join:", error.localizedDescription); exit(1) }
  await check("joined") { fleet.devices.contains { $0.isReady && fleet.isTrusted($0.id) } }
  guard let mac = fleet.devices.first(where: { $0.isReady && fleet.isTrusted($0.id) }) else { exit(1) }
  let link = MacLink(fleet: fleet, mac: mac.id)
  var size = CGSize.zero, isShaped: Bool?, frame: (width: Int, height: Int, tag: Int)?, picture: CVPixelBuffer?
  link.onScreen = { size = $0; _ = $1 }
  link.onShape = { isShaped = $0 }
  link.onNote = { print("     note", $0) }
  link.onFrame = { frame = (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0), $1); picture = $0 }
  link.start()
  await check("connects, and can be asked for a display", within: 20) { isShaped == false && size != .zero }
  for (number, shape) in [CGSize(width: 600, height: 1100), CGSize(width: 1100, height: 600)].enumerated() {
    link.shape(shape)
    await check("shows a display of \(Int(shape.width)) by \(Int(shape.height))") { isShaped == true && size == shape }
    await check("as the only extra one, while the others stay in place") { online().count == before.count + 1 && Set(before.map(\.debugDescription)).isSubset(of: online().map(\.debugDescription)) && online().contains { $0.size == shape } }
    link.look(at: Viewport(id: number + 1, x: 0, y: 0, w: shape.width, h: shape.height, pw: Int(shape.width), ph: Int(shape.height)))
    await check("brings the test window over and fits it in") { testWindow().map { window in online().first { $0.size == shape }?.contains(window) == true && abs(window.width - shape.width) < 2 && window.height > shape.height - 60 } == true }
    await check("and sends its picture") { frame.map { $0 == (Int(shape.width), Int(shape.height), number + 1) } == true }
    try? await Task.sleep(for: .seconds(1))
    if let picture {
      let image = CIImage(cvPixelBuffer: picture), file = folder.appending(path: "shape \(number + 1).png")
      try? CIContext().writePNGRepresentation(of: image, to: file, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
      print("     picture in", file.path)
    }
  }
  if CommandLine.arguments.contains("wait") { print("waiting"); try? await Task.sleep(for: .seconds(60)) }
  if CommandLine.arguments.contains("leave") { link.close() } else { link.shape(nil) }
  await check("takes it away again") { online() == before }
  await check("and puts the test window back") { testWindow() == window }
  try? await Task.sleep(for: .seconds(1)) // macOS arranges windows itself once a display is gone
  await check("where it stays", within: 0) { testWindow() == window }
  let moved = otherWindows().filter { others[$0.key] != nil && others[$0.key] != $0.value }
  await check("no other window moved", within: 0) { moved.isEmpty }
  for (id, now) in moved { print("     before", others[id]!, "now", now) }
  print("     displays", online(), "window", testWindow() as Any)
  link.close()
  print(failures == 0 ? "all passed" : "\(failures) failed")
  exit(failures == 0 ? 0 : 1)
}
