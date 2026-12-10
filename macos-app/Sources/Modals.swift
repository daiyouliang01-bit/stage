import Cocoa
import SwiftUI

struct AgentRegistryModalView: View {
  @EnvironmentObject var store: MissionStore
  @State private var name = ""; @State private var bundleId = ""; @State private var appPath = ""; @State private var cliCommand = ""; @State private var modeLabel = "自定义 Agent"; @State private var cwd = AppPaths.projectRoot
  var body: some View {
    let p = StagePalette(theme: store.theme)
    let hasName = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let hasTarget = !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !appPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !cliCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let canRegister = hasName && hasTarget
    ModalShell(title: "本机 Agent 自动发现与扩展登记", icon: "cpu", palette: p, width: 640, height: 470) { Button("关闭") { store.dismissModalIfActive(.agentRegistry) } } content: {
      ScrollView {
        if store.discoveredAgents.isEmpty {
          Text("暂未自动发现本机 Agent，可在下方手动登记桌面 App 或本地 CLI 命令。").font(.system(size: 11.5)).foregroundColor(p.textMuted).frame(maxWidth: .infinity).padding(.vertical, 60)
        } else {
          LazyVStack(spacing: 8) { ForEach(store.discoveredAgents) { ag in
            HStack(spacing: 10) {
              RealAppIconView(appPath: ag.appPath, bundleId: ag.bundleId, fallbackName: ag.name, size: 28, cornerRadius: 7)
              VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) { Text(ag.name).font(.system(size: 12.5, weight: .semibold)).foregroundColor(p.textPrimary); Text(ag.modeLabel).stagePill(fg: p.accent, bg: p.accentSoft, size: 10, hPad: 6, vPad: 2) }
                Text("\(ag.bundleId) · \(ag.cliCommand ?? ag.appPath ?? ag.source)").font(.system(size: 10.5, design: .monospaced)).foregroundColor(p.textSecondary).lineLimit(1)
              }; Spacer(); Circle().fill(ag.running ? p.liveGreen : p.textMuted).frame(width: 8, height: 8)
            }.padding(8).background(p.inputBg, in: RoundedRectangle(cornerRadius: 12))
          } }
        }
      }.frame(height: 220)
      Divider().overlay(p.rimBorder); Text("新增自定义 Agent（支持任意桌面 App 或本地 CLI 命令）").font(.system(size: 12.5, weight: .semibold)).foregroundColor(p.textPrimary)
      HStack(spacing: 8) { TextField("名称 (如 OpenCode)", text: $name); TextField("CLI 命令 (可选, 如 omp/claude/codex)", text: $cliCommand) }.textFieldStyle(.roundedBorder)
      HStack(spacing: 8) { TextField("Bundle ID (可选)", text: $bundleId); TextField("App 路径 (可选, 如 /Applications/Cursor.app)", text: $appPath) }.textFieldStyle(.roundedBorder)
      HStack(spacing: 8) {
        TextField("默认工作目录", text: $cwd).textFieldStyle(.roundedBorder)
        Button("登记并立即接入") {
          guard canRegister else { return }
          store.registerCustomAgent(name: name, bundleId: bundleId, appPath: appPath, cliCommand: cliCommand, modeLabel: modeLabel, cwd: cwd)
          (name, bundleId, appPath, cliCommand) = ("", "", "", "")
        }.buttonStyle(.borderedProminent).disabled(!canRegister)
      }
    }.onKeyPress(.escape) { store.dismissModalIfActive(.agentRegistry); return .handled }
  }
}

struct CommandPaletteModalView: View {
  @EnvironmentObject var store: MissionStore
  @State private var query = ""; @State private var selectedIndex = 0; @State private var keyScrollTrigger = 0; @FocusState private var searchFocused: Bool
  private struct Entry: Identifiable { enum Kind { case command(icon: String, tint: Color, sub: String, key: String?, deferRun: Bool, run: () -> Void); case entity(StageEntity, pinned: Bool) }; let id, section, title, keywords: String; let kind: Kind }
  private static let quickIds: Set<String> = ["cmd-theme-system", "cmd-theme-light", "cmd-theme-dark", "cmd-settings", "cmd-notifications", "cmd-mode-spatial", "cmd-stage-1", "cmd-stage-2", "cmd-stage-3", "cmd-quota-refresh"]
  private static let deferredModalCommandIds: Set<String> = ["cmd-settings", "cmd-agents", "cmd-notifications", "cmd-downloads"]
  private func cmd(_ id: String, _ t: String, _ kw: String, _ icon: String, _ tint: Color, _ sub: String, _ key: String? = nil, _ run: @escaping () -> Void) -> Entry {
    Entry(id: id, section: "快捷指令", title: t, keywords: kw, kind: .command(icon: icon, tint: tint, sub: sub, key: key, deferRun: Self.deferredModalCommandIds.contains(id), run: run))
  }
  private func buildEntries(p: StagePalette, trimmed: String) -> [Entry] {
    let activeEnt = store.entities.first(where: { $0.id == store.activeEntityId }), pinned = activeEnt.map { store.ribbonPinnedIds.contains($0.id) } ?? false, syncDesc = store.syncAppsWithStageTheme ? "同步跟随系统外观的 App" : "仅 MacStage"
    let specs: [(String, String, String, String, Color, String, String?, () -> Void)] = [
      ("cmd-theme-system", "外观：跟随电脑", "theme system auto 跟随 系统 外观", "circle.lefthalf.filled", p.accent, store.themePreference == .system ? "当前已选中" : "随 macOS 自动切换", nil, { store.setThemePreference(.system) }),
      ("cmd-theme-light", "外观：白天模式", "theme light gallery 白天 浅色 晨光", "sun.max.fill", p.accent, syncDesc, nil, { store.setThemePreference(.gallery) }),
      ("cmd-theme-dark", "外观：黑夜模式", "theme dark dusk 黑夜 深色 暗夜", "moon.stars.fill", p.accent, syncDesc, nil, { store.setThemePreference(.dusk) }),
      ("cmd-theme-cycle", "外观：循环切换", "theme cycle 切换 外观", "arrow.triangle.2.circlepath", p.accent, "当前：\(store.themePreference.title)", "⌃⌥D", { store.cycleThemePreference() }),
      ("cmd-theme-sync", store.syncAppsWithStageTheme ? "关闭 App 跟随外观" : "开启 App 跟随外观", "sync apps theme 同步 外观", "macwindow.on.rectangle", p.accent, store.syncAppsWithStageTheme ? "当前已开启" : "仅切换 MacStage", nil, { store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme) }),
      ("cmd-stage-bars-dynamic-bg", store.stageBarsDynamicBackground ? "关闭上下栏动态背景" : "开启上下栏动态背景", "dynamic background 动态 背景", "sparkles.rectangle.stack", p.accent, "仅顶栏与底栏流动", nil, { store.setStageBarsDynamicBackground(!store.stageBarsDynamicBackground) }),
      ("cmd-settings", "打开快捷设置", "settings config 设置 偏好", "gearshape.fill", p.textSecondary, "外观、布局、通知与快捷键", "⌃⌥,", { store.setSettingsOpen(true) }),
      ("cmd-notifications", "打开通知中心", "notifications inbox 通知 通知中心", "bell.badge.fill", p.accent, "未读 \(store.unreadNotificationCount) 条", nil, { store.setNotificationsPopoverOpen(true) }),
      ("cmd-notif-dnd", store.notificationDndEnabled ? "关闭通知勿扰" : "开启通知勿扰", "notifications dnd mute 勿扰 通知", store.notificationDndEnabled ? "bell" : "bell.slash", p.urgentAmber, store.notificationDndEnabled ? "当前已静默入队" : "静默接收不弹横幅", nil, { store.setNotificationDndEnabled(!store.notificationDndEnabled) }),
      ("cmd-mode-spatial", "切换到空间模式", "mode spatial 空间 卡片", "square.grid.2x2", p.liveGreen, store.viewMode == .spatial ? "当前模式" : "自由卡片全景视图", "⌃⌥1", { store.selectUnifiedMode(.spatial) }),
      ("cmd-stage-1", "舞台：1 栏聚焦", "mode focus stage 1 舞台 聚焦", "rectangle.inset.filled", p.liveGreen, "单窗居中 + 中转篮", "⌃⌥2", { store.selectUnifiedMode(.stage(1)) }),
      ("cmd-stage-2", "舞台：2 栏并排", "mode ribbon stage 2 舞台 两栏", "rectangle.split.2x1", p.liveGreen, "每屏并排 2 个等宽窗口", "⌃⌥3", { store.selectUnifiedMode(.stage(2)) }),
      ("cmd-stage-3", "舞台：3 栏并排", "mode ribbon stage 3 舞台 三栏", "rectangle.split.3x1", p.liveGreen, "每屏并排 3 个等宽窗口", "⌃⌥4", { store.selectUnifiedMode(.stage(3)) }),
      ("cmd-finder", "打开访达", "finder folder 访达 文件", "folder", p.accent, "激活系统访达", nil, { store.openFinderFolder(nil) }),
      ("cmd-downloads", "查看最近下载", "downloads recent 下载", "arrow.down.circle", p.accent, "展开顶栏下载弹窗", nil, { store.setDownloadsPopoverOpen(true) }),
      ("cmd-stage-next-screen", "舞台：切换下一块屏幕", "screen display 副屏 多屏", "display.2", p.accent, store.availableDisplays.count >= 2 ? "循环移动舞台屏幕" : "仅 1 块显示器", nil, { store.cycleStageDisplay() }),
      ("cmd-stage-screen-auto", "舞台屏幕：跟随空间主窗", "screen auto 跟随 主窗", "macwindow.on.rectangle", p.liveGreen, store.stageDisplayPreferenceKey.isEmpty ? "当前已开启" : "取消固定屏幕", nil, { store.setStageDisplayPreference(nil) }),
      ("cmd-restore-borrowed", "归还全部外部窗口", "restore undock 归还 恢复", "arrow.uturn.backward.square", p.urgentAmber, "还原舞台调整过的窗口", nil, { store.restoreAllBorrowedWindowsNow() }),
      ("cmd-ribbon-pin", pinned ? "取消固定当前 App" : "固定当前 App 到左侧", "ribbon pin 固定 钉住", pinned ? "pin.slash" : "pin.fill", p.accent, activeEnt?.name ?? "当前激活应用", nil, { if let e = activeEnt { store.togglePinRibbonEntity(e.id) } else { store.showToast("当前没有可固定的活动窗口") } }),
      ("cmd-ribbon-left", "舞台：向左滚动", "ribbon left 左", "arrow.left.square", p.textSecondary, "查看左侧窗口", "⌃⌥←", { if store.viewMode == .stage { store.scrollRibbon(delta: -1) } }),
      ("cmd-ribbon-right", "舞台：向右滚动", "ribbon right 右", "arrow.right.square", p.textSecondary, "查看右侧窗口", "⌃⌥→", { if store.viewMode == .stage { store.scrollRibbon(delta: 1) } }),
      ("cmd-ribbon-front", "舞台：回到前排", "ribbon front 前排", "arrow.up.to.line", p.textSecondary, "偏移归零", "⌃⌥↑", { if store.viewMode == .stage { store.scrollRibbonToFront() } }),
      ("cmd-quota-refresh", "刷新全部订阅额度", "quota refresh 额度 刷新", "arrow.clockwise.circle", p.liveGreen, "重读本机采样与 quotas.d", nil, { Task { await store.refreshQuotaAccounts(force: true); store.showToast("已刷新本地订阅额度") } }),
      ("cmd-toggle-quota-strip", store.showQuotaStrip ? "隐藏顶部额度条" : "显示顶部额度条", "quota strip 额度", "chart.pie", p.accent, store.showQuotaStrip ? "当前已显示" : "当前已隐藏", nil, { store.setShowQuotaStrip(!store.showQuotaStrip) }),
      ("cmd-toggle-marquee", store.showActivityMarquee ? "隐藏顶部活动跑马灯" : "显示顶部活动跑马灯", "marquee ticker 跑马灯", "waveform.path.ecg", p.accent, store.showActivityMarquee ? "当前已显示" : "当前已隐藏", nil, { store.setShowActivityMarquee(!store.showActivityMarquee) }),
      ("cmd-shelf-toggle", store.focusRightShelfOpen ? "收起 1 栏中转篮" : "展开 1 栏中转篮", "shelf drawer 中转篮", "sidebar.right", p.textSecondary, "仅舞台 1 栏生效", "⌃⌥S", { store.selectUnifiedMode(.stage(1)); store.toggleFocusRightShelf() }),
      ("cmd-todos", store.todosOpen ? "关闭待办抽屉" : "打开待办抽屉", "todo task 待办", "checklist", p.textSecondary, "待办 \(store.pendingTodoCount) 项", nil, { store.toggleTodosDrawer() }),
      ("cmd-workbench", store.activeWorkbenchId != nil ? "关闭书签耳" : "打开书签耳", "bookmark workbench 书签", "bookmark", p.textSecondary, "伴随工作台抽屉", nil, { store.toggleWorkbench() }),
      ("cmd-agents", "打开 Agent 管理面板", "agent registry cpu 管理", "cpu", p.textSecondary, "已发现 \(store.discoveredAgents.count) 个", nil, { store.setAgentRegistryOpen(true) }),
      ("cmd-spatial-style", "空间：切换卡片样式", "spatial style 空间 样式", "sparkles.rectangle.stack", p.textSecondary, "当前：\(store.spatialDisplayStyle.title)", nil, { store.toggleSpatialDisplayStyle() }),
      ("cmd-spatial-reset", "空间：重置自动排布", "spatial reset 重置 排布", "rectangle.3.group", p.textSecondary, "恢复瀑布流网格", nil, { store.setSpatialAutoArrange(true); store.resetSpatialLayout() }),
      ("cmd-dock-sync", "程序坞：同步系统常用 App", "dock sync 程序坞 同步", "dock.rectangle", p.accent, "当前 \(store.dockLauncherApps.count) 个", nil, { store.importAppsFromSystemDock(showFeedback: true) }),
    ]
    var cmds = specs.map { cmd($0.0, $0.1, $0.2, $0.3, $0.4, $0.5, $0.6, $0.7) }
    if store.availableDisplays.count > 1 { for d in store.availableDisplays { cmds.append(cmd("cmd-stage-screen-\(d.id)", "舞台：移至 \(d.name)", "screen display \(d.rawName)", d.isPrimary ? "laptopcomputer" : "display", p.accent, "\(d.widthPt)×\(d.heightPt)") { store.setStageDisplayPreference(d) }) } }
    let entities = store.entities.sorted { ($0.isRunning != $1.isRunning) ? $0.isRunning : ((($0.windowCount > 0) != ($1.windowCount > 0)) ? ($0.windowCount > 0) : ($0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending)) }
      .map { Entry(id: "ent-\($0.id)", section: "应用与 Agent", title: $0.windowBadge ?? $0.name, keywords: "\($0.name) \($0.bundleId) \($0.modeLabel) \($0.windowTitle)", kind: .entity($0, pinned: store.ribbonPinnedIds.contains($0.id))) }
    if trimmed.isEmpty { return cmds.filter { Self.quickIds.contains($0.id) } + entities }
    let toks = trimmed.split(whereSeparator: \.isWhitespace).map(String.init), ok: (Entry) -> Bool = { let h = ($0.title + " " + $0.keywords).lowercased(); return toks.allSatisfy(h.contains) }
    return cmds.filter(ok) + entities.filter(ok)
  }
  private func execute(_ e: Entry) {
    store.dismissModalIfActive(.commandPalette)
    switch e.kind {
    case .command(_, _, _, _, let deferRun, let run):
      if deferRun { DispatchQueue.main.async { run() } } else { run() }
    case .entity(let ent, _):
      if store.viewMode == .stage { store.focusRibbonEntity(ent.id) } else if ent.windowCount > 0 && ent.pid > 0 { store.openSpatialPeek(ent.id) } else { store.selectEntity(ent.id) }
    }
  }
  var body: some View {
    let p = StagePalette(theme: store.theme), entries = buildEntries(p: p, trimmed: query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()), clamped = entries.isEmpty ? 0 : min(max(0, selectedIndex), entries.count - 1)
    VStack(spacing: 10) {
      HStack(spacing: 9) {
        Image(systemName: "magnifyingglass").font(.system(size: 13.5, weight: .medium)).foregroundColor(p.accent)
        TextField("搜索指令、外观、模式或切换应用 / Agent…", text: $query).textFieldStyle(.plain).font(.system(size: 14)).foregroundColor(p.textPrimary).focused($searchFocused).onSubmit { if !entries.isEmpty { execute(entries[clamped]) } }
        if !query.isEmpty { StageIconBtn(icon: "xmark.circle.fill", help: "清空", palette: p, size: 18, fg: p.textMuted, fill: .clear) { query = "" } }
        Button("Esc") { store.dismissModalIfActive(.commandPalette) }.buttonStyle(.plain).stageKeyBadge(palette: p)
      }.padding(.horizontal, 12).padding(.vertical, 10).stageSurface(palette: p, radius: 12, fill: p.inputBg, lineWidth: 0.75)
      ScrollViewReader { proxy in
        ScrollView {
          if entries.isEmpty { VStack(spacing: 6) { Image(systemName: "sparkle.magnifyingglass").font(.system(size: 22)).foregroundColor(p.textMuted); Text("未找到匹配的指令或应用").font(.system(size: 12.5)).foregroundColor(p.textSecondary) }.frame(maxWidth: .infinity).padding(.top, 90) }
          else { LazyVStack(alignment: .leading, spacing: 4) { ForEach(Array(entries.enumerated()), id: \.element.id) { idx, e in
            if idx == 0 || entries[idx - 1].section != e.section { Text(e.section).font(.system(size: 10.5, weight: .semibold)).foregroundColor(p.textMuted).padding(.horizontal, 8).padding(.top, idx == 0 ? 2 : 8) }
            Button { execute(e) } label: { row(e, sel: idx == clamped, p: p) }.buttonStyle(.plain).id(e.id).onHover { if $0 { selectedIndex = idx } }
          } } }
        }.onChange(of: keyScrollTrigger) { _, _ in
          if !entries.isEmpty {
            let safeIdx = min(max(0, selectedIndex), entries.count - 1)
            withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(entries[safeIdx].id, anchor: .center) }
          }
        }
      }.frame(maxHeight: .infinity)
      HStack(spacing: 12) { Label("↑↓ 选择", systemImage: "arrow.up.arrow.down"); Label("↵ 执行", systemImage: "return"); Spacer(); Text("全局呼出 ⌃⌥K · 快捷设置 ⌃⌥,").font(.system(size: 10.5, design: .monospaced)) }.font(.system(size: 10.5)).foregroundColor(p.textMuted).padding(.horizontal, 4)
    }.padding(14).frame(width: 560, height: 440).stageGlass(palette: p, radius: 22, elevated: true)
      .onAppear { selectedIndex = 0 }
      .task { try? await Task.sleep(nanoseconds: 40_000_000); if !Task.isCancelled { searchFocused = true } }
      .onChange(of: query) { _, _ in selectedIndex = 0 }
      .onKeyPress(.upArrow) { guard !entries.isEmpty else { return .ignored }; selectedIndex = (clamped - 1 + entries.count) % entries.count; keyScrollTrigger &+= 1; return .handled }
      .onKeyPress(.downArrow) { guard !entries.isEmpty else { return .ignored }; selectedIndex = (clamped + 1) % entries.count; keyScrollTrigger &+= 1; return .handled }
      .onKeyPress(.escape) { store.dismissModalIfActive(.commandPalette); return .handled }
  }
  private func row(_ e: Entry, sel: Bool, p: StagePalette) -> some View {
    HStack(spacing: 10) {
      switch e.kind {
      case .command(let icon, let tint, let sub, let key, _, _):
        ZStack { RoundedRectangle(cornerRadius: 7, style: .continuous).fill(sel ? p.accent.opacity(0.22) : tint.opacity(0.14)).frame(width: 26, height: 26); Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundColor(sel ? p.accent : tint) }
        VStack(alignment: .leading, spacing: 1) { Text(e.title).font(.system(size: 13, weight: .medium)).foregroundColor(p.textPrimary).lineLimit(1); Text(sub).font(.system(size: 10.5)).foregroundColor(p.textSecondary).lineLimit(1) }
        Spacer(); if let key { Text(key).stageKeyBadge(palette: p) }
      case .entity(let item, let pinned):
        RealAppIconView(appPath: item.appPath, bundleId: item.bundleId, fallbackName: item.name, size: 24, cornerRadius: 6)
        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 5) { Text(e.title).font(.system(size: 13, weight: .medium)).foregroundColor(p.textPrimary).lineLimit(1); if pinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundColor(p.accent) } }
          if !item.windowTitle.isEmpty && item.windowTitle != item.name { Text(item.windowTitle).font(.system(size: 10.5)).foregroundColor(p.textMuted).lineLimit(1) }
        }
        Spacer(); HStack(spacing: 5) { Circle().fill(item.isRunning ? p.liveGreen : p.textMuted.opacity(0.45)).frame(width: 6, height: 6); Text(item.modeLabel).font(.system(size: 10.5)).foregroundColor(p.textSecondary) }
      }
    }.padding(.horizontal, 9).padding(.vertical, 7).stageSurface(palette: p, radius: 9, fill: sel ? p.accentSoft : p.inputBg.opacity(0.55), border: sel ? p.accent.opacity(0.55) : .clear)
  }
}

struct QuickSettingsModalView: View {
  @EnvironmentObject var store: MissionStore
  @State private var hasMagpie = AppBundleLocator.cachedIsInstalled(bundleId: BundleID.magpie)
  @State private var refreshTask: Task<Void, Never>? = nil
  private func tog(_ t: String, _ sub: String? = nil, _ p: StagePalette, _ kp: KeyPath<MissionStore, Bool>, _ set: @escaping @MainActor @Sendable (Bool) -> Void) -> some View { SettingsToggleRow(title: t, subtitle: sub, palette: p, isOn: store.binding(kp, set: set)) }
  var body: some View {
    let p = StagePalette(theme: store.theme), summaries = QuotaMatcher.allProviderSummaries(in: store.quotaAccounts), validCount = store.quotaAccounts.filter(\.hasQuotaData).count
    ModalShell(title: "快捷设置", subtitle: "外观同步 · 舞台布局 · 通知接管 · 订阅额度 · 全局快捷键", icon: "slider.horizontal.3", palette: p, width: 500, height: 470) {
      StagePillButton(title: "完成", active: true, palette: p) { store.dismissModalIfActive(.settings) }
    } content: {
      ScrollView { VStack(alignment: .leading, spacing: 11) {
        SettingsCard(title: "外观与 App 跟随", icon: "circle.lefthalf.filled", palette: p) {
          HStack(spacing: 7) { ForEach(ThemePreference.allCases, id: \.self) { pref in
            let sel = store.themePreference == pref
            Button { store.setThemePreference(pref, userInitiated: true) } label: { VStack(spacing: 4) { Image(systemName: pref.icon).font(.system(size: 14, weight: .semibold)); Text(pref.title).font(.system(size: 12, weight: sel ? .semibold : .medium)) }.foregroundColor(sel ? p.onAccent : p.textPrimary).frame(maxWidth: .infinity).padding(.vertical, 9).stageSurface(palette: p, radius: 10, fill: sel ? p.accent : p.inputBg, border: sel ? .clear : p.rimBorder, lineWidth: 0.75) }.buttonStyle(.plain)
          } }
          tog("所有 App 跟随 Stage 外观", "切换深浅色时同步 macOS 系统外观", p, \.syncAppsWithStageTheme) { store.setSyncAppsWithStageTheme($0) }
          tog("退出 MacStage 时恢复系统原外观", nil, p, \.restoreSystemThemeOnExit) { store.setRestoreSystemThemeOnExit($0) }.disabled(!store.syncAppsWithStageTheme).opacity(store.syncAppsWithStageTheme ? 1 : 0.5)
          tog("舞台上下栏动态背景", "仅在顶栏与底栏流动，中间窗口保持静态", p, \.stageBarsDynamicBackground) { store.setStageBarsDynamicBackground($0) }
          if let err = store.lastAppearanceSyncError { HStack(spacing: 8) { Image(systemName: "exclamationmark.triangle.fill").foregroundColor(p.urgentAmber); Text(err).font(.system(size: 10.5)).foregroundColor(p.textPrimary); Spacer(); StagePillButton(title: "去授权", active: false, palette: p) { store.openAutomationSettings() } }.padding(8).background(p.urgentAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8)) }
        }
        SettingsCard(title: "舞台布局", icon: "rectangle.split.3x1", palette: p) {
          SettingsSegmentedRow(title: "舞台默认栏数", options: [(1, "1 栏"), (2, "2 栏"), (3, "3 栏")], selection: store.ribbonMaxColumns, palette: p) { store.setRibbonMaxColumns($0) }
          SettingRow(title: "舞台显示屏幕", palette: p) { StageDisplayPickerMenu(store: store) { m in HStack(spacing: 6) { Image(systemName: "display.2").font(.system(size: 11)).foregroundColor(p.accent); Text(store.stageDisplayPreferenceKey.isEmpty ? "跟随空间主窗" : (m?.name ?? "指定屏幕（未连接）")).font(.system(size: 11.5, weight: .medium)).foregroundColor(p.textPrimary).lineLimit(1); Image(systemName: "chevron.up.chevron.down").font(.system(size: 9.5, weight: .semibold)).foregroundColor(p.textSecondary) }.padding(.horizontal, 10).padding(.vertical, 5).background(p.inputBg, in: Capsule()) } }
          tog("显示顶部额度条", nil, p, \.showQuotaStrip) { store.setShowQuotaStrip($0) }; tog("显示顶部活动跑马灯", nil, p, \.showActivityMarquee) { store.setShowActivityMarquee($0) }
          SettingsSegmentedRow(title: "空间卡片样式", options: SpatialCardDisplayStyle.allCases.map { ($0, $0.title) }, selection: store.spatialDisplayStyle, palette: p) { if store.spatialDisplayStyle != $0 { store.toggleSpatialDisplayStyle() } }
          tog("空间卡片自动瀑布流排布", nil, p, \.spatialAutoArrange) { store.setSpatialAutoArrange($0) }
        }
        SettingsCard(title: "系统通知接管", icon: "bell.badge.fill", palette: p) {
          tog("接管系统通知", "纯内存收件箱（≤64 条），绝不落盘正文", p, \.notificationTakeoverEnabled) { store.setNotificationTakeoverEnabled($0) }
          tog("接管后自动收起原横幅", "仅收起横幅，保留常驻系统提醒", p, \.notificationAutoDismissNativeBanner) { store.setNotificationAutoDismissNativeBanner($0) }.disabled(!store.notificationTakeoverEnabled).opacity(store.notificationTakeoverEnabled ? 1 : 0.5)
          tog("通知勿扰（静默入队）", "不弹接管横幅，仅写入顶栏通知中心", p, \.notificationDndEnabled) { store.setNotificationDndEnabled($0) }
          tog("新通知并入顶部活动跑马灯", nil, p, \.notificationMergeToMarquee) { store.setNotificationMergeToMarquee($0) }
          if !store.isAccessibilityAuthorized { HStack(spacing: 8) { Image(systemName: "lock.shield").foregroundColor(p.urgentAmber); Text("需授权「辅助功能」以接管系统通知").font(.system(size: 10.5)).foregroundColor(p.textPrimary); Spacer(); StagePillButton(title: "去授权", active: false, palette: p) { store.requestAccessibilityAuth() } }.padding(7).background(p.urgentAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8)) }
        }
        SettingsCard(title: "程序坞接管（方案 A）", icon: "dock.rectangle", palette: p) {
          tog("底栏显示程序坞启动区", nil, p, \.dockLauncherEnabled) { store.setDockLauncherEnabled($0) }
          HStack(spacing: 8) { Circle().fill(store.systemDockAutoHidden ? p.liveGreen : p.urgentAmber).frame(width: 6.5, height: 6.5); Text(store.systemDockAutoHidden ? "系统程序坞已自动隐藏" : "建议开启系统自动隐藏程序坞").font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(1); Spacer(minLength: 4); StagePillButton(title: "去系统设置", active: false, palette: p) { store.openSystemDockSettings() }; StageIconBtn(icon: "arrow.clockwise", help: "刷新程序坞状态", palette: p, size: 22) { store.refreshSystemDockStatus() } }
          SettingsSegmentedRow(title: "底栏常驻未打开 App", options: [(0, "仅弹出"), (2, "2 个"), (4, "4 个"), (6, "6 个")], selection: store.dockLauncherInlineCount, palette: p) { store.setDockLauncherInlineCount($0) }.disabled(!store.dockLauncherEnabled).opacity(store.dockLauncherEnabled ? 1 : 0.5)
          StagePillButton(title: "重新导入系统程序坞（\(store.dockLauncherApps.count) 个）", icon: "arrow.triangle.2.circlepath", active: false, palette: p) { store.importAppsFromSystemDock(showFeedback: true) }
        }
        SettingsCard(title: "订阅额度", icon: "chart.pie.fill", palette: p) {
          SettingRow(title: "已识别 \(summaries.count) 个服务商 · \(validCount) 个账号", subtitle: "开放目录 ~/.stage/quotas.d（\(store.customQuotaDropCount) 个自定义）", palette: p) {
            HStack(spacing: 6) {
              StagePillButton(title: "刷新", icon: "arrow.clockwise", active: false, palette: p) {
                refreshTask?.cancel()
                refreshTask = Task { await store.refreshQuotaAccounts(force: true); if !Task.isCancelled { store.showToast("已刷新本地订阅额度") } }
              }
              StagePillButton(title: "quotas.d", icon: "folder", active: false, palette: p) { store.openCustomQuotasDirectory() }
              if hasMagpie { StagePillButton(title: "Magpie", active: false, palette: p) { AppBundleLocator.openOrActivate(bundleId: BundleID.magpie) } }
            }
          }
          tog("允许本机聚合器补全已打开 App 额度", nil, p, \.quotaAllowAggregatorFallback) { store.setQuotaAllowAggregatorFallback($0) }
        }
        SettingsCard(title: "全局快捷键", icon: "command", palette: p) {
          tog("启用全局快捷键（其他 App 获焦时生效）", nil, p, \.globalShortcutsEnabled) { store.setGlobalShortcutsEnabled($0) }
          LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 6) { ForEach(MissionStore.shortcutRegistry) { row in HStack(spacing: 6) { Text(row.label).font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(1); Spacer(minLength: 2); Text(row.keys).stageKeyBadge(palette: p, radius: 4.5) }.padding(.horizontal, 7).padding(.vertical, 4).background(p.inputBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 7)) } }.opacity(store.globalShortcutsEnabled ? 1 : 0.48)
        }
      }.padding(.bottom, 4) }
    }.onAppear { store.refreshSystemDockStatus() }
      .task { hasMagpie = await AppBundleLocator.prewarmInstalledAsync(bundleId: BundleID.magpie) }
      .onDisappear { refreshTask?.cancel(); refreshTask = nil }
      .onKeyPress(.escape) { store.dismissModalIfActive(.settings); return .handled }
  }
}
