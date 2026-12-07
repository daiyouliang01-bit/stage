@preconcurrency import ApplicationServices
import Cocoa
import CoreGraphics
import os
import SwiftUI

@MainActor
final class WindowTilingEngine: ObservableObject {
  private struct JournalEntry: Codable {
    let entityId: String
    let pid: Int
    let bundleId: String?
    let windowTitle: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
  }

  @Published var tiledEntityId: String? = nil
  @Published var parkedWindowScreenRects: [String: NSRect] = [:]

  var hasBlockingModalOrSheet: Bool = false
  var isPerimeterModeActive: Bool = false
  /// 空间模式「单击放大」正在借用窗口（见 MissionStore+Peek）
  var isSpatialPeekActive: Bool = false
  /// 有窗口正被借用（环绕舞台或空间放大）
  var isBorrowingActive: Bool { isPerimeterModeActive || isSpatialPeekActive }
  @Published var tiledWindowIds: [Int] = []
  /// 最近一次平铺的分段耗时（毫秒），供调试导出与延迟回归对比。
  private(set) var lastTileTimingReport: String = ""
  /// 窗口「借用」时拿到的 AX 引用：归还时优先用它，避免标题变化（Electron/浏览器）后按标题找错窗口。
  private var borrowedWindowRefs: [String: AXUIElement] = [:]
  /// 实测到的窗口硬性最小宽度（当前会话，按 entityId）
  private(set) var knownMinWidthByEntityId: [String: CGFloat] = [:]
  /// 经 1.1s 终检或真实缩放钳位验证后的最小宽度（按 bundleId 持久化，消除冷启动首帧重叠）
  private(set) var verifiedMinWidthByBundleId: [String: CGFloat] = [:]
  /// 合理最小宽度上界：超过此值（如 1440/1536 满屏/聚焦宽）一律视为窗口尚未响应 resize，绝不记为最小宽度。
  nonisolated static let maxCredibleMinWidth: CGFloat = 860
  /// 离开舞台槽位的窗口是否立即归还原位（默认惰性归还，保留上次舞台尺寸；退出应用、点红/黄三点键或手动全部归还时还原）。见 docs/decisions/0006。
  var returnWindowsOnLeave: Bool = false
  private var lastUndockRestoredWindows: Bool = true
  private var latestIncomingIds: Set<String> = []
  /// 改尺寸特别慢的 App（实测微信 AXSize 单次 2–3 秒）。它们离开槽位时只归还位置、保留槽位尺寸，
  /// 下次上台只需移动；原始尺寸在退出聚焦/连排时一次性归还。
  private var slowResizeEntityIds: Set<String> = []
  /// 已归还位置、但日志（原始尺寸）仍保留的窗口
  private var positionReturnedIds: Set<String> = []
  static let slowResizeThresholdMs = 800

  private let journalPath = AppPaths.recoveryJournalPath
  private let legacyJournalPath = "/tmp/macstage-viewport-journal.json"
  private var activeJournals: [String: JournalEntry] = [:]
  var activeJournalCount: Int { activeJournals.count }
  private let axTilerQueue = DispatchQueue(label: "macstage.ax.tiler", qos: .userInteractive)
  private var tilingGeneration: Int = 0
  private nonisolated let generationLock = OSAllocatedUnfairLock(initialState: 0)
  private nonisolated let pendingRestoreLock = OSAllocatedUnfairLock(initialState: 0)

  @MainActor
  @discardableResult
  private func bumpGeneration() -> Int {
    tilingGeneration &+= 1
    let gen = tilingGeneration
    generationLock.withLock { $0 = gen }
    return gen
  }

  init() {
    scheduleJournalBackupRestoreIfNeeded()
    // 清理旧版本可能持久化的污染值（例如把聚焦槽位宽 1536 / 满屏宽 1440 误存为最小宽度）
    UserDefaults.standard.removeObject(forKey: Self.legacyMinWidthDefaultsKey)
    if let saved = UserDefaults.standard.dictionary(forKey: Self.verifiedMinWidthDefaultsKey) as? [String: Double] {
      verifiedMinWidthByBundleId = saved.compactMapValues { val in
        let w = CGFloat(val)
        guard w.isFinite, w >= StageLayout.minRibbonColumnWidth, w <= Self.maxCredibleMinWidth else { return nil }
        return w
      }
    }
  }

  /// 旧版本遗留键名，仅用于启动时清理
  private static let legacyMinWidthDefaultsKey = "macstage.knownMinWidthByEntityId"
  private static let verifiedMinWidthDefaultsKey = "macstage.verifiedMinWidthByBundleId.v2"

  func clearKnownMinWidths() {
    knownMinWidthByEntityId.removeAll()
  }

  func knownMinWidth(for entity: StageEntity) -> CGFloat {
    if let w = knownMinWidthByEntityId[entity.id], w > 0 {
      return w
    }
    if !entity.bundleId.isEmpty, let w = verifiedMinWidthByBundleId[entity.bundleId], w > 0 {
      return w
    }
    return 0
  }

  private func persistVerifiedMinWidths() {
    let payload = verifiedMinWidthByBundleId.mapValues { Double($0) }
    UserDefaults.standard.set(payload, forKey: Self.verifiedMinWidthDefaultsKey)
  }

  @discardableResult
  private func recordVerifiedMinWidth(
    entityId: String,
    bundleId: String,
    width: CGFloat,
    persist: Bool
  ) -> Bool {
    guard width.isFinite,
          width >= StageLayout.minRibbonColumnWidth,
          width <= Self.maxCredibleMinWidth else { return false }
    var changed = false
    if abs((knownMinWidthByEntityId[entityId] ?? 0) - width) > 4 {
      knownMinWidthByEntityId[entityId] = width
      changed = true
    }
    if persist && !bundleId.isEmpty && abs((verifiedMinWidthByBundleId[bundleId] ?? 0) - width) > 4 {
      verifiedMinWidthByBundleId[bundleId] = width
      persistVerifiedMinWidths()
      changed = true
    }
    return changed
  }

  @discardableResult
  private func healMinWidthIfNarrower(
    entityId: String,
    bundleId: String,
    actualWidth: CGFloat
  ) -> Bool {
    guard actualWidth.isFinite, actualWidth >= 220 else { return false }
    var changed = false
    if let old = knownMinWidthByEntityId[entityId], actualWidth + 4 < old {
      knownMinWidthByEntityId.removeValue(forKey: entityId)
      changed = true
    }
    if !bundleId.isEmpty, let oldPersisted = verifiedMinWidthByBundleId[bundleId], actualWidth + 4 < oldPersisted {
      verifiedMinWidthByBundleId.removeValue(forKey: bundleId)
      persistVerifiedMinWidths()
      changed = true
    }
    return changed
  }

  func mainMacStageWindow() -> NSWindow? {
    if let w = NSApp.windows.first(where: {
      $0.isVisible && !($0 is NSPanel) && $0.identifier?.rawValue != "MacStageMainBackdrop" && $0.frame.width > 400
    }) {
      return w
    }
    return NSApp.windows.first(where: {
      !($0 is NSPanel) && $0.identifier?.rawValue != "MacStageMainBackdrop" && $0.frame.width > 400
    })
  }

  func currentMainWindowDebugState() -> (level: Int, ignoresMouse: Bool) {
    guard let win = mainMacStageWindow() else { return (0, false) }
    return (win.level.rawValue, win.ignoresMouseEvents)
  }

  private struct TileJobSpec {
    let entityId: String
    let pid: Int
    let bundleId: String
    let windowTitle: String
    let windowId: Int?
    let appKitRect: NSRect
    let hasJournal: Bool
    let cachedWin: AXUIElement?
  }

  private struct TileJobOutcome {
    let entityId: String
    let bundleId: String
    let pid: pid_t
    let createdJournal: JournalEntry?
    let sizeBefore: CGSize?
    let finalSize: CGSize
    let finalScreenRect: NSRect
    let resolvedWinId: Int?
    let timing: String
    let winRef: AXUIElement
    let setMs: Int
    let sizeSettable: Bool
    let sizeErr: AXError
  }

  /// Tiles 1, 2, or 3 real native macOS windows asynchronously on a QoS userInteractive queue without blocking @MainActor.
  func tileRealWindows(
    slots: [(entity: StageEntity, appKitRect: NSRect)],
    activeEntityId: String,
    activateTargetApp: Bool = true,
    backdropWindowNumber: Int? = nil,
    stageQuartzBounds: CGRect? = nil,
    onComplete: ((_ windowIds: [Int], _ minWidthsChanged: Bool) -> Void)? = nil
  ) {
    guard AXIsProcessTrusted() else {
      onComplete?([], false)
      return
    }
    let mainScreenH = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900.0

    let gen = bumpGeneration()
    let genLock = generationLock
    let isStale: @Sendable () -> Bool = {
      genLock.withLock { $0 } != gen
    }

    var orderedSlots = slots
    if let actIdx = orderedSlots.firstIndex(where: { $0.entity.id == activeEntityId }), orderedSlots.count > 1 {
      let item = orderedSlots.remove(at: actIdx)
      orderedSlots.append(item)
    }

    if activateTargetApp, !hasBlockingModalOrSheet,
       let activeSlot = orderedSlots.first(where: { $0.entity.id == activeEntityId }) {
      tiledEntityId = activeSlot.entity.id
    }
    let shouldActivateOnWorker = activateTargetApp && !hasBlockingModalOrSheet

    let jobs: [TileJobSpec] = orderedSlots.compactMap { (entity, rect) in
      guard rect.width >= StageLayout.minRibbonColumnWidth, rect.height >= 180 else { return nil }
      var pid = entity.pid
      if pid <= 0, let running = NSRunningApplication.runningApplications(withBundleIdentifier: entity.bundleId).first {
        pid = Int(running.processIdentifier)
      }
      guard pid > 0 else { return nil }
      // 不再用 lastTiledRectByEntityId 短路跳过改尺寸：上次「意图」不代表窗口此刻真实 frame（可能跨屏被 clamp 或异步未完成）
      return TileJobSpec(
        entityId: entity.id,
        pid: pid,
        bundleId: entity.bundleId,
        windowTitle: entity.windowTitle,
        windowId: entity.windowId,
        appKitRect: rect,
        hasJournal: activeJournals[entity.id] != nil,
        cachedWin: borrowedWindowRefs[entity.id]
      )
    }

    // 借还：本次不再占槽位的窗口，在新窗口就位后于同一后台队列归还原位（此时它在背景窗之下，用户看不到）
    let incomingIds = Set(jobs.map(\.entityId))
    latestIncomingIds = incomingIds
    let departing: [(entry: JournalEntry, ref: AXUIElement?, positionOnly: Bool)] = returnWindowsOnLeave
      ? activeJournals
        .filter { !incomingIds.contains($0.key) && !positionReturnedIds.contains($0.key) }
        .map { ($0.value, borrowedWindowRefs[$0.key], slowResizeEntityIds.contains($0.key)) }
      : []

    // Track known window IDs while AX worker completes positioning & activation before firing onComplete
    let fastIds = jobs.compactMap(\.windowId).filter { $0 > 0 }
    if !fastIds.isEmpty {
      tiledWindowIds = fastIds
    }
    let requestedAt = CFAbsoluteTimeGetCurrent()
    lastUndockRestoredWindows = false

    axTilerQueue.async { [weak self] in
      if isStale() { return }
      let queueWaitMs = Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000)
      let batch = Self.performAXTilingBatch(
        jobs: jobs,
        mainScreenH: mainScreenH,
        activateTargetApp: shouldActivateOnWorker,
        backdropWindowNumber: backdropWindowNumber,
        stageQuartzBounds: stageQuartzBounds,
        isStale: isStale
      )
      let outcomes = batch.outcomes
      DispatchQueue.main.async {
        guard let self else { return }
        let dispatchDepartingRestore = {
          guard self.isBorrowingActive, !departing.isEmpty else { return }
          let toRestore = departing.filter { item in
            !(self.tilingGeneration != gen && self.latestIncomingIds.contains(item.entry.entityId))
          }
          guard !toRestore.isEmpty else { return }
          self.axTilerQueue.async {
            for item in toRestore {
              Self.restoreWindow(item.entry, ref: item.ref, positionOnly: item.positionOnly)
            }
            DispatchQueue.main.async {
              for item in toRestore {
                let eid = item.entry.entityId
                if self.tilingGeneration != gen && self.latestIncomingIds.contains(eid) { continue }
                if item.positionOnly {
                  self.positionReturnedIds.insert(eid)
                  continue
                }
                self.activeJournals.removeValue(forKey: eid)
                self.borrowedWindowRefs.removeValue(forKey: eid)
              }
              self.persistAllJournals()
            }
          }
        }
        // 窗口已经被移动过：日志、AX 引用、最小宽度、慢改尺寸标记都是事实，与代数是否过期无关，必须先记下
        var changedJournal = false
        var minWidthsChanged = false
        for out in outcomes {
          guard self.isBorrowingActive else {
            if self.lastUndockRestoredWindows {
              // 明确请求归还或退出舞台：立刻把这次移动过的窗口归还
              if let j = out.createdJournal ?? self.activeJournals[out.entityId] {
                let ref = out.winRef
                self.axTilerQueue.async { Self.restoreWindow(j, ref: ref) }
              }
            } else {
              // 惰性退出（保留舞台尺寸）：只保存借用记录，不触发还原
              self.borrowedWindowRefs[out.entityId] = out.winRef
              if let j = out.createdJournal, self.activeJournals[out.entityId] == nil {
                self.activeJournals[out.entityId] = j
                changedJournal = true
              }
            }
            continue
          }
          self.borrowedWindowRefs[out.entityId] = out.winRef
          self.positionReturnedIds.remove(out.entityId)
          if out.setMs > Self.slowResizeThresholdMs {
            self.slowResizeEntityIds.insert(out.entityId)
          }
          // 1) 实测比旧记录更窄 → 立刻清除自愈；
          // 2) 连排下：若窗口确实响应缩小（before.width - final > 16pt）或高度已落入目标且宽度仍超标，
          //    说明碰到了真实 NSWindow.minSize，可立即学习并持久化，消除冷启动/二次切换闪烁
          if self.healMinWidthIfNarrower(
            entityId: out.entityId,
            bundleId: out.bundleId,
            actualWidth: out.finalSize.width
          ) {
            minWidthsChanged = true
          } else if jobs.count > 1,
                    out.sizeSettable,
                    out.sizeErr == .success,
                    let before = out.sizeBefore,
                    let jobRect = jobs.first(where: { $0.entityId == out.entityId })?.appKitRect,
                    out.finalSize.width > jobRect.width + 6,
                    out.finalSize.width <= Self.maxCredibleMinWidth {
            let shrankAndClamped = (before.width - out.finalSize.width > 16)
            let heightAppliedWidthClamped =
              abs(before.height - out.finalSize.height) > 12 &&
              abs(out.finalSize.height - jobRect.height) <= 24
            if shrankAndClamped || heightAppliedWidthClamped {
              if self.recordVerifiedMinWidth(
                entityId: out.entityId,
                bundleId: out.bundleId,
                width: out.finalSize.width,
                persist: true
              ) {
                minWidthsChanged = true
              }
            }
          }
          if let j = out.createdJournal, self.activeJournals[out.entityId] == nil {
            self.activeJournals[out.entityId] = j
            changedJournal = true
          }
        }
        if changedJournal {
          self.persistAllJournals()
        }
        guard self.tilingGeneration == gen, self.isBorrowingActive else {
          dispatchDepartingRestore()
          return
        }
        var finalIds: [Int] = []
        for out in outcomes {
          self.parkedWindowScreenRects[out.entityId] = out.finalScreenRect
          if let wid = out.resolvedWinId, wid > 0 {
            finalIds.append(wid)
          }
        }
        if !finalIds.isEmpty {
          self.tiledWindowIds = finalIds
        }
        let totalMs = Int((CFAbsoluteTimeGetCurrent() - requestedAt) * 1000)
        self.lastTileTimingReport = "total=\(totalMs) queue=\(queueWaitMs) jobs=\(jobs.count) " + (outcomes.map(\.timing) + batch.missing).joined(separator: " ")
        // 先完成回调并把背景窗锚定到新窗口下方（遮住旧窗），再异步归还离开舞台的旧窗口，避免背景透出旧窗归位过程
        onComplete?(finalIds.isEmpty ? fastIds : finalIds, minWidthsChanged)
        dispatchDepartingRestore()
        // 聚焦与连排都做异步 frame 收敛：把跨屏首次被旧屏 clamp 或慢 App 尚未到位的窗口拉齐到槽位；
        // 不调 AXRaise，避免压住用户刚打开的子弹窗（如微信看图窗）。
        self.settleFramesLater(
          gen: gen,
          outcomes: outcomes,
          jobs: jobs,
          mainScreenH: mainScreenH,
          isRibbon: jobs.count > 1,
          onComplete: onComplete
        )
      }
    }
  }

  /// 平铺后 0.28s 与 1.1s 复查窗口真实 frame：
  /// 1) 偏离槽位 > 8pt 时在关闭 AXEnhancedUserInterface 下补写一次（解决跨屏 clamp / Electron 异步延迟 / 微信慢 resize）；
  /// 2) 仅在 1.1s 终检确认仍比槽位小 > 12pt 时才居中（避免把还没来得及变大的窗口提前推偏出屏）；
  /// 3) 仅在连排 1.1s 终检确认重试后仍宽于槽位且 <= maxCredibleMinWidth(860pt) 时，才记入会话内最小宽度并重排。
  private func settleFramesLater(
    gen: Int,
    outcomes: [TileJobOutcome],
    jobs: [TileJobSpec],
    mainScreenH: CGFloat,
    isRibbon: Bool,
    onComplete: ((_ windowIds: [Int], _ minWidthsChanged: Bool) -> Void)?
  ) {
    struct Probe {
      let id: String
      let bundleId: String
      let pid: pid_t
      let ref: AXUIElement
      let targetRect: NSRect
      let targetQuartzPt: CGPoint
      let sizeSettable: Bool
    }
    let probes: [Probe] = outcomes.compactMap { out in
      guard let job = jobs.first(where: { $0.entityId == out.entityId }) else { return nil }
      let qPt = CGPoint(x: job.appKitRect.minX, y: mainScreenH - job.appKitRect.maxY)
      return Probe(id: out.entityId, bundleId: out.bundleId, pid: out.pid, ref: out.winRef, targetRect: job.appKitRect, targetQuartzPt: qPt, sizeSettable: out.sizeSettable)
    }
    guard !probes.isEmpty else { return }

    let runPass: (_ delay: TimeInterval, _ isFinal: Bool) -> Void = { [weak self] delay, isFinal in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.tilingGeneration == gen, self.isBorrowingActive else { return }
        let slowIds = self.slowResizeEntityIds
        self.axTilerQueue.async { [weak self] in
          guard let self else { return }
          var fastLearnedMinWidths: [(id: String, bundleId: String, width: CGFloat)] = []
          var learnedMinWidths: [(id: String, bundleId: String, width: CGFloat)] = []
          var clearedMinWidths: [(id: String, bundleId: String, width: CGFloat)] = []
          var updatedRects: [(String, CGSize, NSRect)] = []

          for p in probes {
            guard let curPos = AXWindowGateway.position(of: p.ref),
                  let curSize = AXWindowGateway.size(of: p.ref) else { continue }
            let targetSz = p.targetRect.size
            let sizeOff = p.sizeSettable && max(abs(curSize.width - targetSz.width), abs(curSize.height - targetSz.height)) > 8
            let posOff = hypot(curPos.x - p.targetQuartzPt.x, curPos.y - p.targetQuartzPt.y) > 8

            var finalPos = curPos
            var finalSz = curSize
            var appliedSizeErr: AXError = .success
            if sizeOff || posOff {
              let applied = AXWindowGateway.applyFrame(
                of: p.ref,
                pid: p.pid,
                position: p.targetQuartzPt,
                size: targetSz,
                retryDelayMicros: isFinal ? 30_000 : 25_000
              )
              finalPos = applied.actualPos ?? finalPos
              finalSz = applied.actualSize ?? finalSz
              appliedSizeErr = applied.sizeErr
            }

            if !isFinal && isRibbon && p.sizeSettable && !slowIds.contains(p.id) && appliedSizeErr == .success {
              if finalSz.width > targetSz.width + 6 && finalSz.width <= Self.maxCredibleMinWidth {
                fastLearnedMinWidths.append((p.id, p.bundleId, finalSz.width))
              }
            }

            if isFinal {
              // 仅在终检确认窗口受系统/网格/固定尺寸约束放不满槽位时居中
              if targetSz.width - finalSz.width > 12 || targetSz.height - finalSz.height > 12 {
                let cx = p.targetRect.minX + floor(max(0, targetSz.width - finalSz.width) * 0.5)
                let cTop = p.targetRect.maxY - floor(max(0, targetSz.height - finalSz.height) * 0.5)
                let centeredQ = CGPoint(x: cx, y: mainScreenH - cTop)
                if hypot(finalPos.x - centeredQ.x, finalPos.y - centeredQ.y) > 4 {
                  AXWindowGateway.withEnhancedUIDisabled(pid: p.pid) {
                    AXWindowGateway.setPosition(of: p.ref, to: centeredQ)
                  }
                  finalPos = AXWindowGateway.position(of: p.ref) ?? centeredQ
                }
              }
              if isRibbon {
                if p.sizeSettable && appliedSizeErr == .success && finalSz.width > targetSz.width + 6 && finalSz.width <= Self.maxCredibleMinWidth {
                  learnedMinWidths.append((p.id, p.bundleId, finalSz.width))
                } else if finalSz.width <= targetSz.width + 4 && finalSz.width >= 220 {
                  clearedMinWidths.append((p.id, p.bundleId, finalSz.width))
                }
              }
            }

            let appKitFinal = NSRect(
              x: finalPos.x,
              y: mainScreenH - finalPos.y - finalSz.height,
              width: finalSz.width,
              height: finalSz.height
            )
            updatedRects.append((p.id, finalSz, appKitFinal))
          }

          DispatchQueue.main.async {
            guard self.tilingGeneration == gen, self.isBorrowingActive else { return }
            for (id, _, r) in updatedRects {
              self.parkedWindowScreenRects[id] = r
            }
            guard isRibbon && self.isPerimeterModeActive else { return }
            if !isFinal {
              var fastChanged = false
              for item in fastLearnedMinWidths {
                if self.recordVerifiedMinWidth(entityId: item.id, bundleId: item.bundleId, width: item.width, persist: false) {
                  fastChanged = true
                }
              }
              if fastChanged {
                onComplete?(self.tiledWindowIds, true)
              }
              return
            }
            var changed = false
            for item in learnedMinWidths {
              if self.recordVerifiedMinWidth(entityId: item.id, bundleId: item.bundleId, width: item.width, persist: true) {
                changed = true
              }
            }
            for item in clearedMinWidths {
              if self.healMinWidthIfNarrower(entityId: item.id, bundleId: item.bundleId, actualWidth: item.width) {
                changed = true
              }
            }
            if changed {
              onComplete?(self.tiledWindowIds, true)
            }
          }
        }
      }
    }

    runPass(0.28, false)
    runPass(1.10, true)
  }

  private nonisolated static func performAXTilingBatch(
    jobs: [TileJobSpec],
    mainScreenH: CGFloat,
    activateTargetApp: Bool,
    backdropWindowNumber: Int? = nil,
    stageQuartzBounds: CGRect? = nil,
    isStale: @Sendable () -> Bool = { false }
  ) -> (outcomes: [TileJobOutcome], missing: [String]) {
    var results: [TileJobOutcome] = []
    var missing: [String] = []
    func ms(_ since: CFAbsoluteTime) -> Int { Int((CFAbsoluteTimeGetCurrent() - since) * 1000) }
    if isStale() { return (results, missing) }

    // 聚焦（单窗）直接单阶段到位激活
    if jobs.count <= 1 {
      for job in jobs {
        if isStale() { break }
        let t0 = CFAbsoluteTimeGetCurrent()
        let pid = pid_t(job.pid)
        var reopenedAfterActivate = false
        var foundWin = job.cachedWin.flatMap { AXWindowGateway.size(of: $0) != nil ? $0 : nil }
          ?? AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle)
        if foundWin == nil, activateTargetApp {
          reopenedAfterActivate = true
          bringAppToFrontSync(pid: pid, bundleId: job.bundleId, winEl: nil)
          usleep(StageTiming.windowReappearAfterActivateMicros)
          foundWin = AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle)
        }
        guard let winEl = foundWin else {
          missing.append("[\(job.entityId) 无窗口 \(AXWindowGateway.windowsDiagnostic(pid: pid))]")
          continue
        }
        let findMs = ms(t0)

        var newJournal: JournalEntry? = nil
        if !job.hasJournal {
          if let origPos = AXWindowGateway.position(of: winEl), let origSize = AXWindowGateway.size(of: winEl),
             origSize.width >= 160, origSize.height >= 120 {
            newJournal = JournalEntry(
              entityId: job.entityId,
              pid: job.pid,
              bundleId: job.bundleId,
              windowTitle: job.windowTitle,
              x: Double(origPos.x),
              y: Double(origPos.y),
              width: Double(origSize.width),
              height: Double(origSize.height)
            )
          }
        }

        if AXWindowGateway.bool(of: winEl, attribute: kAXMinimizedAttribute as CFString) == true {
          AXWindowGateway.setBool(winEl, attribute: kAXMinimizedAttribute as CFString, value: false)
        }

        let rect = job.appKitRect
        let targetQuartzPt = CGPoint(x: rect.minX, y: mainScreenH - rect.maxY)
        let targetSize = rect.size
        let tSet = CFAbsoluteTimeGetCurrent()
        let applied = AXWindowGateway.applyFrame(
          of: winEl,
          pid: pid,
          position: targetQuartzPt,
          size: targetSize
        )
        let setMs = ms(tSet)
        let actualSize = applied.actualSize ?? targetSize
        var desiredQuartzPt = targetQuartzPt
        // 仅对明确不可改尺寸的窗口立即居中；可缩放窗口留给 settleFramesLater 终检确认后再居中，避免异步未放大前把窗口推偏
        if !applied.sizeSettable && (rect.width - actualSize.width > 12 || rect.height - actualSize.height > 12) {
          let centeredX = rect.minX + floor(max(0, rect.width - actualSize.width) * 0.5)
          let centeredTop = rect.maxY - floor(max(0, rect.height - actualSize.height) * 0.5)
          desiredQuartzPt = CGPoint(x: centeredX, y: mainScreenH - centeredTop)
          if let posAfter = applied.actualPos, hypot(posAfter.x - desiredQuartzPt.x, posAfter.y - desiredQuartzPt.y) > 4 {
            AXWindowGateway.withEnhancedUIDisabled(pid: pid) {
              AXWindowGateway.setPosition(of: winEl, to: desiredQuartzPt)
            }
          }
        }

        let frameMs = ms(t0)
        let tAct = CFAbsoluteTimeGetCurrent()
        AXWindowGateway.setBool(winEl, attribute: kAXMainAttribute as CFString, value: true)
        _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
        if activateTargetApp {
          bringAppToFrontSync(
            pid: pid,
            bundleId: job.bundleId,
            winEl: winEl,
            forceActivate: reopenedAfterActivate
          )
        }

        let finalPos = AXWindowGateway.position(of: winEl) ?? desiredQuartzPt
        let finalSz = AXWindowGateway.size(of: winEl) ?? actualSize
        let screenRect = NSRect(
          x: finalPos.x,
          y: mainScreenH - finalPos.y - finalSz.height,
          width: finalSz.width,
          height: finalSz.height
        )
        let wid = resolveOnScreenCGWindowIdSync(
          pid: pid,
          preferredWindowId: reopenedAfterActivate ? nil : job.windowId,
          expectedQuartzOrigin: finalPos
        )

        results.append(
          TileJobOutcome(
            entityId: job.entityId,
            bundleId: job.bundleId,
            pid: pid,
            createdJournal: newJournal,
            sizeBefore: applied.sizeBefore,
            finalSize: finalSz,
            finalScreenRect: screenRect,
            resolvedWinId: wid,
            timing: "[\(job.entityId) find=\(findMs) set=\(setMs) sz=\(Int(finalSz.width))x\(Int(finalSz.height)) frame=\(frameMs) activate=\(ms(tAct)) all=\(ms(t0))]",
            winRef: winEl,
            setMs: setMs,
            sizeSettable: applied.sizeSettable,
            sizeErr: applied.sizeErr
          )
        )
      }
      return (results, missing)
    }

    // 连排（多窗）：两阶段平铺，先完成全部几何缩放定位（缩窄窗口优先让出空间），再统一按序置顶激活
    struct PreparedJob {
      let index: Int
      let job: TileJobSpec
      let t0: CFAbsoluteTime
      let pid: pid_t
      let winEl: AXUIElement
      let reopenedAfterActivate: Bool
      let findMs: Int
      let newJournal: JournalEntry?
      let needsShrink: Bool
      var setMs: Int = 0
      var frameMs: Int = 0
      var sizeBefore: CGSize? = nil
      var actualSize: CGSize = .zero
      var desiredQuartzPt: CGPoint = .zero
      var sizeSettable: Bool = true
      var sizeErr: AXError = .success
    }

    var prepared: [PreparedJob] = []
    for (idx, job) in jobs.enumerated() {
      if isStale() { return (results, missing) }
      let t0 = CFAbsoluteTimeGetCurrent()
      let pid = pid_t(job.pid)
      var reopenedAfterActivate = false
      var foundWin = job.cachedWin.flatMap { AXWindowGateway.size(of: $0) != nil ? $0 : nil }
        ?? AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle)
      if foundWin == nil, activateTargetApp {
        reopenedAfterActivate = true
        bringAppToFrontSync(pid: pid, bundleId: job.bundleId, winEl: nil)
        usleep(StageTiming.windowReappearAfterActivateMicros)
        foundWin = AXWindowGateway.findWindow(pid: pid, windowTitle: job.windowTitle)
      }
      guard let winEl = foundWin else {
        missing.append("[\(job.entityId) 无窗口 \(AXWindowGateway.windowsDiagnostic(pid: pid))]")
        continue
      }
      let findMs = ms(t0)

      var newJournal: JournalEntry? = nil
      if !job.hasJournal {
        if let origPos = AXWindowGateway.position(of: winEl), let origSize = AXWindowGateway.size(of: winEl),
           origSize.width >= 160, origSize.height >= 120 {
          newJournal = JournalEntry(
            entityId: job.entityId,
            pid: job.pid,
            bundleId: job.bundleId,
            windowTitle: job.windowTitle,
            x: Double(origPos.x),
            y: Double(origPos.y),
            width: Double(origSize.width),
            height: Double(origSize.height)
          )
        }
      }

      if AXWindowGateway.bool(of: winEl, attribute: kAXMinimizedAttribute as CFString) == true {
        AXWindowGateway.setBool(winEl, attribute: kAXMinimizedAttribute as CFString, value: false)
      }
      let curWidth = AXWindowGateway.size(of: winEl)?.width ?? job.appKitRect.width
      prepared.append(
        PreparedJob(
          index: idx,
          job: job,
          t0: t0,
          pid: pid,
          winEl: winEl,
          reopenedAfterActivate: reopenedAfterActivate,
          findMs: findMs,
          newJournal: newJournal,
          needsShrink: curWidth > job.appKitRect.width + 4
        )
      )
    }

    // Phase 1：先缩窄波、再扩容波；同一波内按 PID 分组，同 PID 串行、跨 PID 并行调 AX applyFrame
    struct Phase1ApplyPatch {
      let setMs: Int
      let sizeBefore: CGSize?
      let actualSize: CGSize
      let desiredQuartzPt: CGPoint
      let sizeSettable: Bool
      let sizeErr: AXError
      let frameMs: Int
    }

    let applyWave: ([Int]) -> Void = { waveIndices in
      guard !waveIndices.isEmpty else { return }
      var pidOrder: [pid_t] = []
      var byPid: [pid_t: [Int]] = [:]
      for idx in waveIndices {
        let pid = prepared[idx].pid
        if byPid[pid] == nil { pidOrder.append(pid) }
        byPid[pid, default: []].append(idx)
      }
      let groups = pidOrder.compactMap { byPid[$0] }
      let lock = NSLock()
      var patches: [(Int, Phase1ApplyPatch)] = []
      patches.reserveCapacity(waveIndices.count)

      let processGroup: ([Int]) -> Void = { groupIndices in
        var localPatches: [(Int, Phase1ApplyPatch)] = []
        localPatches.reserveCapacity(groupIndices.count)
        for i in groupIndices {
          let p = prepared[i]
          let job = p.job
          let pid = p.pid
          let winEl = p.winEl
          let rect = job.appKitRect
          let targetQuartzPt = CGPoint(x: rect.minX, y: mainScreenH - rect.maxY)
          let targetSize = rect.size
          let tSet = CFAbsoluteTimeGetCurrent()
          let applied = AXWindowGateway.applyFrame(
            of: winEl,
            pid: pid,
            position: targetQuartzPt,
            size: targetSize
          )
          let setMs = ms(tSet)
          let actualSize = applied.actualSize ?? targetSize
          var desiredQuartzPt = targetQuartzPt
          if !applied.sizeSettable && (rect.width - actualSize.width > 12 || rect.height - actualSize.height > 12) {
            let centeredX = rect.minX + floor(max(0, rect.width - actualSize.width) * 0.5)
            let centeredTop = rect.maxY - floor(max(0, rect.height - actualSize.height) * 0.5)
            desiredQuartzPt = CGPoint(x: centeredX, y: mainScreenH - centeredTop)
            if let posAfter = applied.actualPos, hypot(posAfter.x - desiredQuartzPt.x, posAfter.y - desiredQuartzPt.y) > 4 {
              AXWindowGateway.withEnhancedUIDisabled(pid: pid) {
                AXWindowGateway.setPosition(of: winEl, to: desiredQuartzPt)
              }
            }
          }
          localPatches.append((
            i,
            Phase1ApplyPatch(
              setMs: setMs,
              sizeBefore: applied.sizeBefore,
              actualSize: actualSize,
              desiredQuartzPt: desiredQuartzPt,
              sizeSettable: applied.sizeSettable,
              sizeErr: applied.sizeErr,
              frameMs: ms(p.t0)
            )
          ))
        }
        lock.lock()
        patches.append(contentsOf: localPatches)
        lock.unlock()
      }

      if groups.count > 1 {
        DispatchQueue.concurrentPerform(iterations: groups.count) { groupIdx in
          processGroup(groups[groupIdx])
        }
      } else if let only = groups.first {
        processGroup(only)
      }

      for (i, patch) in patches {
        prepared[i].setMs = patch.setMs
        prepared[i].sizeBefore = patch.sizeBefore
        prepared[i].actualSize = patch.actualSize
        prepared[i].desiredQuartzPt = patch.desiredQuartzPt
        prepared[i].sizeSettable = patch.sizeSettable
        prepared[i].sizeErr = patch.sizeErr
        prepared[i].frameMs = patch.frameMs
      }
    }

    let shrinkWave = prepared.indices.filter { prepared[$0].needsShrink }
    let growWave = prepared.indices.filter { !prepared[$0].needsShrink }
    if isStale() { return (results, missing) }
    applyWave(shrinkWave)
    if isStale() { return (results, missing) }
    applyWave(growWave)
    if isStale() { return (results, missing) }

    // Phase 2：几何已全员调整后，按原序（激活窗口在最后）统一置顶并读回最终尺寸；
    // 仅当列窗口「干净」排在背景窗之上（上方无任何离开/外部窗口）时才跳过 openApplication，防止把离开窗口夹在背景窗之上
    let incomingWids = Set(prepared.compactMap { $0.job.windowId }.filter { $0 > 0 })
    let cleanTopWids: Set<Int> = backdropWindowNumber.map {
      Self.windowIdsCleanlyAboveBackdropSync(
        backdropWindowNumber: $0,
        incomingWindowIds: incomingWids,
        stageQuartzBounds: stageQuartzBounds
      )
    } ?? []
    for (posIdx, p) in prepared.enumerated() {
      if isStale() { break }
      let tAct = CFAbsoluteTimeGetCurrent()
      let isLastActive = (posIdx == prepared.count - 1)
      let knownWid = p.job.windowId ?? 0
      let alreadyCleanAboveBackdrop = knownWid > 0 && cleanTopWids.contains(knownWid)
      let shouldBringToFront = activateTargetApp && (isLastActive || p.reopenedAfterActivate || !alreadyCleanAboveBackdrop)
      AXWindowGateway.setBool(p.winEl, attribute: kAXMainAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(p.winEl, kAXRaiseAction as CFString)
      if shouldBringToFront {
        bringAppToFrontSync(
          pid: p.pid,
          bundleId: p.job.bundleId,
          winEl: p.winEl,
          forceActivate: p.reopenedAfterActivate
        )
      }
      let finalPos = AXWindowGateway.position(of: p.winEl) ?? p.desiredQuartzPt
      let finalSz = AXWindowGateway.size(of: p.winEl) ?? p.actualSize
      let screenRect = NSRect(
        x: finalPos.x,
        y: mainScreenH - finalPos.y - finalSz.height,
        width: finalSz.width,
        height: finalSz.height
      )
      let wid = resolveOnScreenCGWindowIdSync(
        pid: p.pid,
        preferredWindowId: p.reopenedAfterActivate ? nil : p.job.windowId,
        expectedQuartzOrigin: finalPos
      )
      results.append(
        TileJobOutcome(
          entityId: p.job.entityId,
          bundleId: p.job.bundleId,
          pid: p.pid,
          createdJournal: p.newJournal,
          sizeBefore: p.sizeBefore,
          finalSize: finalSz,
          finalScreenRect: screenRect,
          resolvedWinId: wid,
          timing: "[\(p.job.entityId) find=\(p.findMs) set=\(p.setMs) sz=\(Int(finalSz.width))x\(Int(finalSz.height)) frame=\(p.frameMs) activate=\(ms(tAct)) all=\(ms(p.t0))]",
          winRef: p.winEl,
          setMs: p.setMs,
          sizeSettable: p.sizeSettable,
          sizeErr: p.sizeErr
        )
      )
    }
    return (results, missing)
  }

  private nonisolated static func windowIdsCleanlyAboveBackdropSync(
    backdropWindowNumber: Int,
    incomingWindowIds: Set<Int>,
    stageQuartzBounds: CGRect? = nil
  ) -> Set<Int> {
    guard backdropWindowNumber > 0 else { return [] }
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let infoList = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
      return []
    }
    let selfPid = Int(ProcessInfo.processInfo.processIdentifier)
    var clean: Set<Int> = []
    var seenBackdrop = false
    for info in infoList {
      guard let winNum = info[kCGWindowNumber as String] as? Int else { continue }
      if winNum == backdropWindowNumber {
        seenBackdrop = true
        break
      }
      guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
      if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
      if let ownerPid = info[kCGWindowOwnerPID as String] as? Int, ownerPid == selfPid { continue }
      if let b = info[kCGWindowBounds as String] as? [String: Any] {
        let bw = (b["Width"] as? Double) ?? 0
        let bh = (b["Height"] as? Double) ?? 0
        if bw < 50 || bh < 50 { continue }
        if !incomingWindowIds.contains(winNum), let sq = stageQuartzBounds {
          let bx = (b["X"] as? Double) ?? 0
          let by = (b["Y"] as? Double) ?? 0
          let center = CGPoint(x: bx + bw * 0.5, y: by + bh * 0.5)
          // 副屏普通窗口不影响舞台屏内窗口的 Z-order 判定
          if !sq.contains(center) { continue }
        }
      }
      if incomingWindowIds.contains(winNum) {
        clean.insert(winNum)
      } else {
        break
      }
    }
    return seenBackdrop ? clean : []
  }

  private nonisolated static func resolveOnScreenCGWindowIdSync(
    pid: pid_t,
    preferredWindowId: Int?,
    expectedQuartzOrigin: CGPoint
  ) -> Int? {
    let preferred = (preferredWindowId ?? 0) > 0 ? preferredWindowId : nil
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let infoList = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
      return preferred
    }
    var bestId: Int? = nil
    var bestDist = Double.greatestFiniteMagnitude
    var preferredOnScreen = false
    for info in infoList {
      guard let ownerPid = info[kCGWindowOwnerPID as String] as? Int,
            ownerPid == Int(pid),
            let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
            let winNum = info[kCGWindowNumber as String] as? Int,
            let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
            let bx = boundsDict["X"] as? Double,
            let by = boundsDict["Y"] as? Double,
            let bw = boundsDict["Width"] as? Double,
            let bh = boundsDict["Height"] as? Double,
            bw >= Double(StageLayout.minManageableWindowWidth),
            bh >= Double(StageLayout.minManageableWindowHeight) else {
        continue
      }
      if let preferred, winNum == preferred {
        preferredOnScreen = true
      }
      let dist = hypot(bx - Double(expectedQuartzOrigin.x), by - Double(expectedQuartzOrigin.y))
      if dist < bestDist {
        bestDist = dist
        bestId = winNum
      }
    }
    if preferredOnScreen, let preferred {
      return preferred
    }
    return bestId ?? preferred
  }

  private nonisolated static func bringAppToFrontSync(
    pid: pid_t,
    bundleId: String,
    winEl: AXUIElement?,
    forceActivate: Bool = false
  ) {
    let axApp = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(axApp, seconds: 1.0)
    // 已是前台 App：只需 AXRaise 置顶窗口，跳过 openApplication（每次约 150–350ms）
    if !forceActivate, let winEl, NSRunningApplication(processIdentifier: pid)?.isActive == true {
      AXWindowGateway.setBool(winEl, attribute: kAXMainAttribute as CFString, value: true)
      AXWindowGateway.setBool(winEl, attribute: kAXFocusedAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
      return
    }
    AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
    if let winEl {
      AXWindowGateway.setBool(winEl, attribute: kAXMainAttribute as CFString, value: true)
      AXWindowGateway.setBool(winEl, attribute: kAXFocusedAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
    }

    let resolvedURL: URL? = NSRunningApplication(processIdentifier: pid)?.bundleURL
      ?? (!bundleId.isEmpty ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) : nil)
    if let appURL = resolvedURL {
      let cfg = NSWorkspace.OpenConfiguration()
      cfg.activates = true
      cfg.addsToRecentItems = false
      let sem = DispatchSemaphore(value: 0)
      let okState = OSAllocatedUnfairLock(initialState: false)
      NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, err in
        okState.withLock { $0 = (err == nil) }
        sem.signal()
      }
      _ = sem.wait(timeout: .now() + .milliseconds(StageTiming.openApplicationTimeoutMillis))
      let ok = okState.withLock { $0 }
      if !ok, let app = NSRunningApplication(processIdentifier: pid) {
        app.activate()
      }
    } else if let app = NSRunningApplication(processIdentifier: pid) {
      app.activate()
    }

    AXWindowGateway.setBool(axApp, attribute: kAXFrontmostAttribute as CFString, value: true)
    if let winEl {
      _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
    }
    usleep(StageTiming.raiseSettleMicros)
  }

  /// Explicit user click on "切到外部原窗口": brings an external app reliably to front.
  func allowExplicitExternalActivation(pid: Int) {
    if let mainWin = mainMacStageWindow() {
      mainWin.ignoresMouseEvents = false
      mainWin.level = .normal
    }
    guard pid > 0 else { return }
    let axApp = AXUIElementCreateApplication(pid_t(pid))
    _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    let running = NSRunningApplication(processIdentifier: pid_t(pid))
    if let appURL = running?.bundleURL {
      let cfg = NSWorkspace.OpenConfiguration()
      cfg.activates = true
      cfg.addsToRecentItems = false
      NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, err in
        if err != nil {
          running?.activate()
        }
      }
    } else {
      running?.activate()
    }
  }

  func undockAndRestore(
    reactivateMacStage: Bool = true,
    restoreWindows: Bool = true,
    waitTimeoutSeconds: Double = 0
  ) {
    if let mainWin = mainMacStageWindow() {
      mainWin.ignoresMouseEvents = false
      mainWin.level = .normal
    }

    tiledEntityId = nil
    tiledWindowIds = []
    parkedWindowScreenRects.removeAll()
    // 作废进行中的平铺批次，避免它们的完成回调在退出后又改动状态
    _ = bumpGeneration()
    lastUndockRestoredWindows = restoreWindows

    if restoreWindows {
      // 归还全部借用的窗口：放到后台队列。微信等 App 处理 AXSize 要 2–3 秒，在主线程做会卡住退出动画；
      // 只有后台归还全部执行完毕才删除恢复日志；若退出前超时未完，保留日志交由下次启动后台恢复。
      let toRestore = activeJournals.map { (entry: $0.value, ref: borrowedWindowRefs[$0.key]) }
      activeJournals.removeAll()
      borrowedWindowRefs.removeAll()
      positionReturnedIds.removeAll()
      if !toRestore.isEmpty {
        let path = journalPath
        let restoreLock = pendingRestoreLock
        restoreLock.withLock { $0 += 1 }
        let doneSem: DispatchSemaphore? = waitTimeoutSeconds > 0 ? DispatchSemaphore(value: 0) : nil
        axTilerQueue.async {
          defer {
            restoreLock.withLock { $0 = max(0, $0 - 1) }
            doneSem?.signal()
          }
          for item in toRestore {
            Self.restoreWindow(item.entry, ref: item.ref)
          }
          try? FileManager.default.removeItem(atPath: path)
        }
        if let doneSem {
          _ = doneSem.wait(timeout: .now() + waitTimeoutSeconds)
        }
      } else if pendingRestoreLock.withLock({ $0 }) == 0 {
        try? FileManager.default.removeItem(atPath: journalPath)
      }
    }

    if reactivateMacStage {
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  // MARK: - AX & Journal Helpers

  /// 把借用的窗口归还到日志记录的原位置与尺寸；优先用借用时的 AX 引用，失效再按标题查找。可在任意线程调用。
  private nonisolated static func restoreWindow(_ entry: JournalEntry, ref: AXUIElement?, positionOnly: Bool = false) {
    let pid = pid_t(entry.pid)
    if let expectedBundleId = entry.bundleId, !expectedBundleId.isEmpty,
       let runningBid = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
       runningBid.caseInsensitiveCompare(expectedBundleId) != .orderedSame {
      return
    }
    let win = ref.flatMap { AXWindowGateway.size(of: $0) != nil ? $0 : nil }
      ?? AXWindowGateway.findWindow(pid: pid, windowTitle: entry.windowTitle)
    guard let axWin = win else { return }
    AXWindowGateway.applyTimeout(axWin, seconds: 1.2)
    AXWindowGateway.withEnhancedUIDisabled(pid: pid) {
      if !positionOnly {
        AXWindowGateway.setSize(of: axWin, to: CGSize(width: entry.width, height: entry.height))
      }
      AXWindowGateway.setPosition(of: axWin, to: CGPoint(x: entry.x, y: entry.y))
    }
  }

  private func scheduleJournalBackupRestoreIfNeeded() {
    guard AXIsProcessTrusted() else { return }
    let primary = journalPath
    let legacy = legacyJournalPath
    let fm = FileManager.default
    guard fm.fileExists(atPath: primary) || fm.fileExists(atPath: legacy) else { return }
    axTilerQueue.async {
      Self.restoreJournalFileIfExists(at: primary)
      Self.restoreJournalFileIfExists(at: legacy)
    }
  }

  private nonisolated static func restoreJournalFileIfExists(at path: String) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: path),
          let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
      return
    }
    if let dict = try? JSONDecoder().decode([String: JournalEntry].self, from: data) {
      for entry in dict.values {
        restoreWindow(entry, ref: nil)
      }
    } else if let entry = try? JSONDecoder().decode(JournalEntry.self, from: data) {
      restoreWindow(entry, ref: nil)
    }
    try? fm.removeItem(atPath: path)
  }

  private func persistAllJournals() {
    if activeJournals.isEmpty {
      try? FileManager.default.removeItem(atPath: journalPath)
      return
    }
    if let data = try? JSONEncoder().encode(activeJournals) {
      try? data.write(to: URL(fileURLWithPath: journalPath), options: .atomic)
    }
  }
}
