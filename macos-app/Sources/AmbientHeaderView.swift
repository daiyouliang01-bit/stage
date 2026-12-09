import AppKit
import SwiftUI

/// Right-grouped unified single 44pt top bar (`BUG-079`, `BUG-082`, `INV-046`):
/// - Left-to-Center: `[TrafficLights / 68pt native reserve]` + Online status + Expansive 4-state `[Quota Strip | Activity Marquee]`.
/// - Right Unified Group: `[Contextual Actions] [空间 | 舞台] [书签耳 · Agent · 任务 · 多屏 · 主题 · ⌘K · 设置]`.
/// Backed by pure `StageViewMath.topBarPartition(...)` (4 monotonic tiers across `[660, 5120]pt`, `alignment: .leading`, `.clipped()`),
/// mathematically preventing left/right clipping on all widths.
struct AmbientHeaderView: View {
  @EnvironmentObject var store: MissionStore
  @State private var aliasTarget: StageEntity? = nil
  @State private var aliasDraft = ""
  @State private var composerPopoverOpen = false

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let activeCount = store.entities.filter(\.isRunning).count
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.ribbonVisibleEntities().first
    let openTodos = store.todos.filter { $0.status != "done" }.count
    let showQuota = store.showQuotaStrip
    let showMarquee = store.showActivityMarquee
    let quotaItems = showQuota ? store.runningDirectQuotaChips() : []
    let isStage = store.viewMode == .stage
    let isOneCol = store.ribbonMaxColumns == 1
    let hasMultiDisplay = store.availableDisplays.count > 1

    GeometryReader { geo in
      let partition = StageViewMath.topBarPartition(
        totalWidth: Double(geo.size.width),
        isStage: isStage,
        isOneCol: isOneCol,
        showQuota: showQuota,
        showMarquee: showMarquee,
        quotaIsEmpty: quotaItems.isEmpty,
        hasMultiDisplay: hasMultiDisplay
      )
      let tier = partition.tier
      let leadGapW = max(0, CGFloat(partition.feedX - partition.leftInfoMaxX))
      let trailGapW = max(0, CGFloat(partition.rightGroupX - partition.feedMaxX))
      let ctxGapW = max(0, CGFloat(partition.modeSwitchX - (partition.rightGroupX + partition.contextualActionsWidth)))
      let dockGapW = max(0, CGFloat(partition.rightGroupMaxX - partition.workspaceDockWidth - (partition.modeSwitchX + partition.modeSwitchWidth)))

      HStack(spacing: 0) {
        // 1. Left Info Cluster: [TrafficLights / 68pt Spatial native reserve] + subtle online indicator
        HStack(spacing: tier == 0 ? 5 : 6) {
          if isStage {
            TrafficLightsView(
              closeHelp: "关闭舞台窗口（归还全部外部窗口，点 Dock 可重开）",
              minimizeHelp: "最小化到 Dock（还原时恢复当前模式）",
              zoomHelp: "退出舞台，返回空间窗口",
              onClose: { store.closeStageWindow() },
              onMinimize: { store.minimizeStageWindow() },
              onZoom: { store.zoomOrExitStage() }
            ).padding(.leading, 2)
          } else {
            Color.clear.frame(width: max(0, 68 - CGFloat(partition.padX)), height: 1)
          }

          HStack(spacing: 4) {
            Circle().fill(palette.liveGreen).frame(width: 6.5, height: 6.5)
            Text(tier < 2 ? "\(activeCount)" : "\(activeCount) 在线")
              .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundColor(palette.textSecondary).lineLimit(1)
          }
        }
        .frame(width: CGFloat(partition.leftInfoWidth), height: 42, alignment: .leading)
        .clipped()

        if leadGapW > 0 { Color.clear.frame(width: leadGapW, height: 1) }

        // 2. Expansive Center Info Band: 4-state Quota Strip + Activity Marquee (maximum uninterrupted width)
        Group {
          if (showQuota || showMarquee) && partition.feedWidth >= 48 {
            let parts = StageViewMath.singleTopBarCenterWidths(
              availableWidth: partition.feedWidth,
              showQuota: showQuota,
              showMarquee: showMarquee,
              quotaIsEmpty: quotaItems.isEmpty
            )
            let canShowQuota = showQuota && parts.quotaWidth >= 48
            let canShowMarquee = showMarquee && parts.marqueeWidth >= 48
            let showLayoutToggle = canShowQuota && !quotaItems.isEmpty && parts.quotaWidth >= 140
            let toggleBudget: CGFloat = showLayoutToggle ? 26 : 0
            let quotaStripW = max(1, CGFloat(parts.quotaWidth) - toggleBudget)

            HStack(spacing: 6) {
              if canShowQuota {
                HStack(spacing: 4) {
                  if showLayoutToggle {
                    Button { store.toggleQuotaBarLayoutMode() } label: {
                      Image(systemName: store.quotaBarLayoutMode == .twoByTwo ? "square.grid.2x2" : "rectangle.split.3x1")
                        .font(.system(size: 9.5, weight: .semibold)).foregroundColor(palette.textSecondary)
                        .stageIconCircle(palette: palette, size: 22, fill: palette.cardElevatedBg, border: true)
                    }.buttonStyle(.plain).help(store.quotaBarLayoutMode == .twoByTwo ? "当前：双排显示（点击切换单排）" : "当前：单排显示（点击切换双排）")
                  }
                  LiveAppQuotaStripView(
                    items: quotaItems, layoutMode: store.quotaBarLayoutMode, availableWidth: quotaStripW, height: 34, palette: palette,
                    onSelectEntity: { eid in
                      if eid.hasPrefix("quota-standalone:") { store.openCustomQuotasDirectory() }
                      else if store.viewMode == .spatial { store.openSpatialPeek(eid) }
                      else { store.focusRibbonEntity(eid) }
                    },
                    onEditAlias: { eid in if let t = store.entities.first(where: { $0.id == eid }) { aliasDraft = store.windowAliases[t.id] ?? t.windowBadge ?? ""; aliasTarget = t } },
                    onRefresh: { Task { await store.refreshQuotaAccounts(force: true); store.showToast("已重读本机实时订阅与 quotas.d 额度") } }
                  )
                }
              }

              if canShowQuota && canShowMarquee {
                Rectangle().fill(palette.rimBorder.opacity(0.5)).frame(width: 0.75, height: 18)
              }

              if canShowMarquee {
                AgentTickerView(fixedWidth: CGFloat(parts.marqueeWidth), height: 28, fontSize: partition.isCompact ? 12 : 13)
              }
            }
            .frame(width: CGFloat(partition.feedWidth), height: 34, alignment: .leading)
            .clipped()
          } else {
            Color.clear.frame(width: CGFloat(partition.feedWidth), height: 34)
          }
        }

        if trailGapW > 0 { Color.clear.frame(width: trailGapW, height: 1) }

        // 3. Right Unified Control Group: [Contextual Actions] [空间 | 舞台] [Workspace Dock]
        HStack(spacing: 0) {
          if partition.contextualActionsWidth >= 24 {
            contextualActionsCluster(
              palette: palette, activeEnt: activeEnt, isStage: isStage, isOneCol: isOneCol,
              tier: tier, composerWidth: CGFloat(partition.composerWidth)
            )
            .frame(width: CGFloat(partition.contextualActionsWidth), height: 42, alignment: .trailing)
            .clipped()
          }

          if ctxGapW > 0 { Color.clear.frame(width: ctxGapW, height: 1) }

          if partition.modeSwitchWidth >= 48 {
            HStack(spacing: 2) {
              ForEach(ViewMode.allCases, id: \.self) { mode in
                let selected = store.viewMode == mode
                Button(mode.title) { store.setViewMode(mode) }
                  .buttonStyle(.plain)
                  .stagePill(
                    fg: selected ? palette.onAccent : palette.textSecondary,
                    bg: selected ? palette.accent : .clear,
                    size: tier == 0 ? 11 : 11.5,
                    weight: selected ? .semibold : .medium,
                    hPad: tier == 0 ? 7.5 : 9,
                    vPad: tier == 0 ? 4 : 4.5
                  )
                  .lineLimit(1)
                  .fixedSize(horizontal: true, vertical: false)
              }
            }
            .padding(2.5)
            .stageCapsule(palette: palette, material: true)
            .frame(width: CGFloat(partition.modeSwitchWidth), height: 42, alignment: .center)
            .clipped()
          }

          if dockGapW > 0 { Color.clear.frame(width: dockGapW, height: 1) }

          if partition.workspaceDockWidth >= 48 {
            workspaceDockCluster(palette: palette, openTodos: openTodos, tier: tier, hasMultiDisplay: hasMultiDisplay)
              .frame(width: CGFloat(partition.workspaceDockWidth), height: 42, alignment: .trailing)
              .clipped()
          }
        }
        .frame(width: CGFloat(partition.rightGroupWidth), height: 42, alignment: .trailing)
        .clipped()
      }
      .padding(.horizontal, CGFloat(partition.padX))
      .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
      .clipped()
    }
    .frame(height: 44)
    .popover(item: $aliasTarget) { t in
      VStack(alignment: .leading, spacing: 10) {
        Text("为「\(t.name)」设置窗口标识（如账号名）").font(.system(size: 12.5, weight: .semibold))
        TextField("例如：工作号 / 主力号 / Flow", text: $aliasDraft).textFieldStyle(.roundedBorder).frame(width: 220)
        HStack { Spacer(); Button("取消") { aliasTarget = nil }; Button("保存") { store.setWindowAlias(t.id, alias: aliasDraft); aliasTarget = nil }.buttonStyle(.borderedProminent) }
      }.padding(14)
    }
  }

  @ViewBuilder
  private func contextualActionsCluster(
    palette: StagePalette, activeEnt: StageEntity?, isStage: Bool, isOneCol: Bool, tier: Int, composerWidth: CGFloat
  ) -> some View {
    HStack(spacing: tier <= 1 ? 4 : 5) {
      if isStage {
        if let activeEnt {
          if composerWidth > 0 {
            FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: true)
              .frame(width: composerWidth)
              .clipShape(Capsule())
          } else {
            Button { composerPopoverOpen.toggle() } label: {
              Image(systemName: "paperplane.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(composerPopoverOpen ? palette.onAccent : palette.accent)
                .stageIconCircle(palette: palette, size: 24, fill: composerPopoverOpen ? palette.accent : palette.cardElevatedBg, border: !composerPopoverOpen)
            }
            .buttonStyle(.plain)
            .help("快速发送消息到「\(activeEnt.name)」")
            .popover(isPresented: $composerPopoverOpen, arrowEdge: .bottom) {
              FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: false)
                .frame(width: 340)
                .padding(10)
            }
          }
        }

        if isOneCol {
          Button { store.toggleFocusRightShelf() } label: {
            if tier <= 1 {
              Image(systemName: store.focusRightShelfOpen ? "sidebar.right" : "tray.2")
                .font(.system(size: 10.5, weight: .semibold)).foregroundColor(store.focusRightShelfOpen ? palette.accent : palette.textPrimary)
                .stageIconCircle(palette: palette, size: 24, fill: store.focusRightShelfOpen ? palette.accentSoft : palette.cardElevatedBg, border: true)
            } else {
              let labelText = (tier >= 3 && store.focusRightShelfOpen) ? "收起中转篮" : "中转篮"
              Label(labelText, systemImage: store.focusRightShelfOpen ? "sidebar.right" : "tray.2")
                .font(.system(size: 10.5, weight: .medium)).foregroundColor(store.focusRightShelfOpen ? palette.accent : palette.textPrimary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 7.5).padding(.vertical, 4.5)
                .stageCapsule(palette: palette, fill: store.focusRightShelfOpen ? palette.accentSoft : palette.cardElevatedBg)
            }
          }.buttonStyle(.plain).help("展开/收起右侧中转篮（快捷键 ⌃⌥S）")

          if tier >= 1, let activeEnt {
            Button { store.explicitActivateEntityApp(activeEnt) } label: {
              Image(systemName: "arrow.up.forward.app").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textSecondary)
                .stageIconCircle(palette: palette, size: 24, fill: palette.cardElevatedBg, border: true)
            }.buttonStyle(.plain).help("前置原窗口")
          }
        }

        Button { store.fetchFinderSelectionToShelf() } label: {
          if tier <= 1 {
            Image(systemName: "doc.viewfinder").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textPrimary)
              .stageIconCircle(palette: palette, size: 24, fill: palette.cardElevatedBg, border: true)
          } else {
            Label("采集访达", systemImage: "doc.viewfinder").font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.textPrimary)
              .lineLimit(1)
              .fixedSize(horizontal: true, vertical: false)
              .padding(.horizontal, 7.5).padding(.vertical, 4.5).stageCapsule(palette: palette)
          }
        }.buttonStyle(.plain).help("采集当前访达选中项到中转篮")
      } else {
        let spatialCompact = tier <= 1
        HStack(spacing: 2) {
          ForEach(SpatialCardDisplayStyle.allCases, id: \.self) { style in
            let active = store.spatialDisplayStyle == style
            let icon = style == .nativeDigest ? "doc.plaintext" : "sparkles.tv"
            let shortTitle = style == .nativeDigest ? "原生" : "实景"
            Button { if !active { store.toggleSpatialDisplayStyle() } } label: {
              if spatialCompact {
                Image(systemName: icon).font(.system(size: 10, weight: active ? .semibold : .medium))
                  .foregroundColor(active ? palette.onAccent : palette.textSecondary)
                  .frame(width: 22, height: 20).background(active ? palette.accent : .clear, in: Capsule())
              } else {
                Label(shortTitle, systemImage: icon)
                  .stagePill(fg: active ? palette.onAccent : palette.textSecondary, bg: active ? palette.accent : .clear, size: 10.5, weight: active ? .semibold : .medium, hPad: 7, vPad: 4)
                  .lineLimit(1)
                  .fixedSize(horizontal: true, vertical: false)
              }
            }.buttonStyle(.plain).help(style.title)
          }
        }.padding(2).stageCapsule(palette: palette)

        Button { store.setSpatialAutoArrange(!store.spatialAutoArrange) } label: {
          let on = store.spatialAutoArrange
          let icon = on ? "rectangle.3.group.fill" : "hand.draw"
          if spatialCompact {
            Image(systemName: icon).font(.system(size: 10.5, weight: .semibold))
              .foregroundColor(on ? palette.onAccent : palette.textPrimary)
              .stageIconCircle(palette: palette, size: 24, fill: on ? palette.accent : palette.cardElevatedBg, border: !on)
          } else {
            Label(on ? "自动排布" : "手动", systemImage: icon)
              .font(.system(size: 10.5, weight: .medium)).foregroundColor(on ? palette.onAccent : palette.textPrimary)
              .lineLimit(1)
              .fixedSize(horizontal: true, vertical: false)
              .padding(.horizontal, 7.5).padding(.vertical, 4.5).stageCapsule(palette: palette, fill: on ? palette.accent : palette.cardElevatedBg)
          }
        }.buttonStyle(.plain).help("自动排布：按窗口宽度自动分列。拖动标题栏或右下角缩放会切到手动布局；单击卡片放大操作，双击进入聚焦")
      }
    }
  }

  private func workspaceDockCluster(palette: StagePalette, openTodos: Int, tier: Int, hasMultiDisplay: Bool) -> some View {
    HStack(spacing: tier == 0 ? 2 : (tier <= 2 ? 3 : 4)) {
      headerAction(
        title: tier >= 2 ? "书签耳" : nil, icon: "bookmark",
        active: store.activeWorkbenchId != nil, help: "伴随工作台抽屉", palette: palette
      ) { store.toggleWorkbench() }

      headerAction(
        title: tier == 0 ? nil : (tier >= 3 ? "Agent \(store.discoveredAgents.count)" : "\(store.discoveredAgents.count)"),
        icon: "cpu", active: false,
        help: "Agent 自动发现与登记（已发现 \(store.discoveredAgents.count)）", palette: palette
      ) { store.setAgentRegistryOpen(true) }

      headerAction(
        title: tier == 0 ? nil : "\(openTodos)", icon: "checklist",
        active: store.todosOpen, help: "待办抽屉（\(openTodos) 项未完成）", palette: palette
      ) { store.toggleTodosDrawer() }

      if hasMultiDisplay {
        StageDisplayPickerMenu(store: store, includeCycleAction: true, hideIndicator: true) { matched in
          Image(systemName: "display.2").font(.system(size: 11.5))
            .foregroundColor(store.stageDisplayPreferenceKey.isEmpty ? palette.textPrimary : palette.accent)
            .padding(4.5)
            .help(matched.map { "舞台显示屏幕：\($0.name)" } ?? (store.stageDisplayPreferenceKey.isEmpty ? "舞台屏幕：跟随空间主窗" : "舞台偏好屏幕未连接，已自动回退"))
        }
      }

      Menu {
        ForEach(ThemePreference.allCases, id: \.self) { pref in
          Button { store.setThemePreference(pref, userInitiated: true) } label: {
            HStack { Text(pref.title); if store.themePreference == pref { Image(systemName: "checkmark") } }
          }
        }
        Divider()
        Button { store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme) } label: {
          HStack { Text("所有 App 跟随 Stage 外观"); if store.syncAppsWithStageTheme { Image(systemName: "checkmark") } }
        }
      } label: {
        Image(systemName: store.themePreference.icon).font(.system(size: 11.5)).foregroundColor(palette.accent).padding(4.5)
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden)
      .help("外观：\(store.themePreference.title)（⌃⌥D 循环切换）")

      Button { store.setCommandPaletteOpen(!store.commandPaletteOpen) } label: {
        Text("⌘K").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
          .foregroundColor(store.commandPaletteOpen ? palette.accent : palette.textSecondary)
          .padding(.horizontal, 5).padding(.vertical, 4)
      }.buttonStyle(.plain).help("命令面板（⌘K / 全局 ⌃⌥K）")

      Button { store.setSettingsOpen(!store.settingsOpen) } label: {
        Image(systemName: "gearshape").font(.system(size: 11.5, weight: .medium))
          .foregroundColor(store.settingsOpen ? palette.accent : palette.textSecondary).padding(4.5)
      }.buttonStyle(.plain).help("快捷设置（⌘, / 全局 ⌃⌥,）")
    }
    .padding(.horizontal, 4.5).padding(.vertical, 2)
    .stageCapsule(palette: palette, material: true)
  }

  private func headerAction(title: String?, icon: String, active: Bool, help: String, palette: StagePalette, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      if let title {
        Label(title, systemImage: icon).font(.system(size: 10.5, weight: .medium)).lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
          .foregroundColor(active ? palette.accent : palette.textPrimary).padding(.horizontal, 6).padding(.vertical, 4)
      } else {
        Image(systemName: icon).font(.system(size: 11, weight: .medium))
          .foregroundColor(active ? palette.accent : palette.textPrimary).padding(5)
      }
    }.buttonStyle(.plain).help(help)
  }
}
