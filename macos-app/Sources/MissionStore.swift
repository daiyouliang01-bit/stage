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
  static let maxRetainedPersistentMapEntries = 256
  static let maxRetainedLastActiveEntries = 256

  let projectRoot = AppPaths.projectRoot
  @Published var viewMode: ViewMode = .spatial { didSet { syncNotificationBannerPanel() } }; @Published var theme: ThemeTone = .dusk { didSet { syncNotificationBannerPanel() } }; @Published var themePreference: ThemePreference = .dusk
  @Published var syncAppsWithStageTheme = true; @Published var restoreSystemThemeOnExit = true; @Published var stageBarsDynamicBackground = false
  @Published var availableDisplays: [StageDisplayDescriptor] = []; @Published var stageDisplayPreferenceKey = ""; @Published var stageDisplayPreferenceName = ""
  @Published var activeStageDisplayID: UInt32? = nil; @Published var globalShortcutsEnabled = true; @Published var lastAppearanceSyncError: String? = nil
  @Published var entities: [StageEntity] = []; @Published var activeEntityId = ""; @Published var ribbonIds: [String] = EntityID.defaultRibbon
  @Published var spatialRects: [String: SpatialRect] = [:]; @Published var spatialZOrder: [String] = []; @Published var messages: [StoredMessage] = []
  @Published var todos: [TodoTask] = [] { didSet { pendingTodoCount = todos.filter { $0.status != "done" }.count } }
  @Published var installedApps: [InstalledApp] = []; @Published var discoveredAgents: [DiscoveredAgent] = []
  @Published private(set) var runningAppBundleIds: Set<String> = []
  var runningApps: [RunningApp] = []
  @Published var shortcuts: [DockShortcutItem] = []; @Published var workbenches: [CompanionWorkbench] = []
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

  let delivery = DeliveryCoordinator()
  let telemetryState = TelemetryStoreState(), liveFeed = LiveFeedState(), agentRunner = AgentRunner(), telemetryService = TelemetryService()
  #if MACSTAGE_TESTING
  let storage = StorageService(directory: StageTestPaths.root.appendingPathComponent(UUID().uuidString))
  #else
  let storage = StorageService()
  #endif
  let captureService = LiveWindowCaptureService(), digestService = WindowDigestService(), transcriptService = SessionTranscriptService(), appCardService = AppCardService(), shelfService = ClipboardShelfService(), tilingEngine = WindowTilingEngine()
  let notificationMonitor = SystemNotificationMonitor(), notificationBannerPanel = NotificationBannerPanelController()
  let frontmostWindowCreatedWatcher = FrontmostAXWindowCreatedWatcher()
  private var _perimeterStage: PerimeterStageController?
  var perimeterStage: PerimeterStageController {
    if let existing = _perimeterStage { return existing }
    let created = PerimeterStageController(store: self)
    _perimeterStage = created
    return created
  }
  var isPerimeterStageActive: Bool { _perimeterStage?.isActive ?? false }
  lazy var systemService = SystemService(agentsConfigPath: storage.agentsConfigPath)
  var downloads: [DownloadFile] { get { telemetryState.downloads } set { if telemetryState.downloads != newValue { telemetryState.downloads = newValue } } }
  var recentDownloads: [DownloadFile] { get { telemetryState.downloads } set { downloads = newValue } }
  var gateway: GatewayStatus { get { telemetryState.gateway } set { if telemetryState.gateway != newValue { telemetryState.gateway = newValue } } }
  var widgetsTelemetry: WidgetsTelemetry { get { telemetryState.widgetsTelemetry } set { if !telemetryState.widgetsTelemetry.hasSamePayload(as: newValue) { telemetryState.widgetsTelemetry = newValue } } }
  var latestTickerText: String { get { liveFeed.latestTickerText } set { if liveFeed.latestTickerText != newValue { liveFeed.latestTickerText = newValue } } }
  var agentTickerItems: [AgentFeedItem] { get { liveFeed.agentTickerItems } set { if liveFeed.agentTickerItems != newValue { liveFeed.agentTickerItems = newValue } } }

  private(set) var runningEntityCount = 0, pendingTodoCount = 0
  var lastSendTargetId = "", clockText = "", runningAgentIds: Set<String> = [], finderSelectedPaths: [String] = [], hoveredStageEntityId: String? = nil
  var hasExplicitThemePreference = false, quotaRefreshInFlight = false, quotaRefreshPending = false, didOverrideSystemAppearance = false, hasShutDown = false
  var ribbonAnchorEntityId: String? = nil, ribbonBaseOrderIds: [String] = [], frozenFocusOrderIds: [String] = []
  var focusUsage: [String: FocusUsageStat] = MissionStore.loadFocusUsage()
  var spatialContainerWidth: Double = 1400, agentFeed = AgentActivityFeed(), notificationInbox = NotificationInbox(), configuredGatewayPort = 7890, appearanceSyncGeneration = 0
  var isNotificationBannerHovered = false, isScreenAsleep = false, notificationBannerDismissTask: Task<Void, Never>?, notificationSleepObservers: [NSObjectProtocol] = []
  var lastManualFocusSelectAt: Date = .distantPast, lastFocusOrderRefreshAt: Date = .distantPast, suppressSystemThemeObserverUntil: Date = .distantPast
  var pendingDeminiaturizeMode: ViewMode? = nil, originalSystemDarkMode: Bool? = nil, coldLaunchAdoptPid: pid_t = 0
  var cachedRibbonViewportKey = "", cachedRibbonOrderedKey = "", cachedRibbonViewport: RibbonStrip.Viewport?, cachedRibbonOrdered: [StageEntity] = []
  var ipcWatcherTask: Task<Void, Never>?, spatialPersistTask: Task<Void, Never>?, focusUsageSaveTask: Task<Void, Never>?, coldLaunchAdoptTask: Task<Void, Never>?, windowReplacementTask: Task<Void, Never>?
  var coldLaunchCoalescer = ActivationCoalescer<pid_t>(windowSeconds: 0.050)
  var spatialPeekActivateObserver: NSObjectProtocol?, systemThemeObserver: NSObjectProtocol?, ribbonGlobalKeyMonitor: Any?, ribbonLocalKeyMonitor: Any?
  private var transientPopoverIds: Set<UUID> = []
  private var initialLoadTask: Task<Void, Never>?, pollTask: Task<Void, Never>?, monitorSleepTask: Task<Void, Never>?, toastClearTask: Task<Void, Never>?
  private var lastActiveAtById: [String: Double] = [:], lastEntitySig = "", telemetryTickCounter = 0, hasStarted = false, entityRefreshGeneration: UInt64 = 0, ephemeralPruneCounter = 0
  private var perimeterSyncScheduled = false, perimeterSyncCoalescer = ActivationCoalescer<Bool>(windowSeconds: 0.016), perimeterSyncDeferredWork: DispatchWorkItem?
  private var monitorWakeCoalescer = ActivationCoalescer<UInt8>(windowSeconds: 0.060), monitorWakeDeferredWork: DispatchWorkItem?
  private var windowCreatedFollowUpWork: DispatchWorkItem?
  private var entityMergeCache = EntityMerger.MergeCache()
  private var windowOwners = EntityMerger.WindowOwners()
  private var observedWindows: [String: StageEntity]?

  func latestWindow(for entity: StageEntity) -> StageEntity? {
    let candidate: StageEntity?
    if let observedWindows { candidate = observedWindows[entity.id] }
    else { candidate = entities.first { $0.id == entity.id } }
    guard let candidate, candidate.pid == entity.pid, candidate.windowId == entity.windowId,
          candidate.bundleId == entity.bundleId else { return nil }
    return candidate
  }
  private var monitorWakeWorkspaceObservers: [NSObjectProtocol] = [], monitorWakeDefaultObservers: [NSObjectProtocol] = []
  private var systemSleepWorkspaceObservers: [NSObjectProtocol] = [], systemSleepDistributedObservers: [NSObjectProtocol] = []
  private var screenParamsObserver: NSObjectProtocol?; private var terminateObserver: NSObjectProtocol?, deminiaturizeObserver: NSObjectProtocol?
  private static let hhmmFmt: DateFormatter = { let df = DateFormatter(); df.dateFormat = "HH:mm"; return df }()

  var hasBlockingModal: Bool { cropEditorEntityId != nil || agentRegistryOpen || commandPaletteOpen || settingsOpen || dockCustomizeOpen || downloadsPopoverOpen || notificationsPopoverOpen || !transientPopoverIds.isEmpty }
  var unreadNotificationCount: Int { notificationInbox.unreadCount }
  var shouldShowRightDrawerNow: Bool { todosOpen || activeWorkbenchId != nil || (viewMode == .stage && ribbonMaxColumns == 1 && focusRightShelfOpen) }
  var monitorWakeObserverCount: Int { monitorWakeWorkspaceObservers.count + monitorWakeDefaultObservers.count }
  var hasScreenParamsObserver: Bool { screenParamsObserver != nil }

  nonisolated static func isEphemeralEntityId(_ id: String) -> Bool {
    id.contains("#win-") || id.contains("#pid-") || id.hasPrefix("app-pid-") || id.hasPrefix("app-unknown-")
  }

  init() {
    tilingEngine.setCapabilityStorage(storage)
    tilingEngine.onRecoveryProblem = { [weak self] text in self?.showToast(text) }
    seedInitialWorkbenches()
    seedDefaultShortcuts(includeInstalledOptional: false)
  }

  func registerTransientPopover(_ id: UUID) {
    let hadBlocking = hasBlockingModal
    guard transientPopoverIds.insert(id).inserted else { return }
    let nowBlocking = hasBlockingModal
    tilingEngine.hasBlockingModalOrSheet = nowBlocking
    if hadBlocking != nowBlocking { schedulePerimeterSync(); syncNotificationBannerPanel() }
  }
  func unregisterTransientPopover(_ id: UUID) {
    let hadBlocking = hasBlockingModal
    guard transientPopoverIds.remove(id) != nil else { return }
    let nowBlocking = hasBlockingModal
    tilingEngine.hasBlockingModalOrSheet = nowBlocking
    if hadBlocking != nowBlocking { schedulePerimeterSync(); syncNotificationBannerPanel() }
  }
  func dismissModalIfActive(_ modal: ExclusiveModal) {
    switch modal {
    case .agentRegistry: if agentRegistryOpen { agentRegistryOpen = false }
    case .commandPalette: if commandPaletteOpen { commandPaletteOpen = false }
    case .settings: if settingsOpen { settingsOpen = false }
    case .downloads: if downloadsPopoverOpen { downloadsPopoverOpen = false }
    case .notifications: if notificationsPopoverOpen { notificationsPopoverOpen = false }
    }
  }

  private func schedulePerimeterSync() {
    guard viewMode == .stage || isPerimeterStageActive, !perimeterSyncScheduled else { return }
    perimeterSyncScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.hasShutDown else { return }
      self.perimeterSyncScheduled = false
      self.dispatchCoalescedPerimeterSync()
    }
  }
  private func dispatchCoalescedPerimeterSync() {
    let now = ProcessInfo.processInfo.systemUptime
    switch perimeterSyncCoalescer.submit(true, now: now) {
    case .executeNow:
      perimeterSyncDeferredWork?.cancel(); perimeterSyncDeferredWork = nil
      syncPerimeterIfActive()
    case .deferUntil(let deadline):
      guard perimeterSyncDeferredWork == nil else { return }
      let delay = max(0.001, deadline - now)
      let work = DispatchWorkItem { [weak self] in
        guard let self, !self.hasShutDown else { return }
        self.perimeterSyncDeferredWork = nil
        if self.perimeterSyncCoalescer.flushIfDue(now: max(deadline, ProcessInfo.processInfo.systemUptime)) != nil {
          self.syncPerimeterIfActive()
        }
      }
      perimeterSyncDeferredWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }
  private func requestCoalescedMonitorWake() {
    let now = ProcessInfo.processInfo.systemUptime
    switch monitorWakeCoalescer.submit(1, now: now) {
    case .executeNow:
      monitorWakeDeferredWork?.cancel(); monitorWakeDeferredWork = nil
      monitorSleepTask?.cancel()
    case .deferUntil(let deadline):
      guard monitorWakeDeferredWork == nil else { return }
      let delay = max(0.001, deadline - now)
      let work = DispatchWorkItem { [weak self] in
        guard let self, !self.hasShutDown else { return }
        self.monitorWakeDeferredWork = nil
        if self.monitorWakeCoalescer.flushIfDue(now: max(deadline, ProcessInfo.processInfo.systemUptime)) != nil {
          self.monitorSleepTask?.cancel()
        }
      }
      monitorWakeDeferredWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }
  func binding<V>(_ keyPath: KeyPath<MissionStore, V>, set: @escaping @MainActor @Sendable (V) -> Void) -> Binding<V> { Binding(get: { self[keyPath: keyPath] }, set: set) }
  func nowHHMM() -> String { Self.hhmmFmt.string(from: Date()) }
  func showToast(_ text: String) {
    guard !hasShutDown else { return }
    if toastMessage != text { toastMessage = text }
    toastClearTask?.cancel()
    toastClearTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: StageTiming.toastNanos)
      guard !Task.isCancelled, let self, !self.hasShutDown else { return }
      if self.toastMessage != nil { self.toastMessage = nil }
    }
  }
  func installSystemSleepObservers() {
    guard systemSleepWorkspaceObservers.isEmpty && systemSleepDistributedObservers.isEmpty else { return }
    let ws = NSWorkspace.shared.notificationCenter
    let wsSpecs: [(NSNotification.Name, Bool)] = [
      (NSWorkspace.screensDidSleepNotification, true),
      (NSWorkspace.willSleepNotification, true),
      (NSWorkspace.sessionDidResignActiveNotification, true),
      (NSWorkspace.screensDidWakeNotification, false),
      (NSWorkspace.didWakeNotification, false),
      (NSWorkspace.sessionDidBecomeActiveNotification, false),
    ]
    systemSleepWorkspaceObservers = wsSpecs.map { name, asleep in
      ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.handleSystemSleepStateChanged(asleep: asleep) }
      }
    }
    let dnc = DistributedNotificationCenter.default()
    let distSpecs: [(String, Bool)] = [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)]
    systemSleepDistributedObservers = distSpecs.map { name, asleep in
      dnc.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.handleSystemSleepStateChanged(asleep: asleep) }
      }
    }
  }
  private func removeSystemSleepObservers() {
    let ws = NSWorkspace.shared.notificationCenter
    systemSleepWorkspaceObservers.forEach { ws.removeObserver($0) }; systemSleepWorkspaceObservers.removeAll()
    let dnc = DistributedNotificationCenter.default()
    systemSleepDistributedObservers.forEach { dnc.removeObserver($0) }; systemSleepDistributedObservers.removeAll()
  }
  private func handleSystemSleepStateChanged(asleep: Bool) {
    guard !hasShutDown else { return }
    if isScreenAsleep != asleep { isScreenAsleep = asleep }
    if asleep { delivery.cancelAll(); detachFrontmostWindowCreatedWatcher() }
    else { syncFrontmostWindowCreatedWatcher(); requestCoalescedMonitorWake() }
    syncNotificationMonitorState()
  }
  func start() {
    guard !hasStarted else { return }; hasStarted = true; hasShutDown = false
    installSystemSleepObservers()
    captureService.start(); digestService.start(); transcriptService.start(); shelfService.start()
    appCardService.isScanningAllowed = (viewMode == .spatial); appCardService.start(); refreshAvailableDisplays()
    if screenParamsObserver == nil { screenParamsObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { guard let self, !self.hasShutDown else { return }; self.refreshAvailableDisplays() } } }
    #if MACSTAGE_DEBUG_HARNESS
    startDebugCommandWatcher()
    #endif
    installRibbonShortcutMonitors(); installSystemAppearanceObserver()
    if terminateObserver == nil { terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.shutdown() } } }
    initialLoadTask?.cancel(); initialLoadTask = Task { [weak self] in await self?.loadInitialNativeStateAsync() }
  }
  func shutdown() {
    guard !hasShutDown else { return }
    delivery.cancelAll()
    hasShutDown = true; hasStarted = false; coldLaunchAdoptPid = 0
    observedWindows = nil
    windowOwners = .init()
    if spatialPersistTask != nil { storage.saveSetting(key: "spatial_geometries", value: spatialRects) }
    if focusUsageSaveTask != nil, let d = try? JSONEncoder().encode(focusUsage) { UserDefaults.standard.set(d, forKey: Self.focusUsageDefaultsKey) }
    [initialLoadTask, pollTask, monitorSleepTask, ipcWatcherTask, spatialPersistTask, toastClearTask, focusUsageSaveTask, coldLaunchAdoptTask, windowReplacementTask].forEach { $0?.cancel() }
    (initialLoadTask, pollTask, monitorSleepTask, ipcWatcherTask, spatialPersistTask, toastClearTask, focusUsageSaveTask, coldLaunchAdoptTask, windowReplacementTask) = (nil, nil, nil, nil, nil, nil, nil, nil, nil)
    transientPopoverIds.removeAll()
    perimeterSyncDeferredWork?.cancel(); perimeterSyncDeferredWork = nil; perimeterSyncScheduled = false; perimeterSyncCoalescer.reset()
    monitorWakeDeferredWork?.cancel(); monitorWakeDeferredWork = nil; monitorWakeCoalescer.reset(); coldLaunchCoalescer.reset(); entityMergeCache.reset()
    detachFrontmostWindowCreatedWatcher()
    monitorWakeWorkspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; monitorWakeWorkspaceObservers.removeAll()
    (monitorWakeDefaultObservers + [screenParamsObserver, terminateObserver, deminiaturizeObserver, spatialPeekActivateObserver].compactMap { $0 }).forEach { NotificationCenter.default.removeObserver($0) }
    monitorWakeDefaultObservers.removeAll(); (screenParamsObserver, terminateObserver, deminiaturizeObserver, spatialPeekActivateObserver) = (nil, nil, nil, nil)
    removeSystemSleepObservers(); removeRibbonShortcutMonitors(); removeSystemAppearanceObserver(); restoreSystemAppearanceOnExitIfNeeded()
    agentRunner.cancelAll()
    SharedStageBarVideoPlayer.shared.shutdown()
    tilingEngine.flushPersistedCapabilitiesIfNeeded()
    if let ps = _perimeterStage { ps.shutdown(waitTimeoutSeconds: 1.2) }
    stopNotificationTakeoverAndPurge(); captureService.stop(); digestService.stop(); transcriptService.stop(); appCardService.stop(); shelfService.stop(); storage.close()
  }
  func installDeminiaturizeObserverIfNeeded(for window: NSWindow) {
    if let o = deminiaturizeObserver { NotificationCenter.default.removeObserver(o) }
    deminiaturizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in Task { @MainActor [weak self] in guard let self, !self.hasShutDown, let s = self.pendingDeminiaturizeMode else { return }; self.pendingDeminiaturizeMode = nil; self.setViewMode(s) } }
  }
  private func syncRunningAppBundleIds() {
    let next = Set(runningApps.compactMap { let b = $0.bundleId.lowercased(); return b.isEmpty ? nil : b })
    if runningAppBundleIds != next { runningAppBundleIds = next }
  }
  private func loadInitialNativeStateAsync() async {
    let db = storage, sys = systemService, tel = telemetryService
    let boot = await Task.detached(priority: .userInitiated) {
      let s = db.loadStartupSnapshot(), apps = sys.listRunningApps(), ag = sys.discoverAllAgents(runningApps: apps)
      let opt: [String: String] = [BundleID.chrome, BundleID.magpie, BundleID.flclash].reduce(into: [:]) { a, b in if let p = AppBundleLocator.appPath(bundleId: b) { a[b] = p } }
      var validDockPaths: Set<String>? = nil
      if let rawDock = s.rawSettings["dock_launcher_apps"], let decoded = try? JSONDecoder().decode([SystemDockAppItem].self, from: rawDock) {
        let fm = FileManager.default
        validDockPaths = Set(decoded.map(\.appPath).filter { !$0.isEmpty && !$0.hasPrefix("/Volumes/") && fm.fileExists(atPath: $0) || ($0.hasPrefix("/Volumes/") && !$0.isEmpty) })
      }
      return (s, apps, ag, sys.listInstalledApps(), sys.listDownloads(limit: 20), opt, SystemDockReader.isSystemDockAutoHidden(), validDockPaths)
    }.value
    guard !Task.isCancelled, !hasShutDown else { return }
    messages = boot.0.messages; todos = boot.0.todos; systemDockAutoHidden = boot.6; applyPersistedSettings(boot.0.rawSettings, installedOptionalPaths: boot.5, validDockAppPaths: boot.7); applyPersistedNotificationSettings(boot.0.rawSettings); startNotificationTakeoverIfNeeded()
    runningApps = boot.1; syncRunningAppBundleIds(); discoveredAgents = boot.2; installedApps = boot.3; downloads = boot.4
    runningAgentIds = agentRunner.runningEntityIds; appCardService.isScanningAllowed = (viewMode == .spatial); recomputeEntities()
    if (boot.0.rawSettings["spatial_v8_bento_two_rows"].flatMap { try? JSONDecoder().decode(Bool.self, from: $0) }) != true {
      spatialDisplayStyle = .nativeDigest; customCropROIs.removeAll(); spatialRects.removeAll()
      storage.saveSetting(key: "spatial_display_style", value: spatialDisplayStyle.rawValue); storage.saveSetting(key: "crop_rois", value: customCropROIs); resetSpatialLayout(silent: true); storage.saveSetting(key: "spatial_v8_bento_two_rows", value: true)
    }
    if storage.isDegradedInMemoryMode() { showToast("数据库暂时不可写，当前更改仅保存在内存中") }
    applyInitialAppearanceOnLaunch(); startNativeMonitorLoop()
    if viewMode == .stage {
      tilingEngine.waitOrScheduleAfterInitialRecovery { [weak self] in
        guard let self, !self.hasShutDown, self.viewMode == .stage else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + StageTiming.restorePerimeterOnLaunchSeconds) { [weak self] in
          guard let self, !self.hasShutDown, self.viewMode == .stage else { return }
          self.perimeterStage.syncStageLayout(forceRetile: true)
        }
      }
    }
    let localTel = await Task.detached(priority: .utility) { tel.collectAllLocalOnly() }.value
    guard !Task.isCancelled, !hasShutDown else { return }; applyTelemetry(localTel); await refreshTelemetry(forcePing: true, forceQuota: true)
  }
  func detachFrontmostWindowCreatedWatcher() {
    windowCreatedFollowUpWork?.cancel(); windowCreatedFollowUpWork = nil
    frontmostWindowCreatedWatcher.detach()
  }
  func syncFrontmostWindowCreatedWatcher(frontApp: NSRunningApplication? = NSWorkspace.shared.frontmostApplication) {
    guard !hasShutDown, viewMode == .stage, isPerimeterStageActive, !isScreenAsleep, !hasBlockingModal, isAccessibilityAuthorized else {
      detachFrontmostWindowCreatedWatcher()
      return
    }
    guard let app = frontApp,
          app.activationPolicy == .regular,
          !app.isTerminated,
          app.processIdentifier > 0,
          app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
          !isTransientSystemOverlayBundleId(app.bundleIdentifier ?? "") else {
      detachFrontmostWindowCreatedWatcher()
      return
    }
    frontmostWindowCreatedWatcher.attach(pid: app.processIdentifier) { [weak self] pid, wid in
      self?.handleFrontmostAXWindowCreated(pid: pid, windowId: wid)
    }
  }
  private func handleFrontmostAXWindowCreated(pid: pid_t, windowId: CGWindowID?) {
    guard !hasShutDown, viewMode == .stage, isPerimeterStageActive, !isScreenAsleep, !hasBlockingModal else {
      detachFrontmostWindowCreatedWatcher()
      return
    }
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
    AXWindowGateway.invalidateSnapshotCache()
    windowCreatedFollowUpWork?.cancel(); windowCreatedFollowUpWork = nil
    let alreadyMapped: Bool
    if let wid = windowId, wid > 0 {
      alreadyMapped = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true).contains { $0.wid == wid && $0.pid == pid && $0.alpha > 0.01 }
    } else {
      alreadyMapped = false
    }
    perimeterStage.keepFrontTiledAppAboveBackdrop()
    guard !alreadyMapped else { return }
    let work = DispatchWorkItem { [weak self] in
      guard let self, !self.hasShutDown, self.viewMode == .stage, self.isPerimeterStageActive, !self.isScreenAsleep, !self.hasBlockingModal else { return }
      self.windowCreatedFollowUpWork = nil
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
      AXWindowGateway.invalidateSnapshotCache()
      self.perimeterStage.keepFrontTiledAppAboveBackdrop()
    }
    windowCreatedFollowUpWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.060, execute: work)
  }
  func installMonitorWakeObservers() {
    guard monitorWakeWorkspaceObservers.isEmpty && monitorWakeDefaultObservers.isEmpty else { return }; let ws = NSWorkspace.shared.notificationCenter
    monitorWakeWorkspaceObservers.append(ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.requestCoalescedMonitorWake() } })
    monitorWakeWorkspaceObservers.append(ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
      MainActor.assumeIsolated {
        guard let self, !self.hasShutDown else { return }
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
          let deadPid = app.processIdentifier
          if deadPid > 0 {
            self.windowOwners.forget(pid: Int(deadPid))
            self.tilingEngine.handleProcessTerminated(pid: deadPid)
          }
          if deadPid == self.frontmostWindowCreatedWatcher.currentObservedPid {
            self.detachFrontmostWindowCreatedWatcher()
          }
        }
        self.requestCoalescedMonitorWake()
      }
    })
    monitorWakeWorkspaceObservers.append(ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
      MainActor.assumeIsolated {
        guard let self, !self.hasShutDown else { return }
        let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication) ?? NSWorkspace.shared.frontmostApplication
        self.syncFrontmostWindowCreatedWatcher(frontApp: app)
        if StageActivity.isIdle { self.requestCoalescedMonitorWake() }
      }
    })
    monitorWakeDefaultObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        MainActor.assumeIsolated { guard let self, !self.hasShutDown else { return }; if StageActivity.isIdle { self.requestCoalescedMonitorWake() } }
      }
    })
  }
  private func startNativeMonitorLoop() {
    pollTask?.cancel(); monitorSleepTask?.cancel(); monitorSleepTask = nil
    installMonitorWakeObservers()
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, !self.hasShutDown else { break }
        StageActivity.isIdle = !NSApp.isActive && !self.isPerimeterStageActive
        let ax = DirectInputInjector.isAccessibilityTrusted(prompt: false)
        if self.isAccessibilityAuthorized != ax {
          let becameAuthorized = !self.isAccessibilityAuthorized && ax
          self.isAccessibilityAuthorized = ax
          self.syncNotificationMonitorState()
          if becameAuthorized { self.tilingEngine.retryPendingJournalRecoveryIfNeeded() }
        }
        self.tilingEngine.hasBlockingModalOrSheet = self.hasBlockingModal; let sys = self.systemService
        let stageWindows = self.tilingEngine.windowStatuses
        let prevApps = self.runningApps, shouldScanSecondary = (self.telemetryTickCounter % 3 == 0) || self.discoveredAgents.isEmpty
        self.entityRefreshGeneration &+= 1; let gen = self.entityRefreshGeneration
        let snap = await Task.detached(priority: .utility) { () -> ([RunningApp], [DiscoveredAgent]?, [DownloadFile]?) in
          let a = sys.listRunningApps(stageWindows: stageWindows)
          let ag: [DiscoveredAgent]? = (shouldScanSecondary || a != prevApps) ? sys.discoverAllAgents(runningApps: a) : nil
          let dl: [DownloadFile]? = shouldScanSecondary ? sys.listDownloads() : nil
          return (a, ag, dl)
        }.value
        guard !Task.isCancelled, !self.hasShutDown else { break }
        if gen == self.entityRefreshGeneration {
          if self.runningApps != snap.0 { self.runningApps = snap.0; self.syncRunningAppBundleIds() }
          if let ag = snap.1, self.discoveredAgents != ag { self.discoveredAgents = ag }
        }
        if let dl = snap.2, self.downloads != dl { self.downloads = dl }
        if self.runningAgentIds != self.agentRunner.runningEntityIds { self.runningAgentIds = self.agentRunner.runningEntityIds }
        self.recomputeEntities(); self.refreshAgentTicker(); if self.isPerimeterStageActive { self.perimeterStage.keepFrontTiledAppAboveBackdrop() }; self.syncFrontmostWindowCreatedWatcher()
        self.telemetryTickCounter &+= 1
        if self.telemetryTickCounter % (StageActivity.isIdle ? 6 : 4) == 1, !self.isScreenAsleep { await self.refreshTelemetry(forcePing: false) }
        guard !Task.isCancelled, !self.hasShutDown else { break }
        if self.telemetryTickCounter % 4 == 0, self.notificationTakeoverEnabled, self.isAccessibilityAuthorized, !self.isScreenAsleep, !StageActivity.isIdle { self.notificationMonitor.requestSnapshotCalibration() }
        let ns = StageActivity.sleepNanos(StageTiming.monitorLoopNanos), sleeper = Task<Void, Never> { _ = try? await Task.sleep(nanoseconds: ns) }; self.monitorSleepTask = sleeper; await sleeper.value
      }
    }
  }
  func refreshEntities() async {
    guard !hasShutDown else { return }
    AXWindowGateway.invalidateSnapshotCache()
    entityRefreshGeneration &+= 1; let gen = entityRefreshGeneration
    let sys = systemService
    let stageWindows = tilingEngine.windowStatuses
    let (a, g) = await Task.detached(priority: .userInitiated) { let a = sys.listRunningApps(stageWindows: stageWindows); return (a, sys.discoverAllAgents(runningApps: a)) }.value
    guard !Task.isCancelled, !hasShutDown, gen == entityRefreshGeneration else { return }
    if runningApps != a { runningApps = a; syncRunningAppBundleIds() }
    if discoveredAgents != g { discoveredAgents = g }
    recomputeEntities()
  }
  private func pruneEphemeralEntityMapsIfNeeded(aliveIds: Set<String>) {
    if lastActiveAtById.count > Self.maxRetainedLastActiveEntries || lastActiveAtById.keys.contains(where: { Self.isEphemeralEntityId($0) && !aliveIds.contains($0) }) {
      var filtered = lastActiveAtById.filter { aliveIds.contains($0.key) || !Self.isEphemeralEntityId($0.key) }
      if filtered.count > Self.maxRetainedLastActiveEntries {
        let keep = filtered.sorted { $0.value > $1.value }.prefix(Self.maxRetainedLastActiveEntries)
        filtered = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
      }
      if filtered != lastActiveAtById { lastActiveAtById = filtered }
    }
    ephemeralPruneCounter &+= 1
    guard ephemeralPruneCounter % 20 == 1 else { return }
    let cleanZ = Array(spatialZOrder.filter { aliveIds.contains($0) || !Self.isEphemeralEntityId($0) }.suffix(Self.maxRetainedPersistentMapEntries))
    if cleanZ != spatialZOrder { spatialZOrder = cleanZ }
    let cleanCol = spatialCollapsedIds.filter { aliveIds.contains($0) || !Self.isEphemeralEntityId($0) }
    if cleanCol != spatialCollapsedIds { spatialCollapsedIds = cleanCol }
    let cleanLive = spatialLiveOverrideIds.filter { aliveIds.contains($0) || !Self.isEphemeralEntityId($0) }
    if cleanLive != spatialLiveOverrideIds { spatialLiveOverrideIds = cleanLive }
    let cleanDig = spatialDigestOverrideIds.filter { aliveIds.contains($0) || !Self.isEphemeralEntityId($0) }
    if cleanDig != spatialDigestOverrideIds { spatialDigestOverrideIds = cleanDig }

    func pruneMap<V>(_ map: inout [String: V], key: String) {
      var next = map.filter { aliveIds.contains($0.key) || !Self.isEphemeralEntityId($0.key) }
      if next.count > Self.maxRetainedPersistentMapEntries {
        let sortedKeys = next.keys.sorted { (aliveIds.contains($0) ? 1 : 0, lastActiveAtById[$0] ?? 0, $0) > (aliveIds.contains($1) ? 1 : 0, lastActiveAtById[$1] ?? 0, $1) }
        let keep = Set(sortedKeys.prefix(Self.maxRetainedPersistentMapEntries))
        next = next.filter { keep.contains($0.key) }
      }
      if next.count != map.count {
        map = next
        if let enc = map as? [String: SpatialRect] { storage.saveSetting(key: key, value: enc) }
        else if let enc = map as? [String: CropROI] { storage.saveSetting(key: key, value: enc) }
        else if let enc = map as? [String: SendKeyStyle] { storage.saveSetting(key: key, value: enc) }
        else if let enc = map as? [String: String] { storage.saveSetting(key: key, value: enc) }
      }
    }
    pruneMap(&spatialRects, key: "spatial_geometries")
    pruneMap(&customCropROIs, key: "crop_rois")
    pruneMap(&sendKeyStyles, key: "send_key_styles")
    pruneMap(&windowAliases, key: "window_aliases")
    pruneMap(&quotaProviderBindings, key: "quota_provider_bindings")
    let cleanPinned = ribbonPinnedIds.filter { aliveIds.contains($0) || !Self.isEphemeralEntityId($0) }
    if cleanPinned != ribbonPinnedIds {
      ribbonPinnedIds = Array(cleanPinned.prefix(Self.maxRetainedPersistentMapEntries))
      storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    }
  }
  func recomputeEntities() {
    let (merged, cacheHit) = EntityMerger.mergeIncremental(.init(agents: discoveredAgents, runningApps: runningApps, messages: messages, runningAgentIds: runningAgentIds, windowAliases: windowAliases, lastActiveAtById: lastActiveAtById, projectRoot: projectRoot, now: Date().timeIntervalSince1970, windowOwners: windowOwners), cache: &entityMergeCache)
    lastActiveAtById = merged.lastActiveAtById; let result = merged.entities
    if !cacheHit || observedWindows == nil {
      windowOwners.observe(result)
      observedWindows = Dictionary(result.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    let changed = cacheHit ? (entities.count != result.count) : !entities.elementsEqual(result, by: { $0.isVisuallyEquivalent(to: $1) })
    if changed { entities = result }
    if !cacheHit || changed || runningEntityCount == 0 { runningEntityCount = result.filter(\.isRunning).count }
    let ticker = entities.first(where: \.isStreaming).map { "\($0.name) 正在执行本地流式任务 · 当前在线 \(runningEntityCount) 项" } ?? downloads.first.map { "最近下载：\($0.name) · 当前 \(runningEntityCount) 个在线会话/应用" } ?? "\(runningEntityCount) 个本机应用与 Agent 已就绪（纯原生单进程）"
    if latestTickerText != ticker { latestTickerText = ticker }
    if changed || ephemeralPruneCounter == 0 { pruneEphemeralEntityMapsIfNeeded(aliveIds: Set(result.map(\.id))) }
    if cacheHit && !changed && viewMode != .spatial && !lastEntitySig.isEmpty && (activeEntityId.isEmpty || entities.contains(where: { $0.id == activeEntityId })) && !companionHostId.isEmpty { return }
    let nextBase = RibbonStrip.reconcileBaseOrder(existing: ribbonBaseOrderIds, aliveIds: result.filter { $0.windowCount > 0 && $0.pid > 0 }.map(\.id)); if ribbonBaseOrderIds != nextBase { ribbonBaseOrderIds = nextBase }
    if !entities.contains(where: { $0.id == activeEntityId }), let f = entities.first(where: { $0.windowCount > 0 && $0.pid > 0 }) ?? entities.first { if activeEntityId != f.id { activeEntityId = f.id } }
    if companionHostId.isEmpty || !entities.contains(where: { $0.id == companionHostId }), let h = entities.first(where: { $0.kind == .agent }) ?? entities.first { if companionHostId != h.id { companionHostId = h.id } }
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
  func setAgentRegistryOpen(_ open: Bool) { open ? openExclusiveModal(.agentRegistry) : dismissModalIfActive(.agentRegistry) }
  func setCommandPaletteOpen(_ open: Bool) { open ? openExclusiveModal(.commandPalette) : dismissModalIfActive(.commandPalette) }
  func setSettingsOpen(_ open: Bool) { open ? openExclusiveModal(.settings) : dismissModalIfActive(.settings) }
  func setDownloadsPopoverOpen(_ open: Bool) { if open { openExclusiveModal(.downloads); refreshDownloads() } else { dismissModalIfActive(.downloads) } }
  func setNotificationsPopoverOpen(_ open: Bool) { if open { openExclusiveModal(.notifications) } else { dismissModalIfActive(.notifications) } }
  func refreshDownloads(limit: Int = 20) {
    let sys = systemService
    Task.detached(priority: .utility) { [weak self] in
      let l = sys.listDownloads(limit: limit)
      await MainActor.run { [weak self] in
        guard let self, !self.hasShutDown else { return }
        self.downloads = l
      }
    }
  }
  func openFinderFolder(_ url: URL? = nil) { if let url { NSWorkspace.shared.open(url) } else { systemService.activateApp(bundleId: BundleID.finder) } }
  func openDownloadFile(_ file: DownloadFile) { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
  func revealInFinder(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
  func addFilePathToShelf(_ path: String) { if shelfService.addFileToShelf(path: path, pin: true) != nil { showToast("已加入中转篮：\(URL(fileURLWithPath: path).lastPathComponent)") } }
}
