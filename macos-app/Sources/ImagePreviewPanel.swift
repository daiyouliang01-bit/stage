import Cocoa
import SwiftUI

@MainActor
final class ImagePreviewPanel: NSObject, NSWindowDelegate {
  static let shared = ImagePreviewPanel()
  private var panel: NSPanel?

  func show(_ image: NSImage, fileURL: URL? = nil) {
    close()
    let mouse = NSEvent.mouseLocation
    let screen = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
      ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let toolbarH: CGFloat = 40
    let src = (image.size.width > 1 && image.size.height > 1) ? image.size : CGSize(width: 400, height: 300)
    let scale = min(screen.width * 0.8 / src.width, (screen.height * 0.8 - toolbarH) / src.height, 3.0)
    let w = max(360, src.width * scale), h = max(240, src.height * scale) + toolbarH
    let frame = NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h)

    let p = PreviewNSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
    p.titlebarAppearsTransparent = true; p.titleVisibility = .hidden; p.isMovableByWindowBackground = true
    p.level = .modalPanel; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    p.delegate = self; p.onCancel = { [weak self] in self?.close() }
    p.contentView = NSHostingView(rootView: ImagePreviewContent(image: image, fileURL: fileURL) { [weak self] in self?.close() })
    p.orderFrontRegardless(); p.makeKey(); panel = p
  }

  func close() {
    let target = panel; panel = nil
    target?.delegate = nil; target?.contentView = nil; target?.orderOut(nil)
  }

  func windowWillClose(_ notification: Notification) { close() }

  static func openExternally(_ image: NSImage, fileURL: URL?) {
    if let fileURL { NSWorkspace.shared.open(fileURL); return }
    guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacStage-预览-\(Int(Date().timeIntervalSince1970)).png")
    if (try? png.write(to: url)) != nil { NSWorkspace.shared.open(url) }
  }
}

private final class PreviewNSPanel: NSPanel {
  var onCancel: (() -> Void)?
  override var canBecomeKey: Bool { true }
  override func cancelOperation(_ sender: Any?) { onCancel?() }
}

private struct ImagePreviewContent: View {
  let image: NSImage; let fileURL: URL?; let onClose: () -> Void
  var body: some View {
    VStack(spacing: 0) {
      Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black.opacity(0.88))
        .onTapGesture(count: 2) { ImagePreviewPanel.openExternally(image, fileURL: fileURL) }
      HStack(spacing: 8) {
        Text(fileURL == nil ? "双击图片用「预览」打开 · Esc 关闭" : "双击打开原文件 · Esc 关闭").font(.system(size: 11)).foregroundColor(.secondary)
        Spacer()
        Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }
        Button(fileURL == nil ? "用预览打开" : "打开原文件") { ImagePreviewPanel.openExternally(image, fileURL: fileURL) }
        Button("关闭") { onClose() }.keyboardShortcut(.cancelAction)
      }.controlSize(.small).padding(.horizontal, 12).frame(height: 40)
    }
  }
}
