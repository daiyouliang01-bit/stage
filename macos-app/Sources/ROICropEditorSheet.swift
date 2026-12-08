import AppKit
import SwiftUI

struct ROICropEditorSheet: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  var body: some View { ROICropEditorContent(entity: entity, captureService: store.captureService) }
}

private struct ROICropEditorContent: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  @ObservedObject var captureService: LiveWindowCaptureService
  @State private var roi: CropROI = .full; @State private var dragStartOrigin: CGPoint? = nil; @State private var resizeStartSize: CGSize? = nil

  private static let presets: [(label: String, roi: CropROI)] = [
    ("智能默认", .full), ("Antigravity 主会话", .antigravityMain), ("Claude 主会话", .claudeMain),
    ("微信/聊天右侧", .wechatChat), ("右栏 IDE", .ideSession), ("整窗全景", .full),
  ]

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 24, cornerRadius: 6)
        VStack(alignment: .leading, spacing: 2) {
          Text("微调「\(entity.name)」空间卡片智能取景框").font(.system(size: 14.5, weight: .semibold))
          Text("拖拽金色选框内部移动区域，拖动右下角手柄缩放范围；空间小卡片将实时高亮呈现框内区域。").font(.system(size: 11)).foregroundColor(palette.textSecondary)
        }
        Spacer()
        Button("取消") { store.closeCropEditor() }
      }

      HStack(spacing: 8) {
        Text("快速预设：").font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textSecondary)
        ForEach(Self.presets, id: \.label) { preset in
          Button(preset.label) { roi = preset.roi }
            .stagePill(fg: .primary, bg: Color.primary.opacity(0.08), size: 11, hPad: 10, vPad: 5).buttonStyle(.plain)
        }
        Spacer()
      }

      ZStack {
        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.86))
        if let img = captureService.snapshotNSImage(for: entity.id) {
          cropCanvas(img: img, palette: palette).padding(10)
        } else {
          VStack(spacing: 8) { ProgressView(); Text("正在同步整窗全景画面…").font(.system(size: 12)).foregroundColor(.white.opacity(0.7)) }
        }
      }.frame(height: 390)

      HStack {
        Button("重置为系统自动判断") { store.saveCropROI(entityId: entity.id, roi: nil); store.closeCropEditor() }
        Spacer()
        Text(String(format: "区域：X %.0f%% · Y %.0f%% · 宽 %.0f%% · 高 %.0f%%", roi.x * 100, roi.y * 100, roi.width * 100, roi.height * 100))
          .font(.system(size: 11, design: .monospaced)).foregroundColor(palette.textSecondary)
        Button("保存并应用到空间卡片") { store.saveCropROI(entityId: entity.id, roi: roi); store.closeCropEditor() }
          .buttonStyle(.borderedProminent)
      }
    }
    .padding(18).frame(width: 760, height: 555)
    .onAppear { roi = store.effectiveCropROI(for: entity) }
  }

  private func cropCanvas(img: NSImage, palette: StagePalette) -> some View {
    let aspect = max(0.5, img.size.width / max(1, img.size.height))
    return GeometryReader { geo in
      let availW = max(1, geo.size.width), availH = max(1, geo.size.height)
      let fit = (availW / availH > aspect) ? CGSize(width: availH * aspect, height: availH) : CGSize(width: availW, height: availW / aspect)
      let boxW = roi.width * fit.width, boxH = roi.height * fit.height, boxX = roi.x * fit.width, boxY = roi.y * fit.height

      ZStack(alignment: .topLeading) {
        Image(nsImage: img).resizable().interpolation(.high).frame(width: fit.width, height: fit.height)
        Color.black.opacity(0.48).frame(width: fit.width, height: fit.height)
          .mask(ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.white)
            Rectangle().fill(Color.black).frame(width: boxW, height: boxH).offset(x: boxX, y: boxY)
          }.compositingGroup().luminanceToAlpha())
          .allowsHitTesting(false)

        ZStack(alignment: .bottomTrailing) {
          RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(palette.accent, lineWidth: 2)
            .background(Color.white.opacity(0.03)).contentShape(Rectangle())
            .gesture(DragGesture()
              .onChanged { val in
                let base = dragStartOrigin ?? CGPoint(x: roi.x, y: roi.y); dragStartOrigin = base
                roi = CropROI(x: base.x + val.translation.width / max(1, fit.width), y: base.y + val.translation.height / max(1, fit.height), width: roi.width, height: roi.height).clamped()
              }
              .onEnded { _ in dragStartOrigin = nil })
          Circle().fill(palette.accent).frame(width: 14, height: 14)
            .overlay(Circle().strokeBorder(Color.black, lineWidth: 1.5)).offset(x: 6, y: 6)
            .gesture(DragGesture()
              .onChanged { val in
                let base = resizeStartSize ?? CGSize(width: roi.width, height: roi.height); resizeStartSize = base
                roi = CropROI(
                  x: roi.x, y: roi.y,
                  width: min(1 - roi.x, max(0.18, base.width + val.translation.width / max(1, fit.width))),
                  height: min(1 - roi.y, max(0.18, base.height + val.translation.height / max(1, fit.height)))
                ).clamped()
              }
              .onEnded { _ in resizeStartSize = nil })
        }
        .frame(width: boxW, height: boxH).offset(x: boxX, y: boxY)
      }
      .offset(x: (availW - fit.width) * 0.5, y: (availH - fit.height) * 0.5)
    }
  }
}
