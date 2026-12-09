import Cocoa
import Foundation
import ScreenCaptureKit
import SwiftUI

/// High-frequency telemetry & downloads container isolated off `MissionStore.objectWillChange` (`BUG-069`).
@MainActor
final class TelemetryStoreState: ObservableObject {
  @Published var gateway = GatewayStatus(port: 7890, online: false, latencyMs: 0, engineLabel: "本机网关")
  @Published var widgetsTelemetry: WidgetsTelemetry = .empty
  @Published var downloads: [DownloadFile] = []
}

/// High-frequency activity marquee feed container isolated off `MissionStore.objectWillChange` (`BUG-069`).
@MainActor
final class LiveFeedState: ObservableObject {
  @Published var latestTickerText = "MacStage 原生单进程引擎就绪"
  @Published var agentTickerItems: [AgentFeedItem] = []
}

@MainActor
final class MissionStore: ObservableObject {
  enum ExclusiveModal: Equatable { case agentRegistry, commandPalette, settings }

  let projectRoot = AppPaths.projectRoot

  @Published var viewMode: ViewMode = .spatial
  @Published var theme: ThemeTone = .dusk
  @Published var themePreference: ThemePreference = .dusk
  @Published var syncAppsWithStageTheme = true
  @Published var restoreSystemThemeOnExit = true
  @Published var stageBarsDynamicBackground = false
  @Published var availableDisplays: [StageDisplayDescriptor] = []
  @Published var stageDisplayPreferenceKey = ""
  @Published var stageDisplayPreferenceName = ""
  @Published var activeStageDisplayID: UInt32? = nil
  @Published var globalShortcutsEnabled = true
  @Published var lastAppearanceSyncError: String? = nil

  @Published var entities: [StageEntity] = []
  @Published var activeEntityId = ""
  @Published var ribbonIds: [String] = EntityID.defaultRibbon
  @Published var spatialRects: [String: SpatialRect] = [:]
  @Published var spatialZOrder: [String] = []
  @Published var messages: [StoredMessage] = []
  @Published var todos: [TodoTask] = []
  @Published var installedApps: [InstalledApp] = []
  @Published var discoveredAgents: [DiscoveredAgent] = []
  var lastSendTargetId = ""
  @Published var runningApps: [RunningApp] = []
  var runningAgentIds: Set<String> = []

  // BUG-069: high-frequency telemetry, downloads & activity feed isolated into dedicated ObservableObject sub-stores.
  let telemetryState = TelemetryStoreState()
  let liveFeed = LiveFeedState()
  var downloads: [DownloadFile] {
    get { telemetryState.downloads }
    set { if telemetryState.downloads != newValue { telemetryState.downloads = newValue } }
  }
  var gateway: GatewayStatus {
    get { telemetryState.gateway }
    set { if telemetryState.gateway != newValue { telemetryState.gateway = newValue } }
  }
  var widgetsTelemetry: WidgetsTelemetry {
    get { telemetryState.widgetsTelemetry }
    set { if !telemetryState.widgetsTelemetry.hasSamePayload(as: newValue) { telemetryState.widgetsTelemetry = newValue } }
  }
  var latestTickerText: String {
    get { liveFeed.latestTickerText }
    set { if liveFeed.latestTickerText != newValue { liveFeed.latestTickerText = newValue } }
  }
  var agentTickerItems: [AgentFeedItem] {
    get { liveFeed.agentTickerItems }
    set { if liveFeed.agentTickerItems != newValue { liveFeed.agentTickerItems = newValue } }
  }

  @Published var shortcuts: [DockShortcutItem] = []
  @Published var workbenches: [CompanionWorkbench] = []
  @Published var companionHostId = ""
  @Published var activeWorkbenchId: String? = nil { didSet { schedulePerimeterSync() } }
  @Published var todosOpen = false { didSet { schedulePerimeterSync() } }
  @Published var cropEditorEntityId: String? = nil { didSet { schedulePerimeterSync() } }
  @Published var customCropROIs: [String: CropROI] = [:]
  @Published var sendKeyStyles: [String: SendKeyStyle] = [:]
  @Published var windowAliases: [String: String] = [:]
  @Published var focusRightShelfOpen = true { didSet { schedulePerimeterSync() } }
  @Published var ribbonMaxColumns = 2
  @Published var ribbonEffectiveColumns = 2
  @Published var ribbonPinnedIds: [String] = []
  @Published var ribbonOffset = 0
  @Published var ribbonDisplayedIds: [String] = []
  var finderSelectedPaths: [String] = []
  @Published var dockLauncherEnabled = true
  @Published var dockLauncherInlineCount = 4
  @Published var dockLauncherApps: [SystemDockAppItem] = []
  @Published var systemDockAutoHidden = false
  @Published var agentRegistryOpen = false { didSet { schedulePerimeterSync() } }
  @Published var commandPaletteOpen = false { didSet { schedulePerimeterSync() } }
  @Published var settingsOpen = false { didSet { schedulePerimeterSync() } }
  @Published var dockCustomizeOpen = false { didSet { schedulePerimeterSync() } }
  @Published var spatialDisplayStyle: SpatialCardDisplayStyle = .nativeDigest
  @Published var quotaAccounts: [QuotaAccountInfo] = []
  @Published var directQuotaAccounts: [QuotaAccountInfo] = []
  @Published var tokenSpeedByProvider: [String: TokenSpeedSample] = [:]
  @Published var quotaBarLayoutMode: QuotaBarLayoutMode = .twoByTwo
  @Published var quotaAllowAggregatorFallback = false
  @Published var customQuotaDropCount = 0
  @Published var quotaProviderBindings: [String: String] = [:]
  @Published var showQuotaStrip = true { didSet { schedulePerimeterSync() } }
  @Published var showActivityMarquee = true { didSet { schedulePerimeterSync() } }
  @Published var spatialAutoArrange = true
  @Published var spatialCollapsedIds: Set<String> = []
  var hoveredStageEntityId: String? = nil
  @Published var spatialLiveOverrideIds: Set<String> = []
  @Published var spatialDigestOverrideIds: Set<String> = []
  var lastManualFocusSelectAt: Date = .distantPast
  @Published var toastMessage: String? = nil { didSet { schedulePerimeterSync() } }
  var clockText = ""
  @Published var isAccessibilityAuthorized = DirectInputInjector.isAccessibilityTrusted(prompt: false)
  @Published var spatialPeekEntityId: String? = nil

  let captureService = LiveWindowCaptureService(), digestService = WindowDigestService()
  let transcriptService = SessionTranscriptService(), appCardService = AppCardService()
  let shelfService = ClipboardShelfService(), tilingEngine = WindowTilingEngine()
  lazy var perimeterStage = PerimeterStageController(store: self)
  let storage = StorageService(), agentRunner = AgentRunner(), telemetryService = TelemetryService()
  lazy var systemService = SystemService(agentsConfigPath: storage.agentsConfigPath)

  var hasExplicitThemePreference = false, quotaRefreshInFlight = false, quotaRefreshPending = false, didOverrideSystemAppearance = false
  var ribbonAnchorEntityId: String? = nil, ribbonBaseOrderIds: [String] = [], frozenFocusOrderIds: [String] = []
  var quotaFileMtimes: [String: Date] = [:], focusUsage: [String: FocusUsageStat] = MissionStore.loadFocusUsage()
  var cachedRunningQuotaChips: (fingerprint: String, items: [LiveAppQuotaChipItem])? = nil
  var spatialContainerWidth: Double = 1400, agentFeed = AgentActivityFeed(), configuredGatewayPort = 7890
  var lastFocusOrderRefreshAt: Date = .distantPast, suppressSystemThemeObserverUntil: Date = .distantPast
  var pendingDeminiaturizeMode: ViewMode? = nil, originalSystemDarkMode: Bool? = nil, appearanceSyncGeneration = 0
  var cachedRibbonViewportKey = "", cachedRibbonOrderedKey = "", cachedRibbonViewport: RibbonStrip.Viewport?, cachedRibbonOrdered: [StageEntity] = []
  var ipcWatcherTask: Task<Void, Never>?, spatialPersistTask: Task<Void, Never>?
  var focusUsageSaveTask: Task<Void, Never>?, coldLaunchAdoptTask: Task<Void, Never>?
  var coldLaunchAdoptPid: pid_t = 0
  var spatialPeekActivateObserver: NSObjectProtocol?, systemThemeObserver: NSObjectProtocol?
  var ribbonGlobalKeyMonitor: Any?, ribbonLocalKeyMonitor: Any?

  private var initialLoadTask: Task<Void, Never>?, pollTask: Task<Void, Never>?, monitorSleepTask: Task<Void, Never>?, toastClearTask: Task<Void, Never>?
  private var lastActiveAtById: [String: Double] = [:], telemetryTickCounter = 0, hasStarted = false, hasShutDown = false
  private var monitorWakeWorkspaceObservers: [NSObjectProtocol] = [], monitorWakeDefaultObservers: [NSObjectProtocol] = []
  private var screenParamsObserver: NSObjectProtocol?, terminateObserver: NSObjectProtocol?, deminiaturizeObserver: NSObjectProtocol?

  var hasBlockingModal: Bool { cropEditorEntityId != nil || agentRegistryOpen || commandPaletteOpen || settingsOpen || dockCustomizeOpen }
  var shouldShowRightDrawerNow: Bool { todosOpen || activeWorkbenchId != nil || (viewMode == .stage && ribbonMaxColumns == 1 && focusRightShelfOpen) }
  var monitorWakeObserverCount: Int { monitorWakeWorkspaceObservers.count + monitorWakeDefaultObservers.count }
  var hasScreenParamsObserver: Bool { screenParamsObserver != nil }

  init() {
    tilingEngine.setCapabilityStorage(storage)
    seedInitialWorkbenches()
    seedDefaultShortcuts(includeInstalledOptional: false)
  }

  private func schedulePerimeterSync() { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }

  func start() {
    guard !hasStarted else { return }
    hasStarted = true; hasShutDown = false
    captureService.start(); digestService.start(); transcriptService.start(); shelfService.start()
    appCardService.isScanningAllowed = (viewMode == .spatial); appCardService.start()
    refreshAvailableDisplays()
    // BUG-032: screenParamsObserver is isolated from monitorWakeDefaultObservers so all 4 app wake observers always install.
    if screenParamsObserver == nil {
      screenParamsObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.refreshAvailableDisplays() }
      }
    }
    #if MACSTAGE_DEBUG_HARNESS
    startDebugCommandWatcher()
    #endif
    installRibbonShortcutMonitors(); installSystemAppearanceObserver()
    if terminateObserver == nil {
      terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.shutdown() }
      }
    }
    // BUG-067-init: offload SQLite startup reads, /Applications scan & Downloads scan off @MainActor for instant launch.
    initialLoadTask?.cancel()
    initialLoadTask = Task { [weak self] in await self?.loadInitialNativeStateAsync() }
  }

  func shutdown() {
    guard !hasShutDown else { return }
    hasShutDown = true; hasStarted = false
    [initialLoadTask, pollTask, monitorSleepTask, ipcWatcherTask, spatialPersistTask, toastClearTask, focusUsageSaveTask, coldLaunchAdoptTask].forEach { $0?.cancel() }
    initialLoadTask = nil; pollTask = nil; monitorSleepTask = nil; ipcWatcherTask = nil; spatialPersistTask = nil; toastClearTask = nil; focusUsageSaveTask = nil; coldLaunchAdoptTask = nil; coldLaunchAdoptPid = 0
    monitorWakeWorkspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; monitorWakeWorkspaceObservers.removeAll()
    (monitorWakeDefaultObservers + [screenParamsObserver, terminateObserver, deminiaturizeObserver, spatialPeekActivateObserver].compactMap { $0 })
      .forEach { NotificationCenter.default.removeObserver($0) }
    monitorWakeDefaultObservers.removeAll()
    screenParamsObserver = nil; terminateObserver = nil; deminiaturizeObserver = nil; spatialPeekActivateObserver = nil
    removeRibbonShortcutMonitors(); removeSystemAppearanceObserver(); restoreSystemAppearanceOnExitIfNeeded()
    tilingEngine.flushPersistedCapabilitiesIfNeeded()
    perimeterStage.shutdown(waitTimeoutSeconds: 1.2)
    captureService.stop(); digestService.stop(); transcriptService.stop(); appCardService.stop(); shelfService.stop(); storage.close()
  }

  func installDeminiaturizeObserverIfNeeded(for window: NSWindow) {
    if let obs = deminiaturizeObserver { NotificationCenter.default.removeObserver(obs) }
    deminiaturizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, let saved = self.pendingDeminiaturizeMode else { return }
        self.pendingDeminiaturizeMode = nil; self.setViewMode(saved)
      }
    }
  }

  func showToast(_ text: String) {
    toastMessage = text; toastClearTask?.cancel()
    toastClearTask = Task { try? await Task.sleep(nanoseconds: StageTiming.toastNanos); if !Task.isCancelled { toastMessage = nil } }
  }

  private func loadInitialNativeStateAsync() async {
    let db = storage, sysSvc = systemService, telSvc = telemetryService
    let boot = await Task.detached(priority: .userInitiated) {
      let snap = db.loadStartupSnapshot()
      let apps = sysSvc.listRunningApps()
      let agents = sysSvc.discoverAllAgents(runningApps: apps)
      let installed = sysSvc.listInstalledApps()
      let dl = sysSvc.listDownloads()
      let optPaths: [String: String] = [BundleID.chrome, BundleID.magpie, BundleID.flclash].reduce(into: [:]) { acc, bid in
        if let p = AppBundleLocator.appPath(bundleId: bid) { acc[bid] = p }
      }
      return (snap.messages, snap.todos, snap.rawSettings, apps, agents, installed, dl, optPaths)
    }.value
    guard !Task.isCancelled, !hasShutDown else { return }

    messages = boot.0; todos = boot.1
    applyPersistedSettings(boot.2, installedOptionalPaths: boot.7)
    runningApps = boot.3; discoveredAgents = boot.4; installedApps = boot.5; downloads = boot.6
    runningAgentIds = agentRunner.runningEntityIds
    appCardService.isScanningAllowed = (viewMode == .spatial)
    recomputeEntities()
    if (boot.2["spatial_v8_bento_two_rows"].flatMap { try? JSONDecoder().decode(Bool.self, from: $0) }) != true {
      spatialDisplayStyle = .nativeDigest; customCropROIs.removeAll(); spatialRects.removeAll()
      storage.saveSetting(key: "spatial_display_style", value: spatialDisplayStyle.rawValue)
      storage.saveSetting(key: "crop_rois", value: customCropROIs); resetSpatialLayout(silent: true)
      storage.saveSetting(key: "spatial_v8_bento_two_rows", value: true)
    }
    applyInitialAppearanceOnLaunch()
    startNativeMonitorLoop()
    if viewMode == .stage {
      DispatchQueue.main.asyncAfter(deadline: .now() + StageTiming.restorePerimeterOnLaunchSeconds) { [weak self] in self?.perimeterStage.syncStageLayout(forceRetile: true) }
    }
    let localTel = await Task.detached(priority: .utility) { telSvc.collectAllLocalOnly() }.value
    guard !Task.isCancelled, !hasShutDown else { return }
    applyTelemetry(localTel); await refreshTelemetry(forcePing: true, forceQuota: true)
  }

  func installMonitorWakeObservers() {
    guard monitorWakeWorkspaceObservers.isEmpty && monitorWakeDefaultObservers.isEmpty else { return }
    let ws = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
      monitorWakeWorkspaceObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.monitorSleepTask?.cancel() } })
    }
    monitorWakeWorkspaceObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { if StageActivity.isIdle { self?.monitorSleepTask?.cancel() } }
    })
    monitorWakeDefaultObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { if StageActivity.isIdle { self?.monitorSleepTask?.cancel() } } }
    })
  }

  private func startNativeMonitorLoop() {
    pollTask?.cancel(); installMonitorWakeObservers()
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { break }
        StageActivity.isIdle = !NSApp.isActive && !self.perimeterStage.isActive
        let ax = DirectInputInjector.isAccessibilityTrusted(prompt: false); if self.isAccessibilityAuthorized != ax { self.isAccessibilityAuthorized = ax }
        self.tilingEngine.hasBlockingModalOrSheet = self.hasBlockingModal

        let sysSvc = self.systemService
        let snap = await Task.detached(priority: .utility) { let apps = sysSvc.listRunningApps(); return (apps, sysSvc.discoverAllAgents(runningApps: apps), sysSvc.listDownloads()) }.value
        if self.runningApps != snap.0 { self.runningApps = snap.0 }
        if self.discoveredAgents != snap.1 { self.discoveredAgents = snap.1 }
        if self.downloads != snap.2 { self.downloads = snap.2 }
        if self.runningAgentIds != self.agentRunner.runningEntityIds { self.runningAgentIds = self.agentRunner.runningEntityIds }
        self.recomputeEntities(); self.refreshAgentTicker()
        if self.perimeterStage.isActive { self.perimeterStage.keepFrontTiledAppAboveBackdrop() }
        self.telemetryTickCounter &+= 1
        if self.telemetryTickCounter % (StageActivity.isIdle ? 4 : 2) == 1 { await self.refreshTelemetry(forcePing: false) }
        let ns = StageActivity.sleepNanos(StageTiming.monitorLoopNanos)
        let sleeper = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: ns) }
        self.monitorSleepTask = sleeper; await sleeper.value
      }
    }
  }

  /// Direct raw-JSON settings load eliminating double JSON roundtrip (`PERF-011`).
  private func applyPersistedSettings(_ raw: [String: Data], installedOptionalPaths: [String: String] = [:]) {
    let dec = JSONDecoder()
    func get<T: Decodable>(_ type: T.Type, _ key: String) -> T? { raw[key].flatMap { try? dec.decode(type, from: $0) } }

    if let t = get(String.self, "theme"), let p = ThemeTone(rawValue: t) { theme = p }
    if let tp = get(String.self, "theme_preference"), let p = ThemePreference(rawValue: tp) {
      themePreference = p; hasExplicitThemePreference = true
      theme = (p == .system) ? (isSystemCurrentlyDark() ? .dusk : .gallery) : (p == .dusk ? .dusk : .gallery)
    } else { themePreference = (theme == .dusk) ? .dusk : .gallery; hasExplicitThemePreference = false }
    if let v = get(Bool.self, "sync_apps_theme") { syncAppsWithStageTheme = v }
    if let v = get(Bool.self, "restore_system_theme_on_exit") { restoreSystemThemeOnExit = v }
    if let v = get(Bool.self, "stage_bars_dynamic_bg") { stageBarsDynamicBackground = v }
    if let v = get(String.self, "stage_display_pref_key") { stageDisplayPreferenceKey = v }
    if let v = get(String.self, "stage_display_pref_name") { stageDisplayPreferenceName = v }
    if let v = get(Bool.self, "global_shortcuts_enabled") { globalShortcutsEnabled = v }
    if let v = get([String: String].self, "quota_provider_bindings") { quotaProviderBindings = v }
    if let v = get(String.self, "quota_bar_layout_mode"), let m = QuotaBarLayoutMode(rawValue: v) { quotaBarLayoutMode = m }
    if let v = get(Bool.self, "quota_allow_aggregator_fallback") { quotaAllowAggregatorFallback = v }
    if let v = get(Bool.self, "show_quota_strip") { showQuotaStrip = v }
    if let v = get(Bool.self, "show_activity_marquee") { showActivityMarquee = v }
    var legacyCols: Int?
    if let v = get(String.self, "view_mode"), let r = ViewMode.fromPersisted(v) { viewMode = r.mode; legacyCols = r.preferredColumns }
    if let v = get(String.self, "spatial_display_style"), let s = SpatialCardDisplayStyle(rawValue: v) { spatialDisplayStyle = s }
    if let v = get(String.self, "spatial_auto_arrange") { spatialAutoArrange = (v != "off") }
    if let v = get(String.self, "companion_host_id"), !v.isEmpty { companionHostId = v }
    if let v = get(Double.self, "gateway_port"), v.isFinite, v > 0, v < 65536 { configuredGatewayPort = Int(v) }
    if let v = get([String].self, "ribbon_base_order_ids"), !v.isEmpty { ribbonBaseOrderIds = v }
    if let v = get([String].self, "ribbon_ids"), !v.isEmpty { ribbonIds = v }
    if let v = get([String].self, "ribbon_pinned_ids") { ribbonPinnedIds = v }
    if let v = get(Bool.self, "dock_launcher_enabled") { dockLauncherEnabled = v }
    if let v = get(Double.self, "dock_launcher_inline_count"), v.isFinite { dockLauncherInlineCount = max(0, min(10, Int(v))) }
    if let v = get([SystemDockAppItem].self, "dock_launcher_apps"), !v.isEmpty {
      dockLauncherApps = v.filter { FileManager.default.fileExists(atPath: $0.appPath) }
    } else { importAppsFromSystemDock(showFeedback: false) }
    systemDockAutoHidden = SystemDockReader.isSystemDockAutoHidden()
    if let v = get(Double.self, "ribbon_max_columns"), v.isFinite { let c = max(1, min(3, Int(v))); ribbonMaxColumns = c; ribbonEffectiveColumns = c }
    if let c = legacyCols { ribbonMaxColumns = c; ribbonEffectiveColumns = c }

    let migratedV2 = get(Bool.self, "dock_shortcuts_v2_migrated") == true
    if let decoded = get([DockShortcutItem].self, "dock_shortcuts"), !decoded.isEmpty {
      if migratedV2 { shortcuts = decoded } else {
        let fcPath = installedOptionalPaths[BundleID.flclash] ?? AppBundleLocator.appPath(bundleId: BundleID.flclash)
        let mpPath = installedOptionalPaths[BundleID.magpie] ?? AppBundleLocator.appPath(bundleId: BundleID.magpie)
        var up = decoded.compactMap { item -> DockShortcutItem? in
          guard item.type == .gateway else { return item }
          guard let fcPath else { return item }
          return DockShortcutItem(id: item.id, type: .flclash, label: "FlClash 节点", expanded: true, appPath: fcPath, bundleId: BundleID.flclash)
        }
        var optAdds: [(DockShortcutItem, Int?)] = [(.init(id: "sc-pulse", type: .systemPulse, label: "算力·内存", expanded: true), nil)]
        if let mpPath { optAdds.insert((.init(id: "sc-magpie", type: .magpie, label: "Magpie 路由·额度", expanded: true, appPath: mpPath, bundleId: BundleID.magpie), 2), at: 0) }
        if let fcPath { optAdds.append((.init(id: "sc-flclash", type: .flclash, label: "FlClash 节点", expanded: true, appPath: fcPath, bundleId: BundleID.flclash), nil)) }
        for (item, idx) in optAdds where !up.contains(where: { $0.type == item.type }) { if let i = idx { up.insert(item, at: min(i, up.count)) } else { up.append(item) } }
        shortcuts = up; storage.saveSetting(key: "dock_shortcuts", value: up); storage.saveSetting(key: "dock_shortcuts_v2_migrated", value: true)
      }
    } else {
      shortcuts = Self.universalDefaultShortcuts { bid, _ in installedOptionalPaths[bid] }
      if !migratedV2 { storage.saveSetting(key: "dock_shortcuts", value: shortcuts); storage.saveSetting(key: "dock_shortcuts_v2_migrated", value: true) }
    }

    if let v = get([String: SpatialRect].self, "spatial_geometries") { spatialRects = v }
    if let v = get([String: CropROI].self, "crop_rois") { customCropROIs = v }
    if let v = get([String: SendKeyStyle].self, "send_key_styles") { sendKeyStyles = v }
    if let v = get([String: String].self, "window_aliases") { windowAliases = v }
    // BUG-085: Load persisted scale-bucketed CapabilityStore from SQLite startup snapshot (0 extra roundtrips).
    let scaleMilli = WindowTilingEngine.screenScaleMilli(NSScreen.main ?? NSScreen.screens.first)
    tilingEngine.loadPersistedCapabilities(from: raw[StorageService.capabilityStoreKey], currentScaleMilli: scaleMilli)
  }

  static func resolvedAppPath(bundleId: String, fallback: String) -> String { AppBundleLocator.appPath(bundleId: bundleId, fallbackPath: fallback) ?? fallback }

  func recomputeEntities() {
    let merged = EntityMerger.merge(.init(agents: discoveredAgents, runningApps: runningApps, messages: messages, runningAgentIds: runningAgentIds,
                                          windowAliases: windowAliases, lastActiveAtById: lastActiveAtById, projectRoot: projectRoot, now: Date().timeIntervalSince1970))
    lastActiveAtById = merged.lastActiveAtById; let result = merged.entities
    if !entities.elementsEqual(result, by: { $0.isVisuallyEquivalent(to: $1) }) { entities = result }
    let nextBase = RibbonStrip.reconcileBaseOrder(existing: ribbonBaseOrderIds, aliveIds: result.filter { $0.windowCount > 0 && $0.pid > 0 }.map(\.id))
    if ribbonBaseOrderIds != nextBase { ribbonBaseOrderIds = nextBase }
    if !entities.contains(where: { $0.id == activeEntityId }),
       let first = entities.first(where: { $0.windowCount > 0 && $0.pid > 0 }) ?? entities.first { activeEntityId = first.id }
    if companionHostId.isEmpty || !entities.contains(where: { $0.id == companionHostId }),
       let host = entities.first(where: { $0.kind == .agent }) ?? entities.first { companionHostId = host.id }
    ensureSpatialDefaults(); transcriptService.updateTargets(entities: result, cliMessages: messages); appCardService.updateTargets(entities: result)
    let activeCount = entities.filter(\.isRunning).count
    let nextTicker = entities.first(where: \.isStreaming).map { "\($0.name) 正在执行本地流式任务 · 当前在线 \(activeCount) 项" }
      ?? downloads.first.map { "最近下载：\($0.name) · 当前 \(activeCount) 个在线会话/应用" } ?? "\(activeCount) 个本机应用与 Agent 已就绪（纯原生单进程）"
    if latestTickerText != nextTicker { latestTickerText = nextTicker }
    syncCaptureTargets()
  }

  func openExclusiveModal(_ modal: ExclusiveModal?) {
    if agentRegistryOpen != (modal == .agentRegistry) { agentRegistryOpen = (modal == .agentRegistry) }
    if commandPaletteOpen != (modal == .commandPalette) { commandPaletteOpen = (modal == .commandPalette) }
    if settingsOpen != (modal == .settings) { settingsOpen = (modal == .settings) }
    if dockCustomizeOpen { dockCustomizeOpen = false }
  }

  func setAgentRegistryOpen(_ open: Bool) { open ? openExclusiveModal(.agentRegistry) : (agentRegistryOpen ? (agentRegistryOpen = false) : ()) }
  func setCommandPaletteOpen(_ open: Bool) { open ? openExclusiveModal(.commandPalette) : (commandPaletteOpen ? (commandPaletteOpen = false) : ()) }
  func setSettingsOpen(_ open: Bool) { open ? openExclusiveModal(.settings) : (settingsOpen ? (settingsOpen = false) : ()) }
  func setDockCustomizeOpen(_ open: Bool) { dockCustomizeOpen = false }

  func setShowQuotaStrip(_ show: Bool) {
    guard showQuotaStrip != show else { return }
    showQuotaStrip = show; storage.saveSetting(key: "show_quota_strip", value: show)
    if show { Task { await refreshQuotaAccounts(force: false) } }
  }

  func setShowActivityMarquee(_ show: Bool) {
    guard showActivityMarquee != show else { return }
    showActivityMarquee = show; storage.saveSetting(key: "show_activity_marquee", value: show)
    if show { refreshAgentTicker() }
  }

  func setGlobalShortcutsEnabled(_ enabled: Bool) {
    guard globalShortcutsEnabled != enabled else { return }
    globalShortcutsEnabled = enabled; storage.saveSetting(key: "global_shortcuts_enabled", value: enabled)
    showToast(enabled ? "已开启全局快捷键（⌃⌥K / ⌃⌥, / ⌃⌥1~4 等）" : "已关闭全局快捷键")
  }

  func toggleTheme() { setThemePreference(theme == .dusk ? .gallery : .dusk, userInitiated: true) }
  private static let hhmmFormatter: DateFormatter = { let df = DateFormatter(); df.dateFormat = "HH:mm"; return df }()
  func nowHHMM() -> String { Self.hhmmFormatter.string(from: Date()) }

  func requestScreenCaptureAuth() {
    Task {
      if await captureService.triggerNativeScreenPermissionPrompt() { syncCaptureTargets(); showToast("已开启 60fps 硬件流实时取景"); return }
      if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
      showToast("请在系统设置 → 录屏与系统录音中允许 MacStage")
    }
  }

  func requestAccessibilityAuth() { DirectInputInjector.resetAndPromptAccessibility(); showToast("已重置旧权限签名！请在弹出的辅助功能面板中开启 MacStage") }

  /// Safe positional-arg shell invocation preventing command injection (`BUG-033`).
  nonisolated static func relaunchShellArguments(targetPath: String) -> [String] { ["-c", "sleep 0.35 && open \"$1\"", "_", targetPath] }

  func relaunchApp() {
    let target = FileManager.default.fileExists(atPath: "/Applications/MacStage.app") ? "/Applications/MacStage.app" : Bundle.main.bundlePath
    let proc = Process(); proc.executableURL = URL(fileURLWithPath: "/bin/sh"); proc.arguments = Self.relaunchShellArguments(targetPath: target)
    try? proc.run(); NSApp.terminate(nil)
  }
}
