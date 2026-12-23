import SwiftUI

/// The sea that every Skiff app shows. `content` floats behind the front waves. `shore` is where the water starts, from the top.
public struct Sea<Content: View>: View {
  private let shore: Double, content: Content
  @Environment(\.colorScheme) private var scheme

  public init(shore: Double, @ViewBuilder content: () -> Content = { EmptyView() }) { (self.shore, self.content) = (shore, content()) }

  public var body: some View {
    let isDark = scheme == .dark
    ZStack {
      Color(hex: isDark ? 0x0B1C29 : 0xCBE4EC)
      Wave(top: shore, height: 5, length: 200).fill(Color(hex: isDark ? 0x1F4D64 : 0x6BB0C7))
      content
      Wave(top: shore + 22, height: 6, length: 267).fill(Color(hex: isDark ? 0x173D51 : 0x2A7A9E))
      Wave(top: shore + 48, height: 7, length: 400).fill(Color(hex: isDark ? 0x0E2A3A : 0x0B4F74))
    }
  }
}

private struct Wave: Shape {
  let top: Double, height: Double, length: Double

  func path(in rect: CGRect) -> Path {
    Path { path in
      path.move(to: CGPoint(x: 0, y: rect.maxY))
      for x in stride(from: 0, through: rect.maxX + 2, by: 2) { path.addLine(to: CGPoint(x: x, y: top - cos(x / length * 2 * .pi) * height)) }
      path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
    }
  }
}

public extension Color {
  static let sail = Color(hex: 0xFFFBF2), hull = Color(hex: 0xF0592B), ink = Color(hex: 0x0A2A3B)
  init(hex: Int) { self.init(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) }
}
