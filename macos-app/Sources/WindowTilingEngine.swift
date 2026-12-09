@preconcurrency import ApplicationServices
import Cocoa
import CoreGraphics
import os
import SwiftUI

struct BorrowJournalEntry: Codable, Equatable, Sendable {
  let entityId: String; let pid: Int; let bundleId: String?; let windowTitle: String; let x, y, width, height: Double
  var windowId: Int? = nil, wasMinimized: Bool? = nil, wasHidden: Bool? = nil
}

struct BorrowJournalStateMachine: Equatable, Sendable {
  private(set) var activeJournals: [String: BorrowJournalEntry] = [:], recentlyRestoredJournals: [String: BorrowJournalEntry] = [:], diskSnapshot: [String: BorrowJournalEntry] = [:]
  private(set) var journalEpoch: UInt64 = 0, lastRestoreEpoch: UInt64 = 0, isBorrowingActive = false, lastUndockRestoredWindows = true
  mutating func beginBatch() -> UInt64 { isBorrowingActive = true; lastUndockRestoredWindows = false; return journalEpoch }
  @discardableResult mutating func recordBorrow(_ entry: BorrowJournalEntry) -> Bool { isBorrowingActive = true; lastUndockRestoredWindows = false; recentlyRestoredJournals.removeValue(forKey: entry.entityId); guard activeJournals[entry.entityId] == nil else { return false }; activeJournals[entry.entityId] = entry; journalEpoch &+= 1; return true }
  mutating func handleBatchOutcome(entityId: String, createdJournal: BorrowJournalEntry?, batchEpoch: UInt64, isCurrentIncoming: Bool = true) -> BorrowJournalEntry? {
    let restoreAfterStart = batchEpoch < lastRestoreEpoch
    if (restoreAfterStart && (!isBorrowingActive || !isCurrentIncoming)) || (!isBorrowingActive && lastUndockRestoredWindows) { return createdJournal ?? activeJournals[entityId] ?? recentlyRestoredJournals[entityId] }
    if activeJournals[entityId] == nil, let orig = createdJournal ?? (restoreAfterStart ? recentlyRestoredJournals[entityId] : nil) { activeJournals[entityId] = orig; journalEpoch &+= 1 }
    if isBorrowingActive { recentlyRestoredJournals.removeValue(forKey: entityId) }; return nil
  }
  mutating func completeDepartingRestore(entityIds: [String]) { if entityIds.reduce(false, { activeJournals.removeValue(forKey: $1) != nil || $0 }) { journalEpoch &+= 1 } }
  @discardableResult mutating func popJournal(entityId: String) -> BorrowJournalEntry? { guard let e = activeJournals.removeValue(forKey: entityId) else { return nil }; recentlyRestoredJournals[entityId] = e; journalEpoch &+= 1; return e }
  mutating func lazyUndock() { isBorrowingActive = false; lastUndockRestoredWindows = false }
  mutating func restoreUndock() -> (toRestore: [BorrowJournalEntry], epoch: UInt64) { isBorrowingActive = false; lastUndockRestoredWindows = true; let entries = Array(activeJournals.values); for (k, v) in activeJournals { recentlyRestoredJournals[k] = v }; activeJournals.removeAll(); journalEpoch &+= 1; lastRestoreEpoch = journalEpoch; return (entries, journalEpoch) }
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

  private var journalState = BorrowJournalStateMachine(), borrowedWindowRefs: [String: AXUIElement] = [:], latestIncomingIds: Set<String> = [], slowResizeEntityIds: Set<String> = [], positionReturnedIds: Set<String> = []
  private var settleWorkItems: [String: [DispatchWorkItem]] = [:], settleTargetKeys: [String: String] = [:]
  private let journalPath = AppPaths.recoveryJournalPath, legacyJournalPath = "/tmp/macstage-viewport-journal.json"
  private let axTilerQueue = DispatchQueue(label: "macstage.ax.tiler", qos: .userInteractive), restoreQueue = DispatchQueue(label: "macstage.ax.restore", qos: .userInteractive)
  private let journalIOQueue = DispatchQueue(label: "macstage.journal.io", qos: .utility), prewarmQueue = DispatchQueue(label: "macstage.ax.prewarm", qos: .utility)
  private weak var capabilityStorage: StorageService?; private var capabilitySaveWorkItem: DispatchWorkItem?; private var tilingGeneration = 0
  private nonisolated let generationLock = OSAllocatedUnfairLock(initialState: 0), journalEpochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
  private struct TileJobSpec { let entityId, bundleId, windowTitle, appName: String; let pid: Int; let windowId: Int?; let appKitRect: NSRect; let sourceBoundsQuartz: CGRect?; let hasJournal: Bool; let cachedWin: AXUIElement?; let capabilities: WindowCapabilities }
  private struct TileJobOutcome { let job: TileJobSpec; let pid: pid_t; let createdJournal: BorrowJournalEntry?; let finalScreenRect, fittedAppKitRect: NSRect; let resolvedWinId: Int?; let timing: String; let winRef: AXUIElement; let setMs: Int; let completedPhase2, alreadySettled: Bool; let updatedCapabilities: WindowCapabilities }

  init() { scheduleJournalBackupRestoreIfNeeded() }
  nonisolated static func shouldRestoreWindow(expectedBundleId: String?, runningBundleId: String?) -> Bool { guard let exp = expectedBundleId, !exp.isEmpty, !exp.lowercased().hasPrefix("unknown.") else { return true }; guard let run = runningBundleId, !run.isEmpty else { return false }; return run.caseInsensitiveCompare(exp) == .orderedSame }
  nonisolated static func restorePolicy(waitTimeoutSeconds: Double) -> (timeoutSeconds: Float, retryDelayMicros: useconds_t, boundedWait: Double) { let b = waitTimeoutSeconds.isFinite ? min(max(0, waitTimeoutSeconds), 0.8) : 0; return b > 0 ? (0.35, 0, b) : (0.6, 20_000, 0) }
  nonisolated static func screenScaleMilli(backingScaleFactor: CGFloat) -> Int { (backingScaleFactor.isFinite && backingScaleFactor > 0) ? max(500, min(8000, Int((backingScaleFactor * 1000.0).rounded()))) : 2000 }
  static func screenScaleMilli(_ screen: NSScreen?) -> Int { screenScaleMilli(backingScaleFactor: screen?.backingScaleFactor ?? 2.0) }
  func borrowedWindowAXRefs() -> [AXUIElement] { Array(borrowedWindowRefs.values) }
  func setCapabilityStorage(_ storage: StorageService) { capabilityStorage = storage }
  func loadPersistedCapabilities(from data: Data?, currentScaleMilli: Int) { currentDisplayScaleMilli = max(500, min(8000, currentScaleMilli)); if let data, !data.isEmpty { capabilityStore = CapabilityStore.decodeJSON(data, now: Date().timeIntervalSince1970) } }
  func updateDisplayScaleMilli(_ scaleMilli: Int) { let c = max(500, min(8000, scaleMilli)); guard c != currentDisplayScaleMilli else { return }; currentDisplayScaleMilli = c; clearKnownMinWidths() }
  func clearKnownMinWidths() { capabilityRegistry.removeAll() }

  private func sharedBundleBucketKey(entityId: String, bundleId: String) -> String? { (!entityId.contains("#win-") && !bundleId.isEmpty && !bundleId.lowercased().hasPrefix("unknown.")) ? bundleId : nil }
  func capabilities(for entityId: String, bundleId: String = "") -> WindowCapabilities {
    if let ram = capabilityRegistry.get(entityId) { return ram }; let now = Date().timeIntervalSince1970
    for key in [entityId] + (sharedBundleBucketKey(entityId: entityId, bundleId: bundleId).map { [$0] } ?? []) { if let warm = capabilityStore.lookup(key: key, scaleMilli: currentDisplayScaleMilli, now: now) { capabilityRegistry.set(entityId, warm); return warm } }
    return WindowCapabilities()
  }
  func capabilityBadge(for entity: StageEntity) -> String? { capabilities(for: entity.id, bundleId: entity.bundleId).constraintBadgeText }
  func capabilityBadge(for entityId: String) -> String? { capabilities(for: entityId).constraintBadgeText }
  func knownMinWidth(for entity: StageEntity) -> CGFloat { capabilities(for: entity.id, bundleId: entity.bundleId).effectiveMinWidth }
  private func persistCapability(_ caps: WindowCapabilities, entityId: String, bundleId: String) {
    guard !caps.accessDenied && (caps.converged || caps.observationCount > 0) else { return }; let now = Date().timeIntervalSince1970
    capabilityStore.upsert(key: entityId, scaleMilli: currentDisplayScaleMilli, capabilities: caps, now: now)
    if let bKey = sharedBundleBucketKey(entityId: entityId, bundleId: bundleId) { capabilityStore.upsert(key: bKey, scaleMilli: currentDisplayScaleMilli, capabilities: caps, now: now) }; scheduleCapabilityStoreSave()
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
  @discardableResult func reserveSlot(entityId: String?, bundleId: String, pid: pid_t = 0, slotIndex: Int, now: Double = CFAbsoluteTimeGetCurrent(), ttlSeconds: Double? = nil) -> SlotReservation? { slotReservations.reserve(entityId: entityId, bundleId: bundleId, pid: pid, slotIndex: slotIndex, now: now, ttlSeconds: ttlSeconds) }
  @discardableResult func bindSlotReservation(entityId: String?, bundleId: String = "", pid: pid_t = 0, windowId: Int, now: Double = CFAbsoluteTimeGetCurrent()) -> SlotReservation? { slotReservations.bindWindow(entityId: entityId, bundleId: bundleId, pid: pid, windowId: windowId, now: now) }
  @discardableResult func releaseSlotReservation(entityId: String?, bundleId: String = "", pid: pid_t = 0) -> Int { slotReservations.release(entityId: entityId, bundleId: bundleId, pid: pid) }
  func isSlotReserved(entityId: String, bundleId: String = "", pid: pid_t = 0, now: Double = CFAbsoluteTimeGetCurrent()) -> Bool { slotReservations.isReserved(entityId: entityId, bundleId: bundleId, pid: pid, now: now) }
  private func cancelSettleTasks(for entityId: String) { settleWorkItems.removeValue(forKey: entityId)?.forEach { $0.cancel() }; settleTargetKeys.removeValue(forKey: entityId) }
  private func cancelAllSettleTasks() { for items in settleWorkItems.values { items.forEach { $0.cancel() } }; settleWorkItems.removeAll(); settleTargetKeys.removeAll() }
  @discardableResult func returnSingleWindow(entityId: String) -> Bool { guard let entry = journalState.popJournal(entityId: entityId) else { return false }; let ref = dropBorrowedState(entityId: entityId), allowRehide = !journalState.activeJournals.values.contains { $0.pid == entry.pid }; syncJournalToDisk(); restoreQueue.async { Self.restoreWindow(entry, ref: ref, allowRehide: allowRehide) }; return true }
  @discardableResult func releaseBorrowedWindowForQuit(entityId: String, pid: pid_t) -> Bool { let had = journalState.popJournal(entityId: entityId) != nil; _ = dropBorrowedState(entityId: entityId); _ = slotReservations.release(entityId: entityId, bundleId: "", pid: pid); if pid > 0 { AXWindowGateway.invalidateCache(forPid: pid) }; if had { syncJournalToDisk() }; return had }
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
    let mainScreenH = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900.0, gen = bumpGeneration(), genLock = generationLock, isStale: @Sendable () -> Bool = { genLock.withLock { $0 } != gen }
    var ordered = slots; if let idx = ordered.firstIndex(where: { $0.entity.id == activeEntityId }), ordered.count > 1 { ordered.append(ordered.remove(at: idx)) }
    let shouldActivate = activateTargetApp && !hasBlockingModalOrSheet; if shouldActivate, ordered.contains(where: { $0.entity.id == activeEntityId }) { tiledEntityId = activeEntityId }
    let jobs: [TileJobSpec] = ordered.compactMap { e, rect in
      guard rect.width >= StageLayout.minRibbonColumnWidth, rect.height >= 140 else { return nil }
      let pid = e.pid > 0 ? e.pid : Int(NSRunningApplication.runningApplications(withBundleIdentifier: e.bundleId).first?.processIdentifier ?? 0); guard pid > 0 else { return nil }
      return TileJobSpec(entityId: e.id, bundleId: e.bundleId, windowTitle: e.windowTitle, appName: e.windowBadge ?? e.name, pid: pid, windowId: e.windowId, appKitRect: rect, sourceBoundsQuartz: e.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }, hasJournal: journalState.activeJournals[e.id] != nil, cachedWin: borrowedWindowRefs[e.id], capabilities: capabilities(for: e.id, bundleId: e.bundleId))
    }
    let incomingIds = Set(jobs.map(\.entityId)); latestIncomingIds = incomingIds; cancelAllSettleTasks()
    let departing: [(entry: BorrowJournalEntry, ref: AXUIElement?, positionOnly: Bool)] = returnWindowsOnLeave ? journalState.activeJournals.filter { !incomingIds.contains($0.key) && !positionReturnedIds.contains($0.key) }.map { ($0.value, borrowedWindowRefs[$0.key], slowResizeEntityIds.contains($0.key)) } : []
    let requestedAt = CFAbsoluteTimeGetCurrent(), batchEpoch = journalState.beginBatch(); inFlightTilingCount &+= 1
    let decInFlight: @MainActor () -> Void = { [weak self] in if let self, self.inFlightTilingCount > 0 { self.inFlightTilingCount -= 1 } }

    axTilerQueue.async { [weak self] in
      if isStale() {
        DispatchQueue.main.async {
          decInFlight()
          guard let self else { return }
          if self.isBorrowingActive && self.inFlightTilingCount == 0 { onComplete?(self.tiledWindowIds, false) }
        }
        return
      }
      let qWait = Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000), fsSkipped = OSAllocatedUnfairLock<[(String, String)]>(initialState: [])
      let batch = Self.performAXTilingBatch(jobs: jobs, mainScreenH: mainScreenH, activateTargetApp: shouldActivate, backdropWindowNumber: backdropWindowNumber, stageQuartzBounds: stageQuartzBounds, isStale: isStale) { eid, name in fsSkipped.withLock { $0.append((eid, name)) } }
      let skippedFS = fsSkipped.withLock { $0 }
      DispatchQueue.main.async {
        decInFlight(); guard let self else { return }; let prevEpoch = self.journalState.journalEpoch; var minWChanged = false
        for out in batch.outcomes {
          let eid = out.job.entityId
          if let r = self.journalState.handleBatchOutcome(entityId: eid, createdJournal: out.createdJournal, batchEpoch: batchEpoch, isCurrentIncoming: self.latestIncomingIds.contains(eid)) { let ref = out.winRef; self.restoreQueue.async { Self.restoreWindow(r, ref: ref) }; continue }
          self.borrowedWindowRefs[eid] = out.winRef; guard self.isBorrowingActive else { continue }; self.positionReturnedIds.remove(eid)
          if out.setMs > Self.slowResizeThresholdMs { self.slowResizeEntityIds.insert(eid) }
          if out.completedPhase2, self.integrateCapabilities(entityId: eid, bundleId: out.job.bundleId, caps: out.updatedCapabilities, slotWidth: out.job.appKitRect.width, isRibbon: jobs.count > 1, persist: true) { minWChanged = true }
        }
        if self.journalState.journalEpoch != prevEpoch { self.syncJournalToDisk() }
        let dispatchDeparting = {
          guard self.isBorrowingActive, !departing.isEmpty else { return }
          let toRestore = departing.filter { !(self.tilingGeneration != gen && self.latestIncomingIds.contains($0.entry.entityId)) }; guard !toRestore.isEmpty else { return }
          self.restoreQueue.async {
            for item in toRestore { Self.restoreWindow(item.entry, ref: item.ref, positionOnly: item.positionOnly, allowRehide: false) }
            DispatchQueue.main.async {
              var removed: [String] = []
              for item in toRestore { let eid = item.entry.entityId; if self.tilingGeneration != gen && self.latestIncomingIds.contains(eid) { continue }; if item.positionOnly { self.positionReturnedIds.insert(eid); continue }; removed.append(eid); self.borrowedWindowRefs.removeValue(forKey: eid) }
              if !removed.isEmpty { self.journalState.completeDepartingRestore(entityIds: removed); self.syncJournalToDisk() }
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
        let nowTs = CFAbsoluteTimeGetCurrent(), completedIds = Set(completed.map(\.job.entityId)), fsSkippedIds = Set(skippedFS.map(\.0))
        _ = self.slotReservations.pruneExpired(now: nowTs)
        for (slotIdx, job) in jobs.enumerated() {
          if completedIds.contains(job.entityId) {
            if let wid = resolvedByEntity[job.entityId], wid > 0 {
              _ = self.slotReservations.bindWindow(entityId: job.entityId, bundleId: job.bundleId, pid: pid_t(job.pid), windowId: wid, now: nowTs)
            }
            _ = self.slotReservations.release(entityId: job.entityId, bundleId: job.bundleId, pid: pid_t(job.pid))
          } else if !fsSkippedIds.contains(job.entityId) {
            _ = self.slotReservations.reserve(entityId: job.entityId, bundleId: job.bundleId, pid: pid_t(job.pid), slotIndex: slotIdx, now: nowTs)
          }
        }
        if !finalIds.isEmpty { self.tiledWindowIds = finalIds }
        let totalMs = max(0, Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000)); self.lastSwitchLatencyMs = totalMs
        self.lastTileTimingReport = "total=\(totalMs) queue=\(qWait) jobs=\(jobs.count) " + (completed.map(\.timing) + batch.missing).joined(separator: " ")
        onComplete?(finalIds, minWChanged); dispatchDeparting()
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
            if genLock.withLock({ $0 }) != gen { return }; guard let cur = AXWindowGateway.readFrame(of: out.winRef) else { continue }
            var caps = capsSnap[out.job.entityId] ?? out.updatedCapabilities, finalPos = cur.origin, finalSz = cur.size
            let rect = out.job.appKitRect, fitted = fitWindowInSlot(slot: rect, capabilities: caps), fittedQ = Self.appKitToQuartzOrigin(fitted, mainScreenH: mainScreenH), curAppKit = Self.quartzToAppKit(pos: cur.origin, size: cur.size, mainScreenH: mainScreenH)
            if caps.isSettledFor(current: curAppKit, target: fitted) { updated.append((out.job.entityId, curAppKit)); settledIds.append(out.job.entityId); continue }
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
  private nonisolated static func resizableHint(from a: AXWindowGateway.FrameApplyResult) -> ResizableHint { ResizableHint(resizableW: a.sizeSettable, resizableH: a.sizeSettable, accessDenied: (a.posErr == .apiDisabled || a.sizeErr == .apiDisabled) || (!a.positionSettable && !a.sizeSettable && a.posErr == .cannotComplete)) }
  private nonisolated static func runGroups<T>(_ groups: [T], _ work: (T) -> Void) { if groups.count > 1 { DispatchQueue.concurrentPerform(iterations: groups.count) { work(groups[$0]) } } else if let only = groups.first { work(only) } }
  private nonisolated static func raiseWindow(_ winEl: AXUIElement, focus: Bool) { _ = AXWindowGateway.performRaise(of: winEl, makeMain: true, focus: focus) }
  private nonisolated static func setFrontmost(pid: pid_t, timeout: Float = 0.5) -> AXUIElement { let a = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(a, seconds: timeout); AXWindowGateway.setBool(a, attribute: kAXFrontmostAttribute as CFString, value: true); return a }
  private nonisolated static func pollUntil(maxMicros: useconds_t, isStale: (@Sendable () -> Bool)? = nil, _ done: () -> Bool) { var w: useconds_t = 0; while w < maxMicros && isStale?() != true && !done() { usleep(StageTiming.activeRaisePollStepMicros); w &+= StageTiming.activeRaisePollStepMicros } }
  private nonisolated static func openAndRaise(pid: pid_t, bundleId: String, axApp: AXUIElement, winEl: AXUIElement?, timeoutMs: Int) { openOrActivateApp(pid: pid, bundleId: bundleId, waitTimeoutMillis: timeoutMs); AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true); if let winEl { _ = AXWindowGateway.performRaise(of: winEl, makeMain: false, focus: false) } }
  private nonisolated static func applyAndObserveFrame(win: AXUIElement, pid: pid_t, slotRect: NSRect, caps: inout WindowCapabilities, knownPos: CGPoint?, knownSize: CGSize?, mainScreenH: CGFloat, retryDelayMicros: useconds_t, allowResizeRefit: Bool) -> (pos: CGPoint, size: CGSize, desiredQ: CGPoint, fitted: NSRect) {
    var fitted = fitWindowInSlot(slot: slotRect, capabilities: caps), targetQ = appKitToQuartzOrigin(fitted, mainScreenH: mainScreenH)
    let a = AXWindowGateway.applyFrame(of: win, pid: pid, position: targetQ, size: fitted.size, knownPos: knownPos, knownSize: knownSize, retryDelayMicros: retryDelayMicros, timeoutSeconds: 0.6, toleranceW: caps.effectiveToleranceW, toleranceH: caps.effectiveToleranceH)
    var actPos = a.actualPos ?? targetQ, actSz = a.actualSize ?? fitted.size; let hint = resizableHint(from: a)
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

  private nonisolated static func performAXTilingBatch(jobs: [TileJobSpec], mainScreenH: CGFloat, activateTargetApp: Bool, backdropWindowNumber: Int?, stageQuartzBounds: CGRect?, isStale: @escaping @Sendable () -> Bool, onFullScreenSkipped: (@Sendable (String, String) -> Void)? = nil) -> (outcomes: [TileJobOutcome], missing: [String]) {
    struct Prepared {
      let origIndex: Int; let job: TileJobSpec; let t0: CFAbsoluteTime; let pid: pid_t; let winEl: AXUIElement; let axWid: Int?; let reopened: Bool; let findMs: Int; let newJournal: BorrowJournalEntry?; let initPos: CGPoint?; let initSize: CGSize?; let needsShrink, alreadySettled: Bool
      var moved = false, p2 = false, setMs = 0, frameMs = 0, timing = "", actualPos: CGPoint? = nil, actualSize: CGSize = .zero, desiredQ: CGPoint = .zero, finalPos: CGPoint = .zero, finalSz: CGSize = .zero, caps: WindowCapabilities, fittedRect: NSRect
    }
    var missing: [String] = []; func ms(_ t: CFAbsoluteTime) -> Int { Int((CFAbsoluteTimeGetCurrent() - t) * 1000) }; if isStale() || jobs.isEmpty { return ([], missing) }
    let p1Groups = TilingWavePlanner.groupByPid(Array(jobs.indices)) { pid_t(jobs[$0].pid) }, p1Lock = NSLock(); var collectedPrepared: [Prepared] = [], collectedMissing: [(Int, String)] = []
    runGroups(p1Groups) { groupIndices in
      var localPrepared: [Prepared] = [], localMissing: [(Int, String)] = [], claimed: [AXUIElement] = []
      for idx in groupIndices {
        if isStale() { return }
        let job = jobs[idx], t0 = CFAbsoluteTimeGetCurrent(), pid = pid_t(job.pid), runApp = NSRunningApplication(processIdentifier: pid); var reopened = false; let wasHidden = (runApp?.isHidden == true)
        if wasHidden { _ = runApp?.unhide(); pollUntil(maxMicros: StageTiming.unhideSettleMaxMicros, isStale: isStale) { runApp?.isHidden != true } }
        let validCached: AXUIElement? = job.cachedWin.flatMap { el in guard !claimed.contains(where: { CFEqual($0, el) }), AXWindowGateway.size(of: el) != nil else { return nil }; if let wid = job.windowId, wid > 0, let a = AXWindowGateway.windowID(of: el), a != CGWindowID(wid) { return nil }; return el }
        var found = validCached ?? AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle, boundsHint: job.sourceBoundsQuartz, windowId: job.windowId, excluding: claimed)
        if found == nil, activateTargetApp {
          reopened = true
          bringAppToFront(pid: pid, bundleId: job.bundleId, winEl: nil, fast: true, forceOpen: true, isStale: isStale)
          pollUntil(maxMicros: min(StageTiming.windowReappearAfterActivateMicros, 120_000), isStale: isStale) {
            if let w = AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle, boundsHint: job.sourceBoundsQuartz, windowId: job.windowId, excluding: claimed) { found = w; return true }
            return false
          }
        }
        guard let winEl = found else { localMissing.append((idx, "[\(job.entityId) 无窗口 \(AXWindowGateway.windowsDiagnostic(pid: pid))]")); continue }; claimed.append(winEl)
        let meta = AXWindowGateway.batchInspect(winEl, pid: pid, includeSettable: false), isNativeFullScreen = meta.isFullScreen; if isNativeFullScreen { onFullScreenSkipped?(job.entityId, job.appName); continue }
        let wasMinimized = meta.isMinimized, preFrame = meta.frame; var f = preFrame
        if wasMinimized {
          AXWindowGateway.setBool(winEl, attribute: kAXMinimizedAttribute as CFString, value: false)
          pollUntil(maxMicros: StageTiming.unminimizeSettleMaxMicros, isStale: isStale) { if !AXWindowGateway.isMinimized(of: winEl), let cur = AXWindowGateway.readFrame(of: winEl), StageLayout.isManageableWindowSize(width: cur.width, height: cur.height) { f = cur; return true }; return false }
          if f == preFrame { f = AXWindowGateway.readFrame(of: winEl) ?? preFrame }
        }
        let axWid = meta.windowId.map(Int.init)
        let journal = (!job.hasJournal && (f?.width ?? 0) >= StageLayout.minManageableWindowWidth && (f?.height ?? 0) >= StageLayout.minManageableWindowHeight) ? f.map { BorrowJournalEntry(entityId: job.entityId, pid: job.pid, bundleId: job.bundleId, windowTitle: job.windowTitle, x: Double($0.origin.x), y: Double($0.origin.y), width: Double($0.width), height: Double($0.height), windowId: job.windowId ?? axWid, wasMinimized: wasMinimized ? true : nil, wasHidden: wasHidden ? true : nil) } : nil
        let liveCaps = f.map { job.capabilities.reconciledWithLiveWindowSize($0.size) } ?? job.capabilities, initFitted = fitWindowInSlot(slot: job.appKitRect, capabilities: liveCaps)
        let initAppKit = f.map { quartzToAppKit(pos: $0.origin, size: $0.size, mainScreenH: mainScreenH) }, tightPosHit = initAppKit.map { hypot($0.minX - initFitted.minX, $0.minY - initFitted.minY) <= 1.5 } ?? false
        let settled = !wasMinimized && !wasHidden && !reopened && liveCaps.converged && tightPosHit && (initAppKit.map { liveCaps.isSettledFor(current: $0, target: initFitted) } ?? false)
        localPrepared.append(Prepared(origIndex: idx, job: job, t0: t0, pid: pid, winEl: winEl, axWid: axWid, reopened: reopened, findMs: ms(t0), newJournal: journal, initPos: f?.origin, initSize: f?.size, needsShrink: (f?.width ?? initFitted.width) > initFitted.width + 4, alreadySettled: settled, caps: liveCaps, fittedRect: initFitted))
      }
      p1Lock.withLock { collectedPrepared.append(contentsOf: localPrepared); collectedMissing.append(contentsOf: localMissing) }
    }
    if isStale() { return ([], missing) }
    var prepared = collectedPrepared.sorted { $0.origIndex < $1.origIndex }; missing = collectedMissing.sorted { $0.0 < $1.0 }.map(\.1)

    func buildOutcomes(cg: [CGWindowSnapshot]?) -> [TileJobOutcome] {
      prepared.compactMap { p in
        guard p.moved else { return nil }; let axWid = p.axWid ?? AXWindowGateway.windowID(of: p.winEl).map(Int.init)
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
          if p.alreadySettled, let curPos = p.initPos, let curSz = p.initSize { let f = fitWindowInSlot(slot: p.job.appKitRect, capabilities: caps); local.append((i, 0, ms(p.t0), appKitToQuartzOrigin(f, mainScreenH: mainScreenH), curPos, curSz, caps, f)); continue }
          let res = applyAndObserveFrame(win: p.winEl, pid: p.pid, slotRect: p.job.appKitRect, caps: &caps, knownPos: p.initPos, knownSize: p.initSize, mainScreenH: mainScreenH, retryDelayMicros: caps.converged ? 0 : 4_000, allowResizeRefit: true)
          local.append((i, ms(tSet), ms(p.t0), res.desiredQ, res.pos, res.size, caps, res.fitted))
        }
        lock.withLock { patches.append(contentsOf: local) }
      }
      for (i, sMs, fMs, dQ, aPos, aSz, caps, fitted) in patches { prepared[i].moved = true; prepared[i].setMs = sMs; prepared[i].frameMs = fMs; prepared[i].actualPos = aPos; prepared[i].actualSize = aSz; prepared[i].desiredQ = dQ; prepared[i].caps = caps; prepared[i].fittedRect = fitted }
    }
    if isStale() { return ([], missing) }
    if prepared.count <= 1 { applyWave(Array(prepared.indices)) } else { applyWave(prepared.indices.filter { prepared[$0].needsShrink }); if isStale() { return (buildOutcomes(cg: nil), missing) }; applyWave(prepared.indices.filter { !prepared[$0].needsShrink }) }
    if isStale() { return (buildOutcomes(cg: nil), missing) }

    let cleanTopWids: Set<Int> = (prepared.count > 1) ? (backdropWindowNumber.map { windowIdsCleanlyAboveBackdropSync(backdropWindowNumber: $0, incomingWindowIds: Set(prepared.compactMap(\.job.windowId).filter { $0 > 0 }), stageQuartzBounds: stageQuartzBounds) } ?? []) : []
    for i in prepared.indices {
      if isStale() { break }
      let p = prepared[i], tAct = CFAbsoluteTimeGetCurrent(), isFocused = (i == prepared.count - 1), clean = prepared.count > 1 && (p.job.windowId.map { $0 > 0 && cleanTopWids.contains($0) } ?? false)
      if isFocused {
        if activateTargetApp {
          bringAppToFront(pid: p.pid, bundleId: p.job.bundleId, winEl: p.winEl, fast: true, forceOpen: p.reopened, isStale: isStale)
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
    guard let url = running?.bundleURL ?? ((!bundleId.isEmpty && !bundleId.lowercased().hasPrefix("unknown.")) ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) : nil) else { running?.activate(); return }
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
    cancelAllSettleTasks(); slotReservations.removeAll()
    tiledEntityId = nil; tiledWindowIds = []; parkedWindowScreenRects.removeAll(); _ = bumpGeneration()
    if restoreWindows {
      let refs = borrowedWindowRefs, (entries, restoreEpoch) = journalState.restoreUndock(); journalEpochLock.withLock { $0 = restoreEpoch }; borrowedWindowRefs.removeAll(); positionReturnedIds.removeAll()
      let toRestore = entries.map { (entry: $0, ref: refs[$0.entityId]) }, path = journalPath, epochLock = journalEpochLock, ioQueue = journalIOQueue, policy = Self.restorePolicy(waitTimeoutSeconds: waitTimeoutSeconds)
      if !toRestore.isEmpty {
        let batchWait = policy.boundedWait > 0 ? (toRestore.count > 4 ? min(2.0, max(waitTimeoutSeconds.isFinite ? waitTimeoutSeconds : 0.8, 0.8 + Double(toRestore.count - 4) * 0.1)) : policy.boundedWait) : 0
        let doneSem: DispatchSemaphore? = batchWait > 0 ? DispatchSemaphore(value: 0) : nil
        restoreQueue.async {
          defer { doneSem?.signal() }
          let groups = Array(Dictionary(grouping: toRestore, by: { $0.entry.pid }).values), failLock = NSLock(); var unrestored: [String: BorrowJournalEntry] = [:]
          Self.runGroups(groups) { items in for (idx, x) in items.enumerated() where !Self.restoreWindow(x.entry, ref: x.ref, timeoutSeconds: policy.timeoutSeconds, retryDelayMicros: policy.retryDelayMicros, allowRehide: idx == items.count - 1) { failLock.withLock { unrestored[x.entry.entityId] = x.entry } } }
          let remaining = failLock.withLock { unrestored }
          ioQueue.sync { guard epochLock.withLock({ $0 }) == restoreEpoch else { return }; if remaining.isEmpty { try? FileManager.default.removeItem(atPath: path) } else if let d = try? JSONEncoder().encode(remaining) { try? d.write(to: URL(fileURLWithPath: path), options: .atomic) } }
        }
        if let doneSem { _ = doneSem.wait(timeout: .now() + batchWait) }
      } else { ioQueue.async { if epochLock.withLock({ $0 }) == restoreEpoch { try? FileManager.default.removeItem(atPath: path) } } }
    } else { journalState.lazyUndock() }
    if reactivateMacStage { NSApp.activate(ignoringOtherApps: true) }
  }
  @discardableResult private nonisolated static func restoreWindow(_ entry: BorrowJournalEntry, ref: AXUIElement?, positionOnly: Bool = false, timeoutSeconds: Float = 0.6, retryDelayMicros: useconds_t = 20_000, allowRehide: Bool = true) -> Bool {
    let pid = pid_t(entry.pid); guard shouldRestoreWindow(expectedBundleId: entry.bundleId, runningBundleId: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) else { return true }
    guard let axWin = ref.flatMap({ AXWindowGateway.size(of: $0) != nil ? $0 : nil }) ?? AXWindowGateway.findWindow(pid: pid, windowTitle: entry.windowTitle, windowId: entry.windowId) else { return true }
    let pos = CGPoint(x: entry.x, y: entry.y)
    if positionOnly { AXWindowGateway.applyTimeout(axWin, seconds: timeoutSeconds); return AXWindowGateway.withEnhancedUIDisabled(pid: pid) { AXWindowGateway.setPosition(of: axWin, to: pos) } == .success }
    let res = AXWindowGateway.applyFrame(of: axWin, pid: pid, position: pos, size: CGSize(width: entry.width, height: entry.height), retryDelayMicros: retryDelayMicros, timeoutSeconds: timeoutSeconds, readBackAfterWrite: retryDelayMicros > 0)
    if entry.wasMinimized == true { AXWindowGateway.setBool(axWin, attribute: kAXMinimizedAttribute as CFString, value: true) }; if entry.wasHidden == true && allowRehide { _ = NSRunningApplication(processIdentifier: pid)?.hide() }
    return res.posErr == .success || res.sizeErr == .success || (!res.positionSettable && !res.sizeSettable)
  }
  private func scheduleJournalBackupRestoreIfNeeded() {
    guard AXIsProcessTrusted() else { return }; let paths = [journalPath, legacyJournalPath].filter { FileManager.default.fileExists(atPath: $0) }; guard !paths.isEmpty else { return }
    restoreQueue.async { let dec = JSONDecoder(); for path in paths { guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { continue }; if let dict = try? dec.decode([String: BorrowJournalEntry].self, from: data) { for e in dict.values { Self.restoreWindow(e, ref: nil) } } else if let e = try? dec.decode(BorrowJournalEntry.self, from: data) { Self.restoreWindow(e, ref: nil) }; try? FileManager.default.removeItem(atPath: path) } }
  }
  private func syncJournalToDisk() {
    let epoch = journalState.journalEpoch, snapshot = journalState.activeJournals, path = journalPath, epochLock = journalEpochLock
    journalState.commitDiskSync(expectedEpoch: epoch); journalEpochLock.withLock { $0 = epoch }
    journalIOQueue.async { guard epochLock.withLock({ $0 }) == epoch else { return }; if snapshot.isEmpty { try? FileManager.default.removeItem(atPath: path) } else if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: URL(fileURLWithPath: path), options: .atomic) } }
  }
}
