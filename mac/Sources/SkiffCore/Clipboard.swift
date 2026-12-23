import AppKit

public enum Clipboard {
  /// One message through WebRTC must stay under 256 KB, and line breaks and quotes take more room in it.
  static func fits(_ text: String) -> Bool { (try? JSONEncoder().encode(text).count) ?? .max <= 250_000 }
  /// How password managers mark what clipboard histories must not keep.
  private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

  public static func put(_ text: String, isSecret: Bool = false, on board: NSPasteboard = .general) {
    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    if isSecret { item.setString("", forType: concealed) }
    board.clearContents()
    board.writeObjects([item])
  }

  static func isSecret(_ board: NSPasteboard) -> Bool { board.types?.contains(concealed) == true }
}
