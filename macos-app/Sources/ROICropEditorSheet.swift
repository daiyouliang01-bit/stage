import AppKit
import SwiftUI

struct ROICropEditorSheet: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity

  @State private var roi: CropROI = .full
  @State private var dragStartOrigin: CGPoint? = nil
  @State private var resizeStartSize: CGSize? = nil

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let fullImage = store.captureService.snapshotNSImage(for: entity.id)

    VStack(alignment: .leading, spacing: 14) {
      HStack {
        RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 24, cornerRadius: 6)
        VStack(alignment: .leading, spacing: 2) {
          Text("微调「\(entity.name)」空间卡片智能取景框")
            .font(.system(size: 14.5, weight: .semibold))
          Text("拖拽金色选框内部移动区域，拖动右下角手柄缩放范围；空间小卡片将实时高亮呈现框内区域。")
            .font(.system(size: 11))
            .foregroundColor(palette.textSecondary)
        }
        Spacer()
        Button("取消") { store.closeCropEditor() }
      }

      HStack(spacing: 8) {
        Text("快速预设：")
          .font(.system(size: 11.5, weight: .medium))
          .foregroundColor(palette.textSecondary)
        presetButton("智能默认") {
          roi = .full
        }
        presetButton("Antigravity 主会话") { roi = .antigravityMain }
        presetButton("Claude 主会话") { roi = .claudeMain }
        presetButton("微信/聊天右侧") { roi = .wechatChat }
        presetButton("右栏 IDE") { roi = .ideSession }
        presetButton("整窗全景") { roi = .full }
        Spacer()
      }

      ZStack {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .fill(Color.black.opacity(0.86))

        if let img = fullImage {
          let imgAspect = max(0.5, img.size.width / max(1, img.size.height))
          GeometryReader { container in
            let availW = container.size.width
            let availH = container.size.height
            let fitSize: CGSize = {
              if availW / availH > imgAspect {
                return CGSize(width: availH * imgAspect, height: availH)
              } else {
                return CGSize(width: availW, height: availW / imgAspect)
              }
            }()
            let offsetX = (availW - fitSize.width) * 0.5
            let offsetY = (availH - fitSize.height) * 0.5

            ZStack(alignment: .topLeading) {
              Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .frame(width: fitSize.width, height: fitSize.height)

              Color.black.opacity(0.48)
                .frame(width: fitSize.width, height: fitSize.height)
                .mask(
                  ZStack(alignment: .topLeading) {
                    Rectangle().fill(Color.white)
                    Rectangle()
                      .fill(Color.black)
                      .frame(width: roi.width * fitSize.width, height: roi.height * fitSize.height)
                      .offset(x: roi.x * fitSize.width, y: roi.y * fitSize.height)
                  }
                  .compositingGroup()
                  .luminanceToAlpha()
                )
                .allowsHitTesting(false)

              let boxW = roi.width * fitSize.width
              let boxH = roi.height * fitSize.height
              let boxX = roi.x * fitSize.width
              let boxY = roi.y * fitSize.height

              ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                  .strokeBorder(palette.accent, lineWidth: 2)
                  .background(Color.white.opacity(0.03))
                  .contentShape(Rectangle())
                  .gesture(
                    DragGesture()
                      .onChanged { val in
                        if dragStartOrigin == nil {
                          dragStartOrigin = CGPoint(x: roi.x, y: roi.y)
                        }
                        let base = dragStartOrigin ?? CGPoint(x: roi.x, y: roi.y)
                        let dx = val.translation.width / max(1, fitSize.width)
                        let dy = val.translation.height / max(1, fitSize.height)
                        roi = CropROI(x: base.x + dx, y: base.y + dy, width: roi.width, height: roi.height).clamped()
                      }
                      .onEnded { _ in
                        dragStartOrigin = nil
                      }
                  )

                Circle()
                  .fill(palette.accent)
                  .frame(width: 14, height: 14)
                  .overlay(Circle().strokeBorder(Color.black, lineWidth: 1.5))
                  .offset(x: 6, y: 6)
                  .gesture(
                    DragGesture()
                      .onChanged { val in
                        if resizeStartSize == nil {
                          resizeStartSize = CGSize(width: roi.width, height: roi.height)
                        }
                        let base = resizeStartSize ?? CGSize(width: roi.width, height: roi.height)
                        let dw = val.translation.width / max(1, fitSize.width)
                        let dh = val.translation.height / max(1, fitSize.height)
                        roi = CropROI(
                          x: roi.x,
                          y: roi.y,
                          width: min(1.0 - roi.x, max(0.18, base.width + dw)),
                          height: min(1.0 - roi.y, max(0.18, base.height + dh))
                        ).clamped()
                      }
                      .onEnded { _ in
                        resizeStartSize = nil
                      }
                  )
              }
              .frame(width: boxW, height: boxH)
              .offset(x: boxX, y: boxY)
            }
            .offset(x: offsetX, y: offsetY)
          }
          .padding(10)
        } else {
          VStack(spacing: 8) {
            ProgressView()
            Text("正在同步整窗全景画面…")
              .font(.system(size: 12))
              .foregroundColor(.white.opacity(0.7))
          }
        }
      }
      .frame(height: 390)

      HStack {
        Button("重置为系统自动判断") {
          store.saveCropROI(entityId: entity.id, roi: nil)
          store.closeCropEditor()
        }
        Spacer()
        Text(
          String(
            format: "区域：X %.0f%% · Y %.0f%% · 宽 %.0f%% · 高 %.0f%%",
            roi.x * 100, roi.y * 100, roi.width * 100, roi.height * 100
          )
        )
        .font(.system(size: 11, design: .monospaced))
        .foregroundColor(palette.textSecondary)

        Button("保存并应用到空间卡片") {
          store.saveCropROI(entityId: entity.id, roi: roi)
          store.closeCropEditor()
        }
        .buttonStyle(.borderedProminent)
      }
    }
    .padding(18)
    .frame(width: 760, height: 555)
    .onAppear {
      roi = store.effectiveCropROI(for: entity)
    }
  }

  private func presetButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action)
      .font(.system(size: 11, weight: .medium))
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
      .background(Color.primary.opacity(0.08), in: Capsule())
      .buttonStyle(.plain)
  }
}
