import CoreImage.CIFilterBuiltins
import SkiffCore
import SwiftUI

/// The pairing code above the same sea that the other apps show.
struct PairView: View {
  static let size = CGSize(width: 400, height: 600)
  let code: String
  @Environment(\.colorScheme) private var scheme
  @State private var isCopied = false

  var body: some View {
    VStack(spacing: 0) {
      Text("Pair a device").font(.system(size: 28, weight: .bold))
      Text("Scan this with Skiff on Android, or copy the code\nand paste it into Skiff Remote on another Mac.").font(.system(size: 14)).multilineTextAlignment(.center).padding(.top, 6)
      if let picture {
        Image(nsImage: picture).resizable().frame(width: 236, height: 236).accessibilityLabel("Pairing code")
          .padding(20).background(.white, in: .rect(cornerRadius: 24)).padding(.top, 24)
      }
      Spacer(minLength: 0)
      Button(isCopied ? "Copied" : "Copy Code", action: copy).controlSize(.large)
      Text("Anyone who has this code can control your Mac. Close this window when you’re done.")
        .font(.system(size: 13)).foregroundStyle(Color.sail).multilineTextAlignment(.center).frame(width: 290).padding(.top, 14).padding(.bottom, 22)
    }
    .foregroundStyle(scheme == .dark ? Color(hex: 0xE3EEF2) : .ink).padding(.top, 48).frame(width: Self.size.width, height: Self.size.height)
    .background { Sea(shore: 434) }
  }

  private func copy() {
    let item = NSPasteboardItem()
    item.setString(code, forType: .string)
    item.setString("", forType: .init("org.nspasteboard.ConcealedType")) // asks clipboard managers not to keep it
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects([item])
    isCopied = true
  }

  private var picture: NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(code.utf8)
    guard let output = filter.outputImage?.transformed(by: .init(scaleX: 16, y: 16)), let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
    return NSImage(cgImage: image, size: output.extent.size)
  }
}
