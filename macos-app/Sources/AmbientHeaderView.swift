import AppKit
import SwiftUI

struct AmbientHeaderView: View {
  @EnvironmentObject var store: MissionStore
  @State private var aliasTarget: StageEntity? = nil
  @State private var aliasDraft = ""
  @State private var composerPopoverOpen = false
  private static let downloadsURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)

  var body: some View {
    let p = StagePalette(theme: store.theme), activeCount = store.runningEntityCount, openTodos = store.pendingTodoCount
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.ribbonVisibleEntities().first
    let showQuota = store.showQuotaStrip, showMarquee = store.showActivityMarquee, quotaItems = showQuota ? store.runningDirectQuotaChips() : []
    let isStage = store.viewMode == .stage, isOneCol = store.ribbonMaxColumns == 1, hasMultiDisplay = store.availableDisplays.count > 1
    GeometryReader { geo in
      let part = StageViewMath.topBarPartition(totalWidth: Double(geo.size.width), isStage: isStage, isOneCol: isOneCol, showQuota: showQuota, showMarquee: showMarquee, quotaIsEmpty: quotaItems.isEmpty, hasMultiDisplay: hasMultiDisplay)
      let tier = part.tier, leadGap = max(0, CGFloat(part.feedX - part.leftInfoMaxX)), trailGap = max(0, CGFloat(part.rightGroupX - part.feedMaxX))
      let ctxGap = max(0, CGFloat(part.utilityX - (part.rightGroupX + part.contextualActionsWidth)))
      let dockGap = max(0, CGFloat(part.rightGroupMaxX - part.workspaceDockWidth - (part.utilityX + part.utilityWidth)))
      HStack(spacing: 0) {
        HStack(spacing: tier == 0 ? 5 : 6) {
          let tlSlotW = max(0, 68 - CGFloat(part.padX))
          if isStage {
            TrafficLightsView(closeHelp: "关闭舞台窗口（归还全部外部窗口，点 Dock 可重开）", minimizeHelp: "最小化到 Dock（还原时恢复当前模式）", zoomHelp: "退出舞台，返回空间窗口",
                              onClose: { store.closeStageWindow() }, onMinimize: { store.minimizeStageWindow() }, onZoom: { store.zoomOrExitStage() }).padding(.leading, max(2, 14 - CGFloat(part.padX))).frame(width: tlSlotW, alignment: .leading)
          } else { Color.clear.frame(width: tlSlotW, height: 1) }
          HStack(spacing: 4) {
            Circle().fill(p.liveGreen).frame(width: 6.5, height: 6.5)
            Text(tier < 2 ? "\(activeCount)" : "\(activeCount) 在线").font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundColor(p.textSecondary).lineLimit(1)
          }
        }.frame(width: CGFloat(part.leftInfoWidth), height: 42, alignment: .leading).clipped()

        if leadGap > 0 { Color.clear.frame(width: leadGap, height: 1) }

        Group {
          if (showQuota || showMarquee) && part.feedWidth >= 48 {
            let cw = StageViewMath.singleTopBarCenterWidths(availableWidth: part.feedWidth, showQuota: showQuota, showMarquee: showMarquee, quotaIsEmpty: quotaItems.isEmpty)
            let canQ = showQuota && cw.quotaWidth >= 48, canM = showMarquee && cw.marqueeWidth >= 48, showTog = canQ && !quotaItems.isEmpty && cw.quotaWidth >= 140
            HStack(spacing: 6) {
              if canQ {
                HStack(spacing: 4) {
                  if showTog {
                    StageIconBtn(icon: store.quotaBarLayoutMode == .twoByTwo ? "square.grid.2x2" : "rectangle.split.3x1",
                                 help: store.quotaBarLayoutMode == .twoByTwo ? "双排显示（点击切换单排）" : "单排显示（点击切换双排）",
                                 palette: p, size: 22, fill: p.cardElevatedBg) { store.toggleQuotaBarLayoutMode() }
                  }
                  LiveAppQuotaStripView(
                    items: quotaItems, layoutMode: store.quotaBarLayoutMode, availableWidth: max(1, CGFloat(cw.quotaWidth) - (showTog ? 26 : 0)), height: 34, palette: p,
                    onSelectEntity: { eid in if eid.hasPrefix("quota-standalone:") { store.openCustomQuotasDirectory() } else if store.viewMode == .spatial { store.openSpatialPeek(eid) } else { store.focusRibbonEntity(eid) } },
                    onEditAlias: { eid in if let t = store.entities.first(where: { $0.id == eid }) { aliasDraft = store.windowAliases[t.id] ?? t.windowBadge ?? ""; aliasTarget = t } },
                    onRefresh: { Task { await store.refreshQuotaAccounts(force: true); store.showToast("已重读本机实时订阅与 quotas.d 额度") } }
                  )
                }
              }
              if canQ && canM { Rectangle().fill(p.rimBorder.opacity(0.5)).frame(width: 0.75, height: 18) }
              if canM { AgentTickerView(fixedWidth: CGFloat(cw.marqueeWidth), height: 28, fontSize: part.isCompact ? 12 : 13) }
            }.frame(width: CGFloat(part.feedWidth), height: 34, alignment: .leading).clipped()
          } else { Color.clear.frame(width: CGFloat(part.feedWidth), height: 34) }
        }

        if trailGap > 0 { Color.clear.frame(width: trailGap, height: 1) }

        HStack(spacing: 0) {
          if part.contextualActionsWidth >= 24 {
            contextualCluster(p: p, activeEnt: activeEnt, isStage: isStage, isOneCol: isOneCol, tier: tier, composerW: CGFloat(part.composerWidth))
              .frame(width: CGFloat(part.contextualActionsWidth), height: 42, alignment: .trailing).clipped()
          }
          if ctxGap > 0 { Color.clear.frame(width: ctxGap, height: 1) }
          if part.utilityWidth >= 48 {
            folderUtilityPill(p: p, compact: tier == 0).frame(width: CGFloat(part.utilityWidth), height: 42, alignment: .center).clipped()
          }
          if dockGap > 0 { Color.clear.frame(width: dockGap, height: 1) }
          if part.workspaceDockWidth >= 48 {
            workspaceDock(p: p, openTodos: openTodos, tier: tier, hasMultiDisplay: hasMultiDisplay)
              .frame(width: CGFloat(part.workspaceDockWidth), height: 42, alignment: .trailing).clipped()
          }
        }.frame(width: CGFloat(part.rightGroupWidth), height: 42, alignment: .trailing).clipped()
      }.padding(.horizontal, CGFloat(part.padX)).frame(width: geo.size.width, height: geo.size.height, alignment: .leading).clipped()
    }
    .frame(height: 44)
    .popover(item: $aliasTarget) { t in StageAliasPopover(name: t.name, draft: $aliasDraft, onCancel: { aliasTarget = nil }) { store.setWindowAlias(t.id, alias: aliasDraft); aliasTarget = nil } }
  }

  private func folderUtilityPill(p: StagePalette, compact: Bool) -> some View {
    let home = FileManager.default.homeDirectoryForCurrentUser, dlOpen = store.downloadsPopoverOpen
    return HStack(spacing: 1.5) {
      Button { store.openFinderFolder(nil) } label: { utilSeg("访达", "folder", compact: compact, active: false, p: p) }
        .buttonStyle(.plain).help("打开访达（右键常用目录 / 采集选中项）").contextMenu {
          Button("桌面") { store.openFinderFolder(home.appendingPathComponent("Desktop")) }
          Button("文稿") { store.openFinderFolder(home.appendingPathComponent("Documents")) }
          Button("主目录") { store.openFinderFolder(home) }
          Button("应用程序") { store.openFinderFolder(URL(fileURLWithPath: "/Applications")) }
          Divider(); Button("采集访达选中项") { store.fetchFinderSelectionToShelf() }
        }
      Rectangle().fill(p.rimBorder.opacity(0.6)).frame(width: 0.75, height: 14)
      Button { store.setDownloadsPopoverOpen(!dlOpen) } label: { utilSeg("下载", "arrow.down.circle", compact: compact, active: dlOpen, p: p) }
        .buttonStyle(.plain).help("最近下载（右键直接打开 ~/Downloads）").contextMenu {
          Button("在访达中打开下载文件夹") { store.openFinderFolder(Self.downloadsURL) }; Button("刷新最近下载") { store.refreshDownloads() }
        }.popover(isPresented: store.binding(\.downloadsPopoverOpen, set: { store.setDownloadsPopoverOpen($0) }), arrowEdge: .bottom) {
          DownloadsPopoverView(files: store.recentDownloads, palette: p, onRefresh: { store.refreshDownloads() },
                               onOpenFolder: { store.setDownloadsPopoverOpen(false); store.openFinderFolder(Self.downloadsURL) },
                               onOpenFile: { store.setDownloadsPopoverOpen(false); store.openDownloadFile($0) },
                               onReveal: { store.revealInFinder($0) }, onAddShelf: { store.addFilePathToShelf($0) })
        }
    }.padding(2).stageCapsule(palette: p, material: true)
  }

  private func utilSeg(_ title: String, _ icon: String, compact: Bool, active: Bool, p: StagePalette) -> some View {
    HStack(spacing: 2.5) { Image(systemName: icon).font(.system(size: 10.5, weight: active ? .semibold : .medium)); if !compact { Text(title) } }
      .stagePill(fg: active ? p.onAccent : p.textPrimary, bg: active ? p.accent : .clear, size: 10.5, weight: active ? .semibold : .medium, hPad: compact ? 8 : 5, vPad: 4)
      .lineLimit(1).fixedSize(horizontal: true, vertical: false)
  }

  @ViewBuilder
  private func contextualCluster(p: StagePalette, activeEnt: StageEntity?, isStage: Bool, isOneCol: Bool, tier: Int, composerW: CGFloat) -> some View {
    HStack(spacing: tier <= 1 ? 4 : 5) {
      if isStage {
        if let activeEnt {
          if composerW > 0 { FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: true).frame(width: composerW).clipShape(Capsule()) }
          else {
            Button { composerPopoverOpen.toggle() } label: {
              Image(systemName: "paperplane.fill").font(.system(size: 10, weight: .semibold)).foregroundColor(composerPopoverOpen ? p.onAccent : p.accent)
                .stageIconCircle(palette: p, size: 24, fill: composerPopoverOpen ? p.accent : p.cardElevatedBg, border: !composerPopoverOpen)
            }.buttonStyle(.plain).help("快速发送消息到「\(activeEnt.name)」")
              .popover(isPresented: $composerPopoverOpen, arrowEdge: .bottom) { FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: false).frame(width: 340).padding(10) }
          }
        }
        if isOneCol {
          ctxToggle(icon: store.focusRightShelfOpen ? "sidebar.right" : "tray.2", label: (tier >= 3 && store.focusRightShelfOpen) ? "收起中转篮" : "中转篮", compact: tier <= 1,
                    fg: store.focusRightShelfOpen ? p.accent : p.textPrimary, fill: store.focusRightShelfOpen ? p.accentSoft : p.cardElevatedBg, help: "展开/收起右侧中转篮（⌃⌥S）", p: p) { store.toggleFocusRightShelf() }
          if tier >= 1, let activeEnt { StageIconBtn(icon: "arrow.up.forward.app", help: "前置原窗口", palette: p, size: 24, fill: p.cardElevatedBg) { store.explicitActivateEntityApp(activeEnt) } }
        }
        ctxToggle(icon: "doc.viewfinder", label: "采集访达", compact: tier <= 1, fg: p.textPrimary, fill: p.cardElevatedBg, help: "采集当前访达选中项到中转篮", p: p) { store.fetchFinderSelectionToShelf() }
      } else {
        let compact = tier <= 1
        HStack(spacing: 2) {
          ForEach(SpatialCardDisplayStyle.allCases, id: \.self) { style in
            let on = store.spatialDisplayStyle == style, icon = style == .nativeDigest ? "doc.plaintext" : "sparkles.tv"
            Button { if !on { store.toggleSpatialDisplayStyle() } } label: {
              Group { if compact { Image(systemName: icon).font(.system(size: 10, weight: on ? .semibold : .medium)).frame(width: 22, height: 20).foregroundColor(on ? p.onAccent : p.textSecondary).background(on ? p.accent : .clear, in: Capsule()) }
              else { Label(style == .nativeDigest ? "原生" : "实景", systemImage: icon).stagePill(fg: on ? p.onAccent : p.textSecondary, bg: on ? p.accent : .clear, size: 10.5, weight: on ? .semibold : .medium, hPad: 7, vPad: 4).lineLimit(1).fixedSize(horizontal: true, vertical: false) } }
            }.buttonStyle(.plain).help(style.title)
          }
        }.padding(2).stageCapsule(palette: p)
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
    HStack(spacing: tier == 0 ? 2 : (tier <= 2 ? 3 : 4)) {
      dockBtn(tier >= 2 ? "书签耳" : nil, "bookmark", store.activeWorkbenchId != nil, "伴随工作台抽屉", p) { store.toggleWorkbench() }
      dockBtn(tier == 0 ? nil : (tier >= 3 ? "Agent \(store.discoveredAgents.count)" : "\(store.discoveredAgents.count)"), "cpu", false, "Agent 自动发现与登记（\(store.discoveredAgents.count)）", p) { store.setAgentRegistryOpen(true) }
      dockBtn(tier == 0 ? nil : "\(openTodos)", "checklist", store.todosOpen, "待办抽屉（\(openTodos) 项未完成）", p) { store.toggleTodosDrawer() }
      if hasMultiDisplay {
        StageDisplayPickerMenu(store: store, includeCycleAction: true, hideIndicator: true) { m in
          Image(systemName: "display.2").font(.system(size: 11.5)).foregroundColor(store.stageDisplayPreferenceKey.isEmpty ? p.textPrimary : p.accent).padding(4.5).help(m.map { "舞台屏幕：\($0.name)" } ?? "舞台屏幕：跟随空间主窗")
        }
      }
      Menu {
        ForEach(ThemePreference.allCases, id: \.self) { pref in Button { store.setThemePreference(pref, userInitiated: true) } label: { HStack { Text(pref.title); if store.themePreference == pref { Image(systemName: "checkmark") } } } }
        Divider(); Button { store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme) } label: { HStack { Text("所有 App 跟随 Stage 外观"); if store.syncAppsWithStageTheme { Image(systemName: "checkmark") } } }
      } label: { Image(systemName: store.themePreference.icon).font(.system(size: 11.5)).foregroundColor(p.accent).padding(4.5) }.menuStyle(.borderlessButton).menuIndicator(.hidden).help("外观：\(store.themePreference.title)（⌃⌥D）")
      Button { store.setCommandPaletteOpen(!store.commandPaletteOpen) } label: { Text("⌘K").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).lineLimit(1).fixedSize(horizontal: true, vertical: false).foregroundColor(store.commandPaletteOpen ? p.accent : p.textSecondary).padding(.horizontal, 5).padding(.vertical, 4) }.buttonStyle(.plain).help("命令面板（⌘K / ⌃⌥K）")
      Button { store.setSettingsOpen(!store.settingsOpen) } label: { Image(systemName: "gearshape").font(.system(size: 11.5, weight: .medium)).foregroundColor(store.settingsOpen ? p.accent : p.textSecondary).padding(4.5) }.buttonStyle(.plain).help("快捷设置（⌘, / ⌃⌥,）")
    }.padding(.horizontal, 4.5).padding(.vertical, 2).stageCapsule(palette: p, material: true)
  }

  private func dockBtn(_ title: String?, _ icon: String, _ active: Bool, _ help: String, _ p: StagePalette, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      if let title { Label(title, systemImage: icon).font(.system(size: 10.5, weight: .medium)).lineLimit(1).fixedSize(horizontal: true, vertical: false).foregroundColor(active ? p.accent : p.textPrimary).padding(.horizontal, 6).padding(.vertical, 4) }
      else { Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundColor(active ? p.accent : p.textPrimary).padding(5) }
    }.buttonStyle(.plain).help(help)
  }
}

private struct DownloadsPopoverView: View {
  let files: [DownloadFile]; let palette: StagePalette; let onRefresh, onOpenFolder: () -> Void
  let onOpenFile: (DownloadFile) -> Void; let onReveal, onAddShelf: (String) -> Void
  @State private var hoveredId: String? = nil
  private static let dateFmt: DateFormatter = { let d = DateFormatter(); d.dateFormat = "MM-dd HH:mm"; return d }()
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Image(systemName: "arrow.down.circle.fill").font(.system(size: 13)).foregroundColor(palette.accent)
        Text("最近下载").font(.system(size: 13, weight: .semibold)).foregroundColor(palette.textPrimary)
        if !files.isEmpty { Text("\(files.count)").stagePill(fg: palette.textSecondary, bg: palette.inputBg, size: 10, design: .monospaced, hPad: 6, vPad: 1.5) }
        Spacer()
        StageIconBtn(icon: "arrow.clockwise", help: "刷新下载列表", palette: palette, size: 22, fill: palette.inputBg, action: onRefresh)
        StagePillButton(title: "打开文件夹", icon: "folder", active: false, palette: palette, action: onOpenFolder)
      }
      Divider().overlay(palette.rimBorder)
      if files.isEmpty { Text("下载文件夹暂无最近文件").font(.system(size: 11.5)).foregroundColor(palette.textMuted).frame(maxWidth: .infinity).padding(.vertical, 24) }
      else {
        ScrollView { LazyVStack(spacing: 5) { ForEach(files) { file in
          let hovered = hoveredId == file.id
          HStack(spacing: 8) {
            Image(nsImage: FinderFileIconCache.icon(for: file.path, isDirectory: false)).resizable().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1.5) {
              Text(file.name).font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1).truncationMode(.middle)
              Text("\(formatByteSize(file.sizeBytes)) · \(Self.dateFmt.string(from: Date(timeIntervalSince1970: file.modifiedMs / 1000)))").font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted).lineLimit(1)
            }
            Spacer(minLength: 4)
            if hovered {
              StageIconBtn(icon: "folder", help: "在访达中显示", palette: palette, size: 22, fill: palette.cardElevatedBg) { onReveal(file.path) }
              StageIconBtn(icon: "tray.and.arrow.down", help: "加入中转篮", palette: palette, size: 22, fg: palette.accent, fill: palette.accentSoft) { onAddShelf(file.path) }
            }
          }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
            .background(hovered ? palette.cardElevatedBg : palette.inputBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onHover { hoveredId = $0 ? file.id : (hoveredId == file.id ? nil : hoveredId) }.onTapGesture { onOpenFile(file) }
        } } }.frame(maxHeight: 320)
      }
    }.padding(12).frame(width: 340).stageGlass(palette: palette, radius: 22, elevated: true)
  }
}
