import Cocoa
import ScreenCaptureKit
import SwiftUI
@MainActor final class TelemetryStoreState: ObservableObject {
  @Published var gateway = GatewayStatus(port: 7890, online: false, latencyMs: 0, engineLabel: "本机网关")
  @Published var widgetsTelemetry: WidgetsTelemetry = .empty; @Published var downloads: [DownloadFile] = []
}
@MainActor final class LiveFeedState: ObservableObject {
  @Published var latestTickerText = "MacStage 原生单进程引擎就绪"; @Published var agentTickerItems: [AgentFeedItem] = []
}

@MainActor
final class MissionStore: ObservableObject {
  enum ExclusiveModal: Equatable { case agentRegistry, commandPalette, settings, downloads, notifications }
  let projectRoot = AppPaths.projectRoot
  @Published var viewMode: ViewMode = .spatial { didSet { syncNotificationBannerPanel() } }; @Published var theme: ThemeTone = .dusk { didSet { syncNotificationBannerPanel() } }; @Published var themePreference: ThemePreference = .dusk
  @Published var syncAppsWithStageTheme = true; @Published var restoreSystemThemeOnExit = true; @Published var stageBarsDynamicBackground = false
  @Published var availableDisplays: [StageDisplayDescriptor] = []; @Published var stageDisplayPreferenceKey = ""; @Published var stageDisplayPreferenceName = ""
  @Published var activeStageDisplayID: UInt32? = nil; @Published var globalShortcutsEnabled = true; @Published var lastAppearanceSyncError: String? = nil
  @Published var entities: [StageEntity] = []; @Published var activeEntityId = ""; @Published var ribbonIds: [String] = EntityID.defaultRibbon
  @Published var spatialRects: [String: SpatialRect] = [:]; @Published var spatialZOrder: [String] = []; @Published var messages: [StoredMessage] = []
  @Published var todos: [TodoTask] = [] { didSet { pendingTodoCount = todos.filter { $0.status != "done" }.count } }
  @Published var installedApps: [InstalledApp] = []; @Published var discoveredAgents: [DiscoveredAgent] = []; @Published var runningApps: [RunningApp] = []
  @Published var recentDownloads: [DownloadFile] = []; @Published var shortcuts: [DockShortcutItem] = []; @Published var workbenches: [CompanionWorkbench] = []
  @Published var companionHostId = ""; @Published var activeWorkbenchId: String? = nil { didSet { schedulePerimeterSync() } }
  @Published var todosOpen = false { didSet { schedulePerimeterSync() } }; @Published var cropEditorEntityId: String? = nil { didSet { schedulePerimeterSync() } }
  @Published var customCropROIs: [String: CropROI] = [:]; @Published var sendKeyStyles: [String: SendKeyStyle] = [:]; @Published var windowAliases: [String: String] = [:]
  @Published var focusRightShelfOpen = true { didSet { schedulePerimeterSync() } }; @Published var ribbonMaxColumns = 2; @Published var ribbonEffectiveColumns = 2
  @Published var ribbonPinnedIds: [String] = []; @Published var ribbonOffset = 0; @Published var ribbonDisplayedIds: [String] = []
  @Published var dockLauncherEnabled = true; @Published var dockLauncherInlineCount = 0; @Published var dockLauncherApps: [SystemDockAppItem] = []; @Published var systemDockAutoHidden = false
  @Published var agentRegistryOpen = false { didSet { schedulePerimeterSync() } }; @Published var commandPaletteOpen = false { didSet { schedulePerimeterSync() } }
  @Published var settingsOpen = false { didSet { schedulePerimeterSync() } }; @Published var dockCustomizeOpen = false { didSet { schedulePerimeterSync() } }
  @Published var downloadsPopoverOpen = false { didSet { schedulePerimeterSync() } }; @Published var notificationsPopoverOpen = false { didSet { schedulePerimeterSync() } }
  @Published var notificationItems: [SystemNotificationItem] = []; @Published var activeNotificationBanner: SystemNotificationItem? = nil { didSet { syncNotificationBannerPanel() } }
  @Published var notificationTakeoverEnabled = true; @Published var notificationAutoDismissNativeBanner = true; @Published var notificationDndEnabled = false; @Published var notificationMergeToMarquee = true
  @Published var spatialDisplayStyle: SpatialCardDisplayStyle = .nativeDigest; @Published var quotaAccounts: [QuotaAccountInfo] = []; @Published var directQuotaAccounts: [QuotaAccountInfo] = []
  @Published var tokenSpeedByProvider: [String: TokenSpeedSample] = [:]; @Published var quotaBarLayoutMode: QuotaBarLayoutMode = .twoByTwo
  @Published var quotaAllowAggregatorFallback = false; @Published var customQuotaDropCount = 0; @Published var quotaProviderBindings: [String: String] = [:]
  @Published var showQuotaStrip = true { didSet { schedulePerimeterSync() } }; @Published var showActivityMarquee = true { didSet { schedulePerimeterSync() } }
  @Published var spatialAutoArrange = true; @Published var spatialCollapsedIds: Set<String> = []; @Published var spatialLiveOverrideIds: Set<String> = []; @Published var spatialDigestOverrideIds: Set<String> = []
  @Published var toastMessage: String? = nil { didSet { schedulePerimeterSync() } }; @Published var isAccessibilityAuthorized = DirectInputInjector.isAccessibilityTrusted(prompt: false); @Published var spatialPeekEntityId: String? = nil

  let telemetryState = TelemetryStoreState(), liveFeed = LiveFeedState(), storage = StorageService(), agentRunner = AgentRunner(), telemetryService = TelemetryService()
  let captureService = LiveWindowCaptureService(), digestService = WindowDigestService(), transcriptService = SessionTranscriptService(), appCardService = AppCardService(), shelfService = ClipboardShelfService(), tilingEngine = WindowTilingEngine()
  let notificationMonitor = SystemNotificationMonitor(), notificationBannerPanel = NotificationBannerPanelController()
  lazy var perimeterStage = PerimeterStageController(store: self); lazy var systemService = SystemService(agentsConfigPath: storage.agentsConfigPath)
  var downloads: [DownloadFile] { get { telemetryState.downloads } set { if telemetryState.downloads != newValue { telemetryState.downloads = newValue } } }
  var gateway: GatewayStatus { get { telemetryState.gateway } set { if telemetryState.gateway != newValue { telemetryState.gateway = newValue } } }
  var widgetsTelemetry: WidgetsTelemetry { get { telemetryState.widgetsTelemetry } set { if !telemetryState.widgetsTelemetry.hasSamePayload(as: newValue) { telemetryState.widgetsTelemetry = newValue } } }
  var latestTickerText: String { get { liveFeed.latestTickerText } set { if liveFeed.latestTickerText != newValue { liveFeed.latestTickerText = newValue } } }
  var agentTickerItems: [AgentFeedItem] { get { liveFeed.agentTickerItems } set { if liveFeed.agentTickerItems != newValue { liveFeed.agentTickerItems = newValue } } }

  private(set) var runningEntityCount = 0, pendingTodoCount = 0
  var lastSendTargetId = "", clockText = "", runningAgentIds: Set<String> = [], finderSelectedPaths: [String] = [], hoveredStageEntityId: String? = nil
  var hasExplicitThemePreference = false, quotaRefreshInFlight = false, quotaRefreshPending = false, didOverrideSystemAppearance = false, hasShutDown = false
  var ribbonAnchorEntityId: String? = nil, ribbonBaseOrderIds: [String] = [], frozenFocusOrderIds: [String] = [], quotaFileMtimes: [String: Date] = [:]
  var focusUsage: [String: FocusUsageStat] = MissionStore.loadFocusUsage(), cachedRunningQuotaChips: (fingerprint: String, items: [LiveAppQuotaChipItem])? = nil
  var spatialContainerWidth: Double = 1400, agentFeed = AgentActivityFeed(), notificationInbox = NotificationInbox(), configuredGatewayPort = 7890, appearanceSyncGeneration = 0
  var isNotificationBannerHovered = false, isScreenAsleep = false, notificationBannerDismissTask: Task<Void, Never>?, notificationSleepObservers: [NSObjectProtocol] = []
  var lastManualFocusSelectAt: Date = .distantPast, lastFocusOrderRefreshAt: Date = .distantPast, suppressSystemThemeObserverUntil: Date = .distantPast
  var pendingDeminiaturizeMode: ViewMode? = nil, originalSystemDarkMode: Bool? = nil, coldLaunchAdoptPid: pid_t = 0
  var cachedRibbonViewportKey = "", cachedRibbonOrderedKey = "", cachedRibbonViewport: RibbonStrip.Viewport?, cachedRibbonOrdered: [StageEntity] = []
  var ipcWatcherTask: Task<Void, Never>?, spatialPersistTask: Task<Void, Never>?, focusUsageSaveTask: Task<Void, Never>?, coldLaunchAdoptTask: Task<Void, Never>?
  var spatialPeekActivateObserver: NSObjectProtocol?, systemThemeObserver: NSObjectProtocol?, ribbonGlobalKeyMonitor: Any?, ribbonLocalKeyMonitor: Any?
  private var initialLoadTask: Task<Void, Never>?, pollTask: Task<Void, Never>?, monitorSleepTask: Task<Void, Never>?, toastClearTask: Task<Void, Never>?
  private var lastActiveAtById: [String: Double] = [:], lastEntitySig = "", telemetryTickCounter = 0, hasStarted = false
  private var monitorWakeWorkspaceObservers: [NSObjectProtocol] = [], monitorWakeDefaultObservers: [NSObjectProtocol] = []
  private var screenParamsObserver: NSObjectProtocol?; private var terminateObserver: NSObjectProtocol?, deminiaturizeObserver: NSObjectProtocol?
  private static let hhmmFmt: DateFormatter = { let df = DateFormatter(); df.dateFormat = "HH:mm"; return df }()

  var hasBlockingModal: Bool { cropEditorEntityId != nil || agentRegistryOpen || commandPaletteOpen || settingsOpen || dockCustomizeOpen || downloadsPopoverOpen || notificationsPopoverOpen }
  var unreadNotificationCount: Int { notificationInbox.unreadCount }
  var shouldShowRightDrawerNow: Bool { todosOpen || activeWorkbenchId != nil || (viewMode == .stage && ribbonMaxColumns == 1 && focusRightShelfOpen) }
  var monitorWakeObserverCount: Int { monitorWakeWorkspaceObservers.count + monitorWakeDefaultObservers.count }
  var hasScreenParamsObserver: Bool { screenParamsObserver != nil }
  init() { tilingEngine.setCapabilityStorage(storage); seedInitialWorkbenches(); seedDefaultShortcuts(includeInstalledOptional: false) }
  private func schedulePerimeterSync() { DispatchQueue.main.async { [weak self] in self?.syncPerimeterIfActive() } }
  func binding<V>(_ keyPath: KeyPath<MissionStore, V>, set: @escaping @MainActor @Sendable (V) -> Void) -> Binding<V> { Binding(get: { self[keyPath: keyPath] }, set: set) }
  func nowHHMM() -> String { Self.hhmmFmt.string(from: Date()) }
  func showToast(_ text: String) { toastMessage = text; toastClearTask?.cancel(); toastClearTask = Task { try? await Task.sleep(nanoseconds: StageTiming.toastNanos); if !Task.isCancelled { toastMessage = nil } } }
  func start() {
    guard !hasStarted else { return }; hasStarted = true; hasShutDown = false
    captureService.start(); digestService.start(); transcriptService.start(); shelfService.start()
    appCardService.isScanningAllowed = (viewMode == .spatial); appCardService.start(); refreshAvailableDisplays()
    if screenParamsObserver == nil { screenParamsObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.refreshAvailableDisplays() } } }
    #if MACSTAGE_DEBUG_HARNESS
    startDebugCommandWatcher()
    #endif
    installRibbonShortcutMonitors(); installSystemAppearanceObserver()
    if terminateObserver == nil { terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.shutdown() } } }
    initialLoadTask?.cancel(); initialLoadTask = Task { [weak self] in await self?.loadInitialNativeStateAsync() }
  }
  func shutdown() {
    guard !hasShutDown else { return }; hasShutDown = true; hasStarted = false; coldLaunchAdoptPid = 0
    [initialLoadTask, pollTask, monitorSleepTask, ipcWatcherTask, spatialPersistTask, toastClearTask, focusUsageSaveTask, coldLaunchAdoptTask].forEach { $0?.cancel() }
    (initialLoadTask, pollTask, monitorSleepTask, ipcWatcherTask, spatialPersistTask, toastClearTask, focusUsageSaveTask, coldLaunchAdoptTask) = (nil, nil, nil, nil, nil, nil, nil, nil)
    monitorWakeWorkspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; monitorWakeWorkspaceObservers.removeAll()
    (monitorWakeDefaultObservers + [screenParamsObserver, terminateObserver, deminiaturizeObserver, spatialPeekActivateObserver].compactMap { $0 }).forEach { NotificationCenter.default.removeObserver($0) }
    monitorWakeDefaultObservers.removeAll(); (screenParamsObserver, terminateObserver, deminiaturizeObserver, spatialPeekActivateObserver) = (nil, nil, nil, nil)
    removeRibbonShortcutMonitors(); removeSystemAppearanceObserver(); restoreSystemAppearanceOnExitIfNeeded(); tilingEngine.flushPersistedCapabilitiesIfNeeded(); perimeterStage.shutdown(waitTimeoutSeconds: 1.2)
    stopNotificationTakeoverAndPurge(); captureService.stop(); digestService.stop(); transcriptService.stop(); appCardService.stop(); shelfService.stop(); storage.close()
  }
  func installDeminiaturizeObserverIfNeeded(for window: NSWindow) {
    if let o = deminiaturizeObserver { NotificationCenter.default.removeObserver(o) }
    deminiaturizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in Task { @MainActor [weak self] in guard let self, let s = self.pendingDeminiaturizeMode else { return }; self.pendingDeminiaturizeMode = nil; self.setViewMode(s) } }
  }
  private func loadInitialNativeStateAsync() async {
    let db = storage, sys = systemService, tel = telemetryService
    let boot = await Task.detached(priority: .userInitiated) {
      let s = db.loadStartupSnapshot(), apps = sys.listRunningApps(), ag = sys.discoverAllAgents(runningApps: apps)
      let opt: [String: String] = [BundleID.chrome, BundleID.magpie, BundleID.flclash].reduce(into: [:]) { a, b in if let p = AppBundleLocator.appPath(bundleId: b) { a[b] = p } }
      return (s, apps, ag, sys.listInstalledApps(), sys.listDownloads(limit: 20), opt, SystemDockReader.isSystemDockAutoHidden())
    }.value
    guard !Task.isCancelled, !hasShutDown else { return }
    messages = boot.0.messages; todos = boot.0.todos; systemDockAutoHidden = boot.6; applyPersistedSettings(boot.0.rawSettings, installedOptionalPaths: boot.5); applyPersistedNotificationSettings(boot.0.rawSettings); startNotificationTakeoverIfNeeded()
    runningApps = boot.1; discoveredAgents = boot.2; installedApps = boot.3; downloads = boot.4; recentDownloads = boot.4
    runningAgentIds = agentRunner.runningEntityIds; appCardService.isScanningAllowed = (viewMode == .spatial); recomputeEntities()
    if (boot.0.rawSettings["spatial_v8_bento_two_rows"].flatMap { try? JSONDecoder().decode(Bool.self, from: $0) }) != true {
      spatialDisplayStyle = .nativeDigest; customCropROIs.removeAll(); spatialRects.removeAll()
      storage.saveSetting(key: "spatial_display_style", value: spatialDisplayStyle.rawValue); storage.saveSetting(key: "crop_rois", value: customCropROIs); resetSpatialLayout(silent: true); storage.saveSetting(key: "spatial_v8_bento_two_rows", value: true)
    }
    applyInitialAppearanceOnLaunch(); startNativeMonitorLoop()
    if viewMode == .stage { DispatchQueue.main.asyncAfter(deadline: .now() + StageTiming.restorePerimeterOnLaunchSeconds) { [weak self] in self?.perimeterStage.syncStageLayout(forceRetile: true) } }
    let localTel = await Task.detached(priority: .utility) { tel.collectAllLocalOnly() }.value
    guard !Task.isCancelled, !hasShutDown else { return }; applyTelemetry(localTel); await refreshTelemetry(forcePing: true, forceQuota: true)
  }
  func installMonitorWakeObservers() {
    guard monitorWakeWorkspaceObservers.isEmpty && monitorWakeDefaultObservers.isEmpty else { return }; let ws = NSWorkspace.shared.notificationCenter
    for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] { monitorWakeWorkspaceObservers.append(ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.monitorSleepTask?.cancel() } }) }
    monitorWakeWorkspaceObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { if StageActivity.isIdle { self?.monitorSleepTask?.cancel() } } })
    monitorWakeDefaultObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { if StageActivity.isIdle { self?.monitorSleepTask?.cancel() } } } })
  }
  private func startNativeMonitorLoop() {
    pollTask?.cancel(); installMonitorWakeObservers()
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { break }; StageActivity.isIdle = !NSApp.isActive && !self.perimeterStage.isActive
        let ax = DirectInputInjector.isAccessibilityTrusted(prompt: false); if self.isAccessibilityAuthorized != ax { self.isAccessibilityAuthorized = ax; self.syncNotificationMonitorState() }
        self.tilingEngine.hasBlockingModalOrSheet = self.hasBlockingModal; let sys = self.systemService
        let snap = await Task.detached(priority: .utility) { let a = sys.listRunningApps(); return (a, sys.discoverAllAgents(runningApps: a), sys.listDownloads()) }.value
        if self.runningApps != snap.0 { self.runningApps = snap.0 }; if self.discoveredAgents != snap.1 { self.discoveredAgents = snap.1 }; if self.downloads != snap.2 { self.downloads = snap.2 }
        if self.runningAgentIds != self.agentRunner.runningEntityIds { self.runningAgentIds = self.agentRunner.runningEntityIds }
        self.recomputeEntities(); self.refreshAgentTicker(); if self.perimeterStage.isActive { self.perimeterStage.keepFrontTiledAppAboveBackdrop() }
        self.telemetryTickCounter &+= 1; if self.telemetryTickCounter % (StageActivity.isIdle ? 4 : 2) == 1 { await self.refreshTelemetry(forcePing: false) }
        if self.telemetryTickCounter % 4 == 0, self.notificationTakeoverEnabled, self.isAccessibilityAuthorized, !self.isScreenAsleep, !StageActivity.isIdle { self.notificationMonitor.requestSnapshotCalibration() }
        let ns = StageActivity.sleepNanos(StageTiming.monitorLoopNanos), sleeper = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: ns) }; self.monitorSleepTask = sleeper; await sleeper.value
      }
    }
  }
  func refreshEntities() async {
    let sys = systemService; let (a, g) = await Task.detached(priority: .userInitiated) { let a = sys.listRunningApps(); return (a, sys.discoverAllAgents(runningApps: a)) }.value
    if runningApps != a { runningApps = a }; if discoveredAgents != g { discoveredAgents = g }; recomputeEntities()
  }
  func recomputeEntities() {
    let merged = EntityMerger.merge(.init(agents: discoveredAgents, runningApps: runningApps, messages: messages, runningAgentIds: runningAgentIds, windowAliases: windowAliases, lastActiveAtById: lastActiveAtById, projectRoot: projectRoot, now: Date().timeIntervalSince1970))
    lastActiveAtById = merged.lastActiveAtById; let result = merged.entities; let changed = !entities.elementsEqual(result, by: { $0.isVisuallyEquivalent(to: $1) }); if changed { entities = result }; runningEntityCount = result.filter(\.isRunning).count
    let nextBase = RibbonStrip.reconcileBaseOrder(existing: ribbonBaseOrderIds, aliveIds: result.filter { $0.windowCount > 0 && $0.pid > 0 }.map(\.id)); if ribbonBaseOrderIds != nextBase { ribbonBaseOrderIds = nextBase }
    if !entities.contains(where: { $0.id == activeEntityId }), let f = entities.first(where: { $0.windowCount > 0 && $0.pid > 0 }) ?? entities.first { activeEntityId = f.id }
    if companionHostId.isEmpty || !entities.contains(where: { $0.id == companionHostId }), let h = entities.first(where: { $0.kind == .agent }) ?? entities.first { companionHostId = h.id }
    let ticker = entities.first(where: \.isStreaming).map { "\($0.name) 正在执行本地流式任务 · 当前在线 \(runningEntityCount) 项" } ?? downloads.first.map { "最近下载：\($0.name) · 当前 \(runningEntityCount) 个在线会话/应用" } ?? "\(runningEntityCount) 个本机应用与 Agent 已就绪（纯原生单进程）"
    if latestTickerText != ticker { latestTickerText = ticker }
    let sig = result.map { "\($0.id)#\($0.windowId ?? 0)#\($0.windowCount)#\($0.isStreaming)" }.joined(separator: "|") + "#\(messages.count)"
    guard changed || viewMode == .spatial || sig != lastEntitySig else { return }; lastEntitySig = sig
    if viewMode == .spatial { ensureSpatialDefaults() }; transcriptService.updateTargets(entities: result, cliMessages: messages); appCardService.updateTargets(entities: result); syncCaptureTargets()
  }
  func openExclusiveModal(_ modal: ExclusiveModal?) {
    if agentRegistryOpen != (modal == .agentRegistry) { agentRegistryOpen = (modal == .agentRegistry) }; if commandPaletteOpen != (modal == .commandPalette) { commandPaletteOpen = (modal == .commandPalette) }
    if settingsOpen != (modal == .settings) { settingsOpen = (modal == .settings) }; if downloadsPopoverOpen != (modal == .downloads) { downloadsPopoverOpen = (modal == .downloads) }
    if notificationsPopoverOpen != (modal == .notifications) { notificationsPopoverOpen = (modal == .notifications) }
    if dockCustomizeOpen { dockCustomizeOpen = false }; if cropEditorEntityId != nil { cropEditorEntityId = nil; syncCaptureTargets() }; if modal != nil { dismissActiveNotificationBanner() }
  }
  func setAgentRegistryOpen(_ open: Bool) { open ? openExclusiveModal(.agentRegistry) : (agentRegistryOpen ? (agentRegistryOpen = false) : ()) }
  func setCommandPaletteOpen(_ open: Bool) { open ? openExclusiveModal(.commandPalette) : (commandPaletteOpen ? (commandPaletteOpen = false) : ()) }
  func setSettingsOpen(_ open: Bool) { open ? openExclusiveModal(.settings) : (settingsOpen ? (settingsOpen = false) : ()) }
  func setDownloadsPopoverOpen(_ open: Bool) { if open { openExclusiveModal(.downloads); refreshDownloads() } else if downloadsPopoverOpen { downloadsPopoverOpen = false } }
  func setNotificationsPopoverOpen(_ open: Bool) { if open { openExclusiveModal(.notifications) } else if notificationsPopoverOpen { notificationsPopoverOpen = false } }
  func refreshDownloads(limit: Int = 20) { let sys = systemService; Task.detached(priority: .utility) { [weak self] in let l = sys.listDownloads(limit: limit); await MainActor.run { [weak self] in guard let self else { return }; if self.recentDownloads != l { self.recentDownloads = l }; self.downloads = l } } }
  func openFinderFolder(_ url: URL? = nil) { if let url { NSWorkspace.shared.open(url) } else { systemService.activateApp(bundleId: BundleID.finder) } }
  func openDownloadFile(_ file: DownloadFile) { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
  func revealInFinder(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
  func addFilePathToShelf(_ path: String) { if shelfService.addFileToShelf(path: path, pin: true) != nil { showToast("已加入中转篮：\(URL(fileURLWithPath: path).lastPathComponent)") } }
}
