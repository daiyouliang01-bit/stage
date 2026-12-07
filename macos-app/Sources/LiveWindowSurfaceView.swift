import Cocoa
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct IOSurfaceLayerNSView: NSViewRepresentable {
  let host: WindowVideoSinkLayerHost
  let contentsGravity: CALayerContentsGravity
  let contentsRect: CGRect

  func makeNSView(context: Context) -> LayerHostNSView {
    let view = LayerHostNSView()
    view.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect)
    host.attach(layer: view.layer ?? CALayer())
    return view
  }

  func updateNSView(_ nsView: LayerHostNSView, context: Context) {
    nsView.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect)
    if let layer = nsView.layer {
      host.attach(layer: layer)
    }
  }
}

final class LayerHostNSView: NSView {
  weak var videoHost: WindowVideoSinkLayerHost?
  var targetGravity: CALayerContentsGravity = .resizeAspect
  var targetContentsRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    self.wantsLayer = true
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    self.wantsLayer = true
  }

  override var wantsUpdateLayer: Bool { true }

  override func makeBackingLayer() -> CALayer {
    let layer = CALayer()
    layer.masksToBounds = true
    return layer
  }

  func configure(host: WindowVideoSinkLayerHost, gravity: CALayerContentsGravity, contentsRect: CGRect) {
    self.videoHost = host
    self.targetGravity = gravity
    self.targetContentsRect = contentsRect
    self.wantsLayer = true
    applyLayerProps()
  }

  override func layout() {
    super.layout()
    applyLayerProps()
  }

  override func updateLayer() {
    applyLayerProps()
  }

  private func applyLayerProps() {
    guard let layer = self.layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.contentsGravity = targetGravity
    layer.contentsRect = targetContentsRect
    layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    layer.masksToBounds = true
    layer.magnificationFilter = .linear
    layer.minificationFilter = .linear
    if let c = videoHost?.latestContents {
      layer.contents = c
    }
    CATransaction.commit()
  }
}

struct LiveWindowSurfaceView: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  var overrideROI: CropROI? = nil
  var compact: Bool = false
  var cornerRadius: CGFloat = 18

  @State private var isDropTargeted = false

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let authorized = store.captureService.isAuthorized
    let host = store.captureService.layerHost(for: entity.id)
    let hasWindowFrame = entity.windowCount > 0
      && (store.captureService.windowSizesByEntityId[entity.id] != nil || host.latestContents != nil)

    let activeROI = (overrideROI ?? store.effectiveCropROI(for: entity)).clamped()
    let uvRect: CGRect = {
      if overrideROI == nil && host.usesHardwareSourceRect {
        return CGRect(x: 0, y: 0, width: 1, height: 1)
      }
      if activeROI != .full {
        return LiveWindowCaptureService.computeExactROIRect(roi: activeROI)
      }
      return CGRect(x: 0, y: 0, width: 1, height: 1)
    }()

    ZStack {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(palette.isDark ? Color(red: 0.055, green: 0.062, blue: 0.085) : Color.black.opacity(0.04))

      if hasWindowFrame && authorized {
        IOSurfaceLayerNSView(
          host: host,
          contentsGravity: .resize,
          contentsRect: uvRect
        )
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
      } else {
        emptySurfacePrompt(palette: palette, authorized: authorized)
      }

      if isDropTargeted {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
          .strokeBorder(palette.accent, style: StrokeStyle(lineWidth: 2.2, dash: [6, 4]))
          .background(palette.accent.opacity(0.16))
          .overlay(
            Label(
              entity.kind == .agent
                ? "松开以向 \(entity.name) 发送路径/文件"
                : "松开以直接向 \(entity.name) 发送图片/文件",
              systemImage: "tray.and.arrow.down.fill"
            )
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(palette.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(palette.cardElevatedBg, in: Capsule())
          )
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .strokeBorder(palette.rimBorder, lineWidth: 1)
    )
    .onDrop(of: [.fileURL, .text], isTargeted: $isDropTargeted) { providers in
      handleDrop(providers: providers)
    }
  }

  @ViewBuilder
  private func emptySurfacePrompt(palette: StagePalette, authorized: Bool) -> some View {
    VStack(spacing: 8) {
      RealAppIconView(
        appPath: entity.appPath,
        bundleId: entity.bundleId,
        fallbackName: entity.name,
        size: compact ? 32 : 42,
        cornerRadius: 10
      )
      if !authorized {
        Text("请在「系统设置 → 录屏与系统录音」打开 MacStage 开关，随后点「重载生效」")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundColor(palette.textSecondary)
          .multilineTextAlignment(.center)
        HStack(spacing: 8) {
          Button {
            store.requestScreenCaptureAuth()
          } label: {
            Label("开启实时取景授权", systemImage: "camera.viewfinder")
              .font(.system(size: 11, weight: .semibold))
              .foregroundColor(palette.isDark ? Color.black : Color.white)
              .padding(.horizontal, 12)
              .padding(.vertical, 5)
              .background(palette.accent, in: Capsule())
          }
          .buttonStyle(.plain)

          Button {
            store.relaunchApp()
          } label: {
            Label("已开启？重载生效", systemImage: "arrow.clockwise")
              .font(.system(size: 11, weight: .medium))
              .foregroundColor(palette.textPrimary)
              .padding(.horizontal, 11)
              .padding(.vertical, 5)
              .background(palette.inputBg, in: Capsule())
          }
          .buttonStyle(.plain)
        }
      } else {
        Text(entity.windowCount > 0 ? "正在同步实时视频流…" : "当前无可见桌面窗口")
          .font(.system(size: 11.5))
          .foregroundColor(palette.textSecondary)
        Button("切到外部原窗口") {
          store.explicitActivateEntityApp(entity)
        }
        .font(.system(size: 11, weight: .medium))
        .buttonStyle(.plain)
        .foregroundColor(palette.accent)
      }
    }
    .padding(16)
  }

  private func handleDrop(providers: [NSItemProvider]) -> Bool {
    if let item = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) {
      item.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { raw, _ in
        var fileURL: URL?
        if let data = raw as? Data {
          fileURL = URL(dataRepresentation: data, relativeTo: nil)
        } else if let url = raw as? URL {
          fileURL = url
        } else if let str = raw as? String {
          fileURL = URL(string: str)
        }
        if let path = fileURL?.path {
          Task { @MainActor in
            store.deliverPayloadToEntity(entity: entity, filePath: path, image: nil, text: nil)
          }
        }
      }
      return true
    }

    if let textItem = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) {
      textItem.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { raw, _ in
        let text: String? = (raw as? String) ?? (raw as? Data).flatMap { String(data: $0, encoding: .utf8) }
        if let text, !text.isEmpty {
          Task { @MainActor in
            if text.hasPrefix("/"), FileManager.default.fileExists(atPath: text) {
              store.deliverPayloadToEntity(entity: entity, filePath: text, image: nil, text: nil)
            } else {
              store.deliverPayloadToEntity(entity: entity, filePath: nil, image: nil, text: text)
            }
          }
        }
      }
      return true
    }

    return false
  }
}
