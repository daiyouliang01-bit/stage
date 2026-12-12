import AppKit
import SwiftUI

// The pointer and NSScreen.frame are in the same AppKit point space, including
// screens above or to the left of the primary. Do not apply AX's Y inversion.
enum StageDisplayDrag {
  static let minimumDistance: CGFloat = 6

  static func target(at point: CGPoint, translation: CGSize, source: Int, frames: [CGRect]) -> Int? {
    guard frames.indices.contains(source), point.x.isFinite, point.y.isFinite,
          translation.width.isFinite, translation.height.isFinite,
          hypot(translation.width, translation.height) >= minimumDistance,
          !frames[source].contains(point) else { return nil }
    return frames.firstIndex { $0.contains(point) }
  }
}

private struct StageDragArea: ViewModifier {
  @EnvironmentObject var store: MissionStore
  @GestureState private var dragging = false
  let enabled: Bool

  func body(content: Content) -> some View {
    if enabled {
      let sourceID = store.activeStageDisplayID
      content.contentShape(Rectangle())
        .background(dragging ? Color.accentColor.opacity(0.18) : Color.clear, in: Capsule())
        .simultaneousGesture(DragGesture(minimumDistance: StageDisplayDrag.minimumDistance)
          .updating($dragging) { _, active, _ in active = true }
          .onEnded { gesture in
            guard store.viewMode == .stage, store.isPerimeterStageActive,
                  let sourceID, store.activeStageDisplayID == sourceID else { return }
            // Use a single, current screen list in case a display was unplugged during the drag.
            let screens = NSScreen.screens
            let displays = PerimeterStageController.currentDisplayDescriptors(from: screens)
            // Use the release event. The global cursor may already have moved
            // by the time SwiftUI calls onEnded.
            let dropPoint = NSApp.currentEvent.flatMap { event in
              event.window?.convertPoint(toScreen: event.locationInWindow)
            } ?? NSEvent.mouseLocation
            guard let source = displays.firstIndex(where: { $0.id == sourceID }),
                  let destination = StageDisplayDrag.target(at: dropPoint, translation: gesture.translation,
                                                           source: source, frames: screens.map(\.frame)) else { return }
            store.setStageDisplayPreference(displays[destination])
          })
    } else {
      content
    }
  }
}

struct AmbientHeaderView: View {
  @EnvironmentObject var store: MissionStore
  @State private var aliasTarget: StageEntity? = nil; @State private var aliasDraft = ""; @State private var composerPopoverOpen = false
  @State private var aliasPopoverToken = UUID(); @State private var composerPopoverToken = UUID()
  @State private var quotaRefreshTask: Task<Void, Never>? = nil
  private static let downloadsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)

  var body: some View {
    let p = StagePalette(theme: store.theme), activeCount = store.runningEntityCount, openTodos = store.pendingTodoCount
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.ribbonDisplayedIds.first.flatMap { fid in store.entities.first { $0.id == fid } } ?? store.entities.first(where: { $0.windowCount > 0 && $0.pid > 0 })
    let showQuota = store.showQuotaStrip, showMarquee = store.showActivityMarquee, quotaItems = showQuota ? store.runningDirectQuotaChips() : []
    let isStage = store.viewMode == .stage, isOneCol = store.ribbonMaxColumns == 1, hasMultiDisplay = store.availableDisplays.count > 1
    let canMoveStage = isStage && hasMultiDisplay
    GeometryReader { geo in
      let safeGeoW = (geo.size.width.isFinite && geo.size.width > 0) ? geo.size.width : 0
      let safeGeoH = (geo.size.height.isFinite && geo.size.height > 0) ? geo.size.height : StageLayout.singleRowTopBarHeight
      let part = StageViewMath.topBarPartition(totalWidth: Double(safeGeoW), isStage: isStage, isOneCol: isOneCol, showQuota: showQuota, showMarquee: showMarquee, quotaIsEmpty: quotaItems.isEmpty, hasMultiDisplay: hasMultiDisplay)
      let tier = part.tier, leadGap = max(0, CGFloat(part.feedX - part.leftInfoMaxX)), trailGap = max(0, CGFloat(part.rightGroupX - part.feedMaxX))
      let ctxGap = max(0, CGFloat(part.utilityX - (part.rightGroupX + part.contextualActionsWidth))), dockGap = max(0, CGFloat(part.rightGroupMaxX - part.workspaceDockWidth - (part.utilityX + part.utilityWidth)))
      HStack(spacing: 0) {
        HStack(spacing: tier == 0 ? 5 : 6) {
          let tlSlotW = max(0, 68 - CGFloat(part.padX))
          if isStage {
            TrafficLightsView(closeHelp: "关闭舞台窗口（归还全部外部窗口，点 Dock 可重开）", minimizeHelp: "最小化到 Dock（还原时恢复当前模式）", zoomHelp: "退出舞台，返回空间窗口", onClose: { store.closeStageWindow() }, onMinimize: { store.minimizeStageWindow() }, onZoom: { store.zoomOrExitStage() }).padding(.leading, max(2, 14 - CGFloat(part.padX))).frame(width: tlSlotW, alignment: .leading)
          } else { Color.clear.frame(width: tlSlotW, height: 1) }
          HStack(spacing: 4) {
            if canMoveStage {
              VStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { _ in
                  HStack(spacing: 2) {
                    Circle().frame(width: 2.5, height: 2.5)
                    Circle().frame(width: 2.5, height: 2.5)
                  }
                }
              }.foregroundColor(p.liveGreen).accessibilityHidden(true)
            } else { Circle().fill(p.liveGreen).frame(width: 6.5, height: 6.5) }
            Text(tier < 2 ? "\(activeCount)" : "\(activeCount) 在线")
              .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundColor(p.textSecondary)
              .lineLimit(1).minimumScaleFactor(0.8)
          }
          .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
          .accessibilityElement(children: .combine)
          .accessibilityLabel(canMoveStage ? "\(activeCount) 在线，拖动舞台" : "\(activeCount) 在线")
          .help(canMoveStage ? "按住此处或顶栏跑马灯，拖到目标屏幕后松开" : "\(activeCount) 在线")
          .modifier(StageDragArea(enabled: canMoveStage))
        }.frame(width: CGFloat(part.leftInfoWidth), height: 42, alignment: .leading).clipped()
        if leadGap > 0 { Color.clear.frame(width: leadGap, height: 1) }
        Group {
          if (showQuota || showMarquee) && part.feedWidth >= 48 {
            let cw = StageViewMath.singleTopBarCenterWidths(availableWidth: part.feedWidth, showQuota: showQuota, showMarquee: showMarquee, quotaIsEmpty: quotaItems.isEmpty)
            let canQ = showQuota && cw.quotaWidth >= 48, canM = showMarquee && cw.marqueeWidth >= 48, showTog = canQ && !quotaItems.isEmpty && cw.quotaWidth >= 140
            HStack(spacing: 6) {
              if canQ {
                HStack(spacing: 4) {
                  if showTog { StageIconBtn(icon: store.quotaBarLayoutMode == .twoByTwo ? "square.grid.2x2" : "rectangle.split.3x1", help: store.quotaBarLayoutMode == .twoByTwo ? "双排显示（点击切换单排）" : "单排显示（点击切换双排）", palette: p, size: 22, fill: p.cardElevatedBg) { store.toggleQuotaBarLayoutMode() } }
                  LiveAppQuotaStripView(items: quotaItems, layoutMode: store.quotaBarLayoutMode, availableWidth: max(1, CGFloat(cw.quotaWidth) - (showTog ? 26 : 0)), height: 34, palette: p,
                    onSelectEntity: { eid in if eid.hasPrefix("quota-standalone:") { store.openCustomQuotasDirectory() } else if store.viewMode == .spatial { store.openSpatialPeek(eid) } else { store.focusRibbonEntity(eid) } },
                    onEditAlias: { eid in if let t = store.entities.first(where: { $0.id == eid }) { aliasDraft = store.windowAliases[t.id] ?? t.windowBadge ?? ""; aliasTarget = t } },
                    onRefresh: {
                      quotaRefreshTask?.cancel()
                      quotaRefreshTask = Task { await store.refreshQuotaAccounts(force: true); if !Task.isCancelled { store.showToast("已重读本机实时订阅与 quotas.d 额度") } }
                    })
                }
              }
              if canQ && canM { Rectangle().fill(p.rimBorder.opacity(0.5)).frame(width: 0.75, height: 18) }
              if canM { AgentTickerView(fixedWidth: CGFloat(cw.marqueeWidth), height: 28, fontSize: part.isCompact ? 12 : 13).frame(width: CGFloat(cw.marqueeWidth), height: 28, alignment: .leading).clipped().modifier(StageDragArea(enabled: canMoveStage)) }
            }.frame(width: CGFloat(part.feedWidth), height: 34, alignment: .leading).clipped()
          } else { Color.clear.frame(width: CGFloat(part.feedWidth), height: 34).modifier(StageDragArea(enabled: canMoveStage)) }
        }
        if trailGap > 0 { Color.clear.frame(width: trailGap, height: 1) }
        HStack(spacing: 0) {
          if part.contextualActionsWidth >= 24 { contextualCluster(p: p, activeEnt: activeEnt, isStage: isStage, isOneCol: isOneCol, tier: tier, composerW: CGFloat(part.composerWidth)).frame(width: CGFloat(part.contextualActionsWidth), height: 42, alignment: .trailing).clipped() }
          if ctxGap > 0 { Color.clear.frame(width: ctxGap, height: 1) }
          if part.utilityWidth >= 48 { folderUtilityPill(p: p, compact: tier == 0).frame(width: CGFloat(part.utilityWidth), height: 42, alignment: .center).clipped() }
          if dockGap > 0 { Color.clear.frame(width: dockGap, height: 1) }
          if part.workspaceDockWidth >= 48 { workspaceDock(p: p, openTodos: openTodos, tier: tier, hasMultiDisplay: hasMultiDisplay).frame(width: CGFloat(part.workspaceDockWidth), height: 42, alignment: .trailing).clipped() }
        }.frame(width: CGFloat(part.rightGroupWidth), height: 42, alignment: .trailing).clipped()
      }.padding(.horizontal, CGFloat(part.padX)).frame(width: safeGeoW, height: safeGeoH, alignment: .leading).clipped()
        .onChange(of: part.composerWidth > 0) { _, inlineShown in if inlineShown && composerPopoverOpen { composerPopoverOpen = false } }
    }.frame(height: 44)
      .onChange(of: composerPopoverOpen) { _, open in
        if open { store.registerTransientPopover(composerPopoverToken) } else { store.unregisterTransientPopover(composerPopoverToken) }
      }
      .onChange(of: aliasTarget?.id) { _, id in
        if id != nil { store.registerTransientPopover(aliasPopoverToken) } else { store.unregisterTransientPopover(aliasPopoverToken) }
      }
      .onChange(of: isStage) { _, stage in if !stage && composerPopoverOpen { composerPopoverOpen = false } }
      .onChange(of: activeEnt?.id) { _, id in if id == nil && composerPopoverOpen { composerPopoverOpen = false } }
      .onChange(of: store.entities) { _, ents in
        if let t = aliasTarget, !ents.contains(where: { $0.id == t.id }) { aliasTarget = nil }
      }
      .onDisappear {
        quotaRefreshTask?.cancel(); quotaRefreshTask = nil
        composerPopoverOpen = false; aliasTarget = nil
        store.unregisterTransientPopover(composerPopoverToken)
        store.unregisterTransientPopover(aliasPopoverToken)
      }
      .popover(item: $aliasTarget) { t in StageAliasPopover(name: t.name, draft: $aliasDraft, onCancel: { aliasTarget = nil }) { store.setWindowAlias(t.id, alias: aliasDraft); aliasTarget = nil }.preferredColorScheme(store.theme == .dusk ? .dark : .light) }
  }

  private func folderUtilityPill(p: StagePalette, compact: Bool) -> some View {
    let home = FileManager.default.homeDirectoryForCurrentUser, dlOpen = store.downloadsPopoverOpen
    return HStack(spacing: 1.5) {
      Button { store.openFinderFolder(nil) } label: { utilSeg("访达", "folder", compact: compact, active: false, p: p) }.buttonStyle(.plain).help("打开访达（右键常用目录 / 采集选中项）").contextMenu {
        Button("桌面") { store.openFinderFolder(home.appendingPathComponent("Desktop")) }; Button("文稿") { store.openFinderFolder(home.appendingPathComponent("Documents")) }
        Button("主目录") { store.openFinderFolder(home) }; Button("应用程序") { store.openFinderFolder(URL(fileURLWithPath: "/Applications")) }; Divider(); Button("采集访达选中项") { store.fetchFinderSelectionToShelf() }
      }
      Rectangle().fill(p.rimBorder.opacity(0.6)).frame(width: 0.75, height: 14)
      Button { store.setDownloadsPopoverOpen(!dlOpen) } label: { utilSeg("下载", "arrow.down.circle", compact: compact, active: dlOpen, p: p) }.buttonStyle(.plain).help("最近下载（右键直接打开 ~/Downloads）").contextMenu {
        Button("在访达中打开下载文件夹") { store.openFinderFolder(Self.downloadsURL) }; Button("刷新最近下载") { store.refreshDownloads() }
      }.popover(isPresented: store.binding(\.downloadsPopoverOpen, set: { store.setDownloadsPopoverOpen($0) }), arrowEdge: .bottom) {
        DownloadsPopoverView(files: store.recentDownloads, palette: p, onRefresh: { store.refreshDownloads() }, onOpenFolder: { store.setDownloadsPopoverOpen(false); store.openFinderFolder(Self.downloadsURL) }, onOpenFile: { store.setDownloadsPopoverOpen(false); store.openDownloadFile($0) }, onReveal: { store.revealInFinder($0) }, onAddShelf: { store.addFilePathToShelf($0) })
      }
    }.padding(2).stageCapsule(palette: p, material: true)
  }
  private func utilSeg(_ title: String, _ icon: String, compact: Bool, active: Bool, p: StagePalette) -> some View {
    HStack(spacing: 2.5) { Image(systemName: icon).font(.system(size: 10.5, weight: active ? .semibold : .medium)); if !compact { Text(title) } }
      .stagePill(fg: active ? p.onAccent : p.textPrimary, bg: active ? p.accent : .clear, size: 10.5, weight: active ? .semibold : .medium, hPad: compact ? 8 : 5, vPad: 4).lineLimit(1).fixedSize(horizontal: true, vertical: false)
  }
  @ViewBuilder
  private func contextualCluster(p: StagePalette, activeEnt: StageEntity?, isStage: Bool, isOneCol: Bool, tier: Int, composerW: CGFloat) -> some View {
    HStack(spacing: tier == 0 ? 3 : (tier == 1 ? 4 : 5)) {
      if isStage {
        if let activeEnt {
          if composerW > 0 { FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: true).frame(width: composerW).clipShape(Capsule()) }
          else {
            Button { composerPopoverOpen.toggle() } label: { Image(systemName: "paperplane.fill").font(.system(size: 10, weight: .semibold)).foregroundColor(composerPopoverOpen ? p.onAccent : p.accent).stageIconCircle(palette: p, size: 24, fill: composerPopoverOpen ? p.accent : p.cardElevatedBg, border: !composerPopoverOpen) }.buttonStyle(.plain).help("快速发送消息到「\(activeEnt.name)」")
              .popover(isPresented: $composerPopoverOpen, arrowEdge: .bottom) {
                FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: false, onDidSend: { composerPopoverOpen = false })
                  .environmentObject(store).preferredColorScheme(store.theme == .dusk ? .dark : .light)
                  .frame(width: 340).padding(10)
              }
          }
        }
        if isOneCol {
          ctxToggle(icon: store.focusRightShelfOpen ? "sidebar.right" : "tray.2", label: (tier >= 3 && store.focusRightShelfOpen) ? "收起中转篮" : "中转篮", compact: tier <= 1, fg: store.focusRightShelfOpen ? p.accent : p.textPrimary, fill: store.focusRightShelfOpen ? p.accentSoft : p.cardElevatedBg, help: "展开/收起右侧中转篮（⌃⌥S）", p: p) { store.toggleFocusRightShelf() }
          if tier >= 1, let activeEnt { StageIconBtn(icon: "arrow.up.forward.app", help: "前置原窗口", palette: p, size: 24, fill: p.cardElevatedBg) { store.explicitActivateEntityApp(activeEnt) } }
        }
        ctxToggle(icon: "doc.viewfinder", label: "采集访达", compact: tier <= 1, fg: p.textPrimary, fill: p.cardElevatedBg, help: "采集当前访达选中项到中转篮", p: p) { store.fetchFinderSelectionToShelf() }
      } else {
        let compact = tier <= 1
        HStack(spacing: 2) { ForEach(SpatialCardDisplayStyle.allCases, id: \.self) { style in
          let on = store.spatialDisplayStyle == style, icon = style == .nativeDigest ? "doc.plaintext" : "sparkles.tv"
          Button { if !on { store.toggleSpatialDisplayStyle() } } label: { Group { if compact { Image(systemName: icon).font(.system(size: 10, weight: on ? .semibold : .medium)).frame(width: 22, height: 20).foregroundColor(on ? p.onAccent : p.textSecondary).background(on ? p.accent : .clear, in: Capsule()) } else { Label(style == .nativeDigest ? "原生" : "实景", systemImage: icon).stagePill(fg: on ? p.onAccent : p.textSecondary, bg: on ? p.accent : .clear, size: 10.5, weight: on ? .semibold : .medium, hPad: 7, vPad: 4).lineLimit(1).fixedSize(horizontal: true, vertical: false) } } }.buttonStyle(.plain).help(style.title)
        } }.padding(2).stageCapsule(palette: p)
        let on = store.spatialAutoArrange
        ctxToggle(icon: on ? "rectangle.3.group.fill" : "hand.draw", label: on ? "自动排布" : "手动", compact: compact, fg: on ? p.onAccent : p.textPrimary, fill: on ? p.accent : p.cardElevatedBg, help: "自动瀑布流排布 / 手动布局", p: p) { store.setSpatialAutoArrange(!on) }
      }
    }
  }
  private func ctxToggle(icon: String, label: String, compact: Bool, fg: Color, fill: Color, help: String, p: StagePalette, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      if compact { Image(systemName: icon).font(.system(size: 10.5, weight: .semibold)).foregroundColor(fg).stageIconCircle(palette: p, size: 24, fill: fill, border: true) }
      else { Label(label, systemImage: icon).font(.system(size: 10.5, weight: .medium)).foregroundColor(fg).lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 7.5).padding(.vertical, 4.5).stageCapsule(palette: p, fill: fill) }
    }.buttonStyle(.plain).help(help)
  }
  private func workspaceDock(p: StagePalette, openTodos: Int, tier: Int, hasMultiDisplay: Bool) -> some View {
    let iconPad: CGFloat = tier == 0 ? 4 : 4.5
    return HStack(spacing: tier == 0 ? 2 : (tier <= 2 ? 3 : 4)) {
      dockBtn(tier >= 2 ? "书签耳" : nil, "bookmark", store.activeWorkbenchId != nil, "伴随工作台抽屉", tier, p) { store.toggleWorkbench() }
      dockBtn(tier == 0 ? nil : (tier >= 3 ? "Agent \(store.discoveredAgents.count)" : "\(store.discoveredAgents.count)"), "cpu", false, "Agent 自动发现与登记（\(store.discoveredAgents.count)）", tier, p) { store.setAgentRegistryOpen(true) }
      dockBtn(tier == 0 ? nil : "\(openTodos)", "checklist", store.todosOpen, "待办抽屉（\(openTodos) 项未完成）", tier, p) { store.toggleTodosDrawer() }
      notificationBellButton(p: p, tier: tier)
      if hasMultiDisplay { StageDisplayPickerMenu(store: store, includeCycleAction: true, hideIndicator: true) { m in Image(systemName: "display.2").font(.system(size: 11.5)).foregroundColor(store.stageDisplayPreferenceKey.isEmpty ? p.textPrimary : p.accent).padding(iconPad).help(m.map { "舞台屏幕：\($0.name)" } ?? "舞台屏幕：跟随空间主窗") } }
      Menu {
        ForEach(ThemePreference.allCases, id: \.self) { pref in Button { store.setThemePreference(pref, userInitiated: true) } label: { HStack { Text(pref.title); if store.themePreference == pref { Image(systemName: "checkmark") } } } }
        Divider(); Button { store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme) } label: { HStack { Text("所有 App 跟随 Stage 外观"); if store.syncAppsWithStageTheme { Image(systemName: "checkmark") } } }
      } label: { Image(systemName: store.themePreference.icon).font(.system(size: 11.5)).foregroundColor(p.accent).padding(iconPad) }.menuStyle(.borderlessButton).menuIndicator(.hidden).help("外观：\(store.themePreference.title)（⌃⌥D）")
      Button { store.setCommandPaletteOpen(!store.commandPaletteOpen) } label: { Text("⌘K").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).lineLimit(1).fixedSize(horizontal: true, vertical: false).foregroundColor(store.commandPaletteOpen ? p.accent : p.textSecondary).padding(.horizontal, tier == 0 ? 4 : 5).padding(.vertical, 4) }.buttonStyle(.plain).help("命令面板（⌘K / ⌃⌥K）")
      Button { store.setSettingsOpen(!store.settingsOpen) } label: { Image(systemName: "gearshape").font(.system(size: 11.5, weight: .medium)).foregroundColor(store.settingsOpen ? p.accent : p.textSecondary).padding(iconPad) }.buttonStyle(.plain).help("快捷设置（⌘, / ⌃⌥,）")
    }.padding(.horizontal, tier == 0 ? 3.5 : 4.5).padding(.vertical, 2).stageCapsule(palette: p, material: true)
  }
  private func notificationBellButton(p: StagePalette, tier: Int) -> some View {
    let unread = store.unreadNotificationCount, dnd = store.notificationDndEnabled, open = store.notificationsPopoverOpen
    let icon = dnd ? "bell.slash" : (unread > 0 ? "bell.badge.fill" : "bell"), fg = open ? p.accent : (dnd ? p.textMuted : (unread > 0 ? p.urgentAmber : p.textPrimary))
    return Button { store.setNotificationsPopoverOpen(!open) } label: {
      ZStack(alignment: .topTrailing) {
        Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundColor(fg).padding(tier == 0 ? 4 : 5)
        if unread > 0 && !dnd { Text(unread > 99 ? "99+" : "\(unread)").font(.system(size: 7.5, weight: .bold, design: .monospaced)).monospacedDigit().foregroundColor(p.onAccent).padding(.horizontal, 3).padding(.vertical, 0.5).background(p.dangerRed, in: Capsule()).offset(x: 2, y: 0) }
      }
    }.buttonStyle(.plain).help(dnd ? "通知中心（已勿扰 · \(unread) 未读）" : "通知中心（\(unread) 条未读 · 右键切换勿扰）").contextMenu {
      Button(dnd ? "关闭通知勿扰" : "开启通知勿扰") { store.setNotificationDndEnabled(!dnd) }; Button("全部标为已读") { store.markAllNotificationsRead() }.disabled(unread == 0); Button("清空通知") { store.clearAllNotifications() }.disabled(store.notificationItems.isEmpty)
    }.popover(isPresented: store.binding(\.notificationsPopoverOpen, set: { store.setNotificationsPopoverOpen($0) }), arrowEdge: .bottom) { NotificationsPopoverView(store: store, palette: p) }
  }
  private func dockBtn(_ title: String?, _ icon: String, _ active: Bool, _ help: String, _ tier: Int, _ p: StagePalette, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      if let title { Label(title, systemImage: icon).font(.system(size: 10.5, weight: .medium)).lineLimit(1).fixedSize(horizontal: true, vertical: false).foregroundColor(active ? p.accent : p.textPrimary).padding(.horizontal, 6).padding(.vertical, 4) }
      else { Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundColor(active ? p.accent : p.textPrimary).padding(tier == 0 ? 4 : 5) }
    }.buttonStyle(.plain).help(help)
  }
}

private struct TopBarPopoverShell<Actions: View, Content: View>: View {
  let icon, title: String; let badge: Int; let width: CGFloat; let palette: StagePalette; @ViewBuilder let actions: () -> Actions; @ViewBuilder let content: () -> Content
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(systemName: icon).font(.system(size: 13)).foregroundColor(palette.accent); Text(title).font(.system(size: 13, weight: .semibold)).foregroundColor(palette.textPrimary)
        if badge > 0 { Text("\(badge)").stagePill(fg: palette.textSecondary, bg: palette.inputBg, size: 10, design: .monospaced, hPad: 6, vPad: 1.5) }; Spacer(); actions()
      }
      Divider().overlay(palette.rimBorder); content()
    }.padding(12).frame(width: width).stageGlass(palette: palette, radius: 22, elevated: true)
  }
}
private struct DownloadsPopoverView: View {
  let files: [DownloadFile]; let palette: StagePalette; let onRefresh, onOpenFolder: () -> Void; let onOpenFile: (DownloadFile) -> Void; let onReveal, onAddShelf: (String) -> Void
  @State private var hoveredId: String? = nil; @MainActor private static let dateFmt: DateFormatter = { let d = DateFormatter(); d.dateFormat = "MM-dd HH:mm"; return d }()
  private func formattedModified(_ ms: Double) -> String {
    guard ms.isFinite, ms > 0 else { return "--" }
    let sec = max(0, min(4_102_444_800, ms / 1000))
    return Self.dateFmt.string(from: Date(timeIntervalSince1970: sec))
  }
  var body: some View {
    TopBarPopoverShell(icon: "arrow.down.circle.fill", title: "最近下载", badge: files.count, width: 340, palette: palette) {
      StageIconBtn(icon: "arrow.clockwise", help: "刷新下载列表", palette: palette, size: 22, fill: palette.inputBg, action: onRefresh)
      StagePillButton(title: "打开文件夹", icon: "folder", active: false, palette: palette, action: onOpenFolder)
    } content: {
      if files.isEmpty { Text("下载文件夹暂无最近文件").font(.system(size: 11.5)).foregroundColor(palette.textMuted).frame(maxWidth: .infinity).padding(.vertical, 24) }
      else {
        ScrollView { LazyVStack(spacing: 5) { ForEach(files) { file in
          let hovered = hoveredId == file.id
          HStack(spacing: 8) {
            FinderFileIconView(path: file.path, isDirectory: false, size: 22)
            VStack(alignment: .leading, spacing: 1.5) { Text(file.name).font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1).truncationMode(.middle); Text("\(formatByteSize(file.sizeBytes)) · \(formattedModified(file.modifiedMs))").font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted).lineLimit(1) }
              .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).onTapGesture { onOpenFile(file) }
            HStack(spacing: 4) {
              StageIconBtn(icon: "folder", help: "在访达中显示", palette: palette, size: 22, fill: palette.cardElevatedBg) { onReveal(file.path) }
              StageIconBtn(icon: "tray.and.arrow.down", help: "加入中转篮", palette: palette, size: 22, fg: palette.accent, fill: palette.accentSoft) { onAddShelf(file.path) }
            }.opacity(hovered ? 1 : 0).allowsHitTesting(hovered)
          }.padding(.horizontal, 8).padding(.vertical, 6).background(hovered ? palette.cardElevatedBg : palette.inputBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onHover { hoveredId = $0 ? file.id : (hoveredId == file.id ? nil : hoveredId) }
        } } }.frame(maxHeight: 320)
      }
    }
  }
}
private func notificationRelativeTime(_ ts: Double) -> String {
  guard ts.isFinite, ts > 0 else { return "刚刚" }
  let rawDelta = Date().timeIntervalSince1970 - ts
  guard rawDelta.isFinite else { return "刚刚" }
  let d = Int(max(0, min(Double(Int.max / 2), rawDelta)))
  return d < 60 ? "刚刚" : (d < 3600 ? "\(d / 60)分钟前" : (d < 86400 ? "\(d / 3600)小时前" : "\(d / 86400)天前"))
}
private struct NotificationsPopoverView: View {
  @ObservedObject var store: MissionStore; let palette: StagePalette; @State private var hoveredId: String? = nil
  var body: some View {
    let items = store.notificationItems, unread = store.unreadNotificationCount, dnd = store.notificationDndEnabled
    TopBarPopoverShell(icon: dnd ? "bell.slash.fill" : "bell.badge.fill", title: "通知中心", badge: unread, width: 360, palette: palette) {
      StageIconBtn(icon: dnd ? "bell.slash.fill" : "bell", help: dnd ? "关闭勿扰" : "开启勿扰", palette: palette, size: 22, fg: dnd ? palette.urgentAmber : palette.textSecondary, fill: dnd ? palette.urgentAmber.opacity(0.16) : palette.inputBg) { store.setNotificationDndEnabled(!dnd) }
      if unread > 0 { StageIconBtn(icon: "checkmark.circle", help: "全部标为已读", palette: palette, size: 22, fill: palette.inputBg) { store.markAllNotificationsRead() } }
      if !items.isEmpty { StageIconBtn(icon: "trash", help: "一键清空", palette: palette, size: 22, fill: palette.inputBg) { store.clearAllNotifications() } }
    } content: {
      if !store.isAccessibilityAuthorized { HStack(spacing: 8) { Image(systemName: "lock.shield").foregroundColor(palette.urgentAmber); Text("需授权「辅助功能」以实时接管系统通知").font(.system(size: 11)).foregroundColor(palette.textPrimary); Spacer(minLength: 4); StagePillButton(title: "去授权", active: true, palette: palette) { store.setNotificationsPopoverOpen(false); store.requestAccessibilityAuth() } }.padding(8).background(palette.urgentAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous)) }
      else if !store.notificationTakeoverEnabled { HStack(spacing: 8) { Text("系统通知接管已关闭").font(.system(size: 11)).foregroundColor(palette.textSecondary); Spacer(); StagePillButton(title: "立即开启", active: false, palette: palette) { store.setNotificationTakeoverEnabled(true) } }.padding(8).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous)) }
      if items.isEmpty { Text(dnd ? "已开启勿扰，新通知将静默入队（纯内存不落盘）" : "暂无系统通知（仅内存暂存，退出即清空）").font(.system(size: 11.5)).foregroundColor(palette.textMuted).frame(maxWidth: .infinity).padding(.vertical, 24) }
      else {
        ScrollView { LazyVStack(spacing: 5) { ForEach(items) { it in
          let hovered = hoveredId == it.id, showTitle = !it.title.isEmpty && it.title != it.appName
          HStack(alignment: .top, spacing: 8) {
            RealAppIconView(appPath: it.appPath, bundleId: it.bundleId, fallbackName: it.appName, size: 24, cornerRadius: 6).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
              HStack(spacing: 5) { if !it.isRead { Circle().fill(palette.urgentAmber).frame(width: 5.5, height: 5.5) }; Text(it.appName).font(.system(size: 11, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1); if it.repeatCount > 1 { Text("×\(it.repeatCount)").stagePill(fg: palette.accent, bg: palette.accentSoft, size: 9, design: .monospaced, hPad: 4.5, vPad: 0.5) }; Spacer(minLength: 4); Text(notificationRelativeTime(it.receivedAt)).font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted) }
              if showTitle { Text(it.title).font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1) }
              if !it.summaryText.isEmpty && (showTitle || it.summaryText != it.appName) { Text(it.summaryText).font(.system(size: 11)).foregroundColor(palette.textSecondary).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).onTapGesture { store.focusNotificationSource(it) }
            StageIconBtn(icon: "xmark", help: "移除通知", palette: palette, size: 20, fg: palette.textMuted, fill: palette.cardElevatedBg) { store.dismissNotification(it.id) }
              .opacity(hovered ? 1 : 0).allowsHitTesting(hovered)
          }.padding(.horizontal, 8).padding(.vertical, 7).background(hovered ? palette.cardElevatedBg : palette.inputBg.opacity(it.isRead ? 0.45 : 0.78), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .onHover { hoveredId = $0 ? it.id : (hoveredId == it.id ? nil : hoveredId) }
        } } }.frame(maxHeight: 380)
      }
    }
  }
}
struct NotificationBannerCardView: View {
  let item: SystemNotificationItem; let palette: StagePalette; let onTap, onDismiss: () -> Void; let onHoverChanged: (Bool) -> Void
  var body: some View {
    let showTitle = !item.title.isEmpty && item.title != item.appName
    HStack(alignment: .top, spacing: 10) {
      RealAppIconView(appPath: item.appPath, bundleId: item.bundleId, fallbackName: item.appName, size: 28, cornerRadius: 7).padding(.top, 1)
      VStack(alignment: .leading, spacing: 2.5) {
        HStack(spacing: 5) { Text(item.appName).font(.system(size: 11.5, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1); if item.repeatCount > 1 { Text("×\(item.repeatCount)").stagePill(fg: palette.accent, bg: palette.accentSoft, size: 9, design: .monospaced, hPad: 5, vPad: 0.5) }; Spacer(minLength: 4); Text("刚刚").font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted) }
        if showTitle { Text(item.title).font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1) }
        if !item.summaryText.isEmpty && (showTitle || item.summaryText != item.appName) { Text(item.summaryText).font(.system(size: 11.5)).foregroundColor(palette.textSecondary).lineLimit(2) }
      }
      StageIconBtn(icon: "xmark", help: "关闭横幅", palette: palette, size: 20, fg: palette.textMuted, fill: palette.inputBg, action: onDismiss)
    }.padding(.horizontal, 12).padding(.vertical, 10).frame(width: 344, alignment: .leading).contentShape(Rectangle()).stageGlass(palette: palette, radius: 18, elevated: true).onHover(perform: onHoverChanged).onDisappear { onHoverChanged(false) }.onTapGesture(perform: onTap)
  }
}
