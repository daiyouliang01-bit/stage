import AppKit
import SwiftUI

/// Unified single 44pt top bar (`#116` / `BUG-079`): no clock, no custom PebbleDock, no duplicate 1/2/3-col switcher;
/// configurable Quota strip + Activity Marquee share the flexible center across all 4 `(showQuotaStrip, showActivityMarquee)` states.
struct AmbientHeaderView: View {
  @EnvironmentObject var store: MissionStore
  @State private var aliasTarget: StageEntity? = nil
  @State private var aliasDraft = ""

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let activeCount = store.entities.filter(\.isRunning).count
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.ribbonVisibleEntities().first
    let openTodos = store.todos.filter { $0.status != "done" }.count
    let showQuota = store.showQuotaStrip
    let showMarquee = store.showActivityMarquee
    let quotaItems = showQuota ? store.runningDirectQuotaChips() : []

    GeometryReader { geo in
      let w = geo.size.width
      let compact = w < 1040
      let ultraCompact = w < 820
      let composerW: CGFloat = w >= 1520 ? 196 : (w >= 1220 ? 156 : (w >= 960 ? 124 : 0))

      HStack(spacing: ultraCompact ? 5 : (compact ? 7 : 9)) {
        // Left cluster: window controls, online status, mode switch, compact Stage actions
        HStack(spacing: ultraCompact ? 5 : (compact ? 6 : 8)) {
          if store.viewMode != .spatial {
            TrafficLightsView(
              closeHelp: "关闭舞台窗口（归还全部外部窗口，点 Dock 可重开）",
              minimizeHelp: "最小化到 Dock（还原时恢复当前模式）",
              zoomHelp: "退出舞台，返回空间窗口",
              onClose: { store.closeStageWindow() },
              onMinimize: { store.minimizeStageWindow() },
              onZoom: { store.zoomOrExitStage() }
            ).padding(.leading, 2)
          }

          HStack(spacing: 4) {
            Circle().fill(palette.liveGreen).frame(width: 6.5, height: 6.5)
            Text(w < 1260 ? "\(activeCount)" : "\(activeCount) 在线")
              .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundColor(palette.textSecondary)
          }
          .fixedSize()
          .padding(.leading, store.viewMode == .spatial ? 68 : 2)

          HStack(spacing: 2) {
            ForEach(ViewMode.allCases, id: \.self) { mode in
              let selected = store.viewMode == mode
              Button(mode.title) { store.setViewMode(mode) }
                .buttonStyle(.plain)
                .stagePill(fg: selected ? palette.onAccent : palette.textSecondary, bg: selected ? palette.accent : .clear,
                           size: ultraCompact ? 11 : 12, weight: selected ? .semibold : .medium, hPad: ultraCompact ? 8 : 10, vPad: 4.5)
            }
          }
          .padding(2.5).stageCapsule(palette: palette, material: true).fixedSize()

          if store.viewMode == .stage {
            if let activeEnt, composerW > 0 {
              FloatingHUDComposer(entity: activeEnt, compact: true, shortPlaceholder: true).frame(width: composerW)
            }

            if store.ribbonMaxColumns == 1 {
              Button { store.toggleFocusRightShelf() } label: {
                if compact {
                  Image(systemName: store.focusRightShelfOpen ? "sidebar.right" : "tray.2")
                    .font(.system(size: 10.5, weight: .semibold)).foregroundColor(store.focusRightShelfOpen ? palette.accent : palette.textPrimary)
                    .stageIconCircle(palette: palette, size: 24, fill: store.focusRightShelfOpen ? palette.accentSoft : palette.cardElevatedBg, border: true)
                } else {
                  Label(store.focusRightShelfOpen ? "收起中转篮" : "中转篮", systemImage: store.focusRightShelfOpen ? "sidebar.right" : "tray.2")
                    .font(.system(size: 10.5, weight: .medium)).foregroundColor(store.focusRightShelfOpen ? palette.accent : palette.textPrimary)
                    .padding(.horizontal, 8).padding(.vertical, 4.5).stageCapsule(palette: palette, fill: store.focusRightShelfOpen ? palette.accentSoft : palette.cardElevatedBg)
                }
              }.buttonStyle(.plain).fixedSize().help("展开/收起右侧中转篮（快捷键 ⌃⌥S）")

              if let activeEnt {
                Button { store.explicitActivateEntityApp(activeEnt) } label: {
                  Image(systemName: "arrow.up.forward.app").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textSecondary)
                    .stageIconCircle(palette: palette, size: 24, fill: palette.cardElevatedBg, border: true)
                }.buttonStyle(.plain).fixedSize().help("前置原窗口")
              }
            }

            Button { store.fetchFinderSelectionToShelf() } label: {
              if compact {
                Image(systemName: "doc.viewfinder").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textPrimary)
                  .stageIconCircle(palette: palette, size: 24, fill: palette.cardElevatedBg, border: true)
              } else {
                Label("采集访达", systemImage: "doc.viewfinder").font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.textPrimary)
                  .padding(.horizontal, 8).padding(.vertical, 4.5).stageCapsule(palette: palette)
              }
            }.buttonStyle(.plain).fixedSize().help("采集当前访达选中项到中转篮")
          } else {
            let spatialCompact = w < 1120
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
                      .stagePill(fg: active ? palette.onAccent : palette.textSecondary, bg: active ? palette.accent : .clear, size: 10.5, weight: active ? .semibold : .medium, hPad: 7.5, vPad: 4)
                  }
                }.buttonStyle(.plain).help(style.title)
              }
            }.padding(2).stageCapsule(palette: palette).fixedSize()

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
                  .padding(.horizontal, 8).padding(.vertical, 4.5).stageCapsule(palette: palette, fill: on ? palette.accent : palette.cardElevatedBg)
              }
            }.buttonStyle(.plain).fixedSize().help("自动排布：按窗口宽度自动分列。拖动标题栏或右下角缩放会切到手动布局；单击卡片放大操作，双击进入聚焦")
          }
        }
        .fixedSize(horizontal: true, vertical: false)

        // Flexible center slot: 4-state Quota strip + Activity Marquee (zero overlap from 660..5120pt)
        if showQuota || showMarquee {
          GeometryReader { centerGeo in
            let parts = StageViewMath.singleTopBarCenterWidths(
              availableWidth: Double(centerGeo.size.width),
              showQuota: showQuota,
              showMarquee: showMarquee,
              quotaIsEmpty: quotaItems.isEmpty
            )
            let canShowQuota = showQuota && parts.quotaWidth >= 48
            let canShowMarquee = showMarquee && parts.marqueeWidth >= 48
            let showLayoutToggle = canShowQuota && !quotaItems.isEmpty && parts.quotaWidth >= 140
            let toggleBudget: CGFloat = showLayoutToggle ? 28 : 0
            let quotaStripW = max(1, CGFloat(parts.quotaWidth) - toggleBudget)

            HStack(spacing: 6) {
              if canShowQuota {
                HStack(spacing: 4) {
                  if showLayoutToggle {
                    Button { store.toggleQuotaBarLayoutMode() } label: {
                      Image(systemName: store.quotaBarLayoutMode == .twoByTwo ? "square.grid.2x2" : "rectangle.split.3x1")
                        .font(.system(size: 9.5, weight: .semibold)).foregroundColor(palette.textSecondary)
                        .stageIconCircle(palette: palette, size: 22, fill: palette.cardElevatedBg, border: true)
                    }.buttonStyle(.plain).fixedSize().help(store.quotaBarLayoutMode == .twoByTwo ? "当前：双排显示（点击切换单排）" : "当前：单排显示（点击切换双排）")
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
                AgentTickerView(fixedWidth: CGFloat(parts.marqueeWidth), height: 28, fontSize: compact ? 12 : 13)
              }
            }
            .frame(width: centerGeo.size.width, height: centerGeo.size.height, alignment: .leading)
            .clipped()
          }
          .frame(maxWidth: .infinity, maxHeight: 34)
        } else {
          Spacer(minLength: 4)
        }

        // Right cluster: workbench, agents, todos, displays, theme, command palette, settings (no duplicate 1/2/3-col!)
        HStack(spacing: ultraCompact ? 2 : 4) {
          headerAction(title: compact ? nil : "书签耳", icon: "bookmark", active: store.activeWorkbenchId != nil, help: "伴随工作台抽屉", palette: palette) { store.toggleWorkbench() }
          headerAction(title: ultraCompact ? nil : (compact ? "\(store.discoveredAgents.count)" : "Agent \(store.discoveredAgents.count)"), icon: "cpu", active: false, help: "Agent 自动发现与登记（已发现 \(store.discoveredAgents.count)）", palette: palette) { store.setAgentRegistryOpen(true) }
          headerAction(title: "\(openTodos)", icon: "checklist", active: store.todosOpen, help: "待办抽屉（\(openTodos) 项未完成）", palette: palette) { store.toggleTodosDrawer() }

          if store.availableDisplays.count > 1 {
            StageDisplayPickerMenu(store: store, includeCycleAction: true, hideIndicator: true) { matched in
              Image(systemName: "display.2").font(.system(size: 11.5))
                .foregroundColor(store.stageDisplayPreferenceKey.isEmpty ? palette.textPrimary : palette.accent)
                .padding(5)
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
            Image(systemName: store.themePreference.icon).font(.system(size: 11.5)).foregroundColor(palette.accent).padding(5)
          }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .help("外观：\(store.themePreference.title)（⌃⌥D 循环切换）")

          Button { store.setCommandPaletteOpen(!store.commandPaletteOpen) } label: {
            Text("⌘K").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
              .foregroundColor(store.commandPaletteOpen ? palette.accent : palette.textSecondary)
              .padding(.horizontal, 5.5).padding(.vertical, 4)
          }.buttonStyle(.plain).help("命令面板（⌘K / 全局 ⌃⌥K）")

          Button { store.setSettingsOpen(!store.settingsOpen) } label: {
            Image(systemName: "gearshape").font(.system(size: 11.5, weight: .medium))
              .foregroundColor(store.settingsOpen ? palette.accent : palette.textSecondary).padding(5)
          }.buttonStyle(.plain).help("快捷设置（⌘, / 全局 ⌃⌥,）")
        }
        .padding(.horizontal, 4.5).padding(.vertical, 2).stageCapsule(palette: palette, material: true).fixedSize()
      }
      .padding(.horizontal, ultraCompact ? 8 : 10)
      .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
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

  private func headerAction(title: String?, icon: String, active: Bool, help: String, palette: StagePalette, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      if let title {
        Label(title, systemImage: icon).font(.system(size: 11, weight: .medium))
          .foregroundColor(active ? palette.accent : palette.textPrimary).padding(.horizontal, 7).padding(.vertical, 4.5)
      } else {
        Image(systemName: icon).font(.system(size: 11, weight: .medium))
          .foregroundColor(active ? palette.accent : palette.textPrimary).padding(5.5)
      }
    }.buttonStyle(.plain).help(help)
  }
}
