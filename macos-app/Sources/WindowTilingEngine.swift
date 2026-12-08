@preconcurrency import ApplicationServices
import Cocoa
import CoreGraphics
import os
import SwiftUI

struct BorrowJournalEntry: Codable, Equatable, Sendable {
  let entityId: String; let pid: Int; let bundleId: String?; let windowTitle: String; let x, y, width, height: Double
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
  private(set) var knownMinWidthByEntityId: [String: CGFloat] = [:], verifiedMinWidthByBundleId: [String: CGFloat] = [:]
  var activeJournalCount: Int { journalState.activeJournals.count }

  nonisolated static let maxCredibleMinWidth: CGFloat = 860
  static let slowResizeThresholdMs = 800
  private static let legacyMinWidthKey = "macstage.knownMinWidthByEntityId", verifiedMinWidthKey = "macstage.verifiedMinWidthByBundleId.v2"

  private var journalState = BorrowJournalStateMachine(), borrowedWindowRefs: [String: AXUIElement] = [:]
  private var latestIncomingIds: Set<String> = [], slowResizeEntityIds: Set<String> = [], positionReturnedIds: Set<String> = []
  private let journalPath = AppPaths.recoveryJournalPath, legacyJournalPath = "/tmp/macstage-viewport-journal.json"
  private let axTilerQueue = DispatchQueue(label: "macstage.ax.tiler", qos: .userInteractive)
  private let journalIOQueue = DispatchQueue(label: "macstage.journal.io", qos: .utility)
  private var tilingGeneration = 0
  private nonisolated let generationLock = OSAllocatedUnfairLock(initialState: 0)
  private nonisolated let journalEpochLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

  private struct TileJobSpec {
    let entityId, bundleId, windowTitle: String; let pid: Int; let windowId: Int?
    let appKitRect: NSRect; let hasJournal: Bool; let cachedWin: AXUIElement?
  }
  private struct TileJobOutcome {
    let job: TileJobSpec; let pid: pid_t; let createdJournal: BorrowJournalEntry?
    let sizeBefore: CGSize?; let finalSize: CGSize; let finalScreenRect: NSRect
    let resolvedWinId: Int?; let timing: String; let winRef: AXUIElement
    let setMs: Int; let sizeSettable: Bool; let sizeErr: AXError; let completedPhase2: Bool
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
    guard let expected = expectedBundleId, !expected.isEmpty else { return true }
    guard let running = runningBundleId, !running.isEmpty else { return false }
    return running.caseInsensitiveCompare(expected) == .orderedSame
  }
  func borrowedWindowAXRefs() -> [AXUIElement] { Array(borrowedWindowRefs.values) }
  func clearKnownMinWidths() { knownMinWidthByEntityId.removeAll() }
  func knownMinWidth(for entity: StageEntity) -> CGFloat {
    knownMinWidthByEntityId[entity.id].flatMap { $0 > 0 ? $0 : nil }
      ?? (!entity.bundleId.isEmpty ? verifiedMinWidthByBundleId[entity.bundleId].flatMap { $0 > 0 ? $0 : nil } : nil) ?? 0
  }
  private func persistVerifiedMinWidths() { UserDefaults.standard.set(verifiedMinWidthByBundleId.mapValues(Double.init), forKey: Self.verifiedMinWidthKey) }
  @discardableResult
  private func recordVerifiedMinWidth(entityId: String, bundleId: String, width: CGFloat, persist: Bool) -> Bool {
    guard width.isFinite, width >= StageLayout.minRibbonColumnWidth, width <= Self.maxCredibleMinWidth else { return false }
    var changed = false
    if abs((knownMinWidthByEntityId[entityId] ?? 0) - width) > 4 { knownMinWidthByEntityId[entityId] = width; changed = true }
    if persist && !bundleId.isEmpty && abs((verifiedMinWidthByBundleId[bundleId] ?? 0) - width) > 4 {
      verifiedMinWidthByBundleId[bundleId] = width; persistVerifiedMinWidths(); changed = true
    }
    return changed
  }
  @discardableResult
  private func healMinWidthIfNarrower(entityId: String, bundleId: String, actualWidth: CGFloat) -> Bool {
    guard actualWidth.isFinite, actualWidth >= 220 else { return false }
    var changed = false
    if let old = knownMinWidthByEntityId[entityId], actualWidth + 4 < old { knownMinWidthByEntityId.removeValue(forKey: entityId); changed = true }
    if !bundleId.isEmpty, let old = verifiedMinWidthByBundleId[bundleId], actualWidth + 4 < old {
      verifiedMinWidthByBundleId.removeValue(forKey: bundleId); persistVerifiedMinWidths(); changed = true
    }
    return changed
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
      guard rect.width >= StageLayout.minRibbonColumnWidth, rect.height >= 180 else { return nil }
      let pid = entity.pid > 0 ? entity.pid : Int(NSRunningApplication.runningApplications(withBundleIdentifier: entity.bundleId).first?.processIdentifier ?? 0)
      guard pid > 0 else { return nil }
      return TileJobSpec(entityId: entity.id, bundleId: entity.bundleId, windowTitle: entity.windowTitle, pid: pid, windowId: entity.windowId, appKitRect: rect, hasJournal: journalState.activeJournals[entity.id] != nil, cachedWin: borrowedWindowRefs[entity.id])
    }
    let incomingIds = Set(jobs.map(\.entityId)); latestIncomingIds = incomingIds
    let departing: [(entry: BorrowJournalEntry, ref: AXUIElement?, positionOnly: Bool)] = returnWindowsOnLeave
      ? journalState.activeJournals.filter { !incomingIds.contains($0.key) && !positionReturnedIds.contains($0.key) }.map { ($0.value, borrowedWindowRefs[$0.key], slowResizeEntityIds.contains($0.key)) } : []
    let fastIds = jobs.compactMap(\.windowId).filter { $0 > 0 }
    if !fastIds.isEmpty { tiledWindowIds = fastIds }
    let requestedAt = CFAbsoluteTimeGetCurrent(), batchEpoch = journalState.beginBatch()

    axTilerQueue.async { [weak self] in
      if isStale() { return }
      let qWait = Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000)
      let batch = Self.performAXTilingBatch(jobs: jobs, mainScreenH: mainScreenH, activateTargetApp: shouldActivate, backdropWindowNumber: backdropWindowNumber, stageQuartzBounds: stageQuartzBounds, isStale: isStale)
      DispatchQueue.main.async {
        guard let self else { return }
        let prevEpoch = self.journalState.journalEpoch; var minWChanged = false
        for out in batch.outcomes {
          let eid = out.job.entityId
          if let restoreEntry = self.journalState.handleBatchOutcome(entityId: eid, createdJournal: out.createdJournal, batchEpoch: batchEpoch, isCurrentIncoming: self.latestIncomingIds.contains(eid)) {
            let ref = out.winRef; self.axTilerQueue.async { Self.restoreWindow(restoreEntry, ref: ref) }; continue
          }
          self.borrowedWindowRefs[eid] = out.winRef
          guard self.isBorrowingActive else { continue }
          self.positionReturnedIds.remove(eid)
          if out.setMs > Self.slowResizeThresholdMs { self.slowResizeEntityIds.insert(eid) }
          if out.completedPhase2 {
            if self.healMinWidthIfNarrower(entityId: eid, bundleId: out.job.bundleId, actualWidth: out.finalSize.width) { minWChanged = true }
            else if jobs.count > 1, out.sizeSettable, out.sizeErr == .success, let before = out.sizeBefore,
                    out.finalSize.width > out.job.appKitRect.width + 6, out.finalSize.width <= Self.maxCredibleMinWidth,
                    ((before.width - out.finalSize.width > 16) || (abs(before.height - out.finalSize.height) > 12 && abs(out.finalSize.height - out.job.appKitRect.height) <= 24)),
                    self.recordVerifiedMinWidth(entityId: eid, bundleId: out.job.bundleId, width: out.finalSize.width, persist: true) { minWChanged = true }
          }
        }
        if self.journalState.journalEpoch != prevEpoch { self.syncJournalToDisk() }

        let dispatchDeparting = {
          guard self.isBorrowingActive, !departing.isEmpty else { return }
          let toRestore = departing.filter { !(self.tilingGeneration != gen && self.latestIncomingIds.contains($0.entry.entityId)) }
          guard !toRestore.isEmpty else { return }
          self.axTilerQueue.async {
            for item in toRestore { Self.restoreWindow(item.entry, ref: item.ref, positionOnly: item.positionOnly) }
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
        var finalIds: [Int] = []
        for out in completed { self.parkedWindowScreenRects[out.job.entityId] = out.finalScreenRect; if let wid = out.resolvedWinId, wid > 0 { finalIds.append(wid) } }
        if !finalIds.isEmpty { self.tiledWindowIds = finalIds }
        self.lastTileTimingReport = "total=\(Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000)) queue=\(qWait) jobs=\(jobs.count) " + (completed.map(\.timing) + batch.missing).joined(separator: " ")
        onComplete?(finalIds.isEmpty ? fastIds : finalIds, minWChanged)
        dispatchDeparting()
        self.settleFramesLater(gen: gen, outcomes: completed, mainScreenH: mainScreenH, isRibbon: jobs.count > 1, onComplete: onComplete)
      }
    }
  }

  private func settleFramesLater(gen: Int, outcomes: [TileJobOutcome], mainScreenH: CGFloat, isRibbon: Bool, onComplete: ((_ windowIds: [Int], _ minWidthsChanged: Bool) -> Void)?) {
    guard !outcomes.isEmpty else { return }
    for (delay, isFinal) in [(0.28, false), (1.10, true)] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.tilingGeneration == gen, self.isBorrowingActive else { return }
        let slowIds = self.slowResizeEntityIds
        self.axTilerQueue.async { [weak self] in
          guard let self else { return }
          var learned: [(String, String, CGFloat)] = [], cleared: [(String, String, CGFloat)] = [], updated: [(String, NSRect)] = []
          for out in outcomes {
            guard let curPos = AXWindowGateway.position(of: out.winRef), let curSize = AXWindowGateway.size(of: out.winRef) else { continue }
            let rect = out.job.appKitRect, targetQ = CGPoint(x: rect.minX, y: mainScreenH - rect.maxY)
            var finalPos = curPos, finalSz = curSize, sizeErr: AXError = .success
            if (out.sizeSettable && max(abs(curSize.width - rect.width), abs(curSize.height - rect.height)) > 8) || hypot(curPos.x - targetQ.x, curPos.y - targetQ.y) > 8 {
              let a = AXWindowGateway.applyFrame(of: out.winRef, pid: out.pid, position: targetQ, size: rect.size, knownPos: curPos, knownSize: curSize, retryDelayMicros: isFinal ? 30_000 : 25_000)
              finalPos = a.actualPos ?? finalPos; finalSz = a.actualSize ?? finalSz; sizeErr = a.sizeErr
            }
            if isFinal, (rect.width - finalSz.width > 12 || rect.height - finalSz.height > 12) {
              let cQ = Self.centeredQuartzOrigin(in: rect, actualSize: finalSz, mainScreenH: mainScreenH)
              if hypot(finalPos.x - cQ.x, finalPos.y - cQ.y) > 4 {
                AXWindowGateway.withEnhancedUIDisabled(pid: out.pid) { AXWindowGateway.setPosition(of: out.winRef, to: cQ) }
                finalPos = AXWindowGateway.position(of: out.winRef) ?? cQ
              }
            }
            if isRibbon {
              if out.sizeSettable && sizeErr == .success && (isFinal || !slowIds.contains(out.job.entityId)) && finalSz.width > rect.width + 6 && finalSz.width <= Self.maxCredibleMinWidth {
                learned.append((out.job.entityId, out.job.bundleId, finalSz.width))
              } else if isFinal && finalSz.width <= rect.width + 4 && finalSz.width >= 220 { cleared.append((out.job.entityId, out.job.bundleId, finalSz.width)) }
            }
            updated.append((out.job.entityId, NSRect(x: finalPos.x, y: mainScreenH - finalPos.y - finalSz.height, width: finalSz.width, height: finalSz.height)))
          }
          DispatchQueue.main.async {
            guard self.tilingGeneration == gen, self.isBorrowingActive else { return }
            for (id, r) in updated { self.parkedWindowScreenRects[id] = r }
            guard isRibbon && self.isPerimeterModeActive else { return }
            var changed = false
            for (id, bid, w) in learned where self.recordVerifiedMinWidth(entityId: id, bundleId: bid, width: w, persist: isFinal) { changed = true }
            if isFinal { for (id, bid, w) in cleared where self.healMinWidthIfNarrower(entityId: id, bundleId: bid, actualWidth: w) { changed = true } }
            if changed { onComplete?(self.tiledWindowIds, true) }
          }
        }
      }
    }
  }

  private nonisolated static func centeredQuartzOrigin(in rect: NSRect, actualSize: CGSize, mainScreenH: CGFloat) -> CGPoint {
    CGPoint(x: rect.minX + floor(max(0, rect.width - actualSize.width) * 0.5), y: mainScreenH - (rect.maxY - floor(max(0, rect.height - actualSize.height) * 0.5)))
  }

  private nonisolated static func performAXTilingBatch(
    jobs: [TileJobSpec], mainScreenH: CGFloat, activateTargetApp: Bool,
    backdropWindowNumber: Int?, stageQuartzBounds: CGRect?, isStale: @Sendable () -> Bool
  ) -> (outcomes: [TileJobOutcome], missing: [String]) {
    struct Prepared {
      let job: TileJobSpec; let t0: CFAbsoluteTime; let pid: pid_t; let winEl: AXUIElement
      let reopened: Bool; let findMs: Int; let newJournal: BorrowJournalEntry?; let initPos: CGPoint?; let initSize: CGSize?; let needsShrink: Bool
      var moved = false, p2 = false, setMs = 0, frameMs = 0, actMs = 0, allMs = 0
      var sizeBefore: CGSize?, actualPos: CGPoint?, actualSize: CGSize = .zero, desiredQ: CGPoint = .zero
      var finalPos: CGPoint = .zero, finalSz: CGSize = .zero, sizeSettable = true, sizeErr: AXError = .success
    }
    var missing: [String] = []
    func ms(_ t: CFAbsoluteTime) -> Int { Int((CFAbsoluteTimeGetCurrent() - t) * 1000) }
    if isStale() || jobs.isEmpty { return ([], missing) }

    var prepared: [Prepared] = []
    for job in jobs {
      if isStale() { return ([], missing) }
      let t0 = CFAbsoluteTimeGetCurrent(), pid = pid_t(job.pid); var reopened = false
      var found = job.cachedWin.flatMap { AXWindowGateway.size(of: $0) != nil ? $0 : nil } ?? AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle)
      if found == nil, activateTargetApp {
        reopened = true; bringAppToFrontSync(pid: pid, bundleId: job.bundleId, winEl: nil)
        usleep(StageTiming.windowReappearAfterActivateMicros); found = AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle)
      }
      guard let winEl = found else { missing.append("[\(job.entityId) 无窗口 \(AXWindowGateway.windowsDiagnostic(pid: pid))]"); continue }
      let f = AXWindowGateway.readFrame(of: winEl)
      let journal = (!job.hasJournal && (f?.width ?? 0) >= 160 && (f?.height ?? 0) >= 120)
        ? f.map { BorrowJournalEntry(entityId: job.entityId, pid: job.pid, bundleId: job.bundleId, windowTitle: job.windowTitle, x: Double($0.origin.x), y: Double($0.origin.y), width: Double($0.width), height: Double($0.height)) } : nil
      if AXWindowGateway.bool(of: winEl, attribute: kAXMinimizedAttribute as CFString) == true { AXWindowGateway.setBool(winEl, attribute: kAXMinimizedAttribute as CFString, value: false) }
      prepared.append(Prepared(job: job, t0: t0, pid: pid, winEl: winEl, reopened: reopened, findMs: ms(t0), newJournal: journal, initPos: f?.origin, initSize: f?.size, needsShrink: (f?.width ?? job.appKitRect.width) > job.appKitRect.width + 4))
    }

    func buildOutcomes(cg: [[String: Any]]?) -> [TileJobOutcome] {
      prepared.compactMap { p in
        guard p.moved else { return nil }
        let wid = (p.p2 && cg != nil) ? resolveOnScreenCGWindowId(in: cg!, pid: p.pid, preferredWindowId: p.reopened ? nil : p.job.windowId, expectedQuartzOrigin: p.finalPos) : nil
        let sz = p.p2 ? p.finalSz : (p.actualSize.width > 0 ? p.actualSize : p.job.appKitRect.size)
        let sr = p.p2 ? NSRect(x: p.finalPos.x, y: mainScreenH - p.finalPos.y - sz.height, width: sz.width, height: sz.height) : p.job.appKitRect
        let t = p.p2 ? "[\(p.job.entityId) find=\(p.findMs) set=\(p.setMs) sz=\(Int(sz.width))x\(Int(sz.height)) frame=\(p.frameMs) activate=\(p.actMs) all=\(p.allMs)]" : ""
        return TileJobOutcome(job: p.job, pid: p.pid, createdJournal: p.newJournal, sizeBefore: p.sizeBefore, finalSize: sz, finalScreenRect: sr, resolvedWinId: wid, timing: t, winRef: p.winEl, setMs: p.setMs, sizeSettable: p.sizeSettable, sizeErr: p.sizeErr, completedPhase2: p.p2)
      }
    }

    let applyWave: ([Int]) -> Void = { waveIndices in
      guard !waveIndices.isEmpty else { return }
      var pidOrder: [pid_t] = [], byPid: [pid_t: [Int]] = [:]
      for i in waveIndices { let pid = prepared[i].pid; if byPid[pid] == nil { pidOrder.append(pid) }; byPid[pid, default: []].append(i) }
      let groups = pidOrder.compactMap { byPid[$0] }, lock = NSLock()
      var patches: [(Int, Int, Int, AXWindowGateway.FrameApplyResult, CGPoint)] = []
      let runGroup: ([Int]) -> Void = { indices in
        var local: [(Int, Int, Int, AXWindowGateway.FrameApplyResult, CGPoint)] = []
        for i in indices {
          let p = prepared[i], rect = p.job.appKitRect, targetQ = CGPoint(x: rect.minX, y: mainScreenH - rect.maxY), tSet = CFAbsoluteTimeGetCurrent()
          let a = AXWindowGateway.applyFrame(of: p.winEl, pid: p.pid, position: targetQ, size: rect.size, knownPos: p.initPos, knownSize: p.initSize)
          let sz = a.actualSize ?? rect.size; var dQ = targetQ
          if !a.sizeSettable && (rect.width - sz.width > 12 || rect.height - sz.height > 12) {
            dQ = centeredQuartzOrigin(in: rect, actualSize: sz, mainScreenH: mainScreenH)
            if let pos = a.actualPos, hypot(pos.x - dQ.x, pos.y - dQ.y) > 4 { AXWindowGateway.withEnhancedUIDisabled(pid: p.pid) { AXWindowGateway.setPosition(of: p.winEl, to: dQ) } }
          }
          local.append((i, ms(tSet), ms(p.t0), a, dQ))
        }
        lock.lock(); patches.append(contentsOf: local); lock.unlock()
      }
      if groups.count > 1 { DispatchQueue.concurrentPerform(iterations: groups.count) { runGroup(groups[$0]) } } else if let only = groups.first { runGroup(only) }
      for (i, sMs, fMs, a, dQ) in patches {
        prepared[i].moved = true; prepared[i].setMs = sMs; prepared[i].frameMs = fMs; prepared[i].sizeBefore = a.sizeBefore
        prepared[i].actualPos = a.actualPos; prepared[i].actualSize = a.actualSize ?? prepared[i].job.appKitRect.size
        prepared[i].desiredQ = dQ; prepared[i].sizeSettable = a.sizeSettable; prepared[i].sizeErr = a.sizeErr
      }
    }

    if isStale() { return ([], missing) }
    if prepared.count <= 1 { applyWave(Array(prepared.indices)) } else {
      applyWave(prepared.indices.filter { prepared[$0].needsShrink })
      if isStale() { return (buildOutcomes(cg: nil), missing) }
      applyWave(prepared.indices.filter { !prepared[$0].needsShrink })
    }
    if isStale() { return (buildOutcomes(cg: nil), missing) }

    let cleanTopWids: Set<Int> = (prepared.count > 1) ? (backdropWindowNumber.map {
      windowIdsCleanlyAboveBackdropSync(backdropWindowNumber: $0, incomingWindowIds: Set(prepared.compactMap(\.job.windowId).filter { $0 > 0 }), stageQuartzBounds: stageQuartzBounds)
    } ?? []) : []
    for i in prepared.indices {
      if isStale() { break }
      let p = prepared[i], tAct = CFAbsoluteTimeGetCurrent()
      let clean = prepared.count > 1 && (p.job.windowId.map { $0 > 0 && cleanTopWids.contains($0) } ?? false)
      AXWindowGateway.setBool(p.winEl, attribute: kAXMainAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(p.winEl, kAXRaiseAction as CFString)
      if activateTargetApp && (i == prepared.count - 1 || p.reopened || !clean) {
        bringAppToFrontSync(pid: p.pid, bundleId: p.job.bundleId, winEl: p.winEl, forceActivate: p.reopened)
      }
      prepared[i].finalPos = AXWindowGateway.position(of: p.winEl) ?? p.actualPos ?? p.desiredQ
      prepared[i].finalSz = AXWindowGateway.size(of: p.winEl) ?? p.actualSize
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
    guard let url = running?.bundleURL ?? (!bundleId.isEmpty ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) : nil) else { running?.activate(); return }
    let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.addsToRecentItems = false
    if waitTimeoutMillis <= 0 { NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, e in if e != nil { running?.activate() } }; return }
    let sem = DispatchSemaphore(value: 0), ok = OSAllocatedUnfairLock(initialState: false)
    NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, e in ok.withLock { $0 = (e == nil) }; sem.signal() }
    _ = sem.wait(timeout: .now() + .milliseconds(waitTimeoutMillis))
    if !ok.withLock({ $0 }) { running?.activate() }
  }
  private nonisolated static func bringAppToFrontSync(pid: pid_t, bundleId: String, winEl: AXUIElement?, forceActivate: Bool = false) {
    let axApp = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(axApp, seconds: 1.0)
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
  func allowExplicitExternalActivation(pid: Int) {
    if let w = mainMacStageWindow() { w.ignoresMouseEvents = false; w.level = .normal }
    guard pid > 0 else { return }
    AXWindowGateway.setBool(AXUIElementCreateApplication(pid_t(pid)), attribute: kAXFrontmostAttribute as CFString, value: true)
    Self.openOrActivateApp(pid: pid_t(pid), bundleId: "", waitTimeoutMillis: 0)
  }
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
      if !toRestore.isEmpty {
        let boundedWait = min(max(0, waitTimeoutSeconds), 0.8), doneSem: DispatchSemaphore? = boundedWait > 0 ? DispatchSemaphore(value: 0) : nil
        axTilerQueue.async {
          defer { doneSem?.signal() }
          var byPid: [Int: [(entry: BorrowJournalEntry, ref: AXUIElement?)]] = [:]
          for item in toRestore { byPid[item.entry.pid, default: []].append(item) }
          let groups = Array(byPid.values)
          if groups.count > 1 { DispatchQueue.concurrentPerform(iterations: groups.count) { idx in for x in groups[idx] { Self.restoreWindow(x.entry, ref: x.ref) } } }
          else if let only = groups.first { for x in only { Self.restoreWindow(x.entry, ref: x.ref) } }
          ioQueue.sync(execute: removeIfEpoch)
        }
        if let doneSem { _ = doneSem.wait(timeout: .now() + boundedWait) }
      } else { ioQueue.async(execute: removeIfEpoch) }
    } else { journalState.lazyUndock() }
    if reactivateMacStage { NSApp.activate(ignoringOtherApps: true) }
  }
  private nonisolated static func restoreWindow(_ entry: BorrowJournalEntry, ref: AXUIElement?, positionOnly: Bool = false) {
    let pid = pid_t(entry.pid)
    guard shouldRestoreWindow(expectedBundleId: entry.bundleId, runningBundleId: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) else { return }
    guard let axWin = ref.flatMap({ AXWindowGateway.size(of: $0) != nil ? $0 : nil }) ?? AXWindowGateway.findWindow(pid: pid, windowTitle: entry.windowTitle) else { return }
    let pos = CGPoint(x: entry.x, y: entry.y)
    if positionOnly { AXWindowGateway.applyTimeout(axWin, seconds: 1.2); AXWindowGateway.withEnhancedUIDisabled(pid: pid) { AXWindowGateway.setPosition(of: axWin, to: pos) } }
    else { _ = AXWindowGateway.applyFrame(of: axWin, pid: pid, position: pos, size: CGSize(width: entry.width, height: entry.height), retryDelayMicros: 25_000, timeoutSeconds: 1.2) }
  }
  private func scheduleJournalBackupRestoreIfNeeded() {
    guard AXIsProcessTrusted() else { return }
    let paths = [journalPath, legacyJournalPath].filter { FileManager.default.fileExists(atPath: $0) }
    guard !paths.isEmpty else { return }
    axTilerQueue.async {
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
