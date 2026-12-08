import Cocoa
import SwiftUI

struct AgentRegistryModalView: View {
  @EnvironmentObject var store: MissionStore
  @State private var name = ""
  @State private var bundleId = ""
  @State private var appPath = ""
  @State private var cliCommand = ""
  @State private var modeLabel = "自定义 Agent"
  @State private var cwd = AppPaths.projectRoot

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("本机 Agent 自动发现与扩展登记")
          .font(.system(size: 15, weight: .semibold))
          .foregroundColor(palette.textPrimary)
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
                  Text(ag.name)
                    .font(.system(size: 12.5, weight: .semibold))
                  Text(ag.modeLabel)
                    .font(.system(size: 10))
                    .foregroundColor(palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accentSoft, in: Capsule())
                }
                Text("\(ag.bundleId)  ·  \(ag.cliCommand ?? ag.appPath ?? ag.source)")
                  .font(.system(size: 10.5, design: .monospaced))
                  .foregroundColor(palette.textSecondary)
                  .lineLimit(1)
              }
              Spacer()
              Circle()
                .fill(ag.running ? palette.liveGreen : palette.textMuted)
                .frame(width: 8, height: 8)
            }
            .padding(8)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12))
          }
        }
      }
      .frame(height: 220)

      Divider().overlay(palette.rimBorder)

      Text("新增自定义 Agent（支持任意桌面 App 或本地 CLI 命令）")
        .font(.system(size: 12.5, weight: .semibold))

      HStack(spacing: 8) {
        TextField("名称 (如 OpenCode)", text: $name)
        TextField("CLI 命令 (可选, 如 omp/claude/codex)", text: $cliCommand)
      }
      .textFieldStyle(.roundedBorder)

      HStack(spacing: 8) {
        TextField("Bundle ID (可选)", text: $bundleId)
        TextField("App 路径 (可选, 如 /Applications/Cursor.app)", text: $appPath)
      }
      .textFieldStyle(.roundedBorder)

      HStack(spacing: 8) {
        TextField("默认工作目录", text: $cwd)
          .textFieldStyle(.roundedBorder)
        Button("登记并立即接入") {
          guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
          store.registerCustomAgent(
            name: name,
            bundleId: bundleId,
            appPath: appPath,
            cliCommand: cliCommand,
            modeLabel: modeLabel,
            cwd: cwd
          )
          name = ""
          bundleId = ""
          appPath = ""
          cliCommand = ""
        }
        .buttonStyle(.borderedProminent)
      }
    }
    .padding(18)
    .frame(width: 640, height: 470)
  }
}

struct CommandPaletteModalView: View {
  @EnvironmentObject var store: MissionStore
  @State private var query = ""
  @State private var selectedIndex = 0
  @FocusState private var searchFocused: Bool

  private struct PaletteEntry: Identifiable {
    enum Kind {
      case command(icon: String, tint: Color, subtitle: String, shortcut: String?, run: () -> Void)
      case entity(StageEntity, pinned: Bool)
    }
    let id: String
    let section: String
    let title: String
    let keywords: String
    let kind: Kind
  }

  private func makeCommand(
    _ id: String,
    title: String,
    keywords: String,
    icon: String,
    tint: Color,
    subtitle: String,
    shortcut: String? = nil,
    run: @escaping () -> Void
  ) -> PaletteEntry {
    PaletteEntry(
      id: id,
      section: "快捷指令",
      title: title,
      keywords: keywords,
      kind: .command(icon: icon, tint: tint, subtitle: subtitle, shortcut: shortcut, run: run)
    )
  }

  private func buildEntries(palette: StagePalette, trimmed: String) -> [PaletteEntry] {
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId })
    let activePinned = activeEnt.map { store.ribbonPinnedIds.contains($0.id) } ?? false
    let syncDesc = store.syncAppsWithStageTheme ? "同步所有跟随系统的 App" : "仅 MacStage"
    var allCommands: [PaletteEntry] = []
    allCommands.append(makeCommand(
      "cmd-theme-system", title: "外观：跟随电脑",
      keywords: "theme appearance system auto follow 跟随 系统 电脑 外观 主题",
      icon: "circle.lefthalf.filled", tint: palette.accent,
      subtitle: store.themePreference == .system ? "当前已选中" : "随 macOS 自动切换"
    ) { store.setThemePreference(.system) })
    allCommands.append(makeCommand(
      "cmd-theme-light", title: "外观：白天模式",
      keywords: "theme appearance light gallery day 白天 浅色 晨光 外观 主题",
      icon: "sun.max.fill", tint: palette.accent, subtitle: syncDesc
    ) { store.setThemePreference(.gallery) })
    allCommands.append(makeCommand(
      "cmd-theme-dark", title: "外观：黑夜模式",
      keywords: "theme appearance dark dusk night 黑夜 深色 暗夜 夜间 外观 主题",
      icon: "moon.stars.fill", tint: palette.accent, subtitle: syncDesc
    ) { store.setThemePreference(.dusk) })
    allCommands.append(makeCommand(
      "cmd-theme-cycle", title: "外观：循环切换（跟随 / 白天 / 黑夜）",
      keywords: "theme toggle cycle switch 切换 外观 黑夜 白天",
      icon: "arrow.triangle.2.circlepath", tint: palette.accent,
      subtitle: "当前：\(store.themePreference.title)", shortcut: "⌃⌥D"
    ) { store.cycleThemePreference() })
    allCommands.append(makeCommand(
      "cmd-theme-sync",
      title: store.syncAppsWithStageTheme ? "关闭：所有 App 跟随 Stage 外观" : "开启：所有 App 跟随 Stage 外观",
      keywords: "sync apps theme dark mode system 同步 所有 应用 外观 跟随",
      icon: "macwindow.on.rectangle", tint: palette.accent,
      subtitle: store.syncAppsWithStageTheme ? "当前已开启" : "当前仅切换 MacStage"
    ) { store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme) })
    allCommands.append(makeCommand(
      "cmd-stage-bars-dynamic-bg",
      title: store.stageBarsDynamicBackground ? "关闭：舞台上下栏动态背景" : "开启：舞台上下栏动态背景",
      keywords: "dynamic video background stage bar animate 动态 背景 舞台 顶栏 底栏",
      icon: store.stageBarsDynamicBackground ? "sparkles.rectangle.stack.fill" : "sparkles.rectangle.stack",
      tint: palette.accent,
      subtitle: "仅顶栏与底栏流动，中间 App 区保持静态"
    ) { store.setStageBarsDynamicBackground(!store.stageBarsDynamicBackground) })
    allCommands.append(makeCommand(
      "cmd-settings", title: "打开快捷设置",
      keywords: "settings preferences config 设置 偏好 快捷键 外观",
      icon: "gearshape.fill", tint: palette.textSecondary,
      subtitle: "外观、布局、额度与快捷键", shortcut: "⌃⌥,"
    ) { store.setSettingsOpen(true) })
    allCommands.append(makeCommand(
      "cmd-mode-spatial", title: "切换到空间模式",
      keywords: "mode spatial canvas 空间 卡片 桌面",
      icon: "square.grid.2x2", tint: palette.liveGreen,
      subtitle: store.viewMode == .spatial ? "当前模式" : "自由卡片全景视图", shortcut: "⌃⌥1"
    ) { store.setViewMode(.spatial) })
    allCommands.append(makeCommand(
      "cmd-stage-1", title: "舞台：切换为 1 栏聚焦",
      keywords: "mode focus stage 1 column 舞台 聚焦 单窗 中转篮",
      icon: "rectangle.inset.filled", tint: palette.liveGreen,
      subtitle: (store.viewMode == .stage && store.ribbonMaxColumns == 1) ? "当前模式" : "单窗居中 + 可选中转篮", shortcut: "⌃⌥2"
    ) {
      store.setRibbonMaxColumns(1)
      if store.viewMode != .stage { store.setViewMode(.stage) }
    })
    allCommands.append(makeCommand(
      "cmd-stage-2", title: "舞台：切换为 2 栏并排",
      keywords: "mode ribbon stage 2 columns 舞台 连排 联排 两栏 2栏",
      icon: "rectangle.split.2x1", tint: palette.liveGreen,
      subtitle: (store.viewMode == .stage && store.ribbonMaxColumns == 2) ? "当前模式" : "每屏并排 2 个等宽窗口", shortcut: "⌃⌥3"
    ) {
      store.setRibbonMaxColumns(2)
      if store.viewMode != .stage { store.setViewMode(.stage) }
    })
    allCommands.append(makeCommand(
      "cmd-stage-3", title: "舞台：切换为 3 栏并排",
      keywords: "mode ribbon stage 3 columns 舞台 连排 联排 三栏 3栏",
      icon: "rectangle.split.3x1", tint: palette.liveGreen,
      subtitle: (store.viewMode == .stage && store.ribbonMaxColumns == 3) ? "当前模式" : "每屏并排 3 个等宽窗口", shortcut: "⌃⌥4"
    ) {
      store.setRibbonMaxColumns(3)
      if store.viewMode != .stage { store.setViewMode(.stage) }
    })
    allCommands.append(makeCommand(
      "cmd-restore-borrowed", title: "归还全部外部窗口到原始大小与位置",
      keywords: "restore undock reset return 归还 恢复 原始 窗口 尺寸",
      icon: "arrow.uturn.backward.square", tint: palette.urgentAmber,
      subtitle: "将舞台曾调整过尺寸的窗口还原"
    ) { store.restoreAllBorrowedWindowsNow() })
    allCommands.append(makeCommand(
      "cmd-ribbon-pin",
      title: activePinned ? "舞台：取消固定当前 App" : "舞台：固定当前 App 到左侧前排",
      keywords: "ribbon stage pin lock freeze 固定 钉住 常驻 前排",
      icon: activePinned ? "pin.slash" : "pin.fill", tint: palette.accent,
      subtitle: activeEnt?.name ?? "当前激活应用"
    ) {
      if let ent = activeEnt { store.togglePinRibbonEntity(ent.id) }
    })
    allCommands.append(makeCommand(
      "cmd-ribbon-left", title: "舞台：向左滚动一栏",
      keywords: "ribbon stage scroll left 舞台 连排 左 滚动",
      icon: "arrow.left.square", tint: palette.textSecondary,
      subtitle: "查看左侧窗口", shortcut: "⌃⌥←"
    ) { if store.viewMode == .stage { store.scrollRibbon(delta: -1) } })
    allCommands.append(makeCommand(
      "cmd-ribbon-right", title: "舞台：向右滚动一栏",
      keywords: "ribbon stage scroll right 舞台 连排 右 滚动",
      icon: "arrow.right.square", tint: palette.textSecondary,
      subtitle: "查看右侧窗口", shortcut: "⌃⌥→"
    ) { if store.viewMode == .stage { store.scrollRibbon(delta: 1) } })
    allCommands.append(makeCommand(
      "cmd-ribbon-front", title: "舞台：回到固定前排",
      keywords: "ribbon stage scroll front home 舞台 连排 回到 前排",
      icon: "arrow.up.to.line", tint: palette.textSecondary,
      subtitle: "偏移归零", shortcut: "⌃⌥↑"
    ) { if store.viewMode == .stage { store.scrollRibbonToFront() } })
    allCommands.append(makeCommand(
      "cmd-quota-refresh", title: "刷新全部订阅额度",
      keywords: "quota subscription refresh magpie claude gpt codex 额度 订阅 刷新",
      icon: "arrow.clockwise.circle", tint: palette.liveGreen,
      subtitle: "重读本地实时采样与 Magpie 缓存"
    ) {
      Task {
        await store.refreshQuotaAccounts(force: true)
        store.showToast("已刷新本地订阅额度")
      }
    })
    allCommands.append(makeCommand(
      "cmd-shelf-toggle",
      title: store.focusRightShelfOpen ? "收起 1 栏中转篮" : "展开 1 栏中转篮",
      keywords: "shelf drawer clipboard right 中转篮 剪贴板 抽屉 额度",
      icon: "sidebar.right", tint: palette.textSecondary,
      subtitle: "仅舞台 1 栏生效", shortcut: "⌃⌥S"
    ) {
      if store.ribbonMaxColumns != 1 { store.setRibbonMaxColumns(1) }
      if store.viewMode != .stage { store.setViewMode(.stage) }
      store.toggleFocusRightShelf()
    })
    allCommands.append(makeCommand(
      "cmd-todos",
      title: store.todosOpen ? "关闭待办抽屉" : "打开待办抽屉",
      keywords: "todo task checklist 待办 任务",
      icon: "checklist", tint: palette.textSecondary,
      subtitle: "待办 \(store.todos.filter { $0.status != "done" }.count) 项"
    ) { store.toggleTodosDrawer() })
    allCommands.append(makeCommand(
      "cmd-workbench",
      title: store.activeWorkbenchId != nil ? "关闭书签耳" : "打开书签耳",
      keywords: "bookmark workbench 书签 工作台",
      icon: "bookmark", tint: palette.textSecondary,
      subtitle: "伴随工作台抽屉"
    ) { store.toggleWorkbench() })
    allCommands.append(makeCommand(
      "cmd-agents", title: "打开 Agent 管理面板",
      keywords: "agent registry discover cpu 管理 发现",
      icon: "cpu", tint: palette.textSecondary,
      subtitle: "已发现 \(store.discoveredAgents.count) 个 Agent"
    ) { store.setAgentRegistryOpen(true) })
    allCommands.append(makeCommand(
      "cmd-spatial-style", title: "空间：切换卡片样式（会话流 / 实景画面）",
      keywords: "spatial digest live preview 空间 样式 会话 实景",
      icon: "sparkles.rectangle.stack", tint: palette.textSecondary,
      subtitle: "当前：\(store.spatialDisplayStyle.title)"
    ) { store.toggleSpatialDisplayStyle() })
    allCommands.append(makeCommand(
      "cmd-spatial-reset", title: "空间：重置并开启自动排布",
      keywords: "spatial reset layout arrange 空间 重置 排布",
      icon: "rectangle.3.group", tint: palette.textSecondary,
      subtitle: "恢复瀑布流网格"
    ) {
      store.setSpatialAutoArrange(true)
      store.resetSpatialLayout()
    })
    allCommands.append(makeCommand(
      "cmd-dock-sync", title: "程序坞：从系统程序坞同步常用 App",
      keywords: "dock launcher import sync 程序坞 同步 导入",
      icon: "dock.rectangle", tint: palette.accent,
      subtitle: "当前已导入 \(store.dockLauncherApps.count) 个（只读方案 A）"
    ) { store.importAppsFromSystemDock(showFeedback: true) })
    allCommands.append(makeCommand(
      "cmd-dock-sys-settings", title: "系统设置：开启自动隐藏程序坞",
      keywords: "dock autohide system settings 程序坞 自动隐藏 系统设置",
      icon: "gearshape.2", tint: palette.textSecondary,
      subtitle: store.systemDockAutoHidden ? "系统已开启自动隐藏" : "建议开启以释放舞台底部空间"
    ) { store.openSystemDockSettings() })

    let sortedEntities = store.entities.sorted { a, b in
      if a.isRunning != b.isRunning { return a.isRunning }
      if (a.windowCount > 0) != (b.windowCount > 0) { return a.windowCount > 0 }
      return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }
    let entityEntries: [PaletteEntry] = sortedEntities.map { ent in
      PaletteEntry(
        id: "ent-\(ent.id)",
        section: "应用与 Agent",
        title: ent.windowBadge ?? ent.name,
        keywords: "\(ent.name) \(ent.bundleId) \(ent.modeLabel) \(ent.windowTitle)",
        kind: .entity(ent, pinned: store.ribbonPinnedIds.contains(ent.id))
      )
    }

    if trimmed.isEmpty {
      let quickIds: Set<String> = [
        "cmd-theme-system", "cmd-theme-light", "cmd-theme-dark",
        "cmd-settings", "cmd-mode-spatial", "cmd-stage-1",
        "cmd-stage-2", "cmd-stage-3", "cmd-quota-refresh"
      ]
      let quick = allCommands.filter { quickIds.contains($0.id) }
      return quick + entityEntries
    }

    let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
    let matches: (PaletteEntry) -> Bool = { entry in
      let hay = (entry.title + " " + entry.keywords).lowercased()
      return tokens.allSatisfy { hay.contains($0) }
    }
    return allCommands.filter(matches) + entityEntries.filter(matches)
  }

  private func execute(_ entry: PaletteEntry) {
    switch entry.kind {
    case .command(_, _, _, _, let run):
      store.commandPaletteOpen = false
      run()
    case .entity(let ent, _):
      store.commandPaletteOpen = false
      switch store.viewMode {
      case .spatial:
        if ent.windowCount > 0 && ent.pid > 0 {
          store.openSpatialPeek(ent.id)
        } else {
          store.selectEntity(ent.id)
        }
      case .stage:
        store.focusRibbonEntity(ent.id)
      }
    }
  }

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let entries = buildEntries(palette: palette, trimmed: trimmed)
    let clampedIndex = entries.isEmpty ? 0 : min(max(0, selectedIndex), entries.count - 1)

    VStack(spacing: 10) {
      HStack(spacing: 9) {
        Image(systemName: "magnifyingglass")
          .font(.system(size: 13.5, weight: .medium))
          .foregroundColor(palette.accent)
        TextField("搜索指令、外观、模式或切换应用 / Agent…", text: $query)
          .textFieldStyle(.plain)
          .font(.system(size: 14))
          .foregroundColor(palette.textPrimary)
          .focused($searchFocused)
          .onSubmit {
            if !entries.isEmpty { execute(entries[clampedIndex]) }
          }
        if !query.isEmpty {
          Button {
            query = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .font(.system(size: 12))
              .foregroundColor(palette.textMuted)
          }
          .buttonStyle(.plain)
        }
        Button("Esc") { store.commandPaletteOpen = false }
          .buttonStyle(.plain)
          .font(.system(size: 10.5, weight: .medium, design: .monospaced))
          .foregroundColor(palette.textSecondary)
          .padding(.horizontal, 6)
          .padding(.vertical, 2.5)
          .background(palette.cardElevatedBg, in: RoundedRectangle(cornerRadius: 5))
          .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(palette.rimBorder, lineWidth: 0.8))
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12))
      .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.rimBorder, lineWidth: 0.8))

      ScrollViewReader { proxy in
        ScrollView {
          if entries.isEmpty {
            VStack(spacing: 6) {
              Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 22))
                .foregroundColor(palette.textMuted)
              Text("未找到匹配的指令或应用")
                .font(.system(size: 12.5))
                .foregroundColor(palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 90)
          } else {
            LazyVStack(alignment: .leading, spacing: 4) {
              ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                if idx == 0 || entries[idx - 1].section != entry.section {
                  Text(entry.section)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(palette.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.top, idx == 0 ? 2 : 8)
                    .padding(.bottom, 2)
                }
                let isSelected = (idx == clampedIndex)
                Button {
                  execute(entry)
                } label: {
                  paletteRow(entry: entry, isSelected: isSelected, palette: palette)
                }
                .buttonStyle(.plain)
                .id(entry.id)
                .onHover { hovering in
                  if hovering { selectedIndex = idx }
                }
              }
            }
            .padding(.bottom, 4)
          }
        }
        .onChange(of: selectedIndex) { _, newVal in
          guard !entries.isEmpty else { return }
          let safe = min(max(0, newVal), entries.count - 1)
          withAnimation(.easeOut(duration: 0.1)) {
            proxy.scrollTo(entries[safe].id, anchor: .center)
          }
        }
      }
      .frame(maxHeight: .infinity)

      HStack(spacing: 12) {
        Label("↑↓ 选择", systemImage: "arrow.up.arrow.down")
        Label("↵ 执行", systemImage: "return")
        Spacer()
        Text("全局呼出 ⌃⌥K · 快捷设置 ⌃⌥,")
          .font(.system(size: 10.5, design: .monospaced))
      }
      .font(.system(size: 10.5))
      .foregroundColor(palette.textMuted)
      .padding(.horizontal, 4)
    }
    .padding(14)
    .frame(width: 560, height: 440)
    .onAppear {
      selectedIndex = 0
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
        searchFocused = true
      }
    }
    .onChange(of: query) { _, _ in
      selectedIndex = 0
    }
    .onKeyPress(.upArrow) {
      guard !entries.isEmpty else { return .ignored }
      selectedIndex = (clampedIndex - 1 + entries.count) % entries.count
      return .handled
    }
    .onKeyPress(.downArrow) {
      guard !entries.isEmpty else { return .ignored }
      selectedIndex = (clampedIndex + 1) % entries.count
      return .handled
    }
    .onKeyPress(.escape) {
      store.commandPaletteOpen = false
      return .handled
    }
  }

  @ViewBuilder
  private func paletteRow(entry: PaletteEntry, isSelected: Bool, palette: StagePalette) -> some View {
    HStack(spacing: 10) {
      switch entry.kind {
      case .command(let icon, let tint, let subtitle, let shortcut, _):
        ZStack {
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(isSelected ? palette.accent.opacity(0.22) : tint.opacity(0.14))
            .frame(width: 26, height: 26)
          Image(systemName: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(isSelected ? palette.accent : tint)
        }
        VStack(alignment: .leading, spacing: 1) {
          Text(entry.title)
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(palette.textPrimary)
            .lineLimit(1)
          Text(subtitle)
            .font(.system(size: 10.5))
            .foregroundColor(palette.textSecondary)
            .lineLimit(1)
        }
        Spacer()
        if let shortcut {
          Text(shortcut)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundColor(palette.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(palette.cardElevatedBg, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(palette.rimBorder, lineWidth: 0.7))
        }

      case .entity(let item, let pinned):
        RealAppIconView(appPath: item.appPath, bundleId: item.bundleId, fallbackName: item.name, size: 24, cornerRadius: 6)
        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 5) {
            Text(entry.title)
              .font(.system(size: 13, weight: .medium))
              .foregroundColor(palette.textPrimary)
              .lineLimit(1)
            if pinned {
              Image(systemName: "pin.fill")
                .font(.system(size: 9))
                .foregroundColor(palette.accent)
            }
          }
          if !item.windowTitle.isEmpty && item.windowTitle != item.name {
            Text(item.windowTitle)
              .font(.system(size: 10.5))
              .foregroundColor(palette.textMuted)
              .lineLimit(1)
          }
        }
        Spacer()
        HStack(spacing: 5) {
          Circle()
            .fill(item.isRunning ? palette.liveGreen : palette.textMuted.opacity(0.45))
            .frame(width: 6, height: 6)
          Text(item.modeLabel)
            .font(.system(size: 10.5))
            .foregroundColor(palette.textSecondary)
        }
      }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 7)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(isSelected ? palette.accentSoft : palette.inputBg.opacity(0.55))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(isSelected ? palette.accent.opacity(0.55) : Color.clear, lineWidth: 1)
    )
  }
}

struct QuickSettingsModalView: View {
  @EnvironmentObject var store: MissionStore

  private let shortcutCheatSheet: [(key: String, label: String)] = [
    ("⌃⌥K", "全局命令面板"),
    ("⌃⌥,", "全局快捷设置"),
    ("⌃⌥1", "切换到空间模式"),
    ("⌃⌥2", "切换到聚焦模式"),
    ("⌃⌥3", "切换到连排模式"),
    ("⌃⌥D", "循环切换外观"),
    ("⌃⌥S", "聚焦中转篮开关"),
    ("⌃⌥←/→", "连排左右滚动"),
    ("⌃⌥↑", "连排回到前排"),
    ("⌘K / ⌘,", "前台命令 / 设置"),
  ]

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let summaries = QuotaMatcher.allProviderSummaries(in: store.quotaAccounts)
    let validAccounts = store.quotaAccounts.filter(\.hasQuotaData).count
    let bindingCount = store.quotaProviderBindings.count

    VStack(spacing: 12) {
      HStack {
        HStack(spacing: 8) {
          Image(systemName: "slider.horizontal.3")
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(palette.accent)
          VStack(alignment: .leading, spacing: 1) {
            Text("快捷设置")
              .font(.system(size: 15, weight: .semibold))
              .foregroundColor(palette.textPrimary)
            Text("外观同步 · 舞台布局 · 订阅额度 · 全局快捷键")
              .font(.system(size: 10.5))
              .foregroundColor(palette.textSecondary)
          }
        }
        Spacer()
        Button("完成") { store.setSettingsOpen(false) }
          .buttonStyle(.plain)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundColor(palette.isDark ? Color.black : Color.white)
          .padding(.horizontal, 11)
          .padding(.vertical, 5)
          .background(palette.accent, in: Capsule())
      }

      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          // 1. 外观与所有 App 跟随
          settingsCard(title: "外观与 App 跟随", icon: "circle.lefthalf.filled", palette: palette) {
            HStack(spacing: 7) {
              ForEach(ThemePreference.allCases, id: \.self) { pref in
                let selected = store.themePreference == pref
                Button {
                  store.setThemePreference(pref, userInitiated: true)
                } label: {
                  VStack(spacing: 4) {
                    Image(systemName: pref.icon)
                      .font(.system(size: 14, weight: .semibold))
                    Text(pref.title)
                      .font(.system(size: 12, weight: selected ? .semibold : .medium))
                  }
                  .foregroundColor(selected ? (palette.isDark ? Color.black : Color.white) : palette.textPrimary)
                  .frame(maxWidth: .infinity)
                  .padding(.vertical, 9)
                  .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                      .fill(selected ? palette.accent : palette.inputBg)
                  )
                  .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                      .strokeBorder(selected ? Color.clear : palette.rimBorder, lineWidth: 0.8)
                  )
                }
                .buttonStyle(.plain)
              }
            }

            Toggle(isOn: Binding(
              get: { store.syncAppsWithStageTheme },
              set: { store.setSyncAppsWithStageTheme($0) }
            )) {
              VStack(alignment: .leading, spacing: 1) {
                Text("所有 App 跟随 Stage 外观")
                  .font(.system(size: 12.5, weight: .medium))
                  .foregroundColor(palette.textPrimary)
                Text("切换白天/黑夜时同步 macOS 系统深浅色，所有跟随系统的 App 一起切换")
                  .font(.system(size: 10.5))
                  .foregroundColor(palette.textSecondary)
              }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle(isOn: Binding(
              get: { store.restoreSystemThemeOnExit },
              set: { store.setRestoreSystemThemeOnExit($0) }
            )) {
              Text("退出 MacStage 时恢复系统原外观")
                .font(.system(size: 12))
                .foregroundColor(palette.textPrimary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!store.syncAppsWithStageTheme)
            .opacity(store.syncAppsWithStageTheme ? 1 : 0.5)

            Toggle(isOn: Binding(
              get: { store.stageBarsDynamicBackground },
              set: { store.setStageBarsDynamicBackground($0) }
            )) {
              VStack(alignment: .leading, spacing: 1) {
                Text("舞台上下栏动态背景")
                  .font(.system(size: 12.5, weight: .medium))
                  .foregroundColor(palette.textPrimary)
                Text("仅在舞台顶部与底部控制栏播放与空间一致的动态背景，中间 App 区域保持静态")
                  .font(.system(size: 10.5))
                  .foregroundColor(palette.textSecondary)
              }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if let err = store.lastAppearanceSyncError {
              HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                  .font(.system(size: 12))
                  .foregroundColor(palette.urgentAmber)
                Text(err)
                  .font(.system(size: 10.5))
                  .foregroundColor(palette.textPrimary)
                  .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("去授权") { store.openAutomationSettings() }
                  .buttonStyle(.plain)
                  .font(.system(size: 10.5, weight: .semibold))
                  .foregroundColor(palette.accent)
                  .padding(.horizontal, 8)
                  .padding(.vertical, 4)
                  .background(palette.accentSoft, in: Capsule())
              }
              .padding(8)
              .background(palette.urgentAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            Text("注：在自身设置里手动锁定浅色/深色的 App，需先改为“跟随系统”才会同步。")
              .font(.system(size: 10))
              .foregroundColor(palette.textMuted)
          }

          // 2. 舞台布局
          settingsCard(title: "舞台布局", icon: "rectangle.split.3x1", palette: palette) {
            HStack {
              Text("舞台默认栏数")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(palette.textPrimary)
              Spacer()
              HStack(spacing: 4) {
                ForEach([1, 2, 3], id: \.self) { cols in
                  let active = store.ribbonMaxColumns == cols
                  Button("\(cols) 栏") { store.setRibbonMaxColumns(cols) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                    .foregroundColor(active ? (palette.isDark ? Color.black : Color.white) : palette.textSecondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(active ? palette.accent : palette.inputBg))
                }
              }
            }

            HStack {
              Text("空间卡片样式")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(palette.textPrimary)
              Spacer()
              HStack(spacing: 4) {
                ForEach(SpatialCardDisplayStyle.allCases, id: \.self) { st in
                  let active = store.spatialDisplayStyle == st
                  Button(st.title) {
                    if store.spatialDisplayStyle != st { store.toggleSpatialDisplayStyle() }
                  }
                  .buttonStyle(.plain)
                  .font(.system(size: 11, weight: active ? .semibold : .medium))
                  .foregroundColor(active ? (palette.isDark ? Color.black : Color.white) : palette.textSecondary)
                  .padding(.horizontal, 10)
                  .padding(.vertical, 4.5)
                  .background(Capsule().fill(active ? palette.accent : palette.inputBg))
                }
              }
            }

            Toggle(isOn: Binding(
              get: { store.spatialAutoArrange },
              set: { store.setSpatialAutoArrange($0) }
            )) {
              Text("空间卡片自动瀑布流排布")
                .font(.system(size: 12))
                .foregroundColor(palette.textPrimary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
          }

          // 2.5 程序坞接管（方案 A）
          settingsCard(title: "程序坞接管（方案 A）", icon: "dock.rectangle", palette: palette) {
            Toggle(isOn: Binding(
              get: { store.dockLauncherEnabled },
              set: { store.setDockLauncherEnabled($0) }
            )) {
              Text("底栏显示程序坞启动区")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(palette.textPrimary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            HStack(spacing: 8) {
              Circle()
                .fill(store.systemDockAutoHidden ? palette.liveGreen : palette.urgentAmber)
                .frame(width: 6.5, height: 6.5)
              Text(store.systemDockAutoHidden ? "系统程序坞已自动隐藏" : "系统程序坞当前常驻（建议开启自动隐藏）")
                .font(.system(size: 11))
                .foregroundColor(palette.textSecondary)
                .lineLimit(1)
              Spacer(minLength: 4)
              Button("去系统设置开启自动隐藏") {
                store.openSystemDockSettings()
              }
              .buttonStyle(.plain)
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundColor(palette.accent)
              .padding(.horizontal, 8)
              .padding(.vertical, 4)
              .background(palette.accentSoft, in: Capsule())

              Button {
                store.refreshSystemDockStatus()
              } label: {
                Image(systemName: "arrow.clockwise")
                  .font(.system(size: 10.5, weight: .semibold))
                  .foregroundColor(palette.textSecondary)
                  .padding(5)
                  .background(palette.inputBg, in: Circle())
              }
              .buttonStyle(.plain)
              .help("刷新系统程序坞自动隐藏状态")
            }

            HStack {
              Text("底栏常驻未打开 App 图标")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(palette.textPrimary)
              Spacer()
              HStack(spacing: 4) {
                ForEach([(0, "仅弹出"), (4, "4 个"), (6, "6 个"), (8, "8 个")], id: \.0) { opt in
                  let active = store.dockLauncherInlineCount == opt.0
                  Button(opt.1) { store.setDockLauncherInlineCount(opt.0) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                    .foregroundColor(active ? (palette.isDark ? Color.black : Color.white) : palette.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(active ? palette.accent : palette.inputBg))
                }
              }
            }
            .disabled(!store.dockLauncherEnabled)
            .opacity(store.dockLauncherEnabled ? 1 : 0.5)

            HStack {
              Button {
                store.importAppsFromSystemDock(showFeedback: true)
              } label: {
                Label("从系统程序坞重新导入（当前 \(store.dockLauncherApps.count) 个）", systemImage: "arrow.triangle.2.circlepath")
                  .font(.system(size: 11, weight: .medium))
                  .foregroundColor(palette.textPrimary)
                  .padding(.horizontal, 10)
                  .padding(.vertical, 5)
                  .background(palette.inputBg, in: Capsule())
                  .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 0.8))
              }
              .buttonStyle(.plain)
              Spacer()
            }

            Text("仅只读读取 ~/Library/Preferences/com.apple.dock.plist，不会改动或重启系统 Dock，退出零副作用。")
              .font(.system(size: 10))
              .foregroundColor(palette.textMuted)
          }

          // 3. 订阅额度
          settingsCard(title: "订阅额度", icon: "chart.pie.fill", palette: palette) {
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text("已识别 \(summaries.count) 个服务商 · \(validAccounts) 个有额度账号")
                  .font(.system(size: 12, weight: .medium))
                  .foregroundColor(palette.textPrimary)
                Text(bindingCount > 0 ? "已手动绑定 \(bindingCount) 个 App（在中转篮卡片可调整）" : "任意 App 可在中转篮底部展开「全部订阅」并一键绑定")
                  .font(.system(size: 10.5))
                  .foregroundColor(palette.textSecondary)
              }
              Spacer()
              HStack(spacing: 6) {
                Button {
                  Task {
                    await store.refreshQuotaAccounts(force: true)
                    store.showToast("已刷新本地订阅额度")
                  }
                } label: {
                  Label("刷新", systemImage: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(palette.textPrimary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(palette.inputBg, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 0.8))
                }
                .buttonStyle(.plain)

                if let magpieURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BundleID.magpie) {
                  Button("Magpie") {
                    NSWorkspace.shared.openApplication(at: magpieURL, configuration: NSWorkspace.OpenConfiguration())
                  }
                  .buttonStyle(.plain)
                  .font(.system(size: 11, weight: .medium))
                  .foregroundColor(palette.accent)
                  .padding(.horizontal, 9)
                  .padding(.vertical, 5)
                  .background(palette.accentSoft, in: Capsule())
                }
              }
            }

            Divider().opacity(0.4)

            Toggle(isOn: Binding(
              get: { store.quotaAllowAggregatorFallback },
              set: { store.setQuotaAllowAggregatorFallback($0) }
            )) {
              VStack(alignment: .leading, spacing: 2) {
                Text("允许用本机聚合器补全已打开 App 额度")
                  .font(.system(size: 12, weight: .medium))
                  .foregroundColor(palette.textPrimary)
                Text("默认仅直读本机缓存；开启后若已打开 App 缺少直读或快照过期，仅按当前账号补全（绝不显示未打开的 App）")
                  .font(.system(size: 10.5))
                  .foregroundColor(palette.textSecondary)
              }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text("开放额度目录（~/.config/macstage/quotas.d）")
                  .font(.system(size: 11.5, weight: .medium))
                  .foregroundColor(palette.textPrimary)
                Text(
                  store.customQuotaDropCount > 0
                    ? "已自动探测 \(store.customQuotaDropCount) 个自定义本地额度条目"
                    : "放入任意 *.json 即可为 WorkBuddy / Cursor 等自动显示额度"
                )
                .font(.system(size: 10.5))
                .foregroundColor(palette.textSecondary)
              }
              Spacer()
              Button("打开目录") {
                store.openCustomQuotasDirectory()
              }
              .buttonStyle(.plain)
              .font(.system(size: 11, weight: .medium))
              .foregroundColor(palette.textPrimary)
              .padding(.horizontal, 9)
              .padding(.vertical, 5)
              .background(palette.inputBg, in: Capsule())
              .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 0.8))
            }
          }

          // 4. 全局快捷键
          settingsCard(title: "全局快捷键", icon: "command", palette: palette) {
            Toggle(isOn: Binding(
              get: { store.globalShortcutsEnabled },
              set: { store.setGlobalShortcutsEnabled($0) }
            )) {
              Text("启用全局快捷键（其他 App 获焦时生效）")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(palette.textPrimary)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 6) {
              ForEach(shortcutCheatSheet, id: \.key) { row in
                HStack(spacing: 6) {
                  Text(row.label)
                    .font(.system(size: 11))
                    .foregroundColor(palette.textSecondary)
                    .lineLimit(1)
                  Spacer(minLength: 2)
                  Text(row.key)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(palette.textPrimary)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(palette.cardElevatedBg, in: RoundedRectangle(cornerRadius: 4.5))
                    .overlay(RoundedRectangle(cornerRadius: 4.5).strokeBorder(palette.rimBorder, lineWidth: 0.7))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(palette.inputBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
              }
            }
            .opacity(store.globalShortcutsEnabled ? 1 : 0.48)
          }
        }
        .padding(.bottom, 4)
      }
    }
    .padding(16)
    .frame(width: 500, height: 470)
    .onAppear {
      store.refreshSystemDockStatus()
    }
    .onKeyPress(.escape) {
      store.setSettingsOpen(false)
      return .handled
    }
  }

  @ViewBuilder
  private func settingsCard<Content: View>(
    title: String,
    icon: String,
    palette: StagePalette,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 5) {
        Image(systemName: icon)
          .font(.system(size: 11, weight: .semibold))
          .foregroundColor(palette.accent)
        Text(title)
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundColor(palette.textSecondary)
      }
      content()
    }
    .padding(11)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.rimBorder, lineWidth: 0.8))
  }
}
