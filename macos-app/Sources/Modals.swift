import Cocoa
import SwiftUI

struct AgentRegistryModalView: View {
  @EnvironmentObject var store: MissionStore
  @State private var name = ""; @State private var bundleId = ""; @State private var appPath = ""
  @State private var cliCommand = ""; @State private var modeLabel = "自定义 Agent"; @State private var cwd = AppPaths.projectRoot

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("本机 Agent 自动发现与扩展登记").font(.system(size: 15, weight: .semibold)).foregroundColor(palette.textPrimary)
        Spacer()
        Button("关闭") { store.agentRegistryOpen = false }
      }
      ScrollView {
        LazyVStack(spacing: 8) {
          ForEach(store.discoveredAgents) { ag in
            HStack(spacing: 10) {
              RealAppIconView(appPath: ag.appPath, bundleId: ag.bundleId, fallbackName: ag.name, size: 28, cornerRadius: 7)
              VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                  Text(ag.name).font(.system(size: 12.5, weight: .semibold))
                  Text(ag.modeLabel).stagePill(fg: palette.accent, bg: palette.accentSoft, size: 10, hPad: 6, vPad: 2)
                }
                Text("\(ag.bundleId)  ·  \(ag.cliCommand ?? ag.appPath ?? ag.source)")
                  .font(.system(size: 10.5, design: .monospaced)).foregroundColor(palette.textSecondary).lineLimit(1)
              }
              Spacer()
              Circle().fill(ag.running ? palette.liveGreen : palette.textMuted).frame(width: 8, height: 8)
            }
            .padding(8).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12))
          }
        }
      }.frame(height: 220)

      Divider().overlay(palette.rimBorder)
      Text("新增自定义 Agent（支持任意桌面 App 或本地 CLI 命令）").font(.system(size: 12.5, weight: .semibold))
      HStack(spacing: 8) { TextField("名称 (如 OpenCode)", text: $name); TextField("CLI 命令 (可选, 如 omp/claude/codex)", text: $cliCommand) }.textFieldStyle(.roundedBorder)
      HStack(spacing: 8) { TextField("Bundle ID (可选)", text: $bundleId); TextField("App 路径 (可选, 如 /Applications/Cursor.app)", text: $appPath) }.textFieldStyle(.roundedBorder)
      HStack(spacing: 8) {
        TextField("默认工作目录", text: $cwd).textFieldStyle(.roundedBorder)
        Button("登记并立即接入") {
          guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
          store.registerCustomAgent(name: name, bundleId: bundleId, appPath: appPath, cliCommand: cliCommand, modeLabel: modeLabel, cwd: cwd)
          name = ""; bundleId = ""; appPath = ""; cliCommand = ""
        }.buttonStyle(.borderedProminent)
      }
    }
    .padding(18).frame(width: 640, height: 470)
  }
}

struct CommandPaletteModalView: View {
  @EnvironmentObject var store: MissionStore
  @State private var query = ""; @State private var selectedIndex = 0
  @FocusState private var searchFocused: Bool

  private struct PaletteEntry: Identifiable {
    enum Kind {
      case command(icon: String, tint: Color, subtitle: String, shortcut: String?, run: () -> Void)
      case entity(StageEntity, pinned: Bool)
    }
    let id: String; let section: String; let title: String; let keywords: String; let kind: Kind
  }

  private static let quickIds: Set<String> = [
    "cmd-theme-system", "cmd-theme-light", "cmd-theme-dark", "cmd-settings",
    "cmd-mode-spatial", "cmd-stage-1", "cmd-stage-2", "cmd-stage-3", "cmd-quota-refresh",
  ]

  private func cmd(_ id: String, _ title: String, _ kw: String, _ icon: String, _ tint: Color, _ sub: String, _ key: String? = nil, _ run: @escaping () -> Void) -> PaletteEntry {
    PaletteEntry(id: id, section: "快捷指令", title: title, keywords: kw, kind: .command(icon: icon, tint: tint, subtitle: sub, shortcut: key, run: run))
  }

  private func buildEntries(palette: StagePalette, trimmed: String) -> [PaletteEntry] {
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId })
    let activePinned = activeEnt.map { store.ribbonPinnedIds.contains($0.id) } ?? false
    let syncDesc = store.syncAppsWithStageTheme ? "同步所有跟随系统的 App" : "仅 MacStage"

    var cmds: [PaletteEntry] = [
      cmd("cmd-theme-system", "外观：跟随电脑", "theme appearance system auto follow 跟随 系统 电脑 外观 主题", "circle.lefthalf.filled", palette.accent, store.themePreference == .system ? "当前已选中" : "随 macOS 自动切换") { store.setThemePreference(.system) },
      cmd("cmd-theme-light", "外观：白天模式", "theme appearance light gallery day 白天 浅色 晨光 外观 主题", "sun.max.fill", palette.accent, syncDesc) { store.setThemePreference(.gallery) },
      cmd("cmd-theme-dark", "外观：黑夜模式", "theme appearance dark dusk night 黑夜 深色 暗夜 夜间 外观 主题", "moon.stars.fill", palette.accent, syncDesc) { store.setThemePreference(.dusk) },
      cmd("cmd-theme-cycle", "外观：循环切换（跟随 / 白天 / 黑夜）", "theme toggle cycle switch 切换 外观 黑夜 白天", "arrow.triangle.2.circlepath", palette.accent, "当前：\(store.themePreference.title)", "⌃⌥D") { store.cycleThemePreference() },
      cmd("cmd-theme-sync", store.syncAppsWithStageTheme ? "关闭：所有 App 跟随 Stage 外观" : "开启：所有 App 跟随 Stage 外观", "sync apps theme dark mode system 同步 所有 应用 外观 跟随", "macwindow.on.rectangle", palette.accent, store.syncAppsWithStageTheme ? "当前已开启" : "当前仅切换 MacStage") { store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme) },
      cmd("cmd-stage-bars-dynamic-bg", store.stageBarsDynamicBackground ? "关闭：舞台上下栏动态背景" : "开启：舞台上下栏动态背景", "dynamic video background stage bar animate 动态 背景 舞台 顶栏 底栏", store.stageBarsDynamicBackground ? "sparkles.rectangle.stack.fill" : "sparkles.rectangle.stack", palette.accent, "仅顶栏与底栏流动，中间 App 区保持静态") { store.setStageBarsDynamicBackground(!store.stageBarsDynamicBackground) },
      cmd("cmd-settings", "打开快捷设置", "settings preferences config 设置 偏好 快捷键 外观", "gearshape.fill", palette.textSecondary, "外观、布局、额度与快捷键", "⌃⌥,") { store.setSettingsOpen(true) },
      cmd("cmd-mode-spatial", "切换到空间模式", "mode spatial canvas 空间 卡片 桌面", "square.grid.2x2", palette.liveGreen, store.viewMode == .spatial ? "当前模式" : "自由卡片全景视图", "⌃⌥1") { store.setViewMode(.spatial) },
      cmd("cmd-stage-1", "舞台：切换为 1 栏聚焦", "mode focus stage 1 column 舞台 聚焦 单窗 中转篮", "rectangle.inset.filled", palette.liveGreen, (store.viewMode == .stage && store.ribbonMaxColumns == 1) ? "当前模式" : "单窗居中 + 可选中转篮", "⌃⌥2") { store.setRibbonMaxColumns(1); if store.viewMode != .stage { store.setViewMode(.stage) } },
      cmd("cmd-stage-2", "舞台：切换为 2 栏并排", "mode ribbon stage 2 columns 舞台 连排 联排 两栏 2栏", "rectangle.split.2x1", palette.liveGreen, (store.viewMode == .stage && store.ribbonMaxColumns == 2) ? "当前模式" : "每屏并排 2 个等宽窗口", "⌃⌥3") { store.setRibbonMaxColumns(2); if store.viewMode != .stage { store.setViewMode(.stage) } },
      cmd("cmd-stage-3", "舞台：切换为 3 栏并排", "mode ribbon stage 3 columns 舞台 连排 联排 三栏 3栏", "rectangle.split.3x1", palette.liveGreen, (store.viewMode == .stage && store.ribbonMaxColumns == 3) ? "当前模式" : "每屏并排 3 个等宽窗口", "⌃⌥4") { store.setRibbonMaxColumns(3); if store.viewMode != .stage { store.setViewMode(.stage) } },
      cmd("cmd-stage-next-screen", "舞台：切换到下一块屏幕", "screen display monitor next external secondary 副屏 多屏 显示器 切屏 换屏 屏幕", "display.2", palette.accent, store.availableDisplays.count >= 2 ? "在已连接的多块显示器间循环移动舞台" : "当前仅检测到 1 块显示器") { store.cycleStageDisplay() },
      cmd("cmd-stage-screen-auto", "舞台屏幕：跟随空间主窗", "screen display auto follow main window 屏幕 跟随 主窗 自动", "macwindow.on.rectangle", palette.liveGreen, store.stageDisplayPreferenceKey.isEmpty ? "当前已开启" : "取消固定屏幕，在哪块屏进舞台就在哪块屏展开") { store.setStageDisplayPreference(nil) },
    ]
    if store.availableDisplays.count > 1 {
      for d in store.availableDisplays {
        cmds.append(cmd("cmd-stage-screen-\(d.id)", "舞台：移至 \(d.name)", "screen display monitor \(d.rawName) \(d.isPrimary ? "主屏" : "副屏") 屏幕 显示器", d.isPrimary ? "laptopcomputer" : "display", palette.accent, "\(d.isPrimary ? "主屏" : "副屏") · \(d.widthPt)×\(d.heightPt)") { store.setStageDisplayPreference(d) })
      }
    }
    cmds.append(contentsOf: [
      cmd("cmd-restore-borrowed", "归还全部外部窗口到原始大小与位置", "restore undock reset return 归还 恢复 原始 窗口 尺寸", "arrow.uturn.backward.square", palette.urgentAmber, "将舞台曾调整过尺寸的窗口还原") { store.restoreAllBorrowedWindowsNow() },
      cmd("cmd-ribbon-pin", activePinned ? "舞台：取消固定当前 App" : "舞台：固定当前 App 到左侧前排", "ribbon stage pin lock freeze 固定 钉住 常驻 前排", activePinned ? "pin.slash" : "pin.fill", palette.accent, activeEnt?.name ?? "当前激活应用") { if let e = activeEnt { store.togglePinRibbonEntity(e.id) } },
      cmd("cmd-ribbon-left", "舞台：向左滚动一栏", "ribbon stage scroll left 舞台 连排 左 滚动", "arrow.left.square", palette.textSecondary, "查看左侧窗口", "⌃⌥←") { if store.viewMode == .stage { store.scrollRibbon(delta: -1) } },
      cmd("cmd-ribbon-right", "舞台：向右滚动一栏", "ribbon stage scroll right 舞台 连排 右 滚动", "arrow.right.square", palette.textSecondary, "查看右侧窗口", "⌃⌥→") { if store.viewMode == .stage { store.scrollRibbon(delta: 1) } },
      cmd("cmd-ribbon-front", "舞台：回到固定前排", "ribbon stage scroll front home 舞台 连排 回到 前排", "arrow.up.to.line", palette.textSecondary, "偏移归零", "⌃⌥↑") { if store.viewMode == .stage { store.scrollRibbonToFront() } },
      cmd("cmd-quota-refresh", "刷新全部订阅额度", "quota subscription refresh claude gpt codex quotas 额度 订阅 刷新", "arrow.clockwise.circle", palette.liveGreen, "重读本机实时采样与 quotas.d 自定义额度") { Task { await store.refreshQuotaAccounts(force: true); store.showToast("已刷新本地订阅额度") } },
      cmd("cmd-toggle-quota-strip", store.showQuotaStrip ? "隐藏顶部额度条" : "显示顶部额度条", "quota bar strip top toggle hide show 额度 顶栏 隐藏 显示", "chart.pie", palette.accent, store.showQuotaStrip ? "当前已显示于单行 44pt 顶栏中央" : "当前已隐藏") { store.setShowQuotaStrip(!store.showQuotaStrip) },
      cmd("cmd-toggle-marquee", store.showActivityMarquee ? "隐藏顶部活动跑马灯" : "显示顶部活动跑马灯", "marquee ticker activity bar top toggle hide show 跑马灯 活动 顶栏 隐藏 显示", "waveform.path.ecg", palette.accent, store.showActivityMarquee ? "当前已显示于单行 44pt 顶栏中央" : "当前已隐藏") { store.setShowActivityMarquee(!store.showActivityMarquee) },
      cmd("cmd-shelf-toggle", store.focusRightShelfOpen ? "收起 1 栏中转篮" : "展开 1 栏中转篮", "shelf drawer clipboard right 中转篮 剪贴板 抽屉 额度", "sidebar.right", palette.textSecondary, "仅舞台 1 栏生效", "⌃⌥S") { if store.ribbonMaxColumns != 1 { store.setRibbonMaxColumns(1) }; if store.viewMode != .stage { store.setViewMode(.stage) }; store.toggleFocusRightShelf() },
      cmd("cmd-todos", store.todosOpen ? "关闭待办抽屉" : "打开待办抽屉", "todo task checklist 待办 任务", "checklist", palette.textSecondary, "待办 \(store.todos.filter { $0.status != "done" }.count) 项") { store.toggleTodosDrawer() },
      cmd("cmd-workbench", store.activeWorkbenchId != nil ? "关闭书签耳" : "打开书签耳", "bookmark workbench 书签 工作台", "bookmark", palette.textSecondary, "伴随工作台抽屉") { store.toggleWorkbench() },
      cmd("cmd-agents", "打开 Agent 管理面板", "agent registry discover cpu 管理 发现", "cpu", palette.textSecondary, "已发现 \(store.discoveredAgents.count) 个 Agent") { store.setAgentRegistryOpen(true) },
      cmd("cmd-spatial-style", "空间：切换卡片样式（会话流 / 实景画面）", "spatial digest live preview 空间 样式 会话 实景", "sparkles.rectangle.stack", palette.textSecondary, "当前：\(store.spatialDisplayStyle.title)") { store.toggleSpatialDisplayStyle() },
      cmd("cmd-spatial-reset", "空间：重置并开启自动排布", "spatial reset layout arrange 空间 重置 排布", "rectangle.3.group", palette.textSecondary, "恢复瀑布流网格") { store.setSpatialAutoArrange(true); store.resetSpatialLayout() },
      cmd("cmd-dock-sync", "程序坞：从系统程序坞同步常用 App", "dock launcher import sync 程序坞 同步 导入", "dock.rectangle", palette.accent, "当前已导入 \(store.dockLauncherApps.count) 个（只读方案 A）") { store.importAppsFromSystemDock(showFeedback: true) },
      cmd("cmd-dock-sys-settings", "系统设置：开启自动隐藏程序坞", "dock autohide system settings 程序坞 自动隐藏 系统设置", "gearshape.2", palette.textSecondary, store.systemDockAutoHidden ? "系统已开启自动隐藏" : "建议开启以释放舞台底部空间") { store.openSystemDockSettings() },
    ])

    let entityEntries = store.entities.sorted { a, b in
      if a.isRunning != b.isRunning { return a.isRunning }
      if (a.windowCount > 0) != (b.windowCount > 0) { return a.windowCount > 0 }
      return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }.map { ent in
      PaletteEntry(id: "ent-\(ent.id)", section: "应用与 Agent", title: ent.windowBadge ?? ent.name,
                   keywords: "\(ent.name) \(ent.bundleId) \(ent.modeLabel) \(ent.windowTitle)",
                   kind: .entity(ent, pinned: store.ribbonPinnedIds.contains(ent.id)))
    }

    if trimmed.isEmpty { return cmds.filter { Self.quickIds.contains($0.id) } + entityEntries }
    let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
    let matches: (PaletteEntry) -> Bool = { let hay = ($0.title + " " + $0.keywords).lowercased(); return tokens.allSatisfy(hay.contains) }
    return cmds.filter(matches) + entityEntries.filter(matches)
  }

  private func execute(_ entry: PaletteEntry) {
    store.commandPaletteOpen = false
    switch entry.kind {
    case .command(_, _, _, _, let run): run()
    case .entity(let ent, _):
      if store.viewMode == .stage { store.focusRibbonEntity(ent.id) }
      else if ent.windowCount > 0 && ent.pid > 0 { store.openSpatialPeek(ent.id) }
      else { store.selectEntity(ent.id) }
    }
  }

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let entries = buildEntries(palette: palette, trimmed: query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    let clamped = entries.isEmpty ? 0 : min(max(0, selectedIndex), entries.count - 1)

    VStack(spacing: 10) {
      HStack(spacing: 9) {
        Image(systemName: "magnifyingglass").font(.system(size: 13.5, weight: .medium)).foregroundColor(palette.accent)
        TextField("搜索指令、外观、模式或切换应用 / Agent…", text: $query)
          .textFieldStyle(.plain).font(.system(size: 14)).foregroundColor(palette.textPrimary).focused($searchFocused)
          .onSubmit { if !entries.isEmpty { execute(entries[clamped]) } }
        if !query.isEmpty {
          Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundColor(palette.textMuted) }.buttonStyle(.plain)
        }
        Button("Esc") { store.commandPaletteOpen = false }.buttonStyle(.plain).stageKeyBadge(palette: palette)
      }
      .padding(.horizontal, 12).padding(.vertical, 10)
      .stageSurface(palette: palette, radius: 12, fill: palette.inputBg, lineWidth: 0.8)

      ScrollViewReader { proxy in
        ScrollView {
          if entries.isEmpty {
            VStack(spacing: 6) {
              Image(systemName: "sparkle.magnifyingglass").font(.system(size: 22)).foregroundColor(palette.textMuted)
              Text("未找到匹配的指令或应用").font(.system(size: 12.5)).foregroundColor(palette.textSecondary)
            }.frame(maxWidth: .infinity).padding(.top, 90)
          } else {
            LazyVStack(alignment: .leading, spacing: 4) {
              ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                if idx == 0 || entries[idx - 1].section != entry.section {
                  Text(entry.section).font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textMuted)
                    .padding(.horizontal, 8).padding(.top, idx == 0 ? 2 : 8).padding(.bottom, 2)
                }
                Button { execute(entry) } label: { paletteRow(entry, isSelected: idx == clamped, palette: palette) }
                  .buttonStyle(.plain).id(entry.id).onHover { if $0 { selectedIndex = idx } }
              }
            }.padding(.bottom, 4)
          }
        }
        .onChange(of: selectedIndex) { _, v in
          guard !entries.isEmpty else { return }
          withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(entries[min(max(0, v), entries.count - 1)].id, anchor: .center) }
        }
      }.frame(maxHeight: .infinity)

      HStack(spacing: 12) {
        Label("↑↓ 选择", systemImage: "arrow.up.arrow.down"); Label("↵ 执行", systemImage: "return"); Spacer()
        Text("全局呼出 ⌃⌥K · 快捷设置 ⌃⌥,").font(.system(size: 10.5, design: .monospaced))
      }.font(.system(size: 10.5)).foregroundColor(palette.textMuted).padding(.horizontal, 4)
    }
    .padding(14).frame(width: 560, height: 440)
    .onAppear { selectedIndex = 0; DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { searchFocused = true } }
    .onChange(of: query) { _, _ in selectedIndex = 0 }
    .onKeyPress(.upArrow) { guard !entries.isEmpty else { return .ignored }; selectedIndex = (clamped - 1 + entries.count) % entries.count; return .handled }
    .onKeyPress(.downArrow) { guard !entries.isEmpty else { return .ignored }; selectedIndex = (clamped + 1) % entries.count; return .handled }
    .onKeyPress(.escape) { store.commandPaletteOpen = false; return .handled }
  }

  private func paletteRow(_ entry: PaletteEntry, isSelected: Bool, palette: StagePalette) -> some View {
    HStack(spacing: 10) {
      switch entry.kind {
      case .command(let icon, let tint, let subtitle, let shortcut, _):
        ZStack {
          RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isSelected ? palette.accent.opacity(0.22) : tint.opacity(0.14)).frame(width: 26, height: 26)
          Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundColor(isSelected ? palette.accent : tint)
        }
        VStack(alignment: .leading, spacing: 1) {
          Text(entry.title).font(.system(size: 13, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1)
          Text(subtitle).font(.system(size: 10.5)).foregroundColor(palette.textSecondary).lineLimit(1)
        }
        Spacer()
        if let shortcut { Text(shortcut).stageKeyBadge(palette: palette) }

      case .entity(let item, let pinned):
        RealAppIconView(appPath: item.appPath, bundleId: item.bundleId, fallbackName: item.name, size: 24, cornerRadius: 6)
        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 5) {
            Text(entry.title).font(.system(size: 13, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1)
            if pinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundColor(palette.accent) }
          }
          if !item.windowTitle.isEmpty && item.windowTitle != item.name {
            Text(item.windowTitle).font(.system(size: 10.5)).foregroundColor(palette.textMuted).lineLimit(1)
          }
        }
        Spacer()
        HStack(spacing: 5) {
          Circle().fill(item.isRunning ? palette.liveGreen : palette.textMuted.opacity(0.45)).frame(width: 6, height: 6)
          Text(item.modeLabel).font(.system(size: 10.5)).foregroundColor(palette.textSecondary)
        }
      }
    }
    .padding(.horizontal, 9).padding(.vertical, 7)
    .stageSurface(palette: palette, radius: 9, fill: isSelected ? palette.accentSoft : palette.inputBg.opacity(0.55), border: isSelected ? palette.accent.opacity(0.55) : .clear)
  }
}

struct QuickSettingsModalView: View {
  @EnvironmentObject var store: MissionStore

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let summaries = QuotaMatcher.allProviderSummaries(in: store.quotaAccounts)
    let validAccounts = store.quotaAccounts.filter(\.hasQuotaData).count

    VStack(spacing: 12) {
      HStack {
        HStack(spacing: 8) {
          Image(systemName: "slider.horizontal.3").font(.system(size: 14, weight: .semibold)).foregroundColor(palette.accent)
          VStack(alignment: .leading, spacing: 1) {
            Text("快捷设置").font(.system(size: 15, weight: .semibold)).foregroundColor(palette.textPrimary)
            Text("外观同步 · 舞台布局 · 订阅额度 · 全局快捷键").font(.system(size: 10.5)).foregroundColor(palette.textSecondary)
          }
        }
        Spacer()
        Button("完成") { store.setSettingsOpen(false) }.buttonStyle(.plain)
          .stagePill(fg: palette.onAccent, bg: palette.accent, size: 11.5, hPad: 11, vPad: 5)
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          SettingsCard(title: "外观与 App 跟随", icon: "circle.lefthalf.filled", palette: palette) {
            HStack(spacing: 7) {
              ForEach(ThemePreference.allCases, id: \.self) { pref in
                let sel = store.themePreference == pref
                Button { store.setThemePreference(pref, userInitiated: true) } label: {
                  VStack(spacing: 4) {
                    Image(systemName: pref.icon).font(.system(size: 14, weight: .semibold))
                    Text(pref.title).font(.system(size: 12, weight: sel ? .semibold : .medium))
                  }
                  .foregroundColor(sel ? palette.onAccent : palette.textPrimary)
                  .frame(maxWidth: .infinity).padding(.vertical, 9)
                  .stageSurface(palette: palette, radius: 10, fill: sel ? palette.accent : palette.inputBg, border: sel ? .clear : palette.rimBorder, lineWidth: 0.8)
                }.buttonStyle(.plain)
              }
            }
            SettingsToggleRow(title: "所有 App 跟随 Stage 外观", subtitle: "切换白天/黑夜时同步 macOS 系统深浅色，所有跟随系统的 App 一起切换", palette: palette, isOn: Binding(get: { store.syncAppsWithStageTheme }, set: { store.setSyncAppsWithStageTheme($0) }))
            SettingsToggleRow(title: "退出 MacStage 时恢复系统原外观", palette: palette, isOn: Binding(get: { store.restoreSystemThemeOnExit }, set: { store.setRestoreSystemThemeOnExit($0) }))
              .disabled(!store.syncAppsWithStageTheme).opacity(store.syncAppsWithStageTheme ? 1 : 0.5)
            SettingsToggleRow(title: "舞台上下栏动态背景", subtitle: "仅在舞台顶部与底部控制栏播放与空间一致的动态背景，中间 App 区域保持静态", palette: palette, isOn: Binding(get: { store.stageBarsDynamicBackground }, set: { store.setStageBarsDynamicBackground($0) }))
            if let err = store.lastAppearanceSyncError {
              HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundColor(palette.urgentAmber)
                Text(err).font(.system(size: 10.5)).foregroundColor(palette.textPrimary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("去授权") { store.openAutomationSettings() }.buttonStyle(.plain).stagePill(fg: palette.accent, bg: palette.accentSoft, weight: .semibold, hPad: 8, vPad: 4)
              }.padding(8).background(palette.urgentAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            Text("注：在自身设置里手动锁定浅色/深色的 App，需先改为“跟随系统”才会同步。").font(.system(size: 10)).foregroundColor(palette.textMuted)
          }

          SettingsCard(title: "舞台布局", icon: "rectangle.split.3x1", palette: palette) {
            SettingsSegmentedRow(title: "舞台默认栏数", options: [(1, "1 栏"), (2, "2 栏"), (3, "3 栏")], selection: store.ribbonMaxColumns, palette: palette) { store.setRibbonMaxColumns($0) }

            HStack {
              Text("舞台显示屏幕").font(.system(size: 12.5, weight: .medium)).foregroundColor(palette.textPrimary)
              Spacer()
              StageDisplayPickerMenu(store: store) { matched in
                let title = store.stageDisplayPreferenceKey.isEmpty ? "跟随空间主窗"
                  : (matched?.name ?? "\(store.stageDisplayPreferenceName.isEmpty ? "指定屏幕" : store.stageDisplayPreferenceName)（未连接）")
                HStack(spacing: 6) {
                  Image(systemName: "display.2").font(.system(size: 11)).foregroundColor(palette.accent)
                  Text(title).font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1)
                  Image(systemName: "chevron.up.chevron.down").font(.system(size: 9.5, weight: .semibold)).foregroundColor(palette.textSecondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 5).background(palette.inputBg, in: Capsule())
              }
            }
            Text("默认跟随空间主窗所在屏；在空间模式将主窗拖到副屏后点「舞台」即可在副屏展开。").font(.system(size: 10)).foregroundColor(palette.textMuted)

            SettingsToggleRow(title: "显示顶部额度条", subtitle: "在单行 44pt 顶栏中央展示本机直读与 quotas.d 订阅额度", palette: palette, isOn: Binding(get: { store.showQuotaStrip }, set: { store.setShowQuotaStrip($0) }))
            SettingsToggleRow(title: "显示顶部活动跑马灯", subtitle: "在单行 44pt 顶栏中央展示所有运行中 App 的实时动态；可与额度条独立开关或全部留白", palette: palette, isOn: Binding(get: { store.showActivityMarquee }, set: { store.setShowActivityMarquee($0) }))
            Divider().opacity(0.4)
            SettingsSegmentedRow(title: "空间卡片样式", options: SpatialCardDisplayStyle.allCases.map { ($0, $0.title) }, selection: store.spatialDisplayStyle, palette: palette) {
              if store.spatialDisplayStyle != $0 { store.toggleSpatialDisplayStyle() }
            }
            SettingsToggleRow(title: "空间卡片自动瀑布流排布", palette: palette, isOn: Binding(get: { store.spatialAutoArrange }, set: { store.setSpatialAutoArrange($0) }))
          }

          SettingsCard(title: "程序坞接管（方案 A）", icon: "dock.rectangle", palette: palette) {
            SettingsToggleRow(title: "底栏显示程序坞启动区", palette: palette, isOn: Binding(get: { store.dockLauncherEnabled }, set: { store.setDockLauncherEnabled($0) }))
            HStack(spacing: 8) {
              Circle().fill(store.systemDockAutoHidden ? palette.liveGreen : palette.urgentAmber).frame(width: 6.5, height: 6.5)
              Text(store.systemDockAutoHidden ? "系统程序坞已自动隐藏" : "系统程序坞当前常驻（建议开启自动隐藏）").font(.system(size: 11)).foregroundColor(palette.textSecondary).lineLimit(1)
              Spacer(minLength: 4)
              Button("去系统设置开启自动隐藏") { store.openSystemDockSettings() }.buttonStyle(.plain).stagePill(fg: palette.accent, bg: palette.accentSoft, weight: .semibold, hPad: 8, vPad: 4)
              Button { store.refreshSystemDockStatus() } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textSecondary).stageIconCircle(palette: palette, size: 22)
              }.buttonStyle(.plain).help("刷新系统程序坞自动隐藏状态")
            }
            SettingsSegmentedRow(title: "底栏常驻未打开 App 图标", options: [(0, "仅弹出"), (4, "4 个"), (6, "6 个"), (8, "8 个")], selection: store.dockLauncherInlineCount, palette: palette) { store.setDockLauncherInlineCount($0) }
              .disabled(!store.dockLauncherEnabled).opacity(store.dockLauncherEnabled ? 1 : 0.5)
            Button { store.importAppsFromSystemDock(showFeedback: true) } label: {
              Label("从系统程序坞重新导入（当前 \(store.dockLauncherApps.count) 个）", systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .medium)).foregroundColor(palette.textPrimary)
                .padding(.horizontal, 10).padding(.vertical, 5).stageCapsule(palette: palette, fill: palette.inputBg, lineWidth: 0.8)
            }.buttonStyle(.plain)
            Text("仅只读读取 ~/Library/Preferences/com.apple.dock.plist，不会改动或重启系统 Dock，退出零副作用。").font(.system(size: 10)).foregroundColor(palette.textMuted)
          }

          SettingsCard(title: "订阅额度", icon: "chart.pie.fill", palette: palette) {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text("已识别 \(summaries.count) 个服务商 · \(validAccounts) 个有额度账号").font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary)
                Text(store.quotaProviderBindings.isEmpty ? "任意 App 可在中转篮底部展开「全部订阅」并一键绑定" : "已手动绑定 \(store.quotaProviderBindings.count) 个 App（在中转篮卡片可调整）")
                  .font(.system(size: 10.5)).foregroundColor(palette.textSecondary)
              }
              Spacer()
              HStack(spacing: 6) {
                Button { Task { await store.refreshQuotaAccounts(force: true); store.showToast("已刷新本地订阅额度") } } label: {
                  Label("刷新", systemImage: "arrow.clockwise").font(.system(size: 11, weight: .medium)).foregroundColor(palette.textPrimary)
                    .padding(.horizontal, 9).padding(.vertical, 5).stageCapsule(palette: palette, fill: palette.inputBg, lineWidth: 0.8)
                }.buttonStyle(.plain)
                if AppBundleLocator.appPath(bundleId: BundleID.magpie) != nil {
                  Button("Magpie") { AppBundleLocator.openOrActivate(bundleId: BundleID.magpie) }.buttonStyle(.plain).stagePill(fg: palette.accent, bg: palette.accentSoft, size: 11, hPad: 9, vPad: 5)
                }
              }
            }
            Divider().opacity(0.4)
            SettingsToggleRow(title: "允许用本机聚合器补全已打开 App 额度", subtitle: "默认仅直读本机缓存；开启后若已打开 App 缺少直读或快照过期，仅按当前账号补全（绝不显示未打开的 App）", palette: palette, isOn: Binding(get: { store.quotaAllowAggregatorFallback }, set: { store.setQuotaAllowAggregatorFallback($0) }))
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text("开放额度目录（~/.stage/quotas.d）").font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary)
                Text(store.customQuotaDropCount > 0 ? "已自动探测 \(store.customQuotaDropCount) 个自定义本地额度条目" : "放入任意 *.json 即可为任意 AI 工具、CLI 或自定义服务自动显示额度")
                  .font(.system(size: 10.5)).foregroundColor(palette.textSecondary)
              }
              Spacer()
              Button("打开目录") { store.openCustomQuotasDirectory() }.buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium)).foregroundColor(palette.textPrimary)
                .padding(.horizontal, 9).padding(.vertical, 5).stageCapsule(palette: palette, fill: palette.inputBg, lineWidth: 0.8)
            }
          }

          // BUG-048: single authoritative shortcut registry from MissionStore.shortcutRegistry
          SettingsCard(title: "全局快捷键", icon: "command", palette: palette) {
            SettingsToggleRow(title: "启用全局快捷键（其他 App 获焦时生效）", palette: palette, isOn: Binding(get: { store.globalShortcutsEnabled }, set: { store.setGlobalShortcutsEnabled($0) }))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 6) {
              ForEach(MissionStore.shortcutRegistry) { row in
                HStack(spacing: 6) {
                  Text(row.label).font(.system(size: 11)).foregroundColor(palette.textSecondary).lineLimit(1)
                  Spacer(minLength: 2)
                  Text(row.keys).stageKeyBadge(palette: palette, radius: 4.5)
                }
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(palette.inputBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
              }
            }
            .opacity(store.globalShortcutsEnabled ? 1 : 0.48)
          }
        }.padding(.bottom, 4)
      }
    }
    .padding(16).frame(width: 500, height: 470)
    .onAppear { store.refreshSystemDockStatus() }
    .onKeyPress(.escape) { store.setSettingsOpen(false); return .handled }
  }
}
