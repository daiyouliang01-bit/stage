import SwiftUI
import UniformTypeIdentifiers

struct SpatialStageView: View {
  @EnvironmentObject var store: MissionStore
  /// 入场动画：从聚焦/连排切回空间时卡片依次浮现
  @State private var appeared = false

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let visible = store.spatialVisibleEntities()

    VStack(spacing: 0) {
      GeometryReader { barGeo in
        let tickerW = max(200, min(960, barGeo.size.width - 310))
        HStack(spacing: 12) {
          // Spatial global display toggle: OMP-style Native Digest vs Live Stream Preview
          HStack(spacing: 2) {
            ForEach(SpatialCardDisplayStyle.allCases, id: \.self) { style in
              let active = store.spatialDisplayStyle == style
              Button {
                if store.spatialDisplayStyle != style {
                  store.toggleSpatialDisplayStyle()
                }
              } label: {
                HStack(spacing: 4) {
                  Image(systemName: style == .nativeDigest ? "doc.plaintext" : "sparkles.tv")
                    .font(.system(size: 10))
                  Text(style.title)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                }
                .foregroundColor(active ? (palette.isDark ? Color.black : Color.white) : palette.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(active ? palette.accent : Color.clear))
              }
              .buttonStyle(.plain)
            }
          }
          .padding(2.5)
          .background(palette.cardElevatedBg, in: Capsule())
          .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 1))
          .fixedSize()

          Spacer(minLength: 8)
          AgentTickerView(fixedWidth: tickerW, height: 28, fontSize: 13.5)
          Spacer(minLength: 8)

          Button {
            store.setSpatialAutoArrange(!store.spatialAutoArrange)
          } label: {
            let on = store.spatialAutoArrange
            Label(on ? "自动排布" : "手动布局", systemImage: on ? "rectangle.3.group.fill" : "hand.draw")
              .font(.system(size: 11, weight: .medium))
              .foregroundColor(on ? (palette.isDark ? Color.black : Color.white) : palette.textPrimary)
              .padding(.horizontal, 10)
              .padding(.vertical, 4)
              .background(on ? palette.accent : palette.cardElevatedBg, in: Capsule())
              .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .fixedSize()
          .help("自动排布：按窗口宽度自动分列。拖动标题栏或右下角缩放会切到手动布局；单击卡片放大操作，双击进入聚焦")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
      }
      .frame(height: 30)
      .padding(.horizontal, 18)
      .padding(.vertical, 4)

      GeometryReader { geo in
        let auto = store.spatialAutoArrange
        let rects = auto ? store.autoLayoutRects(containerWidth: geo.size.width) : store.spatialRects
        ScrollView(auto ? [.vertical] : [.horizontal, .vertical], showsIndicators: true) {
          ZStack(alignment: .topLeading) {
            Color.clear
              .frame(
                width: auto ? geo.size.width : max(geo.size.width, maxRightExtent(for: visible, rects: rects)),
                height: max(geo.size.height - 24, maxBottomExtent(for: visible, rects: rects))
              )

            ForEach(visible) { entity in
              let rect = rects[entity.id] ?? SpatialRect(x: 32, y: 24, width: 450, height: 370)
              let zIdx = Double(store.spatialZOrder.firstIndex(of: entity.id) ?? 0)
              let order = Double(visible.firstIndex(where: { $0.id == entity.id }) ?? 0)
              SpatialFloatingCard(entity: entity, rect: rect, appeared: appeared, appearOrder: order)
                .zIndex(zIdx)
            }
          }
          .animation(.spring(response: 0.38, dampingFraction: 0.86), value: rects)
          .padding(.bottom, 24)
        }
        .onAppear {
          store.spatialContainerWidth = geo.size.width
          DispatchQueue.main.async { appeared = true }
        }
        .onDisappear { appeared = false }
        .onChange(of: geo.size.width) { _, w in store.spatialContainerWidth = w }
      }
    }
    .overlay {
      if let peekId = store.spatialPeekEntityId {
        // 真实窗口已借到屏幕中央、压在 MacStage 之上；这层遮罩只负责压暗背景和点击收回
        ZStack(alignment: .bottom) {
          Color.black.opacity(0.38)
            .contentShape(Rectangle())
            .onTapGesture { store.closeSpatialPeek() }
          Text("正在放大 \(store.entities.first(where: { $0.id == peekId })?.name ?? "") · 点空白处收回 · 双击卡片进入聚焦")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(.white.opacity(0.92))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.55), in: Capsule())
            .padding(.bottom, 18)
            .allowsHitTesting(false)
        }
        .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.18), value: store.spatialPeekEntityId)
  }

  private func maxRightExtent(for items: [StageEntity], rects: [String: SpatialRect]) -> Double {
    items.compactMap { rects[$0.id] }.map { $0.x + $0.width + 48 }.max() ?? 1420
  }

  private func maxBottomExtent(for items: [StageEntity], rects: [String: SpatialRect]) -> Double {
    items.compactMap { rects[$0.id] }.map { $0.y + $0.height + 48 }.max() ?? 800
  }
}

private struct SpatialFloatingCard: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  let rect: SpatialRect
  var appeared: Bool = true
  var appearOrder: Double = 0

  @State private var dragStartOrigin: CGPoint? = nil
  @State private var dragOffset: CGSize = .zero
  @State private var resizeStartWidth: Double? = nil
  @State private var resizeWidthDelta: Double = 0

  private let headerHeight: Double = 30.0
  private let composerHeight: Double = 34.0

  private func snapHalf(_ v: Double) -> Double {
    (v * 2.0).rounded() / 2.0
  }

  /// 单击：把真实窗口放大到屏幕中央操作；双击：进入聚焦。双击优先，单击在双击间隔后触发
  private var peekOrFocusTap: some Gesture {
    TapGesture(count: 2)
      .onEnded { store.enterTrueWindowStage(entity.id) }
      .exclusively(before: TapGesture(count: 1).onEnded { store.openSpatialPeek(entity.id) })
  }

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let isSelected = store.activeEntityId == entity.id
    let isLive = store.isSpatialCardLive(entity.id)
    let roiAspect = store.effectiveROIAspect(for: entity)

    let isResizing = (resizeStartWidth != nil)
    let collapsed = store.spatialCollapsedIds.contains(entity.id)
    let vpW: Double = isResizing
      ? snapHalf(clampW((resizeStartWidth ?? rect.width) + resizeWidthDelta))
      : snapHalf(clampW(rect.width))
    let vpH: Double = isResizing
      ? snapHalf(min(740.0, max(190.0, (vpW / roiAspect).rounded())))
      : snapHalf(max(160.0, rect.height - headerHeight - composerHeight))
    let totalW = vpW
    let totalH = collapsed ? headerHeight : snapHalf(vpH + headerHeight + composerHeight)
    let curX = snapHalf(max(12.0, rect.x + dragOffset.width))
    let curY = snapHalf(max(12.0, rect.y + dragOffset.height))

    VStack(spacing: 0) {
      // Top independent chrome bar (never overlaps conversation lines)
      HStack(spacing: 6) {
          CardTrafficLights(
            canClose: entity.windowCount > 0,
            collapsed: collapsed,
            onClose: { store.closeEntityWindow(entity) },
            onMinimize: { store.toggleCollapseEntityCard(entity) },
            onZoom: { store.enterTrueWindowStage(entity.id) }
          )
          .padding(.trailing, 2)
          RealAppIconView(
            appPath: entity.appPath,
            bundleId: entity.bundleId,
            fallbackName: entity.name,
            size: 17,
            cornerRadius: 4.5
          )
          Text(entity.name)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundColor(palette.textPrimary)

          if let badge = entity.windowBadge, !badge.isEmpty {
            Text(badge)
              .font(.system(size: 9.5, weight: .medium))
              .foregroundColor(palette.accent)
              .lineLimit(1)
          }

          if entity.isRunning {
            Circle()
              .fill(entity.isStreaming ? palette.accent : palette.liveGreen)
              .frame(width: 6, height: 6)
          }
          if entity.unreadCount > 0 {
            Text("\(entity.unreadCount)")
              .font(.system(size: 9, weight: .bold))
              .foregroundColor(.white)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(palette.urgentAmber, in: Capsule())
          }

          if store.customCropROIs[entity.id] != nil {
            Button {
              store.saveCropROI(entityId: entity.id, roi: nil)
            } label: {
              HStack(spacing: 2) {
                Text("自定景框")
                Image(systemName: "xmark")
                  .font(.system(size: 8, weight: .bold))
              }
              .font(.system(size: 9.5, weight: .medium))
              .foregroundColor(palette.accent)
              .padding(.horizontal, 6)
              .padding(.vertical, 1.5)
              .background(palette.accentSoft, in: Capsule())
            }
            .buttonStyle(.plain)
            .help("点击恢复自动完整景框")
          }

          Spacer()

          if entity.windowCount > 0 {
            Button {
              store.toggleSingleCardLiveMode(entity.id)
            } label: {
              Image(systemName: isLive ? "doc.plaintext" : "sparkles.tv")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(isLive ? palette.accent : palette.textSecondary)
                .padding(4.5)
                .background(palette.inputBg, in: Circle())
            }
            .buttonStyle(.plain)
            .help(isLive ? "切回原生会话卡" : "预览实时桌面画面")
          }

          if entity.windowCount > 0 || entity.kind == .desktopApp {
            Button {
              store.openCropEditor(entity.id)
            } label: {
              Image(systemName: "crop")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(palette.textSecondary)
                .padding(4.5)
                .background(palette.inputBg, in: Circle())
            }
            .buttonStyle(.plain)
            .help("微调取景范围")
          }

          Button {
            store.enterTrueWindowStage(entity.id)
          } label: {
            HStack(spacing: 3) {
              Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 9.5, weight: .semibold))
              Text("真窗")
                .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundColor(palette.accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(palette.accentSoft, in: Capsule())
          }
          .buttonStyle(.plain)
          .help("在 MacStage 真窗舞台中原生操作此应用")
        }
        .padding(.horizontal, 10)
        .frame(width: totalW, height: headerHeight)
        .background(palette.isDark ? Color(red: 0.09, green: 0.10, blue: 0.14) : Color(red: 0.96, green: 0.95, blue: 0.93))
        .contentShape(Rectangle())
        .gesture(peekOrFocusTap)
        .gesture(
          DragGesture()
            .onChanged { value in
              if dragStartOrigin == nil {
                store.setCardInteracting(true)
                store.selectEntity(entity.id)
                dragStartOrigin = CGPoint(x: rect.x, y: rect.y)
              }
              dragOffset = value.translation
            }
            .onEnded { value in
              let origin = dragStartOrigin ?? CGPoint(x: rect.x, y: rect.y)
              let next = SpatialRect(
                x: max(12, origin.x + value.translation.width),
                y: max(12, origin.y + value.translation.height),
                width: totalW,
                height: totalH
              )
              dragStartOrigin = nil
              dragOffset = .zero
              store.leaveAutoArrangeForManualEdit()
              store.updateSpatialRect(entity.id, rect: next, persist: true)
              store.setCardInteracting(false)
            }
        )

      if !collapsed {
      Divider().overlay(palette.rimBorder.opacity(0.75))

      ZStack(alignment: .bottomTrailing) {
        if isLive && entity.windowCount > 0 {
          ZStack(alignment: .bottomLeading) {
            LiveWindowSurfaceView(
              entity: entity,
              compact: true,
              cornerRadius: 0
            )
            .frame(width: vpW, height: vpH)

            HStack(spacing: 4) {
              Image(systemName: "hand.tap.fill")
                .font(.system(size: 9))
              Text("单击放大操作 · 双击进入聚焦")
                .font(.system(size: 9.5, weight: .medium))
            }
            .foregroundColor(.white.opacity(0.92))
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color.black.opacity(0.55), in: Capsule())
            .padding(8)
            .allowsHitTesting(false)
          }
          .frame(width: vpW, height: vpH)
        } else {
          EntityCardContentView(entity: entity, hideExpandButton: false) {
            store.openSpatialPeek(entity.id)
          }
          .frame(width: vpW, height: vpH)
        }

        Image(systemName: "arrow.up.left.and.down.right")
          .font(.system(size: 8.5, weight: .bold))
          .foregroundColor(.white.opacity(0.88))
          .padding(5)
          .background(Color.black.opacity(0.55), in: Circle())
          .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
          .padding(6)
        .help("拖拽按景框比例缩放卡片")
        .gesture(
          DragGesture()
            .onChanged { value in
              if resizeStartWidth == nil {
                store.setCardInteracting(true)
                store.selectEntity(entity.id)
                resizeStartWidth = totalW
              }
              resizeWidthDelta = value.translation.width + value.translation.height * 0.45
            }
            .onEnded { value in
              let baseW = resizeStartWidth ?? totalW
              let delta = value.translation.width + value.translation.height * 0.45
              let endW = clampW(baseW + delta)
              let endVpH = min(740.0, max(190.0, (endW / roiAspect).rounded()))
              let finalW = clampW(endVpH * roiAspect)
              let next = SpatialRect(
                x: rect.x,
                y: rect.y,
                width: finalW,
                height: endVpH + headerHeight + composerHeight
              )
              resizeStartWidth = nil
              resizeWidthDelta = 0
              store.leaveAutoArrangeForManualEdit()
              store.updateSpatialRect(entity.id, rect: next, persist: true)
              store.setCardInteracting(false)
            }
        )
      }
      .frame(width: vpW, height: vpH)
      .contentShape(Rectangle())
      .gesture(peekOrFocusTap)

      Divider().overlay(palette.rimBorder.opacity(0.65))

      SpatialCardInlineComposer(entity: entity)
        .frame(width: vpW, height: composerHeight)
      }
    }
    .frame(width: totalW, height: totalH)
    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    .background(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(palette.isDark ? Color(red: 0.06, green: 0.068, blue: 0.095) : Color(red: 0.94, green: 0.93, blue: 0.90))
        .shadow(color: Color.black.opacity(palette.isDark ? 0.40 : 0.10), radius: isSelected ? 22 : 12, y: 8)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .strokeBorder(isSelected ? palette.accent.opacity(0.78) : palette.rimBorder, lineWidth: isSelected ? 1.5 : 1)
    )
    .scaleEffect(appeared ? 1 : 0.94)
    .opacity(appeared ? 1 : 0)
    .animation(.spring(response: 0.42, dampingFraction: 0.82).delay(min(0.3, appearOrder * 0.025)), value: appeared)
    .offset(x: curX, y: curY)
  }

  private func clampW(_ w: Double) -> Double { min(1120, max(300, w)) }
}

/// 卡片左上角的红黄绿三键，行为对应 macOS 窗口：关闭真实窗口 / 收起卡片并最小化 / 进入真窗舞台。
/// 悬停时显示符号，与系统一致。
private struct CardTrafficLights: View {
  let canClose: Bool
  let collapsed: Bool
  let onClose: () -> Void
  let onMinimize: () -> Void
  let onZoom: () -> Void
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 6.5) {
      light(Color(red: 1.0, green: 0.37, blue: 0.34), glyph: "xmark", enabled: canClose, help: "关闭该 App 的窗口", action: onClose)
      light(Color(red: 1.0, green: 0.74, blue: 0.18), glyph: collapsed ? "plus" : "minus", enabled: true, help: collapsed ? "展开卡片并还原窗口" : "收起卡片并最小化窗口", action: onMinimize)
      light(Color(red: 0.16, green: 0.79, blue: 0.25), glyph: "arrow.up.left.and.arrow.down.right", enabled: true, help: "进入真窗舞台（最大化操作）", action: onZoom)
    }
    .onHover { hovering = $0 }
  }

  private func light(_ color: Color, glyph: String, enabled: Bool, help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      ZStack {
        Circle()
          .fill(enabled ? color : Color.gray.opacity(0.35))
          .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
        if hovering && enabled {
          Image(systemName: glyph)
            .font(.system(size: 6.5, weight: .heavy))
            .foregroundColor(Color.black.opacity(0.58))
        }
      }
      .frame(width: 12, height: 12)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(!enabled)
    .help(help)
  }
}

private struct SpatialCardInlineComposer: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  @State private var draft = ""

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let keyStyle = store.sendKeyStyle(for: entity.id)
    let canSend = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

    HStack(spacing: 6) {
      TextField("回复 \(entity.name)…", text: $draft)
        .textFieldStyle(.plain)
        .font(.system(size: 11.5))
        .foregroundColor(palette.textPrimary)
        .onSubmit {
          submit()
        }

      Button {
        store.cycleSendKeyStyle(for: entity.id)
      } label: {
        Text(keyStyle.shortLabel)
          .font(.system(size: 9.5, weight: .medium, design: .monospaced))
          .foregroundColor(palette.textSecondary)
          .padding(.horizontal, 6)
          .padding(.vertical, 2.5)
          .background(palette.inputBg, in: Capsule())
      }
      .buttonStyle(.plain)
      .help("切换发送快捷键")

      Button(action: submit) {
        Image(systemName: "paperplane.fill")
          .font(.system(size: 10, weight: .semibold))
          .foregroundColor(palette.isDark ? .black : .white)
          .padding(5)
          .background(canSend ? palette.accent : palette.textMuted, in: Circle())
      }
      .buttonStyle(.plain)
      .disabled(!canSend)
    }
    .padding(.horizontal, 10)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(palette.isDark ? Color(red: 0.085, green: 0.095, blue: 0.13) : Color(red: 0.955, green: 0.948, blue: 0.928))
  }

  private func submit() {
    let txt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !txt.isEmpty else { return }
    draft = ""
    store.sendMessage(to: entity, text: txt, autoActivate: false)
  }
}

struct EntityCardContentView: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  var hideExpandButton: Bool = false
  let onTap: () -> Void

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let sessionSnap = store.transcriptService.snapshot(for: entity.id)
    let appSnap = store.appCardService.snapshot(for: entity.id)
    let digest = store.digestService.digest(for: entity.id)
    let storedMsgs = store.messages(for: entity)
    let isCliLike = (entity.kind == .agent && entity.windowCount == 0)

    let activeSession = sessionSnap?.availableSessions.first(where: { $0.id == sessionSnap?.activeSessionId })
      ?? sessionSnap?.availableSessions.first

    let headerIconName: String = {
      if let appSnap {
        switch appSnap.flavor {
        case .finder: return "folder.fill"
        case .terminal: return "terminal.fill"
        case .systemSettings: return "gearshape.fill"
        case .notes: return "note.text"
        case .flclash: return "bolt.shield.fill"
        case .genericApp: return "macwindow"
        }
      }
      if isCliLike { return "terminal.fill" }
      return entity.kind == .agent ? "sparkles" : "bubble.left.and.bubble.right.fill"
    }()

    VStack(alignment: .leading, spacing: 0) {
      // Sub-header: live session/app title + multi-session switcher + true-window entry button
      HStack(spacing: 6) {
        Image(systemName: headerIconName)
          .font(.system(size: 10.5))
          .foregroundColor(palette.accent)

        if let snap = sessionSnap, snap.availableSessions.count > 1 {
          Menu {
            ForEach(snap.availableSessions) { sess in
              Button {
                store.transcriptService.selectSession(for: entity.id, sessionId: sess.id)
              } label: {
                HStack {
                  Text(sess.title)
                  if sess.id == snap.activeSessionId {
                    Image(systemName: "checkmark")
                  }
                }
              }
            }
          } label: {
            HStack(spacing: 4) {
              Text(activeSession?.title ?? entity.windowTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(palette.textPrimary)
                .lineLimit(1)
              Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundColor(palette.textSecondary)
            }
          }
          .menuStyle(.borderlessButton)
          .fixedSize(horizontal: false, vertical: true)
        } else {
          Text(activeSession?.title ?? appSnap?.headerTitle ?? digest?.headerTitle ?? (isCliLike ? "\(entity.name) · 本地终端代理" : entity.summary))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(palette.textPrimary)
            .lineLimit(1)
        }

        Spacer(minLength: 4)

        if let snap = sessionSnap, !snap.turns.isEmpty {
          Text("\(snap.turns.count) 条")
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundColor(palette.textMuted)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.inputBg, in: Capsule())
        } else if let appSnap, appSnap.flavor == .finder {
          Text("\(appSnap.files.count) 项")
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundColor(palette.textMuted)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.inputBg, in: Capsule())
        }

        if !hideExpandButton && entity.windowCount > 0 {
          Button {
            onTap()
          } label: {
            HStack(spacing: 3) {
              Text("真窗操控")
              Image(systemName: "arrow.up.right")
                .font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 9.5, weight: .medium))
            .foregroundColor(palette.accent)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(palette.accentSoft, in: Capsule())
          }
          .buttonStyle(.plain)
        } else if isCliLike {
          Text("直连就绪")
            .font(.system(size: 9.5, weight: .medium))
            .foregroundColor(palette.liveGreen)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 7)

      Divider().overlay(palette.rimBorder.opacity(0.6))

      ScrollViewReader { proxy in
        ScrollView(.vertical, showsIndicators: true) {
          VStack(alignment: .leading, spacing: 9) {
            if let snap = sessionSnap {
              if !snap.turns.isEmpty {
                // 卡片只看得到最近几轮：只渲染最后 24 轮，长会话（60+ 轮 Markdown）不再拖慢首次渲染和模式切换
                ForEach(snap.turns.suffix(24)) { turn in
                  sessionTurnView(turn: turn, palette: palette)
                }
              } else {
                VStack(alignment: .leading, spacing: 6) {
                  Text(activeSession?.title ?? entity.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(palette.textPrimary)
                  Text("当前选中会话暂无最终回复记录，可切换上方会话或直接在下方输入对话。")
                    .font(.system(size: 11))
                    .foregroundColor(palette.textSecondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
              }
            } else if let appSnap {
              nativeAppCardBody(appSnap: appSnap, entity: entity, palette: palette)
            } else if let digest, !digest.items.isEmpty {
              ForEach(digest.items) { line in
                digestRowView(line: line, palette: palette)
              }
              if digest.hasVisualMediaHint, let thumb = digest.previewThumbnail {
                HStack {
                  Spacer()
                  Image(nsImage: thumb)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.rimBorder, lineWidth: 1))
                    .contentShape(Rectangle())
                    .highPriorityGesture(TapGesture().onEnded { ImagePreviewPanel.shared.show(thumb) })
                    .help("点击放大")
                  Spacer()
                }
                .padding(.top, 4)
              }
            } else if !storedMsgs.isEmpty && (entity.windowCount == 0 || entity.kind != .agent) {
              ForEach(storedMsgs.suffix(30)) { msg in
                let isMine = (msg.role == "user" || msg.role == "me")
                VStack(alignment: isMine ? .trailing : .leading, spacing: 2.5) {
                  HStack(spacing: 5) {
                    Text(isMine ? "› \(msg.author)" : "‹ \(msg.author)")
                      .font(.system(size: 10, weight: .semibold, design: .monospaced))
                      .foregroundColor(isMine ? palette.accent : palette.liveGreen)
                    Text(msg.timeLabel)
                      .font(.system(size: 9, design: .monospaced))
                      .foregroundColor(palette.textMuted)
                  }
                  Text(msg.text)
                    .font(.system(size: 11.5))
                    .foregroundColor(palette.textPrimary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(isMine ? palette.accentSoft : palette.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .frame(maxWidth: .infinity, alignment: isMine ? .trailing : .leading)
              }
            } else if let thumb = digest?.previewThumbnail {
              Image(nsImage: thumb)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
                .highPriorityGesture(TapGesture().onEnded { ImagePreviewPanel.shared.show(thumb) })
                .help("点击放大")
            } else {
              VStack(alignment: .leading, spacing: 6) {
                Text(entity.windowTitle.isEmpty ? "\(entity.name) 就绪" : entity.windowTitle)
                  .font(.system(size: 12, weight: .medium))
                  .foregroundColor(palette.textPrimary)
                Text(entity.windowCount > 0 ? "正在装载内容，或点击右上「真窗操控」在真实窗口内直接操作。" : "本地终端直连就绪，可在下方直接下发指令。")
                  .font(.system(size: 11))
                  .foregroundColor(palette.textSecondary)
              }
              .padding(10)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
            }

            Color.clear
              .frame(height: 1)
              .id("bottom-anchor")
          }
          .padding(11)
        }
        // 顶部渐隐：滚动到底时第一行半截切口不再生硬（用顶部纯色渐变 overlay 替代整树 .mask 离屏渲染）
        .overlay(alignment: .top) {
          let bg = palette.isDark ? Color(red: 0.055, green: 0.062, blue: 0.088) : Color(red: 0.945, green: 0.938, blue: 0.915)
          LinearGradient(colors: [bg, bg.opacity(0)], startPoint: .top, endPoint: .bottom)
            .frame(height: 14)
            .allowsHitTesting(false)
        }
        .onAppear {
          if sessionSnap != nil || digest != nil {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
          }
        }
        .onChange(of: sessionSnap?.turns.last?.id) {
          withAnimation(.easeOut(duration: 0.16)) {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
          }
        }
        .onChange(of: digest?.updatedAt) {
          withAnimation(.easeOut(duration: 0.16)) {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
          }
        }
        .onChange(of: storedMsgs.count) {
          withAnimation(.easeOut(duration: 0.16)) {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(palette.isDark ? Color(red: 0.055, green: 0.062, blue: 0.088) : Color(red: 0.945, green: 0.938, blue: 0.915))
  }

  @ViewBuilder
  private func nativeAppCardBody(appSnap: AppCardSnapshot, entity: StageEntity, palette: StagePalette) -> some View {
    switch appSnap.flavor {
    case .finder:
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      let quickDirs: [(label: String, path: String)] = [
        ("下载", "\(home)/Downloads"),
        ("桌面", "\(home)/Desktop"),
        ("文稿", "\(home)/Documents"),
        ("MacStage", AppPaths.projectRoot),
      ]
      VStack(alignment: .leading, spacing: 7) {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 5) {
            ForEach(quickDirs, id: \.path) { item in
              let isCur = store.appCardService.finderFolderOverrideByEntityId[entity.id] == item.path
                || (store.appCardService.finderFolderOverrideByEntityId[entity.id] == nil && appSnap.subtitle.hasSuffix(URL(fileURLWithPath: item.path).lastPathComponent))
              Button(item.label) {
                store.appCardService.setFinderDirectory(item.path, for: entity.id)
              }
              .font(.system(size: 10, weight: isCur ? .semibold : .medium))
              .foregroundColor(isCur ? palette.accent : palette.textSecondary)
              .padding(.horizontal, 8)
              .padding(.vertical, 3.5)
              .background(isCur ? palette.accentSoft : palette.inputBg, in: Capsule())
              .buttonStyle(.plain)
            }
          }
        }

        Text(appSnap.subtitle)
          .font(.system(size: 9.5, design: .monospaced))
          .foregroundColor(palette.textMuted)
          .lineLimit(1)

        if appSnap.files.isEmpty {
          Text("当前目录为空")
            .font(.system(size: 11))
            .foregroundColor(palette.textSecondary)
            .padding(8)
        } else {
          ForEach(appSnap.files.prefix(16)) { f in
            HStack(spacing: 8) {
              Image(nsImage: FinderFileIconCache.icon(for: f.path, isDirectory: f.isDirectory))
                .resizable()
                .frame(width: 18, height: 18)
              Text(f.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(palette.textPrimary)
                .lineLimit(1)
              Spacer()
              Text(f.sizeText)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundColor(palette.textMuted)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onDrag {
              NSItemProvider(object: URL(fileURLWithPath: f.path) as NSURL)
            }
            .onTapGesture(count: 2) {
              if f.isDirectory {
                store.appCardService.setFinderDirectory(f.path, for: entity.id)
              } else {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)])
              }
            }
          }
        }
      }

    case .terminal:
      VStack(alignment: .leading, spacing: 6) {
        Text(appSnap.monospacedBody ?? "终端待命中…")
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundColor(palette.isDark ? Color(red: 0.86, green: 0.92, blue: 0.96) : Color(red: 0.14, green: 0.17, blue: 0.22))
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(9)
          .background(palette.isDark ? Color.black.opacity(0.42) : Color.black.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
      }

    case .flclash:
      let fc = store.widgetsTelemetry.flclash
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Circle().fill(fc.running ? palette.liveGreen : palette.urgentAmber).frame(width: 7, height: 7)
          Text(fc.primaryNode)
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(palette.textPrimary)
          Spacer()
          if let delay = fc.proxyDelayMs {
            Text("\(delay)ms")
              .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
              .foregroundColor(delay > 600 ? palette.urgentAmber : palette.liveGreen)
          }
        }
        .padding(9)
        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))

        HStack(spacing: 6) {
          ForEach(["rule", "global", "direct"], id: \.self) { m in
            let active = fc.mode.lowercased() == m.lowercased()
            Button(m == "rule" ? "规则模式" : (m == "global" ? "全局代理" : "直接连接")) {
              store.selectFlClashMode(m)
            }
            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
            .foregroundColor(active ? (palette.isDark ? .black : .white) : palette.textPrimary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(active ? palette.accent : palette.inputBg, in: Capsule())
            .buttonStyle(.plain)
          }
        }

        if let grp = fc.groups.first(where: { $0.name == fc.primaryGroup }) ?? fc.groups.first {
          ForEach(grp.proxies.prefix(10), id: \.self) { proxy in
            let isSel = (proxy == grp.selected)
            Button {
              store.selectFlClashProxy(groupName: grp.name, proxyName: proxy)
            } label: {
              HStack {
                Text(proxy)
                  .font(.system(size: 11, weight: isSel ? .semibold : .regular))
                  .foregroundColor(isSel ? palette.accent : palette.textPrimary)
                  .lineLimit(1)
                Spacer()
                if isSel {
                  Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(palette.accent)
                }
              }
              .padding(.horizontal, 9)
              .padding(.vertical, 5)
              .background(isSel ? palette.accentSoft : palette.inputBg, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
          }
        }
      }

    case .systemSettings, .notes, .genericApp:
      VStack(alignment: .leading, spacing: 6) {
        Text(appSnap.subtitle)
          .font(.system(size: 10, weight: .medium))
          .foregroundColor(palette.textMuted)
        if appSnap.items.isEmpty {
          Text("已就绪，点击右上「真窗操控」进入 \(entity.name) 原生窗口操作。")
            .font(.system(size: 11))
            .foregroundColor(palette.textSecondary)
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
        } else {
          ForEach(Array(appSnap.items.enumerated()), id: \.offset) { _, line in
            Text(line)
              .font(.system(size: 11))
              .foregroundColor(palette.textPrimary)
              .textSelection(.enabled)
              .padding(.horizontal, 9)
              .padding(.vertical, 5.5)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          }
        }
      }
    }
  }

  @ViewBuilder
  private func sessionTurnView(turn: SessionTurn, palette: StagePalette) -> some View {
    switch turn.role {
    case .user:
      VStack(alignment: .trailing, spacing: 3) {
        HStack(spacing: 5) {
          if !turn.timestampLabel.isEmpty {
            Text(turn.timestampLabel)
              .font(.system(size: 9, design: .monospaced))
              .foregroundColor(palette.textMuted)
          }
          Text("› \(turn.author)")
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundColor(palette.accent)
        }
        Text(turn.text)
          .font(.system(size: 11.5))
          .lineSpacing(3)
          .foregroundColor(palette.isDark ? .white : Color(red: 0.08, green: 0.14, blue: 0.08))
          .textSelection(.enabled)
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .background(
            palette.isDark ? palette.accent.opacity(0.22) : Color(red: 0.85, green: 0.92, blue: 0.80),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
          )
      }
      .frame(maxWidth: .infinity, alignment: .trailing)

    case .assistant:
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          Text("‹ \(turn.author)")
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundColor(palette.liveGreen)
          if let model = turn.modelLabel, !model.isEmpty {
            Text(model)
              .font(.system(size: 9, design: .monospaced))
              .foregroundColor(palette.textSecondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(palette.cardBg, in: Capsule())
          }
          if turn.toolCount > 0 {
            Text("工具 ×\(turn.toolCount)")
              .font(.system(size: 9, weight: .medium, design: .monospaced))
              .foregroundColor(palette.accent)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(palette.accentSoft, in: Capsule())
          }
          Spacer()
          if !turn.timestampLabel.isEmpty {
            Text(turn.timestampLabel)
              .font(.system(size: 9, design: .monospaced))
              .foregroundColor(palette.textMuted)
          }
        }

        structuredContentBlocks(text: turn.text, palette: palette)
      }
      .padding(9)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

    case .status:
      HStack(spacing: 6) {
        Circle().fill(palette.accent).frame(width: 5, height: 5)
        Text(turn.text)
          .font(.system(size: 10, weight: .medium, design: .monospaced))
          .foregroundColor(palette.accent)
        if !turn.timestampLabel.isEmpty {
          Spacer()
          Text(turn.timestampLabel)
            .font(.system(size: 9, design: .monospaced))
            .foregroundColor(palette.textMuted)
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 4.5)
      .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
  }

  @ViewBuilder
  private func structuredContentBlocks(text: String, palette: StagePalette) -> some View {
    let parts = splitCodeFences(text)
    VStack(alignment: .leading, spacing: 6) {
      ForEach(Array(parts.enumerated()), id: \.offset) { _, seg in
        if seg.isCode {
          ScrollView(.horizontal, showsIndicators: false) {
            Text(seg.body)
              .font(.system(size: 10.5, design: .monospaced))
              .foregroundColor(palette.isDark ? Color(red: 0.88, green: 0.92, blue: 0.98) : Color(red: 0.14, green: 0.16, blue: 0.22))
              .textSelection(.enabled)
              .padding(8)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(palette.isDark ? Color.black.opacity(0.42) : Color.black.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
          Text(MarkdownLite.render(seg.body))
            .font(.system(size: 11.5))
            .lineSpacing(3.2)
            .foregroundColor(palette.textPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
  }

  private func splitCodeFences(_ raw: String) -> [(isCode: Bool, body: String)] {
    let chunks = raw.components(separatedBy: "```")
    if chunks.count <= 1 {
      return [(false, raw)]
    }
    var out: [(Bool, String)] = []
    for (idx, chunk) in chunks.enumerated() {
      let isCode = (idx % 2 == 1)
      var body = chunk
      if isCode {
        if let firstNl = body.firstIndex(of: "\n") {
          let firstLine = body[..<firstNl].trimmingCharacters(in: .whitespaces)
          if firstLine.count <= 18 && !firstLine.contains(" ") {
            body = String(body[body.index(after: firstNl)...])
          }
        }
      }
      let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        out.append((isCode, trimmed))
      }
    }
    return out.isEmpty ? [(false, raw)] : out
  }

  @ViewBuilder
  private func digestRowView(line: DigestLineItem, palette: StagePalette) -> some View {
    switch line.role {
    case .timestamp:
      HStack {
        Spacer()
        Text(line.text)
          .font(.system(size: 9.5, design: .monospaced))
          .foregroundColor(palette.textMuted)
          .padding(.horizontal, 8)
          .padding(.vertical, 2)
          .background(palette.inputBg, in: Capsule())
        Spacer()
      }
    case .outgoing:
      HStack {
        Spacer(minLength: 36)
        Text(line.text)
          .font(.system(size: 11.5))
          .foregroundColor(palette.isDark ? .white : Color(red: 0.08, green: 0.16, blue: 0.08))
          .padding(.horizontal, 10)
          .padding(.vertical, 6.5)
          .background(
            palette.isDark ? palette.liveGreen.opacity(0.26) : Color(red: 0.78, green: 0.93, blue: 0.74),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
          )
      }
    case .incoming:
      HStack {
        if let img = line.inlineImage {
          Image(nsImage: img)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: 210, maxHeight: 110)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.rimBorder, lineWidth: 1))
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded { ImagePreviewPanel.shared.show(img) })
            .help("点击放大")
        } else {
          Text(line.text)
            .font(.system(size: 11.5))
            .foregroundColor(palette.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        Spacer(minLength: 36)
      }
    case .status:
      HStack(spacing: 6) {
        Circle().fill(palette.accent).frame(width: 5.5, height: 5.5)
        Text(line.text)
          .font(.system(size: 10.5, weight: .medium, design: .monospaced))
          .foregroundColor(palette.accent)
          .lineLimit(2)
      }
      .padding(.horizontal, 9)
      .padding(.vertical, 5)
      .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    case .header, .body:
      Text(line.text)
        .font(.system(size: 11.5))
        .foregroundColor(palette.textPrimary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
  }
}

private enum FinderFileIconCache {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 256
    return c
  }()

  @MainActor
  static func icon(for path: String, isDirectory: Bool) -> NSImage {
    let ext = (path as NSString).pathExtension.lowercased()
    let keyStr: String
    if ext == "app" {
      keyStr = "app:" + path
    } else if isDirectory {
      keyStr = "__dir__"
    } else {
      keyStr = ext.isEmpty ? "__file__" : "ext:" + ext
    }
    let key = keyStr as NSString
    if let hit = cache.object(forKey: key) { return hit }
    let img: NSImage
    if ext == "app" {
      img = NSWorkspace.shared.icon(forFile: path)
    } else if isDirectory {
      img = NSWorkspace.shared.icon(for: .folder)
    } else if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
      img = NSWorkspace.shared.icon(for: utType)
    } else {
      img = NSWorkspace.shared.icon(forFile: path)
    }
    img.size = NSSize(width: 24, height: 24)
    cache.setObject(img, forKey: key)
    return img
  }
}

private struct QuotaTrackWidthKey: PreferenceKey {
  static var defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    let n = nextValue()
    if n > 0 { value = n }
  }
}

/// 顶栏左侧：严格仅显示所有已打开 App 的本地实时订阅额度多 Agent 持续跑马灯（双排 / 单排图标切换）+ Token 速度分色；鼠标悬停即停。
private struct LiveAppQuotaStripView: View {
  @EnvironmentObject var store: MissionStore
  let items: [LiveAppQuotaChipItem]
  let layoutMode: QuotaBarLayoutMode
  let availableWidth: CGFloat
  let palette: StagePalette
  let onSelectEntity: (String) -> Void
  let onEditAlias: (String) -> Void
  let onRefresh: () -> Void

  @State private var contentWidth: CGFloat = 0
  @State private var animating: Bool = false
  @State private var animEpoch: Int = 0
  @State private var isHovered: Bool = false
  @State private var screenAsleep: Bool = false
  @State private var appActive: Bool = NSApp?.isActive ?? true

  private let scrollSpeed: CGFloat = 28

  var body: some View {
    let overflow = contentWidth > availableWidth + 4 && !items.isEmpty
    let canMarquee = items.count >= 2 || overflow
    let pausedForBackground = screenAsleep || (store.viewMode == .spatial && !appActive)
    let shouldScroll = canMarquee && contentWidth > 0 && !isHovered && !pausedForBackground
    let gap: CGFloat = 24
    let cycle = max(1, contentWidth + gap)
    let repeatCount = contentWidth > 0 ? min(4, max(2, Int(ceil((availableWidth + cycle) / cycle)) + 1)) : 1
    let duration = max(2.0, Double(cycle / scrollSpeed))
    let fadeFrac = min(0.16, max(0.06, 36.0 / max(1, availableWidth)))
    let structuralSig = "\(layoutMode.rawValue)|\(items.map(\.id).joined(separator: ";"))"

    Group {
      if items.isEmpty {
        HStack(spacing: 5) {
          Text("暂无已打开 App 本地额度")
            .font(.system(size: 10))
            .foregroundColor(palette.textMuted)
          Button {
            onRefresh()
          } label: {
            Image(systemName: "arrow.clockwise")
              .font(.system(size: 9.5, weight: .semibold))
              .foregroundColor(palette.textSecondary)
              .padding(3.5)
              .background(palette.inputBg, in: Circle())
          }
          .buttonStyle(.plain)
          .help("重新读取本机 App 实时订阅缓存（不含 Magpie）")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.cardElevatedBg.opacity(0.65), in: Capsule())
        .overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.7), lineWidth: 0.75))
      } else if isHovered {
        Group {
          if overflow {
            ScrollView(.horizontal, showsIndicators: false) {
              quotaTrackContent(measure: true)
            }
          } else {
            quotaTrackContent(measure: true)
              .frame(maxWidth: availableWidth, alignment: .leading)
          }
        }
        .transition(.opacity)
      } else if shouldScroll {
        ZStack(alignment: .leading) {
          HStack(spacing: gap) {
            ForEach(0..<repeatCount, id: \.self) { copyIdx in
              quotaTrackContent(measure: copyIdx == 0)
            }
          }
          .fixedSize(horizontal: true, vertical: false)
          .offset(x: animating ? -cycle : 0)
          .animation(
            animating ? .linear(duration: duration).repeatForever(autoreverses: false) : nil,
            value: animating
          )
          .id(animEpoch)
        }
        .frame(width: availableWidth, height: 36, alignment: .leading)
        .clipped()
        .mask(
          LinearGradient(
            stops: [
              .init(color: .clear, location: 0.0),
              .init(color: .black.opacity(0.45), location: fadeFrac * 0.45),
              .init(color: .black, location: fadeFrac),
              .init(color: .black, location: 1.0 - fadeFrac),
              .init(color: .black.opacity(0.45), location: 1.0 - fadeFrac * 0.45),
              .init(color: .clear, location: 1.0),
            ],
            startPoint: .leading,
            endPoint: .trailing
          )
        )
        .transition(.opacity)
      } else {
        quotaTrackContent(measure: true)
          .frame(maxWidth: availableWidth, alignment: .leading)
          .transition(.opacity)
      }
    }
    .animation(.easeInOut(duration: 0.18), value: isHovered)
    .frame(width: items.isEmpty ? nil : availableWidth, height: 36, alignment: .leading)
    .clipped()
    .onHover { hovered in
      isHovered = hovered
      if hovered {
        pauseScroll()
      } else if canMarquee && contentWidth > 0 {
        restartScroll()
      }
    }
    .onPreferenceChange(QuotaTrackWidthKey.self) { w in
      if (contentWidth == 0 && w > 0) || abs(w - contentWidth) > 10 {
        contentWidth = w
        if (items.count >= 2 || w > availableWidth + 4) && !isHovered {
          restartScroll()
        }
      }
    }
    .onChange(of: layoutMode) { _, _ in
      var t = Transaction()
      t.disablesAnimations = true
      withTransaction(t) {
        animating = false
        animEpoch &+= 1
      }
      contentWidth = 0
    }
    .onChange(of: availableWidth) { oldW, newW in
      if abs(newW - oldW) > 24 && canMarquee && contentWidth > 0 && !isHovered {
        restartScroll()
      }
    }
    .onChange(of: structuralSig) { _, _ in
      if canMarquee && contentWidth > 0 && !isHovered {
        restartScroll()
      }
    }
    .onAppear {
      appActive = NSApp?.isActive ?? true
      if canMarquee && contentWidth > 0 && !isHovered && !screenAsleep {
        restartScroll()
      }
    }
    .onChange(of: store.viewMode) { _, mode in
      if mode == .spatial && !(NSApp?.isActive ?? appActive) {
        appActive = false
        pauseScroll()
      } else if canMarquee && contentWidth > 0 && !isHovered && !screenAsleep {
        restartScroll()
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      appActive = true
      if store.viewMode == .spatial && canMarquee && contentWidth > 0 && !isHovered && !screenAsleep {
        restartScroll()
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
      appActive = false
      if store.viewMode == .spatial {
        pauseScroll()
      }
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
      screenAsleep = true
      pauseScroll()
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in
      screenAsleep = false
      if canMarquee && contentWidth > 0 && !isHovered {
        restartScroll()
      }
    }
  }

  private func pauseScroll() {
    var t = Transaction()
    t.disablesAnimations = true
    withTransaction(t) {
      animating = false
      animEpoch &+= 1
    }
  }

  private func restartScroll() {
    let activeNow = NSApp?.isActive ?? appActive
    guard !isHovered, !screenAsleep, !(store.viewMode == .spatial && !activeNow) else {
      pauseScroll()
      return
    }
    var t = Transaction()
    t.disablesAnimations = true
    withTransaction(t) {
      animating = false
      animEpoch &+= 1
    }
    let epoch = animEpoch
    DispatchQueue.main.async {
      let currentActive = NSApp?.isActive ?? appActive
      guard !isHovered, !screenAsleep, !(store.viewMode == .spatial && !currentActive), animEpoch == epoch else { return }
      animating = true
    }
  }

  @ViewBuilder
  private func quotaTrackContent(measure: Bool) -> some View {
    Group {
      if layoutMode == .twoByTwo {
        let pairStarts = Array(stride(from: 0, to: items.count, by: 2))
        HStack(spacing: 5) {
          ForEach(pairStarts, id: \.self) { start in
            VStack(alignment: .leading, spacing: 2) {
              compactChip(items[start])
              if start + 1 < items.count {
                compactChip(items[start + 1])
              }
            }
          }
        }
      } else {
        HStack(spacing: 6) {
          ForEach(items) { item in
            singleRowChip(item)
          }
        }
      }
    }
    .background {
      if measure {
        GeometryReader { geo in
          Color.clear.preference(key: QuotaTrackWidthKey.self, value: geo.size.width)
        }
      }
    }
  }

  @ViewBuilder
  private func compactChip(_ item: LiveAppQuotaChipItem) -> some View {
    let appTint = StageAppColors.color(entityId: item.entityId, name: item.appName, isDark: palette.isDark)
    let quotaTint = StageAppColors.quotaColor(item.healthLevel, isDark: palette.isDark)
    let isActive = item.entityId == store.activeEntityId
    let pct = max(0, min(100, Int(item.primaryWindow.remainingPercent.rounded())))
    let periodShort = shortPeriodOnly(item.primaryWindow)
    let ratio = item.primaryExpired ? 0.0 : max(0.0, min(1.0, item.primaryWindow.remainingPercent / 100.0))
    let balanceDisplay = (item.primaryWindow.label == "余额") ? item.primaryWindow.display : nil

    Button {
      onSelectEntity(item.entityId)
    } label: {
      HStack(spacing: 4) {
        RealAppIconView(
          appPath: item.appPath,
          bundleId: item.bundleId,
          fallbackName: item.appName,
          size: 10.5,
          cornerRadius: 2.5
        )
        Text(item.chipLabel)
          .font(.system(size: 9, weight: .semibold))
          .foregroundColor(appTint)
          .lineLimit(1)

        if let bal = balanceDisplay, !bal.isEmpty {
          Text(bal)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .foregroundColor(palette.liveGreen)
            .lineLimit(1)
        } else {
          // 迷你进度条
          ZStack(alignment: .leading) {
            Capsule().fill(quotaTint.opacity(0.20))
            Capsule()
              .fill(quotaTint)
              .frame(width: max(2, 18 * CGFloat(ratio)))
          }
          .frame(width: 18, height: 3.5)

          Text(item.primaryExpired ? "已重置" : "\(periodShort) \(pct)%")
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .foregroundColor(quotaTint)
            .lineLimit(1)
        }

        if let spd = item.speed {
          let speedTint = StageAppColors.speedColor(
            TokenSpeedLevel.from(tokensPerSecond: spd.tokensPerSecond),
            isLive: spd.isLive(),
            isDark: palette.isDark
          )
          HStack(spacing: 1) {
            Image(systemName: "bolt.fill")
              .font(.system(size: 6.5, weight: .bold))
            Text(spd.compactText)
              .font(.system(size: 8, weight: .semibold, design: .monospaced))
              .monospacedDigit()
          }
          .foregroundColor(speedTint)
          .lineLimit(1)
        }
      }
      .padding(.horizontal, 6)
      .frame(height: 16.5)
      .background(
        Capsule().fill(
          appTint.opacity(isActive ? (palette.isDark ? 0.22 : 0.15) : (palette.isDark ? 0.13 : 0.09))
        )
      )
      .overlay(
        Capsule().strokeBorder(
          appTint.opacity(isActive ? 0.88 : 0.56),
          lineWidth: isActive ? 1.1 : 0.75
        )
      )
    }
    .buttonStyle(.plain)
    .help(tooltipText(for: item))
    .contextMenu { chipContextMenu(for: item) }
  }

  @ViewBuilder
  private func singleRowChip(_ item: LiveAppQuotaChipItem) -> some View {
    let appTint = StageAppColors.color(entityId: item.entityId, name: item.appName, isDark: palette.isDark)
    let quotaTint = StageAppColors.quotaColor(item.healthLevel, isDark: palette.isDark)
    let isActive = item.entityId == store.activeEntityId
    let pct = max(0, min(100, Int(item.primaryWindow.remainingPercent.rounded())))
    let periodShort = shortPeriodOnly(item.primaryWindow)
    let ratio = item.primaryExpired ? 0.0 : max(0.0, min(1.0, item.primaryWindow.remainingPercent / 100.0))
    let balanceDisplay = (item.primaryWindow.label == "余额") ? item.primaryWindow.display : nil

    Button {
      onSelectEntity(item.entityId)
    } label: {
      HStack(spacing: 5) {
        RealAppIconView(
          appPath: item.appPath,
          bundleId: item.bundleId,
          fallbackName: item.appName,
          size: 13,
          cornerRadius: 3
        )
        Text(item.chipLabel)
          .font(.system(size: 10, weight: .semibold))
          .foregroundColor(appTint)
          .lineLimit(1)

        if let bal = balanceDisplay, !bal.isEmpty {
          Text(bal)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .foregroundColor(palette.liveGreen)
            .lineLimit(1)
        } else {
          ZStack(alignment: .leading) {
            Capsule().fill(quotaTint.opacity(0.20))
            Capsule()
              .fill(quotaTint)
              .frame(width: max(2.5, 22 * CGFloat(ratio)))
          }
          .frame(width: 22, height: 4)

          Text(item.primaryExpired ? "已重置" : "\(periodShort) \(pct)%")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .foregroundColor(quotaTint)
            .lineLimit(1)
        }

        if let sec = item.secondaryWindow {
          let secExpired = sec.isExpired(updatedAt: item.updatedAt)
          let secLvl = QuotaHealthLevel.from(remainingPercent: sec.remainingPercent, isExpired: secExpired)
          let secTint = StageAppColors.quotaColor(secLvl, isDark: palette.isDark)
          let secPct = max(0, min(100, Int(sec.remainingPercent.rounded())))
          Text("\(shortPeriodOnly(sec)) \(secPct)%")
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundColor(secTint)
            .lineLimit(1)
        }

        if let spd = item.speed {
          let speedTint = StageAppColors.speedColor(
            TokenSpeedLevel.from(tokensPerSecond: spd.tokensPerSecond),
            isLive: spd.isLive(),
            isDark: palette.isDark
          )
          HStack(spacing: 1.5) {
            Image(systemName: "bolt.fill")
              .font(.system(size: 7.5, weight: .bold))
            Text(spd.compactText)
              .font(.system(size: 9, weight: .semibold, design: .monospaced))
              .monospacedDigit()
          }
          .foregroundColor(speedTint)
          .lineLimit(1)
        }
      }
      .padding(.horizontal, 8)
      .frame(height: 25)
      .background(
        Capsule().fill(
          appTint.opacity(isActive ? (palette.isDark ? 0.22 : 0.15) : (palette.isDark ? 0.13 : 0.09))
        )
      )
      .overlay(
        Capsule().strokeBorder(
          appTint.opacity(isActive ? 0.88 : 0.56),
          lineWidth: isActive ? 1.1 : 0.8
        )
      )
    }
    .buttonStyle(.plain)
    .help(tooltipText(for: item))
    .contextMenu { chipContextMenu(for: item) }
  }

  @ViewBuilder
  private func chipContextMenu(for item: LiveAppQuotaChipItem) -> some View {
    let isPinned = store.ribbonPinnedIds.contains(item.entityId)
    if isPinned {
      Button("置顶到第 1 位") { store.pinRibbonEntityToFront(item.entityId) }
      Button("取消固定") { store.togglePinRibbonEntity(item.entityId) }
    } else {
      Button("固定并常驻左侧") { store.togglePinRibbonEntity(item.entityId) }
      Button("固定并置顶到第 1 位") { store.pinRibbonEntityToFront(item.entityId) }
    }
    Divider()
    Button("标注窗口名…") { onEditAlias(item.entityId) }
    Button("立即刷新本机直读额度") { onRefresh() }
  }

  private func shortPeriodOnly(_ w: QuotaWindowInfo) -> String {
    let base = w.label
    if let r = base.range(of: "^(\\d+) 小时$", options: .regularExpression) {
      return base[r].replacingOccurrences(of: " 小时", with: "h")
    }
    if let r = base.range(of: "^(\\d+) 天$", options: .regularExpression) {
      return base[r].replacingOccurrences(of: " 天", with: "d")
    }
    let map = ["每周": "周", "本月": "月", "每日": "日"]
    return map[base] ?? String(base.prefix(3))
  }

  private func tooltipText(for item: LiveAppQuotaChipItem) -> String {
    var lines: [String] = []
    var head = "\(item.appName)（\(item.source)）"
    if !item.accountUser.isEmpty && item.accountUser != "local" {
      head += " · \(QuotaFormat.maskedUser(item.accountUser))"
    }
    if let plan = item.plan, !plan.isEmpty {
      head += " [\(plan)]"
    }
    lines.append(head)
    if item.primaryWindow.label == "余额", let bal = item.primaryWindow.display, !bal.isEmpty {
      lines.append("账户余额：\(bal)")
    } else {
      let pReset = item.primaryExpired ? "（已重置）" : (QuotaFormat.shortReset(item.primaryWindow.resetsAt).map { "（\($0)后重置）" } ?? "")
      lines.append("\(item.primaryWindow.pool.map { "\($0) · " } ?? "")\(item.primaryWindow.label)：剩余 \(Int(item.primaryWindow.remainingPercent.rounded()))%\(pReset)")
    }
    if let sec = item.secondaryWindow {
      let sReset = QuotaFormat.shortReset(sec.resetsAt).map { "（\($0)后重置）" } ?? ""
      lines.append("\(sec.pool.map { "\($0) · " } ?? "")\(sec.label)：剩余 \(Int(sec.remainingPercent.rounded()))%\(sReset)")
    }
    if let spd = item.speed {
      let modelStr = spd.model.map { " · \(QuotaFormat.shortModel($0))" } ?? ""
      let status = spd.isLive() ? "实时输出速度" : "最近输出速度"
      lines.append("\(status)：\(spd.detailText)\(modelStr)")
    }
    if let upd = item.updatedAt {
      let srcTag = item.source == "Magpie" ? "聚合器补全" : "本机直读"
      lines.append("缓存更新于 \(QuotaFormat.ageShort(upd))（\(srcTag) · 点击聚焦）")
    }
    return lines.joined(separator: "\n")
  }
}

struct RibbonSelectorStripView: View {
  @EnvironmentObject var store: MissionStore
  @State private var aliasEditorTarget: StageEntity? = nil
  @State private var aliasDraft = ""

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let quotaItems = store.runningDirectQuotaChips()
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId })
      ?? store.ribbonVisibleEntities().first

    GeometryReader { geo in
      let totalW = max(720, geo.size.width)
      let isWide = totalW >= 1650
      let composerW: CGFloat = isWide ? 240 : 206
      let singleColExtrasW: CGFloat = store.ribbonMaxColumns == 1 ? 114 : 0
      let finderW: CGFloat = 84
      let rightFixedW: CGFloat = composerW + finderW + singleColExtrasW + 24
      let layoutToggleW: CGFloat = 26
      let middleAvail = max(360, totalW - layoutToggleW - rightFixedW - 44)
      let quotaW = min(isWide ? 520 : 400, max(240, floor(middleAvail * 0.44)))
      let tickerW = max(200, middleAvail - quotaW - 20)

      HStack(spacing: 8) {
        // 最左：纯图标排布切换按钮（双排 / 单排）+ 已打开 App 多 Agent 实时订阅额度跑马灯
        HStack(spacing: 6) {
          Button {
            store.toggleQuotaBarLayoutMode()
          } label: {
            Image(systemName: store.quotaBarLayoutMode == .twoByTwo ? "square.grid.2x2" : "rectangle.split.3x1")
              .font(.system(size: 10, weight: .semibold))
              .foregroundColor(palette.textSecondary)
              .frame(width: 24, height: 24)
              .background(palette.cardElevatedBg, in: Circle())
              .overlay(Circle().strokeBorder(palette.rimBorder, lineWidth: 0.85))
          }
          .buttonStyle(.plain)
          .fixedSize()
          .help(store.quotaBarLayoutMode == .twoByTwo ? "当前：双排显示（点击切换单排）" : "当前：单排显示（点击切换双排）")

          LiveAppQuotaStripView(
            items: quotaItems,
            layoutMode: store.quotaBarLayoutMode,
            availableWidth: quotaW,
            palette: palette,
            onSelectEntity: { eid in store.focusRibbonEntity(eid) },
            onEditAlias: { eid in
              if let target = store.entities.first(where: { $0.id == eid }) {
                aliasDraft = store.windowAliases[target.id] ?? target.windowBadge ?? ""
                aliasEditorTarget = target
              }
            },
            onRefresh: {
              Task {
                await store.refreshQuotaAccounts(force: true)
                store.showToast("已重读本机 App 实时订阅与速度日志")
              }
            }
          )

          Rectangle()
            .fill(palette.rimBorder.opacity(0.45))
            .frame(width: 0.75, height: 18)
        }
        .padding(.leading, 12)

        // 右侧：不同 App 不同颜色的持续滚动跑马灯
        AgentTickerView(fixedWidth: tickerW, height: 28, fontSize: 13.5)

        if let activeEnt {
          FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: true)
            .frame(width: composerW)
        }

        if store.ribbonMaxColumns == 1 {
          Button {
            store.toggleFocusRightShelf()
          } label: {
            Label(
              store.focusRightShelfOpen ? "收起中转篮" : "中转篮",
              systemImage: store.focusRightShelfOpen ? "sidebar.right" : "tray.2"
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(store.focusRightShelfOpen ? palette.accent : palette.textPrimary)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(store.focusRightShelfOpen ? palette.accentSoft : palette.cardElevatedBg, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 1))
          }
          .buttonStyle(.plain)
          .help("展开/收起右侧中转篮（快捷键 ⌃⌥S）")

          if let activeEnt {
            Button {
              store.explicitActivateEntityApp(activeEnt)
            } label: {
              Image(systemName: "arrow.up.forward.app")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(palette.textSecondary)
                .padding(5)
                .background(palette.cardElevatedBg, in: Circle())
                .overlay(Circle().strokeBorder(palette.rimBorder, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("前置原窗口")
          }
        }

        Button {
          store.fetchFinderSelectionToShelf()
        } label: {
          Label("采集访达", systemImage: "doc.viewfinder")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(palette.textPrimary)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(palette.cardElevatedBg, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .padding(.trailing, 12)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    .frame(height: 36)
    .popover(item: $aliasEditorTarget) { target in
      VStack(alignment: .leading, spacing: 10) {
        Text("为「\(target.name)」设置窗口标识（如账号名）")
          .font(.system(size: 12.5, weight: .semibold))
        TextField("例如：工作号 / 主力号 / Flow", text: $aliasDraft)
          .textFieldStyle(.roundedBorder)
          .frame(width: 220)
        HStack {
          Spacer()
          Button("取消") { aliasEditorTarget = nil }
          Button("保存") {
            store.setWindowAlias(target.id, alias: aliasDraft)
            aliasEditorTarget = nil
          }
          .buttonStyle(.borderedProminent)
        }
      }
      .padding(14)
    }
  }
}

/// 统一 40pt 单层底部控制栏：最左下角 Mac「应用」纯图标按钮 · [1/2/3] 栏切换 · 中间全部 App 自由拖拽排序轨道 · 右侧并排 10pt 滑块
struct RibbonBottomScrollBarView: View {
  @EnvironmentObject var store: MissionStore
  // App 自由拖拽排序状态（与右侧视口滑块物理区域完全分离，互不干扰）
  @State private var draggingId: String? = nil
  @State private var dragCurrentX: CGFloat = 0
  @State private var dragActive: Bool = false
  @State private var lastTapEntityId: String? = nil
  @State private var lastTapAt: Date = .distantPast

  // 悬停质感交互状态
  @State private var appsHovered: Bool = false
  @State private var dockPopoverOpen: Bool = false
  @State private var dockButtonHovered: Bool = false
  @State private var hoveredDockAppId: String? = nil
  @State private var hoveredTrackIdx: Int? = nil
  @State private var leftArrowHovered: Bool = false
  @State private var rightArrowHovered: Bool = false

  // 右侧视口滑块状态
  @State private var dragFrac: CGFloat? = nil
  @State private var dragGrabOffset: CGFloat? = nil
  @State private var debounceTask: Task<Void, Never>? = nil
  @State private var lastScheduledOffset: Int? = nil

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let vp = store.ribbonViewport()
    let ordered = store.ribbonOrderedEntities()
    let total = ordered.count
    let scrollTotal = vp.scrollableIds.count
    let visScrollCount = min(scrollTotal, max(0, vp.freeSlots))
    let isReduced = store.ribbonEffectiveColumns < min(store.ribbonMaxColumns, total)
    let previewOffset = dragFrac.map {
      RibbonStrip.offsetForFraction(Double($0), maxOffset: vp.maxOffset)
    } ?? vp.offset
    let rangeText: String = {
      if total <= vp.cap { return "全部 \(total)" }
      let s = previewOffset + 1
      let e = min(scrollTotal, previewOffset + max(1, visScrollCount))
      return "\(s)-\(e)/\(scrollTotal)"
    }()
    let sliderWidth: CGFloat = vp.maxOffset > 0 ? 132 : 76

    HStack(spacing: 9) {
      // 0. 最左下角：macOS 应用程序纯图标启动按键（左键打开系统 Apps，右键可在访达打开 /Applications）
      Button {
        store.openMacApplicationsLauncher()
      } label: {
        RealAppIconView(
          appPath: "/System/Applications/Apps.app",
          bundleId: nil,
          fallbackName: "应用",
          size: 22,
          cornerRadius: 6
        )
        .frame(width: 30, height: 30)
        .background(
          (appsHovered ? palette.cardElevatedBg : palette.inputBg.opacity(0.72)),
          in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(palette.rimBorder.opacity(appsHovered ? 0.95 : 0.65), lineWidth: 0.75)
        )
        .scaleEffect(appsHovered ? 1.05 : 1.0)
        .animation(.easeOut(duration: 0.14), value: appsHovered)
      }
      .buttonStyle(.plain)
      .fixedSize()
      .onHover { appsHovered = $0 }
      .help("打开 macOS 应用程序（右键可打开 /Applications 文件夹）")
      .contextMenu {
        Button("打开系统应用程序（Apps）") {
          store.openMacApplicationsLauncher()
        }
        Button("在访达中打开 /Applications") {
          store.openApplicationsFolderInFinder()
        }
      }

      if store.dockLauncherEnabled {
        let runningBundleIds = Set(ordered.map { $0.bundleId.lowercased() }.filter { !$0.isEmpty })
        let runningAppPaths = Set(ordered.compactMap(\.appPath).filter { !$0.isEmpty })
        let activeAppBundleIds = Set(store.runningApps.map { $0.bundleId.lowercased() }.filter { !$0.isEmpty })
        let inlineDockApps = Array(
          store.dockLauncherApps.filter { item in
            let lowerBid = item.bundleId.lowercased()
            let hasOpenWindow = (!lowerBid.isEmpty && runningBundleIds.contains(lowerBid)) || runningAppPaths.contains(item.appPath)
            return !hasOpenWindow
          }
          .prefix(store.dockLauncherInlineCount)
        )

        HStack(spacing: 4) {
          Button {
            store.refreshSystemDockStatus()
            if store.dockLauncherApps.isEmpty {
              store.importAppsFromSystemDock(showFeedback: false)
            }
            dockPopoverOpen.toggle()
          } label: {
            Image(systemName: "dock.rectangle")
              .font(.system(size: 13.5, weight: .semibold))
              .foregroundColor((dockPopoverOpen || dockButtonHovered) ? palette.accent : palette.textSecondary)
              .frame(width: 30, height: 30)
              .background(
                ((dockPopoverOpen || dockButtonHovered) ? palette.cardElevatedBg : palette.inputBg.opacity(0.72)),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                  .strokeBorder(
                    dockPopoverOpen ? palette.accent.opacity(0.82) : palette.rimBorder.opacity(dockButtonHovered ? 0.95 : 0.65),
                    lineWidth: dockPopoverOpen ? 1.0 : 0.75
                  )
              )
              .scaleEffect(dockButtonHovered ? 1.05 : 1.0)
              .animation(.easeOut(duration: 0.14), value: dockButtonHovered)
          }
          .buttonStyle(.plain)
          .fixedSize()
          .onHover { dockButtonHovered = $0 }
          .help("程序坞常用 App（\(store.dockLauncherApps.count)）· 右键可同步或隐藏")
          .contextMenu {
            Button("从系统程序坞重新同步") {
              store.importAppsFromSystemDock(showFeedback: true)
            }
            Button("打开系统「桌面与程序坞」设置…") {
              store.openSystemDockSettings()
            }
            Divider()
            Button("隐藏底栏程序坞启动区") {
              store.setDockLauncherEnabled(false)
            }
          }
          .popover(isPresented: $dockPopoverOpen, arrowEdge: .top) {
            dockLauncherPopover(palette: palette, activeAppBundleIds: activeAppBundleIds, runningAppPaths: runningAppPaths)
          }

          ForEach(inlineDockApps) { item in
            let isHovered = hoveredDockAppId == item.id
            let isRunningNoWin = (!item.bundleId.isEmpty && activeAppBundleIds.contains(item.bundleId.lowercased()))
            Button {
              store.launchOrFocusDockApp(item)
            } label: {
              ZStack(alignment: .bottom) {
                RealAppIconView(
                  appPath: item.appPath,
                  bundleId: item.bundleId.isEmpty ? nil : item.bundleId,
                  fallbackName: item.name,
                  size: 20,
                  cornerRadius: 5
                )
                .frame(width: 24, height: 24)
                .background(
                  isHovered ? palette.cardElevatedBg : Color.clear,
                  in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .scaleEffect(isHovered ? 1.12 : 1.0)
                .animation(.easeOut(duration: 0.12), value: isHovered)

                if isRunningNoWin {
                  Circle()
                    .fill(palette.liveGreen)
                    .frame(width: 3.5, height: 3.5)
                    .offset(y: 1.5)
                }
              }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hoveredDockAppId = $0 ? item.id : (hoveredDockAppId == item.id ? nil : hoveredDockAppId) }
            .help("启动 \(item.name)")
            .contextMenu {
              Button("打开「\(item.name)」") {
                store.launchOrFocusDockApp(item)
              }
              Button("从底栏移除") {
                store.removeDockLauncherApp(id: item.id)
              }
              Divider()
              Button("从系统程序坞重新同步") {
                store.importAppsFromSystemDock(showFeedback: true)
              }
            }
          }
        }
      }

      Rectangle()
        .fill(palette.rimBorder.opacity(0.6))
        .frame(width: 0.75, height: 20)

      // 1. 1 / 2 / 3 栏统一选择器（总高 29pt 居中于 40pt 底栏）
      HStack(spacing: 2) {
        ForEach([1, 2, 3], id: \.self) { cols in
          let active = store.ribbonMaxColumns == cols
          let label = (active && isReduced) ? "\(cols)栏→\(store.ribbonEffectiveColumns)" : "\(cols)栏"
          Button(label) {
            store.setRibbonMaxColumns(cols)
          }
          .font(.system(size: 11, weight: active ? .semibold : .medium))
          .foregroundColor(active ? (palette.isDark ? .black : .white) : palette.textSecondary)
          .padding(.horizontal, 8)
          .frame(height: 24)
          .background(Capsule().fill(active ? palette.accent : Color.clear))
          .buttonStyle(.plain)
          .help(
            (active && isReduced)
              ? "为保持各栏严格等宽且零重叠，受 App 系统最小宽度限制已自动降为 \(store.ribbonEffectiveColumns) 栏"
              : (cols == 1 ? "1 栏聚焦（快捷键 ⌃⌥2）" : "\(cols) 栏并排（快捷键 ⌃⌥\(cols + 1)）")
          )
        }
      }
      .padding(2.5)
      .background(palette.inputBg.opacity(0.88), in: Capsule())
      .overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.75), lineWidth: 0.75))
      .fixedSize()

      // 2. 左滚一栏按钮
      Button {
        store.scrollRibbon(delta: -1)
      } label: {
        Image(systemName: "chevron.left")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundColor(vp.canScrollLeft ? palette.textPrimary : palette.textMuted.opacity(0.38))
          .frame(width: 26, height: 26)
          .background(
            Circle().fill(leftArrowHovered && vp.canScrollLeft ? palette.cardElevatedBg : Color.clear)
          )
      }
      .buttonStyle(.plain)
      .disabled(!vp.canScrollLeft)
      .onHover { leftArrowHovered = $0 }
      .help("向左滚动未固定栏（⌃⌥←）")

      // 3. 中间：全量 App 自由拖拽排序轨道（36pt 触控热区，内部 32pt 同心胶囊视觉居中）
      GeometryReader { geo in
        let trackW = max(1, geo.size.width)
        let visualH: CGFloat = 32
        let safeCount = max(1, total)
        let segW = trackW / CGFloat(safeCount)
        let visibleSet = Set(vp.visibleIds)
        let pinnedSet = Set(store.ribbonPinnedIds)
        let frozenSet = Set(vp.frozenIds)
        let pinTint = palette.ribbonPinTint
        let selectTint = palette.ribbonSelectTint
        let dropTargetIdx = max(0, min(max(0, total - 1), Int(dragCurrentX / max(1, segW))))
        let fromDragIdx = draggingId.flatMap { id in ordered.firstIndex(where: { $0.id == id }) }
        let insertSlotX: CGFloat? = {
          guard dragActive, let fromIdx = fromDragIdx, total > 1 else { return nil }
          let boundary = dropTargetIdx > fromIdx ? (dropTargetIdx + 1) : dropTargetIdx
          return max(1.5, min(trackW - 1.5, CGFloat(boundary) * segW))
        }()
        let draggedEntity = dragActive ? draggingId.flatMap { id in ordered.first(where: { $0.id == id }) } : nil

        ZStack(alignment: .leading) {
          Capsule()
            .fill(palette.inputBg.opacity(palette.isDark ? 0.68 : 0.78))
            .overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.55), lineWidth: 0.75))
            .frame(height: visualH)

          if total == 0 {
            Text("暂无可展示窗口")
              .font(.system(size: 11))
              .foregroundColor(palette.textMuted)
              .frame(maxWidth: .infinity, maxHeight: visualH)
          } else {
            HStack(spacing: 0) {
              ForEach(Array(ordered.enumerated()), id: \.element.id) { idx, ent in
                let inViewport = visibleSet.contains(ent.id)
                let isPrimary = (ent.id == store.activeEntityId)
                let isPinned = pinnedSet.contains(ent.id)
                let isFrozen = frozenSet.contains(ent.id)
                let isHovered = (!dragActive && hoveredTrackIdx == idx)
                let isBeingDragged = (dragActive && draggingId == ent.id)
                let nextVisible = (idx + 1 < total) && visibleSet.contains(ordered[idx + 1].id)
                let nextHovered = (!dragActive && hoveredTrackIdx == idx + 1)

                HStack(spacing: 5) {
                  if isPinned && segW >= 52 {
                    Image(systemName: isFrozen ? "pin.fill" : "pin")
                      .font(.system(size: 8.5, weight: .bold))
                      .foregroundColor(isFrozen ? pinTint : pinTint.opacity(0.75))
                      .rotationEffect(.degrees(-25))
                  }

                  RealAppIconView(
                    appPath: ent.appPath,
                    bundleId: ent.bundleId,
                    fallbackName: ent.name,
                    size: 18,
                    cornerRadius: 4.5
                  )
                  .overlay(alignment: .topTrailing) {
                    if isPinned && segW < 52 {
                      Circle()
                        .fill(pinTint)
                        .frame(width: 5.5, height: 5.5)
                        .offset(x: 1.5, y: -1.5)
                    }
                  }
                  .shadow(color: Color.black.opacity(0.20), radius: 1.5, y: 0.5)

                  if segW >= 58 {
                    Text(ent.windowBadge ?? ent.name)
                      .font(.system(size: 11.5, weight: (isPrimary || isPinned) ? .semibold : (inViewport ? .medium : .regular)))
                      .foregroundColor(
                        isPrimary
                          ? palette.textPrimary
                          : (isPinned
                              ? palette.textPrimary.opacity(0.95)
                              : (inViewport ? palette.textPrimary.opacity(0.92) : palette.textPrimary.opacity(isHovered ? 0.88 : 0.74)))
                      )
                      .lineLimit(1)
                      .truncationMode(.tail)
                  }

                  if isPrimary && segW >= 78 {
                    Circle()
                      .fill(isPinned ? pinTint : selectTint)
                      .frame(width: 4.5, height: 4.5)
                  }
                }
                .padding(.horizontal, 6)
                .frame(width: segW, height: visualH)
                .background {
                  if isPinned && isPrimary {
                    Capsule()
                      .fill(
                        LinearGradient(
                          colors: [
                            pinTint.opacity(palette.isDark ? 0.36 : 0.24),
                            pinTint.opacity(palette.isDark ? 0.18 : 0.12)
                          ],
                          startPoint: .top,
                          endPoint: .bottom
                        )
                      )
                      .padding(.vertical, 2.5)
                      .padding(.horizontal, 2)
                      .overlay {
                        Capsule()
                          .strokeBorder(pinTint.opacity(0.32), lineWidth: 1.0)
                          .padding(.vertical, 2.5)
                          .padding(.horizontal, 2)
                      }
                      .overlay {
                        PinShimmerBorderView(
                          tint: pinTint,
                          lineWidth: 1.8,
                          cornerRadius: nil,
                          isPrimary: true,
                          isDark: palette.isDark,
                          animated: true
                        )
                        .padding(.vertical, 2.5)
                        .padding(.horizontal, 2)
                        .allowsHitTesting(false)
                      }
                      .shadow(color: pinTint.opacity(0.24), radius: 4, y: 0)
                  } else if isPinned {
                    Capsule()
                      .fill(
                        LinearGradient(
                          colors: [
                            pinTint.opacity(palette.isDark ? (isFrozen ? 0.21 : 0.14) : (isFrozen ? 0.15 : 0.09)),
                            pinTint.opacity(palette.isDark ? 0.09 : 0.05)
                          ],
                          startPoint: .top,
                          endPoint: .bottom
                        )
                      )
                      .padding(.vertical, 2.5)
                      .padding(.horizontal, 2)
                      .overlay {
                        Capsule()
                          .strokeBorder(pinTint.opacity(isFrozen ? 0.28 : 0.48), lineWidth: isFrozen ? 0.85 : 0.85)
                          .padding(.vertical, 2.5)
                          .padding(.horizontal, 2)
                      }
                      .overlay {
                        if isFrozen {
                          PinShimmerBorderView(
                            tint: pinTint,
                            lineWidth: 1.35,
                            cornerRadius: nil,
                            isPrimary: false,
                            isDark: palette.isDark,
                            animated: true
                          )
                          .padding(.vertical, 2.5)
                          .padding(.horizontal, 2)
                          .allowsHitTesting(false)
                        }
                      }
                  } else if isPrimary {
                    Capsule()
                      .fill(
                        LinearGradient(
                          colors: [
                            selectTint.opacity(palette.isDark ? 0.28 : 0.19),
                            selectTint.opacity(palette.isDark ? 0.14 : 0.10)
                          ],
                          startPoint: .top,
                          endPoint: .bottom
                        )
                      )
                      .padding(.vertical, 2.5)
                      .padding(.horizontal, 2)
                      .overlay {
                        Capsule()
                          .strokeBorder(selectTint.opacity(0.88), lineWidth: 1.15)
                          .padding(.vertical, 2.5)
                          .padding(.horizontal, 2)
                      }
                      .shadow(color: selectTint.opacity(0.18), radius: 3, y: 0)
                  } else if inViewport {
                    Capsule()
                      .fill(selectTint.opacity(palette.isDark ? 0.12 : 0.08))
                      .padding(.vertical, 2.5)
                      .padding(.horizontal, 2)
                      .overlay {
                        Capsule()
                          .strokeBorder(selectTint.opacity(0.38), lineWidth: 0.75)
                          .padding(.vertical, 2.5)
                          .padding(.horizontal, 2)
                      }
                  } else if isHovered {
                    Capsule()
                      .fill(palette.cardElevatedBg.opacity(0.75))
                      .padding(.vertical, 2.5)
                      .padding(.horizontal, 2)
                      .overlay {
                        Capsule()
                          .strokeBorder(palette.rimBorder.opacity(0.6), lineWidth: 0.65)
                          .padding(.vertical, 2.5)
                          .padding(.horizontal, 2)
                      }
                  }
                }
                .opacity(isBeingDragged ? 0.25 : 1.0)
                .overlay(alignment: .leading) {
                  if idx == vp.frozenCount && vp.frozenCount > 0 {
                    RoundedRectangle(cornerRadius: 1)
                      .fill(pinTint.opacity(0.85))
                      .frame(width: 2, height: 18)
                  }
                }
                .overlay(alignment: .trailing) {
                  if idx < total - 1 && (idx + 1) != vp.frozenCount && !inViewport && !nextVisible && !isHovered && !nextHovered {
                    Rectangle()
                      .fill(palette.rimBorder.opacity(0.32))
                      .frame(width: 0.5, height: 13)
                  }
                }
              }
            }
            .frame(height: visualH)
            .animation(.easeOut(duration: 0.12), value: hoveredTrackIdx)
            .allowsHitTesting(false)

            if let insertX = insertSlotX {
              RoundedRectangle(cornerRadius: 1.25)
                .fill(palette.accent)
                .frame(width: 2.5, height: 28)
                .offset(x: insertX - 1.25)
                .allowsHitTesting(false)
            }

            if let ghost = draggedEntity {
              let ghostTint = pinnedSet.contains(ghost.id) ? pinTint : selectTint
              let halfGhostW = min(max(36, segW * 0.45), 76)
              let ghostCenterX = min(max(halfGhostW, dragCurrentX), max(halfGhostW, trackW - halfGhostW))
              HStack(spacing: 5) {
                RealAppIconView(
                  appPath: ghost.appPath,
                  bundleId: ghost.bundleId,
                  fallbackName: ghost.name,
                  size: 18,
                  cornerRadius: 4.5
                )
                Text(ghost.windowBadge ?? ghost.name)
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundColor(palette.textPrimary)
                  .lineLimit(1)
              }
              .padding(.horizontal, 10)
              .frame(height: 28)
              .background(palette.cardElevatedBg, in: Capsule())
              .overlay(Capsule().strokeBorder(ghostTint, lineWidth: 1.1))
              .shadow(color: Color.black.opacity(0.24), radius: 6, y: 2)
              .offset(x: ghostCenterX - halfGhostW)
              .allowsHitTesting(false)
            }
          }
        }
        .frame(height: 36)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
          switch phase {
          case .active(let loc):
            guard !dragActive, total > 0 else {
              hoveredTrackIdx = nil
              return
            }
            hoveredTrackIdx = max(0, min(total - 1, Int(max(0, loc.x) / max(1, segW))))
          case .ended:
            hoveredTrackIdx = nil
          }
        }
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { value in
              guard total > 0 else { return }
              if draggingId == nil {
                let startIdx = max(0, min(total - 1, Int(max(0, value.startLocation.x) / max(1, segW))))
                draggingId = ordered[startIdx].id
              }
              dragCurrentX = max(0, min(trackW - 1, value.location.x))
              if abs(value.translation.width) >= 6 {
                dragActive = true
                hoveredTrackIdx = nil
              }
            }
            .onEnded { value in
              let wasDragging = dragActive
              let dragged = draggingId
              defer {
                draggingId = nil
                dragActive = false
              }
              guard total > 0 else { return }
              let endIdx = max(0, min(total - 1, Int(max(0, min(trackW - 1, value.location.x)) / max(1, segW))))
              if wasDragging, let dragged {
                lastTapEntityId = nil
                lastTapAt = .distantPast
                store.reorderRibbonEntity(id: dragged, toIndex: endIdx)
              } else {
                let tappedId = dragged ?? ordered[endIdx].id
                let now = Date()
                let dblWindow = max(0.28, min(0.45, NSEvent.doubleClickInterval))
                if lastTapEntityId == tappedId && now.timeIntervalSince(lastTapAt) <= dblWindow {
                  lastTapEntityId = nil
                  lastTapAt = .distantPast
                  store.togglePinToFrontRibbonEntity(tappedId)
                } else {
                  lastTapEntityId = tappedId
                  lastTapAt = now
                  store.focusRibbonEntity(tappedId)
                }
              }
            }
        )
        .help("单击选中 App · 双击置顶到最前排（再次双击取消）· 左右拖动可自由排序")
      }
      .frame(height: 36)

      // 4. 右滚一栏按钮
      Button {
        store.scrollRibbon(delta: 1)
      } label: {
        Image(systemName: "chevron.right")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundColor(vp.canScrollRight ? palette.textPrimary : palette.textMuted.opacity(0.38))
          .frame(width: 26, height: 26)
          .background(
            Circle().fill(rightArrowHovered && vp.canScrollRight ? palette.cardElevatedBg : Color.clear)
          )
      }
      .buttonStyle(.plain)
      .disabled(!vp.canScrollRight)
      .onHover { rightArrowHovered = $0 }
      .help("向右滚动未固定栏（⌃⌥→）")

      // 5. 右侧并排：32pt 触控热区 · 10pt 同心视觉滑块（与左侧拖动排序零冲突）
      GeometryReader { sGeo in
        let trackW = max(1, sGeo.size.width)
        let innerW = max(1, trackW - 4)
        let ratio = scrollTotal > 0 ? CGFloat(max(1, visScrollCount)) / CGFloat(scrollTotal) : 1.0
        let thumbW = vp.maxOffset == 0 ? innerW : max(26, min(innerW, innerW * ratio))
        let travelW = max(0, innerW - thumbW)
        let committedFrac: CGFloat = vp.maxOffset > 0 ? CGFloat(vp.offset) / CGFloat(vp.maxOffset) : 0
        let activeFrac = dragFrac ?? committedFrac
        let thumbX = activeFrac * travelW

        ZStack(alignment: .leading) {
          Capsule()
            .fill(palette.inputBg.opacity(0.86))
            .overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.68), lineWidth: 0.75))

          Capsule()
            .fill(vp.maxOffset > 0 ? palette.accent.opacity(dragFrac != nil ? 0.62 : 0.40) : palette.textMuted.opacity(0.24))
            .overlay(
              Capsule().strokeBorder(
                vp.maxOffset > 0 ? palette.accent.opacity(dragFrac != nil ? 0.95 : 0.74) : palette.rimBorder.opacity(0.45),
                lineWidth: 0.85
              )
            )
            .frame(width: thumbW, height: 6)
            .offset(x: 2 + thumbX)
            .animation(dragFrac == nil ? .spring(response: 0.22, dampingFraction: 0.86) : nil, value: thumbX)
        }
        .frame(height: 10)
        .frame(height: 32)
        .contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { value in
              guard vp.maxOffset > 0, travelW > 0 else { return }
              let grab: CGFloat
              if let existing = dragGrabOffset {
                grab = existing
              } else if value.startLocation.x >= thumbX && value.startLocation.x <= thumbX + thumbW {
                grab = value.startLocation.x - thumbX
                dragGrabOffset = grab
              } else {
                grab = thumbW * 0.5
                dragGrabOffset = grab
              }
              let desiredX = max(0, min(travelW, value.location.x - grab))
              let frac = desiredX / travelW
              dragFrac = frac
              let targetIdx = RibbonStrip.offsetForFraction(Double(frac), maxOffset: vp.maxOffset)
              scheduleDragCommit(targetIdx)
            }
            .onEnded { value in
              defer {
                dragGrabOffset = nil
                dragFrac = nil
                lastScheduledOffset = nil
              }
              debounceTask?.cancel()
              debounceTask = nil
              guard vp.maxOffset > 0, travelW > 0 else { return }
              let grab = dragGrabOffset ?? (thumbW * 0.5)
              let desiredX = max(0, min(travelW, value.location.x - grab))
              let frac = desiredX / travelW
              let targetIdx = RibbonStrip.offsetForFraction(Double(frac), maxOffset: vp.maxOffset)
              store.setRibbonOffset(targetIdx, focusEdge: targetIdx - store.ribbonOffset)
            }
        )
        .help("拖动滑块快速切换右侧可视窗口区间")
      }
      .frame(width: sliderWidth, height: 32)

      // 6. 页码胶囊与回前排
      Text(rangeText)
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .foregroundColor(palette.textSecondary)
        .padding(.horizontal, 7)
        .frame(height: 22)
        .background(palette.inputBg.opacity(0.65), in: Capsule())
        .fixedSize()

      if vp.offset > 0 {
        Button("回前排") {
          store.scrollRibbonToFront()
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundColor(palette.accent)
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(palette.accentSoft, in: Capsule())
        .buttonStyle(.plain)
        .help("一键回到前排（⌃⌥↑）")
      }
    }
    .padding(.horizontal, 12)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      if store.stageBarsDynamicBackground {
        StageBarDynamicBackdropView(theme: store.theme, edge: .bottom)
          .clipShape(Capsule())
      } else {
        Capsule()
          .fill(.ultraThinMaterial)
          .overlay(Capsule().fill(palette.panelBg))
      }
    }
    .overlay(
      Capsule().strokeBorder(
        LinearGradient(
          colors: [palette.rimBorder.opacity(1.0), palette.rimBorder.opacity(0.55)],
          startPoint: .top,
          endPoint: .bottom
        ),
        lineWidth: 0.9
      )
    )
    .onDisappear {
      debounceTask?.cancel()
      debounceTask = nil
    }
  }

  private func scheduleDragCommit(_ targetIdx: Int) {
    guard targetIdx != lastScheduledOffset else { return }
    lastScheduledOffset = targetIdx
    debounceTask?.cancel()
    debounceTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !Task.isCancelled else { return }
      if store.ribbonOffset != targetIdx {
        store.setRibbonOffset(targetIdx, focusEdge: targetIdx - store.ribbonOffset)
      }
    }
  }

  @ViewBuilder
  private func dockLauncherPopover(
    palette: StagePalette,
    activeAppBundleIds: Set<String>,
    runningAppPaths: Set<String>
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Image(systemName: "dock.rectangle")
          .font(.system(size: 13, weight: .semibold))
          .foregroundColor(palette.accent)
        Text("程序坞（\(store.dockLauncherApps.count)）")
          .font(.system(size: 13, weight: .semibold))
          .foregroundColor(palette.textPrimary)
        Spacer()
        Button {
          store.importAppsFromSystemDock(showFeedback: true)
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "arrow.clockwise")
              .font(.system(size: 10.5, weight: .semibold))
            Text("同步")
              .font(.system(size: 11, weight: .medium))
          }
          .foregroundColor(palette.textSecondary)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(palette.inputBg, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("只读刷新 ~/Library/Preferences/com.apple.dock.plist")
      }

      if !store.systemDockAutoHidden {
        HStack(spacing: 8) {
          Circle()
            .fill(palette.urgentAmber)
            .frame(width: 6, height: 6)
          Text("开启系统「自动隐藏程序坞」可释放底部空间")
            .font(.system(size: 11))
            .foregroundColor(palette.textSecondary)
            .lineLimit(1)
          Spacer(minLength: 4)
          Button("去设置") {
            dockPopoverOpen = false
            store.openSystemDockSettings()
          }
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundColor(palette.accent)
          .padding(.horizontal, 8)
          .padding(.vertical, 3.5)
          .background(palette.accentSoft, in: Capsule())
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(palette.urgentAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }

      if store.dockLauncherApps.isEmpty {
        HStack {
          Spacer()
          VStack(spacing: 6) {
            Text("暂未读取到系统程序坞应用")
              .font(.system(size: 11.5))
              .foregroundColor(palette.textMuted)
            Button("立即导入") {
              store.importAppsFromSystemDock(showFeedback: true)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
          }
          Spacer()
        }
        .padding(.vertical, 18)
      } else {
        ScrollView {
          LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 8) {
            ForEach(store.dockLauncherApps) { item in
              let lowerBid = item.bundleId.lowercased()
              let isRunning = (!lowerBid.isEmpty && activeAppBundleIds.contains(lowerBid))
                || runningAppPaths.contains(item.appPath)
              Button {
                dockPopoverOpen = false
                store.launchOrFocusDockApp(item)
              } label: {
                VStack(spacing: 4) {
                  RealAppIconView(
                    appPath: item.appPath,
                    bundleId: item.bundleId.isEmpty ? nil : item.bundleId,
                    fallbackName: item.name,
                    size: 32,
                    cornerRadius: 7.5
                  )
                  Text(item.name)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                  Circle()
                    .fill(isRunning ? palette.liveGreen : Color.clear)
                    .frame(width: 4.5, height: 4.5)
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
                .background(palette.inputBg.opacity(0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
              }
              .buttonStyle(.plain)
              .contextMenu {
                Button("打开「\(item.name)」") {
                  dockPopoverOpen = false
                  store.launchOrFocusDockApp(item)
                }
                Button("从常用列表移除") {
                  store.removeDockLauncherApp(id: item.id)
                }
              }
            }
          }
          .padding(.vertical, 2)
        }
        .frame(maxHeight: 280)
      }
    }
    .padding(12)
    .frame(width: 396)
    .background(palette.panelBg)
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

struct PerimeterHandoffPlaceholderView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View {
    let palette = StagePalette(theme: store.theme)
    VStack(spacing: 8) {
      Text("正在将选中的应用窗口调度到统一舞台…")
        .font(.system(size: 12))
        .foregroundColor(palette.textSecondary)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

struct FocusClipboardShelfView: View {
  @EnvironmentObject var store: MissionStore
  @ObservedObject var shelf: ClipboardShelfService
  let targetEntity: StageEntity

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let pinned = shelf.pinnedItems
    let history = shelf.historyItems

    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: "tray.2.fill")
          .font(.system(size: 12))
          .foregroundColor(palette.accent)
        Text("中转篮 & 剪贴板")
          .font(.system(size: 13, weight: .semibold))
          .foregroundColor(palette.textPrimary)
        Spacer()
        Button {
          store.fetchFinderSelectionToShelf()
        } label: {
          Image(systemName: "doc.viewfinder")
            .font(.system(size: 11.5))
            .foregroundColor(palette.accent)
            .padding(5)
            .background(palette.accentSoft, in: Circle())
        }
        .buttonStyle(.plain)
        .help("采集当前访达选中文件到中转篮")
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 11)

      Divider().overlay(palette.rimBorder)

      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          // Section 1: Pinned transfer basket
          HStack {
            Text("跨窗中转暂存篮 (\(pinned.count))")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundColor(palette.textSecondary)
            Spacer()
          }

          if pinned.isEmpty {
            Text("暂无暂存项；可点右上方「采集访达」，或将下方剪贴板历史固定于此，点「发往…」选择任意 Agent / App 并附一句话。")
              .font(.system(size: 10.5))
              .foregroundColor(palette.textMuted)
              .padding(9)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
          } else {
            ForEach(pinned) { entry in
              shelfCard(entry: entry, palette: palette)
            }
          }

          Divider().overlay(palette.rimBorder).padding(.vertical, 2)

          // Section 2: Recent Clipboard History
          HStack {
            Text("最近黏贴历史 (\(history.count))")
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundColor(palette.textSecondary)
            Spacer()
            if !history.isEmpty {
              Button("清空") {
                store.shelfService.clearHistory()
              }
              .font(.system(size: 10))
              .foregroundColor(palette.textMuted)
              .buttonStyle(.plain)
            }
          }

          if history.isEmpty {
            Text("在本机任意位置复制图片、文件或文本，此处会自动记录以供跨窗投递。")
              .font(.system(size: 10.5))
              .foregroundColor(palette.textMuted)
              .padding(9)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
          } else {
            ForEach(history) { entry in
              shelfCard(entry: entry, palette: palette)
            }
          }
        }
        .padding(11)
      }

      // 当前 App 的额度/会话信息卡：固定在底部，不随列表滚动
      AppQuotaCardView(entity: targetEntity)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }
    .frame(width: 266)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    .background(palette.panelBg, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 22, style: .continuous)
        .strokeBorder(palette.rimBorder, lineWidth: 1)
    )
  }

  @ViewBuilder
  private func shelfCard(entry: ShelfEntry, palette: StagePalette) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if let img = entry.image {
          Image(nsImage: img)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: 34, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .highPriorityGesture(TapGesture().onEnded {
              ImagePreviewPanel.shared.show(img, fileURL: entry.filePath.map { URL(fileURLWithPath: $0) })
            })
            .help("点击放大")
        } else {
          Image(systemName: entry.kind == .file ? "doc.fill" : "text.alignleft")
            .font(.system(size: 14))
            .foregroundColor(palette.accent)
            .frame(width: 34, height: 34)
            .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 7))
        }

        VStack(alignment: .leading, spacing: 2) {
          Text(entry.title)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(palette.textPrimary)
            .lineLimit(1)
          Text("\(entry.subtitle) · \(entry.timestamp)")
            .font(.system(size: 9.5))
            .foregroundColor(palette.textMuted)
            .lineLimit(1)
        }
        Spacer()
      }

      HStack(spacing: 6) {
        SendToButton(payload: SendPayload(
          filePath: entry.filePath,
          image: entry.image,
          text: entry.textPayload,
          title: entry.title
        ))

        Spacer()

        Button {
          store.shelfService.togglePin(entry.id)
        } label: {
          Image(systemName: entry.isPinned ? "pin.slash" : "pin")
            .font(.system(size: 10.5))
            .foregroundColor(entry.isPinned ? palette.accent : palette.textSecondary)
        }
        .buttonStyle(.plain)
        .help(entry.isPinned ? "移出暂存篮" : "固定到中转篮")

        Button {
          store.shelfService.remove(entry.id)
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 9.5))
            .foregroundColor(palette.textMuted)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(8)
    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .onDrag {
      if let path = entry.filePath {
        return NSItemProvider(object: URL(fileURLWithPath: path) as NSURL)
      }
      return NSItemProvider(object: (entry.textPayload ?? entry.title) as NSString)
    }
  }
}


