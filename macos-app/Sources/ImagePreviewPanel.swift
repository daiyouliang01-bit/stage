import Cocoa
import SwiftUI

/// 卡片里的图片（微信消息图、窗口截图缩略图、中转篮图片）点击后放大预览。
/// 独立浮动面板：空间 / 聚焦 / 连排下都能用，不激活 MacStage（避免打断聚焦里的真窗）。
/// Esc / 关闭按钮收起；双击图片或点「用预览打开」交给系统「预览」。
@MainActor
final class ImagePreviewPanel: NSObject, NSWindowDelegate {
  static let shared = ImagePreviewPanel()
  private var panel: NSPanel?

  func show(_ image: NSImage, fileURL: URL? = nil) {
    close()
    // 多屏下优先弹在鼠标所在屏幕（聚焦模式主窗隐藏时 NSScreen.main 常指向内置屏）
    let mouse = NSEvent.mouseLocation
    let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
    let screen = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let toolbarH: CGFloat = 40
    let src = image.size.width > 1 && image.size.height > 1 ? image.size : CGSize(width: 400, height: 300)
    // 缩略图通常很小：最多放大 3 倍，且不超过屏幕 80%
    let scale = min(screen.width * 0.8 / src.width, (screen.height * 0.8 - toolbarH) / src.height, 3.0)
    let w = max(360, src.width * scale)
    let h = max(240, src.height * scale) + toolbarH
    let frame = NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h)

    let p = PreviewNSPanel(
      contentRect: frame,
      styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    p.titlebarAppearsTransparent = true
    p.titleVisibility = .hidden
    p.isMovableByWindowBackground = true
    // 高于顶栏/中转篮（.floating = L3），避免聚焦/连排模式下被周边面板遮挡
    p.level = .modalPanel
    p.isReleasedWhenClosed = false
    p.hidesOnDeactivate = false
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    p.delegate = self
    p.onCancel = { [weak self] in
      self?.close()
    }
    p.contentView = NSHostingView(rootView: ImagePreviewContent(image: image, fileURL: fileURL) { [weak self] in
      self?.close()
    })
    p.orderFrontRegardless()
    p.makeKey()
    panel = p
  }

  func close() {
    let target = panel
    panel = nil
    target?.delegate = nil
    target?.contentView = nil
    target?.orderOut(nil)
  }

  func windowWillClose(_ notification: Notification) {
    close()
  }

  /// 有原文件就打开原文件；缩略图先写到临时目录再打开
  static func openExternally(_ image: NSImage, fileURL: URL?) {
    if let fileURL {
      NSWorkspace.shared.open(fileURL)
      return
    }
    guard let tiff = image.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("MacStage-预览-\(Int(Date().timeIntervalSince1970)).png")
    if (try? png.write(to: url)) != nil {
      NSWorkspace.shared.open(url)
    }
  }
}

/// 非激活面板也要能成为 key，才能收到 Esc
private final class PreviewNSPanel: NSPanel {
  var onCancel: (() -> Void)?
  override var canBecomeKey: Bool { true }
  override func cancelOperation(_ sender: Any?) { onCancel?() }
}

private struct ImagePreviewContent: View {
  let image: NSImage
  let fileURL: URL?
  let onClose: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      Image(nsImage: image)
        .resizable()
        .interpolation(.high)
        .aspectRatio(contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.88))
        .onTapGesture(count: 2) { ImagePreviewPanel.openExternally(image, fileURL: fileURL) }

      HStack(spacing: 8) {
        Text(fileURL == nil ? "双击图片用「预览」打开 · Esc 关闭" : "双击打开原文件 · Esc 关闭")
          .font(.system(size: 11))
          .foregroundColor(.secondary)
        Spacer()
        Button("复制") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.writeObjects([image])
        }
        Button(fileURL == nil ? "用预览打开" : "打开原文件") {
          ImagePreviewPanel.openExternally(image, fileURL: fileURL)
        }
        Button("关闭") { onClose() }
          .keyboardShortcut(.cancelAction)
      }
      .controlSize(.small)
      .padding(.horizontal, 12)
      .frame(height: 40)
    }
  }
}
