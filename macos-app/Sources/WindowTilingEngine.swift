@preconcurrency import ApplicationServices
import Cocoa
import CoreGraphics
import os
import SwiftUI

struct BorrowJournalEntry: Codable, Equatable, Sendable {
  let entityId: String; let pid: Int; let bundleId: String?; let windowTitle: String; let x, y, width, height: Double
  var windowId: Int? = nil, wasMinimized: Bool? = nil, wasHidden: Bool? = nil, processLaunchEpoch: Double? = nil

  /// A matching UI label never authorizes applying another window's saved frame.
  func matches(pid livePid: Int, windowId liveWindow: Int?, launch: Double?) -> Bool {
    guard pid > 0, pid == livePid, let wid = windowId, wid > 0, wid == liveWindow else { return false }
    return matchesLaunch(launch)
  }

  func matchesLaunch(_ launch: Double?) -> Bool {
    guard let expected = processLaunchEpoch else { return true }
    guard expected.isFinite, expected > 0, let launch, launch.isFinite, launch > 0 else { return false }
    return abs(expected - launch) < 0.001
  }
}

enum StageWindowStatus: Sendable {
  case minimized, closed

  static func confirmed(minimized: Bool, invalidReference: Bool, absentFromAX: Bool, onScreen: Bool) -> Self? {
    guard !onScreen else { return nil }
    if minimized { return .minimized }
    return invalidReference && absentFromAX ? .closed : nil
  }
}

struct StageWindowKey: Hashable, Sendable {
  let pid: Int
  let window: Int
  func matches(pid: Int, window: Int?) -> Bool { self.pid == pid && self.window == window }

  // AppKit can keep a closed NSWindow in the offscreen CG list indefinitely.
  func absentFromAX() -> Bool {
    let app = AXUIElementCreateApplication(pid_t(pid))
    AXWindowGateway.applyTimeout(app, seconds: 0.35)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
          let windows = value as? [AXUIElement] else { return false }
    return windows.allSatisfy { ref in
      guard let id = AXWindowGateway.windowID(of: ref) else { return false }
      return Int(id) != window
    }
  }
}

/// A returned window remains selectable in the rail. A passive refresh cannot borrow it again.
struct ManualReturns {
  private var returned: [StageWindowKey: String] = [:]
  var isEmpty: Bool { returned.isEmpty }
  mutating func mark(_ entry: BorrowJournalEntry) {
    if let wid = entry.windowId { mark(entry.entityId, key: StageWindowKey(pid: entry.pid, window: wid)) }
  }
  mutating func mark(_ id: String, key: StageWindowKey) { returned[key] = id }
  func contains(_ key: StageWindowKey) -> Bool { returned[key] != nil }
  func contains(_ id: String, pid: Int, window: Int?) -> Bool {
    guard let window else { return false }
    return contains(StageWindowKey(pid:pid, window:window))
  }
  @discardableResult mutating func select(_ id: String, key: StageWindowKey? = nil) -> String? {
    if let key { return returned.removeValue(forKey:key) }
    returned = returned.filter { $0.value != id }
    return id
  }
  mutating func forget(pid: Int) { returned = returned.filter { $0.key.pid != pid } }
}

/// Keep only outstanding restores. Ticket identity stays unique while a worker holds it.
final class RestoreTickets: Sendable {
  final class Ticket: Sendable {}
  private let pending = OSAllocatedUnfairLock<[String: Ticket]>(initialState: [:])

  func start(_ id: String) -> Ticket {
    let ticket = Ticket()
    pending.withLock { $0[id] = ticket }
    return ticket
  }
  func cancel(_ id: String) { pending.withLock { $0[id] = nil } }
  func isCurrent(_ id: String, _ ticket: Ticket) -> Bool {
    pending.withLock { $0[id] === ticket }
  }
  @discardableResult func finish(_ id: String, _ ticket: Ticket) -> Bool {
    pending.withLock { active in
      guard active[id] === ticket else { return false }
      active[id] = nil
      return true
    }
  }
}

struct BorrowJournalStateMachine: Equatable, Sendable {
  private static let maxRecentlyRestoredEntries = 128
  private(set) var activeJournals: [String: BorrowJournalEntry] = [:], recentlyRestoredJournals: [String: BorrowJournalEntry] = [:], diskSnapshot: [String: BorrowJournalEntry] = [:]
  private(set) var journalEpoch: UInt64 = 0, lastRestoreEpoch: UInt64 = 0, isBorrowingActive = false, lastUndockRestoredWindows = true
  private mutating func capRecentlyRestored() {
    guard recentlyRestoredJournals.count > Self.maxRecentlyRestoredEntries else { return }
    let drop = recentlyRestoredJournals.keys.sorted().prefix(recentlyRestoredJournals.count - Self.maxRecentlyRestoredEntries)
    for k in drop { recentlyRestoredJournals.removeValue(forKey: k) }
  }
  mutating func beginBatch() -> UInt64 { isBorrowingActive = true; lastUndockRestoredWindows = false; return journalEpoch }
  @discardableResult mutating func recordBorrow(_ entry: BorrowJournalEntry) -> Bool { isBorrowingActive = true; lastUndockRestoredWindows = false; recentlyRestoredJournals.removeValue(forKey: entry.entityId); guard activeJournals[entry.entityId] == nil else { return false }; activeJournals[entry.entityId] = entry; journalEpoch &+= 1; return true }
  mutating func handleBatchOutcome(entityId: String, createdJournal: BorrowJournalEntry?, batchEpoch: UInt64, isCurrentIncoming: Bool = true) -> BorrowJournalEntry? {
    let restoreAfterStart = batchEpoch < lastRestoreEpoch
    if (restoreAfterStart && (!isBorrowingActive || !isCurrentIncoming)) || (!isBorrowingActive && lastUndockRestoredWindows) { return createdJournal ?? activeJournals[entityId] ?? recentlyRestoredJournals[entityId] }
    if activeJournals[entityId] == nil, let orig = createdJournal ?? (restoreAfterStart ? recentlyRestoredJournals[entityId] : nil) { activeJournals[entityId] = orig; journalEpoch &+= 1 }
    if isBorrowingActive { recentlyRestoredJournals.removeValue(forKey: entityId) }; return nil
  }
  mutating func acknowledgeRestore(_ original: BorrowJournalEntry, succeeded: Bool, current: Bool) -> Bool {
    guard succeeded, current, activeJournals[original.entityId] == original else { return false }
    return popJournal(entityId: original.entityId) != nil
  }

  mutating func completeDepartingRestore(entityIds: [String]) { if entityIds.reduce(false, { activeJournals.removeValue(forKey: $1) != nil || $0 }) { journalEpoch &+= 1 } }
  @discardableResult mutating func popJournal(entityId: String) -> BorrowJournalEntry? { guard let e = activeJournals.removeValue(forKey: entityId) else { return nil }; recentlyRestoredJournals[entityId] = e; capRecentlyRestored(); journalEpoch &+= 1; return e }
  @discardableResult mutating func purgeTerminatedPid(_ pid: Int) -> [String] {
    guard pid > 0 else { return [] }
    let deadIds = activeJournals.values.filter { $0.pid == pid }.map(\.entityId)
    for id in deadIds { activeJournals.removeValue(forKey: id) }
    recentlyRestoredJournals = recentlyRestoredJournals.filter { $0.value.pid != pid }
    if !deadIds.isEmpty { journalEpoch &+= 1 }
    return deadIds
  }
  mutating func lazyUndock() { isBorrowingActive = false; lastUndockRestoredWindows = false }
  mutating func requestUndock() -> [BorrowJournalEntry] {
    isBorrowingActive = false
    lastUndockRestoredWindows = true
    journalEpoch &+= 1
    lastRestoreEpoch = journalEpoch
    return Array(activeJournals.values)
  }
  // Synchronous model used by the legacy tests. Native returns acknowledge individually.
  mutating func restoreUndock() -> (toRestore: [BorrowJournalEntry], epoch: UInt64) {
    let entries = requestUndock()
    for entry in entries { _ = popJournal(entityId: entry.entityId) }
    lastRestoreEpoch = journalEpoch
    return (entries, journalEpoch)
  }
  mutating func retainUnrestored(_ entry: BorrowJournalEntry) {
    guard activeJournals[entry.entityId] == nil else { return }
    activeJournals[entry.entityId] = entry
    journalEpoch &+= 1
  }
  func mayReleaseAfterQuit(entityId: String, pid: Int, terminated: Bool) -> Bool {
    pid > 0 && terminated && activeJournals[entityId]?.pid == pid
  }
  @discardableResult mutating func commitDiskSync(expectedEpoch: UInt64) -> Bool { guard expectedEpoch == journalEpoch else { return false }; diskSnapshot = activeJournals; return true }
  mutating func crashRecover() -> [BorrowJournalEntry] { let entries = Array(diskSnapshot.values); activeJournals.removeAll(); recentlyRestoredJournals.removeAll(); diskSnapshot.removeAll(); isBorrowingActive = false; lastUndockRestoredWindows = true; journalEpoch &+= 1; lastRestoreEpoch = journalEpoch; return entries }
}

@MainActor
final class WindowTilingEngine: ObservableObject {
  @Published var tiledEntityId: String? = nil; @Published var parkedWindowScreenRects: [String: NSRect] = [:]; @Published var tiledWindowIds: [Int] = []
  var hasBlockingModalOrSheet = false, isPerimeterModeActive = false, isSpatialPeekActive = false, returnWindowsOnLeave = false
  var isBorrowingActive: Bool { isPerimeterModeActive || isSpatialPeekActive }; var isTilingInFlight: Bool { inFlightTilingCount > 0 }
  private(set) var lastTileTimingReport = "", lastSwitchLatencyMs = 0, inFlightTilingCount = 0, capabilityRegistry = CapabilityRegistry(), capabilityStore = CapabilityStore(), slotReservations = SlotReservationStore()
  private(set) var currentDisplayScaleMilli: Int = WindowTilingEngine.screenScaleMilli(NSScreen.main ?? NSScreen.screens.first)
  var activeJournalCount: Int { journalState.activeJournals.count }; var persistedCapabilityCount: Int { capabilityStore.count }; var usesDedicatedRestoreQueue: Bool { true }
  var onNativeFullScreenSkipped: ((_ entityId: String, _ name: String) -> Void)?; nonisolated static let maxCredibleMinWidth: CGFloat = 3200; static let slowResizeThresholdMs = 800

  private nonisolated static let log = Logger(subsystem: "local.macstage.desktop", category: "tiling")
  private(set) var manualReturns = ManualReturns()
  private var paused = [String: StageWindowKey]()
  private var closedKeys = Set<StageWindowKey>()
  var windowStatuses: [StageWindowKey: StageWindowStatus] {
    var states = Dictionary(uniqueKeysWithValues: closedKeys.map { ($0, StageWindowStatus.closed) })
    for key in paused.values where states[key] == nil { states[key] = .minimized }
    return states
  }
  private var requestedReopen: String?
  private var checkingWindows = false
  var onStageWindowsChanged: ((Set<String>) -> Void)?

  func allowReborrow(_ id: String, key: StageWindowKey? = nil) {
    // A document may have been relabelled between tear-off and reselection.
    if let prior = manualReturns.select(id, key:key), prior != id { restores.cancel(prior) }
    restores.cancel(id)
    paused[id] = nil
    requestedReopen = id
  }
  func wasReturned(_ entity: StageEntity) -> Bool {
    if let wid = entity.windowId, closedKeys.contains(StageWindowKey(pid: entity.pid, window: wid)) { return true }
    return paused[entity.id]?.matches(pid: entity.pid, window: entity.windowId) == true ||
      manualReturns.contains(entity.id, pid: entity.pid, window: entity.windowId)
  }
  private var journalState = BorrowJournalStateMachine(), borrowedWindowRefs: [String: AXUIElement] = [:], latestIncomingIds: Set<String> = [], slowResizeEntityIds: Set<String> = [], positionReturnedIds: Set<String> = []
  private var settleWorkItems: [String: [DispatchWorkItem]] = [:], settleTargetKeys: [String: String] = [:]
  private let journalPath = AppPaths.recoveryJournalPath, recoveringJournalPath = AppPaths.recoveryJournalPath.replacingOccurrences(of: "viewport-journal.json", with: "viewport-journal.recovering.json"), legacyJournalPath = "/tmp/macstage-viewport-journal.json"
  private let axTilerQueue = DispatchQueue(label: "macstage.ax.tiler", qos: .userInteractive), restoreQueue = DispatchQueue(label: "macstage.ax.restore", qos: .userInteractive)
  private let journalIOQueue = DispatchQueue(label: "macstage.journal.io", qos: .utility), prewarmQueue = DispatchQueue(label: "macstage.ax.prewarm", qos: .utility)
  private weak var capabilityStorage: StorageService?; private var capabilitySaveWorkItem: DispatchWorkItem?; private var tilingGeneration = 0
  private var isInitialRecoveryInFlight = false, hasPendingRecoveryWaitingForAuth = false, pendingPostRecoveryActions: [@MainActor () -> Void] = []
  private var initialRecoveryTimeoutWork: DispatchWorkItem?
  private nonisolated let generationLock = OSAllocatedUnfairLock(initialState: 0)
  private nonisolated let restores = RestoreTickets()
  private struct TileJobSpec { let canReopen: Bool; let entityId, bundleId, windowTitle, appName: String; let pid: Int; let windowId: Int?; let appKitRect: NSRect; let sourceBoundsQuartz: CGRect?; let existingJournal: BorrowJournalEntry?; let cachedWin: AXUIElement?; let capabilities: WindowCapabilities }
  private struct TileJobOutcome { let job: TileJobSpec; let pid: pid_t; let createdJournal: BorrowJournalEntry?; let finalScreenRect, fittedAppKitRect: NSRect; let resolvedWinId: Int?; let timing: String; let winRef: AXUIElement; let setMs: Int; let completedPhase2, alreadySettled: Bool; let updatedCapabilities: WindowCapabilities }
  private nonisolated let recovery = WindowRecoveryJournal(path: AppPaths.recoveryJournalPath)
  var onRecoveryProblem: ((String) -> Void)?
  private var startupRecoveryBlocked = false
  private var loadingRecoveryFiles = false

  init() {
    #if !MACSTAGE_TESTING
    scheduleJournalBackupRestoreIfNeeded()
    #endif
  }
  nonisolated static func shouldRestoreWindow(expectedBundleId: String?, runningBundleId: String?) -> Bool { guard let exp = expectedBundleId, !exp.isEmpty, !exp.lowercased().hasPrefix("unknown.") else { return true }; guard let run = runningBundleId, !run.isEmpty else { return false }; return run.caseInsensitiveCompare(exp) == .orderedSame }
  nonisolated static func canSafelyRestoreEntry(_ entry: BorrowJournalEntry, runningApp: NSRunningApplication?) -> Bool {
    guard entry.pid > 0, let app = runningApp, !app.isTerminated else { return false }
    guard shouldRestoreWindow(expectedBundleId: entry.bundleId, runningBundleId: app.bundleIdentifier) else { return false }
    guard entry.matchesLaunch(app.launchDate?.timeIntervalSince1970),
          app.processIdentifier == -1 || Int(app.processIdentifier) == entry.pid else { return false }
    return entry.x.isFinite && entry.y.isFinite && entry.width.isFinite && entry.height.isFinite
      && entry.width >= StageLayout.minManageableWindowWidth && entry.height >= StageLayout.minManageableWindowHeight
  }
  nonisolated static func isJournalEligibleWindow(meta: AXWindowGateway.WindowAXMetadata, frame: CGRect, bundleId: String) -> Bool {
    guard StageLayout.isFiniteRect(frame) else { return false }
    let r = frame.standardized
    guard StageLayout.isManageableWindowSize(width: r.width, height: r.height) else { return false }
    // AppKit may switch a minimized document from AXStandardWindow to
    // AXDialog. Keep the sheet/modal/parent and size checks for that case.
    let minimizedDocument = meta.isMinimized && meta.subrole == "AXDialog" && meta.role == "AXWindow" && meta.hasMinimizeButton
    if meta.isSheet || (meta.isDialogOrFloating && !minimizedDocument) || meta.isUtilityPalette || meta.isModal || meta.hasParentWindow || meta.isFullScreen { return false }
    if isTransientSystemOverlayBundleId(bundleId) || isQuickLookOrPiP(bundleId: bundleId, title: meta.title) || isMediaPreviewTitle(meta.title, bundleId: bundleId) { return false }
    if meta.subrole == "AXStandardWindow" || minimizedDocument { return true }
    if meta.isMainCandidate && (meta.hasMinimizeButton || meta.hasZoomButton || meta.hasFullScreenButton || (r.width >= 320 && r.height >= 220)) { return true }
    return false
  }
  nonisolated static func clampRestoreFrame(_ frame: CGRect, availableQuartzScreens: [CGRect]) -> CGRect {
    guard StageLayout.isFiniteRect(frame) else { return frame }
    let r = frame.standardized
    let validScreens = availableQuartzScreens.filter { StageLayout.isFiniteRect($0) && $0.width >= 200 && $0.height >= 160 }.map(\.standardized)
    guard !validScreens.isEmpty else { return r }
    let minVisW = min(r.width, 120), minVisH = min(r.height, 80)
    if validScreens.contains(where: { let inter = $0.intersection(r); return !inter.isNull && inter.width >= minVisW && inter.height >= minVisH }) {
      return r
    }
    let primary = validScreens[0]
    let w = min(r.width, primary.width), h = min(r.height, primary.height)
    let x = max(primary.minX, min(primary.maxX - w, r.minX))
    let y = max(primary.minY, min(primary.maxY - h, r.minY))
    return CGRect(x: x, y: y, width: w, height: h)
  }
  private func currentVisibleQuartzScreens() -> [CGRect] {
    let screens = NSScreen.screens
    guard let primaryH = screens.first?.frame.height, primaryH.isFinite, primaryH > 0 else { return [] }
    return screens.map { let v = $0.visibleFrame; return CGRect(x: v.minX, y: primaryH - v.maxY, width: v.width, height: v.height) }
  }
  nonisolated static func restorePolicy(waitTimeoutSeconds: Double) -> (timeoutSeconds: Float, retryDelayMicros: useconds_t, boundedWait: Double) { let b = waitTimeoutSeconds.isFinite ? min(max(0, waitTimeoutSeconds), 0.8) : 0; return b > 0 ? (0.35, 0, b) : (0.6, 20_000, 0) }
  nonisolated static func screenScaleMilli(backingScaleFactor: CGFloat) -> Int { (backingScaleFactor.isFinite && backingScaleFactor > 0) ? max(500, min(8000, Int((backingScaleFactor * 1000.0).rounded()))) : 2000 }
  static func screenScaleMilli(_ screen: NSScreen?) -> Int { screenScaleMilli(backingScaleFactor: screen?.backingScaleFactor ?? 2.0) }
  func borrowedWindowAXRefs() -> [AXUIElement] { Array(borrowedWindowRefs.values) }
  func setCapabilityStorage(_ storage: StorageService) { capabilityStorage = storage }
  func loadPersistedCapabilities(from data: Data?, currentScaleMilli: Int) {
    currentDisplayScaleMilli = max(500, min(8000, currentScaleMilli))
    if let data, !data.isEmpty {
      capabilityStore = CapabilityStore.decodeJSON(data, now: Date().timeIntervalSince1970)
      if capabilityStore.pruneEphemeralKeys() > 0 { scheduleCapabilityStoreSave() }
    }
  }
  func updateDisplayScaleMilli(_ scaleMilli: Int) { let c = max(500, min(8000, scaleMilli)); guard c != currentDisplayScaleMilli else { return }; currentDisplayScaleMilli = c; clearKnownMinWidths() }
  func clearKnownMinWidths() { capabilityRegistry.removeAll() }

  private func sharedBundleBucketKey(entityId: String, bundleId: String) -> String? { (!entityId.contains("#win-") && !entityId.contains("#pid-") && !bundleId.isEmpty && !bundleId.lowercased().hasPrefix("unknown.")) ? bundleId : nil }
  func capabilities(for entityId: String, bundleId: String = "") -> WindowCapabilities {
    if let ram = capabilityRegistry.get(entityId) { return ram }; let now = Date().timeIntervalSince1970
    for key in [entityId] + (sharedBundleBucketKey(entityId: entityId, bundleId: bundleId).map { [$0] } ?? []) where CapabilityStore.isPersistableAppKey(key) {
      if let warm = capabilityStore.lookup(key: key, scaleMilli: currentDisplayScaleMilli, now: now) {
        let initial = warm.recheckingResizableLimits()
        capabilityRegistry.set(entityId, initial)
        return initial
      }
    }
    return WindowCapabilities()
  }
  func capabilityBadge(for entity: StageEntity) -> String? { capabilities(for: entity.id, bundleId: entity.bundleId).constraintBadgeText }
  func capabilityBadge(for entityId: String) -> String? { capabilities(for: entityId).constraintBadgeText }
  func knownMinWidth(for entity: StageEntity) -> CGFloat { capabilities(for: entity.id, bundleId: entity.bundleId).effectiveMinWidth }
  private func persistCapability(_ caps: WindowCapabilities, entityId: String, bundleId: String) {
    guard !caps.accessDenied && (caps.converged || caps.observationCount > 0) else { return }; let now = Date().timeIntervalSince1970
    var changed = false
    if CapabilityStore.isPersistableAppKey(entityId) {
      if capabilityStore.upsert(key: entityId, scaleMilli: currentDisplayScaleMilli, capabilities: caps, now: now) { changed = true }
    }
    if let bKey = sharedBundleBucketKey(entityId: entityId, bundleId: bundleId), CapabilityStore.isPersistableAppKey(bKey) {
      if capabilityStore.upsert(key: bKey, scaleMilli: currentDisplayScaleMilli, capabilities: caps, now: now) { changed = true }
    }
    if changed { scheduleCapabilityStoreSave() }
  }
  @discardableResult func observeCapability(entityId: String, requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome { let o = capabilityRegistry.observe(key: entityId, requested: requested, actual: actual, hint: hint); persistCapability(capabilityRegistry.getOrDefault(entityId), entityId: entityId, bundleId: ""); return o }
  func resetCapabilities(for entityId: String, bundleId: String) { capabilityRegistry.remove(entityId); slowResizeEntityIds.remove(entityId); capabilityStore.reset(key: entityId); if !bundleId.isEmpty { capabilityStore.reset(key: bundleId) }; scheduleCapabilityStoreSave(immediate: true) }
  func invalidateWindowAndReconcileCapabilities(pid: pid_t, entityId: String, bundleId: String, liveSize: CGSize) {
    if pid > 0 { AXWindowGateway.invalidateCache(forPid: pid) }; borrowedWindowRefs.removeValue(forKey: entityId)
    let cur = capabilities(for: entityId, bundleId: bundleId); if cur.reconciledWithLiveWindowSize(liveSize) != cur { resetCapabilities(for: entityId, bundleId: bundleId) }
  }
  private func scheduleCapabilityStoreSave(immediate: Bool = false) {
    capabilitySaveWorkItem?.cancel(); capabilitySaveWorkItem = nil; guard capabilityStorage != nil else { return }; let snap = capabilityStore
    let work = DispatchWorkItem { [weak self] in let d = snap.encodeJSON(); DispatchQueue.main.async { guard let self else { return }; if !immediate { self.capabilitySaveWorkItem = nil }; if let d { self.capabilityStorage?.saveCapabilityStore(d) } } }
    if immediate { journalIOQueue.async(execute: work) } else { capabilitySaveWorkItem = work; journalIOQueue.asyncAfter(deadline: .now() + StageTiming.capabilityStoreSaveDebounceSeconds, execute: work) }
  }
  func flushPersistedCapabilitiesIfNeeded() { guard capabilitySaveWorkItem != nil, let s = capabilityStorage else { return }; capabilitySaveWorkItem?.cancel(); capabilitySaveWorkItem = nil; if let d = capabilityStore.encodeJSON() { s.saveCapabilityStore(d) } }
  @discardableResult private func integrateCapabilities(entityId: String, bundleId: String, caps: WindowCapabilities, slotWidth: CGFloat, isRibbon: Bool, persist: Bool) -> Bool {
    let prevEff = capabilityRegistry.get(entityId)?.effectiveMinWidth ?? 0; capabilityRegistry.set(entityId, caps); let newEff = caps.effectiveMinWidth
    if persist { persistCapability(caps, entityId: entityId, bundleId: bundleId) }; return isRibbon && newEff > slotWidth + caps.effectiveToleranceW && newEff > prevEff + 4
  }

  private func dropBorrowedState(entityId: String) -> AXUIElement? { positionReturnedIds.remove(entityId); parkedWindowScreenRects.removeValue(forKey: entityId); latestIncomingIds.remove(entityId); cancelSettleTasks(for: entityId); if tiledEntityId == entityId { tiledEntityId = nil }; return borrowedWindowRefs.removeValue(forKey: entityId) }
  @discardableResult func reserveSlot(entityId: String?, bundleId: String, pid: pid_t = 0, slotIndex: Int, now: Double = ProcessInfo.processInfo.systemUptime, ttlSeconds: Double? = nil) -> SlotReservation? { slotReservations.reserve(entityId: entityId, bundleId: bundleId, pid: pid, slotIndex: slotIndex, now: now, ttlSeconds: ttlSeconds) }
  @discardableResult func bindSlotReservation(entityId: String?, bundleId: String = "", pid: pid_t = 0, windowId: Int, now: Double = ProcessInfo.processInfo.systemUptime) -> SlotReservation? { slotReservations.bindWindow(entityId: entityId, bundleId: bundleId, pid: pid, windowId: windowId, now: now) }
  @discardableResult func releaseSlotReservation(entityId: String?, bundleId: String = "", pid: pid_t = 0) -> Int { slotReservations.release(entityId: entityId, bundleId: bundleId, pid: pid) }
  func isSlotReserved(entityId: String, bundleId: String = "", pid: pid_t = 0, now: Double = ProcessInfo.processInfo.systemUptime) -> Bool { slotReservations.isReserved(entityId: entityId, bundleId: bundleId, pid: pid, now: now) }
  private func cancelSettleTasks(for entityId: String) { settleWorkItems.removeValue(forKey: entityId)?.forEach { $0.cancel() }; settleTargetKeys.removeValue(forKey: entityId) }
  private func cancelAllSettleTasks() { for items in settleWorkItems.values { items.forEach { $0.cancel() } }; settleWorkItems.removeAll(); settleTargetKeys.removeAll() }
  func waitOrScheduleAfterInitialRecovery(_ action: @escaping @MainActor () -> Void) {
    if isInitialRecoveryInFlight {
      pendingPostRecoveryActions.append(action)
    } else {
      action()
    }
  }
  func retryPendingJournalRecoveryIfNeeded() {
    guard hasPendingRecoveryWaitingForAuth, !isInitialRecoveryInFlight, AXIsProcessTrusted() else { return }
    hasPendingRecoveryWaitingForAuth = false
    scheduleJournalBackupRestoreIfNeeded()
  }
  // Only probe missing windows. A hidden app, Space switch, or an AX timeout
  // alone never authorizes discarding a saved desktop frame.
  func checkBorrowedWindows(visible: Set<Int>) {
    guard isBorrowingActive, !checkingWindows, !isTilingInFlight else { return }
    closedKeys = closedKeys.filter { !visible.contains($0.window) }
    let returned = paused.filter { visible.contains($0.value.window) }
    for id in returned.keys { paused[id] = nil }
    if !returned.isEmpty { onStageWindowsChanged?([]) }
    let missing = journalState.activeJournals.values.compactMap { entry -> (BorrowJournalEntry, AXUIElement)? in
      guard let wid = entry.windowId, !visible.contains(wid), let ref = borrowedWindowRefs[entry.entityId] else { return nil }
      return (entry, ref)
    }
    guard !missing.isEmpty else { return }
    checkingWindows = true
    let generation = tilingGeneration
    prewarmQueue.async { [weak self] in
      let all = CGWindowSnapshot.captureOnScreen(layerZeroOnly: false, forceRefresh: true)
      let changes = missing.compactMap { entry, ref -> (BorrowJournalEntry, StageWindowKey, Bool)? in
        guard let wid = entry.windowId else { return nil }
        let key = StageWindowKey(pid: entry.pid, window: wid)
        AXWindowGateway.applyTimeout(ref, seconds: 0.3)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(ref, kAXMinimizedAttribute as CFString, &value)
        let onScreen = all.contains { $0.isOnscreen && key.matches(pid: Int($0.pid), window: Int($0.wid)) }
        let invalid = status == .invalidUIElement
        guard let state = StageWindowStatus.confirmed(minimized: status == .success && value as? Bool == true,
          invalidReference: invalid, absentFromAX: invalid && key.absentFromAX(), onScreen: onScreen) else { return nil }
        return (entry, key, state == .closed)
      }
      DispatchQueue.main.async {
        guard let self else { return }
        self.checkingWindows = false
        guard self.isBorrowingActive, generation == self.tilingGeneration else { return }
        var lost = Set<String>()
        for (entry, key, closed) in changes {
          let id = entry.entityId
          guard self.journalState.activeJournals[id] == entry, self.borrowedWindowRefs[id] != nil,
                self.requestedReopen != id else { continue }
          if self.paused[id] == key && !closed { continue }
          if self.latestIncomingIds.contains(id) || closed { lost.insert(id) }
          self.pauseWindow(id, key: key)
          if closed {
            self.closedKeys.insert(key)
            self.paused[id] = nil
            self.restores.cancel(id)
            self.journalState.completeDepartingRestore(entityIds: [id])
            _ = self.dropBorrowedState(entityId: id)
            self.slowResizeEntityIds.remove(id)
            AXWindowGateway.invalidateCache(forPid: pid_t(key.pid))
            self.journalIOQueue.async { [recovery = self.recovery] in
              _ = recovery.acknowledge(entry, restored: true) { true }
            }
          }
        }
        if !lost.isEmpty { self.onStageWindowsChanged?(lost) }
      }
    }
  }

  private func pauseWindow(_ id: String, key: StageWindowKey) {
    paused[id] = key
    cancelSettleTasks(for: id)
    parkedWindowScreenRects[id] = nil
    tiledWindowIds.removeAll { $0 == key.window }
    if tiledEntityId == id { tiledEntityId = nil }
    _ = slotReservations.release(entityId: id, bundleId: "", pid: pid_t(key.pid))
  }

  func handleProcessTerminated(pid: pid_t) {
    guard pid > 0 else { return }
    closedKeys = closedKeys.filter { $0.pid != Int(pid) }
    paused = paused.filter { $0.value.pid != Int(pid) }
    let lost = latestIncomingIds.filter { journalState.activeJournals[$0]?.pid == Int(pid) }
    manualReturns.forget(pid: Int(pid))
    AXWindowGateway.invalidateCache(forPid: pid)
    _ = slotReservations.release(entityId: nil, bundleId: "", pid: pid)
    let deadWids = Set(journalState.activeJournals.values.filter { $0.pid == Int(pid) }.compactMap(\.windowId))
    let dead = journalState.activeJournals.values.filter { $0.pid == Int(pid) }
    let deadIds = journalState.purgeTerminatedPid(Int(pid))
    for id in deadIds {
      restores.cancel(id)
      _ = dropBorrowedState(entityId: id)
      slowResizeEntityIds.remove(id)
    }
    for (eid, ref) in Array(borrowedWindowRefs) {
      var refPid: pid_t = 0
      if AXUIElementGetPid(ref, &refPid) == .success, refPid == pid {
        restores.cancel(eid)
        _ = dropBorrowedState(entityId: eid)
        slowResizeEntityIds.remove(eid)
      }
    }
    if !deadWids.isEmpty { tiledWindowIds.removeAll { deadWids.contains($0) } }
    if !lost.isEmpty { onStageWindowsChanged?(lost) }
    if !dead.isEmpty {
      journalIOQueue.async { [recovery] in
        for entry in dead { _ = recovery.acknowledge(entry, restored: true) { true } }
      }
    }
  }
  /// A tear-off may target a rail item that has never been tiled. Serialize
  /// with in-flight tiling and prepare its original before the first AX write.
  @discardableResult func detachWindow(_ entity: StageEntity, to destination: CGRect?,
                                       completed: @escaping @MainActor (Bool) -> Void) -> Bool {
    let id = entity.id
    guard isPerimeterModeActive, !startupRecoveryBlocked, !loadingRecoveryFiles, AXIsProcessTrusted(),
          let pid = pid_t(exactly:entity.pid), pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
          let wid = entity.windowId, wid > 0, UInt32(exactly:wid) != nil,
          let app = NSRunningApplication(processIdentifier:pid),
          Self.shouldRestoreWindow(expectedBundleId:entity.bundleId, runningBundleId:app.bundleIdentifier),
          !app.isTerminated else { return false }
    let key = StageWindowKey(pid:entity.pid, window:wid)
    let original = journalState.activeJournals[id], launch = app.launchDate?.timeIntervalSince1970
    guard original?.matches(pid:entity.pid, windowId:wid, launch:launch) != false,
          !closedKeys.contains(key) else { return false }
    manualReturns.mark(id, key:key)
    if requestedReopen == id { requestedReopen = nil }
    bumpGeneration()
    let ref = dropBorrowedState(entityId:id)
    tiledWindowIds.removeAll { $0 == wid }
    _ = slotReservations.release(entityId:id, bundleId:entity.bundleId, pid:pid)
    let ticket = restores.start(id), screens = currentVisibleQuartzScreens()
    let title = entity.windowTitle, bundle = entity.bundleId
    axTilerQueue.async { [weak self, restores, recovery] in
      let current = { restores.isCurrent(id,ticket) }
      guard current() else { return }
      var saved = original
      let ok: Bool = {
        if saved == nil {
          guard let win = AXWindowGateway.findWindow(pid:pid, windowTitle:title, windowId:wid) else { return false }
          var owner: pid_t = 0
          let meta = AXWindowGateway.batchInspect(win, pid:pid, includeSettable:false)
          guard AXUIElementGetPid(win,&owner) == .success, owner == pid, meta.windowId.map(Int.init) == wid,
                let frame = meta.frame, Self.isJournalEligibleWindow(meta:meta, frame:frame, bundleId:bundle),
                current() else { return false }
          let entry = BorrowJournalEntry(entityId:id, pid:Int(pid), bundleId:bundle, windowTitle:title,
            x:frame.minX, y:frame.minY, width:frame.width, height:frame.height, windowId:wid, processLaunchEpoch:launch)
          saved = try? recovery.prepare([entry], current:current)[id]
        }
        guard let saved, current() else { return false }
        return Self.restoreWindow(saved, recovery:recovery, ref:ref, allowRehide:false, availableQuartzScreens:screens,
          releaseArea:destination, isCancelled:{ !current() })
      }()
      let record = saved
      DispatchQueue.main.async {
        guard let self, restores.finish(id,ticket) else { return }
        if let record {
          if ok { _ = self.journalState.acknowledgeRestore(record, succeeded:true, current:true) }
          else { self.journalState.retainUnrestored(record) }
        }
        completed(ok)
      }
    }
    return true
  }

  @discardableResult func returnSingleWindow(entityId: String, onFailure: @escaping @MainActor () -> Void = {}) -> Bool {
    guard let entry = journalState.activeJournals[entityId] else { return false }
    manualReturns.mark(entry)
    _ = bumpGeneration()
    let ref = dropBorrowedState(entityId: entityId)
    let allowRehide = !journalState.activeJournals.values.contains { $0.entityId != entityId && $0.pid == entry.pid }
    let ticket = restores.start(entityId), screens = currentVisibleQuartzScreens()
    restoreQueue.async { [weak self] in
      guard let self, self.restores.isCurrent(entityId, ticket) else { return }
      let ok = Self.restoreWindow(entry, recovery: self.recovery, ref: ref, allowRehide: allowRehide, availableQuartzScreens: screens) {
        !self.restores.isCurrent(entityId, ticket)
      }
      DispatchQueue.main.async {
        let current = self.restores.finish(entityId, ticket)
        _ = self.journalState.acknowledgeRestore(entry, succeeded: ok, current: current)
        if current && !ok { onFailure() }
      }
    }
    return true
  }
  @discardableResult func releaseBorrowedWindowForQuit(entityId: String, pid: pid_t) -> Bool {
    guard pid > 0, let app = NSRunningApplication(processIdentifier: pid),
          journalState.mayReleaseAfterQuit(entityId: entityId, pid: Int(pid), terminated: app.isTerminated)
    else { return false }
    handleProcessTerminated(pid: pid)
    return true
  }
  func prewarmNeighbors(_ entities: [StageEntity]) {
    guard AXIsProcessTrusted(), isPerimeterModeActive, !entities.isEmpty else { return }; let gen = tilingGeneration, genLock = generationLock
    let specs: [(pid_t, Int?, String, CGRect?)] = entities.compactMap { $0.pid > 0 ? (pid_t($0.pid), $0.windowId, $0.windowTitle, $0.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }) : nil }; guard !specs.isEmpty else { return }
    prewarmQueue.asyncAfter(deadline: .now() + StageTiming.neighborPrewarmDelaySeconds) { for s in specs { if genLock.withLock({ $0 }) != gen { return }; AXWindowGateway.prewarmWindowHandle(pid: s.0, windowId: s.1, windowTitle: s.2, boundsHint: s.3) } }
  }
  func mainMacStageWindow() -> NSWindow? { let ok: (NSWindow) -> Bool = { !($0 is NSPanel) && $0.identifier?.rawValue != "MacStageMainBackdrop" && $0.frame.width > 400 }; return NSApp.windows.first(where: { $0.isVisible && ok($0) }) ?? NSApp.windows.first(where: ok) }
  func currentMainWindowDebugState() -> (level: Int, ignoresMouse: Bool) { mainMacStageWindow().map { ($0.level.rawValue, $0.ignoresMouseEvents) } ?? (0, false) }
  @discardableResult private func bumpGeneration() -> Int { tilingGeneration &+= 1; let g = tilingGeneration; generationLock.withLock { $0 = g }; return g }

  func tileRealWindows(slots: [(entity: StageEntity, appKitRect: NSRect)], activeEntityId: String, activateTargetApp: Bool = true, backdropWindowNumber: Int? = nil, stageQuartzBounds: CGRect? = nil, onComplete: ((_ windowIds: [Int], _ minWidthsChanged: Bool) -> Void)? = nil) {
    guard AXIsProcessTrusted() else { onComplete?([], false); return }
    if hasPendingRecoveryWaitingForAuth { retryPendingJournalRecoveryIfNeeded() }
    guard !loadingRecoveryFiles, !startupRecoveryBlocked else {
      onRecoveryProblem?(startupRecoveryBlocked ? "原位记录读取失败，已暂停排布并保留文件" : "正在恢复桌面，请稍候")
      onComplete?([], false)
      return
    }
    let mainScreenH = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900.0, gen = bumpGeneration(), genLock = generationLock, isStale: @Sendable () -> Bool = { genLock.withLock { $0 } != gen }
    var ordered = slots; if let idx = ordered.firstIndex(where: { $0.entity.id == activeEntityId }), ordered.count > 1 { ordered.append(ordered.remove(at: idx)) }
    let shouldActivate = activateTargetApp && !hasBlockingModalOrSheet; if shouldActivate, ordered.contains(where: { $0.entity.id == activeEntityId }) { tiledEntityId = activeEntityId }
    let explicit = requestedReopen
    requestedReopen = nil
    let jobs: [TileJobSpec] = ordered.compactMap { e, rect in
      guard !wasReturned(e), rect.width >= StageLayout.minRibbonColumnWidth, rect.height >= 140 else { return nil }
      let pid = e.pid > 0 ? e.pid : Int(NSRunningApplication.runningApplications(withBundleIdentifier: e.bundleId).first?.processIdentifier ?? 0); guard pid > 0, pid_t(exactly: pid) != nil else { return nil }
      return TileJobSpec(canReopen: explicit == e.id && activeEntityId == e.id, entityId: e.id, bundleId: e.bundleId, windowTitle: e.windowTitle, appName: e.windowBadge ?? e.name, pid: pid, windowId: e.windowId, appKitRect: rect, sourceBoundsQuartz: e.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }, existingJournal: journalState.activeJournals[e.id], cachedWin: borrowedWindowRefs[e.id], capabilities: capabilities(for: e.id, bundleId: e.bundleId))
    }
    let incomingIds = Set(jobs.map(\.entityId)); latestIncomingIds = incomingIds; cancelAllSettleTasks()
    for id in incomingIds { restores.cancel(id) }
    let departing: [(entry: BorrowJournalEntry, ref: AXUIElement?, positionOnly: Bool)] = returnWindowsOnLeave ? journalState.activeJournals.filter { !incomingIds.contains($0.key) && !positionReturnedIds.contains($0.key) && paused[$0.key] == nil && !manualReturns.contains($0.key, pid: $0.value.pid, window: $0.value.windowId) }.map { ($0.value, borrowedWindowRefs[$0.key], slowResizeEntityIds.contains($0.key)) } : []
    let requestedAt = CFAbsoluteTimeGetCurrent(), batchEpoch = journalState.beginBatch(); inFlightTilingCount &+= 1
    let decInFlight: @MainActor () -> Void = { [weak self] in if let self, self.inFlightTilingCount > 0 { self.inFlightTilingCount -= 1 } }
    let screensSnapshot = currentVisibleQuartzScreens()

    axTilerQueue.async { [weak self, recovery] in
      if isStale() {
        DispatchQueue.main.async {
          decInFlight()
          guard let self else { return }
          if self.isBorrowingActive && self.inFlightTilingCount == 0 { onComplete?(self.tiledWindowIds, false) }
        }
        return
      }
      let qWait = Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000), fsSkipped = OSAllocatedUnfairLock<[(String, String)]>(initialState: [])
      let minimized = OSAllocatedUnfairLock<[String: StageWindowKey]>(initialState: [:])
      let batch = Self.performAXTilingBatch(jobs: jobs, recovery: recovery, screens: screensSnapshot, mainScreenH: mainScreenH, activateTargetApp: shouldActivate, backdropWindowNumber: backdropWindowNumber, stageQuartzBounds: stageQuartzBounds, isStale: isStale, onMinimized: { id, key in minimized.withLock { $0[id] = key } }) { eid, name in fsSkipped.withLock { $0.append((eid, name)) } }
      let skippedFS = fsSkipped.withLock { $0 }, skippedMin = minimized.withLock { $0 }
      DispatchQueue.main.async {
        decInFlight(); guard let self else { return }; var minWChanged = false
        for out in batch.outcomes {
          let eid = out.job.entityId
          if let r = self.journalState.handleBatchOutcome(entityId: eid, createdJournal: out.createdJournal, batchEpoch: batchEpoch, isCurrentIncoming: self.latestIncomingIds.contains(eid)) {
            guard !self.latestIncomingIds.contains(eid) || !self.isBorrowingActive else { continue }
            self.journalState.retainUnrestored(r)
            let ref = out.winRef, ticket = self.restores.start(eid)
            self.restoreQueue.async { [weak self] in
              guard let self, self.restores.isCurrent(eid, ticket) else { return }
              let restored = Self.restoreWindow(r, recovery: self.recovery, ref: ref, availableQuartzScreens: screensSnapshot) { !self.restores.isCurrent(eid, ticket) }
              DispatchQueue.main.async {
                let current = self.restores.finish(eid, ticket)
                _ = self.journalState.acknowledgeRestore(r, succeeded: restored, current: current)
              }
            }
            continue
          }
          if self.manualReturns.contains(eid, pid:out.job.pid, window:out.job.windowId) { continue }
          self.borrowedWindowRefs[eid] = out.winRef; guard self.isBorrowingActive else { continue }; self.positionReturnedIds.remove(eid)
          if out.setMs > Self.slowResizeThresholdMs {
            if self.slowResizeEntityIds.count >= 128 { self.slowResizeEntityIds.removeFirst() }
            self.slowResizeEntityIds.insert(eid)
          }
          if out.completedPhase2, self.integrateCapabilities(entityId: eid, bundleId: out.job.bundleId, caps: out.updatedCapabilities, slotWidth: out.job.appKitRect.width, isRibbon: jobs.count > 1, persist: true) { minWChanged = true }
        }
        if let problem = batch.missing.first(where: { $0.contains("原位") || $0.contains("归属") }) {
          self.onRecoveryProblem?(problem)
        }
        let dispatchDeparting = { [weak self] in
          guard let self, self.isBorrowingActive, !departing.isEmpty else { return }
          let toRestore = departing.filter {
            !self.manualReturns.contains($0.entry.entityId, pid:$0.entry.pid, window:$0.entry.windowId) &&
            !(self.tilingGeneration != gen && self.latestIncomingIds.contains($0.entry.entityId))
          }; guard !toRestore.isEmpty else { return }
          let requests = toRestore.map { (item: $0, ticket: self.restores.start($0.entry.entityId)) }
          self.restoreQueue.async { [weak self] in
            guard let self else { return }
            let results = requests.map { request -> Bool in
              let item = request.item, id = item.entry.entityId
              guard self.restores.isCurrent(id, request.ticket) else { return false }
              return Self.restoreWindow(item.entry, recovery: self.recovery, ref: item.ref, positionOnly: item.positionOnly,
                                        allowRehide: false, availableQuartzScreens: screensSnapshot) {
                !self.restores.isCurrent(id, request.ticket)
              }
            }
            DispatchQueue.main.async {
              for (request, ok) in zip(requests, results) {
                let entry = request.item.entry, id = entry.entityId
                let current = self.restores.finish(id, request.ticket)
                guard current, ok,
                      self.journalState.activeJournals[id] == entry else { continue }
                if request.item.positionOnly { self.positionReturnedIds.insert(id); continue }
                if self.journalState.acknowledgeRestore(entry, succeeded: ok, current: current) {
                  self.borrowedWindowRefs.removeValue(forKey: id)
                }
              }
            }
          }
        }
        let completed = batch.outcomes.filter(\.completedPhase2)
        guard self.tilingGeneration == gen, self.isBorrowingActive else {
          dispatchDeparting()
          if self.isBorrowingActive && self.inFlightTilingCount == 0 { onComplete?(self.tiledWindowIds, false) }
          return
        }
        if let firstFS = skippedFS.first { self.onNativeFullScreenSkipped?(firstFS.0, firstFS.1) }
        var finalIds: [Int] = [], resolvedByEntity: [String: Int] = [:]
        for out in completed {
          self.parkedWindowScreenRects[out.job.entityId] = out.finalScreenRect
          if let wid = out.resolvedWinId, wid > 0 { finalIds.append(wid); resolvedByEntity[out.job.entityId] = wid }
        }
        let nowTs = ProcessInfo.processInfo.systemUptime, completedIds = Set(completed.map(\.job.entityId)), fsSkippedIds = Set(skippedFS.map(\.0))
        _ = self.slotReservations.pruneExpired(now: nowTs)
        for (slotIdx, job) in jobs.enumerated() {
          if completedIds.contains(job.entityId) {
            if let wid = resolvedByEntity[job.entityId], wid > 0 {
              _ = self.slotReservations.bindWindow(entityId: job.entityId, bundleId: job.bundleId, pid: pid_t(job.pid), windowId: wid, now: nowTs)
            }
            _ = self.slotReservations.release(entityId: job.entityId, bundleId: job.bundleId, pid: pid_t(job.pid))
          } else if skippedMin[job.entityId] == nil && !fsSkippedIds.contains(job.entityId) {
            _ = self.slotReservations.reserve(entityId: job.entityId, bundleId: job.bundleId, pid: pid_t(job.pid), slotIndex: slotIdx, now: nowTs)
          }
        }
        self.tiledWindowIds = finalIds
        for (id, key) in skippedMin { self.pauseWindow(id, key: key) }
        let totalMs = max(0, Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000)); self.lastSwitchLatencyMs = totalMs
        self.lastTileTimingReport = "total=\(totalMs) queue=\(qWait) jobs=\(jobs.count) " + (completed.map(\.timing) + batch.missing).joined(separator: " ")
        onComplete?(finalIds, minWChanged); dispatchDeparting()
        if !skippedMin.isEmpty { self.onStageWindowsChanged?(Set(skippedMin.keys)) }
        let unsettled = completed.filter { !$0.alreadySettled && (!$0.updatedCapabilities.converged || !$0.updatedCapabilities.isSettledFor(current: $0.finalScreenRect, target: $0.fittedAppKitRect)) }
        if !unsettled.isEmpty { self.settleFramesLater(gen: gen, outcomes: unsettled, mainScreenH: mainScreenH, isRibbon: jobs.count > 1, onComplete: onComplete) }
      }
    }
  }

  private func settleFramesLater(gen: Int, outcomes: [TileJobOutcome], mainScreenH: CGFloat, isRibbon: Bool, onComplete: ((_ windowIds: [Int], _ minWidthsChanged: Bool) -> Void)?) {
    var activeOutcomes: [TileJobOutcome] = []
    for out in outcomes {
      let r = out.fittedAppKitRect
      let key = "\(gen)|\(Int(r.minX.rounded()))|\(Int(r.minY.rounded()))|\(Int(r.width.rounded()))|\(Int(r.height.rounded()))"
      if settleTargetKeys[out.job.entityId] == key, let existing = settleWorkItems[out.job.entityId], !existing.isEmpty { continue }
      cancelSettleTasks(for: out.job.entityId)
      settleTargetKeys[out.job.entityId] = key
      activeOutcomes.append(out)
    }
    guard !activeOutcomes.isEmpty else { return }
    let schedule: [(TimeInterval, Bool)] = activeOutcomes.contains { !$0.updatedCapabilities.converged || $0.job.capabilities.observationCount == 0 } ? [(0.22, false), (0.85, true)] : [(0.24, true)]
    let entityIds = activeOutcomes.map(\.job.entityId)
    for (stepIdx, (delay, isFinal)) in schedule.enumerated() {
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.tilingGeneration == gen, self.isBorrowingActive else { return }
        let capsSnap = Dictionary(activeOutcomes.map { ($0.job.entityId, self.capabilityRegistry.getOrDefault($0.job.entityId)) }, uniquingKeysWith: { a, _ in a }), genLock = self.generationLock
        self.axTilerQueue.async { [weak self] in
          guard let self, genLock.withLock({ $0 }) == gen else { return }
          var learned: [(String, String, WindowCapabilities, CGFloat)] = [], updated: [(String, NSRect)] = [], settledIds: [String] = []
          for out in activeOutcomes {
            if genLock.withLock({ $0 }) != gen { return }
            if AXWindowGateway.isPidCircuitOpen(out.pid) { continue }
            AXWindowGateway.applyTimeout(out.winRef, seconds: 0.45)
            guard !AXWindowGateway.isMinimized(of: out.winRef), let cur = AXWindowGateway.readFrame(of: out.winRef) else { continue }
            var caps = capsSnap[out.job.entityId] ?? out.updatedCapabilities, finalPos = cur.origin, finalSz = cur.size
            let rect = out.job.appKitRect, fitted = fitWindowInSlot(slot: rect, capabilities: caps), fittedQ = Self.appKitToQuartzOrigin(fitted, mainScreenH: mainScreenH), curAppKit = Self.quartzToAppKit(pos: cur.origin, size: cur.size, mainScreenH: mainScreenH)
            if caps.isSettledFor(current: curAppKit, target: fitted) {
              if !caps.converged {
                caps.observeActualFrame(requested: fitted, actual: curAppKit)
                learned.append((out.job.entityId, out.job.bundleId, caps, rect.width))
              }
              updated.append((out.job.entityId, curAppKit))
              settledIds.append(out.job.entityId)
              continue
            }
            if caps.converged {
              if hypot(cur.minX - fittedQ.x, cur.minY - fittedQ.y) > caps.settleTolerance, AXWindowGateway.isPositionSettable(of: out.winRef) { AXWindowGateway.withEnhancedUIDisabled(pid: out.pid) { AXWindowGateway.setPosition(of: out.winRef, to: fittedQ) }; finalPos = AXWindowGateway.position(of: out.winRef) ?? fittedQ }
            } else {
              let res = Self.applyAndObserveFrame(win: out.winRef, pid: out.pid, slotRect: rect, caps: &caps, knownPos: cur.origin, knownSize: cur.size, mainScreenH: mainScreenH, retryDelayMicros: isFinal ? 6_000 : 4_000, allowResizeRefit: false)
              (finalPos, finalSz) = (res.pos, res.size); learned.append((out.job.entityId, out.job.bundleId, caps, rect.width))
            }
            updated.append((out.job.entityId, Self.quartzToAppKit(pos: finalPos, size: finalSz, mainScreenH: mainScreenH)))
          }
          DispatchQueue.main.async {
            guard self.tilingGeneration == gen, self.isBorrowingActive else { return }; for (id, r) in updated { self.parkedWindowScreenRects[id] = r }
            if isFinal || settledIds.count == activeOutcomes.count { for id in entityIds { self.cancelSettleTasks(for: id) } } else if stepIdx == 0 { for id in settledIds { self.cancelSettleTasks(for: id) } }
            var changed = false; for (id, bid, caps, slotW) in learned where self.integrateCapabilities(entityId: id, bundleId: bid, caps: caps, slotWidth: slotW, isRibbon: isRibbon, persist: isFinal) { changed = true }
            if changed && isRibbon && self.isPerimeterModeActive { onComplete?(self.tiledWindowIds, true) }
          }
        }
      }
      for id in entityIds { settleWorkItems[id, default: []].append(work) }
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }

  private nonisolated static func appKitToQuartzOrigin(_ rect: CGRect, mainScreenH: CGFloat) -> CGPoint { CGPoint(x: rect.minX, y: mainScreenH - rect.maxY) }
  private nonisolated static func quartzToAppKit(pos: CGPoint, size: CGSize, mainScreenH: CGFloat) -> CGRect { CGRect(x: pos.x, y: mainScreenH - pos.y - size.height, width: size.width, height: size.height) }
  private nonisolated static func resizableHint(from a: AXWindowGateway.FrameApplyResult) -> ResizableHint { ResizableHint(resizableW: a.sizeSettable, resizableH: a.sizeSettable, accessDenied: (a.posErr == .apiDisabled || a.sizeErr == .apiDisabled)) }
  private nonisolated static func runGroups<T>(_ groups: [T], _ work: (T) -> Void) { if groups.count > 1 { DispatchQueue.concurrentPerform(iterations: groups.count) { work(groups[$0]) } } else if let only = groups.first { work(only) } }
  private nonisolated static func raiseWindow(_ winEl: AXUIElement, focus: Bool) { _ = AXWindowGateway.performRaise(of: winEl, makeMain: true, focus: focus) }
  private nonisolated static func setFrontmost(pid: pid_t, timeout: Float = 0.5) -> AXUIElement { let a = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(a, seconds: timeout); AXWindowGateway.setBool(a, attribute: kAXFrontmostAttribute as CFString, value: true); return a }
  private nonisolated static func pollUntil(maxMicros: useconds_t, isStale: (@Sendable () -> Bool)? = nil, _ done: () -> Bool) { var w: useconds_t = 0; while w < maxMicros && isStale?() != true && !done() { usleep(StageTiming.activeRaisePollStepMicros); w &+= StageTiming.activeRaisePollStepMicros } }
  private nonisolated static func openAndRaise(pid: pid_t, bundleId: String, axApp: AXUIElement, winEl: AXUIElement?, timeoutMs: Int) { openOrActivateApp(pid: pid, bundleId: bundleId, waitTimeoutMillis: timeoutMs); AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true); if let winEl { _ = AXWindowGateway.performRaise(of: winEl, makeMain: false, focus: false) } }
  // AppKit can constrain the first resize to the previous display. Let the
  // scheduled settle pass measure the new display before learning a permanent cap.
  nonisolated static func deferDisplayConstraint(from source: CGRect?, to target: CGRect, actual: CGSize,
      screens: [CGRect], capabilities: WindowCapabilities) -> Bool {
    guard screens.count > 1, let source,
          abs(target.width - actual.width) > capabilities.effectiveToleranceW ||
          abs(target.height - actual.height) > capabilities.effectiveToleranceH else { return false }
    return crossesDisplays(from: source, to: target, screens: screens)
  }
  private nonisolated static func crossesDisplays(from source: CGRect, to target: CGRect, screens: [CGRect]) -> Bool {
    func display(_ frame: CGRect) -> Int? {
      screens.firstIndex { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }
    }
    guard let before = display(source), let after = display(target) else { return false }
    return before != after
  }

  private nonisolated static func applyAndObserveFrame(win: AXUIElement, pid: pid_t, slotRect: NSRect, caps: inout WindowCapabilities, knownPos: CGPoint?, knownSize: CGSize?, mainScreenH: CGFloat, retryDelayMicros: useconds_t, allowResizeRefit: Bool, screens: [CGRect] = [], original: CGRect? = nil) -> (pos: CGPoint, size: CGSize, desiredQ: CGPoint, fitted: NSRect) {
    var fitted = fitWindowInSlot(slot: slotRect, capabilities: caps), targetQ = appKitToQuartzOrigin(fitted, mainScreenH: mainScreenH)
    let a = AXWindowGateway.applyFrame(of: win, pid: pid, position: targetQ, size: fitted.size, knownPos: knownPos, knownSize: knownSize, retryDelayMicros: retryDelayMicros, timeoutSeconds: 0.6, toleranceW: caps.effectiveToleranceW, toleranceH: caps.effectiveToleranceH)
    var actPos = a.actualPos ?? targetQ, actSz = a.actualSize ?? fitted.size; let hint = resizableHint(from: a)
    if allowResizeRefit, !a.skippedFullScreen, a.posErr == .success, a.sizeErr == .success,
       (a.sizeSettable && caps.pendingGrowth(target: fitted.size, actual: actSz)) ||
       deferDisplayConstraint(from: original, to: CGRect(origin: targetQ, size: fitted.size), actual: actSz,
                              screens: screens, capabilities: caps) {
      caps.converged = false
      return (actPos, actSz, targetQ, fitted)
    }
    if !a.skippedFullScreen && caps.observeActualFrame(requested: fitted, actual: quartzToAppKit(pos: actPos, size: actSz, mainScreenH: mainScreenH), hint: hint) != .settled {
      let reFitted = fitWindowInSlot(slot: slotRect, capabilities: caps), reQ = appKitToQuartzOrigin(reFitted, mainScreenH: mainScreenH)
      let needPos = a.positionSettable && hypot(actPos.x - reQ.x, actPos.y - reQ.y) > 4, needSz = allowResizeRefit && a.sizeSettable && (abs(actSz.width - reFitted.width) > caps.effectiveToleranceW || abs(actSz.height - reFitted.height) > caps.effectiveToleranceH)
      if needPos || needSz {
        if needSz { let a2 = AXWindowGateway.applyFrame(of: win, pid: pid, position: reQ, size: reFitted.size, knownPos: actPos, knownSize: actSz, retryDelayMicros: 0, timeoutSeconds: 0.5, toleranceW: caps.effectiveToleranceW, toleranceH: caps.effectiveToleranceH); actPos = a2.actualPos ?? reQ; actSz = a2.actualSize ?? actSz }
        else { AXWindowGateway.withEnhancedUIDisabled(pid: pid) { AXWindowGateway.setPosition(of: win, to: reQ) }; actPos = AXWindowGateway.position(of: win) ?? reQ }
        if allowResizeRefit { _ = caps.observeActualFrame(requested: reFitted, actual: quartzToAppKit(pos: actPos, size: actSz, mainScreenH: mainScreenH), hint: hint) }
      }
      (fitted, targetQ) = (reFitted, reQ)
    }
    return (actPos, actSz, targetQ, fitted)
  }

  private nonisolated static func performAXTilingBatch(jobs: [TileJobSpec], recovery: WindowRecoveryJournal, screens: [CGRect], mainScreenH: CGFloat, activateTargetApp: Bool, backdropWindowNumber: Int?, stageQuartzBounds: CGRect?, isStale: @escaping @Sendable () -> Bool, onMinimized: @Sendable (String, StageWindowKey) -> Void, onFullScreenSkipped: (@Sendable (String, String) -> Void)? = nil) -> (outcomes: [TileJobOutcome], missing: [String]) {
    struct Prepared {
      let origIndex: Int; let job: TileJobSpec; let t0: CFAbsoluteTime; let pid: pid_t; let winEl: AXUIElement; let axWid: Int?; let reopened: Bool; let findMs: Int; var newJournal: BorrowJournalEntry; let initPos: CGPoint?; let initSize: CGSize?; let needsShrink, alreadySettled: Bool
      var moved = false, p2 = false, setMs = 0, frameMs = 0, timing = "", actualPos: CGPoint? = nil, actualSize: CGSize = .zero, desiredQ: CGPoint = .zero, finalPos: CGPoint = .zero, finalSz: CGSize = .zero, caps: WindowCapabilities, fittedRect: NSRect
    }
    var missing: [String] = []; func ms(_ t: CFAbsoluteTime) -> Int { Int((CFAbsoluteTimeGetCurrent() - t) * 1000) }; if isStale() || jobs.isEmpty { return ([], missing) }
    let p1Groups = TilingWavePlanner.groupByPid(Array(jobs.indices)) { pid_t(jobs[$0].pid) }, p1Lock = NSLock(); var collectedPrepared: [Prepared] = [], collectedMissing: [(Int, String)] = []
    runGroups(p1Groups) { groupIndices in
      var localPrepared: [Prepared] = [], localMissing: [(Int, String)] = [], claimed: [AXUIElement] = []
      for idx in groupIndices {
        if isStale() { return }
        let job = jobs[idx], t0 = CFAbsoluteTimeGetCurrent(), pid = pid_t(job.pid)
        if AXWindowGateway.isPidCircuitOpen(pid) { localMissing.append((idx, "[\(job.entityId) AX熔断跳过 pid=\(pid)]")); continue }
        let runApp = NSRunningApplication(processIdentifier: pid)
        guard runApp?.isTerminated != true else { localMissing.append((idx, "[\(job.entityId) 进程已退出 pid=\(pid)]")); continue }
        let launchEpoch = runApp?.launchDate?.timeIntervalSince1970
        if let saved = job.existingJournal,
           !saved.matches(pid: job.pid, windowId: job.windowId, launch: launchEpoch) {
          localMissing.append((idx, "[\(job.entityId) 原位记录属于其他窗口，暂停排布]"))
          continue
        }
        guard let requested = job.windowId, requested > 0, UInt32(exactly: requested) != nil else {
          localMissing.append((idx, "[\(job.entityId) 窗口号未确认，等待重新识别]"))
          continue
        }
        let wasHidden = runApp?.isHidden == true
        let validCached: AXUIElement? = job.cachedWin.flatMap { el in
          guard !claimed.contains(where: { CFEqual($0, el) }) else { return nil }
          AXWindowGateway.applyTimeout(el, seconds: 0.4)
          guard AXWindowGateway.size(of: el) != nil else { return nil }
          if let wid = job.windowId, wid > 0, let a = AXWindowGateway.windowID(of: el), a != CGWindowID(wid) { return nil }
          return el
        }
        let found = validCached ?? AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle, boundsHint: job.sourceBoundsQuartz, windowId: job.windowId, excluding: claimed)
        guard let winEl = found else { localMissing.append((idx, "[\(job.entityId) 无窗口 \(AXWindowGateway.windowsDiagnostic(pid: pid))]")); continue }; claimed.append(winEl)
        let meta = AXWindowGateway.batchInspect(winEl, pid: pid, includeSettable: false), isNativeFullScreen = meta.isFullScreen; if isNativeFullScreen { onFullScreenSkipped?(job.entityId, job.appName); continue }
        let axWid = meta.windowId.map(Int.init)
        var ownerPid: pid_t = 0
        guard AXUIElementGetPid(winEl, &ownerPid) == .success, ownerPid == pid, axWid == requested else {
          localMissing.append((idx, "[\(job.entityId) AX 窗口归属不符，等待重新识别]"))
          continue
        }
        let wasMinimized = meta.isMinimized || AXWindowGateway.isMinimized(of: winEl)
        if wasMinimized && !job.canReopen {
          onMinimized(job.entityId, StageWindowKey(pid: job.pid, window: requested))
          continue
        }
        // A minimized AX window may have no usable frame or standard subrole.
        // A verified, already borrowed window keeps its original journal.
        let resuming = wasMinimized && job.existingJournal != nil
        let f = resuming ? job.existingJournal.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) } : meta.frame
        guard let original = f, resuming || isJournalEligibleWindow(meta: meta, frame: original, bundleId: job.bundleId) else {
          localMissing.append((idx, "[\(job.entityId) 无有效原位，暂停排布]"))
          continue
        }
        let reopened = wasHidden || wasMinimized
        let journal = job.existingJournal ?? BorrowJournalEntry(
          entityId: job.entityId, pid: job.pid, bundleId: job.bundleId, windowTitle: job.windowTitle,
          x: original.minX, y: original.minY, width: original.width, height: original.height,
          windowId: requested, wasMinimized: wasMinimized ? true : nil, wasHidden: wasHidden ? true : nil,
          processLaunchEpoch: launchEpoch)
        var liveCaps = job.capabilities.reconciledWithLiveWindowSize(original.size)
        let target = CGRect(origin: appKitToQuartzOrigin(job.appKitRect, mainScreenH: mainScreenH), size: job.appKitRect.size)
        if job.existingJournal == nil || crossesDisplays(from: original, to: target, screens: screens) {
          liveCaps = liveCaps.recheckingResizableLimits()
        }
        let initFitted = fitWindowInSlot(slot: job.appKitRect, capabilities: liveCaps)
        let initAppKit = f.map { quartzToAppKit(pos: $0.origin, size: $0.size, mainScreenH: mainScreenH) }, tightPosHit = initAppKit.map { hypot($0.minX - initFitted.minX, $0.minY - initFitted.minY) <= 1.5 } ?? false
        let settled = !wasMinimized && !wasHidden && !reopened && liveCaps.converged && tightPosHit && (initAppKit.map { liveCaps.isSettledFor(current: $0, target: initFitted) } ?? false)
        localPrepared.append(Prepared(origIndex: idx, job: job, t0: t0, pid: pid, winEl: winEl, axWid: axWid, reopened: reopened, findMs: ms(t0), newJournal: journal, initPos: f?.origin, initSize: f?.size, needsShrink: (f?.width ?? initFitted.width) > initFitted.width + 4, alreadySettled: settled, caps: liveCaps, fittedRect: initFitted))
      }
      p1Lock.withLock { collectedPrepared.append(contentsOf: localPrepared); collectedMissing.append(contentsOf: localMissing) }
    }
    if isStale() { return ([], missing) }
    var prepared = collectedPrepared.sorted { $0.origIndex < $1.origIndex }; missing = collectedMissing.sorted { $0.0 < $1.0 }.map(\.1)

    // No unhide, reopen, unminimize, frame or focus write before this barrier.
    guard !prepared.isEmpty else { return ([], missing) }
    do {
      let saved = try recovery.prepare(prepared.map(\.newJournal), current: { !isStale() })
      for i in prepared.indices {
        guard let entry = saved[prepared[i].job.entityId] else { throw WindowRecoveryJournal.Failure.invalidRecord }
        prepared[i].newJournal = entry
      }
    } catch WindowRecoveryJournal.Failure.superseded {
      return ([], missing)
    } catch {
      return ([], missing + ["原位记录未能安全保存，已暂停本次排布"])
    }

    func buildOutcomes(cg: [CGWindowSnapshot]?) -> [TileJobOutcome] {
      prepared.compactMap { p in
        let axWid = p.axWid ?? AXWindowGateway.windowID(of: p.winEl).map(Int.init)
        let wid = axWid ?? ((p.p2 && cg != nil) ? resolveOnScreenCGWindowId(in: cg!, pid: p.pid, preferredWindowId: p.reopened ? nil : p.job.windowId, expectedQuartzOrigin: p.finalPos) : nil)
        let sz = p.p2 ? p.finalSz : (p.actualSize.width > 0 ? p.actualSize : p.fittedRect.size), sr = p.p2 ? quartzToAppKit(pos: p.finalPos, size: sz, mainScreenH: mainScreenH) : p.fittedRect
        return TileJobOutcome(job: p.job, pid: p.pid, createdJournal: p.newJournal, finalScreenRect: sr, fittedAppKitRect: p.fittedRect, resolvedWinId: wid, timing: p.timing, winRef: p.winEl, setMs: p.setMs, completedPhase2: p.p2, alreadySettled: p.alreadySettled, updatedCapabilities: p.caps)
      }
    }
    let applyWave: ([Int]) -> Void = { waveIndices in
      guard !waveIndices.isEmpty else { return }
      let groups = TilingWavePlanner.groupByPid(waveIndices) { prepared[$0].pid }, lock = NSLock(); var patches: [(Int, Int, Int, CGPoint, CGPoint?, CGSize, WindowCapabilities, NSRect)] = []
      runGroups(groups) { indices in
        var local: [(Int, Int, Int, CGPoint, CGPoint?, CGSize, WindowCapabilities, NSRect)] = []
        for i in indices {
          if isStale() { return }; let p = prepared[i], tSet = CFAbsoluteTimeGetCurrent(); var caps = p.caps
          if p.reopened {
            if let app = NSRunningApplication(processIdentifier: p.pid), app.isHidden, !isStale() {
              _ = app.unhide()
              pollUntil(maxMicros: StageTiming.unhideSettleMaxMicros, isStale: isStale) { !app.isHidden }
            }
            if p.job.canReopen, !isStale(), AXWindowGateway.isMinimized(of: p.winEl) {
              AXWindowGateway.setBool(p.winEl, attribute: kAXMinimizedAttribute as CFString, value: false)
              pollUntil(maxMicros: StageTiming.unminimizeSettleMaxMicros, isStale: isStale) { !AXWindowGateway.isMinimized(of: p.winEl) }
            }
            guard !isStale() else { return }
          }
          if p.alreadySettled, let curPos = p.initPos, let curSz = p.initSize { let f = fitWindowInSlot(slot: p.job.appKitRect, capabilities: caps); local.append((i, 0, ms(p.t0), appKitToQuartzOrigin(f, mainScreenH: mainScreenH), curPos, curSz, caps, f)); continue }
          let original = p.initPos.flatMap { origin in p.initSize.map { CGRect(origin: origin, size: $0) } }
          let res = applyAndObserveFrame(win: p.winEl, pid: p.pid, slotRect: p.job.appKitRect, caps: &caps, knownPos: p.reopened ? nil : p.initPos, knownSize: p.reopened ? nil : p.initSize, mainScreenH: mainScreenH, retryDelayMicros: caps.converged ? 0 : 4_000, allowResizeRefit: true, screens: screens, original: original)
          local.append((i, ms(tSet), ms(p.t0), res.desiredQ, res.pos, res.size, caps, res.fitted))
        }
        lock.withLock { patches.append(contentsOf: local) }
      }
      for (i, sMs, fMs, dQ, aPos, aSz, caps, fitted) in patches { prepared[i].moved = true; prepared[i].setMs = sMs; prepared[i].frameMs = fMs; prepared[i].actualPos = aPos; prepared[i].actualSize = aSz; prepared[i].desiredQ = dQ; prepared[i].caps = caps; prepared[i].fittedRect = fitted }
    }
    if isStale() { return (buildOutcomes(cg: nil), missing) }
    if prepared.count <= 1 { applyWave(Array(prepared.indices)) } else { applyWave(prepared.indices.filter { prepared[$0].needsShrink }); if isStale() { return (buildOutcomes(cg: nil), missing) }; applyWave(prepared.indices.filter { !prepared[$0].needsShrink }) }
    if isStale() { return (buildOutcomes(cg: nil), missing) }

    let cleanTopWids: Set<Int> = (prepared.count > 1) ? (backdropWindowNumber.map { windowIdsCleanlyAboveBackdropSync(backdropWindowNumber: $0, incomingWindowIds: Set(prepared.compactMap(\.job.windowId).filter { $0 > 0 }), stageQuartzBounds: stageQuartzBounds) } ?? []) : []
    for i in prepared.indices {
      if isStale() { break }
      let p = prepared[i], tAct = CFAbsoluteTimeGetCurrent(), isFocused = (i == prepared.count - 1), clean = prepared.count > 1 && (p.job.windowId.map { $0 > 0 && cleanTopWids.contains($0) } ?? false)
      if isFocused {
        if activateTargetApp {
          let focusedWid = p.axWid ?? p.job.windowId
          let isAlreadyCleanTop = isWindowCleanlyAtTopAboveBackdrop(wid: focusedWid, backdropWindowNumber: backdropWindowNumber, stageQuartzBounds: stageQuartzBounds)
          bringAppToFront(pid: p.pid, bundleId: p.job.bundleId, winEl: p.winEl, fast: true, forceOpen: p.reopened || !isAlreadyCleanTop, isStale: isStale)
        } else {
          raiseWindow(p.winEl, focus: false)
        }
      } else if !clean || p.reopened || !p.alreadySettled {
        // BUG-122: Raise unfocused 2/3-col windows strictly via window-level kAXRaiseAction (never activate()),
        // preventing same-PID sibling/displaced windows from flashing over adjacent columns or triggering didActivate storms.
        _ = AXWindowGateway.performRaise(of: p.winEl, makeMain: false, focus: false)
      }
      if !p.reopened, let pos = p.actualPos, p.actualSize.width > 0 { (prepared[i].finalPos, prepared[i].finalSz) = (pos, p.actualSize) }
      else { let f = AXWindowGateway.readFrame(of: p.winEl); prepared[i].finalPos = f?.origin ?? p.actualPos ?? p.desiredQ; prepared[i].finalSz = f?.size ?? p.actualSize }
      let sz = prepared[i].finalSz; prepared[i].timing = "[\(p.job.entityId) find=\(p.findMs) set=\(p.setMs)\(p.alreadySettled ? "(skip)" : "") sz=\(Int(sz.width))x\(Int(sz.height)) frame=\(p.frameMs) activate=\(ms(tAct)) all=\(ms(p.t0))]"; prepared[i].p2 = true
    }
    let needsCG = prepared.contains { $0.moved && $0.p2 && $0.axWid == nil && AXWindowGateway.windowID(of: $0.winEl) == nil }
    return (buildOutcomes(cg: needsCG ? CGWindowSnapshot.captureOnScreen(layerZeroOnly: true) : nil), missing)
  }

  private nonisolated static func isWindowCleanlyAtTopAboveBackdrop(wid: Int?, backdropWindowNumber: Int?, stageQuartzBounds: CGRect?) -> Bool {
    guard let wid, wid > 0 else { return false }
    let selfPid = ProcessInfo.processInfo.processIdentifier
    let bdWid = backdropWindowNumber ?? 0
    for w in CGWindowSnapshot.captureOnScreen(layerZeroOnly: true, forceRefresh: true) {
      let curWid = Int(w.wid)
      if curWid == wid { return true }
      if bdWid > 0 && curWid == bdWid { return false }
      guard w.alpha > 0.01, w.pid != selfPid, w.bounds.width >= 50, w.bounds.height >= 50 else { continue }
      if StageLayout.isForeignWindowInStage(windowRect: w.bounds, stageBounds: stageQuartzBounds) { return false }
    }
    return false
  }
  private nonisolated static func windowIdsCleanlyAboveBackdropSync(backdropWindowNumber: Int, incomingWindowIds: Set<Int>, stageQuartzBounds: CGRect?) -> Set<Int> {
    guard backdropWindowNumber > 0 else { return [] }; let selfPid = ProcessInfo.processInfo.processIdentifier; var clean: Set<Int> = [], seenBd = false
    for w in CGWindowSnapshot.captureOnScreen(layerZeroOnly: false) {
      let wid = Int(w.wid); if wid == backdropWindowNumber { seenBd = true; break }
      guard w.layer == 0, w.alpha > 0.01, w.pid != selfPid, w.bounds.width >= 50, w.bounds.height >= 50 else { continue }
      if !incomingWindowIds.contains(wid), !StageLayout.isForeignWindowInStage(windowRect: w.bounds, stageBounds: stageQuartzBounds) { continue }
      if incomingWindowIds.contains(wid) { clean.insert(wid) } else { break }
    }
    return seenBd ? clean : []
  }
  private nonisolated static func resolveOnScreenCGWindowId(in list: [CGWindowSnapshot], pid: pid_t, preferredWindowId: Int?, expectedQuartzOrigin: CGPoint) -> Int? {
    let pref = (preferredWindowId ?? 0) > 0 ? preferredWindowId : nil; var bestId: Int?, bestDist = Double.greatestFiniteMagnitude, prefOnScreen = false
    for w in list where w.pid == pid && w.layer == 0 && StageLayout.isManageableWindowSize(width: w.bounds.width, height: w.bounds.height) {
      let wid = Int(w.wid); if let pref, wid == pref { prefOnScreen = true }
      let d = hypot(Double(w.bounds.minX - expectedQuartzOrigin.x), Double(w.bounds.minY - expectedQuartzOrigin.y)); if d < bestDist { bestDist = d; bestId = wid }
    }
    return (prefOnScreen ? pref : nil) ?? bestId ?? pref
  }
  private nonisolated static func openOrActivateApp(pid: pid_t, bundleId: String, waitTimeoutMillis: Int) {
    let running = NSRunningApplication(processIdentifier: pid)
    let resolvedBid = (running?.bundleIdentifier?.isEmpty == false ? running?.bundleIdentifier : nil) ?? ((!bundleId.isEmpty && !bundleId.lowercased().hasPrefix("unknown.")) ? bundleId : nil)
    let multiInstance = resolvedBid.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0).count > 1 } ?? false
    if multiInstance, let running, !running.isTerminated {
      _ = running.activate()
      _ = setFrontmost(pid: pid, timeout: 0.4)
      return
    }
    guard let url = running?.bundleURL ?? (resolvedBid.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) else { running?.activate(); return }
    let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.addsToRecentItems = false
    if waitTimeoutMillis <= 0 { NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, e in if e != nil { running?.activate() } }; return }
    let sem = DispatchSemaphore(value: 0), ok = OSAllocatedUnfairLock(initialState: false)
    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, e in ok.withLock { $0 = (e == nil) }; sem.signal() }
    _ = sem.wait(timeout: .now() + .milliseconds(waitTimeoutMillis)); if !ok.withLock({ $0 }) { running?.activate() }
  }
  private nonisolated static func bringAppToFront(pid: pid_t, bundleId: String, winEl: AXUIElement?, fast: Bool, forceOpen: Bool, isStale: (@Sendable () -> Bool)? = nil) {
    if isStale?() == true { return }
    let runApp = NSRunningApplication(processIdentifier: pid); if !forceOpen, let winEl, runApp?.isActive == true { raiseWindow(winEl, focus: true); return }
    let axApp = setFrontmost(pid: pid, timeout: fast ? 0.5 : 0.6); if let winEl { raiseWindow(winEl, focus: true) }
    if fast {
      _ = runApp?.activate()
      if !forceOpen, runApp?.isActive == true { return }
      var waited: useconds_t = 0
      while waited < StageTiming.activeRaiseSettleMicros && isStale?() != true {
        if !forceOpen, runApp?.isActive == true { return }
        if waited == 6_000, runApp?.isActive != true { openAndRaise(pid: pid, bundleId: bundleId, axApp: axApp, winEl: winEl, timeoutMs: 250); if runApp?.isActive == true { return } }
        usleep(StageTiming.activeRaisePollStepMicros); waited &+= StageTiming.activeRaisePollStepMicros
      }
      if forceOpen && runApp?.isActive != true && isStale?() != true { openAndRaise(pid: pid, bundleId: bundleId, axApp: axApp, winEl: winEl, timeoutMs: StageTiming.openApplicationTimeoutMillis) }
    } else {
      openAndRaise(pid: pid, bundleId: bundleId, axApp: axApp, winEl: winEl, timeoutMs: StageTiming.openApplicationTimeoutMillis)
      pollUntil(maxMicros: min(StageTiming.raiseSettleMicros, 15_000), isStale: isStale) { runApp?.isActive == true }
    }
  }
  func allowExplicitExternalActivation(pid: Int) { if let w = mainMacStageWindow() { w.ignoresMouseEvents = false; w.level = .normal }; guard pid > 0 else { return }; let targetPid = pid_t(pid); restoreQueue.async { _ = Self.setFrontmost(pid: targetPid, timeout: 0.4) }; Self.openOrActivateApp(pid: targetPid, bundleId: "", waitTimeoutMillis: 0) }

  func undockAndRestore(reactivateMacStage: Bool = true, restoreWindows: Bool = true, waitTimeoutSeconds: Double = 0) {
    if let w = mainMacStageWindow() { w.ignoresMouseEvents = false; w.level = .normal }
    requestedReopen = nil
    paused.removeAll()
    cancelAllSettleTasks(); slotReservations.removeAll()
    tiledEntityId = nil; tiledWindowIds = []; parkedWindowScreenRects.removeAll(); _ = bumpGeneration()
    if restoreWindows {
      let refs = borrowedWindowRefs, entries = journalState.requestUndock()
      borrowedWindowRefs.removeAll()
      positionReturnedIds.removeAll()
      let screens = currentVisibleQuartzScreens()
      let toRestore = entries.map { (entry: $0, ref: refs[$0.entityId], ticket: restores.start($0.entityId)) }
      let policy = Self.restorePolicy(waitTimeoutSeconds: waitTimeoutSeconds)
      if !toRestore.isEmpty {
        let batchWait = policy.boundedWait > 0 ? (toRestore.count > 4 ? min(2.0, max(waitTimeoutSeconds.isFinite ? waitTimeoutSeconds : 0.8, 0.8 + Double(toRestore.count - 4) * 0.1)) : policy.boundedWait) : 0
        let doneSem: DispatchSemaphore? = batchWait > 0 ? DispatchSemaphore(value: 0) : nil
        // Urgent shutdown restores run off-band so a stuck earlier item on serial `restoreQueue` cannot stall termination.
        let targetQueue: DispatchQueue = batchWait > 0 ? DispatchQueue.global(qos: .userInteractive) : restoreQueue
        targetQueue.async { [weak self, recovery, restores] in
          defer { doneSem?.signal() }
          let groups = Array(Dictionary(grouping: toRestore, by: { $0.entry.pid }).values), failLock = NSLock(); var unrestored: [String: BorrowJournalEntry] = [:]
          Self.runGroups(groups) { items in
            for (idx, x) in items.enumerated() {
              let cancelled: () -> Bool = { !restores.isCurrent(x.entry.entityId, x.ticket) }
              if cancelled() { continue }
              if !Self.restoreWindow(x.entry, recovery: recovery, ref: x.ref, timeoutSeconds: policy.timeoutSeconds, retryDelayMicros: policy.retryDelayMicros, allowRehide: idx == items.count - 1, availableQuartzScreens: screens, isCancelled: cancelled) {
                failLock.withLock { unrestored[x.entry.entityId] = x.entry }
              }
            }
          }
          let remaining = failLock.withLock { unrestored }
          DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            var failed = 0
            for item in toRestore {
              let entry = item.entry
              guard self.restores.finish(entry.entityId, item.ticket) else { continue }
              if remaining[entry.entityId] == nil {
                _ = self.journalState.acknowledgeRestore(entry, succeeded: true, current: true)
              } else { failed += 1 }
            }
            if remaining.isEmpty { return }
            if failed > 0 { self.onRecoveryProblem?("仍有 " + String(failed) + " 扇窗口未归还，已保留原位，可重试") }
          }
        }
        if let doneSem { _ = doneSem.wait(timeout: .now() + batchWait) }
      }
    } else { journalState.lazyUndock() }
    if reactivateMacStage { NSApp.activate(ignoringOtherApps: true) }
  }
  // Closing a document can race quitting Stage. A closed document has no
  // frame to write. Never use a different document as a restore target.
  private nonisolated static func retireClosedWindow(_ entry: BorrowJournalEntry, ref: AXUIElement,
      key: StageWindowKey, recovery: WindowRecoveryJournal, isCancelled: (() -> Bool)?) -> Bool {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ref, kAXMinimizedAttribute as CFString, &value) == .invalidUIElement,
          key.absentFromAX() else { return false }
    return recovery.acknowledge(entry, restored: true) { isCancelled?() != true }
  }

  @discardableResult private nonisolated static func restoreWindow(_ entry: BorrowJournalEntry, recovery: WindowRecoveryJournal, ref: AXUIElement?, positionOnly: Bool = false, timeoutSeconds: Float = 0.6, retryDelayMicros: useconds_t = 20_000, allowRehide: Bool = true, availableQuartzScreens: [CGRect] = [], releaseArea: CGRect? = nil, isCancelled: (() -> Bool)? = nil) -> Bool {
    if isCancelled?() == true { return false }
    guard let pid = pid_t(exactly: entry.pid), pid > 0 else { return false }
    let runApp = NSRunningApplication(processIdentifier: pid)
    guard canSafelyRestoreEntry(entry, runningApp: runApp) else { return false }
    if AXWindowGateway.isPidCircuitOpen(pid) { return false }
    guard let savedID = entry.windowId, savedID > 0, UInt32(exactly: savedID) != nil else { return false }
    let cached: AXUIElement? = ref.flatMap { el in
      AXWindowGateway.applyTimeout(el, seconds: min(timeoutSeconds, 0.45))
      return AXWindowGateway.size(of: el) != nil ? el : nil
    }
    if cached == nil, let ref, !positionOnly,
       retireClosedWindow(entry, ref: ref, key: StageWindowKey(pid: entry.pid, window: savedID),
                          recovery: recovery, isCancelled: isCancelled) { return true }
    let axWin = cached ?? AXWindowGateway.findWindow(pid: pid, windowTitle: entry.windowTitle, windowId: entry.windowId)
    guard let axWin else { return false }
    var ownerPid: pid_t = 0
    guard AXUIElementGetPid(axWin, &ownerPid) == .success,
          entry.matches(pid: Int(ownerPid), windowId: AXWindowGateway.windowID(of: axWin).map(Int.init),
                        launch: runApp?.launchDate?.timeIntervalSince1970) else { return false }
    if isCancelled?() == true { return false }
    let rawFrame = CGRect(x: entry.x, y: entry.y, width: entry.width, height: entry.height)
    let clamped = releaseArea.map { StageHandoff.fit(rawFrame, in:$0) } ??
      (availableQuartzScreens.isEmpty ? rawFrame : clampRestoreFrame(rawFrame, availableQuartzScreens: availableQuartzScreens))
    let pos = clamped.origin
    if positionOnly { AXWindowGateway.applyTimeout(axWin, seconds: timeoutSeconds); return AXWindowGateway.withEnhancedUIDisabled(pid: pid) { AXWindowGateway.setPosition(of: axWin, to: pos) } == .success }
    var res = AXWindowGateway.applyFrame(of: axWin, pid: pid, position: pos, size: clamped.size, retryDelayMicros: retryDelayMicros, timeoutSeconds: timeoutSeconds, readBackAfterWrite: true)
    if isCancelled?() == true { return false }
    if releaseArea != nil, !res.skippedFullScreen, let size = res.actualSize,
       abs(size.width - clamped.width) > 6 || abs(size.height - clamped.height) > 6 {
      // AppKit can constrain the first write to the source display.
      usleep(75_000)
      guard isCancelled?() != true else { return false }
      res = AXWindowGateway.applyFrame(of: axWin, pid: pid, position: pos, size: clamped.size,
        retryDelayMicros: retryDelayMicros, timeoutSeconds: timeoutSeconds, readBackAfterWrite: true)
    }
    if isCancelled?() == true { return false }
    guard restoreWritesSucceeded(position: res.posErr, size: res.sizeErr, skippedFullScreen: res.skippedFullScreen) else { return false }
    guard let pos = res.actualPos, let size = res.actualSize,
          Self.matchesRestoredFrame(CGRect(origin: pos, size: size), expected: clamped) else { return false }
    if entry.wasMinimized == true {
      AXWindowGateway.setBool(axWin, attribute: kAXMinimizedAttribute as CFString, value: true)
      guard AXWindowGateway.isMinimized(of: axWin) else { return false }
    }
    if entry.wasHidden == true && allowRehide {
      guard let app = runApp, app.isHidden || app.hide() else { return false }
    }
    return recovery.acknowledge(entry, restored: true) { isCancelled?() != true }
  }
  nonisolated static func matchesRestoredFrame(_ actual: CGRect, expected: CGRect) -> Bool {
    StageLayout.isFiniteRect(actual) && StageLayout.isFiniteRect(expected)
      && abs(actual.minX - expected.minX) <= 2 && abs(actual.minY - expected.minY) <= 2
      && abs(actual.width - expected.width) <= 6 && abs(actual.height - expected.height) <= 6
  }
  nonisolated static func restoreWritesSucceeded(position: AXError, size: AXError, skippedFullScreen: Bool) -> Bool {
    !skippedFullScreen && position == .success && size == .success
  }
  private func finishInitialRecoveryGate() {
    initialRecoveryTimeoutWork?.cancel()
    initialRecoveryTimeoutWork = nil
    guard isInitialRecoveryInFlight else { return }
    isInitialRecoveryInFlight = false
    let actions = pendingPostRecoveryActions
    pendingPostRecoveryActions.removeAll()
    for fn in actions { fn() }
  }
  private func scheduleJournalBackupRestoreIfNeeded() {
    let fm = FileManager.default
    let candidates = [recoveringJournalPath, journalPath, legacyJournalPath].filter { fm.fileExists(atPath: $0) }
    guard !candidates.isEmpty else { return }
    guard AXIsProcessTrusted() else {
      hasPendingRecoveryWaitingForAuth = true
      return
    }
    hasPendingRecoveryWaitingForAuth = false
    isInitialRecoveryInFlight = true
    initialRecoveryTimeoutWork?.cancel()
    let timeoutWork = DispatchWorkItem { [weak self] in self?.finishInitialRecoveryGate() }
    initialRecoveryTimeoutWork = timeoutWork
    DispatchQueue.main.asyncAfter(deadline: .now() + StageTiming.journalRecoveryMaxStartupWaitSeconds, execute: timeoutWork)

    let previous = [recoveringJournalPath, legacyJournalPath]
    let screens = currentVisibleQuartzScreens()
    loadingRecoveryFiles = true
    journalIOQueue.async { [weak self, recovery, restoreQueue] in
      let rows: WindowRecoveryJournal.Records
      do { rows = try recovery.importPending(from: previous) }
      catch {
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.loadingRecoveryFiles = false
          self.startupRecoveryBlocked = true
          self.onRecoveryProblem?("原位记录无法读取，已保留文件并暂停自动排布")
          self.finishInitialRecoveryGate()
        }
        return
      }
      restoreQueue.async { [weak self] in
        var failed: [BorrowJournalEntry] = []
        for entry in rows.values {
          guard let pid = pid_t(exactly: entry.pid), pid > 0 else { failed.append(entry); continue }
          let app = NSRunningApplication(processIdentifier: pid)
          let gone = app?.isTerminated == true || (app == nil && kill(pid, 0) == -1 && errno == ESRCH)
          if gone {
            if !recovery.acknowledge(entry, restored: true, current: { true }) { failed.append(entry) }
          } else if !Self.restoreWindow(entry, recovery: recovery, ref: nil, timeoutSeconds: 0.45,
                                        retryDelayMicros: 12_000, availableQuartzScreens: screens) {
            failed.append(entry)
          }
        }
        let retry = failed
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          for entry in retry { self.journalState.retainUnrestored(entry) }
          self.loadingRecoveryFiles = false
          if !retry.isEmpty { self.onRecoveryProblem?("部分窗口尚未归还，已保留原位记录") }
          self.finishInitialRecoveryGate()
        }
      }
    }
  }
}
