@preconcurrency import ApplicationServices
import Cocoa
import CoreGraphics
import os
import SwiftUI

struct BorrowJournalEntry: Codable, Equatable, Sendable {
  let entityId: String; let pid: Int; let bundleId: String?; let windowTitle: String; let x, y, width, height: Double
  let windowId: Int?
  let wasMinimized: Bool?
  let wasHidden: Bool?
  init(
    entityId: String, pid: Int, bundleId: String?, windowTitle: String,
    x: Double, y: Double, width: Double, height: Double,
    windowId: Int? = nil, wasMinimized: Bool? = nil, wasHidden: Bool? = nil
  ) {
    self.entityId = entityId; self.pid = pid; self.bundleId = bundleId; self.windowTitle = windowTitle
    self.x = x; self.y = y; self.width = width; self.height = height; self.windowId = windowId
    self.wasMinimized = wasMinimized; self.wasHidden = wasHidden
  }
}

/// Pure, deterministic Borrow-and-Return journal state machine (BUG-017 / INV-027b).
struct BorrowJournalStateMachine: Equatable, Sendable {
  private(set) var activeJournals: [String: BorrowJournalEntry] = [:]
  private(set) var recentlyRestoredJournals: [String: BorrowJournalEntry] = [:]
  private(set) var journalEpoch: UInt64 = 0, lastRestoreEpoch: UInt64 = 0
  private(set) var isBorrowingActive = false, lastUndockRestoredWindows = true
  private(set) var diskSnapshot: [String: BorrowJournalEntry] = [:]

  mutating func beginBatch() -> UInt64 { isBorrowingActive = true; lastUndockRestoredWindows = false; return journalEpoch }
  @discardableResult
  mutating func recordBorrow(_ entry: BorrowJournalEntry) -> Bool {
    isBorrowingActive = true; lastUndockRestoredWindows = false; recentlyRestoredJournals.removeValue(forKey: entry.entityId)
    guard activeJournals[entry.entityId] == nil else { return false }
    activeJournals[entry.entityId] = entry; journalEpoch &+= 1; return true
  }
  mutating func handleBatchOutcome(entityId: String, createdJournal: BorrowJournalEntry?, batchEpoch: UInt64, isCurrentIncoming: Bool = true) -> BorrowJournalEntry? {
    let restoreAfterStart = batchEpoch < lastRestoreEpoch
    if (restoreAfterStart && (!isBorrowingActive || !isCurrentIncoming)) || (!isBorrowingActive && lastUndockRestoredWindows) {
      return createdJournal ?? activeJournals[entityId] ?? recentlyRestoredJournals[entityId]
    }
    if activeJournals[entityId] == nil, let orig = createdJournal ?? (restoreAfterStart ? recentlyRestoredJournals[entityId] : nil) {
      activeJournals[entityId] = orig; journalEpoch &+= 1
    }
    if isBorrowingActive { recentlyRestoredJournals.removeValue(forKey: entityId) }
    return nil
  }
  mutating func completeDepartingRestore(entityIds: [String]) {
    if entityIds.reduce(false, { activeJournals.removeValue(forKey: $1) != nil || $0 }) { journalEpoch &+= 1 }
  }
  @discardableResult
  mutating func popJournal(entityId: String) -> BorrowJournalEntry? {
    guard let entry = activeJournals.removeValue(forKey: entityId) else { return nil }
    recentlyRestoredJournals[entityId] = entry
    journalEpoch &+= 1
    return entry
  }
  mutating func lazyUndock() { isBorrowingActive = false; lastUndockRestoredWindows = false }
  mutating func restoreUndock() -> (toRestore: [BorrowJournalEntry], epoch: UInt64) {
    isBorrowingActive = false; lastUndockRestoredWindows = true
    let entries = Array(activeJournals.values)
    for (k, v) in activeJournals { recentlyRestoredJournals[k] = v }
    activeJournals.removeAll(); journalEpoch &+= 1; lastRestoreEpoch = journalEpoch
    return (entries, journalEpoch)
  }
  @discardableResult
  mutating func commitDiskSync(expectedEpoch: UInt64) -> Bool {
    guard expectedEpoch == journalEpoch else { return false }
    diskSnapshot = activeJournals; return true
  }
  mutating func crashRecover() -> [BorrowJournalEntry] {
    let entries = Array(diskSnapshot.values)
    activeJournals.removeAll(); recentlyRestoredJournals.removeAll(); diskSnapshot.removeAll()
    isBorrowingActive = false; lastUndockRestoredWindows = true; journalEpoch &+= 1; lastRestoreEpoch = journalEpoch
    return entries
  }
}

@MainActor
final class WindowTilingEngine: ObservableObject {
  @Published var tiledEntityId: String? = nil
  @Published var parkedWindowScreenRects: [String: NSRect] = [:]
  @Published var tiledWindowIds: [Int] = []

  var hasBlockingModalOrSheet = false, isPerimeterModeActive = false, isSpatialPeekActive = false, returnWindowsOnLeave = false
  var isBorrowingActive: Bool { isPerimeterModeActive || isSpatialPeekActive }
  private(set) var lastTileTimingReport = ""
  private(set) var lastSwitchLatencyMs: Int = 0
  private(set) var inFlightTilingCount: Int = 0
  var isTilingInFlight: Bool { inFlightTilingCount > 0 }
  private(set) var capabilityRegistry = CapabilityRegistry()
  private(set) var capabilityStore = CapabilityStore()
  private(set) var currentDisplayScaleMilli: Int = WindowTilingEngine.screenScaleMilli(NSScreen.main ?? NSScreen.screens.first)
  private(set) var knownMinWidthByEntityId: [String: CGFloat] = [:], verifiedMinWidthByBundleId: [String: CGFloat] = [:]
  var activeJournalCount: Int { journalState.activeJournals.count }
  var persistedCapabilityCount: Int { capabilityStore.count }
  var onNativeFullScreenSkipped: ((_ entityId: String, _ name: String) -> Void)?

  nonisolated static let maxCredibleMinWidth: CGFloat = 3200
  static let slowResizeThresholdMs = 800
  private static let legacyMinWidthKey = "macstage.knownMinWidthByEntityId", verifiedMinWidthKey = "macstage.verifiedMinWidthByBundleId.v2"

  private var journalState = BorrowJournalStateMachine(), borrowedWindowRefs: [String: AXUIElement] = [:]
  private var latestIncomingIds: Set<String> = [], slowResizeEntityIds: Set<String> = [], positionReturnedIds: Set<String> = []
  private let journalPath = AppPaths.recoveryJournalPath, legacyJournalPath = "/tmp/macstage-viewport-journal.json"
  private let axTilerQueue = DispatchQueue(label: "macstage.ax.tiler", qos: .userInteractive)
  private let restoreQueue = DispatchQueue(label: "macstage.ax.restore", qos: .userInteractive)
  private let journalIOQueue = DispatchQueue(label: "macstage.journal.io", qos: .utility)
  private let prewarmQueue = DispatchQueue(label: "macstage.ax.prewarm", qos: .utility)
  private weak var capabilityStorage: StorageService?
  private var capabilitySaveWorkItem: DispatchWorkItem?
  private var tilingGeneration = 0
  private nonisolated let generationLock = OSAllocatedUnfairLock(initialState: 0)
  private nonisolated let journalEpochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

  private struct TileJobSpec {
    let entityId, bundleId, windowTitle, appName: String; let pid: Int; let windowId: Int?
    let appKitRect: NSRect; let sourceBoundsQuartz: CGRect?; let hasJournal: Bool
    let cachedWin: AXUIElement?; let capabilities: WindowCapabilities
  }
  private struct TileJobOutcome {
    let job: TileJobSpec; let pid: pid_t; let createdJournal: BorrowJournalEntry?
    let sizeBefore: CGSize?; let finalSize: CGSize; let finalScreenRect: NSRect; let fittedAppKitRect: NSRect
    let resolvedWinId: Int?; let timing: String; let winRef: AXUIElement
    let setMs: Int; let sizeSettable: Bool; let sizeErr: AXError; let completedPhase2: Bool
    let updatedCapabilities: WindowCapabilities; let alreadySettled: Bool
  }

  init() {
    scheduleJournalBackupRestoreIfNeeded()
    UserDefaults.standard.removeObject(forKey: Self.legacyMinWidthKey)
    if let saved = UserDefaults.standard.dictionary(forKey: Self.verifiedMinWidthKey) as? [String: Double] {
      verifiedMinWidthByBundleId = saved.compactMapValues { let w = CGFloat($0); return (w.isFinite && w >= StageLayout.minRibbonColumnWidth && w <= Self.maxCredibleMinWidth) ? w : nil }
    }
  }

  /// BUG-021: Reject restore when process exited or PID recycled to bundle-less/mismatched app.
  nonisolated static func shouldRestoreWindow(expectedBundleId: String?, runningBundleId: String?) -> Bool {
    guard let expected = expectedBundleId, !expected.isEmpty, !expected.lowercased().hasPrefix("unknown.") else { return true }
    guard let running = runningBundleId, !running.isEmpty else { return false }
    return running.caseInsensitiveCompare(expected) == .orderedSame
  }

  /// BUG-071: Urgent quit/undock uses short non-retrying restore policy on dedicated `restoreQueue`.
  nonisolated static func restorePolicy(waitTimeoutSeconds: Double) -> (timeoutSeconds: Float, retryDelayMicros: useconds_t, boundedWait: Double) {
    let bounded = waitTimeoutSeconds.isFinite ? min(max(0, waitTimeoutSeconds), 0.8) : 0
    return bounded > 0 ? (0.35, 0, bounded) : (0.6, 20_000, 0)
  }

  var usesDedicatedRestoreQueue: Bool { true }
  func borrowedWindowAXRefs() -> [AXUIElement] { Array(borrowedWindowRefs.values) }

  nonisolated static func screenScaleMilli(backingScaleFactor: CGFloat) -> Int {
    guard backingScaleFactor.isFinite, backingScaleFactor > 0 else { return 2000 }
    return max(500, min(8000, Int((backingScaleFactor * 1000.0).rounded())))
  }
  static func screenScaleMilli(_ screen: NSScreen?) -> Int {
    screenScaleMilli(backingScaleFactor: screen?.backingScaleFactor ?? 2.0)
  }

  func setCapabilityStorage(_ storage: StorageService) {
    capabilityStorage = storage
  }

  func loadPersistedCapabilities(from data: Data?, currentScaleMilli: Int) {
    currentDisplayScaleMilli = max(500, min(8000, currentScaleMilli))
    guard let data, !data.isEmpty else { return }
    capabilityStore = CapabilityStore.decodeJSON(data, now: Date().timeIntervalSince1970)
  }

  /// Switch active display-scale bucket without destroying persisted intelligence for other scales (`BUG-091`).
  func updateDisplayScaleMilli(_ scaleMilli: Int) {
    let clamped = max(500, min(8000, scaleMilli))
    guard clamped != currentDisplayScaleMilli else { return }
    currentDisplayScaleMilli = clamped
    knownMinWidthByEntityId.removeAll()
    capabilityRegistry.removeAll()
  }

  private func sharedBundleBucketKey(entityId: String, bundleId: String) -> String? {
    guard !entityId.contains("#win-"), !bundleId.isEmpty, !bundleId.lowercased().hasPrefix("unknown.") else { return nil }
    return bundleId
  }

  private func resolvedCapabilities(for entityId: String, bundleId: String) -> WindowCapabilities {
    if let ram = capabilityRegistry.get(entityId) { return ram }
    let now = Date().timeIntervalSince1970
    if let warm = capabilityStore.lookup(key: entityId, scaleMilli: currentDisplayScaleMilli, now: now) {
      capabilityRegistry.set(entityId, warm)
      if warm.effectiveMinWidth > 0 { knownMinWidthByEntityId[entityId] = warm.effectiveMinWidth }
      return warm
    }
    if let bKey = sharedBundleBucketKey(entityId: entityId, bundleId: bundleId),
       let warm = capabilityStore.lookup(key: bKey, scaleMilli: currentDisplayScaleMilli, now: now) {
      capabilityRegistry.set(entityId, warm)
      if warm.effectiveMinWidth > 0 { knownMinWidthByEntityId[entityId] = warm.effectiveMinWidth }
      return warm
    }
    return WindowCapabilities()
  }

  func capabilities(for entityId: String) -> WindowCapabilities { resolvedCapabilities(for: entityId, bundleId: "") }

  func capabilityBadge(for entity: StageEntity) -> String? {
    resolvedCapabilities(for: entity.id, bundleId: entity.bundleId).constraintBadgeText
  }

  func capabilityBadge(for entityId: String) -> String? {
    resolvedCapabilities(for: entityId, bundleId: "").constraintBadgeText
  }

  @discardableResult
  func observeCapability(entityId: String, requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome {
    let outcome = capabilityRegistry.observe(key: entityId, requested: requested, actual: actual, hint: hint)
    let caps = capabilityRegistry.getOrDefault(entityId)
    let eff = caps.effectiveMinWidth
    if eff > 0 { knownMinWidthByEntityId[entityId] = eff }
    if !caps.accessDenied && (caps.converged || caps.observationCount > 0) {
      capabilityStore.upsert(key: entityId, scaleMilli: currentDisplayScaleMilli, capabilities: caps, now: Date().timeIntervalSince1970)
      scheduleCapabilityStoreSave()
    }
    return outcome
  }

  /// Resets transient per-screen RAM cache only — preserves persisted scale-bucketed `CapabilityStore` (`BUG-091`).
  func clearKnownMinWidths() {
    knownMinWidthByEntityId.removeAll()
    capabilityRegistry.removeAll()
  }

  func resetCapabilities(for entityId: String, bundleId: String) {
    capabilityRegistry.remove(entityId)
    knownMinWidthByEntityId.removeValue(forKey: entityId)
    slowResizeEntityIds.remove(entityId)
    capabilityStore.reset(key: entityId)
    if !bundleId.isEmpty {
      capabilityStore.reset(key: bundleId)
      if verifiedMinWidthByBundleId.removeValue(forKey: bundleId) != nil { persistVerifiedMinWidths() }
    }
    scheduleCapabilityStoreSave(immediate: true)
  }

  /// Drops stale AX handle & heals cached login/splash capabilities when an app replaces its primary window (`BUG-101`).
  func invalidateWindowAndReconcileCapabilities(pid: pid_t, entityId: String, bundleId: String, liveSize: CGSize) {
    if pid > 0 { AXWindowGateway.invalidateCache(forPid: pid) }
    borrowedWindowRefs.removeValue(forKey: entityId)
    let cur = resolvedCapabilities(for: entityId, bundleId: bundleId)
    let healed = cur.reconciledWithLiveWindowSize(liveSize)
    if healed != cur {
      resetCapabilities(for: entityId, bundleId: bundleId)
    }
  }

  @discardableResult
  func returnSingleWindow(entityId: String) -> Bool {
    guard let entry = journalState.popJournal(entityId: entityId) else { return false }
    let ref = borrowedWindowRefs.removeValue(forKey: entityId)
    positionReturnedIds.remove(entityId)
    parkedWindowScreenRects.removeValue(forKey: entityId)
    latestIncomingIds.remove(entityId)
    if tiledEntityId == entityId { tiledEntityId = nil }
    let allowRehide = !journalState.activeJournals.values.contains { $0.pid == entry.pid }
    syncJournalToDisk()
    restoreQueue.async { Self.restoreWindow(entry, ref: ref, allowRehide: allowRehide) }
    return true
  }

  func knownMinWidth(for entity: StageEntity) -> CGFloat {
    let capW = resolvedCapabilities(for: entity.id, bundleId: entity.bundleId).effectiveMinWidth
    if capW > 0 { return capW }
    return knownMinWidthByEntityId[entity.id].flatMap { $0 > 0 ? $0 : nil }
      ?? (!entity.bundleId.isEmpty && !entity.id.contains("#win-") ? verifiedMinWidthByBundleId[entity.bundleId].flatMap { $0 > 0 ? $0 : nil } : nil) ?? 0
  }

  private func persistVerifiedMinWidths() {
    let snapshot = verifiedMinWidthByBundleId.mapValues(Double.init), key = Self.verifiedMinWidthKey
    journalIOQueue.async { UserDefaults.standard.set(snapshot, forKey: key) }
  }

  private func scheduleCapabilityStoreSave(immediate: Bool = false) {
    capabilitySaveWorkItem?.cancel()
    capabilitySaveWorkItem = nil
    guard capabilityStorage != nil else { return }
    let snapshot = capabilityStore
    if immediate {
      journalIOQueue.async { [weak self] in
        guard let data = snapshot.encodeJSON() else { return }
        DispatchQueue.main.async { self?.capabilityStorage?.saveCapabilityStore(data) }
      }
      return
    }
    let work = DispatchWorkItem { [weak self] in
      let data = snapshot.encodeJSON()
      DispatchQueue.main.async {
        guard let self else { return }
        self.capabilitySaveWorkItem = nil
        if let data { self.capabilityStorage?.saveCapabilityStore(data) }
      }
    }
    capabilitySaveWorkItem = work
    journalIOQueue.asyncAfter(deadline: .now() + StageTiming.capabilityStoreSaveDebounceSeconds, execute: work)
  }

  func flushPersistedCapabilitiesIfNeeded() {
    guard capabilitySaveWorkItem != nil, let storage = capabilityStorage else { return }
    capabilitySaveWorkItem?.cancel(); capabilitySaveWorkItem = nil
    if let data = capabilityStore.encodeJSON() { storage.saveCapabilityStore(data) }
  }

  @discardableResult
  private func integrateCapabilities(entityId: String, bundleId: String, caps: WindowCapabilities, slotWidth: CGFloat, isRibbon: Bool, persist: Bool) -> Bool {
    let prevEff = capabilityRegistry.get(entityId)?.effectiveMinWidth ?? knownMinWidthByEntityId[entityId] ?? 0
    capabilityRegistry.set(entityId, caps)
    let newEff = caps.effectiveMinWidth
    if newEff > 0 { knownMinWidthByEntityId[entityId] = newEff } else { knownMinWidthByEntityId.removeValue(forKey: entityId) }
    if persist && !caps.accessDenied && (caps.converged || caps.observationCount > 0) {
      let now = Date().timeIntervalSince1970
      capabilityStore.upsert(key: entityId, scaleMilli: currentDisplayScaleMilli, capabilities: caps, now: now)
      if let bKey = sharedBundleBucketKey(entityId: entityId, bundleId: bundleId) {
        capabilityStore.upsert(key: bKey, scaleMilli: currentDisplayScaleMilli, capabilities: caps, now: now)
      }
      scheduleCapabilityStoreSave()
    }
    if persist && !entityId.contains("#win-") && !bundleId.isEmpty && !bundleId.lowercased().hasPrefix("unknown.") {
      if newEff >= StageLayout.minRibbonColumnWidth && newEff <= Self.maxCredibleMinWidth {
        if abs((verifiedMinWidthByBundleId[bundleId] ?? 0) - newEff) > 4 {
          verifiedMinWidthByBundleId[bundleId] = newEff; persistVerifiedMinWidths()
        }
      } else if newEff == 0 && caps.converged && verifiedMinWidthByBundleId[bundleId] != nil {
        verifiedMinWidthByBundleId.removeValue(forKey: bundleId); persistVerifiedMinWidths()
      }
    }
    return isRibbon && newEff > slotWidth + caps.effectiveToleranceW && newEff > prevEff + 4
  }

  /// Background utility pre-warming of off-viewport adjacent ribbon neighbors (`BUG-091`).
  func prewarmNeighbors(_ entities: [StageEntity]) {
    guard AXIsProcessTrusted(), isPerimeterModeActive, !entities.isEmpty else { return }
    let gen = tilingGeneration, genLock = generationLock
    let specs: [(pid: pid_t, windowId: Int?, title: String, hint: CGRect?)] = entities.compactMap { e in
      guard e.pid > 0 else { return nil }
      let hint = e.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
      return (pid_t(e.pid), e.windowId, e.windowTitle, hint)
    }
    guard !specs.isEmpty else { return }
    prewarmQueue.asyncAfter(deadline: .now() + StageTiming.neighborPrewarmDelaySeconds) {
      for s in specs {
        if genLock.withLock({ $0 }) != gen { return }
        AXWindowGateway.prewarmWindow(pid: s.pid, windowId: s.windowId, windowTitle: s.title, boundsHint: s.hint)
      }
    }
  }

  func mainMacStageWindow() -> NSWindow? {
    let ok: (NSWindow) -> Bool = { !($0 is NSPanel) && $0.identifier?.rawValue != "MacStageMainBackdrop" && $0.frame.width > 400 }
    return NSApp.windows.first(where: { $0.isVisible && ok($0) }) ?? NSApp.windows.first(where: ok)
  }
  func currentMainWindowDebugState() -> (level: Int, ignoresMouse: Bool) {
    mainMacStageWindow().map { ($0.level.rawValue, $0.ignoresMouseEvents) } ?? (0, false)
  }
  @discardableResult
  private func bumpGeneration() -> Int { tilingGeneration &+= 1; let g = tilingGeneration; generationLock.withLock { $0 = g }; return g }

  func tileRealWindows(
    slots: [(entity: StageEntity, appKitRect: NSRect)], activeEntityId: String,
    activateTargetApp: Bool = true, backdropWindowNumber: Int? = nil, stageQuartzBounds: CGRect? = nil,
    onComplete: ((_ windowIds: [Int], _ minWidthsChanged: Bool) -> Void)? = nil
  ) {
    guard AXIsProcessTrusted() else { onComplete?([], false); return }
    let mainScreenH = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900.0
    let gen = bumpGeneration(), genLock = generationLock, isStale: @Sendable () -> Bool = { genLock.withLock { $0 } != gen }
    var ordered = slots
    if let idx = ordered.firstIndex(where: { $0.entity.id == activeEntityId }), ordered.count > 1 { ordered.append(ordered.remove(at: idx)) }
    if activateTargetApp, !hasBlockingModalOrSheet, ordered.contains(where: { $0.entity.id == activeEntityId }) { tiledEntityId = activeEntityId }
    let shouldActivate = activateTargetApp && !hasBlockingModalOrSheet

    let jobs: [TileJobSpec] = ordered.compactMap { entity, rect in
      guard rect.width >= StageLayout.minRibbonColumnWidth, rect.height >= 140 else { return nil }
      let pid = entity.pid > 0 ? entity.pid : Int(NSRunningApplication.runningApplications(withBundleIdentifier: entity.bundleId).first?.processIdentifier ?? 0)
      guard pid > 0 else { return nil }
      let hint = entity.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
      let caps = resolvedCapabilities(for: entity.id, bundleId: entity.bundleId)
      return TileJobSpec(entityId: entity.id, bundleId: entity.bundleId, windowTitle: entity.windowTitle, appName: entity.windowBadge ?? entity.name, pid: pid, windowId: entity.windowId, appKitRect: rect, sourceBoundsQuartz: hint, hasJournal: journalState.activeJournals[entity.id] != nil, cachedWin: borrowedWindowRefs[entity.id], capabilities: caps)
    }
    let incomingIds = Set(jobs.map(\.entityId)); latestIncomingIds = incomingIds
    let departing: [(entry: BorrowJournalEntry, ref: AXUIElement?, positionOnly: Bool)] = returnWindowsOnLeave
      ? journalState.activeJournals.filter { !incomingIds.contains($0.key) && !positionReturnedIds.contains($0.key) }.map { ($0.value, borrowedWindowRefs[$0.key], slowResizeEntityIds.contains($0.key)) } : []
    let fastIds = jobs.compactMap(\.windowId).filter { $0 > 0 }
    if !fastIds.isEmpty { tiledWindowIds = fastIds }
    let requestedAt = CFAbsoluteTimeGetCurrent(), batchEpoch = journalState.beginBatch()
    // BUG-099b: Track in-flight programmatic tiling so slow activations (> 0.85s) never trigger recursive external auto-adoption.
    inFlightTilingCount &+= 1
    let decrementInFlight: @MainActor () -> Void = { [weak self] in
      guard let self, self.inFlightTilingCount > 0 else { return }
      self.inFlightTilingCount -= 1
    }

    axTilerQueue.async { [weak self] in
      if isStale() {
        DispatchQueue.main.async { decrementInFlight() }
        return
      }
      let qWait = Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000)
      let fsSkipped = OSAllocatedUnfairLock<[(String, String)]>(initialState: [])
      let batch = Self.performAXTilingBatch(jobs: jobs, mainScreenH: mainScreenH, activateTargetApp: shouldActivate, backdropWindowNumber: backdropWindowNumber, stageQuartzBounds: stageQuartzBounds, isStale: isStale) { eid, name in
        fsSkipped.withLock { $0.append((eid, name)) }
      }
      let skippedFullScreens = fsSkipped.withLock { $0 }
      DispatchQueue.main.async {
        decrementInFlight()
        guard let self else { return }
        let prevEpoch = self.journalState.journalEpoch; var minWChanged = false
        for out in batch.outcomes {
          let eid = out.job.entityId
          if let restoreEntry = self.journalState.handleBatchOutcome(entityId: eid, createdJournal: out.createdJournal, batchEpoch: batchEpoch, isCurrentIncoming: self.latestIncomingIds.contains(eid)) {
            let ref = out.winRef; self.restoreQueue.async { Self.restoreWindow(restoreEntry, ref: ref) }; continue
          }
          self.borrowedWindowRefs[eid] = out.winRef
          guard self.isBorrowingActive else { continue }
          self.positionReturnedIds.remove(eid)
          if out.setMs > Self.slowResizeThresholdMs { self.slowResizeEntityIds.insert(eid) }
          if out.completedPhase2 {
            if self.integrateCapabilities(entityId: eid, bundleId: out.job.bundleId, caps: out.updatedCapabilities, slotWidth: out.job.appKitRect.width, isRibbon: jobs.count > 1, persist: true) {
              minWChanged = true
            }
          }
        }
        if self.journalState.journalEpoch != prevEpoch { self.syncJournalToDisk() }

        let dispatchDeparting = {
          guard self.isBorrowingActive, !departing.isEmpty else { return }
          let toRestore = departing.filter { !(self.tilingGeneration != gen && self.latestIncomingIds.contains($0.entry.entityId)) }
          guard !toRestore.isEmpty else { return }
          self.restoreQueue.async {
            for item in toRestore { Self.restoreWindow(item.entry, ref: item.ref, positionOnly: item.positionOnly, allowRehide: false) }
            DispatchQueue.main.async {
              var removed: [String] = []
              for item in toRestore {
                let eid = item.entry.entityId
                if self.tilingGeneration != gen && self.latestIncomingIds.contains(eid) { continue }
                if item.positionOnly { self.positionReturnedIds.insert(eid); continue }
                removed.append(eid); self.borrowedWindowRefs.removeValue(forKey: eid)
              }
              if !removed.isEmpty { self.journalState.completeDepartingRestore(entityIds: removed); self.syncJournalToDisk() }
            }
          }
        }

        let completed = batch.outcomes.filter(\.completedPhase2)
        guard self.tilingGeneration == gen, self.isBorrowingActive else { dispatchDeparting(); return }
        if let firstFS = skippedFullScreens.first { self.onNativeFullScreenSkipped?(firstFS.0, firstFS.1) }
        var finalIds: [Int] = []
        for out in completed { self.parkedWindowScreenRects[out.job.entityId] = out.finalScreenRect; if let wid = out.resolvedWinId, wid > 0 { finalIds.append(wid) } }
        if !finalIds.isEmpty { self.tiledWindowIds = finalIds }
        let totalMs = max(0, Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000))
        self.lastSwitchLatencyMs = totalMs
        self.lastTileTimingReport = "total=\(totalMs) queue=\(qWait) jobs=\(jobs.count) " + (completed.map(\.timing) + batch.missing).joined(separator: " ")
        onComplete?(finalIds.isEmpty ? fastIds : finalIds, minWChanged)
        dispatchDeparting()
        // BUG-086: Only schedule delayed settle polls for windows NOT already warm-converged & settled!
        let unsettled = completed.filter { !$0.alreadySettled && (!$0.updatedCapabilities.converged || !$0.updatedCapabilities.isSettledFor(current: $0.finalScreenRect, target: $0.fittedAppKitRect)) }
        if !unsettled.isEmpty {
          self.settleFramesLater(gen: gen, outcomes: unsettled, mainScreenH: mainScreenH, isRibbon: jobs.count > 1, onComplete: onComplete)
        }
      }
    }
  }

  private func settleFramesLater(gen: Int, outcomes: [TileJobOutcome], mainScreenH: CGFloat, isRibbon: Bool, onComplete: ((_ windowIds: [Int], _ minWidthsChanged: Bool) -> Void)?) {
    guard !outcomes.isEmpty else { return }
    // BUG-101: Unfamiliar/first-launch apps (e.g. Electron/QQ) may self-recenter 1.5-2.5s after initial window creation.
    let hasUnfamiliar = outcomes.contains { !$0.updatedCapabilities.converged || $0.job.capabilities.observationCount == 0 }
    let schedule: [(TimeInterval, Bool)] = hasUnfamiliar ? [(0.28, false), (1.10, false), (2.60, true)] : [(0.28, false), (1.10, true)]
    for (delay, isFinal) in schedule {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.tilingGeneration == gen, self.isBorrowingActive else { return }
        let capsSnap = Dictionary(outcomes.map { ($0.job.entityId, self.capabilityRegistry.getOrDefault($0.job.entityId)) }, uniquingKeysWith: { a, _ in a }), genLock = self.generationLock
        self.axTilerQueue.async { [weak self] in
          guard let self, genLock.withLock({ $0 }) == gen else { return }
          var learned: [(String, String, WindowCapabilities, CGFloat)] = [], updated: [(String, NSRect)] = []
          for out in outcomes {
            if genLock.withLock({ $0 }) != gen { return }
            guard let curPos = AXWindowGateway.position(of: out.winRef), let curSize = AXWindowGateway.size(of: out.winRef) else { continue }
            var caps = capsSnap[out.job.entityId] ?? out.updatedCapabilities
            let rect = out.job.appKitRect, fitted = fitWindowInSlot(slot: rect, capabilities: caps), fittedQ = Self.appKitToQuartzOrigin(fitted, mainScreenH: mainScreenH)
            let curAppKit = CGRect(x: curPos.x, y: mainScreenH - curPos.y - curSize.height, width: curSize.width, height: curSize.height)
            if caps.isSettledFor(current: curAppKit, target: fitted) { updated.append((out.job.entityId, curAppKit)); continue }
            var finalPos = curPos, finalSz = curSize
            if caps.converged {
              if hypot(curPos.x - fittedQ.x, curPos.y - fittedQ.y) > caps.settleTolerance, AXWindowGateway.isPositionSettable(of: out.winRef) {
                AXWindowGateway.withEnhancedUIDisabled(pid: out.pid) { AXWindowGateway.setPosition(of: out.winRef, to: fittedQ) }; finalPos = AXWindowGateway.position(of: out.winRef) ?? fittedQ
              }
            } else {
              let a = AXWindowGateway.applyFrame(of: out.winRef, pid: out.pid, position: fittedQ, size: fitted.size, knownPos: curPos, knownSize: curSize, retryDelayMicros: isFinal ? 25_000 : 20_000, timeoutSeconds: 0.6, toleranceW: caps.effectiveToleranceW, toleranceH: caps.effectiveToleranceH)
              finalPos = a.actualPos ?? finalPos; finalSz = a.actualSize ?? finalSz
              let actAppKit = CGRect(x: finalPos.x, y: mainScreenH - finalPos.y - finalSz.height, width: finalSz.width, height: finalSz.height)
              if caps.observeActualFrame(requested: fitted, actual: actAppKit, hint: Self.resizableHint(from: a)) != .settled, a.positionSettable {
                let reQ = Self.appKitToQuartzOrigin(fitWindowInSlot(slot: rect, capabilities: caps), mainScreenH: mainScreenH)
                if hypot(finalPos.x - reQ.x, finalPos.y - reQ.y) > 4 { AXWindowGateway.withEnhancedUIDisabled(pid: out.pid) { AXWindowGateway.setPosition(of: out.winRef, to: reQ) }; finalPos = AXWindowGateway.position(of: out.winRef) ?? reQ }
              }
              learned.append((out.job.entityId, out.job.bundleId, caps, rect.width))
            }
            updated.append((out.job.entityId, NSRect(x: finalPos.x, y: mainScreenH - finalPos.y - finalSz.height, width: finalSz.width, height: finalSz.height)))
          }
          DispatchQueue.main.async {
            guard self.tilingGeneration == gen, self.isBorrowingActive else { return }
            for (id, r) in updated { self.parkedWindowScreenRects[id] = r }
            var changed = false
            for (id, bid, caps, slotW) in learned where self.integrateCapabilities(entityId: id, bundleId: bid, caps: caps, slotWidth: slotW, isRibbon: isRibbon, persist: isFinal) { changed = true }
            if changed && isRibbon && self.isPerimeterModeActive { onComplete?(self.tiledWindowIds, true) }
          }
        }
      }
    }
  }

  private nonisolated static func appKitToQuartzOrigin(_ rect: CGRect, mainScreenH: CGFloat) -> CGPoint {
    CGPoint(x: rect.minX, y: mainScreenH - rect.maxY)
  }

  private nonisolated static func resizableHint(from a: AXWindowGateway.FrameApplyResult) -> ResizableHint {
    let denied = (a.posErr == .apiDisabled || a.sizeErr == .apiDisabled) || (!a.positionSettable && !a.sizeSettable && a.posErr == .cannotComplete)
    return ResizableHint(resizableW: a.sizeSettable, resizableH: a.sizeSettable, accessDenied: denied)
  }

  private nonisolated static func performAXTilingBatch(
    jobs: [TileJobSpec], mainScreenH: CGFloat, activateTargetApp: Bool,
    backdropWindowNumber: Int?, stageQuartzBounds: CGRect?, isStale: @escaping @Sendable () -> Bool,
    onFullScreenSkipped: (@Sendable (String, String) -> Void)? = nil
  ) -> (outcomes: [TileJobOutcome], missing: [String]) {
    struct Prepared {
      let origIndex: Int; let job: TileJobSpec; let t0: CFAbsoluteTime; let pid: pid_t; let winEl: AXUIElement
      let reopened: Bool; let findMs: Int; let newJournal: BorrowJournalEntry?; let initPos: CGPoint?; let initSize: CGSize?
      let needsShrink: Bool; let alreadySettled: Bool
      var moved = false, p2 = false, setMs = 0, frameMs = 0, actMs = 0, allMs = 0
      var sizeBefore: CGSize?, actualPos: CGPoint?, actualSize: CGSize = .zero, desiredQ: CGPoint = .zero
      var finalPos: CGPoint = .zero, finalSz: CGSize = .zero, sizeSettable = true, sizeErr: AXError = .success
      var caps: WindowCapabilities; var fittedRect: NSRect
    }
    var missing: [String] = []
    func ms(_ t: CFAbsoluteTime) -> Int { Int((CFAbsoluteTimeGetCurrent() - t) * 1000) }
    if isStale() || jobs.isEmpty { return ([], missing) }

    // Phase 1 (`BUG-086` / `BUG-087` / `INV-048`): Concurrent per-PID window resolve + state inspect, same-PID strictly serialized!
    let phase1Groups = TilingWavePlanner.groupByPid(Array(jobs.indices)) { pid_t(jobs[$0].pid) }
    let p1Lock = NSLock()
    var collectedPrepared: [Prepared] = [], collectedMissing: [(Int, String)] = []
    let runPhase1Group: ([Int]) -> Void = { groupIndices in
      var localPrepared: [Prepared] = [], localMissing: [(Int, String)] = [], claimed: [AXUIElement] = []
      for idx in groupIndices {
        if isStale() { return }
        let job = jobs[idx], t0 = CFAbsoluteTimeGetCurrent(), pid = pid_t(job.pid)
        var reopened = false
        // Unhide hidden (`⌘H`) app cleanly BEFORE capturing its normal frame (`BUG-087`).
        let runApp = NSRunningApplication(processIdentifier: pid)
        let wasHidden = (runApp?.isHidden == true)
        if wasHidden {
          _ = runApp?.unhide()
          var waited: useconds_t = 0
          while waited < StageTiming.unhideSettleMaxMicros, NSRunningApplication(processIdentifier: pid)?.isHidden == true {
            usleep(StageTiming.activeRaisePollStepMicros)
            waited &+= StageTiming.activeRaisePollStepMicros
          }
        }
        let validCached: AXUIElement? = job.cachedWin.flatMap { el in
          guard !claimed.contains(where: { CFEqual($0, el) }), AXWindowGateway.size(of: el) != nil else { return nil }
          if let wid = job.windowId, wid > 0, let actualWid = AXWindowGateway.windowID(of: el), actualWid != CGWindowID(wid) { return nil }
          return el
        }
        var found = validCached ?? AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle, boundsHint: job.sourceBoundsQuartz, windowId: job.windowId, excluding: claimed)
        if found == nil, activateTargetApp {
          reopened = true; bringAppToFrontSync(pid: pid, bundleId: job.bundleId, winEl: nil)
          usleep(StageTiming.windowReappearAfterActivateMicros)
          found = AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle, boundsHint: job.sourceBoundsQuartz, windowId: job.windowId, excluding: claimed)
        }
        guard let winEl = found else { localMissing.append((idx, "[\(job.entityId) 无窗口 \(AXWindowGateway.windowsDiagnostic(pid: pid))]")); continue }
        claimed.append(winEl)
        // Native macOS Fullscreen guard (`BUG-087`): NEVER move, journal, or poison capabilities for native fullscreen Spaces!
        if AXWindowGateway.isNativeFullScreen(of: winEl) {
          onFullScreenSkipped?(job.entityId, job.appName)
          continue
        }
        // Unminimize BEFORE reading normal frame so journal captures true normal bounds (`BUG-087`).
        let wasMinimized = AXWindowGateway.isMinimized(of: winEl)
        let preFrame = AXWindowGateway.readFrame(of: winEl)
        if wasMinimized {
          AXWindowGateway.setBool(winEl, attribute: kAXMinimizedAttribute as CFString, value: false)
          var waited: useconds_t = 0
          while waited < StageTiming.unminimizeSettleMaxMicros {
            let stillMin = AXWindowGateway.isMinimized(of: winEl)
            let cur = AXWindowGateway.readFrame(of: winEl)
            if !stillMin, let cur, StageLayout.isManageableWindowSize(width: cur.width, height: cur.height) { break }
            usleep(StageTiming.activeRaisePollStepMicros)
            waited &+= StageTiming.activeRaisePollStepMicros
          }
        }
        let f = AXWindowGateway.readFrame(of: winEl) ?? preFrame
        let axWid = AXWindowGateway.windowID(of: winEl).map(Int.init)
        let journal = (!job.hasJournal && (f?.width ?? 0) >= StageLayout.minManageableWindowWidth && (f?.height ?? 0) >= StageLayout.minManageableWindowHeight)
          ? f.map {
            BorrowJournalEntry(
              entityId: job.entityId, pid: job.pid, bundleId: job.bundleId, windowTitle: job.windowTitle,
              x: Double($0.origin.x), y: Double($0.origin.y), width: Double($0.width), height: Double($0.height),
              windowId: job.windowId ?? axWid,
              wasMinimized: wasMinimized ? true : nil,
              wasHidden: wasHidden ? true : nil
            )
          } : nil
        let liveCaps = f.map { job.capabilities.reconciledWithLiveWindowSize($0.size) } ?? job.capabilities
        let initFitted = fitWindowInSlot(slot: job.appKitRect, capabilities: liveCaps)
        let initAppKit = f.map { CGRect(x: $0.minX, y: mainScreenH - $0.maxY, width: $0.width, height: $0.height) }
        // BUG-099a: Enforce tight <= 1.5pt position tolerance on fast-skip so 3pt gutter shifts (e.g. 720 -> 723) are never skipped.
        let tightPosHit = initAppKit.map { hypot($0.minX - initFitted.minX, $0.minY - initFitted.minY) <= 1.5 } ?? false
        let alreadySettled = !wasMinimized && !wasHidden && !reopened && liveCaps.converged
          && tightPosHit
          && (initAppKit.map { liveCaps.isSettledFor(current: $0, target: initFitted) } ?? false)
        localPrepared.append(Prepared(
          origIndex: idx, job: job, t0: t0, pid: pid, winEl: winEl, reopened: reopened, findMs: ms(t0),
          newJournal: journal, initPos: f?.origin, initSize: f?.size,
          needsShrink: (f?.width ?? initFitted.width) > initFitted.width + 4,
          alreadySettled: alreadySettled, caps: liveCaps, fittedRect: initFitted
        ))
      }
      p1Lock.lock(); collectedPrepared.append(contentsOf: localPrepared); collectedMissing.append(contentsOf: localMissing); p1Lock.unlock()
    }
    if phase1Groups.count > 1 {
      DispatchQueue.concurrentPerform(iterations: phase1Groups.count) { runPhase1Group(phase1Groups[$0]) }
    } else if let only = phase1Groups.first {
      runPhase1Group(only)
    }
    if isStale() { return ([], missing) }
    var prepared = collectedPrepared.sorted { $0.origIndex < $1.origIndex }
    missing = collectedMissing.sorted { $0.0 < $1.0 }.map(\.1)

    func buildOutcomes(cg: [[String: Any]]?) -> [TileJobOutcome] {
      prepared.compactMap { p in
        guard p.moved else { return nil }
        let axWid = AXWindowGateway.windowID(of: p.winEl).map(Int.init)
        let wid = axWid ?? ((p.p2 && cg != nil) ? resolveOnScreenCGWindowId(in: cg!, pid: p.pid, preferredWindowId: p.reopened ? nil : p.job.windowId, expectedQuartzOrigin: p.finalPos) : nil)
        let sz = p.p2 ? p.finalSz : (p.actualSize.width > 0 ? p.actualSize : p.fittedRect.size)
        let sr = p.p2 ? NSRect(x: p.finalPos.x, y: mainScreenH - p.finalPos.y - sz.height, width: sz.width, height: sz.height) : p.fittedRect
        let t = p.p2 ? "[\(p.job.entityId) find=\(p.findMs) set=\(p.setMs)\(p.alreadySettled ? "(skip)" : "") sz=\(Int(sz.width))x\(Int(sz.height)) frame=\(p.frameMs) activate=\(p.actMs) all=\(p.allMs)]" : ""
        return TileJobOutcome(job: p.job, pid: p.pid, createdJournal: p.newJournal, sizeBefore: p.sizeBefore, finalSize: sz, finalScreenRect: sr, fittedAppKitRect: p.fittedRect, resolvedWinId: wid, timing: t, winRef: p.winEl, setMs: p.setMs, sizeSettable: p.sizeSettable, sizeErr: p.sizeErr, completedPhase2: p.p2, updatedCapabilities: p.caps, alreadySettled: p.alreadySettled)
      }
    }

    // Phase 2 (`BUG-086` / `INV-048`): Concurrent per-PID waves with 0ms/0-IPC fast skip for already-settled windows!
    let applyWave: ([Int]) -> Void = { waveIndices in
      guard !waveIndices.isEmpty else { return }
      let groups = TilingWavePlanner.groupByPid(waveIndices) { prepared[$0].pid }
      let lock = NSLock()
      var patches: [(Int, Int, Int, AXWindowGateway.FrameApplyResult, CGPoint, CGPoint?, CGSize, WindowCapabilities, NSRect)] = []
      let runGroup: ([Int]) -> Void = { indices in
        var local: [(Int, Int, Int, AXWindowGateway.FrameApplyResult, CGPoint, CGPoint?, CGSize, WindowCapabilities, NSRect)] = []
        for i in indices {
          if isStale() { return }
          let p = prepared[i], rect = p.job.appKitRect, tSet = CFAbsoluteTimeGetCurrent()
          var caps = p.caps, fitted = fitWindowInSlot(slot: rect, capabilities: caps), targetQ = appKitToQuartzOrigin(fitted, mainScreenH: mainScreenH)
          if p.alreadySettled, let curPos = p.initPos, let curSz = p.initSize {
            let skipped = AXWindowGateway.FrameApplyResult(sizeBefore: curSz, actualPos: curPos, actualSize: curSz, sizeSettable: caps.resizableW || caps.resizableH, positionSettable: true, posErr: .success, sizeErr: .success)
            local.append((i, 0, ms(p.t0), skipped, targetQ, curPos, curSz, caps, fitted))
            continue
          }
          let a = AXWindowGateway.applyFrame(of: p.winEl, pid: p.pid, position: targetQ, size: fitted.size, knownPos: p.initPos, knownSize: p.initSize, timeoutSeconds: 0.6, toleranceW: caps.effectiveToleranceW, toleranceH: caps.effectiveToleranceH)
          var actPos = a.actualPos ?? targetQ, actSz = a.actualSize ?? fitted.size
          let hint = resizableHint(from: a), actualAppKit = CGRect(x: actPos.x, y: mainScreenH - actPos.y - actSz.height, width: actSz.width, height: actSz.height)
          if !a.skippedFullScreen && caps.observeActualFrame(requested: fitted, actual: actualAppKit, hint: hint) != .settled {
            let reFitted = fitWindowInSlot(slot: rect, capabilities: caps), reQ = appKitToQuartzOrigin(reFitted, mainScreenH: mainScreenH)
            let needPos = a.positionSettable && hypot(actPos.x - reQ.x, actPos.y - reQ.y) > 4
            let needSz = a.sizeSettable && (abs(actSz.width - reFitted.width) > caps.effectiveToleranceW || abs(actSz.height - reFitted.height) > caps.effectiveToleranceH)
            if needPos || needSz {
              if needSz {
                let a2 = AXWindowGateway.applyFrame(of: p.winEl, pid: p.pid, position: reQ, size: reFitted.size, knownPos: actPos, knownSize: actSz, retryDelayMicros: 0, timeoutSeconds: 0.5, toleranceW: caps.effectiveToleranceW, toleranceH: caps.effectiveToleranceH)
                actPos = a2.actualPos ?? reQ; actSz = a2.actualSize ?? actSz
              } else { AXWindowGateway.withEnhancedUIDisabled(pid: p.pid) { AXWindowGateway.setPosition(of: p.winEl, to: reQ) }; actPos = AXWindowGateway.position(of: p.winEl) ?? reQ }
              _ = caps.observeActualFrame(requested: reFitted, actual: CGRect(x: actPos.x, y: mainScreenH - actPos.y - actSz.height, width: actSz.width, height: actSz.height), hint: hint)
            }
            fitted = reFitted; targetQ = reQ
          }
          local.append((i, ms(tSet), ms(p.t0), a, targetQ, actPos, actSz, caps, fitted))
        }
        lock.lock(); patches.append(contentsOf: local); lock.unlock()
      }
      if groups.count > 1 { DispatchQueue.concurrentPerform(iterations: groups.count) { runGroup(groups[$0]) } } else if let only = groups.first { runGroup(only) }
      for (i, sMs, fMs, a, dQ, aPos, aSz, caps, fitted) in patches {
        prepared[i].moved = true; prepared[i].setMs = sMs; prepared[i].frameMs = fMs; prepared[i].sizeBefore = a.sizeBefore
        prepared[i].actualPos = aPos; prepared[i].actualSize = aSz; prepared[i].desiredQ = dQ
        prepared[i].sizeSettable = a.sizeSettable; prepared[i].sizeErr = a.sizeErr; prepared[i].caps = caps; prepared[i].fittedRect = fitted
      }
    }

    if isStale() { return ([], missing) }
    if prepared.count <= 1 { applyWave(Array(prepared.indices)) } else {
      applyWave(prepared.indices.filter { prepared[$0].needsShrink })
      if isStale() { return (buildOutcomes(cg: nil), missing) }
      applyWave(prepared.indices.filter { !prepared[$0].needsShrink })
    }
    if isStale() { return (buildOutcomes(cg: nil), missing) }

    // Phase 3 (`BUG-086`): Lightweight raise eliminating serial `openApplication(600ms)+35ms` storm & redundant read-backs!
    let cleanTopWids: Set<Int> = (prepared.count > 1) ? (backdropWindowNumber.map {
      windowIdsCleanlyAboveBackdropSync(backdropWindowNumber: $0, incomingWindowIds: Set(prepared.compactMap(\.job.windowId).filter { $0 > 0 }), stageQuartzBounds: stageQuartzBounds)
    } ?? []) : []
    for i in prepared.indices {
      if isStale() { break }
      let p = prepared[i], tAct = CFAbsoluteTimeGetCurrent()
      let isFocused = (i == prepared.count - 1)
      let clean = prepared.count > 1 && (p.job.windowId.map { $0 > 0 && cleanTopWids.contains($0) } ?? false)
      if !clean || isFocused || p.reopened || !p.alreadySettled {
        AXWindowGateway.setBool(p.winEl, attribute: kAXMainAttribute as CFString, value: true)
        _ = AXUIElementPerformAction(p.winEl, kAXRaiseAction as CFString)
      }
      if activateTargetApp {
        if isFocused {
          bringFocusedAppToFrontFast(pid: p.pid, bundleId: p.job.bundleId, winEl: p.winEl, forceOpenFallback: p.reopened)
        } else if p.reopened {
          bringAppToFrontSync(pid: p.pid, bundleId: p.job.bundleId, winEl: p.winEl, forceActivate: true)
        } else if !clean {
          let axApp = AXUIElementCreateApplication(p.pid); AXWindowGateway.applyTimeout(axApp, seconds: 0.4)
          AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
          _ = NSRunningApplication(processIdentifier: p.pid)?.activate()
          _ = AXUIElementPerformAction(p.winEl, kAXRaiseAction as CFString)
        }
      }
      if !p.reopened, let pos = p.actualPos, p.actualSize.width > 0 {
        prepared[i].finalPos = pos
        prepared[i].finalSz = p.actualSize
      } else {
        prepared[i].finalPos = AXWindowGateway.position(of: p.winEl) ?? p.actualPos ?? p.desiredQ
        prepared[i].finalSz = AXWindowGateway.size(of: p.winEl) ?? p.actualSize
      }
      prepared[i].actMs = ms(tAct); prepared[i].allMs = ms(p.t0); prepared[i].p2 = true
    }
    let cg = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return (buildOutcomes(cg: cg), missing)
  }

  private nonisolated static func windowIdsCleanlyAboveBackdropSync(backdropWindowNumber: Int, incomingWindowIds: Set<Int>, stageQuartzBounds: CGRect?) -> Set<Int> {
    guard backdropWindowNumber > 0, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    let selfPid = Int(ProcessInfo.processInfo.processIdentifier); var clean: Set<Int> = [], seenBd = false
    for info in list {
      guard let wid = info[kCGWindowNumber as String] as? Int else { continue }
      if wid == backdropWindowNumber { seenBd = true; break }
      guard (info[kCGWindowLayer as String] as? Int) == 0, ((info[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01, (info[kCGWindowOwnerPID as String] as? Int) != selfPid else { continue }
      if let b = info[kCGWindowBounds as String] as? [String: Any] {
        let q = CGRect(x: (b["X"] as? Double) ?? 0, y: (b["Y"] as? Double) ?? 0, width: (b["Width"] as? Double) ?? 0, height: (b["Height"] as? Double) ?? 0)
        if q.width < 50 || q.height < 50 { continue }
        if !incomingWindowIds.contains(wid), !StageLayout.isForeignWindowInStage(windowRect: q, stageBounds: stageQuartzBounds) { continue }
      }
      if incomingWindowIds.contains(wid) { clean.insert(wid) } else { break }
    }
    return seenBd ? clean : []
  }

  private nonisolated static func resolveOnScreenCGWindowId(in list: [[String: Any]], pid: pid_t, preferredWindowId: Int?, expectedQuartzOrigin: CGPoint) -> Int? {
    let pref = (preferredWindowId ?? 0) > 0 ? preferredWindowId : nil
    var bestId: Int?, bestDist = Double.greatestFiniteMagnitude, prefOnScreen = false
    for info in list {
      guard (info[kCGWindowOwnerPID as String] as? Int) == Int(pid), (info[kCGWindowLayer as String] as? Int) == 0,
            let wid = info[kCGWindowNumber as String] as? Int, let b = info[kCGWindowBounds as String] as? [String: Any],
            let bx = b["X"] as? Double, let by = b["Y"] as? Double, let bw = b["Width"] as? Double, let bh = b["Height"] as? Double,
            bw >= Double(StageLayout.minManageableWindowWidth), bh >= Double(StageLayout.minManageableWindowHeight) else { continue }
      if let pref, wid == pref { prefOnScreen = true }
      let d = hypot(bx - Double(expectedQuartzOrigin.x), by - Double(expectedQuartzOrigin.y))
      if d < bestDist { bestDist = d; bestId = wid }
    }
    return (prefOnScreen ? pref : nil) ?? bestId ?? pref
  }

  private nonisolated static func openOrActivateApp(pid: pid_t, bundleId: String, waitTimeoutMillis: Int) {
    let running = NSRunningApplication(processIdentifier: pid)
    guard let url = running?.bundleURL ?? ((!bundleId.isEmpty && !bundleId.lowercased().hasPrefix("unknown.")) ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) : nil) else { running?.activate(); return }
    let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.addsToRecentItems = false
    if waitTimeoutMillis <= 0 { NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, e in if e != nil { running?.activate() } }; return }
    let sem = DispatchSemaphore(value: 0), ok = OSAllocatedUnfairLock(initialState: false)
    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, e in ok.withLock { $0 = (e == nil) }; sem.signal() }
    _ = sem.wait(timeout: .now() + .milliseconds(waitTimeoutMillis))
    if !ok.withLock({ $0 }) { running?.activate() }
  }

  private nonisolated static func bringFocusedAppToFrontFast(pid: pid_t, bundleId: String, winEl: AXUIElement, forceOpenFallback: Bool) {
    let axApp = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(axApp, seconds: 0.5)
    let raiseWin = {
      AXWindowGateway.setBool(winEl, attribute: kAXMainAttribute as CFString, value: true)
      AXWindowGateway.setBool(winEl, attribute: kAXFocusedAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
    }
    if !forceOpenFallback, NSRunningApplication(processIdentifier: pid)?.isActive == true { raiseWin(); return }
    AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
    _ = NSRunningApplication(processIdentifier: pid)?.activate()
    raiseWin()
    var waited: useconds_t = 0
    while waited < StageTiming.activeRaiseSettleMicros {
      if !forceOpenFallback, NSRunningApplication(processIdentifier: pid)?.isActive == true { return }
      if waited == 6_000, NSRunningApplication(processIdentifier: pid)?.isActive != true {
        openOrActivateApp(pid: pid, bundleId: bundleId, waitTimeoutMillis: 250)
        AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
        _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
        if NSRunningApplication(processIdentifier: pid)?.isActive == true { return }
      }
      usleep(StageTiming.activeRaisePollStepMicros)
      waited &+= StageTiming.activeRaisePollStepMicros
    }
    if forceOpenFallback && NSRunningApplication(processIdentifier: pid)?.isActive != true {
      openOrActivateApp(pid: pid, bundleId: bundleId, waitTimeoutMillis: StageTiming.openApplicationTimeoutMillis)
      AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
    }
  }

  private nonisolated static func bringAppToFrontSync(pid: pid_t, bundleId: String, winEl: AXUIElement?, forceActivate: Bool = false) {
    let axApp = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(axApp, seconds: 0.6)
    let raiseWin = {
      guard let winEl else { return }
      AXWindowGateway.setBool(winEl, attribute: kAXMainAttribute as CFString, value: true)
      AXWindowGateway.setBool(winEl, attribute: kAXFocusedAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
    }
    if !forceActivate, winEl != nil, NSRunningApplication(processIdentifier: pid)?.isActive == true { raiseWin(); return }
    AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true); raiseWin()
    openOrActivateApp(pid: pid, bundleId: bundleId, waitTimeoutMillis: StageTiming.openApplicationTimeoutMillis)
    AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
    if let winEl { _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString) }
    usleep(StageTiming.raiseSettleMicros)
  }

  /// BUG-067-AX: Keep AXFrontmost IPC off `@MainActor`.
  func allowExplicitExternalActivation(pid: Int) {
    if let w = mainMacStageWindow() { w.ignoresMouseEvents = false; w.level = .normal }
    guard pid > 0 else { return }
    let targetPid = pid_t(pid)
    restoreQueue.async {
      let axApp = AXUIElementCreateApplication(targetPid); AXWindowGateway.applyTimeout(axApp, seconds: 0.4)
      AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
    }
    Self.openOrActivateApp(pid: targetPid, bundleId: "", waitTimeoutMillis: 0)
  }

  /// BUG-071: Dedicated high-priority `restoreQueue` bypasses stale queued `axTilerQueue` batches on quit/undock.
  func undockAndRestore(reactivateMacStage: Bool = true, restoreWindows: Bool = true, waitTimeoutSeconds: Double = 0) {
    if let w = mainMacStageWindow() { w.ignoresMouseEvents = false; w.level = .normal }
    tiledEntityId = nil; tiledWindowIds = []; parkedWindowScreenRects.removeAll(); _ = bumpGeneration()
    if restoreWindows {
      let refs = borrowedWindowRefs, (entries, restoreEpoch) = journalState.restoreUndock()
      journalEpochLock.withLock { $0 = restoreEpoch }
      borrowedWindowRefs.removeAll(); positionReturnedIds.removeAll()
      let toRestore = entries.map { (entry: $0, ref: refs[$0.entityId]) }
      let path = journalPath, epochLock = journalEpochLock, ioQueue = journalIOQueue
      let removeIfEpoch: @Sendable () -> Void = { if epochLock.withLock({ $0 }) == restoreEpoch { try? FileManager.default.removeItem(atPath: path) } }
      let policy = Self.restorePolicy(waitTimeoutSeconds: waitTimeoutSeconds)
      if !toRestore.isEmpty {
        let batchWait = policy.boundedWait > 0 ? (toRestore.count > 4 ? min(2.0, max(waitTimeoutSeconds.isFinite ? waitTimeoutSeconds : 0.8, 0.8 + Double(toRestore.count - 4) * 0.1)) : policy.boundedWait) : 0
        let doneSem: DispatchSemaphore? = batchWait > 0 ? DispatchSemaphore(value: 0) : nil
        restoreQueue.async {
          defer { doneSem?.signal() }
          var byPid: [Int: [(entry: BorrowJournalEntry, ref: AXUIElement?)]] = [:]
          for item in toRestore { byPid[item.entry.pid, default: []].append(item) }
          let groups = Array(byPid.values), failLock = NSLock()
          var unrestored: [String: BorrowJournalEntry] = [:]
          let runRestore: ([(entry: BorrowJournalEntry, ref: AXUIElement?)]) -> Void = { items in
            for (idx, x) in items.enumerated() {
              let isLastForPid = (idx == items.count - 1)
              if !Self.restoreWindow(x.entry, ref: x.ref, timeoutSeconds: policy.timeoutSeconds, retryDelayMicros: policy.retryDelayMicros, allowRehide: isLastForPid) {
                failLock.withLock { unrestored[x.entry.entityId] = x.entry }
              }
            }
          }
          if groups.count > 1 { DispatchQueue.concurrentPerform(iterations: groups.count) { runRestore(groups[$0]) } }
          else if let only = groups.first { runRestore(only) }
          let remaining = failLock.withLock { unrestored }
          ioQueue.sync {
            guard epochLock.withLock({ $0 }) == restoreEpoch else { return }
            if remaining.isEmpty { try? FileManager.default.removeItem(atPath: path) }
            else if let data = try? JSONEncoder().encode(remaining) { try? data.write(to: URL(fileURLWithPath: path), options: .atomic) }
          }
        }
        if let doneSem { _ = doneSem.wait(timeout: .now() + batchWait) }
      } else { ioQueue.async(execute: removeIfEpoch) }
    } else { journalState.lazyUndock() }
    if reactivateMacStage { NSApp.activate(ignoringOtherApps: true) }
  }

  @discardableResult
  private nonisolated static func restoreWindow(_ entry: BorrowJournalEntry, ref: AXUIElement?, positionOnly: Bool = false, timeoutSeconds: Float = 0.6, retryDelayMicros: useconds_t = 20_000, allowRehide: Bool = true) -> Bool {
    let pid = pid_t(entry.pid)
    guard shouldRestoreWindow(expectedBundleId: entry.bundleId, runningBundleId: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) else { return true }
    guard let axWin = ref.flatMap({ AXWindowGateway.size(of: $0) != nil ? $0 : nil })
      ?? AXWindowGateway.findWindow(pid: pid, windowTitle: entry.windowTitle, windowId: entry.windowId) else { return true }
    let pos = CGPoint(x: entry.x, y: entry.y)
    if positionOnly {
      AXWindowGateway.applyTimeout(axWin, seconds: timeoutSeconds)
      return AXWindowGateway.withEnhancedUIDisabled(pid: pid) { AXWindowGateway.setPosition(of: axWin, to: pos) } == .success
    }
    let res = AXWindowGateway.applyFrame(of: axWin, pid: pid, position: pos, size: CGSize(width: entry.width, height: entry.height), retryDelayMicros: retryDelayMicros, timeoutSeconds: timeoutSeconds, readBackAfterWrite: retryDelayMicros > 0)
    // BUG-087: Restore original minimized / hidden state for strict borrow-and-return bijection!
    if entry.wasMinimized == true {
      AXWindowGateway.setBool(axWin, attribute: kAXMinimizedAttribute as CFString, value: true)
    }
    if entry.wasHidden == true && allowRehide {
      _ = NSRunningApplication(processIdentifier: pid)?.hide()
    }
    return res.posErr == .success || res.sizeErr == .success || (!res.positionSettable && !res.sizeSettable)
  }

  private func scheduleJournalBackupRestoreIfNeeded() {
    guard AXIsProcessTrusted() else { return }
    let paths = [journalPath, legacyJournalPath].filter { FileManager.default.fileExists(atPath: $0) }
    guard !paths.isEmpty else { return }
    restoreQueue.async {
      for path in paths {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }
        if let dict = try? JSONDecoder().decode([String: BorrowJournalEntry].self, from: data) { for e in dict.values { Self.restoreWindow(e, ref: nil) } }
        else if let e = try? JSONDecoder().decode(BorrowJournalEntry.self, from: data) { Self.restoreWindow(e, ref: nil) }
        try? FileManager.default.removeItem(atPath: path)
      }
    }
  }

  private func syncJournalToDisk() {
    let epoch = journalState.journalEpoch, snapshot = journalState.activeJournals
    journalState.commitDiskSync(expectedEpoch: epoch); journalEpochLock.withLock { $0 = epoch }
    let path = journalPath, epochLock = journalEpochLock
    journalIOQueue.async {
      guard epochLock.withLock({ $0 }) == epoch else { return }
      if snapshot.isEmpty { try? FileManager.default.removeItem(atPath: path) }
      else if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: URL(fileURLWithPath: path), options: .atomic) }
    }
  }
}
