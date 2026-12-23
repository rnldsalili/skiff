import CoreImage.CIFilterBuiltins
import SkiffCore
import SwiftUI

/// The pairing code above the same sea that the other apps show. The code works while this is on screen, and once.
struct PairView: View {
  static let size = CGSize(width: 400, height: 600)
  let fleet: Fleet
  @Environment(\.colorScheme) private var scheme
  @State private var code: String?
  @State private var joined: String?
  @State private var isCopied = false

  var body: some View {
    VStack(spacing: 0) {
      Text(joined == nil ? "Pair a device" : "Paired").font(.system(size: 28, weight: .bold))
      Text(joined.map { "\($0) can now control\nthose of your Macs that allow it." } ?? "Scan this with Skiff on Android, or copy the code\nand paste it into Skiff on another Mac.")
        .font(.system(size: 14)).multilineTextAlignment(.center).padding(.top, 6)
      if joined != nil {
        Image(systemName: "checkmark.circle.fill").font(.system(size: 96)).foregroundStyle(Color.hull).padding(.top, 80).accessibilityHidden(true)
      } else if let code, fleet.isOnline, let picture = Self.picture(of: code) {
        Image(nsImage: picture).resizable().frame(width: 236, height: 236).accessibilityLabel("Pairing code")
          .padding(20).background(.white, in: .rect(cornerRadius: 24)).padding(.top, 24)
      } else { VStack(spacing: 14) { ProgressView(); Text("Connecting… This needs the internet.").font(.system(size: 14)) }.padding(.top, 120) }
      Spacer(minLength: 0)
      if joined == nil {
        Button(isCopied ? "Copied" : "Copy Code", action: copy).controlSize(.large).disabled(code == nil || !fleet.isOnline).foregroundStyle(Color.sail).colorScheme(.dark)
        Text("Whoever scans this can control your Macs. It works once, and stops when you close this window.")
          .font(.system(size: 13)).foregroundStyle(Color.sail).multilineTextAlignment(.center).frame(width: 290).padding(.top, 14).padding(.bottom, 22)
      } else { Button("Pair Another Device") { joined = nil }.controlSize(.large).foregroundStyle(Color.sail).colorScheme(.dark).padding(.bottom, 60) }
    }
    .foregroundStyle(scheme == .dark ? Color(hex: 0xE3EEF2) : .ink).padding(.top, 48).frame(width: Self.size.width, height: Self.size.height)
    .background { Sea(shore: 434) }
    .ignoresSafeArea()
    .task(id: "\(fleet.isOnline) \(joined ?? "")") {
      fleet.onJoined = { (joined, code) = ($0, nil) }
      guard fleet.isOnline, joined == nil else { return }
      // The Worker forgets a code after ten minutes.
      while !Task.isCancelled {
        (code, isCopied) = (fleet.openInvite()?.text, false)
        try? await Task.sleep(for: .seconds(code == nil ? 2 : 570))
      }
    }
  }

  private func copy() {
    guard let code else { return }
    Clipboard.put(code, isSecret: true)
    isCopied = true
  }

  private static func picture(of code: String) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(code.utf8)
    guard let output = filter.outputImage?.transformed(by: .init(scaleX: 16, y: 16)), let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
    return NSImage(cgImage: image, size: output.extent.size)
  }
}

/// Devices that signed in and wait for a yes. After that their user checks that it came from this Mac.
struct RequestsView: View {
  static let size = CGSize(width: 440, height: 260)
  let fleet: Fleet
  @State private var asked: Approval?

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        if let name = fleet.approved {
          VStack(alignment: .leading, spacing: 10) {
            Text("Now look at “\(name)”").font(.headline)
            Text("It asks whether this Mac let it in. Confirm it there if it shows this code:").fixedSize(horizontal: false, vertical: true)
            Text(fleet.check).font(.system(size: 24, weight: .semibold, design: .monospaced)).textSelection(.enabled)
            Button("Done") { fleet.approved = nil }.controlSize(.large).keyboardShortcut(.defaultAction)
          }
        }
        ForEach(fleet.requests) { request in
          VStack(alignment: .leading, spacing: 10) {
            Text("“\(request.name)” wants to join your devices").font(.headline)
            Text("It could then control your Macs. Approve it only if you just signed in on it yourself.").fixedSize(horizontal: false, vertical: true)
            HStack {
              Button("Decline", role: .destructive) { fleet.decline(request.id) }
              Button("Approve…") { asked = Approval(id: request.id, name: request.name) { fleet.approve(request) } }
            }.controlSize(.large)
          }
        }
      }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(width: Self.size.width, height: Self.size.height)
    .asks(about: $asked)
  }
}
