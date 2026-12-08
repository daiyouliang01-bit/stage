import Cocoa
import Combine
import Foundation
import ScreenCaptureKit
import SwiftUI

@MainActor
final class MissionStore: ObservableObject {
  let projectRoot = AppPaths.projectRoot

  @Published var viewMode: ViewMode = .spatial
  @Published var theme: ThemeTone = .dusk
  /// 用户外观偏好（跟随电脑 / 白天 / 黑夜）；未显式保存过时从旧 theme 迁移且启动不改动 macOS 深浅色
  @Published var themePreference: ThemePreference = .dusk
  var hasExplicitThemePreference: Bool = false
  /// 切换 Stage 白天/黑夜时同步 macOS 系统外观，让所有支持跟随系统的 App 一起切换
  @Published var syncAppsWithStageTheme: Bool = true
  /// 退出 MacStage 时恢复启动前的 macOS 原外观
  @Published var restoreSystemThemeOnExit: Bool = true
  /// 舞台模式仅在顶部与底部控制栏播放动态背景视频（中间 App 区保持静态，节省 WindowServer 合成开销）
  @Published var stageBarsDynamicBackground: Bool = false
  /// 全局快捷键开关（外部 App 获焦时仍可使用 ⌃⌥K / ⌃⌥, / ⌃⌥1~3 / ⌃⌥D / ⌃⌥S / ⌃⌥←→↑）
  @Published var globalShortcutsEnabled: Bool = true
  @Published var lastAppearanceSyncError: String? = nil

  @Published var entities: [StageEntity] = []
  @Published var activeEntityId: String = EntityID.antigravity
  @Published var ribbonIds: [String] = EntityID.defaultRibbon
  @Published var spatialRects: [String: SpatialRect] = [:]
  @Published var spatialZOrder: [String] = []

  @Published var messages: [StoredMessage] = []
  @Published var todos: [TodoTask] = []
  @Published var downloads: [DownloadFile] = []
  @Published var installedApps: [InstalledApp] = []
  @Published var discoveredAgents: [DiscoveredAgent] = []
  /// 「发往…」面板上次选中的目标，下次打开时默认选中。
  @Published var lastSendTargetId: String = ""
  @Published var runningApps: [RunningApp] = []
  @Published var runningAgentIds: Set<String> = []
  @Published var gateway: GatewayStatus = GatewayStatus(
    port: 7890,
    online: false,
    latencyMs: 0,
    engineLabel: "FlClash · 本机代理"
  )
  @Published var widgetsTelemetry: WidgetsTelemetry = .empty

  @Published var shortcuts: [DockShortcutItem] = []
  @Published var workbenches: [CompanionWorkbench] = []
  @Published var companionHostId: String = EntityID.antigravity
  @Published var activeWorkbenchId: String? = nil

  @Published var todosOpen: Bool = false {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  @Published var cropEditorEntityId: String? = nil {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  @Published var customCropROIs: [String: CropROI] = [:]
  @Published var sendKeyStyles: [String: SendKeyStyle] = [:]
  @Published var windowAliases: [String: String] = [:]
  @Published var focusRightShelfOpen: Bool = true {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  /// 舞台栏数（1、2 或 3）；统一由 setRibbonMaxColumns 驱动布局同步，避免 didSet 重复派发平铺批次。
  @Published var ribbonMaxColumns: Int = 2
  /// 舞台实际生效栏数（受屏幕宽度与窗口最小宽度限制自动降栏后为 1...ribbonMaxColumns）
  @Published var ribbonEffectiveColumns: Int = 2
  /// 连排滚动/点击时的锚点实体（自动降栏或恢复栏数时优先保留该窗口在屏）
  var ribbonAnchorEntityId: String? = nil
  /// 连排自定义固定在前排的实体 ID（按用户设定顺序排列，持久化到 ribbon_pinned_ids）
  @Published var ribbonPinnedIds: [String] = []
  /// 连排未固定窗口的稳定基础顺序（不随 WindowServer Z 序/激活时间跳动）
  var ribbonBaseOrderIds: [String] = []
  /// 连排全量窗口条的当前滚动偏移（0-based，自动夹紧到 0...max(0, total - cap)）
  @Published var ribbonOffset: Int = 0
  /// 当前屏幕实际并排出来的实体 ID（视图投影，与用户意图/滚动偏移分离；屏幕过窄放不下时可能少于 cap）
  @Published var ribbonDisplayedIds: [String] = []
  @Published var finderSelectedPaths: [String] = []
  /// 程序坞接管（方案 A：底栏只读挂载系统 Dock 常用 App，绝不修改或重启系统 Dock）
  @Published var dockLauncherEnabled: Bool = true
  @Published var dockLauncherInlineCount: Int = 4
  @Published var dockLauncherApps: [SystemDockAppItem] = []
  @Published var systemDockAutoHidden: Bool = false
  @Published var agentRegistryOpen: Bool = false {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  @Published var commandPaletteOpen: Bool = false {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  @Published var settingsOpen: Bool = false {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  @Published var dockCustomizeOpen: Bool = false {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  @Published var spatialDisplayStyle: SpatialCardDisplayStyle = .nativeDigest
  /// 合并本机 App 直读缓存与 Magpie quotas.json 解析出的全部账号额度（供中转篮底部的 App 信息卡使用）
  @Published var quotaAccounts: [QuotaAccountInfo] = []
  /// 严格仅含本机 App 直读的实时订阅额度（绝不含 Magpie，用于顶栏实时额度条）
  @Published var directQuotaAccounts: [QuotaAccountInfo] = []
  /// 本机直读最近一轮 AI 输出速度（按服务商 key："antigravity" / "claude" / "codex"）
  @Published var tokenSpeedByProvider: [String: TokenSpeedSample] = [:]
  /// 顶栏实时额度条排布模式：2×2 双排 或 单排
  @Published var quotaBarLayoutMode: QuotaBarLayoutMode = .twoByTwo
  /// 是否允许在缺少本机直读（或直读过期）时，用本机聚合器（如 Magpie）按当前已打开 App 自动补全额度（默认关）
  @Published var quotaAllowAggregatorFallback: Bool = false
  /// 通过 `~/.config/macstage/quotas.d/*.json` 自动探测到的自定义本地额度条目数
  @Published var customQuotaDropCount: Int = 0
  /// 用户手动绑定的「App baseId → 订阅服务商 key」（持久化到 quota_provider_bindings）
  @Published var quotaProviderBindings: [String: String] = [:]
  var quotaFileMtimes: [String: Date] = [:]
  var quotaRefreshInFlight: Bool = false
  var quotaRefreshPending: Bool = false
  var cachedRunningQuotaChips: (fingerprint: String, items: [LiveAppQuotaChipItem])? = nil
  /// 空间卡片自动排布（按窗口宽度瀑布流）；手动拖动/缩放后变为 false
  @Published var spatialAutoArrange: Bool = true
  /// 点了黄色按钮、只剩标题条的卡片
  @Published var spatialCollapsedIds: Set<String> = []
  /// 空间视图内容区宽度（由视图上报，仅用于自动排布计算，不触发刷新）
  var spatialContainerWidth: Double = 1400
  @Published var hoveredStageEntityId: String? = nil
  @Published var spatialLiveOverrideIds: Set<String> = []
  @Published var spatialDigestOverrideIds: Set<String> = []
  @Published var lastManualFocusSelectAt: Date = .distantPast
  @Published var toastMessage: String? = nil {
    didSet { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  }
  @Published var clockText: String = ""
  @Published var latestTickerText: String = "MacStage 原生单进程引擎就绪"
  /// 顶栏滚动通知（见 MissionStore+AgentFeed）
  @Published var agentTickerItems: [AgentFeedItem] = []
  var agentFeed = AgentActivityFeed()
  @Published var isAccessibilityAuthorized: Bool = DirectInputInjector.isAccessibilityTrusted(prompt: false)

  let captureService = LiveWindowCaptureService()
  let digestService = WindowDigestService()
  let transcriptService = SessionTranscriptService()
  let appCardService = AppCardService()
  let shelfService = ClipboardShelfService()
  let tilingEngine = WindowTilingEngine()
  lazy var perimeterStage = PerimeterStageController(store: self)

  let storage = StorageService()
  lazy var systemService = SystemService(agentsConfigPath: storage.agentsConfigPath)
  let agentRunner = AgentRunner()
  let telemetryService = TelemetryService()

  private var pollTask: Task<Void, Never>?
  /// 仅开发构建使用，见 DebugHarness.swift
  var ipcWatcherTask: Task<Void, Never>?
  var spatialPersistTask: Task<Void, Never>?
  private var toastClearTask: Task<Void, Never>?
  private var lastTapInfo: (entityId: String, timestamp: Date)? = nil
  private var lastActiveAtById: [String: Double] = [:]
  var frozenFocusOrderIds: [String] = []
  /// 聚焦左栏「常用分」（跨启动保留，见 FocusRailOrder）
  var focusUsage: [String: FocusUsageStat] = MissionStore.loadFocusUsage()
  var lastFocusOrderRefreshAt: Date = .distantPast
  private var telemetryTickCounter: Int = 0
  /// 监控循环当前的休眠任务；收到 App 启动/退出等通知时取消它即可立即跑下一轮。
  private var monitorSleepTask: Task<Void, Never>?
  private var monitorWakeWorkspaceObservers: [NSObjectProtocol] = []
  private var monitorWakeDefaultObservers: [NSObjectProtocol] = []
  /// 空间模式「单击放大」中的卡片（真实窗口已借到屏幕中央）
  @Published var spatialPeekEntityId: String? = nil
  var spatialPeekActivateObserver: NSObjectProtocol?
  var configuredGatewayPort: Int = 7890
  private var captureObserver: AnyCancellable?
  private var digestObserver: AnyCancellable?
  private var transcriptObserver: AnyCancellable?
  private var appCardObserver: AnyCancellable?
  private var terminateObserver: NSObjectProtocol?
  var ribbonGlobalKeyMonitor: Any?
  var ribbonLocalKeyMonitor: Any?
  var pendingDeminiaturizeMode: ViewMode? = nil
  private var deminiaturizeObserver: NSObjectProtocol? = nil
  var systemThemeObserver: NSObjectProtocol?
  var suppressSystemThemeObserverUntil: Date = .distantPast
  var originalSystemDarkMode: Bool? = nil
  var didOverrideSystemAppearance: Bool = false
  var appearanceSyncGeneration: Int = 0
  private var hasStarted = false
  private var hasShutDown = false

  init() {
    seedInitialWorkbenches()
    seedDefaultShortcuts()
    clockText = nowHHMM()
    captureObserver = captureService.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
    digestObserver = digestService.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
    transcriptObserver = transcriptService.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
    appCardObserver = appCardService.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
  }

  func start() {
    guard !hasStarted else { return }
    hasStarted = true
    hasShutDown = false
    clockText = nowHHMM()
    captureService.start()
    digestService.start()
    transcriptService.start()
    appCardService.isScanningAllowed = (viewMode == .spatial)
    appCardService.start()
    shelfService.start()
    loadInitialNativeState()
    appCardService.isScanningAllowed = (viewMode == .spatial)
    #if MACSTAGE_DEBUG_HARNESS
    startDebugCommandWatcher()
    #endif
    startNativeMonitorLoop()
    installRibbonShortcutMonitors()
    installSystemAppearanceObserver()
    applyInitialAppearanceOnLaunch()
    if terminateObserver == nil {
      terminateObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.shutdown()
        }
      }
    }
    if viewMode == .stage {
      DispatchQueue.main.asyncAfter(deadline: .now() + StageTiming.restorePerimeterOnLaunchSeconds) { [weak self] in
        self?.perimeterStage.syncStageLayout(forceRetile: true)
      }
    }
  }

  func shutdown() {
    guard !hasShutDown else { return }
    hasShutDown = true
    pollTask?.cancel()
    pollTask = nil
    monitorSleepTask?.cancel()
    monitorSleepTask = nil
    ipcWatcherTask?.cancel()
    ipcWatcherTask = nil
    spatialPersistTask?.cancel()
    spatialPersistTask = nil
    toastClearTask?.cancel()
    toastClearTask = nil
    for obs in monitorWakeWorkspaceObservers {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
    }
    monitorWakeWorkspaceObservers.removeAll()
    for obs in monitorWakeDefaultObservers {
      NotificationCenter.default.removeObserver(obs)
    }
    monitorWakeDefaultObservers.removeAll()
    if let obs = terminateObserver {
      NotificationCenter.default.removeObserver(obs)
      terminateObserver = nil
    }
    if let obs = deminiaturizeObserver {
      NotificationCenter.default.removeObserver(obs)
      deminiaturizeObserver = nil
    }
    if let obs = spatialPeekActivateObserver {
      NotificationCenter.default.removeObserver(obs)
      spatialPeekActivateObserver = nil
    }
    removeRibbonShortcutMonitors()
    removeSystemAppearanceObserver()
    restoreSystemAppearanceOnExitIfNeeded()
    perimeterStage.shutdown(waitTimeoutSeconds: 1.2)
    captureService.stop()
    digestService.stop()
    transcriptService.stop()
    appCardService.stop()
    shelfService.stop()
    storage.close()
  }

  func installDeminiaturizeObserverIfNeeded(for window: NSWindow) {
    if let obs = deminiaturizeObserver {
      NotificationCenter.default.removeObserver(obs)
      deminiaturizeObserver = nil
    }
    deminiaturizeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didDeminiaturizeNotification,
      object: window,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, let saved = self.pendingDeminiaturizeMode else { return }
        self.pendingDeminiaturizeMode = nil
        self.setViewMode(saved)
      }
    }
  }

  func showToast(_ text: String) {
    toastMessage = text
    toastClearTask?.cancel()
    toastClearTask = Task {
      try? await Task.sleep(nanoseconds: StageTiming.toastNanos)
      if !Task.isCancelled {
        toastMessage = nil
      }
    }
  }

  private func loadInitialNativeState() {
    messages = storage.loadMessages()
    todos = storage.loadTodos()
    let settings = storage.loadAllSettings()
    applyPersistedSettings(settings)

    let apps = systemService.listRunningApps()
    runningApps = apps
    discoveredAgents = systemService.discoverAllAgents(runningApps: apps)
    installedApps = systemService.listInstalledApps()
    downloads = systemService.listDownloads()
    runningAgentIds = agentRunner.runningEntityIds

    recomputeEntities()

    // One-time v8 migration: Balanced two-row Bento Spatial cards + unified native cards
    if case .bool(true) = settings["spatial_v8_bento_two_rows"] {
      // already migrated
    } else {
      spatialDisplayStyle = .nativeDigest
      storage.saveSetting(key: "spatial_display_style", value: spatialDisplayStyle.rawValue)
      customCropROIs.removeAll()
      spatialRects.removeAll()
      storage.saveSetting(key: "crop_rois", value: customCropROIs)
      resetSpatialLayout(silent: true)
      storage.saveSetting(key: "spatial_v8_bento_two_rows", value: true)
    }

    // 冷启动阶段不阻塞主线程做 TCP 探测，交由后台单次 refreshTelemetry(forcePing:forceQuota:) 完成初始化
    Task { [weak self] in
      guard let self else { return }
      let localTel = await Task.detached(priority: .utility) { [telSvc = self.telemetryService] in
        telSvc.collectAllLocalOnly()
      }.value
      self.applyTelemetry(localTel)
      await self.refreshTelemetry(forcePing: true, forceQuota: true)
    }
  }

  /// App 启动/退出时立刻刷新；切换前台 App 或 MacStage 回到前台只在闲置降频时唤醒（前台本来就 1.5s 一轮）。
  private func installMonitorWakeObservers() {
    guard monitorWakeWorkspaceObservers.isEmpty && monitorWakeDefaultObservers.isEmpty else { return }
    let ws = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
      monitorWakeWorkspaceObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.monitorSleepTask?.cancel() }
      })
    }
    monitorWakeWorkspaceObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        if StageActivity.isIdle { self?.monitorSleepTask?.cancel() }
      }
    })
    monitorWakeDefaultObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      // 错开 0.5s，避免和 OCR 预热、窗口画面重同步挤在同一帧
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        MainActor.assumeIsolated {
          if StageActivity.isIdle { self?.monitorSleepTask?.cancel() }
        }
      }
    })
  }

  private func startNativeMonitorLoop() {
    pollTask?.cancel()
    installMonitorWakeObservers()
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { break }

        StageActivity.isIdle = !NSApp.isActive && !self.perimeterStage.isActive
        let idle = StageActivity.isIdle

        let nowClock = self.nowHHMM()
        if self.clockText != nowClock {
          self.clockText = nowClock
        }

        let trustedAX = DirectInputInjector.isAccessibilityTrusted(prompt: false)
        if self.isAccessibilityAuthorized != trustedAX {
          self.isAccessibilityAuthorized = trustedAX
        }

        self.tilingEngine.hasBlockingModalOrSheet = (
          self.cropEditorEntityId != nil ||
          self.agentRegistryOpen ||
          self.commandPaletteOpen ||
          self.settingsOpen ||
          self.dockCustomizeOpen
        )

        let sysSvc = self.systemService
        let snapshot = await Task.detached(priority: .utility) {
          let apps = sysSvc.listRunningApps()
          let agents = sysSvc.discoverAllAgents(runningApps: apps)
          let dls = sysSvc.listDownloads()
          return (apps, agents, dls)
        }.value

        if self.runningApps != snapshot.0 {
          self.runningApps = snapshot.0
        }
        if self.discoveredAgents != snapshot.1 {
          self.discoveredAgents = snapshot.1
        }
        if self.downloads != snapshot.2 {
          self.downloads = snapshot.2
        }
        let nextRunningIds = self.agentRunner.runningEntityIds
        if self.runningAgentIds != nextRunningIds {
          self.runningAgentIds = nextRunningIds
        }
        self.recomputeEntities()

        // 聚焦左栏：按活动状态和常用分定期重排（用户刚点过左栏时不动，避免图标在鼠标下换位）
        self.refreshFocusRailOrderIfStale()
        self.refreshAgentTicker()
        // 舞台上的 App 新开的窗口（如微信看图）不能被背景窗压住
        if self.perimeterStage.isActive {
          self.perimeterStage.keepFrontTiledAppAboveBackdrop()
        }

        self.telemetryTickCounter &+= 1
        // 前台每 2 轮（约 3s）刷新小组件；闲置时每 4 轮（约 18s）
        if self.telemetryTickCounter % (idle ? 4 : 2) == 1 {
          await self.refreshTelemetry(forcePing: false)
        }

        let sleepNanos = StageActivity.sleepNanos(StageTiming.monitorLoopNanos)
        let sleeper = Task<Void, Never> {
          _ = try? await Task.sleep(nanoseconds: sleepNanos)
        }
        self.monitorSleepTask = sleeper
        await sleeper.value
      }
    }
  }

  private func applyPersistedSettings(_ settings: [String: AnyCodableValue]) {
    if case .string(let t) = settings["theme"], let parsed = ThemeTone(rawValue: t) {
      theme = parsed
    }
    if case .string(let tp) = settings["theme_preference"], let parsedPref = ThemePreference(rawValue: tp) {
      themePreference = parsedPref
      hasExplicitThemePreference = true
      switch parsedPref {
      case .system: theme = isSystemCurrentlyDark() ? .dusk : .gallery
      case .gallery: theme = .gallery
      case .dusk: theme = .dusk
      }
    } else {
      themePreference = (theme == .dusk) ? .dusk : .gallery
      hasExplicitThemePreference = false
    }
    if case .bool(let syncApps) = settings["sync_apps_theme"] {
      syncAppsWithStageTheme = syncApps
    }
    if case .bool(let restoreExit) = settings["restore_system_theme_on_exit"] {
      restoreSystemThemeOnExit = restoreExit
    }
    if case .bool(let dynBars) = settings["stage_bars_dynamic_bg"] {
      stageBarsDynamicBackground = dynBars
    }
    if case .bool(let gs) = settings["global_shortcuts_enabled"] {
      globalShortcutsEnabled = gs
    }
    if let rawBindings = settings["quota_provider_bindings"],
       let decoded = decodeValue([String: String].self, from: rawBindings) {
      quotaProviderBindings = decoded
    }
    if case .string(let qlm) = settings["quota_bar_layout_mode"],
       let parsedQlm = QuotaBarLayoutMode(rawValue: qlm) {
      quotaBarLayoutMode = parsedQlm
    }
    if case .bool(let allowAgg) = settings["quota_allow_aggregator_fallback"] {
      quotaAllowAggregatorFallback = allowAgg
    }
    var legacyPreferredColumns: Int? = nil
    if case .string(let v) = settings["view_mode"],
       let resolved = ViewMode.fromPersisted(v) {
      viewMode = resolved.mode
      legacyPreferredColumns = resolved.preferredColumns
    }
    if case .string(let sStyle) = settings["spatial_display_style"],
       let parsedStyle = SpatialCardDisplayStyle(rawValue: sStyle) {
      spatialDisplayStyle = parsedStyle
    }
    if case .string(let auto) = settings["spatial_auto_arrange"] {
      spatialAutoArrange = (auto != "off")
    }
    if case .string(let host) = settings["companion_host_id"], !host.isEmpty {
      companionHostId = host
    }
    if case .number(let gp) = settings["gateway_port"], gp > 0 {
      configuredGatewayPort = Int(gp)
    }
    if let rawBase = settings["ribbon_base_order_ids"],
       let decoded = decodeValue([String].self, from: rawBase), !decoded.isEmpty {
      ribbonBaseOrderIds = decoded
    }
    if let rawRibbon = settings["ribbon_ids"],
       let decoded = decodeValue([String].self, from: rawRibbon), !decoded.isEmpty {
      ribbonIds = decoded
    }
    if let rawPinned = settings["ribbon_pinned_ids"],
       let decoded = decodeValue([String].self, from: rawPinned) {
      ribbonPinnedIds = decoded
    }
    if case .bool(let dockOn) = settings["dock_launcher_enabled"] {
      dockLauncherEnabled = dockOn
    }
    if case .number(let inlineCount) = settings["dock_launcher_inline_count"] {
      dockLauncherInlineCount = max(0, min(10, Int(inlineCount)))
    }
    if let rawDockApps = settings["dock_launcher_apps"],
       let decoded = decodeValue([SystemDockAppItem].self, from: rawDockApps), !decoded.isEmpty {
      dockLauncherApps = decoded.filter { FileManager.default.fileExists(atPath: $0.appPath) }
    } else {
      importAppsFromSystemDock(showFeedback: false)
    }
    systemDockAutoHidden = SystemDockReader.isSystemDockAutoHidden()
    if case .number(let cols) = settings["ribbon_max_columns"] {
      let clamped = max(1, min(3, Int(cols)))
      ribbonMaxColumns = clamped
      ribbonEffectiveColumns = clamped
    }
    if let legacyCols = legacyPreferredColumns {
      ribbonMaxColumns = legacyCols
      ribbonEffectiveColumns = legacyCols
    }
    if let rawShortcuts = settings["dock_shortcuts"],
       let decoded = decodeValue([DockShortcutItem].self, from: rawShortcuts), !decoded.isEmpty {
      // One-time upgrade: migrate legacy .gateway dock card into rich .magpie + .flclash + .systemPulse cards
      if case .bool(true) = settings["dock_shortcuts_v2_migrated"] {
        shortcuts = decoded
      } else {
        var upgraded = decoded.map { item -> DockShortcutItem in
          if item.type == .gateway {
            return DockShortcutItem(
              id: item.id,
              type: .flclash,
              label: "FlClash 节点",
              expanded: true,
              appPath: "/Applications/FlClash.app",
              bundleId: BundleID.flclash
            )
          }
          return item
        }
        if !upgraded.contains(where: { $0.type == .magpie }) {
          let insertIdx = min(2, upgraded.count)
          upgraded.insert(
            DockShortcutItem(
              id: "sc-magpie",
              type: .magpie,
              label: "Magpie 路由·额度",
              expanded: true,
              appPath: "/Applications/magpie.app",
              bundleId: BundleID.magpie
            ),
            at: insertIdx
          )
        }
        if !upgraded.contains(where: { $0.type == .flclash }) {
          upgraded.append(
            DockShortcutItem(
              id: "sc-flclash",
              type: .flclash,
              label: "FlClash 节点",
              expanded: true,
              appPath: "/Applications/FlClash.app",
              bundleId: BundleID.flclash
            )
          )
        }
        if !upgraded.contains(where: { $0.type == .systemPulse }) {
          upgraded.append(
            DockShortcutItem(
              id: "sc-pulse",
              type: .systemPulse,
              label: "算力·内存",
              expanded: true
            )
          )
        }
        shortcuts = upgraded
        storage.saveSetting(key: "dock_shortcuts", value: upgraded)
        storage.saveSetting(key: "dock_shortcuts_v2_migrated", value: true)
      }
    } else if !(settings["dock_shortcuts_v2_migrated"] == .bool(true)) {
      storage.saveSetting(key: "dock_shortcuts", value: shortcuts)
      storage.saveSetting(key: "dock_shortcuts_v2_migrated", value: true)
    }

    if let rawGeos = settings["spatial_geometries"],
       let decoded = decodeValue([String: SpatialRect].self, from: rawGeos) {
      spatialRects = decoded
    }
    if let rawRois = settings["crop_rois"],
       let decoded = decodeValue([String: CropROI].self, from: rawRois) {
      customCropROIs = decoded
    }
    if let rawStyles = settings["send_key_styles"],
       let decoded = decodeValue([String: SendKeyStyle].self, from: rawStyles) {
      sendKeyStyles = decoded
    }
    if let rawAliases = settings["window_aliases"],
       let decoded = decodeValue([String: String].self, from: rawAliases) {
      windowAliases = decoded
    }
  }

  private func decodeValue<T: Decodable>(_ type: T.Type, from val: AnyCodableValue) -> T? {
    guard let data = try? JSONEncoder().encode(val) else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
  }

  func recomputeEntities() {
    let merged = EntityMerger.merge(.init(
      agents: discoveredAgents,
      runningApps: runningApps,
      messages: messages,
      runningAgentIds: runningAgentIds,
      windowAliases: windowAliases,
      lastActiveAtById: lastActiveAtById,
      projectRoot: projectRoot,
      now: Date().timeIntervalSince1970
    ))
    lastActiveAtById = merged.lastActiveAtById
    let result = merged.entities
    if !entities.elementsEqual(result, by: { $0.isVisuallyEquivalent(to: $1) }) {
      entities = result
    }
    let aliveWindowIds = result.filter { $0.windowCount > 0 && $0.pid > 0 }.map(\.id)
    let nextBaseOrder = RibbonStrip.reconcileBaseOrder(existing: ribbonBaseOrderIds, aliveIds: aliveWindowIds)
    if ribbonBaseOrderIds != nextBaseOrder {
      ribbonBaseOrderIds = nextBaseOrder
    }

    if !entities.contains(where: { $0.id == activeEntityId }), let first = entities.first {
      activeEntityId = first.id
    }

    ensureSpatialDefaults()
    transcriptService.updateTargets(entities: result, cliMessages: messages)
    appCardService.updateTargets(entities: result)
    updateTicker()
    syncCaptureTargets()
  }

  private func updateTicker() {
    let activeCount = entities.filter { $0.isRunning }.count
    let nextText: String
    if let live = entities.first(where: { $0.isStreaming }) {
      nextText = "\(live.name) 正在执行本地流式任务 · 当前在线 \(activeCount) 项"
    } else if let dl = downloads.first {
      nextText = "最近下载：\(dl.name) · 当前 \(activeCount) 个在线会话/应用"
    } else {
      nextText = "\(activeCount) 个本机应用与 Agent 已就绪（纯原生单进程）"
    }
    if latestTickerText != nextText {
      latestTickerText = nextText
    }
  }

  func setAgentRegistryOpen(_ open: Bool) {
    if open {
      if commandPaletteOpen { commandPaletteOpen = false }
      if settingsOpen { settingsOpen = false }
      if dockCustomizeOpen { dockCustomizeOpen = false }
    }
    if agentRegistryOpen != open { agentRegistryOpen = open }
  }

  func setCommandPaletteOpen(_ open: Bool) {
    if open {
      if settingsOpen { settingsOpen = false }
      if agentRegistryOpen { agentRegistryOpen = false }
      if dockCustomizeOpen { dockCustomizeOpen = false }
    }
    if commandPaletteOpen != open { commandPaletteOpen = open }
  }

  func setSettingsOpen(_ open: Bool) {
    if open {
      if commandPaletteOpen { commandPaletteOpen = false }
      if agentRegistryOpen { agentRegistryOpen = false }
      if dockCustomizeOpen { dockCustomizeOpen = false }
    }
    if settingsOpen != open { settingsOpen = open }
  }

  func setDockCustomizeOpen(_ open: Bool) {
    if open {
      if commandPaletteOpen { commandPaletteOpen = false }
      if agentRegistryOpen { agentRegistryOpen = false }
      if settingsOpen { settingsOpen = false }
    }
    if dockCustomizeOpen != open { dockCustomizeOpen = open }
  }

  func setGlobalShortcutsEnabled(_ enabled: Bool) {
    guard globalShortcutsEnabled != enabled else { return }
    globalShortcutsEnabled = enabled
    storage.saveSetting(key: "global_shortcuts_enabled", value: enabled)
    showToast(enabled ? "已开启全局快捷键（⌃⌥K / ⌃⌥, / ⌃⌥1~3 等）" : "已关闭全局快捷键")
  }

  func toggleTheme() {
    setThemePreference(theme == .dusk ? .gallery : .dusk, userInitiated: true)
  }

  private static let hhmmFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "HH:mm"
    return df
  }()

  func nowHHMM() -> String {
    Self.hhmmFormatter.string(from: Date())
  }

  func requestScreenCaptureAuth() {
    Task {
      let granted = await captureService.triggerNativeScreenPermissionPrompt()
      if granted {
        syncCaptureTargets()
        showToast("已开启 60fps 硬件流实时取景")
        return
      }
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
        NSWorkspace.shared.open(url)
      }
      showToast("请在系统设置 → 录屏与系统录音中允许 MacStage")
    }
  }

  func requestAccessibilityAuth() {
    DirectInputInjector.resetAndPromptAccessibility()
    showToast("已重置旧权限签名！请在弹出的辅助功能面板中开启 MacStage")
  }

  func relaunchApp() {
    let targetPath = FileManager.default.fileExists(atPath: "/Applications/MacStage.app")
      ? "/Applications/MacStage.app"
      : Bundle.main.bundlePath
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
    proc.arguments = ["-c", "sleep 0.35 && open \"\(targetPath)\""]
    try? proc.run()
    NSApp.terminate(nil)
  }
}
