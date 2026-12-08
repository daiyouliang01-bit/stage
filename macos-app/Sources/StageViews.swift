import SwiftUI
import UniformTypeIdentifiers

// MARK: - BUG-046: Pure Finite Geometry & Percentage Math (Zero Int(NaN)/Int(Inf) Traps)

enum StageViewMath {
  static func trackIndex(x: Double, width: Double, count: Int) -> Int {
    guard count > 0, x.isFinite, width.isFinite, width > 0 else { return 0 }
    if x <= 0 { return 0 }
    if x >= width { return count - 1 }
    let scaled = floor((x / width) * Double(count))
    guard scaled.isFinite, scaled >= 0 else { return 0 }
    if scaled >= Double(count - 1) { return count - 1 }
    return min(count - 1, max(0, Int(scaled)))
  }

  static func marqueeRepeatCount(viewW: Double, cycle: Double) -> Int {
    guard viewW.isFinite, cycle.isFinite, cycle > 0 else { return 1 }
    if viewW <= 0 { return 2 }
    let ratio = (viewW / cycle) + 1.0
    guard ratio.isFinite, ratio < 3.0 else { return 4 }
    return min(4, max(2, Int(ceil(ratio)) + 1))
  }

  static func clampedPercent(_ value: Double) -> Int {
    guard value.isFinite else { return 0 }
    return Int(min(100.0, max(0.0, value)).rounded())
  }
}

// MARK: - Spatial Card Wall

struct SpatialStageView: View {
  @EnvironmentObject var store: MissionStore
  @State private var appeared = false

  var body: some View {
    let palette = StagePalette(theme: store.theme), visible = store.spatialVisibleEntities()
    VStack(spacing: 0) {
      GeometryReader { barGeo in
        HStack(spacing: 12) {
          HStack(spacing: 2) {
            ForEach(SpatialCardDisplayStyle.allCases, id: \.self) { style in
              let active = store.spatialDisplayStyle == style
              Button { if !active { store.toggleSpatialDisplayStyle() } } label: {
                Label(style.title, systemImage: style == .nativeDigest ? "doc.plaintext" : "sparkles.tv")
                  .stagePill(fg: active ? palette.onAccent : palette.textSecondary, bg: active ? palette.accent : .clear, size: 10.5, weight: active ? .semibold : .medium, hPad: 9, vPad: 4)
              }.buttonStyle(.plain)
            }
          }.padding(2.5).stageCapsule(palette: palette).fixedSize()
          Spacer(minLength: 8)
          AgentTickerView(fixedWidth: max(200, min(960, barGeo.size.width - 310)), height: 28, fontSize: 13.5)
          Spacer(minLength: 8)
          Button { store.setSpatialAutoArrange(!store.spatialAutoArrange) } label: {
            let on = store.spatialAutoArrange
            Label(on ? "自动排布" : "手动布局", systemImage: on ? "rectangle.3.group.fill" : "hand.draw")
              .font(.system(size: 11, weight: .medium)).foregroundColor(on ? palette.onAccent : palette.textPrimary)
              .padding(.horizontal, 10).padding(.vertical, 4).stageCapsule(palette: palette, fill: on ? palette.accent : palette.cardElevatedBg)
          }.buttonStyle(.plain).fixedSize().help("自动排布：按窗口宽度自动分列。拖动标题栏或右下角缩放会切到手动布局；单击卡片放大操作，双击进入聚焦")
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
      }.frame(height: 30).padding(.horizontal, 18).padding(.vertical, 4)

      GeometryReader { geo in
        let auto = store.spatialAutoArrange, rects = auto ? store.autoLayoutRects(containerWidth: geo.size.width) : store.spatialRects
        let rightExt = visible.compactMap { rects[$0.id] }.map { $0.x + $0.width + 48 }.max() ?? 1420
        let bottomExt = visible.compactMap { rects[$0.id] }.map { $0.y + $0.height + 48 }.max() ?? 800
        ScrollView(auto ? [.vertical] : [.horizontal, .vertical], showsIndicators: true) {
          ZStack(alignment: .topLeading) {
            Color.clear.frame(width: auto ? geo.size.width : max(geo.size.width, rightExt), height: max(geo.size.height - 24, bottomExt))
            ForEach(visible) { ent in
              SpatialFloatingCard(entity: ent, rect: rects[ent.id] ?? SpatialRect(x: 32, y: 24, width: 450, height: 370),
                                  appeared: appeared, appearOrder: Double(visible.firstIndex(where: { $0.id == ent.id }) ?? 0))
                .zIndex(Double(store.spatialZOrder.firstIndex(of: ent.id) ?? 0))
            }
          }.animation(.spring(response: 0.38, dampingFraction: 0.86), value: rects).padding(.bottom, 24)
        }
        .onAppear { store.spatialContainerWidth = geo.size.width; DispatchQueue.main.async { appeared = true } }
        .onDisappear { appeared = false }
        .onChange(of: geo.size.width) { _, w in store.spatialContainerWidth = w }
      }
    }
    .overlay {
      if let peekId = store.spatialPeekEntityId {
        ZStack(alignment: .bottom) {
          Color.black.opacity(0.38).contentShape(Rectangle()).onTapGesture { store.closeSpatialPeek() }
          Text("正在放大 \(store.entities.first(where: { $0.id == peekId })?.name ?? "") · 点空白处收回 · 双击卡片进入聚焦")
            .stagePill(fg: .white.opacity(0.92), bg: Color.black.opacity(0.55), size: 11.5, hPad: 14, vPad: 6).padding(.bottom, 18).allowsHitTesting(false)
        }.transition(.opacity)
      }
    }.animation(.easeOut(duration: 0.18), value: store.spatialPeekEntityId)
  }
}

private struct SpatialFloatingCard: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity; let rect: SpatialRect; var appeared = true; var appearOrder: Double = 0
  @State private var dragStart: CGPoint? = nil; @State private var dragOffset: CGSize = .zero
  @State private var resizeStartW: Double? = nil; @State private var resizeDeltaW: Double = 0

  private let headerH = 30.0, composerH = 34.0
  private func snap(_ v: Double) -> Double { (v * 2).rounded() / 2 }
  private func clampW(_ w: Double) -> Double { min(1120, max(300, w)) }
  private var peekOrFocusTap: some Gesture {
    TapGesture(count: 2).onEnded { store.enterTrueWindowStage(entity.id) }
      .exclusively(before: TapGesture(count: 1).onEnded { store.openSpatialPeek(entity.id) })
  }

  var body: some View {
    let palette = StagePalette(theme: store.theme), isSel = store.activeEntityId == entity.id
    let isLive = store.isSpatialCardLive(entity.id), roiAspect = store.effectiveROIAspect(for: entity)
    let collapsed = store.spatialCollapsedIds.contains(entity.id)
    let vpW = snap(clampW(resizeStartW != nil ? (resizeStartW ?? rect.width) + resizeDeltaW : rect.width))
    let vpH = snap(resizeStartW != nil ? min(740, max(190, (vpW / roiAspect).rounded())) : max(160, rect.height - headerH - composerH))
    let totalH = collapsed ? headerH : snap(vpH + headerH + composerH)

    VStack(spacing: 0) {
      headerBar(palette, isLive: isLive, collapsed: collapsed, w: vpW, h: totalH)
      if !collapsed {
        Divider().overlay(palette.rimBorder.opacity(0.75))
        ZStack(alignment: .bottomTrailing) {
          if isLive && entity.windowCount > 0 {
            ZStack(alignment: .bottomLeading) {
              LiveWindowSurfaceView(entity: entity, compact: true, cornerRadius: 0).frame(width: vpW, height: vpH)
              Label("单击放大操作 · 双击进入聚焦", systemImage: "hand.tap.fill")
                .stagePill(fg: .white.opacity(0.92), bg: Color.black.opacity(0.55), size: 9.5, hPad: 8, vPad: 3.5).padding(8).allowsHitTesting(false)
            }
          } else {
            EntityCardContentView(entity: entity, hideExpandButton: false) { store.openSpatialPeek(entity.id) }.frame(width: vpW, height: vpH)
          }
          Image(systemName: "arrow.up.left.and.down.right").font(.system(size: 8.5, weight: .bold)).foregroundColor(.white.opacity(0.88)).padding(5)
            .background(Color.black.opacity(0.55), in: Circle()).overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
            .padding(6).help("拖拽按景框比例缩放卡片")
            .gesture(DragGesture()
              .onChanged { v in
                if resizeStartW == nil { store.setCardInteracting(true); store.selectEntity(entity.id); resizeStartW = vpW }
                resizeDeltaW = v.translation.width + v.translation.height * 0.45
              }
              .onEnded { v in
                let endW = clampW((resizeStartW ?? vpW) + v.translation.width + v.translation.height * 0.45)
                let endH = min(740, max(190, (endW / roiAspect).rounded()))
                resizeStartW = nil; resizeDeltaW = 0; store.leaveAutoArrangeForManualEdit()
                store.updateSpatialRect(entity.id, rect: SpatialRect(x: rect.x, y: rect.y, width: clampW(endH * roiAspect), height: endH + headerH + composerH), persist: true)
                store.setCardInteracting(false)
              })
        }.frame(width: vpW, height: vpH).contentShape(Rectangle()).gesture(peekOrFocusTap)
        Divider().overlay(palette.rimBorder.opacity(0.65))
        SpatialCardInlineComposer(entity: entity).frame(width: vpW, height: composerH)
      }
    }
    .frame(width: vpW, height: totalH).clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
      .fill(palette.isDark ? Color(red: 0.06, green: 0.068, blue: 0.095) : Color(red: 0.94, green: 0.93, blue: 0.90))
      .shadow(color: Color.black.opacity(palette.isDark ? 0.40 : 0.10), radius: isSel ? 22 : 12, y: 8))
    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(isSel ? palette.accent.opacity(0.78) : palette.rimBorder, lineWidth: isSel ? 1.5 : 1))
    .scaleEffect(appeared ? 1 : 0.94).opacity(appeared ? 1 : 0)
    .animation(.spring(response: 0.42, dampingFraction: 0.82).delay(min(0.3, appearOrder * 0.025)), value: appeared)
    .offset(x: snap(max(12, rect.x + dragOffset.width)), y: snap(max(12, rect.y + dragOffset.height)))
  }

  private func headerBar(_ palette: StagePalette, isLive: Bool, collapsed: Bool, w: Double, h: Double) -> some View {
    HStack(spacing: 6) {
      TrafficLightsView(spacing: 6.5, canClose: entity.windowCount > 0, minimizeSymbol: collapsed ? "plus" : "minus",
                        closeHelp: "关闭该 App 的窗口", minimizeHelp: collapsed ? "展开卡片并还原窗口" : "收起卡片并最小化窗口", zoomHelp: "进入真窗舞台（最大化操作）",
                        onClose: { store.closeEntityWindow(entity) }, onMinimize: { store.toggleCollapseEntityCard(entity) }, onZoom: { store.enterTrueWindowStage(entity.id) }).padding(.trailing, 2)
      RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 17, cornerRadius: 4.5)
      Text(entity.name).font(.system(size: 11.5, weight: .semibold)).foregroundColor(palette.textPrimary)
      if let badge = entity.windowBadge, !badge.isEmpty { Text(badge).font(.system(size: 9.5, weight: .medium)).foregroundColor(palette.accent).lineLimit(1) }
      if entity.isRunning { Circle().fill(entity.isStreaming ? palette.accent : palette.liveGreen).frame(width: 6, height: 6) }
      if entity.unreadCount > 0 { Text("\(entity.unreadCount)").stagePill(fg: .white, bg: palette.urgentAmber, size: 9, weight: .bold, hPad: 5, vPad: 1) }
      if store.customCropROIs[entity.id] != nil {
        Button { store.saveCropROI(entityId: entity.id, roi: nil) } label: {
          HStack(spacing: 2) { Text("自定景框"); Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
            .stagePill(fg: palette.accent, bg: palette.accentSoft, size: 9.5, hPad: 6, vPad: 1.5)
        }.buttonStyle(.plain).help("点击恢复自动完整景框")
      }
      Spacer()
      if entity.windowCount > 0 {
        cardCircleBtn(isLive ? "doc.plaintext" : "sparkles.tv", fg: isLive ? palette.accent : palette.textSecondary, help: isLive ? "切回原生会话卡" : "预览实时桌面画面", palette) { store.toggleSingleCardLiveMode(entity.id) }
      }
      if entity.windowCount > 0 || entity.kind == .desktopApp {
        cardCircleBtn("crop", fg: palette.textSecondary, help: "微调取景范围", palette) { store.openCropEditor(entity.id) }
      }
      Button { store.enterTrueWindowStage(entity.id) } label: {
        Label("真窗", systemImage: "macwindow.on.rectangle").stagePill(fg: palette.accent, bg: palette.accentSoft, size: 9.5, weight: .semibold, hPad: 7, vPad: 3.5)
      }.buttonStyle(.plain).help("在 MacStage 真窗舞台中原生操作此应用")
    }
    .padding(.horizontal, 10).frame(width: w, height: headerH)
    .background(palette.isDark ? Color(red: 0.09, green: 0.10, blue: 0.14) : Color(red: 0.96, green: 0.95, blue: 0.93))
    .contentShape(Rectangle()).gesture(peekOrFocusTap)
    .gesture(DragGesture()
      .onChanged { v in
        if dragStart == nil { store.setCardInteracting(true); store.selectEntity(entity.id); dragStart = CGPoint(x: rect.x, y: rect.y) }
        dragOffset = v.translation
      }
      .onEnded { v in
        let o = dragStart ?? CGPoint(x: rect.x, y: rect.y)
        dragStart = nil; dragOffset = .zero; store.leaveAutoArrangeForManualEdit()
        store.updateSpatialRect(entity.id, rect: SpatialRect(x: max(12, o.x + v.translation.width), y: max(12, o.y + v.translation.height), width: w, height: h), persist: true)
        store.setCardInteracting(false)
      })
  }

  private func cardCircleBtn(_ icon: String, fg: Color, help: String, _ palette: StagePalette, _ action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: icon).font(.system(size: 10, weight: .semibold)).foregroundColor(fg).stageIconCircle(palette: palette, size: 20) }
      .buttonStyle(.plain).help(help)
  }
}

private struct SpatialCardInlineComposer: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity; @State private var draft = ""
  var body: some View {
    let palette = StagePalette(theme: store.theme), canSend = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    HStack(spacing: 6) {
      TextField("回复 \(entity.name)…", text: $draft).textFieldStyle(.plain).font(.system(size: 11.5)).foregroundColor(palette.textPrimary).onSubmit { submit() }
      Button(store.sendKeyStyle(for: entity.id).shortLabel) { store.cycleSendKeyStyle(for: entity.id) }
        .buttonStyle(.plain).stagePill(fg: palette.textSecondary, bg: palette.inputBg, size: 9.5, design: .monospaced, hPad: 6, vPad: 2.5).help("切换发送快捷键")
      Button(action: submit) {
        Image(systemName: "paperplane.fill").font(.system(size: 10, weight: .semibold)).foregroundColor(palette.onAccent).padding(5).background(canSend ? palette.accent : palette.textMuted, in: Circle())
      }.buttonStyle(.plain).disabled(!canSend)
    }
    .padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(palette.isDark ? Color(red: 0.085, green: 0.095, blue: 0.13) : Color(red: 0.955, green: 0.948, blue: 0.928))
  }
  private func submit() {
    let txt = draft.trimmingCharacters(in: .whitespacesAndNewlines); guard !txt.isEmpty else { return }
    draft = ""; store.sendMessage(to: entity, text: txt, autoActivate: false)
  }
}

// MARK: - Entity Native Digest / Transcript / App Card Content (PERF-001 direct @ObservedObject)

struct EntityCardContentView: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity; var hideExpandButton = false; let onTap: () -> Void
  var body: some View {
    EntityCardContentInner(entity: entity, hideExpandButton: hideExpandButton, onTap: onTap,
                           transcriptService: store.transcriptService, appCardService: store.appCardService, digestService: store.digestService)
  }
}

private struct EntityCardContentInner: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity; let hideExpandButton: Bool; let onTap: () -> Void
  @ObservedObject var transcriptService: SessionTranscriptService
  @ObservedObject var appCardService: AppCardService
  @ObservedObject var digestService: WindowDigestService

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let sessionSnap = transcriptService.snapshot(for: entity.id), appSnap = appCardService.snapshot(for: entity.id)
    let digest = digestService.digest(for: entity.id), storedMsgs = store.messages(for: entity)
    let isCliLike = (entity.kind == .agent && entity.windowCount == 0)
    let activeSession = sessionSnap?.availableSessions.first(where: { $0.id == sessionSnap?.activeSessionId }) ?? sessionSnap?.availableSessions.first
    let cardBg = palette.isDark ? Color(red: 0.055, green: 0.062, blue: 0.088) : Color(red: 0.945, green: 0.938, blue: 0.915)

    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: headerIcon(appSnap, isCliLike)).font(.system(size: 10.5)).foregroundColor(palette.accent)
        if let snap = sessionSnap, snap.availableSessions.count > 1 {
          Menu {
            ForEach(snap.availableSessions) { s in
              Button { transcriptService.selectSession(for: entity.id, sessionId: s.id) } label: {
                HStack { Text(s.title); if s.id == snap.activeSessionId { Image(systemName: "checkmark") } }
              }
            }
          } label: {
            HStack(spacing: 4) {
              Text(activeSession?.title ?? entity.windowTitle).font(.system(size: 11, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
              Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold)).foregroundColor(palette.textSecondary)
            }
          }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        } else {
          Text(activeSession?.title ?? appSnap?.headerTitle ?? digest?.headerTitle ?? (isCliLike ? "\(entity.name) · 本地终端代理" : entity.summary))
            .font(.system(size: 11, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
        }
        Spacer(minLength: 4)
        if let snap = sessionSnap, !snap.turns.isEmpty { Text("\(snap.turns.count) 条").stagePill(fg: palette.textMuted, bg: palette.inputBg, size: 9.5, design: .monospaced, hPad: 6, vPad: 2) }
        else if let appSnap, appSnap.flavor == .finder { Text("\(appSnap.files.count) 项").stagePill(fg: palette.textMuted, bg: palette.inputBg, size: 9.5, design: .monospaced, hPad: 6, vPad: 2) }
        if !hideExpandButton && entity.windowCount > 0 {
          Button(action: onTap) {
            HStack(spacing: 3) { Text("真窗操控"); Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .bold)) }
              .stagePill(fg: palette.accent, bg: palette.accentSoft, size: 9.5, hPad: 7, vPad: 2.5)
          }.buttonStyle(.plain)
        } else if isCliLike { Text("直连就绪").font(.system(size: 9.5, weight: .medium)).foregroundColor(palette.liveGreen) }
      }.padding(.horizontal, 12).padding(.vertical, 7)

      Divider().overlay(palette.rimBorder.opacity(0.6))

      ScrollViewReader { proxy in
        ScrollView(.vertical, showsIndicators: true) {
          VStack(alignment: .leading, spacing: 9) {
            if let snap = sessionSnap {
              if !snap.turns.isEmpty { ForEach(snap.turns.suffix(24)) { sessionTurnView($0, palette) } }
              else { emptyBox(activeSession?.title ?? entity.name, "当前选中会话暂无最终回复记录，可切换上方会话或直接在下方输入对话。", palette) }
            } else if let appSnap { nativeAppBody(appSnap, palette) }
            else if let digest, !digest.items.isEmpty {
              ForEach(digest.items) { digestRow($0, palette) }
              if digest.hasVisualMediaHint, let thumb = digest.previewThumbnail { HStack { Spacer(); previewImg(thumb, maxH: 130, palette); Spacer() }.padding(.top, 4) }
            } else if !storedMsgs.isEmpty && (entity.windowCount == 0 || entity.kind != .agent) {
              ForEach(storedMsgs.suffix(30)) { msg in
                let mine = (msg.role == "user" || msg.role == "me")
                VStack(alignment: mine ? .trailing : .leading, spacing: 2.5) {
                  HStack(spacing: 5) {
                    Text(mine ? "› \(msg.author)" : "‹ \(msg.author)").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(mine ? palette.accent : palette.liveGreen)
                    Text(msg.timeLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(palette.textMuted)
                  }
                  bubble(msg.text, fg: palette.textPrimary, bg: mine ? palette.accentSoft : palette.inputBg, radius: 10, selectable: true)
                }.frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
              }
            } else if let thumb = digest?.previewThumbnail { previewImg(thumb, maxH: nil, palette) }
            else {
              emptyBox(entity.windowTitle.isEmpty ? "\(entity.name) 就绪" : entity.windowTitle,
                       entity.windowCount > 0 ? "正在装载内容，或点击右上「真窗操控」在真实窗口内直接操作。" : "本地终端直连就绪，可在下方直接下发指令。", palette)
            }
            Color.clear.frame(height: 1).id("bottom-anchor")
          }.padding(11)
        }
        .overlay(alignment: .top) { LinearGradient(colors: [cardBg, cardBg.opacity(0)], startPoint: .top, endPoint: .bottom).frame(height: 14).allowsHitTesting(false) }
        .onAppear { if sessionSnap != nil || digest != nil { proxy.scrollTo("bottom-anchor", anchor: .bottom) } }
        .onChange(of: sessionSnap?.turns.last?.id) { withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo("bottom-anchor", anchor: .bottom) } }
        .onChange(of: digest?.updatedAt) { withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo("bottom-anchor", anchor: .bottom) } }
        .onChange(of: storedMsgs.count) { withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo("bottom-anchor", anchor: .bottom) } }
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).background(cardBg)
  }

  private func headerIcon(_ snap: AppCardSnapshot?, _ cli: Bool) -> String {
    guard let snap else { return cli ? "terminal.fill" : (entity.kind == .agent ? "sparkles" : "bubble.left.and.bubble.right.fill") }
    switch snap.flavor {
    case .finder: return "folder.fill"; case .terminal: return "terminal.fill"; case .systemSettings: return "gearshape.fill"
    case .notes: return "note.text"; case .flclash: return "bolt.shield.fill"; case .genericApp: return "macwindow"
    }
  }

  private func bubble(_ text: String, fg: Color, bg: Color, radius: CGFloat = 11, selectable: Bool = false) -> some View {
    let t = Text(text).font(.system(size: 11.5)).foregroundColor(fg).padding(.horizontal, 10).padding(.vertical, 6.5).background(bg, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    return Group { if selectable { t.textSelection(.enabled) } else { t } }
  }

  private func emptyBox(_ title: String, _ body: String, _ palette: StagePalette) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary)
      Text(body).font(.system(size: 11)).foregroundColor(palette.textSecondary)
    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
  }

  private func previewImg(_ img: NSImage, maxW: CGFloat? = nil, maxH: CGFloat?, _ palette: StagePalette) -> some View {
    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: maxW, maxHeight: maxH)
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous)).overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.rimBorder, lineWidth: 1))
      .contentShape(Rectangle()).highPriorityGesture(TapGesture().onEnded { ImagePreviewPanel.shared.show(img) }).help("点击放大")
  }

  @ViewBuilder
  private func nativeAppBody(_ appSnap: AppCardSnapshot, _ palette: StagePalette) -> some View {
    switch appSnap.flavor {
    case .finder:
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      let dirs = [("下载", "\(home)/Downloads"), ("桌面", "\(home)/Desktop"), ("文稿", "\(home)/Documents"), ("MacStage", AppPaths.projectRoot)]
      VStack(alignment: .leading, spacing: 7) {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 5) {
            ForEach(dirs, id: \.1) { label, path in
              let isCur = appCardService.finderFolderOverrideByEntityId[entity.id] == path
                || (appCardService.finderFolderOverrideByEntityId[entity.id] == nil && appSnap.subtitle.hasSuffix(URL(fileURLWithPath: path).lastPathComponent))
              Button(label) { appCardService.setFinderDirectory(path, for: entity.id) }.buttonStyle(.plain)
                .stagePill(fg: isCur ? palette.accent : palette.textSecondary, bg: isCur ? palette.accentSoft : palette.inputBg, size: 10, weight: isCur ? .semibold : .medium, hPad: 8, vPad: 3.5)
            }
          }
        }
        Text(appSnap.subtitle).font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted).lineLimit(1)
        if appSnap.files.isEmpty { Text("当前目录为空").font(.system(size: 11)).foregroundColor(palette.textSecondary).padding(8) }
        else {
          ForEach(appSnap.files.prefix(16)) { f in
            HStack(spacing: 8) {
              Image(nsImage: FinderFileIconCache.icon(for: f.path, isDirectory: f.isDirectory)).resizable().frame(width: 18, height: 18)
              Text(f.name).font(.system(size: 11, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1); Spacer()
              Text(f.sizeText).font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted)
            }
            .padding(.horizontal, 8).padding(.vertical, 5).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle()).onDrag { NSItemProvider(object: URL(fileURLWithPath: f.path) as NSURL) }
            .onTapGesture(count: 2) {
              if f.isDirectory { appCardService.setFinderDirectory(f.path, for: entity.id) }
              else { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)]) }
            }
          }
        }
      }
    case .terminal:
      Text(appSnap.monospacedBody ?? "终端待命中…").font(.system(size: 10.5, design: .monospaced))
        .foregroundColor(palette.isDark ? Color(red: 0.86, green: 0.92, blue: 0.96) : Color(red: 0.14, green: 0.17, blue: 0.22))
        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(9)
        .background(palette.isDark ? Color.black.opacity(0.42) : Color.black.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    case .flclash:
      let fc = store.widgetsTelemetry.flclash
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Circle().fill(fc.running ? palette.liveGreen : palette.urgentAmber).frame(width: 7, height: 7)
          Text(fc.primaryNode).font(.system(size: 12, weight: .semibold)).foregroundColor(palette.textPrimary); Spacer()
          if let d = fc.proxyDelayMs { Text("\(d)ms").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundColor(d > 600 ? palette.urgentAmber : palette.liveGreen) }
        }.padding(9).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
        FlClashModeStrip(currentMode: fc.mode, palette: palette, labels: [("rule", "规则模式"), ("global", "全局代理"), ("direct", "直接连接")]) { store.selectFlClashMode($0) }
        if let grp = fc.groups.first(where: { $0.name == fc.primaryGroup }) ?? fc.groups.first {
          ForEach(grp.proxies.prefix(10), id: \.self) { proxy in
            let sel = (proxy == grp.selected)
            Button { store.selectFlClashProxy(groupName: grp.name, proxyName: proxy) } label: {
              HStack {
                Text(proxy).font(.system(size: 11, weight: sel ? .semibold : .regular)).foregroundColor(sel ? palette.accent : palette.textPrimary).lineLimit(1); Spacer()
                if sel { Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundColor(palette.accent) }
              }.padding(.horizontal, 9).padding(.vertical, 5).background(sel ? palette.accentSoft : palette.inputBg, in: RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain)
          }
        }
      }
    case .systemSettings, .notes, .genericApp:
      VStack(alignment: .leading, spacing: 6) {
        Text(appSnap.subtitle).font(.system(size: 10, weight: .medium)).foregroundColor(palette.textMuted)
        if appSnap.items.isEmpty {
          Text("已就绪，点击右上「真窗操控」进入 \(entity.name) 原生窗口操作。").font(.system(size: 11)).foregroundColor(palette.textSecondary)
            .padding(9).frame(maxWidth: .infinity, alignment: .leading).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
        } else {
          ForEach(Array(appSnap.items.enumerated()), id: \.offset) { _, line in
            Text(line).font(.system(size: 11)).foregroundColor(palette.textPrimary).textSelection(.enabled)
              .padding(.horizontal, 9).padding(.vertical, 5.5).frame(maxWidth: .infinity, alignment: .leading).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          }
        }
      }
    }
  }

  @ViewBuilder
  private func sessionTurnView(_ turn: SessionTurn, _ palette: StagePalette) -> some View {
    switch turn.role {
    case .user:
      VStack(alignment: .trailing, spacing: 3) {
        HStack(spacing: 5) {
          if !turn.timestampLabel.isEmpty { Text(turn.timestampLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(palette.textMuted) }
          Text("› \(turn.author)").font(.system(size: 9.5, weight: .semibold, design: .monospaced)).foregroundColor(palette.accent)
        }
        bubble(turn.text, fg: palette.isDark ? .white : Color(red: 0.08, green: 0.14, blue: 0.08),
               bg: palette.isDark ? palette.accent.opacity(0.22) : Color(red: 0.85, green: 0.92, blue: 0.80), radius: 12, selectable: true)
      }.frame(maxWidth: .infinity, alignment: .trailing)
    case .assistant:
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) {
          Text("‹ \(turn.author)").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(palette.liveGreen)
          if let m = turn.modelLabel, !m.isEmpty { Text(m).stagePill(fg: palette.textSecondary, bg: palette.cardBg, size: 9, design: .monospaced, hPad: 5, vPad: 1) }
          if turn.toolCount > 0 { Text("工具 ×\(turn.toolCount)").stagePill(fg: palette.accent, bg: palette.accentSoft, size: 9, design: .monospaced, hPad: 5, vPad: 1) }
          Spacer()
          if !turn.timestampLabel.isEmpty { Text(turn.timestampLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(palette.textMuted) }
        }
        VStack(alignment: .leading, spacing: 6) {
          ForEach(Array(MarkdownLite.codeBlocks(turn.text).enumerated()), id: \.offset) { _, seg in
            if seg.isCode {
              ScrollView(.horizontal, showsIndicators: false) {
                Text(seg.content).font(.system(size: 10.5, design: .monospaced))
                  .foregroundColor(palette.isDark ? Color(red: 0.88, green: 0.92, blue: 0.98) : Color(red: 0.14, green: 0.16, blue: 0.22)).textSelection(.enabled).padding(8)
              }.frame(maxWidth: .infinity, alignment: .leading).background(palette.isDark ? Color.black.opacity(0.42) : Color.black.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
              Text(MarkdownLite.render(seg.content)).font(.system(size: 11.5)).lineSpacing(3.2).foregroundColor(palette.textPrimary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
          }
        }
      }.padding(9).frame(maxWidth: .infinity, alignment: .leading).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    case .status:
      HStack(spacing: 6) {
        Circle().fill(palette.accent).frame(width: 5, height: 5)
        Text(turn.text).font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundColor(palette.accent)
        if !turn.timestampLabel.isEmpty { Spacer(); Text(turn.timestampLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(palette.textMuted) }
      }.padding(.horizontal, 9).padding(.vertical, 4.5).background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
  }

  @ViewBuilder
  private func digestRow(_ line: DigestLineItem, _ palette: StagePalette) -> some View {
    switch line.role {
    case .timestamp:
      HStack { Spacer(); Text(line.text).stagePill(fg: palette.textMuted, bg: palette.inputBg, size: 9.5, design: .monospaced, hPad: 8, vPad: 2); Spacer() }
    case .outgoing:
      HStack { Spacer(minLength: 36); bubble(line.text, fg: palette.isDark ? .white : Color(red: 0.08, green: 0.16, blue: 0.08), bg: palette.isDark ? palette.liveGreen.opacity(0.26) : Color(red: 0.78, green: 0.93, blue: 0.74)) }
    case .incoming:
      HStack {
        if let img = line.inlineImage { previewImg(img, maxW: 210, maxH: 110, palette) } else { bubble(line.text, fg: palette.textPrimary, bg: palette.inputBg) }
        Spacer(minLength: 36)
      }
    case .status:
      HStack(spacing: 6) { Circle().fill(palette.accent).frame(width: 5.5, height: 5.5); Text(line.text).font(.system(size: 10.5, weight: .medium, design: .monospaced)).foregroundColor(palette.accent).lineLimit(2) }
        .padding(.horizontal, 9).padding(.vertical, 5).background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    case .header, .body:
      Text(line.text).font(.system(size: 11.5)).foregroundColor(palette.textPrimary).padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
  }
}

private enum FinderFileIconCache {
  private static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 256; return c }()
  @MainActor static func icon(for path: String, isDirectory: Bool) -> NSImage {
    let ext = (path as NSString).pathExtension.lowercased()
    let key = (ext == "app" ? "app:\(path)" : (isDirectory ? "__dir__" : (ext.isEmpty ? "__file__" : "ext:\(ext)"))) as NSString
    if let hit = cache.object(forKey: key) { return hit }
    let img = ext == "app" ? NSWorkspace.shared.icon(forFile: path)
      : (isDirectory ? NSWorkspace.shared.icon(for: .folder)
        : (ext.isEmpty ? NSWorkspace.shared.icon(forFile: path) : (UTType(filenameExtension: ext).map { NSWorkspace.shared.icon(for: $0) } ?? NSWorkspace.shared.icon(forFile: path))))
    img.size = NSSize(width: 24, height: 24); cache.setObject(img, forKey: key); return img
  }
}

// MARK: - Top Bar Quota Marquee & Ribbon Selector Strip

private struct LiveAppQuotaStripView: View {
  @EnvironmentObject var store: MissionStore
  let items: [LiveAppQuotaChipItem]; let layoutMode: QuotaBarLayoutMode; let availableWidth: CGFloat; let palette: StagePalette
  let onSelectEntity: (String) -> Void; let onEditAlias: (String) -> Void; let onRefresh: () -> Void

  var body: some View {
    if items.isEmpty {
      HStack(spacing: 5) {
        Text("暂无已打开 App 本地额度").font(.system(size: 10)).foregroundColor(palette.textMuted)
        Button(action: onRefresh) {
          Image(systemName: "arrow.clockwise").font(.system(size: 9.5, weight: .semibold)).foregroundColor(palette.textSecondary).stageIconCircle(palette: palette, size: 17)
        }.buttonStyle(.plain).help("重新读取本机 App 实时订阅缓存（不含 Magpie）")
      }.padding(.horizontal, 8).padding(.vertical, 4).stageCapsule(palette: palette, fill: palette.cardElevatedBg.opacity(0.65), border: palette.rimBorder.opacity(0.7), lineWidth: 0.75)
    } else {
      HorizontalMarqueeView(width: availableWidth, height: 36, gap: 24, speed: 28,
                            signature: "\(layoutMode.rawValue)|\(items.map(\.id).joined(separator: ";"))",
                            isSpatialMode: store.viewMode == .spatial, alwaysMarquee: items.count >= 2, pauseOnHover: true) { _ in
        if layoutMode == .twoByTwo {
          HStack(spacing: 5) {
            ForEach(Array(stride(from: 0, to: items.count, by: 2)), id: \.self) { i in
              VStack(alignment: .leading, spacing: 2) { quotaChip(items[i], compact: true); if i + 1 < items.count { quotaChip(items[i + 1], compact: true) } }
            }
          }
        } else { HStack(spacing: 6) { ForEach(items) { quotaChip($0, compact: false) } } }
      }
    }
  }

  private func quotaChip(_ item: LiveAppQuotaChipItem, compact: Bool) -> some View {
    let appTint = StageAppColors.color(entityId: item.entityId, name: item.appName, isDark: palette.isDark)
    let qTint = StageAppColors.quotaColor(item.healthLevel, isDark: palette.isDark)
    let isActive = item.entityId == store.activeEntityId, pct = StageViewMath.clampedPercent(item.primaryWindow.remainingPercent)
    let bal = (item.primaryWindow.label == "余额") ? item.primaryWindow.display : nil, barW: CGFloat = compact ? 18 : 22

    return Button { onSelectEntity(item.entityId) } label: {
      HStack(spacing: compact ? 4 : 5) {
        RealAppIconView(appPath: item.appPath, bundleId: item.bundleId, fallbackName: item.appName, size: compact ? 10.5 : 13, cornerRadius: compact ? 2.5 : 3)
        Text(item.chipLabel).font(.system(size: compact ? 9 : 10, weight: .semibold)).foregroundColor(appTint).lineLimit(1)
        if let bal, !bal.isEmpty {
          Text(bal).font(.system(size: compact ? 8.5 : 10, weight: .bold, design: .monospaced)).monospacedDigit().foregroundColor(palette.liveGreen).lineLimit(1)
        } else {
          ZStack(alignment: .leading) {
            Capsule().fill(qTint.opacity(0.20))
            Capsule().fill(qTint).frame(width: max(compact ? 2 : 2.5, barW * CGFloat(item.primaryExpired ? 0 : Double(pct) / 100)))
          }.frame(width: barW, height: compact ? 3.5 : 4)
          Text(item.primaryExpired ? "已重置" : "\(QuotaFormat.shortLabel(item.primaryWindow.label)) \(pct)%")
            .font(.system(size: compact ? 8.5 : 10, weight: .bold, design: .monospaced)).monospacedDigit().foregroundColor(qTint).lineLimit(1)
        }
        if !compact, let sec = item.secondaryWindow {
          let secTint = StageAppColors.quotaColor(QuotaHealthLevel.from(remainingPercent: sec.remainingPercent, isExpired: sec.isExpired(updatedAt: item.updatedAt)), isDark: palette.isDark)
          Text("\(QuotaFormat.shortLabel(sec.label)) \(StageViewMath.clampedPercent(sec.remainingPercent))%").font(.system(size: 9, weight: .semibold, design: .monospaced)).monospacedDigit().foregroundColor(secTint).lineLimit(1)
        }
        if let spd = item.speed {
          let spdTint = StageAppColors.speedColor(TokenSpeedLevel.from(tokensPerSecond: spd.tokensPerSecond), isLive: spd.isLive(), isDark: palette.isDark)
          HStack(spacing: compact ? 1 : 1.5) {
            Image(systemName: "bolt.fill").font(.system(size: compact ? 6.5 : 7.5, weight: .bold))
            Text(spd.compactText).font(.system(size: compact ? 8 : 9, weight: .semibold, design: .monospaced)).monospacedDigit()
          }.foregroundColor(spdTint).lineLimit(1)
        }
      }
      .padding(.horizontal, compact ? 6 : 8).frame(height: compact ? 16.5 : 25)
      .background(Capsule().fill(appTint.opacity(isActive ? (palette.isDark ? 0.22 : 0.15) : (palette.isDark ? 0.13 : 0.09))))
      .overlay(Capsule().strokeBorder(appTint.opacity(isActive ? 0.88 : 0.56), lineWidth: isActive ? 1.1 : (compact ? 0.75 : 0.8)))
    }
    .buttonStyle(.plain).help(tooltipText(item))
    .contextMenu {
      if store.ribbonPinnedIds.contains(item.entityId) {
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
  }

  private func tooltipText(_ item: LiveAppQuotaChipItem) -> String {
    var head = "\(item.appName)（\(item.source)）"
    if !item.accountUser.isEmpty && item.accountUser != "local" { head += " · \(QuotaFormat.maskedUser(item.accountUser))" }
    if let p = item.plan, !p.isEmpty { head += " [\(p)]" }
    var lines = [head]
    if item.primaryWindow.label == "余额", let bal = item.primaryWindow.display, !bal.isEmpty { lines.append("账户余额：\(bal)") }
    else {
      let r = item.primaryExpired ? "（已重置）" : (QuotaFormat.shortReset(item.primaryWindow.resetsAt).map { "（\($0)后重置）" } ?? "")
      lines.append("\(item.primaryWindow.pool.map { "\($0) · " } ?? "")\(item.primaryWindow.label)：剩余 \(StageViewMath.clampedPercent(item.primaryWindow.remainingPercent))%\(r)")
    }
    if let sec = item.secondaryWindow { lines.append("\(sec.pool.map { "\($0) · " } ?? "")\(sec.label)：剩余 \(StageViewMath.clampedPercent(sec.remainingPercent))%\(QuotaFormat.shortReset(sec.resetsAt).map { "（\($0)后重置）" } ?? "")") }
    if let spd = item.speed { lines.append("\(spd.isLive() ? "实时输出速度" : "最近输出速度")：\(spd.detailText)\(spd.model.map { " · \(QuotaFormat.shortModel($0))" } ?? "")") }
    if let upd = item.updatedAt { lines.append("缓存更新于 \(QuotaFormat.ageShort(upd))（\(item.source == "Magpie" ? "聚合器补全" : "本机直读") · 点击聚焦）") }
    return lines.joined(separator: "\n")
  }
}

struct RibbonSelectorStripView: View {
  @EnvironmentObject var store: MissionStore
  @State private var aliasTarget: StageEntity? = nil; @State private var aliasDraft = ""

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.ribbonVisibleEntities().first
    GeometryReader { geo in
      let totalW = max(720, geo.size.width), isWide = totalW >= 1650, composerW: CGFloat = isWide ? 240 : 206
      let middleAvail = max(360, totalW - 26 - (composerW + 84 + (store.ribbonMaxColumns == 1 ? 114 : 0) + 24) - 44)
      let quotaW = min(isWide ? 520 : 400, max(240, floor(middleAvail * 0.44)))

      HStack(spacing: 8) {
        HStack(spacing: 6) {
          Button { store.toggleQuotaBarLayoutMode() } label: {
            Image(systemName: store.quotaBarLayoutMode == .twoByTwo ? "square.grid.2x2" : "rectangle.split.3x1")
              .font(.system(size: 10, weight: .semibold)).foregroundColor(palette.textSecondary).stageIconCircle(palette: palette, size: 24, fill: palette.cardElevatedBg, border: true)
          }.buttonStyle(.plain).fixedSize().help(store.quotaBarLayoutMode == .twoByTwo ? "当前：双排显示（点击切换单排）" : "当前：单排显示（点击切换双排）")

          LiveAppQuotaStripView(
            items: store.runningDirectQuotaChips(), layoutMode: store.quotaBarLayoutMode, availableWidth: quotaW, palette: palette,
            onSelectEntity: { store.focusRibbonEntity($0) },
            onEditAlias: { eid in if let t = store.entities.first(where: { $0.id == eid }) { aliasDraft = store.windowAliases[t.id] ?? t.windowBadge ?? ""; aliasTarget = t } },
            onRefresh: { Task { await store.refreshQuotaAccounts(force: true); store.showToast("已重读本机 App 实时订阅与速度日志") } }
          )
          Rectangle().fill(palette.rimBorder.opacity(0.45)).frame(width: 0.75, height: 18)
        }.padding(.leading, 12)

        AgentTickerView(fixedWidth: max(200, middleAvail - quotaW - 20), height: 28, fontSize: 13.5)
        if let activeEnt { FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: true).frame(width: composerW) }

        if store.ribbonMaxColumns == 1 {
          Button { store.toggleFocusRightShelf() } label: {
            Label(store.focusRightShelfOpen ? "收起中转篮" : "中转篮", systemImage: store.focusRightShelfOpen ? "sidebar.right" : "tray.2")
              .font(.system(size: 10.5, weight: .medium)).foregroundColor(store.focusRightShelfOpen ? palette.accent : palette.textPrimary)
              .padding(.horizontal, 8.5).padding(.vertical, 4).stageCapsule(palette: palette, fill: store.focusRightShelfOpen ? palette.accentSoft : palette.cardElevatedBg)
          }.buttonStyle(.plain).help("展开/收起右侧中转篮（快捷键 ⌃⌥S）")
          if let activeEnt {
            Button { store.explicitActivateEntityApp(activeEnt) } label: {
              Image(systemName: "arrow.up.forward.app").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textSecondary)
                .stageIconCircle(palette: palette, size: 22, fill: palette.cardElevatedBg, border: true)
            }.buttonStyle(.plain).help("前置原窗口")
          }
        }
        Button { store.fetchFinderSelectionToShelf() } label: {
          Label("采集访达", systemImage: "doc.viewfinder").font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.textPrimary)
            .padding(.horizontal, 8.5).padding(.vertical, 4).stageCapsule(palette: palette)
        }.buttonStyle(.plain).padding(.trailing, 12)
      }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }.frame(height: 36)
      .popover(item: $aliasTarget) { t in
        VStack(alignment: .leading, spacing: 10) {
          Text("为「\(t.name)」设置窗口标识（如账号名）").font(.system(size: 12.5, weight: .semibold))
          TextField("例如：工作号 / 主力号 / Flow", text: $aliasDraft).textFieldStyle(.roundedBorder).frame(width: 220)
          HStack { Spacer(); Button("取消") { aliasTarget = nil }; Button("保存") { store.setWindowAlias(t.id, alias: aliasDraft); aliasTarget = nil }.buttonStyle(.borderedProminent) }
        }.padding(14)
      }
  }
}

// MARK: - 40pt Unified Bottom Control Rail (PERF-002 Isolated Hover & Slider)

struct RibbonBottomScrollBarView: View {
  @EnvironmentObject var store: MissionStore
  @State private var dockPopoverOpen = false

  var body: some View {
    let palette = StagePalette(theme: store.theme), vp = store.ribbonViewport(), ordered = store.ribbonOrderedEntities()
    let total = ordered.count, isReduced = store.ribbonEffectiveColumns < min(store.ribbonMaxColumns, total)

    HStack(spacing: 9) {
      RailHoverButton(palette: palette, active: false, action: { store.openMacApplicationsLauncher() }) {
        RealAppIconView(appPath: "/System/Applications/Apps.app", bundleId: nil, fallbackName: "应用", size: 22, cornerRadius: 6)
      }
      .help("打开 macOS 应用程序（右键可打开 /Applications 文件夹）")
      .contextMenu {
        Button("打开系统应用程序（Apps）") { store.openMacApplicationsLauncher() }
        Button("在访达中打开 /Applications") { store.openApplicationsFolderInFinder() }
      }

      if store.dockLauncherEnabled {
        let runningBids = Set(ordered.map { $0.bundleId.lowercased() }.filter { !$0.isEmpty })
        let runningPaths = Set(ordered.compactMap(\.appPath).filter { !$0.isEmpty })
        let activeBids = Set(store.runningApps.map { $0.bundleId.lowercased() }.filter { !$0.isEmpty })
        let inlineApps = Array(store.dockLauncherApps.filter {
          let bid = $0.bundleId.lowercased()
          return !((!bid.isEmpty && runningBids.contains(bid)) || runningPaths.contains($0.appPath))
        }.prefix(store.dockLauncherInlineCount))

        HStack(spacing: 4) {
          RailHoverButton(palette: palette, active: dockPopoverOpen, action: {
            store.refreshSystemDockStatus()
            if store.dockLauncherApps.isEmpty { store.importAppsFromSystemDock(showFeedback: false) }
            dockPopoverOpen.toggle()
          }) {
            Image(systemName: "dock.rectangle").font(.system(size: 13.5, weight: .semibold)).foregroundColor(dockPopoverOpen ? palette.accent : palette.textSecondary)
          }
          .help("程序坞常用 App（\(store.dockLauncherApps.count)）· 右键可同步或隐藏")
          .contextMenu {
            Button("从系统程序坞重新同步") { store.importAppsFromSystemDock(showFeedback: true) }
            Button("打开系统「桌面与程序坞」设置…") { store.openSystemDockSettings() }
            Divider(); Button("隐藏底栏程序坞启动区") { store.setDockLauncherEnabled(false) }
          }
          .popover(isPresented: $dockPopoverOpen, arrowEdge: .top) { dockPopover(palette, activeBids: activeBids, runningPaths: runningPaths) }

          ForEach(inlineApps) { item in
            InlineDockAppButton(item: item, isRunningNoWin: !item.bundleId.isEmpty && activeBids.contains(item.bundleId.lowercased()), palette: palette)
          }
        }
      }

      Rectangle().fill(palette.rimBorder.opacity(0.6)).frame(width: 0.75, height: 20)

      HStack(spacing: 2) {
        ForEach([1, 2, 3], id: \.self) { cols in
          let active = store.ribbonMaxColumns == cols
          Button((active && isReduced) ? "\(cols)栏→\(store.ribbonEffectiveColumns)" : "\(cols)栏") { store.setRibbonMaxColumns(cols) }
            .font(.system(size: 11, weight: active ? .semibold : .medium)).foregroundColor(active ? palette.onAccent : palette.textSecondary)
            .padding(.horizontal, 8).frame(height: 24).background(Capsule().fill(active ? palette.accent : .clear)).buttonStyle(.plain)
            .help((active && isReduced) ? "为保持各栏严格等宽且零重叠，受 App 系统最小宽度限制已自动降为 \(store.ribbonEffectiveColumns) 栏"
                  : (cols == 1 ? "1 栏聚焦（快捷键 ⌃⌥2）" : "\(cols) 栏并排（快捷键 ⌃⌥\(cols + 1)）"))
        }
      }.padding(2.5).stageCapsule(palette: palette, fill: palette.inputBg.opacity(0.88), border: palette.rimBorder.opacity(0.75), lineWidth: 0.75).fixedSize()

      RailArrowButton(systemName: "chevron.left", enabled: vp.canScrollLeft, palette: palette, help: "向左滚动未固定栏（⌃⌥←）") { store.scrollRibbon(delta: -1) }
      RibbonAppTrackView(ordered: ordered, vp: vp, activeId: store.activeEntityId, pinnedSet: Set(store.ribbonPinnedIds), palette: palette,
                         onReorder: { store.reorderRibbonEntity(id: $0, toIndex: $1) }, onFocus: { store.focusRibbonEntity($0) }, onTogglePinToFront: { store.togglePinToFrontRibbonEntity($0) })
      RailArrowButton(systemName: "chevron.right", enabled: vp.canScrollRight, palette: palette, help: "向右滚动未固定栏（⌃⌥→）") { store.scrollRibbon(delta: 1) }
      RibbonSliderCluster(vp: vp, total: total, palette: palette)
    }
    .padding(.horizontal, 12).frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      if store.stageBarsDynamicBackground { StageBarDynamicBackdropView(theme: store.theme, edge: .bottom).clipShape(Capsule()) }
      else { Capsule().fill(.ultraThinMaterial).overlay(Capsule().fill(palette.panelBg)) }
    }
    .overlay(Capsule().strokeBorder(LinearGradient(colors: [palette.rimBorder, palette.rimBorder.opacity(0.55)], startPoint: .top, endPoint: .bottom), lineWidth: 0.9))
  }

  private func dockPopover(_ palette: StagePalette, activeBids: Set<String>, runningPaths: Set<String>) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      PopoverHeader(title: "程序坞（\(store.dockLauncherApps.count)）") {
        Button { store.importAppsFromSystemDock(showFeedback: true) } label: {
          Label("同步", systemImage: "arrow.clockwise").stagePill(fg: palette.textSecondary, bg: palette.inputBg, size: 11, hPad: 8, vPad: 4)
        }.buttonStyle(.plain).help("只读刷新 ~/Library/Preferences/com.apple.dock.plist")
      }
      if !store.systemDockAutoHidden {
        HStack(spacing: 8) {
          Circle().fill(palette.urgentAmber).frame(width: 6, height: 6)
          Text("开启系统「自动隐藏程序坞」可释放底部空间").font(.system(size: 11)).foregroundColor(palette.textSecondary).lineLimit(1); Spacer(minLength: 4)
          Button("去设置") { dockPopoverOpen = false; store.openSystemDockSettings() }.buttonStyle(.plain).stagePill(fg: palette.accent, bg: palette.accentSoft, weight: .semibold, hPad: 8, vPad: 3.5)
        }.padding(.horizontal, 9).padding(.vertical, 6).background(palette.urgentAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      }
      if store.dockLauncherApps.isEmpty {
        VStack(spacing: 6) {
          Text("暂未读取到系统程序坞应用").font(.system(size: 11.5)).foregroundColor(palette.textMuted)
          Button("立即导入") { store.importAppsFromSystemDock(showFeedback: true) }.buttonStyle(.bordered).controlSize(.small)
        }.frame(maxWidth: .infinity).padding(.vertical, 18)
      } else {
        ScrollView {
          LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 8) {
            ForEach(store.dockLauncherApps) { item in
              let running = (!item.bundleId.isEmpty && activeBids.contains(item.bundleId.lowercased())) || runningPaths.contains(item.appPath)
              Button { dockPopoverOpen = false; store.launchOrFocusDockApp(item) } label: {
                VStack(spacing: 4) {
                  RealAppIconView(appPath: item.appPath, bundleId: item.bundleId.isEmpty ? nil : item.bundleId, fallbackName: item.name, size: 32, cornerRadius: 7.5)
                  Text(item.name).font(.system(size: 10, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1)
                  Circle().fill(running ? palette.liveGreen : .clear).frame(width: 4.5, height: 4.5)
                }.padding(.vertical, 5).padding(.horizontal, 4).frame(maxWidth: .infinity).background(palette.inputBg.opacity(0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
              }.buttonStyle(.plain).contextMenu {
                Button("打开「\(item.name)」") { dockPopoverOpen = false; store.launchOrFocusDockApp(item) }
                Button("从常用列表移除") { store.removeDockLauncherApp(id: item.id) }
              }
            }
          }.padding(.vertical, 2)
        }.frame(maxHeight: 280)
      }
    }.padding(12).frame(width: 396).background(palette.panelBg).preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

private struct RailHoverButton<Content: View>: View {
  let palette: StagePalette; let active: Bool; let action: () -> Void; @ViewBuilder let content: () -> Content
  @State private var hovered = false
  var body: some View {
    Button(action: action) {
      content().frame(width: 30, height: 30)
        .background((active || hovered) ? palette.cardElevatedBg : palette.inputBg.opacity(0.72), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(active ? palette.accent.opacity(0.82) : palette.rimBorder.opacity(hovered ? 0.95 : 0.65), lineWidth: active ? 1 : 0.75))
        .scaleEffect(hovered ? 1.05 : 1).animation(.easeOut(duration: 0.14), value: hovered)
    }.buttonStyle(.plain).fixedSize().onHover { hovered = $0 }
  }
}

private struct InlineDockAppButton: View {
  @EnvironmentObject var store: MissionStore
  let item: SystemDockAppItem; let isRunningNoWin: Bool; let palette: StagePalette
  @State private var hovered = false
  var body: some View {
    Button { store.launchOrFocusDockApp(item) } label: {
      ZStack(alignment: .bottom) {
        RealAppIconView(appPath: item.appPath, bundleId: item.bundleId.isEmpty ? nil : item.bundleId, fallbackName: item.name, size: 20, cornerRadius: 5)
          .frame(width: 24, height: 24).background(hovered ? palette.cardElevatedBg : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
          .scaleEffect(hovered ? 1.12 : 1).animation(.easeOut(duration: 0.12), value: hovered)
        if isRunningNoWin { Circle().fill(palette.liveGreen).frame(width: 3.5, height: 3.5).offset(y: 1.5) }
      }
    }.buttonStyle(.plain).fixedSize().onHover { hovered = $0 }.help("启动 \(item.name)").contextMenu {
      Button("打开「\(item.name)」") { store.launchOrFocusDockApp(item) }
      Button("从底栏移除") { store.removeDockLauncherApp(id: item.id) }
      Divider(); Button("从系统程序坞重新同步") { store.importAppsFromSystemDock(showFeedback: true) }
    }
  }
}

private struct RailArrowButton: View {
  let systemName: String; let enabled: Bool; let palette: StagePalette; let help: String; let action: () -> Void
  @State private var hovered = false
  var body: some View {
    Button(action: action) {
      Image(systemName: systemName).font(.system(size: 10.5, weight: .semibold)).foregroundColor(enabled ? palette.textPrimary : palette.textMuted.opacity(0.38))
        .frame(width: 26, height: 26).background(Circle().fill(hovered && enabled ? palette.cardElevatedBg : .clear))
    }.buttonStyle(.plain).disabled(!enabled).onHover { hovered = $0 }.help(help)
  }
}

private struct RibbonAppTrackView: View {
  let ordered: [StageEntity]; let vp: RibbonStrip.Viewport; let activeId: String; let pinnedSet: Set<String>; let palette: StagePalette
  let onReorder: (String, Int) -> Void; let onFocus: (String) -> Void; let onTogglePinToFront: (String) -> Void
  @State private var draggingId: String? = nil; @State private var dragActive = false

  var body: some View {
    let total = ordered.count, visibleSet = Set(vp.visibleIds), frozenSet = Set(vp.frozenIds)
    GeometryReader { geo in
      let trackW = max(1, geo.size.width), segW = trackW / CGFloat(max(1, total))
      ZStack(alignment: .leading) {
        Capsule().fill(palette.inputBg.opacity(palette.isDark ? 0.68 : 0.78)).overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.55), lineWidth: 0.75)).frame(height: 32)
        if total == 0 {
          Text("暂无可展示窗口").font(.system(size: 11)).foregroundColor(palette.textMuted).frame(maxWidth: .infinity, maxHeight: 32)
        } else {
          RibbonTrackInteractionLayer(ordered: ordered, visibleSet: visibleSet, pinnedSet: pinnedSet, activeId: activeId,
                                      trackW: trackW, segW: segW, palette: palette, draggingId: $draggingId, dragActive: $dragActive,
                                      onReorder: onReorder, onFocus: onFocus, onTogglePinToFront: onTogglePinToFront) {
            RibbonTrackPillsRow(ordered: ordered, visibleSet: visibleSet, pinnedSet: pinnedSet, frozenSet: frozenSet,
                                frozenCount: vp.frozenCount, activeId: activeId, draggingId: draggingId, dragActive: dragActive, segW: segW, palette: palette)
          }
        }
      }.frame(height: 36).help("单击选中 App · 双击置顶到最前排（再次双击取消）· 左右拖动可自由排序")
    }.frame(height: 36)
  }
}

private struct RibbonTrackPillsRow: View {
  let ordered: [StageEntity]; let visibleSet: Set<String>; let pinnedSet: Set<String>; let frozenSet: Set<String>
  let frozenCount: Int; let activeId: String; let draggingId: String?; let dragActive: Bool; let segW: CGFloat; let palette: StagePalette

  var body: some View {
    let total = ordered.count, pinTint = palette.ribbonPinTint, selectTint = palette.ribbonSelectTint
    HStack(spacing: 0) {
      ForEach(Array(ordered.enumerated()), id: \.element.id) { idx, ent in
        let inVp = visibleSet.contains(ent.id), isPrimary = ent.id == activeId
        let isPinned = pinnedSet.contains(ent.id), isFrozen = frozenSet.contains(ent.id)
        let nextVis = (idx + 1 < total) && visibleSet.contains(ordered[idx + 1].id)
        HStack(spacing: 5) {
          if isPinned && segW >= 52 {
            Image(systemName: isFrozen ? "pin.fill" : "pin").font(.system(size: 8.5, weight: .bold))
              .foregroundColor(isFrozen ? pinTint : pinTint.opacity(0.75)).rotationEffect(.degrees(-25))
          }
          RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: 18, cornerRadius: 4.5)
            .overlay(alignment: .topTrailing) { if isPinned && segW < 52 { Circle().fill(pinTint).frame(width: 5.5, height: 5.5).offset(x: 1.5, y: -1.5) } }
            .shadow(color: Color.black.opacity(0.20), radius: 1.5, y: 0.5)
          if segW >= 58 {
            Text(ent.windowBadge ?? ent.name).font(.system(size: 11.5, weight: (isPrimary || isPinned) ? .semibold : (inVp ? .medium : .regular)))
              .foregroundColor(palette.textPrimary.opacity(isPrimary ? 1 : (isPinned ? 0.95 : (inVp ? 0.92 : 0.78)))).lineLimit(1)
          }
          if isPrimary && segW >= 78 { Circle().fill(isPinned ? pinTint : selectTint).frame(width: 4.5, height: 4.5) }
        }
        .padding(.horizontal, 6).frame(width: segW, height: 32)
        .background { pillBackground(isPinned: isPinned, isPrimary: isPrimary, isFrozen: isFrozen, inVp: inVp) }
        .opacity(dragActive && draggingId == ent.id ? 0.25 : 1)
        .overlay(alignment: .leading) { if idx == frozenCount && frozenCount > 0 { RoundedRectangle(cornerRadius: 1).fill(pinTint.opacity(0.85)).frame(width: 2, height: 18) } }
        .overlay(alignment: .trailing) { if idx < total - 1 && (idx + 1) != frozenCount && !inVp && !nextVis { Rectangle().fill(palette.rimBorder.opacity(0.32)).frame(width: 0.5, height: 13) } }
      }
    }.frame(height: 32).allowsHitTesting(false)
  }

  @ViewBuilder
  private func pillBackground(isPinned: Bool, isPrimary: Bool, isFrozen: Bool, inVp: Bool) -> some View {
    if isPinned || isPrimary || inVp {
      let tint = isPinned ? palette.ribbonPinTint : palette.ribbonSelectTint
      let topA = isPinned ? (isPrimary ? (palette.isDark ? 0.36 : 0.24) : (palette.isDark ? (isFrozen ? 0.21 : 0.14) : (isFrozen ? 0.15 : 0.09)))
        : (isPrimary ? (palette.isDark ? 0.28 : 0.19) : (palette.isDark ? 0.12 : 0.08))
      let botA = isPinned ? (isPrimary ? (palette.isDark ? 0.18 : 0.12) : (palette.isDark ? 0.09 : 0.05)) : (isPrimary ? (palette.isDark ? 0.14 : 0.10) : topA)
      let strokeA = isPinned ? (isPrimary ? 0.32 : (isFrozen ? 0.28 : 0.48)) : (isPrimary ? 0.88 : 0.38)
      Capsule().fill(LinearGradient(colors: [tint.opacity(topA), tint.opacity(botA)], startPoint: .top, endPoint: .bottom))
        .overlay(Capsule().strokeBorder(tint.opacity(strokeA), lineWidth: isPrimary ? (isPinned ? 1 : 1.15) : (isPinned ? 0.85 : 0.75)))
        .overlay {
          if isPinned && (isPrimary || isFrozen) {
            PinShimmerBorderView(tint: tint, lineWidth: isPrimary ? 1.8 : 1.35, cornerRadius: nil, isPrimary: isPrimary, isDark: palette.isDark, animated: true).allowsHitTesting(false)
          }
        }
        .padding(.vertical, 2.5).padding(.horizontal, 2)
        .shadow(color: isPrimary ? tint.opacity(isPinned ? 0.24 : 0.18) : .clear, radius: isPinned ? 4 : 3, y: 0)
    }
  }
}

private struct RibbonTrackInteractionLayer<Pills: View>: View {
  let ordered: [StageEntity]; let visibleSet: Set<String>; let pinnedSet: Set<String>; let activeId: String
  let trackW: CGFloat; let segW: CGFloat; let palette: StagePalette
  @Binding var draggingId: String?; @Binding var dragActive: Bool
  let onReorder: (String, Int) -> Void; let onFocus: (String) -> Void; let onTogglePinToFront: (String) -> Void
  let pills: () -> Pills

  @State private var hoveredIdx: Int? = nil; @State private var dragX: CGFloat = 0
  @State private var lastTapId: String? = nil; @State private var lastTapAt: Date = .distantPast

  var body: some View {
    let total = ordered.count, dropIdx = StageViewMath.trackIndex(x: Double(dragX), width: Double(trackW), count: total)
    let fromIdx = draggingId.flatMap { id in ordered.firstIndex(where: { $0.id == id }) }
    let insertX: CGFloat? = (dragActive && total > 1 && fromIdx != nil) ? max(1.5, min(trackW - 1.5, CGFloat(dropIdx > fromIdx! ? dropIdx + 1 : dropIdx) * segW)) : nil
    let ghost = dragActive ? draggingId.flatMap { id in ordered.first(where: { $0.id == id }) } : nil

    ZStack(alignment: .leading) {
      if !dragActive, let hIdx = hoveredIdx, ordered.indices.contains(hIdx) {
        let ent = ordered[hIdx]
        if !visibleSet.contains(ent.id) && !pinnedSet.contains(ent.id) && ent.id != activeId {
          Capsule().fill(palette.cardElevatedBg.opacity(0.75)).overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.6), lineWidth: 0.65))
            .padding(.vertical, 2.5).padding(.horizontal, 2).frame(width: segW, height: 32)
            .offset(x: CGFloat(hIdx) * segW).animation(.easeOut(duration: 0.10), value: hIdx).allowsHitTesting(false)
        }
      }
      pills()
      if let insertX { RoundedRectangle(cornerRadius: 1.25).fill(palette.accent).frame(width: 2.5, height: 28).offset(x: insertX - 1.25).allowsHitTesting(false) }
      if let ghost {
        let halfW = min(max(36, segW * 0.45), 76)
        HStack(spacing: 5) {
          RealAppIconView(appPath: ghost.appPath, bundleId: ghost.bundleId, fallbackName: ghost.name, size: 18, cornerRadius: 4.5)
          Text(ghost.windowBadge ?? ghost.name).font(.system(size: 11, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
        }.padding(.horizontal, 10).frame(height: 28)
          .stageCapsule(palette: palette, border: pinnedSet.contains(ghost.id) ? palette.ribbonPinTint : palette.ribbonSelectTint, lineWidth: 1.1)
          .shadow(color: Color.black.opacity(0.24), radius: 6, y: 2).offset(x: min(max(halfW, dragX), max(halfW, trackW - halfW)) - halfW).allowsHitTesting(false)
      }
    }
    .frame(height: 36).contentShape(Rectangle())
    .onContinuousHover { phase in
      if case .active(let loc) = phase, !dragActive, total > 0 {
        let idx = StageViewMath.trackIndex(x: Double(loc.x), width: Double(trackW), count: total)
        if hoveredIdx != idx { hoveredIdx = idx }
      } else if hoveredIdx != nil { hoveredIdx = nil }
    }
    .gesture(DragGesture(minimumDistance: 0)
      .onChanged { v in
        guard total > 0 else { return }
        if draggingId == nil { draggingId = ordered[StageViewMath.trackIndex(x: Double(v.startLocation.x), width: Double(trackW), count: total)].id }
        dragX = max(0, min(trackW - 1, v.location.x.isFinite ? v.location.x : 0))
        if abs(v.translation.width) >= 6 { dragActive = true; hoveredIdx = nil }
      }
      .onEnded { v in
        let wasDrag = dragActive, dragged = draggingId
        defer { draggingId = nil; dragActive = false }
        guard total > 0 else { return }
        let endIdx = StageViewMath.trackIndex(x: Double(v.location.x), width: Double(trackW), count: total)
        if wasDrag, let dragged { lastTapId = nil; lastTapAt = .distantPast; onReorder(dragged, endIdx); return }
        let tapped = dragged ?? ordered[endIdx].id, now = Date()
        if lastTapId == tapped && now.timeIntervalSince(lastTapAt) <= max(0.28, min(0.45, NSEvent.doubleClickInterval)) {
          lastTapId = nil; lastTapAt = .distantPast; onTogglePinToFront(tapped)
        } else { lastTapId = tapped; lastTapAt = now; onFocus(tapped) }
      })
  }
}

private struct RibbonSliderCluster: View {
  @EnvironmentObject var store: MissionStore
  let vp: RibbonStrip.Viewport; let total: Int; let palette: StagePalette
  @State private var dragFrac: CGFloat? = nil; @State private var dragGrab: CGFloat? = nil
  @State private var debounceTask: Task<Void, Never>? = nil; @State private var lastScheduled: Int? = nil

  var body: some View {
    let scrollTotal = vp.scrollableIds.count, visScroll = min(scrollTotal, max(0, vp.freeSlots))
    let previewOff = dragFrac.map { RibbonStrip.offsetForFraction(Double($0), maxOffset: vp.maxOffset) } ?? vp.offset
    let rangeText = total <= vp.cap ? "全部 \(total)" : "\(previewOff + 1)-\(min(scrollTotal, previewOff + max(1, visScroll)))/\(scrollTotal)"

    HStack(spacing: 9) {
      GeometryReader { sGeo in
        let innerW = max(1, max(1, sGeo.size.width) - 4)
        let thumbW = vp.maxOffset == 0 ? innerW : max(26, min(innerW, innerW * (scrollTotal > 0 ? CGFloat(max(1, visScroll)) / CGFloat(scrollTotal) : 1)))
        let travelW = max(0, innerW - thumbW)
        let thumbX = (dragFrac ?? (vp.maxOffset > 0 ? CGFloat(vp.offset) / CGFloat(vp.maxOffset) : 0)) * travelW
        ZStack(alignment: .leading) {
          Capsule().fill(palette.inputBg.opacity(0.86)).overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.68), lineWidth: 0.75))
          Capsule().fill(vp.maxOffset > 0 ? palette.accent.opacity(dragFrac != nil ? 0.62 : 0.40) : palette.textMuted.opacity(0.24))
            .overlay(Capsule().strokeBorder(vp.maxOffset > 0 ? palette.accent.opacity(dragFrac != nil ? 0.95 : 0.74) : palette.rimBorder.opacity(0.45), lineWidth: 0.85))
            .frame(width: thumbW, height: 6).offset(x: 2 + thumbX).animation(dragFrac == nil ? .spring(response: 0.22, dampingFraction: 0.86) : nil, value: thumbX)
        }.frame(height: 10).frame(height: 32).contentShape(Rectangle())
          .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
              guard vp.maxOffset > 0, travelW > 0 else { return }
              let grab = dragGrab ?? ((v.startLocation.x >= thumbX && v.startLocation.x <= thumbX + thumbW) ? (v.startLocation.x - thumbX) : (thumbW * 0.5))
              dragGrab = grab; let frac = max(0, min(travelW, v.location.x - grab)) / travelW; dragFrac = frac
              scheduleCommit(RibbonStrip.offsetForFraction(Double(frac), maxOffset: vp.maxOffset))
            }
            .onEnded { v in
              let grab = dragGrab ?? (thumbW * 0.5); defer { dragGrab = nil; dragFrac = nil; lastScheduled = nil }
              debounceTask?.cancel(); debounceTask = nil; guard vp.maxOffset > 0, travelW > 0 else { return }
              let target = RibbonStrip.offsetForFraction(Double(max(0, min(travelW, v.location.x - grab)) / travelW), maxOffset: vp.maxOffset)
              store.setRibbonOffset(target, focusEdge: target - store.ribbonOffset)
            }).help("拖动滑块快速切换右侧可视窗口区间")
      }.frame(width: vp.maxOffset > 0 ? 132 : 76, height: 32)

      Text(rangeText).font(.system(size: 10, weight: .medium, design: .monospaced)).monospacedDigit()
        .foregroundColor(palette.textSecondary).padding(.horizontal, 7).frame(height: 22).background(palette.inputBg.opacity(0.65), in: Capsule()).fixedSize()
      if vp.offset > 0 {
        Button("回前排") { store.scrollRibbonToFront() }.font(.system(size: 10, weight: .semibold)).foregroundColor(palette.accent)
          .padding(.horizontal, 8).frame(height: 22).background(palette.accentSoft, in: Capsule()).buttonStyle(.plain).help("一键回到前排（⌃⌥↑）")
      }
    }.onDisappear { debounceTask?.cancel(); debounceTask = nil }
  }

  private func scheduleCommit(_ target: Int) {
    guard target != lastScheduled else { return }
    lastScheduled = target; debounceTask?.cancel()
    debounceTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !Task.isCancelled, store.ribbonOffset != target else { return }
      store.setRibbonOffset(target, focusEdge: target - store.ribbonOffset)
    }
  }
}

// MARK: - Handoff Placeholder & Right Clipboard Shelf

struct PerimeterHandoffPlaceholderView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View { Text("正在将选中的应用窗口调度到统一舞台…").font(.system(size: 12)).foregroundColor(StagePalette(theme: store.theme).textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

struct FocusClipboardShelfView: View {
  @EnvironmentObject var store: MissionStore
  @ObservedObject var shelf: ClipboardShelfService
  let targetEntity: StageEntity

  var body: some View {
    let palette = StagePalette(theme: store.theme), pinned = shelf.pinnedItems, history = shelf.historyItems
    DrawerShell(palette: palette, width: 266, cornerRadius: 22, title: "中转篮 & 剪贴板", icon: "tray.2.fill") {
      Button { store.fetchFinderSelectionToShelf() } label: {
        Image(systemName: "doc.viewfinder").font(.system(size: 11.5)).foregroundColor(palette.accent).stageIconCircle(palette: palette, size: 22, fill: palette.accentSoft)
      }.buttonStyle(.plain).help("采集当前访达选中文件到中转篮")
    } content: {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          Text("跨窗中转暂存篮 (\(pinned.count))").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textSecondary)
          if pinned.isEmpty { shelfHint("暂无暂存项；可点右上方「采集访达」，或将下方剪贴板历史固定于此，点「发往…」选择任意 Agent / App 并附一句话。", palette) }
          else { ForEach(pinned) { shelfCard($0, palette) } }
          Divider().overlay(palette.rimBorder).padding(.vertical, 2)
          HStack {
            Text("最近黏贴历史 (\(history.count))").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textSecondary); Spacer()
            if !history.isEmpty { Button("清空") { shelf.clearHistory() }.font(.system(size: 10)).foregroundColor(palette.textMuted).buttonStyle(.plain) }
          }
          if history.isEmpty { shelfHint("在本机任意位置复制图片、文件或文本，此处会自动记录以供跨窗投递。", palette) }
          else { ForEach(history) { shelfCard($0, palette) } }
        }.padding(11)
      }
      AppQuotaCardView(entity: targetEntity).padding(.horizontal, 10).padding(.bottom, 10)
    }
  }

  private func shelfHint(_ text: String, _ palette: StagePalette) -> some View {
    Text(text).font(.system(size: 10.5)).foregroundColor(palette.textMuted).padding(9).frame(maxWidth: .infinity, alignment: .leading).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
  }

  private func shelfCard(_ entry: ShelfEntry, _ palette: StagePalette) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if let img = entry.image {
          Image(nsImage: img).resizable().aspectRatio(contentMode: .fill).frame(width: 34, height: 34).clipShape(RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle()).highPriorityGesture(TapGesture().onEnded { ImagePreviewPanel.shared.show(img, fileURL: entry.filePath.map { URL(fileURLWithPath: $0) }) }).help("点击放大")
        } else {
          Image(systemName: entry.kind == .file ? "doc.fill" : "text.alignleft").font(.system(size: 14)).foregroundColor(palette.accent)
            .frame(width: 34, height: 34).background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 7))
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(entry.title).font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1)
          Text("\(entry.subtitle) · \(entry.timestamp)").font(.system(size: 9.5)).foregroundColor(palette.textMuted).lineLimit(1)
        }; Spacer()
      }
      HStack(spacing: 6) {
        SendToButton(payload: SendPayload(filePath: entry.filePath, image: entry.image, text: entry.textPayload, title: entry.title)); Spacer()
        Button { shelf.togglePin(entry.id) } label: { Image(systemName: entry.isPinned ? "pin.slash" : "pin").font(.system(size: 10.5)).foregroundColor(entry.isPinned ? palette.accent : palette.textSecondary) }.buttonStyle(.plain).help(entry.isPinned ? "移出暂存篮" : "固定到中转篮")
        Button { shelf.remove(entry.id) } label: { Image(systemName: "xmark").font(.system(size: 9.5)).foregroundColor(palette.textMuted) }.buttonStyle(.plain)
      }
    }.padding(8).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      .onDrag { entry.filePath.map { NSItemProvider(object: URL(fileURLWithPath: $0) as NSURL) } ?? NSItemProvider(object: (entry.textPayload ?? entry.title) as NSString) }
  }
}
