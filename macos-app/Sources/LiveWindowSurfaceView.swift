import Cocoa
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct IOSurfaceLayerNSView: NSViewRepresentable {
  let host: WindowVideoSinkLayerHost; let contentsGravity: CALayerContentsGravity; let contentsRect: CGRect
  func makeNSView(context: Context) -> LayerHostNSView {
    let v = LayerHostNSView()
    v.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect)
    host.attach(layer: v.layer ?? CALayer())
    return v
  }
  func updateNSView(_ v: LayerHostNSView, context: Context) {
    v.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect)
    if let layer = v.layer { host.attach(layer: layer) }
  }
}

final class LayerHostNSView: NSView {
  weak var videoHost: WindowVideoSinkLayerHost?
  var targetGravity: CALayerContentsGravity = .resizeAspect
  var targetContentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
  private var lastGravity: CALayerContentsGravity?, lastRect: CGRect?, lastScale: CGFloat = 0
  private weak var lastContents: AnyObject?

  override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
  required init?(coder: NSCoder) { super.init(coder: coder); wantsLayer = true }
  override var wantsUpdateLayer: Bool { true }
  override func makeBackingLayer() -> CALayer {
    let l = CALayer(); l.masksToBounds = true; l.magnificationFilter = .linear; l.minificationFilter = .linear; return l
  }
  func configure(host: WindowVideoSinkLayerHost, gravity: CALayerContentsGravity, contentsRect: CGRect) {
    videoHost = host; targetGravity = gravity; targetContentsRect = contentsRect; wantsLayer = true; applyLayerProps()
  }
  override func layout() { super.layout(); applyLayerProps() }
  override func updateLayer() { applyLayerProps() }

  private func applyLayerProps() {
    guard let layer else { return }
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0, contents = videoHost?.latestContents
    guard lastGravity != targetGravity || lastRect != targetContentsRect || lastScale != scale || lastContents !== contents else { return }
    lastGravity = targetGravity; lastRect = targetContentsRect; lastScale = scale; lastContents = contents
    CATransaction.begin(); CATransaction.setDisableActions(true)
    layer.contentsGravity = targetGravity; layer.contentsRect = targetContentsRect; layer.contentsScale = scale
    if let contents { layer.contents = contents }
    CATransaction.commit()
  }
}

struct LiveWindowSurfaceView: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity; var overrideROI: CropROI? = nil; var compact: Bool = false; var cornerRadius: CGFloat = 18
  var body: some View {
    LiveWindowSurfaceContent(captureService: store.captureService, entity: entity, overrideROI: overrideROI, compact: compact, cornerRadius: cornerRadius)
  }
}

private struct LiveWindowSurfaceContent: View {
  @EnvironmentObject var store: MissionStore
  @ObservedObject var captureService: LiveWindowCaptureService
  let entity: StageEntity; let overrideROI: CropROI?; let compact: Bool; let cornerRadius: CGFloat
  @State private var isDropTargeted = false

  var body: some View {
    let palette = StagePalette(theme: store.theme), authorized = captureService.isAuthorized
    let host = captureService.layerHost(for: entity.id)
    let hasFrame = entity.windowCount > 0 && (captureService.windowSizesByEntityId[entity.id] != nil || host.latestContents != nil)
    let activeROI = (overrideROI ?? store.effectiveCropROI(for: entity)).clamped()
    let uvRect = ((overrideROI == nil && host.usesHardwareSourceRect) || activeROI == .full)
      ? CGRect(x: 0, y: 0, width: 1, height: 1) : LiveWindowCaptureService.computeExactROIRect(roi: activeROI)
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

    ZStack {
      shape.fill(palette.isDark ? Color(red: 0.055, green: 0.062, blue: 0.085) : Color.black.opacity(0.04))
      if hasFrame && authorized {
        IOSurfaceLayerNSView(host: host, contentsGravity: .resize, contentsRect: uvRect).clipShape(shape)
      } else {
        VStack(spacing: 8) {
          RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: compact ? 32 : 42, cornerRadius: 10)
          if !authorized {
            Text("请在「系统设置 → 录屏与系统录音」打开 MacStage 开关，随后点「重载生效」")
              .font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textSecondary).multilineTextAlignment(.center)
            HStack(spacing: 8) {
              pillAction("开启实时取景授权", icon: "camera.viewfinder", fg: palette.isDark ? .black : .white, bg: palette.accent) { store.requestScreenCaptureAuth() }
              pillAction("已开启？重载生效", icon: "arrow.clockwise", fg: palette.textPrimary, bg: palette.inputBg) { store.relaunchApp() }
            }
          } else {
            Text(entity.windowCount > 0 ? "正在同步实时视频流…" : "当前无可见桌面窗口").font(.system(size: 11.5)).foregroundColor(palette.textSecondary)
            Button("切到外部原窗口") { store.explicitActivateEntityApp(entity) }.font(.system(size: 11, weight: .medium)).buttonStyle(.plain).foregroundColor(palette.accent)
          }
        }.padding(16)
      }
      if isDropTargeted {
        shape.strokeBorder(palette.accent, style: StrokeStyle(lineWidth: 2.2, dash: [6, 4])).background(palette.accent.opacity(0.16))
          .overlay(
            Label(entity.kind == .agent ? "松开以向 \(entity.name) 发送路径/文件" : "松开以直接向 \(entity.name) 发送图片/文件", systemImage: "tray.and.arrow.down.fill")
              .font(.system(size: 12, weight: .semibold)).foregroundColor(palette.textPrimary)
              .padding(.horizontal, 14).padding(.vertical, 7).background(palette.cardElevatedBg, in: Capsule())
          )
      }
    }
    .clipShape(shape).overlay(shape.strokeBorder(palette.rimBorder, lineWidth: 1))
    .onDrop(of: [.fileURL, .text], isTargeted: $isDropTargeted) { handleDrop(providers: $0) }
  }

  private func pillAction(_ title: String, icon: String, fg: Color, bg: Color, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label(title, systemImage: icon).font(.system(size: 11, weight: .semibold)).foregroundColor(fg)
        .padding(.horizontal, 11).padding(.vertical, 5).background(bg, in: Capsule())
    }.buttonStyle(.plain)
  }

  private func handleDrop(providers: [NSItemProvider]) -> Bool {
    if let item = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) {
      item.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { raw, _ in
        let url = (raw as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:))
        if let path = url?.path { Task { @MainActor in store.deliverPayloadToEntity(entity: entity, filePath: path, image: nil, text: nil) } }
      }
      return true
    }
    guard let item = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) else { return false }
    item.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { raw, _ in
      guard let text = (raw as? String) ?? (raw as? Data).flatMap({ String(data: $0, encoding: .utf8) }), !text.isEmpty else { return }
      let isFile = text.hasPrefix("/") && FileManager.default.fileExists(atPath: text)
      Task { @MainActor in store.deliverPayloadToEntity(entity: entity, filePath: isFile ? text : nil, image: nil, text: isFile ? nil : text) }
    }
    return true
  }
}
