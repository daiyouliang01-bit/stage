@preconcurrency import ApplicationServices
import Cocoa
import QuartzCore
import SwiftUI

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
  private let allowsKey: Bool
  required init(rootView: Content) { allowsKey = false; super.init(rootView: rootView) }
  init(rootView: Content, allowsKey: Bool) { self.allowsKey = allowsKey; super.init(rootView: rootView) }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }; override var mouseDownCanMoveWindow: Bool { false }; override var needsPanelToBecomeKey: Bool { allowsKey }
}
private final class StageFloatingPanel: NSPanel {
  override var canBecomeKey: Bool { true }; override var canBecomeMain: Bool { false }
  init(contentRect: NSRect, allowImmediateKey: Bool = false) { super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false); isFloatingPanel = true; level = .floating; hidesOnDeactivate = false; becomesKeyOnlyIfNeeded = !allowImmediateKey; backgroundColor = .clear; isOpaque = false; hasShadow = false; collectionBehavior = [.canJoinAllSpaces]; isMovableByWindowBackground = false; animationBehavior = .none }
}
private final class StageBackdropWindow: NSWindow {
  override var canBecomeKey: Bool { false }; override var canBecomeMain: Bool { false }
  init(contentRect: NSRect) { super.init(contentRect: contentRect, styleMask: [.borderless], backing: .buffered, defer: false); identifier = NSUserInterfaceItemIdentifier("MacStageMainBackdrop"); level = .normal; hidesOnDeactivate = false; backgroundColor = NSColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1); isOpaque = true; hasShadow = false; collectionBehavior = [.canJoinAllSpaces]; isMovableByWindowBackground = false; animationBehavior = .none }
}
fileprivate enum StagePanelKind: Hashable, Sendable { case backdrop, topBar, toast, rightDrawer, ribbonBar, transitionVeil, centerFallback, modal }

@MainActor
final class PerimeterStageController: ObservableObject {
  private struct LightboxClampRecord { var firstSeenAt: CFAbsoluteTime; var lastSize: CGSize; var attempts: Int; var lastAttemptAt: CFAbsoluteTime }
  private struct FastStageSyncKey: Equatable {
    let displayID: UInt32
    let screenFrame: CGRect
    let visibleFrame: CGRect
    let prefKey: String
    let prefName: String
    let theme: ThemeTone
    let hasRightDrawer: Bool
    let showQuota: Bool
    let showMarquee: Bool
    let hasToast: Bool
    let commandPaletteOpen: Bool
    let settingsOpen: Bool
    let agentRegistryOpen: Bool
    let hasCropEditor: Bool
    let ribbonMaxColumns: Int
    let ribbonEffectiveColumns: Int
    let ribbonOffset: Int
    let activeEntityId: String
    let ribbonAnchorEntityId: String
    let ribbonPinnedIds: [String]
    let ribbonBaseOrderIds: [String]
    let windowedCount: Int
    let windowedFingerprint: UInt64
  }
  private unowned let store: MissionStore
  @Published private(set) var isActive = false
  @Published var activeWellRectsInBackdrop: [CGRect] = []; @Published var activeWellRectsInTopBar: [CGRect] = []; @Published var wellEntityIds: [String] = []
  @Published var pendingWellIds: Set<String> = []; @Published var veilWellRects: [CGRect] = []; @Published var veilWellEntityIds: [String] = []
  @Published var isToastVisible = false; @Published var isModalVisible = false; @Published var isCenterFallbackVisible = false
  private(set) var lastRibbonSlotRect: CGRect = .zero, autoAdoptedCount = 0, lastAdoptedEntityId: String? = nil, activeColumnIndex: Int? = nil
  private struct PidAppMeta { let bundleId: String; let isRegular: Bool }
  private var tiledPids: Set<pid_t> = [], tiledAppPathPrefixes: [String] = [], tiledOwnerNames: Set<String> = [], tiledBundleIds: Set<String> = [], cachedRelatedPids: Set<pid_t> = [], relatedPidsDirty = true, relatedPidsScanGen: UInt64 = 0
  private var isScreenAsleep = false, isScreenLocked = false, isSuspendedForFullScreenSpace = false
  private var pidAppMetaCache: [pid_t: PidAppMeta] = [:]
  private var popupClampRecords: [Int: LightboxClampRecord] = [:], inFlightPopupWids: Set<Int> = [], hostedLightboxWindowIds: Set<Int> = [], topBarYieldedForPopup = false, bottomBarYieldedForPopup = false, topBarYieldBelowWid: Int? = nil, bottomBarYieldBelowWid: Int? = nil
  private var lastStageSlotRect: NSRect = .zero, lastTiledWellRects: [NSRect] = [], lastTiledEntityRectById: [String: NSRect] = [:], lastTiledColumnWidths: [CGFloat] = [], lastTiledEntityIds: Set<String> = [], lastLayoutSignature = "", lastRibbonFitNote = "", lastTiledColumnCount: Int?
  private var panelFrameCache = PanelFrameDiffCache<StagePanelKind>(), panelFadeGuard = PanelFadeGuard<StagePanelKind>(), lastFastSyncKey: FastStageSyncKey? = nil
  private var pinnedStageScreen: NSScreen?, pinnedStageDisplayID: CGDirectDisplayID?, backdropWindow: StageBackdropWindow?, panels: [StagePanelKind: StageFloatingPanel] = [:]
  private var veilGeneration = 0, veilDismissStartedGen = -1, backdropRaiseGeneration: UInt64 = 0, lastBackdropAnchorWid: Int? = nil
  private var lastSandwichedHealAt: CFAbsoluteTime = 0, lastProgrammaticSwitchAt: CFAbsoluteTime = 0, lastExternalAdoptionAt: CFAbsoluteTime = 0, lastWindowReplacementAt: CFAbsoluteTime = 0, lastOutOfSlotHealAt: CFAbsoluteTime = 0
  private var outOfSlotHealCountForSig: [String: Int] = [:], replacementAttemptsByKey: [String: Int] = [:]
  private var pendingSamePidAdoptWid: Int = 0, pendingSamePidAdoptExpiresAt: CFAbsoluteTime = 0, samePidAdoptTask: Task<Void, Never>? = nil
  private var samePidGraceRetryWork: DispatchWorkItem? = nil, displayHotplugRetryWork: DispatchWorkItem? = nil, displayHotplugRetryCount = 0
  private var wakeRelayoutWork: DispatchWorkItem? = nil, externalLaunchWorkItems: [DispatchWorkItem] = []
  private var lastCompositeSnapshot: (at: Double, ids: [Int], image: NSImage)? = nil
  private let relatedPidsQueue = DispatchQueue(label: "macstage.stage.relatedpids", qos: .utility)
  private let backdropRaiseQueue = DispatchQueue(label: "macstage.stage.raise", qos: .userInitiated)
  nonisolated(unsafe) private var screenParamsObserver: NSObjectProtocol?, workspaceObservers: [NSObjectProtocol] = [], distributedObservers: [NSObjectProtocol] = []
  private static let transitionIn: TimeInterval = 0.24, transitionOut: TimeInterval = 0.16
  private static func monoNow() -> CFAbsoluteTime { ProcessInfo.processInfo.systemUptime }
  private var isStageSuspended: Bool { isScreenAsleep || isScreenLocked || isSuspendedForFullScreenSpace }
  deinit {
    if let o = screenParamsObserver { NotificationCenter.default.removeObserver(o) }
    for o in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
    for o in distributedObservers { DistributedNotificationCenter.default().removeObserver(o) }
  }

  nonisolated static func canAttemptWindowReplacement(attempts: Int, maxAttempts: Int = 2) -> Bool { attempts < maxAttempts }
  nonisolated static func selectForegroundCGWindow(candidates: [(wid: Int, rect: CGRect)], belongsToTiledApp: Bool, mainWindowIds: Set<Int>, stageBounds: CGRect?) -> (wid: Int, rect: CGRect)? {
    let valid = candidates.filter { $0.wid > 0 && StageLayout.isFiniteRect($0.rect) && $0.rect.width >= 60 && $0.rect.height >= 20 }; guard let first = valid.first else { return nil }
    if belongsToTiledApp { return valid.first { mainWindowIds.contains($0.wid) || ($0.rect.width >= WindowCapabilities.minPopupWidth && $0.rect.height >= WindowCapabilities.minPopupHeight) } ?? first }
    let m = valid.filter { StageLayout.isManageableWindowSize(width: $0.rect.width, height: $0.rect.height) }; return stageBounds.flatMap { sq in m.first { StageLayout.isForeignWindowInStage(windowRect: $0.rect, stageBounds: sq) } } ?? m.first ?? first
  }
  nonisolated static func isInProgrammaticSwitchGrace(now: CFAbsoluteTime, lastSwitchAt: CFAbsoluteTime, graceSeconds: TimeInterval, isTilingInFlight: Bool) -> Bool { if isTilingInFlight { return true }; guard now.isFinite, lastSwitchAt.isFinite, graceSeconds.isFinite, lastSwitchAt > 0, graceSeconds > 0 else { return false }; let dt = now - lastSwitchAt; return dt >= 0 && dt < graceSeconds }
  nonisolated static func detectTiledWindowReplacement(cgWindows: [(wid: Int, pid: pid_t, rect: CGRect)], tiledWindowIds: Set<Int>, tiledPids: Set<pid_t>, stageBounds: CGRect?) -> (pid: pid_t, newWid: Int, newRect: CGRect)? {
    guard !tiledWindowIds.isEmpty, !tiledPids.isEmpty else { return nil }; let alive = Set(cgWindows.compactMap { tiledWindowIds.contains($0.wid) ? $0.pid : nil })
    for pid in tiledPids.sorted() where pid > 0 && !alive.contains(pid) { if let best = cgWindows.filter({ $0.pid == pid && $0.wid > 0 && StageLayout.isFiniteRect($0.rect) && StageLayout.isManageableWindowSize(width: $0.rect.width, height: $0.rect.height) && (stageBounds == nil || StageLayout.isForeignWindowInStage(windowRect: $0.rect, stageBounds: stageBounds)) }).max(by: { ($0.rect.width * $0.rect.height) < ($1.rect.width * $1.rect.height) }) { return (pid, best.wid, best.rect) } }; return nil
  }
  nonisolated static func isSamePidNewMainWindowCandidate(
    frontWid: Int?,
    belongsToTiledApp: Bool,
    mainWindowIds: Set<Int>,
    hostedLightboxIds: Set<Int>,
    exactEntityMatched: Bool,
    cachedWindowClass: WindowClass?,
    rect: CGRect,
    title: String,
    bundleId: String,
    ownerName: String,
    hasExistingOtherWindowForPid: Bool = false
  ) -> Bool {
    guard (belongsToTiledApp || hasExistingOtherWindowForPid), let wid = frontWid, wid > 0,
          !mainWindowIds.contains(wid), !hostedLightboxIds.contains(wid),
          !exactEntityMatched, StageLayout.isFiniteRect(rect),
          !isTransientSystemOverlayBundleId(bundleId) else { return false }
    if let cached = cachedWindowClass { return cached.isManageableMain }
    let r = rect.standardized
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    if isQuickLookOrPiP(bundleId: bundleId, ownerName: ownerName, title: trimmed) { return false }
    if isMediaPreviewTitle(trimmed, bundleId: bundleId, ownerName: ownerName) { return false }
    guard StageLayout.isManageableWindowSize(width: r.width, height: r.height) else { return false }
    return !trimmed.isEmpty || (r.width >= 320 && r.height >= 220)
  }
  nonisolated static func detectOutOfSlotMainWindow(cgWindows: [(wid: Int, pid: pid_t, rect: CGRect)], tiledWindowIds: Set<Int>, stageSlotQuartz: CGRect?, margin: CGFloat = 10, columnSlotRects: [pid_t: CGRect] = [:], settledFittedRects: [pid_t: CGRect] = [:], windowSlotRects: [Int: CGRect] = [:], windowFittedRects: [Int: CGRect] = [:]) -> (wid: Int, pid: pid_t, rect: CGRect)? {
    guard !tiledWindowIds.isEmpty, let slot = stageSlotQuartz, StageLayout.isFiniteRect(slot), slot.width > 0, slot.height > 0 else { return nil }
    let s = slot.standardized, m: CGFloat = margin.isFinite ? max(4, margin) : 10, escaped: (CGRect, CGRect) -> Bool = { r, b in r.minX < b.minX - m || r.maxX > b.maxX + m || r.minY < b.minY - m || r.maxY > b.maxY + m }
    for w in cgWindows where tiledWindowIds.contains(w.wid) && StageLayout.isFiniteRect(w.rect) {
      let r = w.rect.standardized; if r.width <= s.width + m && r.height <= s.height + m && escaped(r, s) { return (w.wid, w.pid, r) }
      if let rawCol = windowSlotRects[w.wid] ?? columnSlotRects[w.pid], StageLayout.isFiniteRect(rawCol) {
        let col = rawCol.standardized
        if col.width > 0, col.height > 0 {
          if escaped(r, col) { return (w.wid, w.pid, r) }
          let undersized = windowSlotRects[w.wid] != nil && max(col.width - r.width, col.height - r.height) > max(m, 12)
          if undersized || r.width < col.width * 0.55 || r.height < col.height * 0.50 {
            if let rawFit = windowFittedRects[w.wid] ?? settledFittedRects[w.pid], StageLayout.isFiniteRect(rawFit) {
              let fit = rawFit.standardized, tol = max(m, 12)
              if abs(r.minX - fit.minX) <= tol && abs(r.minY - fit.minY) <= tol && abs(r.width - fit.width) <= tol && abs(r.height - fit.height) <= tol { continue }
            }
            return (w.wid, w.pid, r)
          }
        }
      }
    }; return nil
  }
  nonisolated static func fallbackDisplayID(index: Int) -> UInt32 { 0xFFFF_0000 | UInt32(index & 0xFFFF) }
  nonisolated static func isSyntheticDisplayID(_ id: UInt32) -> Bool { (id & 0xFFFF_0000) == 0xFFFF_0000 }
  nonisolated static func backdropAnchorWindowID(lowestMainWid: UInt32?, lowestMainZIndex: Int?, frontPopupWid: UInt32?, frontPopupZIndex: Int?) -> UInt32? { guard let m = lowestMainWid, let p = frontPopupWid else { return lowestMainWid ?? frontPopupWid }; return (lowestMainZIndex != nil && frontPopupZIndex != nil && frontPopupZIndex! < lowestMainZIndex!) ? p : m }
  nonisolated static func isMainWindowCandidate(windowId: Int?, knownMainWindowIds: Set<Int>, matchesAXIdentity: Bool, rect: CGRect, mainRects: [CGRect], tolerance: CGFloat = 18, isSheet: Bool = false, isDialogOrFloating: Bool = false) -> Bool {
    if isSheet || isDialogOrFloating { return false }; if matchesAXIdentity || (windowId.map { knownMainWindowIds.contains($0) } ?? false) { return true }
    return mainRects.contains { abs(rect.minX - $0.minX) < tolerance && abs(rect.minY - $0.minY) < tolerance && abs(rect.width - $0.width) < tolerance && abs(rect.height - $0.height) < tolerance }
  }
  nonisolated static func computePopupSafeQuartzRect(stageSlotAppKit: CGRect, stageQuartz: CGRect, primaryH: CGFloat) -> CGRect {
    let has = StageLayout.isFiniteRect(stageSlotAppKit) && stageSlotAppKit.width > 0 && stageSlotAppKit.height > 0, slot = has ? stageSlotAppKit.standardized : CGRect(x: stageQuartz.minX, y: 0, width: max(0, stageQuartz.width), height: max(0, stageQuartz.height))
    let topB = has ? (primaryH - slot.maxY) : stageQuartz.minY, botT = has ? (primaryH - slot.minY) : stageQuartz.maxY, pad: CGFloat = max(0, botT - topB) >= 8 ? 2 : 0, topY = topB + pad
    return CGRect(x: slot.minX, y: topY, width: slot.width, height: max(0, max(topY, botT - pad) - topY))
  }
  nonisolated static func isPopupOutOfSafeZone(_ rect: CGRect, stage: CGRect, safe: CGRect) -> Bool {
    let f = StageLayout.isFiniteRect, r = rect.standardized, safe = safe.standardized
    return !f(rect) || !f(safe) || r.minX < safe.minX - 3 || r.maxX > safe.maxX + 3 || r.minY < safe.minY - 3 || r.maxY > safe.maxY + 3 || (f(stage) && !stage.standardized.contains(CGPoint(x: r.midX, y: r.midY)))
  }
  nonisolated static func shouldTreatCGWindowAsPopup(wid: Int, mainTiledWids: Set<Int>, siblingDocumentWids: Set<Int>, belongsToTiledApp: Bool, isQuickLook: Bool, rect: CGRect) -> Bool { guard wid > 0, StageLayout.isFiniteRect(rect), !mainTiledWids.contains(wid), !siblingDocumentWids.contains(wid), belongsToTiledApp || isQuickLook else { return false }; return rect.standardized.width >= WindowCapabilities.minPopupWidth && rect.standardized.height >= WindowCapabilities.minPopupHeight }
  nonisolated static func reconcileHandledPopupKeys(previous: Set<String>, seen: Set<String>?, maxEntries: Int = 64) -> Set<String> { guard let seen, !seen.isEmpty else { return [] }; let cap = max(1, maxEntries); return seen.count <= cap ? seen : Set(seen.sorted().prefix(cap)) }

  private static func toQuartz(_ r: CGRect, primaryH: CGFloat) -> CGRect { CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height) }
  private func setIfChanged<T: Equatable>(_ target: inout T, _ val: T) { if target != val { target = val } }
  static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? { (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) } }
  static func currentDisplayDescriptors(from screens: [NSScreen] = NSScreen.screens) -> [StageDisplayDescriptor] {
    var totals: [String: Int] = [:], seen: [String: Int] = [:]; for s in screens { totals[s.localizedName, default: 0] += 1 }
    return screens.enumerated().map { idx, s in
      let raw = s.localizedName, name = (totals[raw] ?? 0) > 1 ? { seen[raw, default: 0] += 1; return "\(raw) #\(seen[raw]!)" }() : raw, real = displayID(for: s), did = real ?? fallbackDisplayID(index: idx), ser: UInt32 = real.map { CGDisplaySerialNumber($0) } ?? 0
      return StageDisplayDescriptor(id: did, name: name, rawName: raw, hardwareKey: (real != nil && ser != 0) ? "\(CGDisplayVendorNumber(did)):\(CGDisplayModelNumber(did)):\(ser)" : "", widthPt: Int(round(s.frame.width)), heightPt: Int(round(s.frame.height)), isPrimary: idx == 0)
    }
  }
  var activeStageQuartzBounds: CGRect? { (pinnedStageScreen ?? backdropWindow?.screen).map { Self.toQuartz($0.frame, primaryH: NSScreen.screens.first?.frame.height ?? 900) } }
  var lastStageSlotQuartzRect: CGRect { guard lastStageSlotRect.width > 0, let h = NSScreen.screens.first?.frame.height else { return .zero }; return Self.toQuartz(lastStageSlotRect, primaryH: h) }
  private func resolvePinnedStageScreen(mainWin: NSWindow?) -> NSScreen? {
    let screens = NSScreen.screens; guard !screens.isEmpty else { return nil }
    let tid = StageLayout.resolveStageDisplayID(available: Self.currentDisplayDescriptors(from: screens), preferredKey: store.stageDisplayPreferenceKey, preferredNameFallback: store.stageDisplayPreferenceName, pinnedDisplayID: isActive ? pinnedStageDisplayID : nil, mainWindowDisplayID: Self.displayID(for: mainWin?.screen), activeMainDisplayID: Self.displayID(for: NSScreen.main))
    let chosen = tid.flatMap { id in screens.first { Self.displayID(for: $0) == id } } ?? mainWin?.screen ?? NSScreen.main ?? screens.first
    pinnedStageScreen = chosen; pinnedStageDisplayID = Self.displayID(for: chosen); return chosen
  }
  private func cancelDeferredStageTasks() {
    samePidAdoptTask?.cancel(); samePidAdoptTask = nil; pendingSamePidAdoptWid = 0; pendingSamePidAdoptExpiresAt = 0
    samePidGraceRetryWork?.cancel(); samePidGraceRetryWork = nil
    displayHotplugRetryWork?.cancel(); displayHotplugRetryWork = nil; displayHotplugRetryCount = 0
    wakeRelayoutWork?.cancel(); wakeRelayoutWork = nil
    for w in externalLaunchWorkItems { w.cancel() }; externalLaunchWorkItems.removeAll()
  }
  private func resetCrossScreenTransitionState() {
    lastLayoutSignature = ""; lastFastSyncKey = nil; lastStageSlotRect = .zero; lastTiledWellRects = []; lastTiledEntityRectById = [:]; lastTiledColumnWidths = []; lastRibbonFitNote = ""; veilGeneration &+= 1; veilDismissStartedGen = veilGeneration; backdropRaiseGeneration &+= 1; lastBackdropAnchorWid = nil; veilWellRects = []; veilWellEntityIds = []
    cancelDeferredStageTasks()
    panelFrameCache.removeAll()
    panels[.transitionVeil]?.orderOut(nil); panels[.transitionVeil]?.alphaValue = 1; popupClampRecords.removeAll(); inFlightPopupWids.removeAll(); hostedLightboxWindowIds.removeAll(); updateBarLevelsForUnresizablePopup(yieldTop: false, yieldBottom: false, belowWid: nil)
  }
  func markProgrammaticSwitch() { lastProgrammaticSwitchAt = Self.monoNow() }
  func recordExternalAdoption(entityId: String) { autoAdoptedCount &+= 1; lastAdoptedEntityId = entityId; lastExternalAdoptionAt = Self.monoNow(); markProgrammaticSwitch() }
  func relocateToPreferredScreen() {
    pinnedStageScreen = nil; pinnedStageDisplayID = nil; resetCrossScreenTransitionState()
    let mainWin = store.tilingEngine.mainMacStageWindow(), chosen = resolvePinnedStageScreen(mainWin: mainWin) ?? NSScreen.main ?? NSScreen.screens.first
    store.tilingEngine.updateDisplayScaleMilli(WindowTilingEngine.screenScaleMilli(chosen))
    if isActive || store.viewMode == .stage { syncStageLayout(forceRetile: true) }
    else if let mainWin, let chosen { let target = StageLayout.unifiedShellFrame(for: chosen.visibleFrame); if target.width > 0, mainWin.frame != target { mainWin.setFrame(target, display: true, animate: false) } }
  }

  private func suspendStageChromeForSpaceOrLock(_ hide: Bool) {
    guard isActive else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if hide {
      backdropWindow?.orderOut(nil)
      for p in panels.values where p.isVisible { p.orderOut(nil) }
      panelFrameCache.removeAll()
    }
    CATransaction.commit()
    if !hide {
      lastFastSyncKey = nil
      lastLayoutSignature = ""
      syncStageLayout(forceRetile: true)
    }
  }
  private func scheduleWakeRelayout() {
    wakeRelayoutWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.isActive, !self.isStageSuspended else { return }
      self.wakeRelayoutWork = nil
      AXWindowGateway.invalidateSnapshotCache()
      self.handleScreenParametersChanged()
    }
    wakeRelayoutWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + StageTiming.wakeRelayoutDelaySeconds, execute: work)
  }
  private func isFrontWindowNativeFullScreen(_ snap: CGWindowSnapshot?) -> Bool {
    guard let snap, StageLayout.isFiniteRect(snap.bounds), let primaryH = NSScreen.screens.first?.frame.height, primaryH > 0 else { return false }
    let r = snap.bounds.standardized
    for s in NSScreen.screens {
      let sQ = Self.toQuartz(s.frame, primaryH: primaryH)
      if abs(r.minX - sQ.minX) <= 2 && abs(r.minY - sQ.minY) <= 2 && abs(r.width - sQ.width) <= 2 && abs(r.height - sQ.height) <= 2 && r.height > s.visibleFrame.height + 8 {
        return true
      }
    }
    return false
  }
  private func handleActiveSpaceChanged() {
    guard isActive, !isScreenAsleep, !isScreenLocked else { return }
    AXWindowGateway.invalidateSnapshotCache()
    let frontApp = NSWorkspace.shared.frontmostApplication
    let ownPid = ProcessInfo.processInfo.processIdentifier
    let frontPid = frontApp?.processIdentifier ?? 0
    if frontPid > 0 && frontPid != ownPid && frontApp?.activationPolicy == .regular {
      let snaps = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true)
      let frontFull = snaps.first(where: { $0.pid == frontPid && $0.alpha > 0.01 && isFrontWindowNativeFullScreen($0) }) != nil
      if frontFull {
        if !isSuspendedForFullScreenSpace {
          isSuspendedForFullScreenSpace = true
          suspendStageChromeForSpaceOrLock(true)
        }
        return
      }
    }
    if isSuspendedForFullScreenSpace {
      isSuspendedForFullScreenSpace = false
      suspendStageChromeForSpaceOrLock(false)
    } else {
      keepFrontTiledAppAboveBackdrop()
    }
  }

  init(store: MissionStore) {
    self.store = store
    store.tilingEngine.onStageWindowsChanged = { [weak self] lost in
      guard let self, self.isActive, !self.isStageSuspended else { return }
      if let anchor = self.store.ribbonAnchorEntityId, lost.contains(anchor) { self.store.ribbonAnchorEntityId = nil }
      if lost.contains(self.store.activeEntityId) {
        let remaining = self.store.ribbonDisplayedIds.first { !lost.contains($0) }
        let next = self.store.ribbonFittedLayout(anchorId: remaining).viewport.visibleIds.first
        self.store.activeEntityId = remaining ?? next ?? ""
      }
      Task { @MainActor [weak self] in
        guard let self, self.isActive else { return }
        await self.store.refreshEntities()
        guard self.isActive, !self.isStageSuspended, !self.store.hasShutDown else { return }
        self.syncStageLayout(forceRetile: true)
      }
    }
    store.tilingEngine.onNativeFullScreenSkipped = { [weak store] _, name in store?.showToast("「\(name)」正处于 macOS 原生全屏，退出全屏后可编入舞台") }
    screenParamsObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.handleScreenParametersChanged() } }
    let specs: [(NSNotification.Name, @MainActor (PerimeterStageController, Notification) -> Void)] = [
      (NSWorkspace.didLaunchApplicationNotification, { s, n in s.relatedPidsDirty = true; if s.isActive && !s.isStageSuspended, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { s.handleExternalLaunchNotification(app) } }),
      (NSWorkspace.didTerminateApplicationNotification, { s, n in
        if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
          let pid = app.processIdentifier
          s.pidAppMetaCache.removeValue(forKey: pid)
          s.tiledPids.remove(pid)
          s.replacementAttemptsByKey = s.replacementAttemptsByKey.filter { !$0.key.hasPrefix("\(pid):") }
          s.store.tilingEngine.handleProcessTerminated(pid: pid)
        }
        s.relatedPidsDirty = true
        if s.isActive && !s.isStageSuspended { s.keepFrontTiledAppAboveBackdrop() }
      }),
      (NSWorkspace.screensDidSleepNotification, { s, _ in s.isScreenAsleep = true }),
      (NSWorkspace.willSleepNotification, { s, _ in s.isScreenAsleep = true }),
      (NSWorkspace.screensDidWakeNotification, { s, _ in s.isScreenAsleep = false; if s.isActive && !s.isScreenLocked { s.scheduleWakeRelayout() } }),
      (NSWorkspace.didWakeNotification, { s, _ in s.isScreenAsleep = false; if s.isActive && !s.isScreenLocked { s.scheduleWakeRelayout() } }),
      (NSWorkspace.sessionDidResignActiveNotification, { s, _ in s.isScreenLocked = true; if s.isActive { s.suspendStageChromeForSpaceOrLock(true) } }),
      (NSWorkspace.sessionDidBecomeActiveNotification, { s, _ in s.isScreenLocked = false; if s.isActive && !s.isScreenAsleep { s.suspendStageChromeForSpaceOrLock(false) } }),
      (NSWorkspace.activeSpaceDidChangeNotification, { s, _ in s.handleActiveSpaceChanged() }),
      (NSWorkspace.didActivateApplicationNotification, { s, _ in
        guard s.isActive && !s.isScreenAsleep && !s.isScreenLocked else { return }
        AXWindowGateway.invalidateSnapshotCache()
        if s.isSuspendedForFullScreenSpace { s.handleActiveSpaceChanged() } else { s.keepFrontTiledAppAboveBackdrop() }
      }),
    ]
    workspaceObservers = specs.map { name, fn in NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in MainActor.assumeIsolated { if let self { fn(self, note) } } } }
    let dnc = DistributedNotificationCenter.default()
    distributedObservers = [
      dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { guard let self else { return }; self.isScreenLocked = true; if self.isActive { self.suspendStageChromeForSpaceOrLock(true) } }
      },
      dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { guard let self else { return }; self.isScreenLocked = false; if self.isActive && !self.isScreenAsleep { self.suspendStageChromeForSpaceOrLock(false) } }
      },
    ]
  }
  private func handleExternalLaunchNotification(_ app: NSRunningApplication) {
    let pid = app.processIdentifier, bid = app.bundleIdentifier ?? ""
    guard isActive, !isStageSuspended, !store.hasBlockingModal, pid > 0, pid != ProcessInfo.processInfo.processIdentifier, app.activationPolicy == .regular, !isTransientSystemOverlayBundleId(bid) else { return }
    if externalLaunchWorkItems.count > 24 { for w in externalLaunchWorkItems.prefix(externalLaunchWorkItems.count - 16) { w.cancel() }; externalLaunchWorkItems.removeFirst(externalLaunchWorkItems.count - 16) }
    for delay in StageTiming.externalLaunchCheckDelaysSeconds {
      let work = DispatchWorkItem { [weak self, weak app] in
        guard let self, self.isActive, !self.isStageSuspended else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid || app?.isActive == true { self.keepFrontTiledAppAboveBackdrop() }
      }
      externalLaunchWorkItems.append(work)
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }
  private func handleScreenParametersChanged() {
    store.refreshAvailableDisplays()
    guard isActive else {
      if let mainWin = store.tilingEngine.mainMacStageWindow(), mainWin.isVisible, !mainWin.styleMask.contains(.fullScreen), let vis = (mainWin.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
        let target = StageLayout.unifiedShellFrame(for: vis); if target.width > 0, mainWin.frame != target { mainWin.setFrame(target, display: true, animate: false) }
      }; return
    }
    if let p = pinnedStageScreen, !NSScreen.screens.contains(where: { $0 === p }) { pinnedStageScreen = pinnedStageDisplayID.flatMap { id in NSScreen.screens.first { Self.displayID(for: $0) == id } } }
    if pinnedStageScreen == nil || (!store.stageDisplayPreferenceKey.isEmpty && StageLayout.resolveStageDisplayID(available: Self.currentDisplayDescriptors(), preferredKey: store.stageDisplayPreferenceKey, preferredNameFallback: store.stageDisplayPreferenceName, pinnedDisplayID: pinnedStageDisplayID, mainWindowDisplayID: nil, activeMainDisplayID: nil) != pinnedStageDisplayID) { pinnedStageScreen = nil; pinnedStageDisplayID = nil }
    resetCrossScreenTransitionState(); store.tilingEngine.updateDisplayScaleMilli(WindowTilingEngine.screenScaleMilli(pinnedStageScreen ?? NSScreen.main ?? NSScreen.screens.first)); syncStageLayout(forceRetile: true)
  }
  private func makeFastSyncKey(screen: NSScreen, displayID: UInt32) -> FastStageSyncKey {
    var count = 0
    var hash: UInt64 = 14_695_981_039_346_656_037
    for e in store.entities where e.windowCount > 0 && e.pid > 0 {
      count += 1
      for b in e.id.utf8 { hash = (hash ^ UInt64(b)) &* 1_099_511_628_211 }
      hash = (hash ^ UInt64(bitPattern: Int64(e.pid))) &* 1_099_511_628_211
      hash = (hash ^ UInt64(bitPattern: Int64(e.windowId ?? 0))) &* 1_099_511_628_211
    }
    return FastStageSyncKey(
      displayID: displayID,
      screenFrame: screen.frame,
      visibleFrame: screen.visibleFrame,
      prefKey: store.stageDisplayPreferenceKey,
      prefName: store.stageDisplayPreferenceName,
      theme: store.theme,
      hasRightDrawer: store.shouldShowRightDrawerNow,
      showQuota: store.showQuotaStrip,
      showMarquee: store.showActivityMarquee,
      hasToast: store.toastMessage != nil,
      commandPaletteOpen: store.commandPaletteOpen,
      settingsOpen: store.settingsOpen,
      agentRegistryOpen: store.agentRegistryOpen,
      hasCropEditor: store.cropEditorEntityId != nil,
      ribbonMaxColumns: store.ribbonMaxColumns,
      ribbonEffectiveColumns: store.ribbonEffectiveColumns,
      ribbonOffset: store.ribbonOffset,
      activeEntityId: store.activeEntityId,
      ribbonAnchorEntityId: store.ribbonAnchorEntityId ?? "",
      ribbonPinnedIds: store.ribbonPinnedIds,
      ribbonBaseOrderIds: store.ribbonBaseOrderIds,
      windowedCount: count,
      windowedFingerprint: hash
    )
  }
  private func cancelWindowAlphaAnimation(_ window: NSWindow, targetAlpha: CGFloat = 1) {
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = 0
      window.animator().alphaValue = targetAlpha
    }
    window.alphaValue = targetAlpha
  }
  private func syncPanel(_ role: StagePanelKind, show: Bool, frame: NSRect, interactive: Bool = true, makeKey: Bool = false) {
    guard let p = panels[role] else { return }
    let nextState = PanelVisualState.sanitized(
      frame: show ? frame : p.frame,
      level: p.level.rawValue,
      alpha: show ? 1.0 : Double(p.alphaValue),
      ignoresMouseEvents: interactive ? false : p.ignoresMouseEvents,
      isVisible: show,
      backgroundColorTag: 0
    )
    let diff = panelFrameCache.commit(nextState, for: role)
    let actualVis = p.isVisible
    if !diff.needsUpdate && actualVis == show && !(show && makeKey) { return }
    guard show else {
      if actualVis { p.orderOut(nil) }
      return
    }
    panelFadeGuard.markShown(role)
    if (diff.ignoresMouseChanged || !actualVis) && interactive && p.ignoresMouseEvents { p.ignoresMouseEvents = false }
    if (diff.alphaChanged || !actualVis || p.alphaValue < 0.999) { cancelWindowAlphaAnimation(p, targetAlpha: 1) }
    if (diff.frameChanged || p.frame != frame) && StageLayout.isFiniteRect(frame) { p.setFrame(frame, display: false, animate: false) }
    if makeKey { if !actualVis { NSApp.activate(ignoringOtherApps: true) }; p.makeKeyAndOrderFront(nil) }
    else if !actualVis { p.orderFrontRegardless() }
  }
  private func scheduleDisplayHotplugRetry() {
    guard displayHotplugRetryCount < 3 else { return }
    displayHotplugRetryCount += 1
    displayHotplugRetryWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.store.viewMode == .stage else { return }
      self.displayHotplugRetryWork = nil
      self.syncStageLayout(forceRetile: true)
    }
    displayHotplugRetryWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + StageTiming.displayHotplugRetryDelaySeconds, execute: work)
  }

  func syncStageLayout(forceRetile: Bool = false, precomputedFit: RibbonStrip.FittedViewport? = nil) {
    guard store.viewMode == .stage else { deactivateIfNeeded(reactivateMainWindow: true, restoreWindows: false); return }
    if isScreenLocked || isSuspendedForFullScreenSpace { return }
    if !forceRetile, precomputedFit == nil, isActive, !lastLayoutSignature.isEmpty,
       let screen = pinnedStageScreen, let did = pinnedStageDisplayID,
       backdropWindow?.isVisible == true,
       makeFastSyncKey(screen: screen, displayID: did) == lastFastSyncKey,
       store.tilingEngine.mainMacStageWindow()?.isVisible != true {
      return
    }
    let mainWin = store.tilingEngine.mainMacStageWindow()
    guard let screen = resolvePinnedStageScreen(mainWin: mainWin) else {
      if isActive {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdropWindow?.orderOut(nil); for p in panels.values where p.isVisible { p.orderOut(nil) }
        CATransaction.commit(); panelFrameCache.removeAll(); scheduleDisplayHotplugRetry()
      }
      return
    }
    let resolvedDisplayID = Self.displayID(for: screen)
    store.tilingEngine.updateDisplayScaleMilli(WindowTilingEngine.screenScaleMilli(screen)); setIfChanged(&store.activeStageDisplayID, resolvedDisplayID)
    let visible = screen.visibleFrame
    guard visible.width >= 660, visible.height >= 440 else {
      if isActive {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdropWindow?.orderOut(nil); for p in panels.values where p.isVisible { p.orderOut(nil) }
        CATransaction.commit(); panelFrameCache.removeAll(); scheduleDisplayHotplugRetry()
      }
      return
    }
    displayHotplugRetryCount = 0; displayHotplugRetryWork?.cancel(); displayHotplugRetryWork = nil
    let bdFrame = NSRect(x: screen.frame.minX, y: screen.frame.minY, width: screen.frame.width, height: max(visible.height, visible.maxY - screen.frame.minY)), entering = !isActive
    isActive = true; store.tilingEngine.isPerimeterModeActive = true; ensureWindowsCreated(visible: visible)
    let shellFrame = StageLayout.unifiedShellFrame(for: visible)
    let hasRightDrawer = store.shouldShowRightDrawerNow, topBarH = StageLayout.effectiveTopBarHeight(showQuota: store.showQuotaStrip, showMarquee: store.showActivityMarquee)
    let layout = StageLayout.compute(visible: visible, hasRightDrawer: hasRightDrawer, topBarHeight: topBarH), stageSlotRect = layout.stageSlot, prevStageSlotRect = lastStageSlotRect; lastStageSlotRect = stageSlotRect
    let hasCenterModal = store.commandPaletteOpen || store.settingsOpen || store.agentRegistryOpen || store.cropEditorEntityId != nil
    let mSz: NSSize = store.commandPaletteOpen ? NSSize(width: 560, height: 440) : (store.settingsOpen ? NSSize(width: 500, height: 470) : (store.agentRegistryOpen ? NSSize(width: 660, height: 490) : NSSize(width: 680, height: 520)))
    let rightDrawerWasVisible = panels[.rightDrawer]?.isVisible == true
    var shouldAnimateRightDrawerIn = false, shouldAnimateRightDrawerOut = false

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let bd = backdropWindow {
      let themeTag = store.theme == .dusk ? 1 : 2
      let bdNext = PanelVisualState.sanitized(frame: bdFrame, level: bd.level.rawValue, alpha: 1.0, ignoresMouseEvents: false, isVisible: true, backgroundColorTag: themeTag)
      let bdDiff = panelFrameCache.commit(bdNext, for: .backdrop)
      panelFadeGuard.markShown(.backdrop)
      if bdDiff.backgroundChanged {
        bd.backgroundColor = store.theme == .dusk ? NSColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1) : NSColor(red: 0.968, green: 0.955, blue: 0.928, alpha: 1)
      }
      if bdDiff.frameChanged && bd.frame != bdFrame { bd.setFrame(bdFrame, display: false, animate: false) }
      if bdDiff.alphaChanged || abs(bd.alphaValue - 1) > 0.001 { cancelWindowAlphaAnimation(bd, targetAlpha: 1) }
      let initialBdAction = MonotonicBackdropPolicy.preTileAction(
        entering: entering,
        backdropVisible: bd.isVisible,
        hasSurvivingTargets: !lastTiledEntityIds.isEmpty || !store.tilingEngine.tiledWindowIds.isEmpty,
        hasPendingTargets: true,
        mainWindowId: (entering && mainWin?.isVisible == true && (mainWin?.windowNumber ?? 0) > 0) ? CGWindowID(mainWin!.windowNumber) : nil,
        lowestVisibleTargetId: nil
      )
      applyBackdropTransitionAction(initialBdAction)
    }
    if let mainWin, mainWin.isVisible, !entering {
      mainWin.orderOut(nil); if shellFrame.width > 0, mainWin.frame != shellFrame { mainWin.setFrame(shellFrame, display: false, animate: false) }
    }
    syncPanel(.topBar, show: true, frame: layout.topBar); setIfChanged(&isToastVisible, store.toastMessage != nil)
    syncPanel(.toast, show: isToastVisible, frame: NSRect(x: visible.midX - 240, y: visible.minY + (layout.showsRibbonScrollBar ? 60 : 18), width: 480, height: 36), interactive: false)
    syncPanel(.ribbonBar, show: layout.showsRibbonScrollBar, frame: layout.ribbonScrollBar)
    if let bar = panels[.ribbonBar] { stageGestures.start(ribbon:bar) }
    windowDrops.setEnabled(!store.tilingEngine.manualReturns.isEmpty && NSScreen.screens.count > 1)
    if let dp = panels[.rightDrawer] {
      if hasRightDrawer {
        syncPanel(.rightDrawer, show: true, frame: layout.rightDrawer)
        if !rightDrawerWasVisible { shouldAnimateRightDrawerIn = true }
      } else if rightDrawerWasVisible {
        if entering { dp.orderOut(nil); panelFrameCache.invalidate(.rightDrawer) } else { shouldAnimateRightDrawerOut = true }
      }
    }
    setIfChanged(&isModalVisible, hasCenterModal)
    syncPanel(.modal, show: hasCenterModal, frame: NSRect(x: visible.midX - mSz.width * 0.5, y: visible.midY - mSz.height * 0.5, width: mSz.width, height: mSz.height), makeKey: true)
    CATransaction.commit()

    if let mainWin, mainWin.isVisible, entering {
      animateFade(mainWin, to: 0, duration: Self.transitionOut) { [weak self, weak mainWin] in if self?.isActive == true { mainWin?.orderOut(nil); if let mainWin, shellFrame.width > 0, mainWin.frame != shellFrame { mainWin.setFrame(shellFrame, display: false, animate: false) } }; mainWin?.alphaValue = 1 }
    }
    if shouldAnimateRightDrawerIn { animateIn(panels[.rightDrawer]) }
    else if shouldAnimateRightDrawerOut, let dp = panels[.rightDrawer] { animateOut(dp, role: .rightDrawer) { [weak self] in self?.store.shouldShowRightDrawerNow == true } }

    lastRibbonSlotRect = stageSlotRect; let maxCols = max(1, min(3, store.ribbonMaxColumns))
    let fitted = (precomputedFit != nil && prevStageSlotRect == stageSlotRect && prevStageSlotRect.width > 0 ? precomputedFit : nil) ?? store.ribbonFittedLayout(slot: stageSlotRect, offset: store.ribbonOffset, currentCap: max(1, min(maxCols, store.ribbonEffectiveColumns)), anchorId: store.ribbonAnchorEntityId ?? store.activeEntityId)
    let vp = fitted.viewport; setIfChanged(&store.ribbonEffectiveColumns, vp.cap); setIfChanged(&store.ribbonOffset, vp.offset); setIfChanged(&store.ribbonIds, vp.visibleIds)
    let byId = Dictionary(store.ribbonWindowedEntities().filter { $0.windowCount > 0 && $0.pid > 0 && !store.tilingEngine.wasReturned($0) }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }), ribbonList = vp.visibleIds.compactMap { byId[$0] }
    let fitNote = fitted.isReduced ? "reduced-\(fitted.desiredCap)->\(vp.cap)-\(Int(stageSlotRect.width))" : ""
    if fitNote != lastRibbonFitNote {
      lastRibbonFitNote = fitNote
      if fitted.isReduced {
        let dCap = fitted.desiredCap, eqW = Int(floor((stageSlotRect.width - StageLayout.columnGap * CGFloat(dCap - 1)) / CGFloat(dCap)))
        let blk = RibbonStrip.viewport(allIds: vp.orderedIds, pinnedIds: store.ribbonPinnedIds, cap: dCap, offset: store.ribbonOffset).visibleIds.compactMap { byId[$0] }.max { store.tilingEngine.knownMinWidth(for: $0) < store.tilingEngine.knownMinWidth(for: $1) }
        let bW = blk.map { Int(ceil(store.tilingEngine.knownMinWidth(for: $0))) } ?? 0
        store.showToast(blk != nil && bW > eqW ? "「\(blk!.windowBadge ?? blk!.name)」最小宽 \(bW)pt > \(dCap) 栏等宽 \(eqW)pt，已自动降为 \(vp.cap) 栏等宽" : "当前屏宽不足以 \(dCap) 栏等宽零重叠，已自动降为 \(vp.cap) 栏等宽")
      }
    }
    let displayedIds = ribbonList.map(\.id); setIfChanged(&store.ribbonDisplayedIds, displayedIds); if !displayedIds.isEmpty && !displayedIds.contains(store.activeEntityId) { store.activeEntityId = displayedIds[0] }
    let targetSlots: [(entity: StageEntity, appKitRect: NSRect)] = ribbonList.isEmpty ? [] : Array(zip(ribbonList, fitted.rects)), showCliFallback = targetSlots.isEmpty
    setIfChanged(&activeWellRectsInBackdrop, StageLayout.backdropLocalRects(showCliFallback ? [stageSlotRect] : targetSlots.map(\.appKitRect), in: bdFrame))
    setIfChanged(&activeWellRectsInTopBar, targetSlots.map { CGRect(x: $0.appKitRect.minX - layout.topBar.minX, y: 0, width: $0.appKitRect.width, height: $0.appKitRect.height) })
    let wellIds = targetSlots.map(\.entity.id); setIfChanged(&wellEntityIds, wellIds); activeColumnIndex = wellIds.firstIndex(of: store.activeEntityId)
    setIfChanged(&isCenterFallbackVisible, showCliFallback)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    syncPanel(.centerFallback, show: showCliFallback, frame: stageSlotRect, interactive: false)
    if showCliFallback {
      let fallbackWid: CGWindowID? = panels[.centerFallback].flatMap { ($0.isVisible && $0.windowNumber > 0) ? CGWindowID($0.windowNumber) : nil }
      let fallbackAction = MonotonicBackdropPolicy.preTileAction(
        entering: false,
        backdropVisible: backdropWindow?.isVisible == true,
        hasSurvivingTargets: false,
        hasPendingTargets: false,
        mainWindowId: fallbackWid,
        lowestVisibleTargetId: nil
      )
      applyBackdropTransitionAction(fallbackAction)
    }
    CATransaction.commit()
    let sig = [store.viewMode.rawValue, "display:\(store.activeStageDisplayID ?? 0)", "top:\(Int(topBarH))", store.activeEntityId, targetSlots.map { "\($0.entity.id):\($0.entity.pid):\($0.entity.windowId ?? 0):\(Int($0.appKitRect.minX)),\(Int($0.appKitRect.minY)),\(Int($0.appKitRect.width))x\(Int($0.appKitRect.height))" }.joined(separator: ";")].joined(separator: "|")
    if let did = resolvedDisplayID { lastFastSyncKey = makeFastSyncKey(screen: screen, displayID: did) }
    guard forceRetile || sig != lastLayoutSignature else { return }; lastLayoutSignature = sig
    let incomingSet = Set(wellIds), colChanged = (lastTiledColumnCount != store.ribbonEffectiveColumns); lastTiledColumnCount = store.ribbonEffectiveColumns
    let oldMaxW = lastTiledColumnWidths.max() ?? 0, newWidths = targetSlots.map(\.appKitRect.width)
    let needsVeil = !entering && !targetSlots.isEmpty && (colChanged || (prevStageSlotRect.width > 0 && abs(prevStageSlotRect.width - stageSlotRect.width) > 40)) && oldMaxW > 0, isWidening = (newWidths.max() ?? 0) > oldMaxW + 60
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let preTileAction = MonotonicBackdropPolicy.preTileAction(
      entering: entering,
      backdropVisible: backdropWindow?.isVisible == true,
      hasSurvivingTargets: !lastTiledEntityIds.intersection(incomingSet).isEmpty,
      hasPendingTargets: !targetSlots.isEmpty,
      mainWindowId: (entering && mainWin?.isVisible == true && (mainWin?.windowNumber ?? 0) > 0) ? CGWindowID(mainWin!.windowNumber) : nil,
      lowestVisibleTargetId: nil
    )
    applyBackdropTransitionAction(preTileAction)
    CATransaction.commit()
    guard !targetSlots.isEmpty else {
      if panels[.transitionVeil]?.isVisible == true { dismissMorphVeil(generation:veilGeneration, delay:0) }
      tiledPids.removeAll()
      tiledOwnerNames.removeAll()
      tiledBundleIds.removeAll()
      tiledAppPathPrefixes.removeAll()
      relatedPidsDirty = true
      lastTiledEntityRectById.removeAll()
      lastTiledEntityIds.removeAll()
      pendingWellIds.removeAll()
      lastTiledWellRects.removeAll()
      return
    }
    tiledPids = Set(targetSlots.map { pid_t($0.entity.pid) }); tiledOwnerNames = Set(targetSlots.map(\.entity.name)); tiledBundleIds = Set(targetSlots.compactMap { $0.entity.bundleId.isEmpty ? nil : $0.entity.bundleId })
    tiledAppPathPrefixes = targetSlots.compactMap { $0.entity.appPath.flatMap { $0.hasSuffix(".app") ? $0 + "/" : nil } }; relatedPidsDirty = true
    let targetRects = targetSlots.map(\.appKitRect), activeVeilGen: Int? = needsVeil ? beginMorphVeil(prevSlot: prevStageSlotRect, layout: layout, slots: targetSlots, toRects: targetRects, entityIds: wellIds) : { if panels[.transitionVeil]?.isVisible == true { dismissMorphVeil(generation: veilGeneration, delay: 0) }; return nil }()
    let incoming = needsVeil ? incomingSet : incomingSet.subtracting(lastTiledEntityIds); lastTiledEntityIds = incomingSet; lastTiledWellRects = targetRects; lastTiledColumnWidths = newWidths
    lastTiledEntityRectById = Dictionary(targetSlots.map { ($0.entity.id, $0.appKitRect) }, uniquingKeysWith: { a, _ in a })
    pendingWellIds = incoming; if !incoming.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in if self?.lastLayoutSignature == sig { self?.pendingWellIds = [] } } }; markProgrammaticSwitch()
    let stageQuartz = Self.toQuartz(screen.frame, primaryH: NSScreen.screens.first?.frame.height ?? 900), prewarmList = RibbonStrip.neighborPrewarmIds(viewport: vp).compactMap { byId[$0] }
    store.tilingEngine.tileRealWindows(slots: targetSlots, activeEntityId: store.activeEntityId, activateTargetApp: !store.hasBlockingModal, backdropWindowNumber: backdropWindow?.windowNumber, stageQuartzBounds: stageQuartz) { [weak self] finalIds, minWChanged in
      guard let self else { return }; self.markProgrammaticSwitch(); self.pendingWellIds = []
      if self.pendingSamePidAdoptWid > 0, finalIds.contains(self.pendingSamePidAdoptWid) { self.pendingSamePidAdoptWid = 0; self.pendingSamePidAdoptExpiresAt = 0 }
      let zFixed = self.anchorBackdropBelowTiledWindows(finalIds, expectedSig: sig); if let g = activeVeilGen { self.dismissMorphVeil(generation: g, delay: isWidening ? 0.08 : 0.03) }
      for d in (zFixed ? StageTiming.backdropDirtyRecheckDelays : [StageTiming.backdropRecheckDelaySeconds]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
          guard let self, self.isActive, self.lastLayoutSignature == sig, !self.store.tilingEngine.isTilingInFlight else { return }
          _ = self.anchorBackdropBelowTiledWindows(finalIds.isEmpty ? self.store.tilingEngine.tiledWindowIds : finalIds, expectedSig: sig)
        }
      }
      if !prewarmList.isEmpty, self.lastLayoutSignature == sig { self.store.tilingEngine.prewarmNeighbors(prewarmList) }
      if minWChanged, self.store.viewMode == .stage { self.syncStageLayout(forceRetile: true) }
    }
  }

  private func applyBackdropTransitionAction(_ action: BackdropTransitionAction, validOnScreenWids: Set<Int>? = nil) {
    guard let bd = backdropWindow else { return }
    switch action {
    case .keepCurrent, .deferUntilTargetsRaised:
      break
    case .anchorBelowWindow(let wid):
      guard wid > 0 else { return }
      let target = Int(wid)
      guard target != bd.windowNumber else { return }
      if let alive = validOnScreenWids, !alive.contains(target) {
        bd.orderBack(nil)
        lastBackdropAnchorWid = nil
        AXWindowGateway.invalidateSnapshotCache()
        return
      }
      bd.order(.below, relativeTo: target)
      lastBackdropAnchorWid = target
      AXWindowGateway.invalidateSnapshotCache()
    case .orderBackSafely:
      bd.orderBack(nil)
      lastBackdropAnchorWid = nil
      AXWindowGateway.invalidateSnapshotCache()
    }
  }
  private func raiseInBackground(refs: [AXUIElement] = [], raiseOrder: [Int] = [], raiseSet: Set<Int> = [], fallbackPids: [pid_t], focusedWid: Int? = nil, forcePromoteFocused: Bool = false, then: @escaping @MainActor @Sendable (PerimeterStageController) -> Void) {
    backdropRaiseQueue.async { [weak self] in
      let orderMap = Dictionary(raiseOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
      var matched: [(order: Int, wid: Int, el: AXUIElement, pid: pid_t)] = []
      for w in refs {
        var rPid: pid_t = 0
        _ = AXUIElementGetPid(w, &rPid)
        if rPid > 0, AXWindowGateway.isPidCircuitOpen(rPid) { continue }
        AXWindowGateway.applyTimeout(w, seconds: 0.3)
        if let wid = AXWindowGateway.windowID(of: w).map(Int.init), raiseSet.contains(wid) {
          matched.append((orderMap[wid] ?? Int.max, wid, w, rPid))
        }
      }
      matched.sort { $0.order < $1.order }
      var raisedWids: Set<Int> = []
      for item in matched {
        let promote = forcePromoteFocused && focusedWid != nil && item.wid == focusedWid
        if promote, item.pid > 0 {
          let appEl = AXUIElementCreateApplication(item.pid)
          AXWindowGateway.applyTimeout(appEl, seconds: 0.35)
          AXWindowGateway.setBool(appEl, attribute: kAXFrontmostAttribute as CFString, value: true)
          _ = NSRunningApplication(processIdentifier: item.pid)?.activate()
        }
        _ = AXWindowGateway.performRaise(of: item.el, makeMain: promote, focus: promote)
        raisedWids.insert(item.wid)
      }
      if raisedWids.isEmpty || (!raiseSet.isEmpty && raisedWids.count < raiseSet.count) {
        for pid in fallbackPids where pid > 0 && !AXWindowGateway.isPidCircuitOpen(pid) { Self.raisePrimaryWindowsSync(pid: pid, allowed:raiseSet) }
      }
      DispatchQueue.main.async { guard let self, self.isActive else { return }; then(self) }
    }
  }
  private func isUntrackedFrontMainWindowAboveBackdrop(
    _ w: CGWindowSnapshot,
    wid: Int,
    seenBd: Bool,
    frontPid: pid_t,
    frontBid: String,
    frontIsRegular: Bool,
    ownPid: pid_t,
    targetSet: Set<Int>,
    knownEntityWids: Set<Int>,
    relatedPids: Set<pid_t>
  ) -> Bool {
    guard !seenBd, frontIsRegular, frontPid > 0, frontPid != ownPid,
          w.pid == frontPid, !targetSet.contains(wid), !knownEntityWids.contains(wid),
          !hostedLightboxWindowIds.contains(wid),
          StageLayout.isManageableWindowSize(width: w.bounds.width, height: w.bounds.height),
          StageLayout.isForeignWindowInStage(windowRect: w.bounds, stageBounds: activeStageQuartzBounds) else { return false }
    let v = preAXClassify(layer: w.layer, alpha: w.alpha, sharingState: w.sharingState, bounds: w.bounds, title: w.title, ownerName: w.ownerName, bundleId: frontBid, isOwnApp: false, isRegularApp: true, isOnscreen: w.isOnscreen, hasMainSibling: relatedPids.contains(w.pid))
    guard v == .needsAXOrMain else { return false }
    if let cached = AXWindowGateway.cachedWindowClass(wid: w.wid, pid: w.pid) { return cached.isManageableMain }
    let trimmed = w.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if isQuickLookOrPiP(bundleId: frontBid, ownerName: w.ownerName, title: trimmed) || isMediaPreviewTitle(trimmed, bundleId: frontBid, ownerName: w.ownerName) { return false }
    return !trimmed.isEmpty || (w.bounds.width >= 320 && w.bounds.height >= 220)
  }
  private func anchorBackdropMonotonicallyAfterRaise(tiledIds: [Int], expectedSig: String) {
    guard isActive, let bd = backdropWindow, lastLayoutSignature == expectedSig else { return }
    let activeIds = tiledIds.isEmpty ? store.tilingEngine.tiledWindowIds : tiledIds
    guard !activeIds.isEmpty else { return }
    let snaps = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true, forceRefresh: true); guard !snaps.isEmpty else { return }
    let bdWid = bd.windowNumber, targetSet = Set(activeIds), relatedPids = currentRelatedTiledPids(), ownPid = ProcessInfo.processInfo.processIdentifier
    let frontApp = NSWorkspace.shared.frontmostApplication, frontPid = frontApp?.processIdentifier ?? 0, frontBid = frontApp?.bundleIdentifier ?? ""
    let frontIsRegular = (frontApp?.activationPolicy == .regular) && !isTransientSystemOverlayBundleId(frontBid)
    let knownEntityWids = Set(store.entities.compactMap(\.windowId).filter { $0 > 0 })
    var seenBd = false, lowestProtectedWid: CGWindowID? = nil, untrackedFrontWid: Int? = nil
    let protectedPendingWid = activePendingSamePidAdoptWid ?? 0
    for w in snaps where w.alpha > 0.01 {
      let wid = Int(w.wid)
      if wid == bdWid { seenBd = true; continue }
      if targetSet.contains(wid) || hostedLightboxWindowIds.contains(wid) || (protectedPendingWid > 0 && wid == protectedPendingWid) {
        lowestProtectedWid = w.wid
        continue
      }
      if isUntrackedFrontMainWindowAboveBackdrop(w, wid: wid, seenBd: seenBd, frontPid: frontPid, frontBid: frontBid, frontIsRegular: frontIsRegular, ownPid: ownPid, targetSet: targetSet, knownEntityWids: knownEntityWids, relatedPids: relatedPids) {
        lowestProtectedWid = w.wid
        if untrackedFrontWid == nil { untrackedFrontWid = wid }
        continue
      }
      if relatedPids.contains(w.pid), AXWindowGateway.cachedWindowClass(wid: w.wid, pid: w.pid) == .mediaLightbox {
        lowestProtectedWid = w.wid
      }
    }
    let aliveWids = Set(snaps.map { Int($0.wid) })
    applyBackdropTransitionAction(MonotonicBackdropPolicy.postRaiseAnchorAction(lowestProtectedWindowId: lowestProtectedWid), validOnScreenWids: aliveWids)
    if let newWid = untrackedFrontWid, !store.hasBlockingModal {
      protectPendingSamePidAdoptWindow(newWid, ttl: 2.2)
      refreshAndAdoptSamePidWindow(pid: frontPid, windowId: newWid, bundleId: frontBid)
    }
  }
  @discardableResult private func anchorBackdropBelowTiledWindows(_ tiledIds: [Int], expectedSig: String? = nil) -> Bool {
    guard isActive, let bd = backdropWindow, !tiledIds.isEmpty else { return false }
    if let expectedSig, lastLayoutSignature != expectedSig { return false }
    let snaps = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true); guard !snaps.isEmpty else { return false }
    let bdWid = bd.windowNumber, targetSet = Set(tiledIds), ownPid = ProcessInfo.processInfo.processIdentifier, relatedPids = currentRelatedTiledPids()
    let frontApp = NSWorkspace.shared.frontmostApplication, frontPid = frontApp?.processIdentifier ?? 0, frontBid = frontApp?.bundleIdentifier ?? ""
    let frontIsRegular = (frontApp?.activationPolicy == .regular) && !isTransientSystemOverlayBundleId(frontBid)
    let knownEntityWids = Set(store.entities.compactMap(\.windowId).filter { $0 > 0 })
    let protectedPendingWid = activePendingSamePidAdoptWid ?? 0
    var seenBd = false, anyTargetBelowBd = false, lowestProtectedWid: CGWindowID? = nil, untrackedFrontWid: Int? = nil
    let stack: [ZOrderWindowEntry] = snaps.compactMap { w in
      let wid = Int(w.wid); if wid == bdWid { seenBd = true; return ZOrderWindowEntry(windowId: wid, bounds: w.bounds, isOwnStageWindow: true) }
      guard w.alpha > 0.01 else { return nil }; let isOwn = (w.pid == ownPid)
      if targetSet.contains(wid) {
        lowestProtectedWid = w.wid; if seenBd { anyTargetBelowBd = true }
        return ZOrderWindowEntry(windowId: wid, bounds: w.bounds, isOwnStageWindow: false)
      }
      if isOwn { return ZOrderWindowEntry(windowId: wid, bounds: w.bounds, isOwnStageWindow: true) }
      let meta = pidAppMeta(for: w.pid)
      let v = preAXClassify(layer: w.layer, alpha: w.alpha, sharingState: w.sharingState, bounds: w.bounds, title: w.title, ownerName: w.ownerName, bundleId: meta.bundleId, isOwnApp: false, isRegularApp: meta.isRegular, isOnscreen: w.isOnscreen, hasMainSibling: relatedPids.contains(w.pid))
      if v == .rejectSystemOverlay || v == .rejectTransientMenu { return nil }
      let cached = AXWindowGateway.cachedWindowClass(wid: w.wid, pid: w.pid); if cached == .transientMenuOrPopover || cached == .systemOverlayOrNotification { return nil }
      let isUntrackedFrontMain = isUntrackedFrontMainWindowAboveBackdrop(w, wid: wid, seenBd: seenBd, frontPid: frontPid, frontBid: frontBid, frontIsRegular: frontIsRegular, ownPid: ownPid, targetSet: targetSet, knownEntityWids: knownEntityWids, relatedPids: relatedPids)
      if isUntrackedFrontMain && untrackedFrontWid == nil { untrackedFrontWid = wid }
      let hosted = isUntrackedFrontMain || hostedLightboxWindowIds.contains(wid) || (protectedPendingWid > 0 && wid == protectedPendingWid) || (cached == .mediaLightbox && relatedPids.contains(w.pid)) || (v == .candidateMediaLightbox && (relatedPids.contains(w.pid) || isQuickLookOrPiP(ownerName: w.ownerName, title: w.title)))
      if hosted { lowestProtectedWid = w.wid; if seenBd { anyTargetBelowBd = true } }
      return ZOrderWindowEntry(windowId: wid, bounds: w.bounds, isOwnStageWindow: false, isHostedLightbox: hosted)
    }
    if let newWid = untrackedFrontWid, !store.hasBlockingModal {
      protectPendingSamePidAdoptWindow(newWid, ttl: 2.2)
      refreshAndAdoptSamePidWindow(pid: frontPid, windowId: newWid, bundleId: frontBid)
    }
    let aliveWids = Set(snaps.map { Int($0.wid) })
    switch computeBackdropZOrderAction(stack: stack, backdropWindowId: bdWid, targetWindowIds: tiledIds, stageBounds: activeStageQuartzBounds) {
    case .noOp: return false
    case .anchorBelow(let anchorWid):
      let postAction = MonotonicBackdropPolicy.postRaiseAnchorAction(lowestProtectedWindowId: anchorWid > 0 ? CGWindowID(anchorWid) : lowestProtectedWid)
      applyBackdropTransitionAction(postAction, validOnScreenWids: aliveWids)
      return false
    case .hoistBackdropThenRaiseTargets(let wids):
      // Raise-Before-Anchor (`INV-066` / `BUG-120`): NEVER hoist backdrop before targets are raised.
      let immediate = MonotonicBackdropPolicy.reconcileAction(
        backdropVisible: bd.isVisible,
        anyTargetBelowBackdrop: anyTargetBelowBd,
        anyForeignAboveBackdrop: true,
        allTargetsPresent: false,
        lowestProtectedWindowId: lowestProtectedWid,
        allProtectedAboveForeign: false
      )
      applyBackdropTransitionAction(immediate, validOnScreenWids: aliveWids)
      let refs = store.tilingEngine.borrowedWindowAXRefs(), pids = Array(tiledPids)
      guard !refs.isEmpty || !pids.isEmpty else { return false }
      backdropRaiseGeneration &+= 1; let raiseGen = backdropRaiseGeneration
      let raiseOrder = tiledIds + wids.filter { !targetSet.contains($0) }
      let sigSnap = expectedSig ?? lastLayoutSignature
      let activeWid = (!store.hasBlockingModal) ? (store.entities.first(where: { $0.id == store.activeEntityId })?.windowId ?? tiledIds.last) : nil
      raiseInBackground(refs: refs, raiseOrder: raiseOrder, raiseSet: Set(wids), fallbackPids: pids, focusedWid: activeWid, forcePromoteFocused: anyTargetBelowBd || tiledIds.count == 1) { ctrl in
        guard ctrl.backdropRaiseGeneration == raiseGen, ctrl.lastLayoutSignature == sigSnap else { return }
        ctrl.anchorBackdropMonotonicallyAfterRaise(tiledIds: tiledIds, expectedSig: sigSnap)
      }
      return true
    }
  }

  private var activePendingSamePidAdoptWid: Int? {
    guard pendingSamePidAdoptWid > 0 else { return nil }
    if Self.monoNow() > pendingSamePidAdoptExpiresAt {
      pendingSamePidAdoptWid = 0
      pendingSamePidAdoptExpiresAt = 0
      return nil
    }
    return pendingSamePidAdoptWid
  }
  private func protectPendingSamePidAdoptWindow(_ wid: Int, ttl: TimeInterval = 2.2) {
    guard wid > 0 else { return }
    pendingSamePidAdoptWid = wid
    pendingSamePidAdoptExpiresAt = Self.monoNow() + ttl
  }
  private func refreshAndAdoptSamePidWindow(pid: pid_t, windowId: Int, bundleId: String) {
    guard isActive, pid > 0, windowId > 0 else { return }
    if pendingSamePidAdoptWid == windowId, let existing = samePidAdoptTask, !existing.isCancelled { return }
    samePidAdoptTask?.cancel()
    protectPendingSamePidAdoptWindow(windowId, ttl: 2.2)
    samePidAdoptTask = Task { @MainActor [weak self] in
      defer {
        if let self, self.pendingSamePidAdoptWid == windowId {
          self.samePidAdoptTask = nil
        }
      }
      for delay in [0.0, 0.12, 0.28, 0.55] {
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        guard !Task.isCancelled, let self, self.isActive, self.store.viewMode == .stage else { return }
        AXWindowGateway.invalidateSnapshotCache()
        await self.store.refreshEntities()
        guard !Task.isCancelled, self.isActive, self.store.viewMode == .stage else { return }
        let win = self.store.ribbonWindowedEntities()
        if let exact = win.first(where: { $0.windowId == windowId }) {
          self.protectPendingSamePidAdoptWindow(windowId, ttl: 1.5)
          self.recordExternalAdoption(entityId: exact.id)
          self.store.adoptExternalEntity(exact.id)
          return
        }
        if NSRunningApplication(processIdentifier: pid)?.isTerminated == true {
          self.pendingSamePidAdoptWid = 0
          self.pendingSamePidAdoptExpiresAt = 0
          return
        }
      }
      _ = bundleId
    }
  }

  private func evaluateForegroundActivationAndAdopt(frontApp: NSRunningApplication?, snapshots: [CGWindowSnapshot], relatedPids: Set<pid_t>, mainSet: Set<Int>) -> Bool {
    let ownPid = ProcessInfo.processInfo.processIdentifier, frontPid = frontApp?.processIdentifier ?? 0, frontBid = frontApp?.bundleIdentifier ?? ""
    guard isActive, !isStageSuspended, frontPid > 0 else { return false }
    let isRegular = frontApp?.activationPolicy == .regular, now = Self.monoNow(), stageQ = activeStageQuartzBounds, frontRelated = relatedPids.contains(frontPid) || (!frontBid.isEmpty && tiledBundleIds.contains(frontBid))
    let frontSnaps = snapshots.filter { $0.pid == frontPid && $0.alpha > 0.01 }
    if let top = frontSnaps.first, store.tilingEngine.manualReturns.contains(StageWindowKey(pid:Int(frontPid), window:Int(top.wid))) {
      return true
    }
    let cands: [(wid: Int, rect: CGRect)] = frontSnaps.compactMap { s in let v = preAXClassify(layer: s.layer, alpha: s.alpha, sharingState: s.sharingState, bounds: s.bounds, title: s.title, ownerName: s.ownerName, bundleId: frontBid, isOwnApp: frontPid == ownPid, isRegularApp: isRegular, isOnscreen: s.isOnscreen, hasMainSibling: frontRelated); return (v == .rejectSystemOverlay || v == .rejectTransientMenu) ? nil : (Int(s.wid), s.bounds) }
    let sel = Self.selectForegroundCGWindow(candidates: cands, belongsToTiledApp: frontRelated, mainWindowIds: mainSet, stageBounds: stageQ), frontWid = sel?.wid, frontRect = sel?.rect, frontSnap = frontWid.flatMap { wid in frontSnaps.first { Int($0.wid) == wid } }
    if let frontWid, store.tilingEngine.manualReturns.contains(StageWindowKey(pid:Int(frontPid),window:frontWid)) {
      return true
    }
    let isOnStage = frontRect.flatMap { r in stageQ.map { StageLayout.isForeignWindowInStage(windowRect: r, stageBounds: $0) } } ?? (NSScreen.screens.count <= 1 || Self.displayID(for: NSScreen.main) == pinnedStageDisplayID)
    let windowed = store.ribbonWindowedEntities()
    let exactWidMatch = frontWid.flatMap { wid in windowed.first { $0.windowId == wid } }
    let cachedFrontClass = frontWid.flatMap { AXWindowGateway.cachedWindowClass(wid: CGWindowID($0), pid: frontPid) }
    let hasOtherWinForPid = frontWid.map { fw in
      windowed.contains { $0.pid == Int(frontPid) && ($0.windowId ?? 0) > 0 && $0.windowId != fw }
    } ?? false
    let isSamePidNewMain = frontSnap.map { s in
      Self.isSamePidNewMainWindowCandidate(
        frontWid: frontWid,
        belongsToTiledApp: frontRelated,
        mainWindowIds: mainSet,
        hostedLightboxIds: hostedLightboxWindowIds,
        exactEntityMatched: exactWidMatch != nil,
        cachedWindowClass: cachedFrontClass,
        rect: s.bounds,
        title: s.title,
        bundleId: frontBid,
        ownerName: s.ownerName,
        hasExistingOtherWindowForPid: hasOtherWinForPid
      )
    } ?? false
    // `BUG-121` / `INV-069`: Never fall back by PID to an old visible/off-stage `baseId` when a same-PID `Cmd+N` new main window (`frontWid ∉ mainSet`) is in front.
    let matchedId: String?
    if isSamePidNewMain {
      matchedId = nil
    } else {
      matchedId = (exactWidMatch ?? windowed.first { $0.pid == Int(frontPid) && (store.ribbonDisplayedIds.contains($0.id) || lastTiledEntityIds.contains($0.id)) } ?? windowed.first { $0.pid == Int(frontPid) } ?? (!frontBid.isEmpty ? windowed.first { $0.bundleId.caseInsensitiveCompare(frontBid) == .orderedSame } : nil))?.id
    }
    let isVis = matchedId.map { store.ribbonDisplayedIds.contains($0) || lastTiledEntityIds.contains($0) } ?? false
    let winClass: WindowClass
    if frontPid == ownPid || !isRegular || isTransientSystemOverlayBundleId(frontBid) { winClass = .systemOverlayOrNotification }
    else if let wid = frontWid, mainSet.contains(wid) { winClass = .adaptiveMain }
    else if let cached = cachedFrontClass { winClass = cached }
    else if isSamePidNewMain { winClass = .adaptiveMain }
    else if let s = frontSnap {
      let trimmed = s.title.trimmingCharacters(in: .whitespacesAndNewlines), siblingDoc = frontRelated && !trimmed.isEmpty && !isMediaPreviewTitle(trimmed, bundleId: frontBid, ownerName: s.ownerName) && exactWidMatch != nil
      winClass = classifyWindowClass(role: "AXWindow", subrole: (!frontRelated || siblingDoc) ? "AXStandardWindow" : "", title: s.title, rect: s.bounds, isMain: !frontRelated || siblingDoc, hasParentWindow: frontRelated && !siblingDoc, hasMainSibling: frontRelated, bundleId: frontBid, ownerName: s.ownerName, isRegularApp: isRegular, layer: s.layer)
    } else { winClass = frontSnaps.isEmpty ? .adaptiveMain : .transientMenuOrPopover }
    let inGrace = Self.isInProgrammaticSwitchGrace(now: now, lastSwitchAt: lastProgrammaticSwitchAt, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: store.tilingEngine.isTilingInFlight)
    let inCooldown = (now - lastExternalAdoptionAt) < StageTiming.externalAdoptionCooldownSeconds
    let isFrontNativeFullScreen = isFrontWindowNativeFullScreen(frontSnap)
    let input = ForegroundActivationInput(frontPid: frontPid, frontBundleId: frontBid, isOwnApp: frontPid == ownPid, isRegularActivationPolicy: isRegular, isTransientSystemOverlay: isTransientSystemOverlayBundleId(frontBid), hasBlockingModal: store.hasBlockingModal, isInProgrammaticGraceWindow: inGrace, isWithinAntiThrashCooldown: inCooldown, isOnStageDisplay: isOnStage, belongsToTiledApp: frontRelated, windowRole: winClass.legacyRole, frontWindowId: frontWid, matchedEntityId: matchedId, isVisibleInCurrentRibbon: isVis, stageActive: isActive, isNativeFullScreen: isFrontNativeFullScreen, isUtilityPalette: winClass.legacyRole == .utility, windowClass: winClass)
    switch classifyForegroundActivation(input) {
    case .alreadyTiledVisible(let eid): setIfChanged(&store.activeEntityId, eid); activeColumnIndex = wellEntityIds.firstIndex(of: eid); return false
    case .adoptNewOrExternalApp(let entityId, let pid, let bundleId):
      if let eid = entityId, store.entities.contains(where: { $0.id == eid && $0.windowCount > 0 && $0.pid > 0 }) {
        if let fw = frontWid, fw > 0 { protectPendingSamePidAdoptWindow(fw, ttl: 1.5) }
        recordExternalAdoption(entityId: eid); store.adoptExternalEntity(eid)
      } else if isSamePidNewMain, let newWid = frontWid {
        lastExternalAdoptionAt = now
        refreshAndAdoptSamePidWindow(pid: pid, windowId: newWid, bundleId: bundleId)
      } else {
        lastExternalAdoptionAt = now; store.refreshAndAdoptForegroundApp(pid: pid, bundleId: bundleId)
      }
      return true
    case .clampTransientPopup: return false
    case .ignoreNonManageable:
      if isSamePidNewMain, let newWid = frontWid, (inGrace || inCooldown), isOnStage, !store.hasBlockingModal, !isFrontNativeFullScreen {
        protectPendingSamePidAdoptWindow(newWid, ttl: 2.2)
        let graceRemain = inGrace ? max(0, StageTiming.programmaticSwitchGraceSeconds - max(0, now - lastProgrammaticSwitchAt)) : 0
        let coolRemain = inCooldown ? max(0, StageTiming.externalAdoptionCooldownSeconds - max(0, now - lastExternalAdoptionAt)) : 0
        let retryDelay = max(0.08, max(graceRemain, coolRemain) + 0.04)
        samePidGraceRetryWork?.cancel()
        let retryWork = DispatchWorkItem { [weak self] in
          guard let self, self.isActive, !self.isStageSuspended else { return }
          self.samePidGraceRetryWork = nil
          AXWindowGateway.invalidateSnapshotCache()
          self.keepFrontTiledAppAboveBackdrop()
        }
        samePidGraceRetryWork = retryWork
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: retryWork)
        return true
      }
      return false
    }
  }

  func keepFrontTiledAppAboveBackdrop() {
    guard isActive, !isStageSuspended, let bd = backdropWindow, bd.isVisible else { return }
    let relatedPids = currentRelatedTiledPids(), ownPid = ProcessInfo.processInfo.processIdentifier, frontApp = NSWorkspace.shared.frontmostApplication
    var frontPid = frontApp?.processIdentifier ?? 0; let frontBid = frontApp?.bundleIdentifier ?? "", frontName = frontApp?.localizedName ?? ""
    let frontRelated = (frontPid > 0 && relatedPids.contains(frontPid)) || (frontPid <= 0 && ((!frontBid.isEmpty && tiledBundleIds.contains(frontBid)) || (!frontName.isEmpty && tiledOwnerNames.contains(frontName))))
    let mainSet = Set(store.tilingEngine.tiledWindowIds), snapshots = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true)
    store.tilingEngine.checkBorrowedWindows(visible: Set(snapshots.map { Int($0.wid) }))
    if frontPid > 0 && frontPid != ownPid && evaluateForegroundActivationAndAdopt(frontApp: frontApp, snapshots: snapshots, relatedPids: relatedPids, mainSet: mainSet) { return }
    if relatedPids.isEmpty || snapshots.isEmpty {
      if !popupClampRecords.isEmpty || !hostedLightboxWindowIds.isEmpty || topBarYieldedForPopup || bottomBarYieldedForPopup {
        hostedLightboxWindowIds.removeAll(); popupClampRecords.removeAll()
        updateBarLevelsForUnresizablePopup(yieldTop: false, yieldBottom: false, belowWid: nil)
      }
      return
    }
    guard frontRelated || frontPid == ownPid || !popupClampRecords.isEmpty || topBarYieldedForPopup || bottomBarYieldedForPopup else { return }
    if frontPid <= 0 && frontRelated, let m = snapshots.first(where: { $0.pid > 0 && relatedPids.contains($0.pid) }) { frontPid = m.pid }

    let primaryH = NSScreen.screens.first?.frame.height ?? 900, stageQ = activeStageQuartzBounds, bdWid = bd.windowNumber, now = Self.monoNow(), total = snapshots.count
    let safeQ = stageQ.map { Self.computePopupSafeQuartzRect(stageSlotAppKit: lastStageSlotRect, stageQuartz: $0, primaryH: primaryH) }
    let protectedPendingWid = activePendingSamePidAdoptWid ?? 0
    var siblingDocWids = Set(store.entities.compactMap(\.windowId).filter { $0 > 0 && !mainSet.contains($0) })
    if protectedPendingWid > 0 { siblingDocWids.insert(protectedPendingWid) }
    let l0Snapshots: [(wid: Int, pid: pid_t, rect: CGRect)] = snapshots.compactMap {
      if store.tilingEngine.manualReturns.contains(StageWindowKey(pid:Int($0.pid), window:Int($0.wid))) { return nil }
      return ($0.alpha > 0.01 && Int($0.wid) != bdWid) ? (Int($0.wid), $0.pid, $0.bounds) : nil }, liveMainPids = Set(l0Snapshots.compactMap { mainSet.contains($0.wid) ? $0.pid : nil })
    if !store.tilingEngine.isTilingInFlight, now - lastWindowReplacementAt >= StageTiming.windowReplacementDebounceSeconds, let rep = Self.detectTiledWindowReplacement(cgWindows: l0Snapshots, tiledWindowIds: mainSet, tiledPids: tiledPids, stageBounds: stageQ) {
      let repKey = "\(rep.pid):\(rep.newWid)", count = replacementAttemptsByKey[repKey, default: 0]
      if Self.canAttemptWindowReplacement(attempts: count) {
        if replacementAttemptsByKey.count >= 64 { replacementAttemptsByKey = replacementAttemptsByKey.filter { k, _ in tiledPids.contains(where: { k.hasPrefix("\($0):") }) } }
        if replacementAttemptsByKey.count >= 64 { replacementAttemptsByKey.removeAll() }
        replacementAttemptsByKey[repKey] = count + 1; lastWindowReplacementAt = now; store.handleTiledAppWindowReplacement(pid: rep.pid, newWindowId: rep.newWid, newRect: rep.newRect); return
      }
    }
    var seenBd = false, lowestMainWid: UInt32?, lowestMainZ: Int?, frontPopupWid: UInt32?, frontPopupZ: Int?, anyMainBelow = false, anyPopupBelow = false, foreignBelow = false, foreignBetween = false
    var sandwichedPids: [pid_t] = [], activeLightboxes: Set<Int> = [], toHandle: [(wid: Int, pid: pid_t, qRect: CGRect, title: String, owner: String)] = [], yieldTop = false, yieldBottom = false, yieldWid: Int?
    for (idx, w) in snapshots.enumerated() {
      let wid = Int(w.wid); if wid == bdWid { seenBd = true; continue }
      if store.tilingEngine.manualReturns.contains(StageWindowKey(pid:Int(w.pid), window:wid)) { continue }
      let z = total - idx, ownerPid = w.pid, r = w.bounds, isQL = isQuickLookOrPiP(ownerName: w.ownerName, title: w.title), belongs = relatedPids.contains(ownerPid) || (!w.ownerName.isEmpty && tiledOwnerNames.contains(w.ownerName))
      if mainSet.contains(wid) {
        if foreignBelow { foreignBetween = true; if ownerPid > 0 && ownerPid != frontPid && !sandwichedPids.contains(ownerPid) { sandwichedPids.append(ownerPid) } }
        lowestMainWid = w.wid; lowestMainZ = z; foreignBelow = false; if seenBd { anyMainBelow = true }; continue
      }
      if protectedPendingWid > 0 && wid == protectedPendingWid {
        frontPopupWid = w.wid; frontPopupZ = z; if seenBd { anyPopupBelow = true }; continue
      }
      let ownerMeta = pidAppMeta(for: ownerPid)
      let pre = preAXClassify(layer: w.layer, alpha: w.alpha, sharingState: w.sharingState, bounds: r, title: w.title, ownerName: w.ownerName, bundleId: ownerMeta.bundleId, isOwnApp: ownerPid == ownPid, isRegularApp: ownerMeta.isRegular, isOnscreen: w.isOnscreen, hasMainSibling: liveMainPids.contains(ownerPid))
      if pre == .rejectSystemOverlay || pre == .rejectTransientMenu { continue }
      let cached = AXWindowGateway.cachedWindowClass(wid: w.wid, pid: ownerPid); if cached == .transientMenuOrPopover || cached == .systemOverlayOrNotification { continue }
      if (isQL || liveMainPids.contains(ownerPid)), (cached == nil || cached == .mediaLightbox), Self.shouldTreatCGWindowAsPopup(wid: wid, mainTiledWids: mainSet, siblingDocumentWids: siblingDocWids, belongsToTiledApp: belongs, isQuickLook: isQL && ownerPid == frontPid, rect: r) {
        activeLightboxes.insert(wid); let oob = stageQ.flatMap { sq in safeQ.map { Self.isPopupOutOfSafeZone(r, stage: sq, safe: $0) } } ?? false
        if frontRelated && ownerPid == frontPid { frontPopupWid = w.wid; frontPopupZ = z; if seenBd { anyPopupBelow = true } }
        guard oob else { popupClampRecords[wid]?.lastSize = r.size; continue }
        let markYield = { if let safe = safeQ { if r.minY < safe.minY - 3 { yieldTop = true }; if r.maxY > safe.maxY + 3 { yieldBottom = true }; yieldWid = yieldWid ?? wid } }
        if isQL { markYield() } else if var rec = popupClampRecords[wid] {
          if abs(r.width - rec.lastSize.width) > 8 || abs(r.height - rec.lastSize.height) > 8 { popupClampRecords[wid] = LightboxClampRecord(firstSeenAt: now, lastSize: r.size, attempts: 1, lastAttemptAt: now); toHandle.append((wid, ownerPid, r, w.title, w.ownerName)) }
          else if now - rec.firstSeenAt <= 3.5 && rec.attempts < 3 && now - rec.lastAttemptAt >= 0.45 { rec.attempts += 1; rec.lastAttemptAt = now; rec.lastSize = r.size; popupClampRecords[wid] = rec; toHandle.append((wid, ownerPid, r, w.title, w.ownerName)) }
          else if rec.attempts >= 2 && ownerPid == frontPid { markYield() }
        } else { popupClampRecords[wid] = LightboxClampRecord(firstSeenAt: now, lastSize: r.size, attempts: 1, lastAttemptAt: now); toHandle.append((wid, ownerPid, r, w.title, w.ownerName)) }
        continue
      }
      if belongs && !siblingDocWids.contains(wid) { continue }
      if ownerPid == frontPid && frontRelated && StageLayout.isManageableWindowSize(width: r.width, height: r.height) {
        frontPopupWid = w.wid; frontPopupZ = z; if seenBd { anyPopupBelow = true }; continue
      }
      if !isQL && r.width >= 60 && r.height >= 20 && lowestMainWid != nil && !seenBd && StageLayout.isForeignWindowInStage(windowRect: r, stageBounds: stageQ) { foreignBelow = true }
    }
    let aliveWids = Set(snapshots.map { Int($0.wid) })
    hostedLightboxWindowIds = activeLightboxes; popupClampRecords = popupClampRecords.filter { activeLightboxes.contains($0.key) }; updateBarLevelsForUnresizablePopup(yieldTop: yieldTop, yieldBottom: yieldBottom, belowWid: yieldWid, validOnScreenWids: aliveWids)
    if (frontRelated || frontPid == ownPid), (anyMainBelow || anyPopupBelow || foreignBelow), let anchor = Self.backdropAnchorWindowID(lowestMainWid: lowestMainWid, lowestMainZIndex: lowestMainZ, frontPopupWid: frontPopupWid, frontPopupZIndex: frontPopupZ), Int(anchor) != bdWid, aliveWids.contains(Int(anchor)) { bd.order(.below, relativeTo: Int(anchor)); lastBackdropAnchorWid = Int(anchor); AXWindowGateway.invalidateSnapshotCache() }
    if foreignBetween, frontRelated, !sandwichedPids.isEmpty, panels[.transitionVeil]?.isVisible != true, AXIsProcessTrusted(), now - lastSandwichedHealAt >= 1.2 {
      lastSandwichedHealAt = now; raiseInBackground(fallbackPids: Array(sandwichedPids.reversed()) + [frontPid]) { $0.anchorBackdropBelowTiledWindows($0.store.tilingEngine.tiledWindowIds) }
    }
    for lb in toHandle { handleStageLightboxIfNeeded(wid: lb.wid, pid: lb.pid, quartzRect: lb.qRect, title: lb.title, ownerName: lb.owner) }
    if NSEvent.pressedMouseButtons == 0, !store.tilingEngine.isTilingInFlight, panels[.transitionVeil]?.isVisible != true, !Self.isInProgrammaticSwitchGrace(now: now, lastSwitchAt: lastProgrammaticSwitchAt, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: false) {
      var colSlotsQ: [pid_t: CGRect] = [:], settledFittedQ: [pid_t: CGRect] = [:], winSlotsQ: [Int: CGRect] = [:], winFittedQ: [Int: CGRect] = [:], dupPids = Set<pid_t>()
      if !lastTiledEntityRectById.isEmpty {
        let entById = Dictionary(store.entities.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (eid, rect) in lastTiledEntityRectById {
          guard let ent = entById[eid], ent.pid > 0 else { continue }
          let pid = pid_t(ent.pid), qRect = Self.toQuartz(rect, primaryH: primaryH)
          let caps = store.tilingEngine.capabilities(for: eid, bundleId: ent.bundleId)
          let isConstrained = caps.converged && (caps.fixedW != nil || caps.fixedH != nil || caps.gridStepW != nil || caps.gridStepH != nil || caps.aspectRatio != nil || caps.maxW != nil || caps.maxH != nil || !caps.resizableW || !caps.resizableH)
          let fittedQ: CGRect? = isConstrained ? Self.toQuartz(fitWindowInSlot(slot: rect, capabilities: caps), primaryH: primaryH) : nil
          if let wid = ent.windowId, wid > 0 {
            winSlotsQ[wid] = qRect
            if let fittedQ { winFittedQ[wid] = fittedQ }
          }
          if colSlotsQ[pid] != nil {
            dupPids.insert(pid)
          } else {
            colSlotsQ[pid] = qRect
            if let fittedQ { settledFittedQ[pid] = fittedQ }
          }
        }
        for dp in dupPids { colSlotsQ.removeValue(forKey: dp); settledFittedQ.removeValue(forKey: dp) }
      }
      if Self.detectOutOfSlotMainWindow(cgWindows: l0Snapshots, tiledWindowIds: mainSet, stageSlotQuartz: lastStageSlotQuartzRect, columnSlotRects: colSlotsQ, settledFittedRects: settledFittedQ, windowSlotRects: winSlotsQ, windowFittedRects: winFittedQ) != nil {
        if now - lastOutOfSlotHealAt >= StageTiming.outOfSlotSelfHealCooldownSeconds, outOfSlotHealCountForSig[lastLayoutSignature, default: 0] < 2 { if outOfSlotHealCountForSig.count > 16 { outOfSlotHealCountForSig.removeAll() }; outOfSlotHealCountForSig[lastLayoutSignature, default: 0] += 1; lastOutOfSlotHealAt = now; syncStageLayout(forceRetile: true) }
      } else if !liveMainPids.isEmpty && !replacementAttemptsByKey.isEmpty { replacementAttemptsByKey = replacementAttemptsByKey.filter { key, _ in !liveMainPids.contains(where: { key.hasPrefix("\($0):") }) } }
    }
  }

  private nonisolated static func copyAppWindows(pid: pid_t, timeout: Float) -> [AXUIElement]? { let app = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(app, seconds: timeout); var ref: CFTypeRef?; return (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success) ? (ref as? [AXUIElement]) : nil }
  private nonisolated static func raisePrimaryWindowsSync(pid: pid_t, allowed:Set<Int>) { guard let wins = copyAppWindows(pid: pid, timeout: 0.3) else { return }; for w in wins.prefix(3) { AXWindowGateway.applyTimeout(w, seconds: 0.3); guard let wid = AXWindowGateway.windowID(of:w), allowed.contains(Int(wid)) else { continue }; if !AXWindowGateway.isMinimized(of: w), let sz = AXWindowGateway.size(of: w), sz.width >= 200, sz.height >= 140 { _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString); break } } }
  private func updateBarLevelsForUnresizablePopup(yieldTop: Bool, yieldBottom: Bool, belowWid: Int?, validOnScreenWids: Set<Int>? = nil) {
    let validWid: Int? = belowWid.flatMap { wid in
      guard wid > 0 else { return nil }
      if let alive = validOnScreenWids, !alive.contains(wid) { return nil }
      return wid
    }
    let effTopWid = yieldTop ? validWid : nil
    let effBotWid = yieldBottom ? validWid : nil
    let effYieldTop = (effTopWid != nil)
    let effYieldBot = (effBotWid != nil)
    if effYieldTop == topBarYieldedForPopup && effYieldBot == bottomBarYieldedForPopup && effTopWid == topBarYieldBelowWid && effBotWid == bottomBarYieldBelowWid {
      return
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    func apply(_ role: StagePanelKind, yield: Bool, targetWid: Int?, state: inout Bool, prevWid: inout Int?) {
      guard let p = panels[role] else { state = false; prevWid = nil; return }
      if yield, let wid = targetWid, wid != p.windowNumber {
        let levelChanged = !state
        let orderChanged = levelChanged || prevWid != wid
        if levelChanged {
          p.level = .normal
          state = true
          panelFrameCache.invalidate(role)
        }
        if orderChanged {
          p.order(.below, relativeTo: wid)
          prevWid = wid
        }
      } else if state {
        p.level = .floating
        p.orderFrontRegardless()
        state = false
        prevWid = nil
        panelFrameCache.invalidate(role)
      }
    }
    apply(.topBar, yield: effYieldTop, targetWid: effTopWid, state: &topBarYieldedForPopup, prevWid: &topBarYieldBelowWid)
    apply(.ribbonBar, yield: effYieldBot, targetWid: effBotWid, state: &bottomBarYieldedForPopup, prevWid: &bottomBarYieldBelowWid)
  }
  private func pidAppMeta(for pid: pid_t) -> PidAppMeta {
    guard pid > 0 else { return PidAppMeta(bundleId: "", isRegular: true) }
    if let cached = pidAppMetaCache[pid] { return cached }
    let meta: PidAppMeta
    if let app = store.runningApps.first(where: { $0.pid == Int(pid) }) {
      meta = PidAppMeta(bundleId: app.bundleId, isRegular: true)
    } else if let ra = NSRunningApplication(processIdentifier: pid) {
      meta = PidAppMeta(bundleId: ra.bundleIdentifier ?? "", isRegular: ra.activationPolicy == .regular)
    } else {
      meta = PidAppMeta(bundleId: "", isRegular: false)
    }
    if pidAppMetaCache.count >= 256 { pidAppMetaCache.removeAll() }
    pidAppMetaCache[pid] = meta
    return meta
  }
  private func currentRelatedTiledPids() -> Set<pid_t> {
    guard relatedPidsDirty else { return cachedRelatedPids }
    relatedPidsDirty = false
    var pids = tiledPids
    let prefixes = tiledAppPathPrefixes
    if !prefixes.isEmpty {
      // Fast main-thread match using background-collected `store.runningApps` (0 LaunchServices XPC on @MainActor).
      for app in store.runningApps where app.pid > 0 && !app.appPath.isEmpty {
        if prefixes.contains(where: { app.appPath.hasPrefix($0) }) { pids.insert(pid_t(app.pid)) }
      }
      // Offload full helper-process bundleURL/executableURL scan off @MainActor to prevent LaunchServices XPC storms.
      relatedPidsScanGen &+= 1
      let gen = relatedPidsScanGen, basePids = pids
      relatedPidsQueue.async { [weak self] in
        var resolved = basePids
        for app in NSWorkspace.shared.runningApplications {
          let p = app.processIdentifier
          if resolved.contains(p) { continue }
          let path = app.bundleURL?.path ?? app.executableURL?.path ?? ""
          if !path.isEmpty, prefixes.contains(where: { path.hasPrefix($0) }) { resolved.insert(p) }
        }
        DispatchQueue.main.async {
          guard let self, self.relatedPidsScanGen == gen else { return }
          self.cachedRelatedPids = resolved
        }
      }
    }
    cachedRelatedPids = pids
    return pids
  }
  /// Unified on-demand lightbox handler: single 14-attr batch AX + 30s cache, zero-touch on menus/popovers, position-only translation when fitting, proportional `clampMediaLightboxRect` when oversized.
  private func handleStageLightboxIfNeeded(wid: Int, pid: pid_t, quartzRect: CGRect, title: String, ownerName: String) {
    guard AXIsProcessTrusted(), lastStageSlotRect.width > 300, !inFlightPopupWids.contains(wid), let primaryH = NSScreen.screens.first?.frame.height else { return }
    let stageQ = activeStageQuartzBounds ?? lastStageSlotQuartzRect, safeQ = Self.computePopupSafeQuartzRect(stageSlotAppKit: lastStageSlotRect, stageQuartz: stageQ, primaryH: primaryH)
    guard Self.isPopupOutOfSafeZone(quartzRect, stage: stageQ, safe: safeQ) else { return }
    let knownWids = Set(store.tilingEngine.tiledWindowIds).union(store.entities.compactMap(\.windowId).filter { $0 > 0 }), mainRefs = store.tilingEngine.borrowedWindowAXRefs()
    let mainRects = store.tilingEngine.parkedWindowScreenRects.values.map { Self.toQuartz($0, primaryH: primaryH) }, bundleId = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
    inFlightPopupWids.insert(wid)
    Task.detached(priority: .userInitiated) { [weak self] in
      defer { Task { @MainActor [weak self] in self?.inFlightPopupWids.remove(wid) } }
      guard let wins = Self.copyAppWindows(pid: pid, timeout: 0.4), !wins.isEmpty else { return }
      var match: (win: AXUIElement, meta: AXWindowGateway.WindowAXMetadata, rect: CGRect)?
      for w in wins {
        let meta = AXWindowGateway.batchInspect(w, pid: pid, includeSettable: false); guard !meta.isMinimized, let r = meta.frame else { continue }
        if meta.windowId == CGWindowID(wid) { match = (w, meta, r); break }
        if match == nil && abs(r.minX - quartzRect.minX) < 28 && abs(r.minY - quartzRect.minY) < 28 && abs(r.width - quartzRect.width) < 28 { match = (w, meta, r) }
      }
      guard let hit = match else { return }
      let cls = classifyWindowClass(role: hit.meta.role, subrole: hit.meta.subrole, title: hit.meta.title.isEmpty ? title : hit.meta.title, rect: hit.rect, isModal: hit.meta.isModal, isMain: hit.meta.isMainCandidate, hasParentWindow: hit.meta.hasParentWindow, hasCloseButton: hit.meta.hasCloseButton, hasZoomButton: hit.meta.hasZoomButton, hasMinimizeButton: hit.meta.hasMinimizeButton, hasFullScreenButton: hit.meta.hasFullScreenButton, sizeSettable: hit.meta.sizeSettable, hasMainSibling: true, bundleId: bundleId, ownerName: ownerName)
      AXWindowGateway.cacheWindowClass(cls, wid: CGWindowID(wid), pid: pid); guard cls == .mediaLightbox else { return }
      guard !Self.isMainWindowCandidate(windowId: hit.meta.windowId.map(Int.init) ?? wid, knownMainWindowIds: knownWids, matchesAXIdentity: mainRefs.contains { CFEqual($0, hit.win) }, rect: hit.rect, mainRects: mainRects, isSheet: hit.meta.isSheet, isDialogOrFloating: hit.meta.isDialogOrFloating), Self.isPopupOutOfSafeZone(hit.rect, stage: stageQ, safe: safeQ) else { return }
      let target = StageLayout.clampMediaLightboxRect(hit.rect, safeRect: safeQ)
      if abs(target.width - hit.rect.width) <= 1 && abs(target.height - hit.rect.height) <= 1 { AXWindowGateway.withEnhancedUIDisabled(pid: pid) { _ = AXWindowGateway.setPosition(of: hit.win, to: target.origin) } }
      else { _ = AXWindowGateway.applyFrame(of: hit.win, pid: pid, position: target.origin, size: target.size, knownPos: hit.rect.origin, knownSize: hit.rect.size, retryDelayMicros: 20_000, timeoutSeconds: 0.6) }
    }
  }

  func snapshotPerimeterStageComposite(tiledWindowIds: [Int]) -> NSImage? {
    let now = Self.monoNow()
    if let cached = lastCompositeSnapshot, (now - cached.at) < 0.8, cached.ids == tiledWindowIds { return cached.image }
    guard let vis = (backdropWindow?.screen ?? panels[.topBar]?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame, vis.width > 100, vis.height > 100 else { return nil }
    let scale = min(1.0, 1440.0 / max(vis.width, vis.height))
    let pixW = max(1, Int((vis.width * scale).rounded())), pixH = max(1, Int((vis.height * scale).rounded()))
    guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixW, pixelsHigh: pixH, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    canvas.size = vis.size
    guard let ctx = NSGraphicsContext(bitmapImageRep: canvas) else { return nil }
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
    defer { NSGraphicsContext.restoreGraphicsState() }
    // Render backdrop directly without `cacheDisplay` on full-screen SwiftUI blur views (eliminates RIPLayerGaussianBlur CPU spikes).
    let bgColor = store.theme == .dusk ? NSColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1) : NSColor(red: 0.968, green: 0.955, blue: 0.928, alpha: 1)
    bgColor.setFill(); NSRect(origin: .zero, size: vis.size).fill()
    for role: StagePanelKind in [.centerFallback, .rightDrawer, .ribbonBar, .topBar, .toast] {
      guard let win = panels[role], win.isVisible, let cv = win.contentView, cv.bounds.width > 1, cv.bounds.height > 1 else { continue }
      let drawRect = NSRect(x: win.frame.minX - vis.minX, y: win.frame.minY - vis.minY, width: win.frame.width, height: win.frame.height)
      if let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) {
        cv.cacheDisplay(in: cv.bounds, to: rep)
        rep.draw(in: drawRect)
      }
    }
    if let primaryH = NSScreen.screens.first?.frame.height, case let tiledSet = Set(tiledWindowIds) {
      for w in CGWindowSnapshot.captureOnScreen(layerZeroOnly: true) where tiledSet.contains(Int(w.wid)) {
        let q = w.bounds, rect = NSRect(x: q.minX - vis.minX, y: primaryH - q.maxY - vis.minY, width: q.width, height: q.height), path = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        NSColor.systemOrange.withAlphaComponent(0.10).setFill(); path.fill(); NSColor.systemOrange.withAlphaComponent(0.75).setStroke(); path.lineWidth = 2; path.stroke()
        (" 真窗已在位: \(w.ownerName.isEmpty ? "App" : w.ownerName) (wid=\(w.wid) \(Int(q.width))x\(Int(q.height))) " as NSString).draw(at: NSPoint(x: rect.minX + 14, y: rect.maxY - 28), withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.65)])
      }
    }
    let img = NSImage(size: vis.size); img.addRepresentation(canvas)
    lastCompositeSnapshot = (now, tiledWindowIds, img)
    return img
  }
  func deactivateIfNeeded(reactivateMainWindow: Bool, restoreWindows: Bool = false, waitTimeoutSeconds: Double = 0) {
    guard isActive || backdropWindow?.isVisible == true || panels[.topBar]?.isVisible == true else { cancelDeferredStageTasks(); if restoreWindows { store.tilingEngine.undockAndRestore(reactivateMacStage: reactivateMainWindow, restoreWindows: true, waitTimeoutSeconds: waitTimeoutSeconds) }; return }
    let targetScreen = pinnedStageScreen ?? backdropWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first, shellFrame = targetScreen.map { StageLayout.unifiedShellFrame(for: $0.visibleFrame) }
    isActive = false; isSuspendedForFullScreenSpace = false; isToastVisible = false; isModalVisible = false; isCenterFallbackVisible = false; lastTiledColumnCount = nil; pinnedStageScreen = nil; pinnedStageDisplayID = nil; activeColumnIndex = nil
    setIfChanged(&store.activeStageDisplayID, nil); activeWellRectsInBackdrop = []; activeWellRectsInTopBar = []; wellEntityIds = []; pendingWellIds = []; resetCrossScreenTransitionState()
    tiledPids = []; tiledAppPathPrefixes = []; tiledOwnerNames = []; tiledBundleIds = []; cachedRelatedPids = []; relatedPidsDirty = true; relatedPidsScanGen &+= 1; lastTiledEntityIds = []; outOfSlotHealCountForSig.removeAll(); replacementAttemptsByKey.removeAll(); lastCompositeSnapshot = nil
    if !store.ribbonDisplayedIds.isEmpty { store.ribbonDisplayedIds = [] }; store.ribbonEffectiveColumns = store.ribbonMaxColumns; store.ribbonAnchorEntityId = nil; store.tilingEngine.isPerimeterModeActive = false
    let mainWin = reactivateMainWindow ? store.tilingEngine.mainMacStageWindow() : nil
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let mainWin {
      if let shellFrame, shellFrame.width > 0, mainWin.frame != shellFrame { mainWin.setFrame(shellFrame, display: true, animate: false) }
      mainWin.ignoresMouseEvents = false; mainWin.level = .normal; cancelWindowAlphaAnimation(mainWin, targetAlpha: 1)
      if let bd = backdropWindow, bd.isVisible { mainWin.order(.below, relativeTo: bd.windowNumber) } else { mainWin.makeKeyAndOrderFront(nil) }
    }
    for role: StagePanelKind in [.toast, .centerFallback, .modal] { panels[role]?.orderOut(nil) }
    CATransaction.commit()
    let finishChromeHandoff: @MainActor @Sendable () -> Void = { [weak self, weak mainWin] in
      guard let self, !self.isActive else { return }
      CATransaction.begin(); CATransaction.setDisableActions(true)
      self.panels[.topBar]?.orderOut(nil); self.panels[.ribbonBar]?.orderOut(nil); mainWin?.makeKeyAndOrderFront(nil)
      CATransaction.commit()
      self.panelFrameCache.invalidate(.topBar); self.panelFrameCache.invalidate(.ribbonBar)
    }
    if let bd = backdropWindow, bd.isVisible, mainWin != nil {
      if let rp = panels[.rightDrawer], rp.isVisible { animateOut(rp, role: .rightDrawer) }
      animateOut(bd, role: .backdrop)
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.transitionOut + 0.02, execute: finishChromeHandoff)
    } else {
      finishChromeHandoff()
      if let rp = panels[.rightDrawer] { animateOut(rp, role: .rightDrawer) }
      if let bd = backdropWindow { animateOut(bd, role: .backdrop) }
    }
    stageGestures.stop(); windowDrops.setEnabled(false)
    store.tilingEngine.undockAndRestore(reactivateMacStage: reactivateMainWindow, restoreWindows: restoreWindows, waitTimeoutSeconds: waitTimeoutSeconds); if mainWin != nil { NSApp.activate(ignoringOtherApps: true) }
  }
  func shutdown(waitTimeoutSeconds: Double = 0) {
    cancelDeferredStageTasks()
    deactivateIfNeeded(reactivateMainWindow: false, restoreWindows: true, waitTimeoutSeconds: waitTimeoutSeconds)
    if let o = screenParamsObserver { NotificationCenter.default.removeObserver(o); screenParamsObserver = nil }
    for o in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }; workspaceObservers.removeAll()
    for o in distributedObservers { DistributedNotificationCenter.default().removeObserver(o) }; distributedObservers.removeAll()
    pidAppMetaCache.removeAll(); lastCompositeSnapshot = nil
    stageGestures.stop(); windowDrops.setEnabled(false); for p in panels.values { p.close() }; panels.removeAll(); backdropWindow?.close(); backdropWindow = nil
  }

  private func animateFade(_ window: NSWindow, to alpha: CGFloat, duration: TimeInterval, completion: (@MainActor @Sendable () -> Void)? = nil) { NSAnimationContext.runAnimationGroup({ ctx in ctx.duration = duration; ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.0); window.animator().alphaValue = alpha }, completionHandler: completion.map { cb in { @Sendable in MainActor.assumeIsolated { cb() } } }) }
  private func animateIn(_ window: NSWindow?) { guard let window, window.isVisible else { return }; window.alphaValue = 0; animateFade(window, to: 1, duration: Self.transitionIn) }
  private func animateOut(_ window: NSWindow, role: StagePanelKind, shouldKeepVisible: (@MainActor @Sendable () -> Bool)? = nil) {
    guard window.isVisible else { return }
    let fadeGen = panelFadeGuard.beginFadeOut(role)
    panelFrameCache.invalidate(role)
    window.ignoresMouseEvents = true
    let finish: @MainActor @Sendable () -> Void = { [weak self, weak window] in
      guard let self, let window, window.isVisible else { return }
      guard self.panelFadeGuard.canHide(role, fadeGeneration: fadeGen) else { return }
      if !(shouldKeepVisible?() ?? self.isActive) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        window.orderOut(nil); window.alphaValue = 1; window.ignoresMouseEvents = false
        CATransaction.commit()
        self.panelFrameCache.invalidate(role)
      } else {
        window.alphaValue = 1; window.ignoresMouseEvents = false
      }
    }
    animateFade(window, to: 0, duration: Self.transitionOut, completion: finish)
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.transitionOut + 0.14) { finish() }
  }
  @discardableResult private func beginMorphVeil(prevSlot: NSRect, layout: StageLayout, slots: [(entity: StageEntity, appKitRect: NSRect)], toRects: [NSRect], entityIds: [String]) -> Int {
    veilGeneration &+= 1; let gen = veilGeneration; guard let panel = panels[.transitionVeil] else { return gen }
    let u = prevSlot.width > 0 ? prevSlot.union(layout.stageSlot) : layout.stageSlot, minY = max(u.minY, layout.ribbonScrollBar.maxY + StageLayout.ribbonScrollBarGap), maxY = min(u.maxY, layout.topBar.minY - StageLayout.barGap)
    let veilFrame = NSRect(x: u.minX, y: minY, width: max(StageLayout.minSlotWidth, u.width), height: max(StageLayout.minSlotHeight, maxY - minY))
    let fromRects = slots.enumerated().map { i, s in lastTiledEntityRectById[s.entity.id] ?? (i < lastTiledWellRects.count ? lastTiledWellRects[i] : (lastTiledWellRects.last ?? (prevSlot.width > 0 ? prevSlot : layout.stageSlot))) }
    let fromLocal = StageLayout.backdropLocalRects(fromRects, in: veilFrame), toLocal = StageLayout.backdropLocalRects(toRects, in: veilFrame)
    var noAnim = Transaction(); noAnim.disablesAnimations = true; withTransaction(noAnim) { veilWellEntityIds = entityIds; veilWellRects = fromLocal }
    let wasVis = panel.isVisible
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if panel.frame != veilFrame { panel.setFrame(veilFrame, display: false) }
    if !wasVis { panel.alphaValue = 0 } else if abs(panel.alphaValue - 1) > 0.001 { cancelWindowAlphaAnimation(panel, targetAlpha: 1) }
    if let tp = panels[.topBar], tp.isVisible { panel.order(.below, relativeTo: tp.windowNumber) } else { panel.orderFrontRegardless() }
    if let rp = panels[.rightDrawer], rp.isVisible { panel.order(.below, relativeTo: rp.windowNumber) }
    CATransaction.commit()
    if !wasVis { animateFade(panel, to: 1, duration: 0.10) }
    DispatchQueue.main.async { [weak self] in if let self, self.isActive, self.veilGeneration == gen { self.veilWellRects = toLocal } }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in if let self, self.veilGeneration == gen, self.veilDismissStartedGen != gen { self.dismissMorphVeil(generation: gen, delay: 0) } }; return gen
  }
  private func dismissMorphVeil(generation gen: Int, delay: TimeInterval) {
    let startFade: @MainActor @Sendable () -> Void = { [weak self] in
      guard let self, self.veilGeneration == gen, self.veilDismissStartedGen != gen else { return }; self.veilDismissStartedGen = gen
      guard let panel = self.panels[.transitionVeil], panel.isVisible else { self.veilWellRects = []; self.veilWellEntityIds = []; return }
      let finish: @MainActor @Sendable () -> Void = { [weak self, weak panel] in guard let self, let panel, self.veilGeneration == gen else { return }; CATransaction.begin(); CATransaction.setDisableActions(true); panel.orderOut(nil); panel.alphaValue = 1; CATransaction.commit(); self.veilWellRects = []; self.veilWellEntityIds = [] }
      self.animateFade(panel, to: 0, duration: 0.20, completion: finish); DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { finish() }
    }; if delay > 0.005 { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { startFade() } } else { startFade() }
  }
  private func makeHostView<V: View>(_ rootView: V, allowsKey: Bool = false) -> NSView { let hv = FirstMouseHostingView(rootView: rootView, allowsKey: allowsKey); hv.sizingOptions = []; return hv }
  private func ensureWindowsCreated(visible: NSRect) {
    let topH = StageLayout.effectiveTopBarHeight(showQuota: store.showQuotaStrip, showMarquee: store.showActivityMarquee)
    if backdropWindow == nil { let bd = StageBackdropWindow(contentRect: visible); bd.contentView = makeHostView(PerimeterPanelHostView(kind: .backdrop, controller: self).environmentObject(store)); backdropWindow = bd }
    let table: [(StagePanelKind, NSRect, NSWindow.Level, Bool, Bool, Bool, Bool, NSSize?)] = [
      (.topBar, NSRect(x: visible.minX, y: visible.maxY - topH, width: visible.width, height: topH), .floating, true, false, false, true, nil), (.toast, NSRect(x: visible.midX - 240, y: visible.minY + 18, width: 480, height: 36), .floating, false, true, false, true, nil),
      (.rightDrawer, NSRect(x: visible.maxX - StageLayout.rightDrawerWidth, y: visible.minY + StageLayout.ribbonScrollBarHeight, width: StageLayout.rightDrawerWidth, height: max(200, visible.height - topH - StageLayout.ribbonScrollBarHeight)), .floating, true, false, false, true, nil),
      (.ribbonBar, NSRect(x: visible.minX, y: visible.minY, width: visible.width, height: StageLayout.ribbonScrollBarHeight), .floating, false, false, false, true, NSSize(width: 200, height: StageLayout.ribbonScrollBarHeight)),
      (.transitionVeil, visible, .floating, false, true, false, true, nil), (.centerFallback, NSRect(x: visible.minX + 96, y: visible.minY + 12, width: 700, height: 500), .normal, false, false, true, false, nil), (.modal, NSRect(x: visible.midX - 300, y: visible.midY - 220, width: 600, height: 440), .modalPanel, true, false, true, true, nil),
    ]
    for (role, rect, level, key, mouseOff, shadow, floating, minSz) in table where panels[role] == nil {
      let p = StageFloatingPanel(contentRect: rect, allowImmediateKey: key); p.level = level; p.ignoresMouseEvents = mouseOff; p.hasShadow = shadow; p.isFloatingPanel = floating; if let minSz { p.minSize = minSz }
      p.contentView = makeHostView(PerimeterPanelHostView(kind: role, controller: self).environmentObject(store), allowsKey: key); panels[role] = p
    }
  }
  private var acceptsStageGestures: Bool {
    isActive && !isStageSuspended && store.viewMode == .stage && !store.hasBlockingModal
  }
  private lazy var stageGestures = StageGestureController(
    canHandle: { [weak self] in self?.acceptsStageGestures == true },
    onStep: { [weak self] in self?.store.scrollRibbon(delta:$0, silentAtEdge:true) },
    onSwipe: { [weak self] in self?.store.switchStageWindow($0) })
  private lazy var windowDrops = StageWindowDropMonitor(
    stageBounds: { [weak self] in
      guard let self, self.acceptsStageGestures else { return nil }
      return self.activeStageQuartzBounds
    },
    isDetached: { [weak self] in self?.store.tilingEngine.manualReturns.contains($0) == true },
    onDrop: { [weak self] key in
      guard let self, let window = self.store.ribbonWindowedEntities().first(where: {
        key.matches(pid:$0.pid, window:$0.windowId)
      }) else { return }
      self.store.focusRibbonEntity(window.id)
    })

  func placeBehindStage(_ key: StageWindowKey) {
    guard isActive, !isStageSuspended, let bd = backdropWindow, bd.isVisible,
          store.tilingEngine.manualReturns.contains(key) else { return }
    let rows = CGWindowSnapshot.captureOnScreen(layerZeroOnly:true, forceRefresh:true)
    guard let target = rows.firstIndex(where: { key.matches(pid:Int($0.pid), window:Int($0.wid)) }),
          let background = rows.firstIndex(where: { Int($0.wid) == bd.windowNumber }),
          target < background else { return }
    bd.order(.above, relativeTo:key.window)
    AXWindowGateway.invalidateSnapshotCache()
    _ = anchorBackdropBelowTiledWindows(store.tilingEngine.tiledWindowIds)
  }

}

private struct PerimeterPanelHostView: View {
  @EnvironmentObject var store: MissionStore; let kind: StagePanelKind; @ObservedObject var controller: PerimeterStageController
  var body: some View {
    let p = StagePalette(theme: store.theme)
    Group {
      switch kind {
      case .backdrop:
        let gutterSpecs = StageViewMath.gutterFocusSpecs(wells: controller.activeWellRectsInBackdrop, wellEntityIds: controller.wellEntityIds, activeEntityId: store.activeEntityId, columnGap: Double(StageLayout.columnGap))
        ZStack(alignment: .topLeading) {
          AmbientNatureBackgroundView(theme: store.theme, animated: false)
          ForEach(Array(controller.activeWellRectsInBackdrop.enumerated()), id: \.offset) { idx, well in
            let eid = idx < controller.wellEntityIds.count ? controller.wellEntityIds[idx] : "", isAct = !eid.isEmpty && eid == store.activeEntityId, pendingEnt = controller.pendingWellIds.contains(eid) ? store.entities.first(where: { $0.id == eid }) : nil
            Rectangle().fill(p.cardBg.opacity(isAct ? (p.isDark ? 0.34 : 0.40) : (p.isDark ? 0.48 : 0.56))).overlay { if let ent = pendingEnt { StageWellProxyOverlay(entity: ent, snapshotHost: cachedSnapshotHost(eid, store: store), palette: p, iconSize: 42, snapshotOpacity: 0.72, useBehindBlur: false).transition(.opacity.combined(with: .scale(scale: 0.96))) } }.frame(width: well.width, height: well.height).offset(x: well.minX, y: well.minY)
          }
          ForEach(Array(gutterSpecs.enumerated()), id: \.offset) { _, spec in
            if let fw = controller.activeWellRectsInBackdrop.first, fw.height > 48 {
              let iy = min(22, fw.height * 0.08), edge = p.rimBorder.opacity(p.isDark ? 0.22 : 0.14)
              Rectangle().fill(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: edge, location: 0.14), .init(color: edge, location: 0.86), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)).frame(width: 0.5, height: max(1, fw.height - iy * 2)).offset(x: CGFloat(spec.hairlineX) - 0.25, y: fw.minY + iy)
            }
          }
        }.animation(.spring(response: 0.36, dampingFraction: 0.86), value: controller.activeWellRectsInBackdrop).animation(.spring(response: 0.38, dampingFraction: 0.86), value: store.activeEntityId).animation(.easeOut(duration: 0.22), value: controller.pendingWellIds)
      case .ribbonBar: RibbonBottomScrollBarView()
      case .topBar:
        AmbientHeaderView().frame(maxWidth: .infinity, maxHeight: .infinity).background {
          ZStack {
            if store.stageBarsDynamicBackground { StageBarDynamicBackdropView(theme: store.theme, edge: .top) } else { Rectangle().fill(.ultraThinMaterial).overlay(Rectangle().fill(p.panelBg)) }
            // BUG-100: Borderless spring-gliding ambient spotlight inside the top bar (GPU-native RadialGradient).
            GeometryReader { geo in
              if controller.activeWellRectsInTopBar.count >= 2, let seg = StageViewMath.activeColumnIndicatorSegment(wells: controller.activeWellRectsInTopBar, wellEntityIds: controller.wellEntityIds, activeEntityId: store.activeEntityId, topBarWidth: Double(geo.size.width)), seg.width > 0 {
                let aura = (!store.activeEntityId.isEmpty && store.ribbonPinnedIds.contains(store.activeEntityId)) ? p.ribbonPinTint : (p.isDark ? Color.white : p.accent), auraW = min(max(120, seg.width * 0.56), seg.width), auraH = max(24, geo.size.height * 0.84)
                ZStack(alignment: .top) {
                  Ellipse().fill(RadialGradient(stops: [.init(color: aura.opacity(p.isDark ? 0.14 : 0.11), location: 0), .init(color: aura.opacity(p.isDark ? 0.05 : 0.04), location: 0.55), .init(color: .clear, location: 1)], center: .center, startRadius: 2, endRadius: auraW * 0.5))
                  Capsule().fill(LinearGradient(colors: [.clear, aura.opacity(p.isDark ? 0.22 : 0.16), .clear], startPoint: .leading, endPoint: .trailing)).frame(width: auraW * 0.62, height: 1.5).padding(.top, 1)
                }.frame(width: auraW, height: auraH).offset(x: seg.minX + (seg.width - auraW) * 0.5, y: (geo.size.height - auraH) * 0.5).animation(.spring(response: 0.42, dampingFraction: 0.84), value: seg)
              }
            }.clipped().allowsHitTesting(false)
          }
        }.overlay(alignment: .bottom) { Rectangle().fill(p.rimBorder.opacity(0.42)).frame(height: 0.5).allowsHitTesting(false) }
      case .toast: if controller.isToastVisible, let toast = store.toastMessage { Text(toast).font(.system(size: 11.5, weight: .medium)).foregroundColor(p.textPrimary).padding(.horizontal, 14).padding(.vertical, 6).background(.ultraThinMaterial, in: Capsule()).background(p.cardElevatedBg, in: Capsule()).overlay(Capsule().strokeBorder(p.accent.opacity(0.45), lineWidth: 1)) } else { Color.clear }
      case .rightDrawer:
        let active = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.focusOrderedEntities(freezeOrder: true).first
        if store.todosOpen { TaskDrawerView(width: StageLayout.rightDrawerWidth) } else if store.activeWorkbenchId != nil { CompanionDrawerView(width: StageLayout.rightDrawerWidth) } else if let active { FocusClipboardShelfView(shelf: store.shelfService, targetEntity: active) }
      case .centerFallback: if controller.isCenterFallbackVisible, let active = store.entities.first(where: { $0.id == store.activeEntityId }) ?? store.entities.first { EntityCardContentView(entity: active, hideExpandButton: true, onTap: {}).overlay(Rectangle().strokeBorder(p.rimBorder.opacity(0.65), lineWidth: 0.5)) } else { Color.clear }
      case .transitionVeil:
        if !controller.veilWellRects.isEmpty {
          let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
          ZStack(alignment: .topLeading) {
            ForEach(Array(controller.veilWellRects.enumerated()), id: \.offset) { idx, well in
              let eid = idx < controller.veilWellEntityIds.count ? controller.veilWellEntityIds[idx] : "", ent = store.entities.first(where: { $0.id == eid })
              StageWellProxyOverlay(entity: ent, snapshotHost: cachedSnapshotHost(eid, store: store), palette: p, iconSize: 34, snapshotOpacity: 0.26, useBehindBlur: true).clipShape(shape).shadow(color: Color.black.opacity(p.isDark ? 0.22 : 0.08), radius: 14, y: 4).frame(width: max(40, well.width), height: max(40, well.height)).offset(x: well.minX, y: well.minY)
            }
          }.animation(.spring(response: 0.34, dampingFraction: 0.88), value: controller.veilWellRects)
        } else { Color.clear }
      case .modal:
        if controller.isModalVisible {
          let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
          Group {
            if store.commandPaletteOpen { CommandPaletteModalView() } else if store.settingsOpen { QuickSettingsModalView() } else if store.agentRegistryOpen { AgentRegistryModalView() }
            else if let cid = store.cropEditorEntityId, let ent = store.entities.first(where: { $0.id == cid }) { ROICropEditorSheet(entity: ent) } else { Color.clear }
          }.background(.ultraThinMaterial, in: shape).background(p.panelBg, in: shape).overlay(shape.strokeBorder(p.rimBorder, lineWidth: 1)).shadow(color: Color.black.opacity(0.32), radius: 24, y: 10)
        } else { Color.clear }
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}
@MainActor private func cachedSnapshotHost(_ eid: String, store: MissionStore) -> WindowVideoSinkLayerHost? { guard !eid.isEmpty else { return nil }; guard let h = store.captureService.existingLayerHost(for: eid), h.latestContents != nil else { return nil }; return h }
private struct StageWellProxyOverlay: View {
  let entity: StageEntity?, snapshotHost: WindowVideoSinkLayerHost?, palette: StagePalette, iconSize: CGFloat, snapshotOpacity: Double, useBehindBlur: Bool
  var body: some View {
    let badge = RoundedRectangle(cornerRadius: useBehindBlur ? 12 : 14, style: .continuous)
    ZStack {
      if useBehindBlur { BehindWindowBlurView(isDark: palette.isDark); Rectangle().fill(palette.cardBg.opacity(palette.isDark ? 0.56 : 0.60)) }
      if let snapshotHost { IOSurfaceLayerNSView(host: snapshotHost, contentsGravity: .resizeAspectFill, contentsRect: CGRect(x: 0, y: 0, width: 1, height: 1)).opacity(snapshotOpacity).overlay(useBehindBlur ? Color.clear : palette.cardBg.opacity(palette.isDark ? 0.44 : 0.48)).clipped() }
      if let ent = entity { VStack(spacing: useBehindBlur ? 7 : 8) { RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: iconSize, cornerRadius: useBehindBlur ? 8 : 10); Text(ent.windowBadge ?? ent.name).font(.system(size: useBehindBlur ? 11.5 : 12, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1) }.padding(.horizontal, useBehindBlur ? 14 : 16).padding(.vertical, useBehindBlur ? 9 : 12).background(.ultraThinMaterial, in: badge).background(palette.cardElevatedBg.opacity(0.70), in: badge).overlay(badge.strokeBorder(palette.rimBorder.opacity(0.8), lineWidth: 0.8)) }
    }
  }
}
private struct BehindWindowBlurView: NSViewRepresentable {
  let isDark: Bool
  func makeNSView(context: Context) -> NSVisualEffectView { let v = NSVisualEffectView(); v.blendingMode = .behindWindow; v.state = .active; v.material = isDark ? .hudWindow : .popover; v.wantsLayer = true; v.layer?.masksToBounds = true; return v }
  func updateNSView(_ v: NSVisualEffectView, context: Context) { let t: NSVisualEffectView.Material = isDark ? .hudWindow : .popover; if v.material != t { v.material = t }; if v.blendingMode != .behindWindow { v.blendingMode = .behindWindow }; if v.state != .active { v.state = .active } }
}
