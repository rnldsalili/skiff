import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures of the screen for a coding agent. The other device only says which part and what it drew, never a name or place for the file.
final class Stills {
  static let most = 50, days = 7.0
  private static let lifetime = 1800.0

  private let folder: URL
  private let queue = DispatchQueue(label: "app.skiff.stills", qos: .userInitiated)
  private var held: (id: Int, device: String, image: CGImage)?

  init(folder: URL) {
    self.folder = folder
    queue.async { self.tidy() }
  }

  /// Kept across a dropped connection. The next one replaces it. `take` runs in line with the rest, so that a drawing that follows at once finds its picture.
  func hold(_ id: Int, for device: String, take: @escaping () -> CGImage?) {
    queue.async { [self] in
      held = take().map { (id, device, $0) }
      queue.asyncAfter(deadline: .now() + Self.lifetime) { [weak self] in self?.drop(id) }
    }
  }

  func forget(_ id: Int, for device: String) { queue.async { if self.held?.device == device { self.drop(id) } } }
  func clear() { queue.async { self.held = nil } }

  private func drop(_ id: Int) { if held?.id == id { held = nil } }

  /// `strokes` are lists of points such as "120,4000 130,4100", in ten-thousandths of the picture.
  func save(_ id: Int, for device: String, strokes: [String], then: @escaping (Result<URL, Error>) -> Void) {
    queue.async { [self] in
      then(Result {
        guard let held, held.id == id, held.device == device else { throw Problem("Your Mac no longer has this picture. Close it and take it again.") }
        guard let lines = Self.lines(strokes) else { throw Problem("Something is wrong with this drawing. Undo it, then try again.") }
        guard let picture = Self.png(of: held.image, with: lines) else { throw Self.failed }
        let file = try write(picture)
        tidy()
        queue.asyncAfter(wallDeadline: .now() + Self.days * 86_400 + 60) { [weak self] in self?.tidy() }
        return file
      })
    }
  }

  private static let failed = Problem("Your Mac couldn’t save the picture. Try again.")

  static func lines(_ strokes: [String]) -> [[CGPoint]]? {
    guard strokes.count <= 1000 else { return nil }
    var lines: [[CGPoint]] = [], count = 0
    for stroke in strokes {
      var line: [CGPoint] = []
      for pair in stroke.split(separator: " ") {
        let numbers = pair.split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
        count += 1
        guard count <= 20_000, numbers.count == 2, let x = numbers[0], let y = numbers[1], (0...10_000).contains(x), (0...10_000).contains(y) else { return nil }
        line.append(CGPoint(x: Double(x) / 10_000, y: Double(y) / 10_000))
      }
      if !line.isEmpty { lines.append(line) }
    }
    return lines
  }

  private static func png(of image: CGImage, with lines: [[CGPoint]]) -> Data? {
    let (width, height) = (Double(image.width), Double(image.height))
    guard let c = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    c.setLineCap(.round); c.setLineJoin(.round)
    let thick = max(3, max(width, height) * 0.005)
    // The same colors as on the phone, with a light edge so that the line stands out on anything.
    for (color, size) in [(CGColor(red: 1, green: 0.98, blue: 0.95, alpha: 1), thick * 1.8), (CGColor(red: 0.94, green: 0.35, blue: 0.17, alpha: 1), thick)] {
      c.setStrokeColor(color); c.setLineWidth(size)
      for line in lines {
        let points = line.map { CGPoint(x: $0.x * width, y: (1 - $0.y) * height) }
        c.move(to: points[0])
        for point in points.count == 1 ? points : Array(points.dropFirst()) { c.addLine(to: point) }
        c.strokePath()
      }
    }
    let data = NSMutableData()
    guard let drawn = c.makeImage(), let file = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(file, drawn, nil)
    return CGImageDestinationFinalize(file) ? data as Data : nil
  }

  private func write(_ picture: Data) throws -> URL {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    let url = folder.appending(path: "screen-\(UUID().uuidString.lowercased()).png")
    let file = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw Self.failed }
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
    do { try handle.write(contentsOf: picture) } catch { try? FileManager.default.removeItem(at: url); throw error }
    try handle.close()
    return url
  }

  private func tidy() {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey]
    let all = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? [])
      .filter { $0.lastPathComponent.hasPrefix("screen-") && $0.pathExtension == "png" }
      .map { ($0, (try? $0.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast) }.sorted { $0.1 > $1.1 }
    for (index, (url, date)) in all.enumerated() where index >= Self.most || -date.timeIntervalSinceNow > Self.days * 86_400 { try? FileManager.default.removeItem(at: url) }
  }

  /// As the Mac's own Terminal writes a file that is dropped on it, so that neither a shell nor an agent misreads it.
  static func typed(_ path: String) -> String? {
    guard !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
    return String(path.flatMap { $0.isLetter || $0.isNumber || "/._-".contains($0) ? [$0] : ["\\", $0] })
  }
}
