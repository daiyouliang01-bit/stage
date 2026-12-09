@preconcurrency import ApplicationServices
import Cocoa
import SwiftUI

private func _dispatchComputeBackdropZOrderAction(
  stack: [ZOrderWindowEntry], backdropWindowId: Int, targetWindowIds: [Int], stageBounds: CGRect?
) -> BackdropZOrderAction {
  computeBackdropZOrderAction(stack: stack, backdropWindowId: backdropWindowId, targetWindowIds: targetWindowIds, stageBounds: stageBounds)
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
  private let allowsKey: Bool
  required init(rootView: Content) { allowsKey = false; super.init(rootView: rootView) }
  init(rootView: Content, allowsKey: Bool) { self.allowsKey = allowsKey; super.init(rootView: rootView) }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  override var needsPanelToBecomeKey: Bool { allowsKey }
}
private final class StageFloatingPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  init(contentRect: NSRect, allowImmediateKey: Bool = false) {
    super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    isFloatingPanel = true; level = .floating; hidesOnDeactivate = false; becomesKeyOnlyIfNeeded = !allowImmediateKey
    backgroundColor = .clear; isOpaque = false; hasShadow = true; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    isMovableByWindowBackground = false; animationBehavior = .none
  }
}
private final class StageBackdropWindow: NSWindow {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
  init(contentRect: NSRect) {
    super.init(contentRect: contentRect, styleMask: [.borderless], backing: .buffered, defer: false)
    identifier = NSUserInterfaceItemIdentifier("MacStageMainBackdrop"); level = .normal; hidesOnDeactivate = false
    backgroundColor = NSColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1); isOpaque = true; hasShadow = false
    collectionBehavior = [.canJoinAllSpaces]; isMovableByWindowBackground = false; animationBehavior = .none
  }
}

@MainActor
final class PerimeterStageController: ObservableObject {
  private struct PopupClampRecord { var firstSeenAt: CFAbsoluteTime; var lastSize: CGSize; var attempts: Int; var lastAttemptAt: CFAbsoluteTime }

  private unowned let store: MissionStore
  @Published private(set) var isActive = false
  @Published var activeWellRectsInBackdrop: [CGRect] = []
  @Published var activeWellRectsInTopBar: [CGRect] = []
  @Published var wellEntityIds: [String] = []
  @Published var pendingWellIds: Set<String> = []
  @Published var veilWellRects: [CGRect] = []
  @Published var veilWellEntityIds: [String] = []
  @Published var isToastVisible = false
  @Published var isModalVisible = false
  @Published var isCenterFallbackVisible = false
  private(set) var lastRibbonSlotRect: CGRect = .zero
  private(set) var autoAdoptedCount: Int = 0
  var adoptionCount: Int { autoAdoptedCount }
  private(set) var lastAdoptedEntityId: String? = nil
  private(set) var activeColumnIndex: Int? = nil

  private var tiledPids: Set<pid_t> = [], tiledAppPathPrefixes: [String] = [], tiledOwnerNames: Set<String> = [], tiledBundleIds: Set<String> = []
  private var cachedRelatedPids: Set<pid_t> = [], relatedPidsDirty = true, isScreenAsleep = false
  private var handledPopupWindowIds: Set<Int> = [], popupClampRecords: [Int: PopupClampRecord] = [:]
  private var inFlightPopupWids: Set<Int> = [], handledOffScreenAXPopupKeys: Set<String> = []
  private var topBarYieldedForPopup = false, bottomBarYieldedForPopup = false, childWindowWatchTask: Task<Void, Never>?
  private var lastStageSlotRect: NSRect = .zero, lastTiledWellRects: [NSRect] = [], lastTiledEntityRectById: [String: NSRect] = [:]
  private var lastTiledColumnWidths: [CGFloat] = [], lastTiledEntityIds: Set<String> = [], lastLayoutSignature = "", lastRibbonFitNote = ""
  private var lastTiledColumnCount: Int?, pinnedStageScreen: NSScreen?, pinnedStageDisplayID: CGDirectDisplayID?
  private var backdropWindow: StageBackdropWindow?
  private var transitionVeilPanel, topPanel, toastPanel, rightDrawerPanel, ribbonScrollPanel, centerCliPanel, modalOverlayPanel: StageFloatingPanel?
  private var veilGeneration = 0, veilDismissStartedGen = -1, wheelAccumDelta: CGFloat = 0
  private var lastWheelStepAt: CFAbsoluteTime = 0, lastAXPopupScanAt: CFAbsoluteTime = 0, isRescuingAXPopups = false, lastSandwichedHealAt: CFAbsoluteTime = 0
  private var lastProgrammaticSwitchAt: CFAbsoluteTime = 0, lastExternalAdoptionAt: CFAbsoluteTime = 0
  private var lastWindowReplacementAt: CFAbsoluteTime = 0, lastOutOfSlotHealAt: CFAbsoluteTime = 0
  private var outOfSlotHealCountForSig = 0, outOfSlotHealSig = ""

  nonisolated(unsafe) private var screenParamsObserver: NSObjectProtocol?
  nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
  nonisolated(unsafe) private var ribbonWheelMonitor: Any?
  private static let transitionIn: TimeInterval = 0.28, transitionOut: TimeInterval = 0.18

  deinit {
    if let obs = screenParamsObserver { NotificationCenter.default.removeObserver(obs) }
    for obs in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
    if let mon = ribbonWheelMonitor { NSEvent.removeMonitor(mon) }
  }

  // MARK: - Pure Testable Helpers (BUG-019, BUG-022, BUG-025, BUG-083, BUG-098)
  nonisolated static func computeBackdropZOrderAction(
    stack: [ZOrderWindowEntry], backdropWindowId: Int, targetWindowIds: [Int], stageBounds: CGRect?
  ) -> BackdropZOrderAction {
    _dispatchComputeBackdropZOrderAction(stack: stack, backdropWindowId: backdropWindowId, targetWindowIds: targetWindowIds, stageBounds: stageBounds)
  }
  /// Selects the representative frontmost Layer-0 window for foreground adoption (`BUG-098`).
  /// For external/cold-launched apps (`!belongsToTiledApp`), prefers the first manageable-size (`>= 160x110`)
  /// window (preferring one on `stageBounds`) so sub-manageable L0 popovers/tooltips (e.g. macOS 27 Calculator's
  /// untitled `328x101` L0 child) NEVER shadow the app's real `AXStandardWindow` into `.utility` / `.ignoreNonManageable`.
  nonisolated static func selectForegroundCGWindow(
    candidates: [(wid: Int, rect: CGRect)],
    belongsToTiledApp: Bool,
    mainWindowIds: Set<Int>,
    stageBounds: CGRect?
  ) -> (wid: Int, rect: CGRect)? {
    let valid = candidates.filter { $0.wid > 0 && StageLayout.isFiniteRect($0.rect) && $0.rect.width >= 60 && $0.rect.height >= 20 }
    guard let first = valid.first else { return nil }
    if belongsToTiledApp {
      if let real = valid.first(where: { mainWindowIds.contains($0.wid) || ($0.rect.width >= WindowCapabilities.minPopupWidth && $0.rect.height >= WindowCapabilities.minPopupHeight) }) {
        return real
      }
      return first
    }
    let manageable = valid.filter { StageLayout.isManageableWindowSize(width: $0.rect.width, height: $0.rect.height) }
    if let sq = stageBounds, let onStage = manageable.first(where: { StageLayout.isForeignWindowInStage(windowRect: $0.rect, stageBounds: sq) }) {
      return onStage
    }
    return manageable.first ?? first
  }
  /// Pure programmatic-switch grace predicate (`BUG-099b`):
  /// Stays `true` while any programmatic tiling batch is in-flight AND for `graceSeconds` after completion,
  /// preventing slow app activations (e.g. Chrome `> 850ms`) from triggering recursive auto-adoption over a newer switch.
  nonisolated static func isInProgrammaticSwitchGrace(
    now: CFAbsoluteTime, lastSwitchAt: CFAbsoluteTime, graceSeconds: TimeInterval, isTilingInFlight: Bool
  ) -> Bool {
    if isTilingInFlight { return true }
    guard now.isFinite, lastSwitchAt.isFinite, graceSeconds.isFinite, lastSwitchAt > 0, graceSeconds > 0 else { return false }
    let elapsed = now - lastSwitchAt
    return elapsed >= 0 && elapsed < graceSeconds
  }
  /// Detects when a currently tiled app destroys its initial login/splash window (`wid_old` missing from on-screen list)
  /// and creates a brand-new manageable main window (`wid_new`, e.g. QQ `320x448` login -> `820x580` main) (`BUG-101`).
  nonisolated static func detectTiledWindowReplacement(
    cgWindows: [(wid: Int, pid: pid_t, rect: CGRect)],
    tiledWindowIds: Set<Int>,
    tiledPids: Set<pid_t>,
    stageBounds: CGRect?
  ) -> (pid: pid_t, newWid: Int, newRect: CGRect)? {
    guard !tiledWindowIds.isEmpty, !tiledPids.isEmpty else { return nil }
    var aliveMainPids = Set<pid_t>()
    for w in cgWindows where tiledWindowIds.contains(w.wid) { aliveMainPids.insert(w.pid) }
    for pid in tiledPids.sorted() where pid > 0 && !aliveMainPids.contains(pid) {
      let cands = cgWindows.filter {
        $0.pid == pid && $0.wid > 0 && StageLayout.isFiniteRect($0.rect)
          && StageLayout.isManageableWindowSize(width: $0.rect.width, height: $0.rect.height)
          && (stageBounds == nil || StageLayout.isForeignWindowInStage(windowRect: $0.rect, stageBounds: stageBounds))
      }
      if let best = cands.max(by: { ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height) }) {
        return (pid, best.wid, best.rect)
      }
    }
    return nil
  }
  /// Detects when an already-tiled main window escapes outside `stageSlotQuartz` (e.g. a first-launch Electron/QQ window
  /// self-recentering 2s after boot and intruding behind `rightDrawer`) (`BUG-101`).
  nonisolated static func detectOutOfSlotMainWindow(
    cgWindows: [(wid: Int, pid: pid_t, rect: CGRect)],
    tiledWindowIds: Set<Int>,
    stageSlotQuartz: CGRect?,
    margin: CGFloat = 10
  ) -> (wid: Int, pid: pid_t, rect: CGRect)? {
    guard !tiledWindowIds.isEmpty, let slot = stageSlotQuartz, StageLayout.isFiniteRect(slot), slot.width > 0, slot.height > 0 else { return nil }
    let s = slot.standardized, m = max(4, margin)
    for w in cgWindows where tiledWindowIds.contains(w.wid) && StageLayout.isFiniteRect(w.rect) {
      let r = w.rect.standardized
      if r.width > s.width + m || r.height > s.height + m { continue }
      if r.minX < s.minX - m || r.maxX > s.maxX + m || r.minY < s.minY - m || r.maxY > s.maxY + m {
        return (w.wid, w.pid, r)
      }
    }
    return nil
  }
  nonisolated static func fallbackDisplayID(index: Int) -> UInt32 { 0xFFFF_0000 | UInt32(index & 0xFFFF) }
  nonisolated static func isSyntheticDisplayID(_ id: UInt32) -> Bool { (id & 0xFFFF_0000) == 0xFFFF_0000 }
  nonisolated static func backdropAnchorWindowID(lowestMainWid: UInt32?, lowestMainZIndex: Int?, frontPopupWid: UInt32?, frontPopupZIndex: Int?) -> UInt32? {
    switch (lowestMainWid, frontPopupWid) {
    case (nil, nil): return nil
    case (let m?, nil): return m
    case (nil, let p?): return p
    case (let m?, let p?): return (lowestMainZIndex != nil && frontPopupZIndex != nil && frontPopupZIndex! < lowestMainZIndex!) ? p : m
    }
  }
  nonisolated static func isMainWindowCandidate(
    windowId: Int?, knownMainWindowIds: Set<Int>, matchesAXIdentity: Bool,
    rect: CGRect, mainRects: [CGRect], tolerance: CGFloat = 18,
    isSheet: Bool = false, isDialogOrFloating: Bool = false
  ) -> Bool {
    if isSheet || isDialogOrFloating { return false }
    if matchesAXIdentity || (windowId.map { knownMainWindowIds.contains($0) } ?? false) { return true }
    return mainRects.contains { abs(rect.minX - $0.minX) < tolerance && abs(rect.minY - $0.minY) < tolerance && abs(rect.width - $0.width) < tolerance && abs(rect.height - $0.height) < tolerance }
  }
  nonisolated static func computePopupSafeQuartzRect(stageSlotAppKit: CGRect, stageQuartz: CGRect, primaryH: CGFloat) -> CGRect {
    let hasSlot = StageLayout.isFiniteRect(stageSlotAppKit) && stageSlotAppKit.width > 0 && stageSlotAppKit.height > 0
    let slot = hasSlot ? stageSlotAppKit.standardized : CGRect(x: stageQuartz.minX, y: 0, width: max(0, stageQuartz.width), height: max(0, stageQuartz.height))
    let topBarBotQ = hasSlot ? (primaryH - slot.maxY) : stageQuartz.minY
    let botBarTopQ = hasSlot ? (primaryH - slot.minY) : stageQuartz.maxY
    let slotH = max(0, botBarTopQ - topBarBotQ), pad: CGFloat = slotH >= 8 ? 2 : 0
    let topY = topBarBotQ + pad, botY = max(topY, botBarTopQ - pad)
    return CGRect(x: slot.minX, y: topY, width: slot.width, height: max(0, botY - topY))
  }
  nonisolated static func isPopupOutOfSafeZone(_ rect: CGRect, stage: CGRect, safe safeRect: CGRect) -> Bool {
    guard StageLayout.isFiniteRect(rect), StageLayout.isFiniteRect(safeRect) else { return true }
    let r = rect.standardized, safe = safeRect.standardized
    if r.minX < safe.minX - 3 || r.maxX > safe.maxX + 3 || r.minY < safe.minY - 3 || r.maxY > safe.maxY + 3 { return true }
    return StageLayout.isFiniteRect(stage) && !stage.standardized.contains(CGPoint(x: r.midX, y: r.midY))
  }
  nonisolated static func shouldTreatCGWindowAsPopup(
    wid: Int, mainTiledWids: Set<Int>, siblingDocumentWids: Set<Int>,
    belongsToTiledApp: Bool, isQuickLook: Bool, rect: CGRect
  ) -> Bool {
    guard wid > 0, StageLayout.isFiniteRect(rect) else { return false }
    if mainTiledWids.contains(wid) || siblingDocumentWids.contains(wid) { return false }
    guard belongsToTiledApp || isQuickLook else { return false }
    let r = rect.standardized
    return r.width >= WindowCapabilities.minPopupWidth && r.height >= WindowCapabilities.minPopupHeight
  }
  nonisolated static func reconcileHandledPopupKeys(previous: Set<String>, seen: Set<String>?, maxEntries: Int = 64) -> Set<String> {
    guard let seen, !seen.isEmpty else { return [] }
    let cap = max(1, maxEntries)
    return seen.count <= cap ? seen : Set(seen.sorted().prefix(cap))
  }

  // MARK: - Multi-Display Resolution
  static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
    (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
  }
  static func currentDisplayDescriptors(from screens: [NSScreen] = NSScreen.screens) -> [StageDisplayDescriptor] {
    var totals: [String: Int] = [:], seen: [String: Int] = [:]
    for s in screens { totals[s.localizedName, default: 0] += 1 }
    return screens.enumerated().map { idx, screen in
      let raw = screen.localizedName
      let name = (totals[raw] ?? 0) > 1 ? { seen[raw, default: 0] += 1; return "\(raw) #\(seen[raw]!)" }() : raw
      let realDid = displayID(for: screen), did = realDid ?? fallbackDisplayID(index: idx)
      let serial: UInt32 = realDid.map { CGDisplaySerialNumber($0) } ?? 0
      let hwKey = (realDid != nil && serial != 0) ? "\(CGDisplayVendorNumber(did)):\(CGDisplayModelNumber(did)):\(serial)" : ""
      return StageDisplayDescriptor(id: did, name: name, rawName: raw, hardwareKey: hwKey, widthPt: Int(round(screen.frame.width)), heightPt: Int(round(screen.frame.height)), isPrimary: idx == 0)
    }
  }
  var activeStageQuartzBounds: CGRect? {
    guard let s = pinnedStageScreen ?? backdropWindow?.screen else { return nil }
    let primaryH = NSScreen.screens.first?.frame.height ?? 900
    return CGRect(x: s.frame.minX, y: primaryH - s.frame.maxY, width: s.frame.width, height: s.frame.height)
  }
  var lastStageSlotQuartzRect: CGRect {
    guard lastStageSlotRect.width > 0, let h = NSScreen.screens.first?.frame.height else { return .zero }
    return CGRect(x: lastStageSlotRect.minX, y: h - lastStageSlotRect.maxY, width: lastStageSlotRect.width, height: lastStageSlotRect.height)
  }
  private func resolvePinnedStageScreen(mainWin: NSWindow?) -> NSScreen? {
    let screens = NSScreen.screens; guard !screens.isEmpty else { return nil }
    let targetId = StageLayout.resolveStageDisplayID(
      available: Self.currentDisplayDescriptors(from: screens), preferredKey: store.stageDisplayPreferenceKey,
      preferredNameFallback: store.stageDisplayPreferenceName, pinnedDisplayID: isActive ? pinnedStageDisplayID : nil,
      mainWindowDisplayID: Self.displayID(for: mainWin?.screen), activeMainDisplayID: Self.displayID(for: NSScreen.main)
    )
    let chosen = targetId.flatMap { tid in screens.first { Self.displayID(for: $0) == tid } } ?? mainWin?.screen ?? NSScreen.main ?? screens.first
    pinnedStageScreen = chosen; pinnedStageDisplayID = Self.displayID(for: chosen); return chosen
  }
  private func resetCrossScreenTransitionState() {
    lastLayoutSignature = ""; lastStageSlotRect = .zero; lastTiledWellRects = []; lastTiledEntityRectById = [:]
    lastTiledColumnWidths = []; lastRibbonFitNote = ""; veilGeneration &+= 1; veilDismissStartedGen = veilGeneration
    veilWellRects = []; veilWellEntityIds = []; transitionVeilPanel?.orderOut(nil); transitionVeilPanel?.alphaValue = 1
    handledPopupWindowIds = []; popupClampRecords.removeAll(); inFlightPopupWids.removeAll()
    updateBarLevelsForUnresizablePopup(yieldTop: false, yieldBottom: false, belowWid: nil)
  }
  func markProgrammaticSwitch() {
    lastProgrammaticSwitchAt = CFAbsoluteTimeGetCurrent()
  }

  func recordExternalAdoption(entityId: String) {
    autoAdoptedCount &+= 1
    lastAdoptedEntityId = entityId
    lastExternalAdoptionAt = CFAbsoluteTimeGetCurrent()
    markProgrammaticSwitch()
  }

  func relocateToPreferredScreen() {
    pinnedStageScreen = nil; pinnedStageDisplayID = nil; resetCrossScreenTransitionState()
    store.tilingEngine.updateDisplayScaleMilli(WindowTilingEngine.screenScaleMilli(NSScreen.main ?? NSScreen.screens.first))
    if isActive || store.viewMode == .stage { syncStageLayout(forceRetile: true) }
  }

  init(store: MissionStore) {
    self.store = store
    store.tilingEngine.onNativeFullScreenSkipped = { [weak store] _, name in
      store?.showToast("「\(name)」正处于 macOS 原生全屏，退出全屏后可编入舞台")
    }
    screenParamsObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.handleScreenParametersChanged() }
    }
    let wsnc = NSWorkspace.shared.notificationCenter
    workspaceObservers = [
      wsnc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
        let launchedApp = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        MainActor.assumeIsolated {
          guard let self else { return }
          self.relatedPidsDirty = true
          if self.isActive && !self.isScreenAsleep, let app = launchedApp {
            self.handleExternalLaunchNotification(app)
          }
        }
      },
      wsnc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
        if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
          AXWindowGateway.invalidateCache(forPid: app.processIdentifier)
        }
        MainActor.assumeIsolated { self?.relatedPidsDirty = true }
      },
      wsnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.isScreenAsleep = true } },
      wsnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.isScreenAsleep = false; if self?.isActive == true { self?.keepFrontTiledAppAboveBackdrop() } }
      },
      wsnc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { if self?.isActive == true && self?.isScreenAsleep == false { self?.keepFrontTiledAppAboveBackdrop() } }
      },
    ]
  }

  private func handleExternalLaunchNotification(_ app: NSRunningApplication) {
    guard isActive, !isScreenAsleep, !store.hasBlockingModal else { return }
    let pid = app.processIdentifier, bid = app.bundleIdentifier ?? ""
    guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
          app.activationPolicy == .regular, !isTransientSystemOverlayBundleId(bid) else { return }
    // BUG-098: Check across stepped cold-launch delays so slow-starting macOS 27 apps (0.6s-2.1s) are caught cleanly.
    for delay in StageTiming.externalLaunchCheckDelaysSeconds {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.isActive, !self.isScreenAsleep else { return }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier == pid || app.isActive {
          self.keepFrontTiledAppAboveBackdrop()
        }
      }
    }
  }

  private func handleScreenParametersChanged() {
    store.refreshAvailableDisplays()
    guard isActive else { return }
    if let pinned = pinnedStageScreen, !NSScreen.screens.contains(where: { $0 === pinned }) {
      pinnedStageScreen = pinnedStageDisplayID.flatMap { tid in NSScreen.screens.first { Self.displayID(for: $0) == tid } }
      if pinnedStageScreen == nil { pinnedStageDisplayID = nil }
    }
    if !store.stageDisplayPreferenceKey.isEmpty,
       let resolved = StageLayout.resolveStageDisplayID(available: Self.currentDisplayDescriptors(), preferredKey: store.stageDisplayPreferenceKey, preferredNameFallback: store.stageDisplayPreferenceName, pinnedDisplayID: pinnedStageDisplayID, mainWindowDisplayID: nil, activeMainDisplayID: nil),
       resolved != pinnedStageDisplayID {
      pinnedStageScreen = nil; pinnedStageDisplayID = nil
    }
    resetCrossScreenTransitionState()
    store.tilingEngine.updateDisplayScaleMilli(WindowTilingEngine.screenScaleMilli(pinnedStageScreen ?? NSScreen.main ?? NSScreen.screens.first))
    syncStageLayout(forceRetile: true)
  }

  // MARK: - Stage Layout Sync
  private func syncPanel(_ panel: NSWindow?, show: Bool, frame: NSRect, interactive: Bool = true, makeKey: Bool = false) {
    guard let panel else { return }
    if show {
      let wasVis = panel.isVisible; if interactive { panel.ignoresMouseEvents = false }; panel.alphaValue = 1
      if panel.frame != frame { panel.setFrame(frame, display: true, animate: false) }
      if makeKey { if !wasVis { NSApp.activate(ignoringOtherApps: true) }; panel.makeKeyAndOrderFront(nil) }
      else if !wasVis { panel.orderFrontRegardless() }
    } else if panel.isVisible { panel.orderOut(nil) }
  }

  func syncStageLayout(forceRetile: Bool = false, precomputedFit: RibbonStrip.FittedViewport? = nil) {
    guard store.viewMode == .stage else { deactivateIfNeeded(reactivateMainWindow: true, restoreWindows: false); return }
    let mainWin = store.tilingEngine.mainMacStageWindow()
    guard let screen = resolvePinnedStageScreen(mainWin: mainWin) else { return }
    store.tilingEngine.updateDisplayScaleMilli(WindowTilingEngine.screenScaleMilli(screen))
    let activeDid = Self.displayID(for: screen); if store.activeStageDisplayID != activeDid { store.activeStageDisplayID = activeDid }
    let visible = screen.visibleFrame
    guard visible.width >= 660, visible.height >= 440 else { return }
    let bdFrame = NSRect(x: screen.frame.minX, y: screen.frame.minY, width: screen.frame.width, height: max(visible.height, visible.maxY - screen.frame.minY))
    let entering = !isActive; isActive = true; store.tilingEngine.isPerimeterModeActive = true
    startChildWindowWatcherIfNeeded(); ensureWindowsCreated(visible: visible)

    if let bd = backdropWindow {
      bd.backgroundColor = store.theme == .dusk ? NSColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1) : NSColor(red: 0.968, green: 0.955, blue: 0.928, alpha: 1)
      if bd.frame != bdFrame { bd.setFrame(bdFrame, display: true, animate: false) }
      bd.alphaValue = 1
      if entering, let mainWin, mainWin.isVisible { bd.order(.below, relativeTo: mainWin.windowNumber) } else if !bd.isVisible { bd.orderFrontRegardless() }
    }
    if let mainWin, mainWin.isVisible {
      if entering {
        NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = Self.transitionOut; mainWin.animator().alphaValue = 0 }, completionHandler: { [weak self, weak mainWin] in
          MainActor.assumeIsolated { if self?.isActive == true { mainWin?.orderOut(nil) }; mainWin?.alphaValue = 1 }
        })
      } else { mainWin.orderOut(nil) }
    }

    let hasRightDrawer = store.shouldShowRightDrawerNow
    let topBarH = StageLayout.effectiveTopBarHeight(showQuota: store.showQuotaStrip, showMarquee: store.showActivityMarquee)
    let layout = StageLayout.compute(visible: visible, hasRightDrawer: hasRightDrawer, topBarHeight: topBarH)
    let stageSlotRect = layout.stageSlot, prevStageSlotRect = lastStageSlotRect; lastStageSlotRect = stageSlotRect

    syncPanel(topPanel, show: true, frame: layout.topBar)
    let showToast = store.toastMessage != nil; if isToastVisible != showToast { isToastVisible = showToast }
    syncPanel(toastPanel, show: showToast, frame: NSRect(x: visible.midX - 240, y: visible.minY + (layout.showsRibbonScrollBar ? 60 : 18), width: 480, height: 36), interactive: false)
    syncPanel(ribbonScrollPanel, show: layout.showsRibbonScrollBar, frame: layout.ribbonScrollBar)
    if layout.showsRibbonScrollBar { installRibbonWheelMonitorIfNeeded() }

    if let p = rightDrawerPanel {
      let wasVis = p.isVisible
      if hasRightDrawer {
        p.ignoresMouseEvents = false; if p.frame != layout.rightDrawer { p.setFrame(layout.rightDrawer, display: true, animate: false) }
        if !wasVis { p.alphaValue = 1; p.orderFrontRegardless(); if !entering { animateIn(p, offset: CGSize(width: 14, height: 0)) } }
        else if p.alphaValue < 0.99 { p.alphaValue = 1 }
      } else if wasVis {
        if entering { p.orderOut(nil) } else { animateOut(p, slideX: 14) { [weak self] in self?.store.shouldShowRightDrawerNow == true } }
      }
    }
    if entering {
      animateIn(topPanel, offset: CGSize(width: 0, height: 14)); animateIn(rightDrawerPanel, offset: CGSize(width: 14, height: 0)); animateIn(ribbonScrollPanel, offset: CGSize(width: 0, height: -12))
    }

    let hasModal = store.hasBlockingModal; if isModalVisible != hasModal { isModalVisible = hasModal }
    let mSz = store.commandPaletteOpen ? NSSize(width: 560, height: 440) : (store.settingsOpen ? NSSize(width: 500, height: 470) : (store.agentRegistryOpen ? NSSize(width: 660, height: 490) : NSSize(width: 680, height: 520)))
    syncPanel(modalOverlayPanel, show: hasModal, frame: NSRect(x: visible.midX - mSz.width * 0.5, y: visible.midY - mSz.height * 0.5, width: mSz.width, height: mSz.height), makeKey: true)

    lastRibbonSlotRect = stageSlotRect
    let maxCols = max(1, min(3, store.ribbonMaxColumns))
    let canReuseFit = precomputedFit != nil && prevStageSlotRect == stageSlotRect && prevStageSlotRect.width > 0
    let fitted = (canReuseFit ? precomputedFit : nil)
      ?? store.ribbonFittedLayout(slot: stageSlotRect, offset: store.ribbonOffset, currentCap: max(1, min(maxCols, store.ribbonEffectiveColumns)), anchorId: store.ribbonAnchorEntityId ?? store.activeEntityId)
    let vp = fitted.viewport
    if store.ribbonEffectiveColumns != vp.cap { store.ribbonEffectiveColumns = vp.cap }
    if store.ribbonOffset != vp.offset { store.ribbonOffset = vp.offset }
    if store.ribbonIds != vp.visibleIds { store.ribbonIds = vp.visibleIds }

    let byId = Dictionary(store.ribbonWindowedEntities().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let ribbonList = vp.visibleIds.compactMap { byId[$0] }
    let fitNote = fitted.isReduced ? "reduced-\(fitted.desiredCap)->\(vp.cap)-\(Int(stageSlotRect.width))" : ""
    if fitNote != lastRibbonFitNote {
      lastRibbonFitNote = fitNote
      if fitted.isReduced {
        let dCap = fitted.desiredCap, eqW = Int(floor((stageSlotRect.width - StageLayout.columnGap * CGFloat(dCap - 1)) / CGFloat(dCap)))
        let probe = RibbonStrip.viewport(allIds: store.ribbonViewport().orderedIds, pinnedIds: store.ribbonPinnedIds, cap: dCap, offset: store.ribbonOffset)
        let blocker = probe.visibleIds.compactMap { byId[$0] }.max { store.tilingEngine.knownMinWidth(for: $0) < store.tilingEngine.knownMinWidth(for: $1) }
        let bW = blocker.map { Int(ceil(store.tilingEngine.knownMinWidth(for: $0))) } ?? 0
        store.showToast(blocker != nil && bW > eqW
          ? "「\(blocker!.windowBadge ?? blocker!.name)」最小宽 \(bW)pt > \(dCap) 栏等宽 \(eqW)pt，已自动降为 \(vp.cap) 栏等宽"
          : "当前屏宽不足以 \(dCap) 栏等宽零重叠，已自动降为 \(vp.cap) 栏等宽")
      }
    }

    let displayedIds = ribbonList.map(\.id)
    if store.ribbonDisplayedIds != displayedIds { store.ribbonDisplayedIds = displayedIds }
    if !displayedIds.isEmpty && !displayedIds.contains(store.activeEntityId) { store.activeEntityId = displayedIds[0] }
    let targetSlots: [(entity: StageEntity, appKitRect: NSRect)] = ribbonList.isEmpty ? [] : Array(zip(ribbonList, fitted.rects)).map { ($0.0, $0.1) }
    let showCliFallback = targetSlots.isEmpty
    let swiftWells = StageLayout.backdropLocalRects(showCliFallback ? [stageSlotRect] : targetSlots.map(\.appKitRect), in: bdFrame)
    if swiftWells != activeWellRectsInBackdrop { activeWellRectsInBackdrop = swiftWells }
    let topBarWells = targetSlots.map { CGRect(x: $0.appKitRect.minX - layout.topBar.minX, y: 0, width: $0.appKitRect.width, height: $0.appKitRect.height) }
    if topBarWells != activeWellRectsInTopBar { activeWellRectsInTopBar = topBarWells }
    let wellIds = targetSlots.map(\.entity.id); if wellIds != wellEntityIds { wellEntityIds = wellIds }
    activeColumnIndex = wellIds.firstIndex(of: store.activeEntityId)
    if isCenterFallbackVisible != showCliFallback { isCenterFallbackVisible = showCliFallback }
    if showCliFallback { backdropWindow?.orderFrontRegardless() }
    syncPanel(centerCliPanel, show: showCliFallback, frame: stageSlotRect, interactive: false)

    let sig = [store.viewMode.rawValue, "display:\(activeDid ?? 0)", "top:\(Int(topBarH))", store.activeEntityId,
      targetSlots.map { "\($0.entity.id):\(Int($0.appKitRect.minX)),\(Int($0.appKitRect.minY)),\(Int($0.appKitRect.width))x\(Int($0.appKitRect.height))" }.joined(separator: ";")].joined(separator: "|")
    guard forceRetile || sig != lastLayoutSignature else { return }
    lastLayoutSignature = sig

    let incomingSet = Set(wellIds), colChanged = (lastTiledColumnCount != store.ribbonEffectiveColumns); lastTiledColumnCount = store.ribbonEffectiveColumns
    let displacedIds = TilingWavePlanner.displacedEntityIds(prevVisible: Array(lastTiledEntityIds), nextVisible: wellIds)
    let oldMaxW = lastTiledColumnWidths.max() ?? 0, newWidths = targetSlots.map(\.appKitRect.width)
    let needsVeil = !entering && !targetSlots.isEmpty && (colChanged || (prevStageSlotRect.width > 0 && abs(prevStageSlotRect.width - stageSlotRect.width) > 40)) && oldMaxW > 0
    let isWidening = (newWidths.max() ?? 0) > oldMaxW + 60
    let keepAbove = !entering && displacedIds.isEmpty && (backdropWindow?.isVisible == true) && colChanged && !lastTiledEntityIds.isEmpty && lastTiledEntityIds.isSubset(of: incomingSet) && store.ribbonEffectiveColumns > 1
    if !keepAbove && (entering || !displacedIds.isEmpty || backdropWindow?.isVisible != true || lastTiledEntityIds.intersection(incomingSet).isEmpty || colChanged || store.ribbonEffectiveColumns == 1) {
      backdropWindow?.orderFrontRegardless()
    }
    guard !targetSlots.isEmpty else { if showCliFallback { centerCliPanel?.orderFrontRegardless() }; return }

    tiledPids = Set(targetSlots.map { pid_t($0.entity.pid) }); tiledOwnerNames = Set(targetSlots.map(\.entity.name))
    tiledBundleIds = Set(targetSlots.compactMap { $0.entity.bundleId.isEmpty ? nil : $0.entity.bundleId })
    tiledAppPathPrefixes = targetSlots.compactMap { $0.entity.appPath.flatMap { $0.hasSuffix(".app") ? $0 + "/" : nil } }
    relatedPidsDirty = true

    var activeVeilGen: Int?; let targetRects = targetSlots.map(\.appKitRect)
    if needsVeil {
      let u = prevStageSlotRect.width > 0 ? prevStageSlotRect.union(stageSlotRect) : stageSlotRect
      let minY = max(u.minY, layout.ribbonScrollBar.maxY + StageLayout.ribbonScrollBarGap), maxY = min(u.maxY, layout.topBar.minY - StageLayout.barGap)
      let veilFrame = NSRect(x: u.minX, y: minY, width: max(StageLayout.minSlotWidth, u.width), height: max(StageLayout.minSlotHeight, maxY - minY))
      let fromRects = targetSlots.enumerated().map { i, s in lastTiledEntityRectById[s.entity.id] ?? (i < lastTiledWellRects.count ? lastTiledWellRects[i] : (lastTiledWellRects.last ?? (prevStageSlotRect.width > 0 ? prevStageSlotRect : stageSlotRect))) }
      activeVeilGen = beginMorphVeil(frame: veilFrame, fromRects: fromRects, toRects: targetRects, entityIds: wellIds)
    } else if transitionVeilPanel?.isVisible == true { dismissMorphVeil(generation: veilGeneration, delay: 0) }

    let incoming = needsVeil ? incomingSet : incomingSet.subtracting(lastTiledEntityIds)
    lastTiledEntityIds = incomingSet; lastTiledWellRects = targetRects; lastTiledColumnWidths = newWidths
    lastTiledEntityRectById = Dictionary(targetSlots.map { ($0.entity.id, $0.appKitRect) }, uniquingKeysWith: { a, _ in a })
    pendingWellIds = incoming
    if !incoming.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in if self?.lastLayoutSignature == sig { self?.pendingWellIds = [] } } }

    markProgrammaticSwitch()
    let primaryH = NSScreen.screens.first?.frame.height ?? 900
    let stageQuartz = CGRect(x: screen.frame.minX, y: primaryH - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
    let prewarmNeighborsList = RibbonStrip.neighborPrewarmIds(viewport: vp).compactMap { byId[$0] }
    store.tilingEngine.tileRealWindows(slots: targetSlots, activeEntityId: store.activeEntityId, activateTargetApp: !hasModal, backdropWindowNumber: backdropWindow?.windowNumber, stageQuartzBounds: stageQuartz) { [weak self] finalIds, minWChanged in
      guard let self else { return }
      // BUG-099b: Refresh programmatic-switch grace timestamp upon completion so delayed app activations never bounce back.
      self.markProgrammaticSwitch()
      self.pendingWellIds = []
      let zOrderFixed = self.anchorBackdropBelowTiledWindows(finalIds)
      if let g = activeVeilGen { self.dismissMorphVeil(generation: g, delay: isWidening ? 0.08 : 0.03) }
      // BUG-093: Only one lightweight recheck when first Z-order pass was already clean.
      let recheckDelays = zOrderFixed ? StageTiming.backdropDirtyRecheckDelays : [StageTiming.backdropRecheckDelaySeconds]
      for d in recheckDelays {
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
          guard let self, self.lastLayoutSignature == sig else { return }
          _ = self.anchorBackdropBelowTiledWindows(finalIds.isEmpty ? self.store.tilingEngine.tiledWindowIds : finalIds)
        }
      }
      if !prewarmNeighborsList.isEmpty, self.lastLayoutSignature == sig {
        self.store.tilingEngine.prewarmNeighbors(prewarmNeighborsList)
      }
      if minWChanged, self.store.viewMode == .stage { self.syncStageLayout(forceRetile: true) }
    }
  }

  // MARK: - Z-Order Guardian & Popup Clamp
  private nonisolated static func cgWindowRect(from info: [String: Any]) -> CGRect? {
    guard let b = info[kCGWindowBounds as String] as? [String: Double], let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"] else { return nil }
    return CGRect(x: x, y: y, width: w, height: h)
  }
  /// Deterministic Z-order repair (`BUG-083` / `INV-051b`): eliminates displaced-window sandwich & above-target leaks.
  @discardableResult
  private func anchorBackdropBelowTiledWindows(_ tiledIds: [Int]) -> Bool {
    guard isActive, let bd = backdropWindow, !tiledIds.isEmpty,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
    let stageQ = activeStageQuartzBounds, bdWid = bd.windowNumber, targetSet = Set(tiledIds)
    let ownPid = Int(ProcessInfo.processInfo.processIdentifier)
    var stack: [ZOrderWindowEntry] = []
    stack.reserveCapacity(list.count)
    for info in list {
      guard let wid = info[kCGWindowNumber as String] as? Int else { continue }
      if wid == bdWid {
        stack.append(ZOrderWindowEntry(windowId: wid, bounds: Self.cgWindowRect(from: info) ?? .zero, isOwnStageWindow: true))
        continue
      }
      guard (info[kCGWindowLayer as String] as? Int) == 0,
            ((info[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01 else { continue }
      let ownerPid = (info[kCGWindowOwnerPID as String] as? Int) ?? 0
      let rect = Self.cgWindowRect(from: info) ?? .zero
      let isOwn = (ownerPid == ownPid)
      if !targetSet.contains(wid) && !isOwn && (rect.width < 40 || rect.height < 20) { continue }
      stack.append(ZOrderWindowEntry(windowId: wid, bounds: rect, isOwnStageWindow: isOwn))
    }
    let action = Self.computeBackdropZOrderAction(stack: stack, backdropWindowId: bdWid, targetWindowIds: tiledIds, stageBounds: stageQ)
    switch action {
    case .noOp:
      return false
    case .anchorBelow(let anchorWid):
      bd.order(.below, relativeTo: anchorWid)
      return true
    case .hoistBackdropThenRaiseTargets(let targetWidsToRaise):
      bd.orderFrontRegardless()
      let refs = store.tilingEngine.borrowedWindowAXRefs()
      let raiseSet = Set(targetWidsToRaise)
      let pids = Array(tiledPids)
      let lowestAnchor = targetWidsToRaise.last
      if !refs.isEmpty || !pids.isEmpty {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          var raisedAny = false
          for w in refs {
            if let wid = AXWindowGateway.windowID(of: w).map(Int.init), raiseSet.contains(wid) {
              _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
              raisedAny = true
            }
          }
          if !raisedAny {
            for pid in pids { Self.raisePrimaryWindowsSync(pid: pid) }
          }
          DispatchQueue.main.async {
            guard let self, self.isActive, let bd = self.backdropWindow else { return }
            if let anchor = lowestAnchor { bd.order(.below, relativeTo: anchor) }
          }
        }
      }
      return true
    }
  }

  /// Evaluates external/newly-launched foreground app activation via pure `classifyForegroundActivation` (`BUG-081` / `INV-051a`).
  private func evaluateForegroundActivationAndAdopt(
    frontApp: NSRunningApplication?, cgList: [[String: Any]]?, relatedPids: Set<pid_t>, mainSet: Set<Int>
  ) -> Bool {
    guard isActive, !isScreenAsleep else { return false }
    let ownPid = ProcessInfo.processInfo.processIdentifier
    let frontPid = frontApp?.processIdentifier ?? 0
    let frontBid = frontApp?.bundleIdentifier ?? ""
    guard frontPid > 0 else { return false }

    let now = CFAbsoluteTimeGetCurrent()
    let stageQ = activeStageQuartzBounds
    let frontRelated = relatedPids.contains(frontPid) || (!frontBid.isEmpty && tiledBundleIds.contains(frontBid))

    // Collect ALL Layer-0 windows of `frontPid` and pick the representative window (`BUG-098`: never let a sub-manageable L0 popover shadow the main window!).
    var frontCandidates: [(wid: Int, rect: CGRect)] = []
    if let cgList {
      for info in cgList {
        guard (info[kCGWindowLayer as String] as? Int) == 0,
              ((info[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01,
              pid_t((info[kCGWindowOwnerPID as String] as? Int32) ?? 0) == frontPid,
              let wid = info[kCGWindowNumber as String] as? Int,
              let rect = Self.cgWindowRect(from: info),
              rect.width >= 60, rect.height >= 20 else { continue }
        frontCandidates.append((wid, rect))
      }
    }
    let selectedFront = Self.selectForegroundCGWindow(
      candidates: frontCandidates, belongsToTiledApp: frontRelated, mainWindowIds: mainSet, stageBounds: stageQ
    )
    let frontWid = selectedFront?.wid, frontRect = selectedFront?.rect

    let isOnStageDisplay: Bool = {
      if let r = frontRect, let sq = stageQ {
        return StageLayout.isForeignWindowInStage(windowRect: r, stageBounds: sq)
      }
      return NSScreen.screens.count <= 1 || Self.displayID(for: NSScreen.main) == pinnedStageDisplayID
    }()

    let windowed = store.ribbonWindowedEntities()
    let matchedEntity: StageEntity? =
      frontWid.flatMap { wid in windowed.first { $0.windowId == wid } }
      ?? windowed.first { $0.pid == Int(frontPid) && (store.ribbonDisplayedIds.contains($0.id) || lastTiledEntityIds.contains($0.id)) }
      ?? windowed.first { $0.pid == Int(frontPid) }
      ?? (!frontBid.isEmpty ? windowed.first { $0.bundleId.caseInsensitiveCompare(frontBid) == .orderedSame } : nil)
    let matchedId = matchedEntity?.id
    let isVisibleInRibbon = matchedId.map { store.ribbonDisplayedIds.contains($0) || lastTiledEntityIds.contains($0) } ?? false

    let role: WindowRole = {
      if let wid = frontWid, mainSet.contains(wid) { return .main }
      if frontRelated {
        if let wid = frontWid, store.entities.contains(where: { $0.windowId == wid }) { return .main }
        if let r = frontRect {
          return classifyWindowRole(isMainCandidate: false, hasOwner: true, isDialogOrFloating: false, isSheet: false, rect: r, parentRect: stageQ)
        }
        return .main
      }
      if let r = frontRect {
        return StageLayout.isManageableWindowSize(width: r.width, height: r.height) ? .main : .utility
      }
      return .main
    }()

    let input = ForegroundActivationInput(
      frontPid: frontPid,
      frontBundleId: frontBid,
      isOwnApp: frontPid == ownPid,
      isRegularActivationPolicy: frontApp?.activationPolicy == .regular,
      isTransientSystemOverlay: isTransientSystemOverlayBundleId(frontBid),
      hasBlockingModal: store.hasBlockingModal,
      isInProgrammaticGraceWindow: Self.isInProgrammaticSwitchGrace(
        now: now,
        lastSwitchAt: lastProgrammaticSwitchAt,
        graceSeconds: StageTiming.programmaticSwitchGraceSeconds,
        isTilingInFlight: store.tilingEngine.isTilingInFlight
      ),
      isWithinAntiThrashCooldown: (now - lastExternalAdoptionAt) < StageTiming.externalAdoptionCooldownSeconds,
      isOnStageDisplay: isOnStageDisplay,
      belongsToTiledApp: frontRelated,
      windowRole: role,
      frontWindowId: frontWid,
      matchedEntityId: matchedId,
      isVisibleInCurrentRibbon: isVisibleInRibbon,
      stageActive: isActive,
      isNativeFullScreen: false,
      isUtilityPalette: role == .utility
    )

    switch classifyForegroundActivation(input) {
    case .alreadyTiledVisible(let eid):
      if store.activeEntityId != eid { store.activeEntityId = eid }
      activeColumnIndex = wellEntityIds.firstIndex(of: eid)
      return false
    case .adoptNewOrExternalApp(let entityId, let pid, let bundleId):
      if let eid = entityId, store.entities.contains(where: { $0.id == eid && $0.windowCount > 0 && $0.pid > 0 }) {
        recordExternalAdoption(entityId: eid)
        store.adoptExternalEntity(eid)
      } else {
        lastExternalAdoptionAt = now
        store.refreshAndAdoptForegroundApp(pid: pid, bundleId: bundleId)
      }
      return true
    case .clampTransientPopup:
      return false
    case .ignoreNonManageable:
      return false
    }
  }

  func keepFrontTiledAppAboveBackdrop() {
    guard isActive, !isScreenAsleep, let bd = backdropWindow, bd.isVisible else { return }
    let relatedPids = currentRelatedTiledPids()
    let ownPid = ProcessInfo.processInfo.processIdentifier, frontApp = NSWorkspace.shared.frontmostApplication
    var frontPid = frontApp?.processIdentifier ?? 0
    let frontBid = frontApp?.bundleIdentifier ?? "", frontName = frontApp?.localizedName ?? ""
    let frontRelated = (frontPid > 0 && relatedPids.contains(frontPid))
      || (frontPid <= 0 && ((!frontBid.isEmpty && tiledBundleIds.contains(frontBid)) || (!frontName.isEmpty && tiledOwnerNames.contains(frontName))))
    let mainSet = Set(store.tilingEngine.tiledWindowIds)
    let cgList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    if frontPid > 0 && frontPid != ownPid {
      if evaluateForegroundActivationAndAdopt(frontApp: frontApp, cgList: cgList, relatedPids: relatedPids, mainSet: mainSet) {
        return
      }
    }
    guard !relatedPids.isEmpty else { return }
    if !frontRelated && frontPid != ownPid && popupClampRecords.isEmpty && !topBarYieldedForPopup && !bottomBarYieldedForPopup { return }
    guard let list = cgList else { return }
    if frontPid <= 0 && frontRelated {
      for info in list where (info[kCGWindowLayer as String] as? Int) == 0 {
        if let p = info[kCGWindowOwnerPID as String] as? Int32, p > 0, relatedPids.contains(p) { frontPid = p; break }
      }
    }

    let primaryH = NSScreen.screens.first?.frame.height ?? 900, stageQ = activeStageQuartzBounds
    let safeQ = stageQ.map { popupSafeQuartzRect(stageQuartz: $0, primaryH: primaryH) }
    let bdWid = bd.windowNumber
    let siblingDocWids = Set(store.entities.compactMap(\.windowId).filter { $0 > 0 && !mainSet.contains($0) })
    let now = CFAbsoluteTimeGetCurrent(), total = list.count

    // BUG-101: Detect login/splash-to-main window replacement (e.g. QQ closing 320x448 login and creating 820x580 main)
    // BEFORE popup classification so the replacement main window is freshly adopted & tiled instead of treated as a popup!
    var l0Snapshots: [(wid: Int, pid: pid_t, rect: CGRect)] = []
    l0Snapshots.reserveCapacity(list.count)
    var liveMainPids = Set<pid_t>()
    for info in list {
      guard (info[kCGWindowLayer as String] as? Int) == 0,
            ((info[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01,
            let wid = info[kCGWindowNumber as String] as? Int, wid != bdWid,
            let r = Self.cgWindowRect(from: info) else { continue }
      let ownerPid = pid_t((info[kCGWindowOwnerPID as String] as? Int32) ?? 0)
      l0Snapshots.append((wid, ownerPid, r))
      if mainSet.contains(wid) { liveMainPids.insert(ownerPid) }
    }
    if !store.tilingEngine.isTilingInFlight,
       now - lastWindowReplacementAt >= StageTiming.windowReplacementDebounceSeconds,
       let rep = Self.detectTiledWindowReplacement(cgWindows: l0Snapshots, tiledWindowIds: mainSet, tiledPids: tiledPids, stageBounds: stageQ) {
      lastWindowReplacementAt = now
      store.handleTiledAppWindowReplacement(pid: rep.pid, newWindowId: rep.newWid, newRect: rep.newRect)
      return
    }

    var seenBd = false, lowestMainWid: UInt32?, lowestMainZ: Int?, frontPopupWid: UInt32?, frontPopupZ: Int?
    var anyMainBelow = false, anyPopupBelow = false, foreignBelow = false, foreignBetween = false
    var sandwichedPids: [pid_t] = [], activePopups: Set<Int> = [], newPopups: [(wid: Int, pid: pid_t, qRect: CGRect, shouldRaise: Bool)] = []
    var yieldTop = false, yieldBottom = false, yieldWid: Int?

    for (idx, info) in list.enumerated() {
      guard let wid = info[kCGWindowNumber as String] as? Int else { continue }
      if wid == bdWid { seenBd = true; continue }
      guard (info[kCGWindowLayer as String] as? Int) == 0 else { continue }
      let z = total - idx, ownerPid = pid_t((info[kCGWindowOwnerPID as String] as? Int32) ?? 0)
      let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
      let belongs = relatedPids.contains(ownerPid) || (!ownerName.isEmpty && tiledOwnerNames.contains(ownerName))
      let isQL = ownerName.localizedCaseInsensitiveContains("QuickLook"), qRect = Self.cgWindowRect(from: info)

      if mainSet.contains(wid) {
        if foreignBelow { foreignBetween = true; if ownerPid > 0 && ownerPid != frontPid && !sandwichedPids.contains(ownerPid) { sandwichedPids.append(ownerPid) } }
        lowestMainWid = UInt32(wid); lowestMainZ = z; foreignBelow = false; if seenBd { anyMainBelow = true }; continue
      }
      if let r = qRect, (isQL || liveMainPids.contains(ownerPid)), Self.shouldTreatCGWindowAsPopup(wid: wid, mainTiledWids: mainSet, siblingDocumentWids: siblingDocWids, belongsToTiledApp: belongs, isQuickLook: isQL && ownerPid == frontPid, rect: r) {
        activePopups.insert(wid)
        let oob = stageQ.flatMap { sq in safeQ.map { Self.isPopupOutOfSafeZone(r, stage: sq, safe: $0) } } ?? false
        let markYield = { if let safe = safeQ { if r.minY < safe.minY - 3 { yieldTop = true }; if r.maxY > safe.maxY + 3 { yieldBottom = true }; yieldWid = yieldWid ?? wid } }
        if isQL { if oob { markYield() } }
        else if var rec = popupClampRecords[wid] {
          if oob {
            if abs(r.width - rec.lastSize.width) > 8 || abs(r.height - rec.lastSize.height) > 8 {
              popupClampRecords[wid] = PopupClampRecord(firstSeenAt: now, lastSize: r.size, attempts: 1, lastAttemptAt: now); newPopups.append((wid, ownerPid, r, false))
            } else if now - rec.firstSeenAt <= 3.5 && rec.attempts < 3 && now - rec.lastAttemptAt >= 0.45 {
              rec.attempts += 1; rec.lastAttemptAt = now; rec.lastSize = r.size; popupClampRecords[wid] = rec; newPopups.append((wid, ownerPid, r, false))
            } else if rec.attempts >= 2 && ownerPid == frontPid { markYield() }
          } else { popupClampRecords[wid]?.lastSize = r.size }
        } else {
          popupClampRecords[wid] = PopupClampRecord(firstSeenAt: now, lastSize: r.size, attempts: 1, lastAttemptAt: now)
          newPopups.append((wid, ownerPid, r, !handledPopupWindowIds.contains(wid)))
        }
        if frontRelated && ownerPid == frontPid { frontPopupWid = UInt32(wid); frontPopupZ = z; if seenBd { anyPopupBelow = true } }
        continue
      }
      if belongs && !siblingDocWids.contains(wid) { continue }
      if !isQL && (qRect?.width ?? 0) >= 60 && (qRect?.height ?? 0) >= 20 && lowestMainWid != nil && !seenBd
          && StageLayout.isForeignWindowInStage(windowRect: qRect, stageBounds: stageQ) { foreignBelow = true }
    }

    handledPopupWindowIds.formIntersection(activePopups)
    popupClampRecords = popupClampRecords.filter { activePopups.contains($0.key) }
    updateBarLevelsForUnresizablePopup(yieldTop: yieldTop, yieldBottom: yieldBottom, belowWid: yieldWid)

    if (frontRelated || frontPid == ownPid), (anyMainBelow || anyPopupBelow || foreignBelow),
       let anchor = Self.backdropAnchorWindowID(lowestMainWid: lowestMainWid, lowestMainZIndex: lowestMainZ, frontPopupWid: frontPopupWid, frontPopupZIndex: frontPopupZ) {
      bd.order(.below, relativeTo: Int(anchor))
    }
    if foreignBetween, frontRelated, !sandwichedPids.isEmpty, transitionVeilPanel?.isVisible != true, AXIsProcessTrusted(), now - lastSandwichedHealAt >= 1.2 {
      lastSandwichedHealAt = now; let pids = sandwichedPids, topPid = frontPid
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        for pid in pids.reversed() { Self.raisePrimaryWindowsSync(pid: pid) }
        if topPid > 0 { Self.raisePrimaryWindowsSync(pid: topPid) }
        DispatchQueue.main.async { guard let self, self.isActive else { return }; self.anchorBackdropBelowTiledWindows(self.store.tilingEngine.tiledWindowIds) }
      }
    }
    for pop in newPopups { handledPopupWindowIds.insert(pop.wid); relocateStagePopupIfObscuredOrOffScreen(wid: pop.wid, pid: pop.pid, quartzRect: pop.qRect, shouldRaise: pop.shouldRaise) }
    if frontRelated, let sq = stageQ, now - lastAXPopupScanAt >= 0.7 { lastAXPopupScanAt = now; rescueOffScreenAXPopupsIfNeeded(pid: frontPid, stageQuartz: sq, primaryH: primaryH) }
    // BUG-101: Self-heal runaway first-launch Electron/stranger windows that self-recenter out of stageSlot (e.g. behind rightDrawer).
    if NSEvent.pressedMouseButtons == 0,
       !store.tilingEngine.isTilingInFlight,
       transitionVeilPanel?.isVisible != true,
       !Self.isInProgrammaticSwitchGrace(now: now, lastSwitchAt: lastProgrammaticSwitchAt, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: false),
       now - lastOutOfSlotHealAt >= StageTiming.outOfSlotSelfHealCooldownSeconds,
       Self.detectOutOfSlotMainWindow(cgWindows: l0Snapshots, tiledWindowIds: mainSet, stageSlotQuartz: lastStageSlotQuartzRect) != nil {
      if outOfSlotHealSig != lastLayoutSignature {
        outOfSlotHealSig = lastLayoutSignature
        outOfSlotHealCountForSig = 0
      }
      if outOfSlotHealCountForSig < 2 {
        outOfSlotHealCountForSig += 1
        lastOutOfSlotHealAt = now
        syncStageLayout(forceRetile: true)
      }
    }
  }

  private nonisolated static func raisePrimaryWindowsSync(pid: pid_t) {
    let app = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(app, seconds: 0.3)
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success, let wins = ref as? [AXUIElement] else { return }
    for w in wins.prefix(3) {
      AXWindowGateway.applyTimeout(w, seconds: 0.3)
      guard AXWindowGateway.bool(of: w, attribute: kAXMinimizedAttribute as CFString) != true, let sz = AXWindowGateway.size(of: w), sz.width >= 200, sz.height >= 140 else { continue }
      _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString); break
    }
  }
  private func popupSafeQuartzRect(stageQuartz: CGRect, primaryH: CGFloat) -> CGRect {
    Self.computePopupSafeQuartzRect(stageSlotAppKit: lastStageSlotRect, stageQuartz: stageQuartz, primaryH: primaryH)
  }
  private func updateBarLevelsForUnresizablePopup(yieldTop: Bool, yieldBottom: Bool, belowWid: Int?) {
    func apply(_ p: StageFloatingPanel?, yield: Bool, state: inout Bool) {
      guard let p else { return }
      if yield, let wid = belowWid { if !state { p.level = .normal; state = true }; p.order(.below, relativeTo: wid) }
      else if state { p.level = .floating; p.orderFrontRegardless(); state = false }
    }
    apply(topPanel, yield: yieldTop, state: &topBarYieldedForPopup); apply(ribbonScrollPanel, yield: yieldBottom, state: &bottomBarYieldedForPopup)
  }
  private func currentRelatedTiledPids() -> Set<pid_t> {
    guard relatedPidsDirty else { return cachedRelatedPids }
    relatedPidsDirty = false; var pids = tiledPids
    if !tiledAppPathPrefixes.isEmpty {
      for app in NSWorkspace.shared.runningApplications {
        let p = app.bundleURL?.path ?? app.executableURL?.path ?? ""
        if tiledAppPathPrefixes.contains(where: { p.hasPrefix($0) }) { pids.insert(app.processIdentifier) }
      }
    }
    cachedRelatedPids = pids; return pids
  }
  private func mainWindowFilterSnapshot(primaryH: CGFloat) -> ([AXUIElement], Set<Int>, [CGRect]) {
    let allKnownWids = Set(store.tilingEngine.tiledWindowIds).union(store.entities.compactMap(\.windowId).filter { $0 > 0 })
    return (store.tilingEngine.borrowedWindowAXRefs(), allKnownWids,
            store.tilingEngine.parkedWindowScreenRects.values.map { CGRect(x: $0.minX, y: primaryH - $0.maxY, width: $0.width, height: $0.height) })
  }
  private nonisolated static func popupAXWindows(pid: pid_t, minCount: Int, mainAXRefs: [AXUIElement], mainWids: Set<Int>, mainRects: [CGRect]) -> [(win: AXUIElement, wid: Int?, rect: CGRect)]? {
    let app = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(app, seconds: 0.4)
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success, let wins = ref as? [AXUIElement], wins.count >= minCount else { return nil }
    let parentMainRect = mainRects.max { ($0.width * $0.height) < ($1.width * $1.height) }
    return wins.compactMap { w in
      AXWindowGateway.applyTimeout(w, seconds: 0.4)
      guard AXWindowGateway.bool(of: w, attribute: kAXMinimizedAttribute as CFString) != true,
            let r = AXWindowGateway.readFrame(of: w),
            r.width >= WindowCapabilities.minPopupWidth, r.height >= WindowCapabilities.minPopupHeight else { return nil }
      let meta = AXWindowGateway.inspectWindow(w), axWid = meta.windowId.map(Int.init)
      let knownMain = isMainWindowCandidate(
        windowId: axWid, knownMainWindowIds: mainWids, matchesAXIdentity: mainAXRefs.contains { CFEqual($0, w) },
        rect: r, mainRects: mainRects, isSheet: meta.isSheet, isDialogOrFloating: meta.isDialogOrFloating
      )
      if knownMain { return nil }
      let role = classifyWindowRole(
        isMainCandidate: meta.isMainCandidate, hasOwner: meta.hasParentWindow,
        isDialogOrFloating: meta.isDialogOrFloating, isSheet: meta.isSheet,
        rect: r, parentRect: meta.isMainCandidate ? nil : parentMainRect,
        isUtilityPalette: meta.isUtilityPalette
      )
      return (role == .popup || role == .sheet) ? (w, axWid, r) : nil
    }
  }
  private nonisolated static func clampAndApplyPopupAX(_ win: AXUIElement, pid: pid_t, rect: CGRect, safeRect: CGRect, stageQuartz: CGRect, shouldRaise: Bool) -> CGRect {
    let target = StageLayout.clampPopupRect(rect, into: safeRect, stageBounds: stageQuartz)
    _ = AXWindowGateway.applyFrame(of: win, pid: pid, position: target.origin, size: target.size, knownPos: rect.origin, knownSize: rect.size, retryDelayMicros: 25_000, timeoutSeconds: 0.6)
    if shouldRaise { AXWindowGateway.setBool(win, attribute: kAXMainAttribute as CFString, value: true); _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString) }
    return target
  }

  private func rescueOffScreenAXPopupsIfNeeded(pid: pid_t, stageQuartz: CGRect, primaryH: CGFloat) {
    guard AXIsProcessTrusted(), lastStageSlotRect.width > 300, !isRescuingAXPopups else { return }
    isRescuingAXPopups = true
    let safeRect = popupSafeQuartzRect(stageQuartz: stageQuartz, primaryH: primaryH), (mainRefs, mainWids, mainRects) = mainWindowFilterSnapshot(primaryH: primaryH), known = handledOffScreenAXPopupKeys
    Task { @MainActor [weak self] in
      let seenKeys: Set<String>? = await Task.detached(priority: .utility) {
        guard let pops = Self.popupAXWindows(pid: pid, minCount: 2, mainAXRefs: mainRefs, mainWids: mainWids, mainRects: mainRects) else { return nil }
        var seen: Set<String> = []
        for (w, _, r) in pops {
          let tag = AXWindowGateway.title(of: w) ?? "", key = "\(pid):\(tag):\(Int(r.width))x\(Int(r.height))"; seen.insert(key)
          if Self.isPopupOutOfSafeZone(r, stage: stageQuartz, safe: safeRect) && !known.contains(key) {
            let t = Self.clampAndApplyPopupAX(w, pid: pid, rect: r, safeRect: safeRect, stageQuartz: stageQuartz, shouldRaise: true)
            seen.insert("\(pid):\(tag):\(Int(t.width))x\(Int(t.height))")
          }
        }
        return seen
      }.value
      guard let self else { return }
      self.isRescuingAXPopups = false
      self.handledOffScreenAXPopupKeys = Self.reconcileHandledPopupKeys(previous: self.handledOffScreenAXPopupKeys, seen: seenKeys)
    }
  }

  private func relocateStagePopupIfObscuredOrOffScreen(wid: Int, pid: pid_t, quartzRect: CGRect, shouldRaise: Bool) {
    guard AXIsProcessTrusted(), lastStageSlotRect.width > 300, !inFlightPopupWids.contains(wid), let primaryH = NSScreen.screens.first?.frame.height else { return }
    let stageQ = activeStageQuartzBounds ?? lastStageSlotQuartzRect, safeRect = popupSafeQuartzRect(stageQuartz: stageQ, primaryH: primaryH)
    let needsClamp = Self.isPopupOutOfSafeZone(quartzRect, stage: stageQ, safe: safeRect)
    guard needsClamp || shouldRaise else { return }
    let (mainRefs, mainWids, mainRects) = mainWindowFilterSnapshot(primaryH: primaryH); inFlightPopupWids.insert(wid)
    Task.detached(priority: .userInitiated) { [weak self] in
      defer { Task { @MainActor [weak self] in self?.inFlightPopupWids.remove(wid) } }
      guard let cands = Self.popupAXWindows(pid: pid, minCount: 1, mainAXRefs: mainRefs, mainWids: mainWids, mainRects: mainRects) else { return }
      let matched = cands.first { $0.wid == wid }
        ?? cands.first { abs($0.rect.minX - quartzRect.minX) < 28 && abs($0.rect.minY - quartzRect.minY) < 28 && abs($0.rect.width - quartzRect.width) < 28 }
        ?? cands.first { $0.rect.width >= WindowCapabilities.minPopupWidth && $0.rect.height >= WindowCapabilities.minPopupHeight && abs($0.rect.width - quartzRect.width) < 40 && abs($0.rect.height - quartzRect.height) < 40 }
      guard let axWin = matched?.win else { return }
      if needsClamp { _ = Self.clampAndApplyPopupAX(axWin, pid: pid, rect: quartzRect, safeRect: safeRect, stageQuartz: stageQ, shouldRaise: shouldRaise) }
      else if shouldRaise { AXWindowGateway.setBool(axWin, attribute: kAXMainAttribute as CFString, value: true); _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString) }
    }
  }

  private func startChildWindowWatcherIfNeeded() {
    guard childWindowWatchTask == nil else { return }
    childWindowWatchTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard let self, self.isActive else { break }
        if !self.isScreenAsleep { self.keepFrontTiledAppAboveBackdrop() }
      }
    }
  }

  // MARK: - Snapshot, Deactivate, Shutdown & Animations
  func snapshotPerimeterStageComposite(tiledWindowIds: [Int]) -> NSImage? {
    guard let vis = (backdropWindow?.screen ?? topPanel?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame, vis.width > 100, vis.height > 100 else { return nil }
    let img = NSImage(size: vis.size); img.lockFocus()
    for case let win? in [backdropWindow, centerCliPanel, rightDrawerPanel, ribbonScrollPanel, topPanel, toastPanel] as [NSWindow?] where win.isVisible {
      guard let cv = win.contentView, let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) else { continue }
      cv.cacheDisplay(in: cv.bounds, to: rep)
      rep.draw(in: NSRect(x: win.frame.minX - vis.minX, y: win.frame.minY - vis.minY, width: win.frame.width, height: win.frame.height))
    }
    let tiledSet = Set(tiledWindowIds)
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]], let primaryH = NSScreen.screens.first?.frame.height {
      for info in list {
        guard let wid = info[kCGWindowNumber as String] as? Int, tiledSet.contains(wid), let q = Self.cgWindowRect(from: info) else { continue }
        let owner = (info[kCGWindowOwnerName as String] as? String) ?? "App"
        let rect = NSRect(x: q.minX - vis.minX, y: primaryH - q.maxY - vis.minY, width: q.width, height: q.height)
        let path = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        NSColor.systemOrange.withAlphaComponent(0.10).setFill(); path.fill()
        NSColor.systemOrange.withAlphaComponent(0.75).setStroke(); path.lineWidth = 2; path.stroke()
        (" 真窗已在位: \(owner) (wid=\(wid) \(Int(q.width))x\(Int(q.height))) " as NSString).draw(at: NSPoint(x: rect.minX + 14, y: rect.maxY - 28), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.65)])
      }
    }
    img.unlockFocus(); return img
  }

  func deactivateIfNeeded(reactivateMainWindow: Bool, restoreWindows: Bool = false, waitTimeoutSeconds: Double = 0) {
    guard isActive || backdropWindow?.isVisible == true || topPanel?.isVisible == true else {
      if restoreWindows { store.tilingEngine.undockAndRestore(reactivateMacStage: reactivateMainWindow, restoreWindows: true, waitTimeoutSeconds: waitTimeoutSeconds) }
      return
    }
    isActive = false; isToastVisible = false; isModalVisible = false; isCenterFallbackVisible = false
    lastTiledColumnCount = nil; pinnedStageScreen = nil; pinnedStageDisplayID = nil; activeColumnIndex = nil
    if store.activeStageDisplayID != nil { store.activeStageDisplayID = nil }
    activeWellRectsInBackdrop = []; activeWellRectsInTopBar = []; wellEntityIds = []; pendingWellIds = []; resetCrossScreenTransitionState()
    tiledPids = []; tiledAppPathPrefixes = []; tiledOwnerNames = []; tiledBundleIds = []; cachedRelatedPids = []; relatedPidsDirty = true
    handledOffScreenAXPopupKeys = []; lastTiledEntityIds = []; childWindowWatchTask?.cancel(); childWindowWatchTask = nil
    if !store.ribbonDisplayedIds.isEmpty { store.ribbonDisplayedIds = [] }
    store.ribbonEffectiveColumns = store.ribbonMaxColumns; store.ribbonAnchorEntityId = nil; store.tilingEngine.isPerimeterModeActive = false

    let mainWin = reactivateMainWindow ? store.tilingEngine.mainMacStageWindow() : nil
    if let mainWin {
      mainWin.ignoresMouseEvents = false; mainWin.level = .normal; mainWin.alphaValue = 1
      if let bd = backdropWindow, bd.isVisible, mainWin.screen === bd.screen { mainWin.order(.below, relativeTo: bd.windowNumber) } else { mainWin.makeKeyAndOrderFront(nil) }
    }
    for case let w? in [topPanel, rightDrawerPanel, ribbonScrollPanel, backdropWindow] as [NSWindow?] { animateOut(w) }
    toastPanel?.orderOut(nil); centerCliPanel?.orderOut(nil); modalOverlayPanel?.orderOut(nil); removeRibbonWheelMonitor()
    store.tilingEngine.undockAndRestore(reactivateMacStage: reactivateMainWindow, restoreWindows: restoreWindows, waitTimeoutSeconds: waitTimeoutSeconds)
    if let mainWin {
      NSApp.activate(ignoringOtherApps: true)
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.transitionOut + 0.02) { [weak self, weak mainWin] in
        MainActor.assumeIsolated { if self?.isActive != true { mainWin?.makeKeyAndOrderFront(nil) } }
      }
    }
  }

  func shutdown(waitTimeoutSeconds: Double = 0) {
    deactivateIfNeeded(reactivateMainWindow: false, restoreWindows: true, waitTimeoutSeconds: waitTimeoutSeconds)
    if let obs = screenParamsObserver { NotificationCenter.default.removeObserver(obs); screenParamsObserver = nil }
    for obs in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
    workspaceObservers.removeAll(); removeRibbonWheelMonitor()
    for case let w? in [topPanel, toastPanel, rightDrawerPanel, ribbonScrollPanel, transitionVeilPanel, centerCliPanel, modalOverlayPanel, backdropWindow] as [NSWindow?] { w.close() }
    topPanel = nil; toastPanel = nil; rightDrawerPanel = nil; ribbonScrollPanel = nil; transitionVeilPanel = nil; centerCliPanel = nil; modalOverlayPanel = nil; backdropWindow = nil
  }
  private func animateIn(_ window: NSWindow?, offset: CGSize) {
    guard let window, window.isVisible else { return }
    let target = window.frame; window.alphaValue = 0
    if offset != .zero { window.setFrame(target.offsetBy(dx: offset.width, dy: offset.height), display: false) }
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = Self.transitionIn; ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.0)
      window.animator().alphaValue = 1; if offset != .zero { window.animator().setFrame(target, display: true) }
    }
  }
  private func animateOut(_ window: NSWindow, slideX: CGFloat = 0, shouldKeepVisible: (() -> Bool)? = nil) {
    guard window.isVisible else { return }
    window.ignoresMouseEvents = true; let startFrame = window.frame
    let finish: () -> Void = { [weak self, weak window] in
      guard let window, window.isVisible else { return }
      if !(shouldKeepVisible?() ?? (self?.isActive == true)) { window.orderOut(nil) }
      window.alphaValue = 1; window.ignoresMouseEvents = false
    }
    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = Self.transitionOut
      if slideX != 0 { ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) }
      window.animator().alphaValue = 0
      if slideX != 0 { window.animator().setFrame(startFrame.offsetBy(dx: slideX, dy: 0), display: true) }
    }, completionHandler: { MainActor.assumeIsolated { finish() } })
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.transitionOut + 0.17) { finish() }
  }
  @discardableResult
  private func beginMorphVeil(frame veilFrame: NSRect, fromRects: [NSRect], toRects: [NSRect], entityIds: [String]) -> Int {
    veilGeneration &+= 1; let gen = veilGeneration; guard let panel = transitionVeilPanel else { return gen }
    let fromLocal = StageLayout.backdropLocalRects(fromRects, in: veilFrame), toLocal = StageLayout.backdropLocalRects(toRects, in: veilFrame)
    panel.setFrame(veilFrame, display: false)
    var noAnim = Transaction(); noAnim.disablesAnimations = true
    withTransaction(noAnim) { veilWellEntityIds = entityIds; veilWellRects = fromLocal }
    let wasVis = panel.isVisible; if !wasVis { panel.alphaValue = 0 }
    if let tp = topPanel, tp.isVisible { panel.order(.below, relativeTo: tp.windowNumber) } else { panel.orderFrontRegardless() }
    if let rp = rightDrawerPanel, rp.isVisible { panel.order(.below, relativeTo: rp.windowNumber) }
    if !wasVis { NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.10; ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0); panel.animator().alphaValue = 1 } }
    else { panel.alphaValue = 1 }
    DispatchQueue.main.async { [weak self] in if let self, self.isActive, self.veilGeneration == gen { self.veilWellRects = toLocal } }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in if let self, self.veilGeneration == gen, self.veilDismissStartedGen != gen { self.dismissMorphVeil(generation: gen, delay: 0) } }
    return gen
  }
  private func dismissMorphVeil(generation gen: Int, delay: TimeInterval) {
    let startFade: () -> Void = { [weak self] in
      guard let self, self.veilGeneration == gen, self.veilDismissStartedGen != gen else { return }
      self.veilDismissStartedGen = gen
      guard let panel = self.transitionVeilPanel, panel.isVisible else { self.veilWellRects = []; self.veilWellEntityIds = []; return }
      let finish: () -> Void = { [weak self, weak panel] in
        guard let self, let panel, self.veilGeneration == gen else { return }
        panel.orderOut(nil); panel.alphaValue = 1; self.veilWellRects = []; self.veilWellEntityIds = []
      }
      NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = 0.22; ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0); panel.animator().alphaValue = 0 }, completionHandler: { MainActor.assumeIsolated { finish() } })
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { finish() }
    }
    if delay > 0.005 { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { startFade() } } else { startFade() }
  }
  // MARK: - Panel Factory & Wheel Monitor
  private func makeHostView<V: View>(_ rootView: V, allowsKey: Bool = false) -> NSView {
    let hv = FirstMouseHostingView(rootView: rootView, allowsKey: allowsKey); hv.sizingOptions = []; return hv
  }
  private func makePanel<V: View>(rect: NSRect, level: NSWindow.Level = .floating, allowKey: Bool = false, ignoresMouse: Bool = false, hasShadow: Bool = true, floating: Bool = true, minSize: NSSize? = nil, rootView: V) -> StageFloatingPanel {
    let p = StageFloatingPanel(contentRect: rect, allowImmediateKey: allowKey)
    p.level = level; p.ignoresMouseEvents = ignoresMouse; p.hasShadow = hasShadow; p.isFloatingPanel = floating
    if let minSize { p.minSize = minSize }
    p.contentView = makeHostView(rootView, allowsKey: allowKey); return p
  }

  private func ensureWindowsCreated(visible: NSRect) {
    let topH = StageLayout.effectiveTopBarHeight(showQuota: store.showQuotaStrip, showMarquee: store.showActivityMarquee)
    if backdropWindow == nil { let bd = StageBackdropWindow(contentRect: visible); bd.contentView = makeHostView(PerimeterBackdropHostView(controller: self).environmentObject(store)); backdropWindow = bd }
    if topPanel == nil { topPanel = makePanel(rect: NSRect(x: visible.minX, y: visible.maxY - topH, width: visible.width, height: topH), allowKey: true, hasShadow: false, rootView: PerimeterPanelHostView(kind: .topBar, controller: self).environmentObject(store)) }
    if toastPanel == nil { toastPanel = makePanel(rect: NSRect(x: visible.midX - 240, y: visible.minY + 18, width: 480, height: 36), ignoresMouse: true, hasShadow: false, rootView: PerimeterGatedHostView(controller: self, check: { $0.isToastVisible }) { PerimeterPanelHostView(kind: .toast, controller: self).environmentObject(self.store) }) }
    if rightDrawerPanel == nil { rightDrawerPanel = makePanel(rect: NSRect(x: visible.maxX - StageLayout.rightDrawerWidth, y: visible.minY + StageLayout.ribbonScrollBarHeight, width: StageLayout.rightDrawerWidth, height: max(200, visible.height - topH - StageLayout.ribbonScrollBarHeight)), allowKey: true, hasShadow: false, rootView: PerimeterPanelHostView(kind: .rightDrawer, controller: self).environmentObject(store)) }
    if ribbonScrollPanel == nil { ribbonScrollPanel = makePanel(rect: NSRect(x: visible.minX, y: visible.minY, width: visible.width, height: StageLayout.ribbonScrollBarHeight), hasShadow: false, minSize: NSSize(width: 200, height: StageLayout.ribbonScrollBarHeight), rootView: PerimeterPanelHostView(kind: .ribbonBar, controller: self).environmentObject(store)) }
    if transitionVeilPanel == nil { transitionVeilPanel = makePanel(rect: visible, ignoresMouse: true, hasShadow: false, rootView: PerimeterGatedHostView(controller: self, check: { !$0.veilWellRects.isEmpty }) { StageTransitionVeilHostView(controller: self).environmentObject(self.store) }) }
    if centerCliPanel == nil { centerCliPanel = makePanel(rect: NSRect(x: visible.minX + 96, y: visible.minY + 12, width: 700, height: 500), level: .normal, floating: false, rootView: PerimeterGatedHostView(controller: self, check: { $0.isCenterFallbackVisible }) { PerimeterPanelHostView(kind: .centerFallback, controller: self).environmentObject(self.store) }) }
    if modalOverlayPanel == nil { modalOverlayPanel = makePanel(rect: NSRect(x: visible.midX - 300, y: visible.midY - 220, width: 600, height: 440), level: .modalPanel, allowKey: true, rootView: PerimeterGatedHostView(controller: self, check: { $0.isModalVisible }) { PerimeterPanelHostView(kind: .modal, controller: self).environmentObject(self.store) }) }
  }

  private func installRibbonWheelMonitorIfNeeded() {
    guard ribbonWheelMonitor == nil else { return }
    ribbonWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
      guard let self, self.isActive, self.store.viewMode == .stage, let bar = self.ribbonScrollPanel, bar.isVisible, event.window === bar else { return event }
      let rawDelta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? -event.scrollingDeltaX : -event.scrollingDeltaY
      guard abs(rawDelta) > 0.5 else { return nil }
      self.wheelAccumDelta += rawDelta; let now = CFAbsoluteTimeGetCurrent()
      if abs(self.wheelAccumDelta) >= (event.hasPreciseScrollingDeltas ? 28 : 1.5) && now - self.lastWheelStepAt >= 0.22 {
        let dir = self.wheelAccumDelta > 0 ? 1 : -1; self.wheelAccumDelta = 0; self.lastWheelStepAt = now
        self.store.scrollRibbon(delta: dir, silentAtEdge: true)
      }
      if event.phase == .ended || event.phase == .cancelled { self.wheelAccumDelta = 0 }
      return nil
    }
  }

  private func removeRibbonWheelMonitor() {
    if let m = ribbonWheelMonitor { NSEvent.removeMonitor(m); ribbonWheelMonitor = nil }
    wheelAccumDelta = 0
  }
}

// MARK: - SwiftUI Host Views Mounted in Perimeter Panels
private enum PerimeterPanelKind { case topBar, toast, rightDrawer, ribbonBar, centerFallback, modal }

private struct PerimeterGatedHostView<Content: View>: View {
  @ObservedObject var controller: PerimeterStageController
  let check: (PerimeterStageController) -> Bool
  @ViewBuilder let content: () -> Content
  var body: some View { if check(controller) { content() } else { Color.clear } }
}

private struct PerimeterPanelHostView: View {
  @EnvironmentObject var store: MissionStore
  let kind: PerimeterPanelKind
  @ObservedObject var controller: PerimeterStageController
  var body: some View {
    let palette = StagePalette(theme: store.theme)
    Group {
      switch kind {
      case .ribbonBar: if store.viewMode == .stage { RibbonBottomScrollBarView() } else { Color.clear }
      case .topBar:
        if store.viewMode != .stage { Color.clear } else {
          AmbientHeaderView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
              ZStack {
                if store.stageBarsDynamicBackground { StageBarDynamicBackdropView(theme: store.theme, edge: .top) }
                else { Rectangle().fill(.ultraThinMaterial).overlay(Rectangle().fill(palette.panelBg)) }
                // BUG-100: Borderless spring-gliding ambient spotlight inside the top bar (zero colored lines on app edges).
                GeometryReader { geo in
                  if controller.activeWellRectsInTopBar.count >= 2,
                     let seg = StageViewMath.activeColumnIndicatorSegment(
                       wells: controller.activeWellRectsInTopBar,
                       wellEntityIds: controller.wellEntityIds,
                       activeEntityId: store.activeEntityId,
                       topBarWidth: Double(geo.size.width)
                     ), seg.width > 0 {
                    let isPinned = !store.activeEntityId.isEmpty && store.ribbonPinnedIds.contains(store.activeEntityId)
                    let auraColor = isPinned ? palette.ribbonPinTint : (palette.isDark ? Color.white : palette.accent)
                    let auraW = min(max(120, seg.width * 0.56), seg.width)
                    let auraH = max(24, geo.size.height * 0.72)
                    let auraX = seg.minX + (seg.width - auraW) * 0.5
                    Capsule()
                      .fill(
                        LinearGradient(
                          colors: [.clear, auraColor.opacity(palette.isDark ? 0.12 : 0.09), .clear],
                          startPoint: .leading,
                          endPoint: .trailing
                        )
                      )
                      .frame(width: auraW, height: auraH)
                      .blur(radius: 14)
                      .offset(x: auraX, y: (geo.size.height - auraH) * 0.5)
                      .animation(.spring(response: 0.42, dampingFraction: 0.84), value: seg)
                  }
                }
                .clipped()
                .allowsHitTesting(false)
              }
            }
            .overlay(alignment: .bottom) {
              Rectangle()
                .fill(palette.rimBorder.opacity(0.42))
                .frame(height: 0.5)
                .allowsHitTesting(false)
            }
        }
      case .toast:
        if let toast = store.toastMessage {
          Text(toast).font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary)
            .padding(.horizontal, 14).padding(.vertical, 6).background(.ultraThinMaterial, in: Capsule()).background(palette.cardElevatedBg, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.accent.opacity(0.45), lineWidth: 1))
        } else { Color.clear }
      case .rightDrawer:
        let active = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.focusOrderedEntities(freezeOrder: true).first
        if store.todosOpen { TaskDrawerView(width: StageLayout.rightDrawerWidth) }
        else if store.activeWorkbenchId != nil { CompanionDrawerView(width: StageLayout.rightDrawerWidth) }
        else if let active { FocusClipboardShelfView(shelf: store.shelfService, targetEntity: active) }
      case .centerFallback:
        if let active = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.entities.first {
          EntityCardContentView(entity: active, hideExpandButton: true, onTap: {})
            .overlay(Rectangle().strokeBorder(palette.rimBorder.opacity(0.65), lineWidth: 0.5))
        } else { Color.clear }
      case .modal:
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        Group {
          if store.commandPaletteOpen { CommandPaletteModalView() }
          else if store.settingsOpen { QuickSettingsModalView() }
          else if store.agentRegistryOpen { AgentRegistryModalView() }
          else if let cid = store.cropEditorEntityId, let ent = store.entities.first(where: { $0.id == cid }) { ROICropEditorSheet(entity: ent) }
          else { Color.clear }
        }
        .background(.ultraThinMaterial, in: shape).background(palette.panelBg, in: shape)
        .overlay(shape.strokeBorder(palette.rimBorder, lineWidth: 1)).shadow(color: Color.black.opacity(0.32), radius: 24, y: 10)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity).preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

@MainActor
private func cachedSnapshotHost(_ eid: String, store: MissionStore) -> WindowVideoSinkLayerHost? {
  guard !eid.isEmpty else { return nil }
  let h = store.captureService.layerHost(for: eid)
  return h.latestContents != nil ? h : nil
}

private struct StageWellProxyOverlay: View {
  let entity: StageEntity?, snapshotHost: WindowVideoSinkLayerHost?, palette: StagePalette
  let iconSize: CGFloat, blurRadius: CGFloat, snapshotOpacity: Double, useBehindBlur: Bool
  var body: some View {
    let badge = RoundedRectangle(cornerRadius: useBehindBlur ? 12 : 14, style: .continuous)
    ZStack {
      if useBehindBlur { BehindWindowBlurView(isDark: palette.isDark); Rectangle().fill(palette.cardBg.opacity(palette.isDark ? 0.56 : 0.60)) }
      if let snapshotHost {
        IOSurfaceLayerNSView(host: snapshotHost, contentsGravity: .resizeAspectFill, contentsRect: CGRect(x: 0, y: 0, width: 1, height: 1))
          .blur(radius: blurRadius).opacity(snapshotOpacity).overlay(useBehindBlur ? Color.clear : palette.cardBg.opacity(palette.isDark ? 0.44 : 0.48))
          .clipped()
      }
      if let ent = entity {
        VStack(spacing: useBehindBlur ? 7 : 8) {
          RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: iconSize, cornerRadius: useBehindBlur ? 8 : 10)
          Text(ent.windowBadge ?? ent.name).font(.system(size: useBehindBlur ? 11.5 : 12, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
        }
        .padding(.horizontal, useBehindBlur ? 14 : 16).padding(.vertical, useBehindBlur ? 9 : 12)
        .background(.ultraThinMaterial, in: badge).background(palette.cardElevatedBg.opacity(0.70), in: badge)
        .overlay(badge.strokeBorder(palette.rimBorder.opacity(0.8), lineWidth: 0.8))
      }
    }
  }
}
private struct PerimeterBackdropHostView: View {
  @EnvironmentObject var store: MissionStore
  @ObservedObject var controller: PerimeterStageController
  var body: some View {
    let palette = StagePalette(theme: store.theme), shape = Rectangle()
    let gutterSpecs = StageViewMath.gutterFocusSpecs(
      wells: controller.activeWellRectsInBackdrop,
      wellEntityIds: controller.wellEntityIds,
      activeEntityId: store.activeEntityId,
      columnGap: Double(StageLayout.columnGap)
    )
    ZStack(alignment: .topLeading) {
      AmbientNatureBackgroundView(theme: store.theme, animated: false)
      ForEach(Array(controller.activeWellRectsInBackdrop.enumerated()), id: \.offset) { idx, well in
        let eid = idx < controller.wellEntityIds.count ? controller.wellEntityIds[idx] : ""
        let isActive = !eid.isEmpty && eid == store.activeEntityId
        let pendingEnt = controller.pendingWellIds.contains(eid) ? store.entities.first(where: { $0.id == eid }) : nil
        // BUG-100: Borderless breathing depth behind app windows (zero colored edge strokes).
        shape.fill(palette.cardBg.opacity(isActive ? (palette.isDark ? 0.34 : 0.40) : (palette.isDark ? 0.48 : 0.56)))
          .overlay { if let ent = pendingEnt { StageWellProxyOverlay(entity: ent, snapshotHost: cachedSnapshotHost(eid, store: store), palette: palette, iconSize: 42, blurRadius: 3.5, snapshotOpacity: 0.76, useBehindBlur: false).transition(.opacity.combined(with: .scale(scale: 0.96))) } }
          .frame(width: well.width, height: well.height).offset(x: well.minX, y: well.minY)
      }
      // BUG-100: Whisper-soft vertically feathered neutral divider centered in the 6pt gutter (no colored vertical edge strip).
      ForEach(Array(gutterSpecs.enumerated()), id: \.offset) { _, spec in
        if let firstWell = controller.activeWellRectsInBackdrop.first, firstWell.height > 48 {
          let insetY: CGFloat = min(22, firstWell.height * 0.08)
          Rectangle()
            .fill(
              LinearGradient(
                stops: [
                  .init(color: .clear, location: 0.0),
                  .init(color: palette.rimBorder.opacity(palette.isDark ? 0.22 : 0.14), location: 0.14),
                  .init(color: palette.rimBorder.opacity(palette.isDark ? 0.22 : 0.14), location: 0.86),
                  .init(color: .clear, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
              )
            )
            .frame(width: 0.5, height: max(1, firstWell.height - insetY * 2))
            .offset(x: CGFloat(spec.hairlineX) - 0.25, y: firstWell.minY + insetY)
        }
      }
    }
    .animation(.spring(response: 0.36, dampingFraction: 0.86), value: controller.activeWellRectsInBackdrop)
    .animation(.spring(response: 0.38, dampingFraction: 0.86), value: store.activeEntityId)
    .animation(.easeOut(duration: 0.22), value: controller.pendingWellIds).frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
private struct BehindWindowBlurView: NSViewRepresentable {
  let isDark: Bool
  func makeNSView(context: Context) -> NSVisualEffectView {
    let v = NSVisualEffectView(); v.blendingMode = .behindWindow; v.state = .active; v.material = isDark ? .hudWindow : .popover
    v.wantsLayer = true; v.layer?.cornerRadius = 0; v.layer?.masksToBounds = true; return v
  }
  func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = isDark ? .hudWindow : .popover; v.state = .active }
}
private struct StageTransitionVeilHostView: View {
  @EnvironmentObject var store: MissionStore
  @ObservedObject var controller: PerimeterStageController
  var body: some View {
    let palette = StagePalette(theme: store.theme), shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    ZStack(alignment: .topLeading) {
      ForEach(Array(controller.veilWellRects.enumerated()), id: \.offset) { idx, well in
        let eid = idx < controller.veilWellEntityIds.count ? controller.veilWellEntityIds[idx] : ""
        let ent = store.entities.first(where: { $0.id == eid })
        StageWellProxyOverlay(entity: ent, snapshotHost: cachedSnapshotHost(eid, store: store), palette: palette, iconSize: 34, blurRadius: 5, snapshotOpacity: 0.32, useBehindBlur: true)
          .clipShape(shape)
          .shadow(color: Color.black.opacity(palette.isDark ? 0.22 : 0.08), radius: 14, y: 4)
          .frame(width: max(40, well.width), height: max(40, well.height)).offset(x: well.minX, y: well.minY)
      }
    }
    .animation(.spring(response: 0.34, dampingFraction: 0.88), value: controller.veilWellRects)
    .frame(maxWidth: .infinity, maxHeight: .infinity).preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}
