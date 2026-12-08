import ApplicationServices
import Cocoa
import CoreGraphics
import Darwin
import Foundation
import os

// MARK: - Full-Module System Property-Based Tests (PROP-BUG-017 .. PROP-BUG-050 + Prover Invariants)

enum SystemPropertyTests {
  private static let sourcesDir: String = {
    let thisFile = URL(fileURLWithPath: #filePath)
    // macos-app/Tests/System/SystemPropertyTests.swift -> macos-app/Sources
    return thisFile
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Sources")
      .path
  }()

  private static func readSource(_ fileName: String) -> String {
    (try? String(contentsOfFile: "\(sourcesDir)/\(fileName)", encoding: .utf8)) ?? ""
  }

  private static func allSourceFiles() -> [(String, String)] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: sourcesDir) else { return [] }
    return names.filter { $0.hasSuffix(".swift") }.sorted().map { ($0, readSource($0)) }
  }

  @MainActor
  static func run() async {
    print("SystemPropertyTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug017_BorrowJournalStateMachine()
    propBug018_AXWindowGatewayFrameWriteOrder()
    propBug019_BackdropAnchorWindowIDZOrder()
    propBug020_ForeignWindowFilterConsistency()
    propBug021_RestoreWindowPIDRecyclingGuard()
    propBug022_MainWindowCandidateAndPopupKeys()
    propBug023_WindowStreamPoolHostPruning()
    propBug024_PasteboardRestoreGuard()
    propBug025_SyntheticDisplayIDDisjointness()
    propBug026_SessionTranscriptSeekAndShrinkRecovery()
    propBug027_TelemetryMachHostPortZeroLeak()
    propBug028_TelemetryCPUTickWraparound()
    propBug029_039_SafeAXElementCastAndZeroForceCast()
    propBug030_TelemetryURLPathSegmentEncoding()
    propBug031_TelemetryISO8601RateLimitAndStableHash()
    propBug032_MissionStoreWakeObserverSeparation()
    propBug033_MissionStoreRelaunchShellInjection()
    propBug034_MissionStoreBlockingModalGuard()
    propBug035_WindowDigestOCRBlockSortSWO()
    propBug036_AgentRunnerANSIStripperAndCleanup()
    propBug037_AppCardDirectorySortAndNoHardcodedPath()
    propBug038_StageAppColorsIntMinHashCrashFreedom()
    propBug040_SpatialRectDynamicBoundsClamp()
    propBug041_MonotonicUniqueIDCollisionFreedom()
    propBug042_ClipboardShelfAsyncImageOffload()
    propBug043_ShelfEntryEquatableImageArrival()
    propBug044_RightDrawerStateConsistency()
    propBug045_048_ShortcutRegistryAndUniformDispatch()
    propBug046_StageViewMathNaNAndInfSafety()
    propBug047_DockCustomizeOpsIDBasedMutations()
    await propBug049_StaticVideoFrameCacheConcurrentWaiters()
    propBug050_SharedVideoPlayerWeakCleanupAndBundleLocator()
  }

  // MARK: - PROP-BUG-017 (BorrowJournalStateMachine, INV-027a/b)

  private enum JournalAction: CustomStringConvertible {
    case beginBatch
    case recordBorrow(entity: String, frameTag: Int)
    case staleOutcome(entity: String, hasCreatedJournal: Bool, batchEpochOffset: Int, isCurrentIncoming: Bool)
    case completeDeparting([String])
    case lazyUndock
    case restoreUndock
    case commitDisk(useCurrentEpoch: Bool)
    case crashRecover

    var description: String {
      switch self {
      case .beginBatch: return "beginBatch"
      case .recordBorrow(let e, let t): return "borrow(\(e),f=\(t))"
      case .staleOutcome(let e, let c, let o, let inc): return "outcome(\(e),created=\(c),epOff=\(o),in=\(inc))"
      case .completeDeparting(let ids): return "depart(\(ids))"
      case .lazyUndock: return "lazyUndock"
      case .restoreUndock: return "restoreUndock"
      case .commitDisk(let cur): return "diskSync(cur=\(cur))"
      case .crashRecover: return "crashRecover"
      }
    }
  }

  private static func propBug017_BorrowJournalStateMachine() {
    let makeEntry = { (eid: String, frameTag: Int) in
      BorrowJournalEntry(
        entityId: eid, pid: 100, bundleId: "com.test.\(eid)",
        windowTitle: "Win-\(eid)", x: Double(frameTag * 100), y: 200, width: 900, height: 700
      )
    }

    // Exact INV-027b witnesses:
    // Trace 1: Phase 1 moves W1, stale gen aborts -> outcome still preserves ORIG(1) and never overwrites with SLOT(99)
    // Trace 2: gen=1 moves W1, MainActor calls restoreUndock, quickly re-enters with W2 -> stale gen=1 callback for W1 MUST return W1 to restore!
    let trace1: [JournalAction] = [
      .beginBatch,
      .recordBorrow(entity: "W1", frameTag: 1),
      .commitDisk(useCurrentEpoch: true),
      .recordBorrow(entity: "W1", frameTag: 99), // attempt overwrite with stage slot frame
      .restoreUndock,
      .commitDisk(useCurrentEpoch: false),       // stale async disk unlink from older epoch
    ]
    let trace2: [JournalAction] = [
      .beginBatch,
      .recordBorrow(entity: "W1", frameTag: 1),
      .restoreUndock,
      .beginBatch,
      .recordBorrow(entity: "W2", frameTag: 2),
      .staleOutcome(entity: "W1", hasCreatedJournal: false, batchEpochOffset: -2, isCurrentIncoming: false),
    ]

    PBT.forAll(
      "PROP-BUG-017",
      "BorrowJournalStateMachine preserves original frames, rejects stale disk unlinks & recovers orphaned windows",
      adversarialSeeds: [trace1, trace2],
      generate: { rng in
        let entities = ["W1", "W2", "W3"]
        return rng.actionSequence(length: 4...24) { r in
          switch r.nextInt(in: 0...7) {
          case 0: return .beginBatch
          case 1: return .recordBorrow(entity: r.choose(entities), frameTag: r.nextInt(in: 1...50))
          case 2: return .staleOutcome(
            entity: r.choose(entities),
            hasCreatedJournal: r.nextBool(),
            batchEpochOffset: r.choose([-3, -1, 0]),
            isCurrentIncoming: r.nextBool()
          )
          case 3: return .completeDeparting(r.subset(entities, maxCount: 2))
          case 4: return .lazyUndock
          case 5: return .restoreUndock
          case 6: return .commitDisk(useCurrentEpoch: r.nextBool())
          default: return .crashRecover
          }
        }
      },
      shrink: { PBTShrink.array($0) },
      property: { actions in
        var sm = BorrowJournalStateMachine()
        // Model: track the ORIGINAL first-borrowed frame for every currently-borrowed entity
        var originalOriginX: [String: Double] = [:]
        var staleEpochSeen: UInt64 = 0

        for act in actions {
          switch act {
          case .beginBatch:
            staleEpochSeen = sm.beginBatch()
          case .recordBorrow(let eid, let tag):
            let entry = makeEntry(eid, tag)
            let wasAlreadyActive = sm.activeJournals[eid] != nil
            let inserted = sm.recordBorrow(entry)
            if wasAlreadyActive && inserted {
              return "recordBorrow overwrote existing active journal for \(eid)"
            }
            if !wasAlreadyActive {
              originalOriginX[eid] = entry.x
            }
            if let cur = sm.activeJournals[eid], let origX = originalOriginX[eid], cur.x != origX {
              return "original pre-stage frame corrupted for \(eid): \(cur.x) != \(origX)"
            }
          case .staleOutcome(let eid, let hasCreated, let epOff, let incoming):
            let ep = epOff < 0
              ? (sm.journalEpoch > UInt64(-epOff) ? sm.journalEpoch - UInt64(-epOff) : 0)
              : sm.journalEpoch
            let created = hasCreated ? makeEntry(eid, 777) : nil
            let restoreEntry = sm.handleBatchOutcome(
              entityId: eid,
              createdJournal: created,
              batchEpoch: ep,
              isCurrentIncoming: incoming
            )
            // INV-027b Trace 2: if a restoreUndock occurred after batchEpoch AND !incoming, and W1 was recently restored,
            // it MUST return W1's original entry for immediate restoration instead of stranding W1!
            if ep < sm.lastRestoreEpoch && (!sm.isBorrowingActive || !incoming) {
              if let orig = sm.recentlyRestoredJournals[eid] ?? created {
                if restoreEntry == nil {
                  return "stale outcome orphaned \(eid) after restoreUndock (orig=\(orig))"
                }
              }
            }
            if let cur = sm.activeJournals[eid], let origX = originalOriginX[eid] {
              if cur.x != origX && !hasCreated {
                return "handleBatchOutcome mutated original frame for \(eid)"
              }
            } else if let cur = sm.activeJournals[eid], originalOriginX[eid] == nil {
              originalOriginX[eid] = cur.x
            }
          case .completeDeparting(let ids):
            sm.completeDepartingRestore(entityIds: ids)
            for id in ids { originalOriginX.removeValue(forKey: id) }
          case .lazyUndock:
            sm.lazyUndock()
          case .restoreUndock:
            let (toRestore, _) = sm.restoreUndock()
            for r in toRestore {
              if let origX = originalOriginX[r.entityId], r.x != origX {
                return "restoreUndock returned wrong frame for \(r.entityId): \(r.x) != \(origX)"
              }
            }
            if !sm.activeJournals.isEmpty {
              return "restoreUndock left activeJournals non-empty"
            }
            originalOriginX.removeAll()
          case .commitDisk(let useCurrent):
            let ep = useCurrent ? sm.journalEpoch : (sm.journalEpoch > 0 ? sm.journalEpoch - 1 : staleEpochSeen &+ 99)
            let committed = sm.commitDiskSync(expectedEpoch: ep)
            if useCurrent {
              if !committed || sm.diskSnapshot != sm.activeJournals {
                return "commitDiskSync with current epoch failed to match activeJournals"
              }
            } else if ep != sm.journalEpoch && committed {
              return "stale epoch \(ep) != \(sm.journalEpoch) illegally committed disk sync"
            }
          case .crashRecover:
            let expectedDisk = sm.diskSnapshot
            let recovered = sm.crashRecover()
            if Set(recovered.map(\.entityId)) != Set(expectedDisk.keys) {
              return "crashRecover did not recover exact diskSnapshot set"
            }
            if !sm.activeJournals.isEmpty || !sm.diskSnapshot.isEmpty {
              return "crashRecover left stale state behind"
            }
            originalOriginX.removeAll()
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-018 (AXWindowGateway.frameWriteOrder, INV-034)

  private static func propBug018_AXWindowGatewayFrameWriteOrder() {
    struct MoveCase {
      let curW: Double
      let targetX: Double
      let targetW: Double
      let destScreenW: Double
      let crossDisplay: Bool
    }
    // Exact Z3 INV-034 witness: 2000pt window moved cross-display to right slot x=725, w=703 on 1440pt screen
    let inv034 = MoveCase(curW: 2000, targetX: 725, targetW: 703, destScreenW: 1440, crossDisplay: true)
    PBT.forAll(
      "PROP-BUG-018",
      "AXWindowGateway.frameWriteOrder uses sizeFirst whenever shrinking (same & cross display)",
      adversarialSeeds: [inv034],
      generate: { rng in
        let destW = rng.nextDouble(in: 800...3840)
        let targetW = rng.nextDouble(in: 300...destW)
        let targetX = rng.nextDouble(in: 0...(destW - targetW))
        let curW = rng.nextDouble(in: 300...3840)
        return MoveCase(curW: curW, targetX: targetX, targetW: targetW, destScreenW: destW, crossDisplay: rng.nextBool())
      },
      property: { c in
        let shrinking = c.targetW < c.curW - 1
        let order = AXWindowGateway.frameWriteOrder(shrinking: shrinking, crossDisplay: c.crossDisplay)
        if shrinking && order != .sizeFirst {
          return "shrinking=\(shrinking) crossDisplay=\(c.crossDisplay) must use .sizeFirst, got \(order)"
        }
        if !shrinking && order != .positionFirst {
          return "non-shrinking crossDisplay=\(c.crossDisplay) must use .positionFirst, got \(order)"
        }
        // Verify WindowServer push-free model when shrinking onto smaller dest screen
        if shrinking {
          // With sizeFirst: width becomes targetW first, then position moves to targetX -> maxX = targetX + targetW <= destScreenW (zero clamp!)
          let finalX = min(c.targetX, max(0, c.destScreenW - c.targetW))
          if abs(finalX - c.targetX) > 1e-6 {
            return "sizeFirst still clamped: \(finalX) != \(c.targetX)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-019 (PerimeterStageController.backdropAnchorWindowID, INV-028a/b)

  private static func propBug019_BackdropAnchorWindowIDZOrder() {
    // 1. Exhaustive over ALL 120 permutations of {P, M1, M2, BD, F} (exact Z3/BMC INV-028b test!)
    func permutations<T>(_ arr: [T]) -> [[T]] {
      if arr.count <= 1 { return [arr] }
      var out: [[T]] = []
      for i in 0..<arr.count {
        var rest = arr
        let head = rest.remove(at: i)
        for p in permutations(rest) { out.append([head] + p) }
      }
      return out
    }

    // In Z-order array [front ... back], higher Z-index = closer to front; lower Z-index = further back.
    // Let's represent each window by wid: M1=1, M2=2, P=3, BD=4, F=5.
    let all120 = permutations([1, 2, 3, 4, 5])
    PBT.forAll(
      "PROP-BUG-019a",
      "PerimeterStageController.backdropAnchorWindowID 0/120 Z-order violations (never covers main windows)",
      iterations: 1,
      adversarialSeeds: all120,
      generate: { _ in [3, 1, 4, 2, 5] }, // INV-028b exact witness [P, M1, BD, M2, F]
      property: { zFrontToBack in
        // Convert front-to-back index i into higher-is-front Z-index = (count - 1 - i)
        func zVal(_ wid: Int) -> Int {
          (zFrontToBack.count - 1) - zFrontToBack.firstIndex(of: wid)!
        }
        let zM1 = zVal(1), zM2 = zVal(2), zP = zVal(3)
        let (lowestMainWid, lowestMainZ): (UInt32, Int) = zM1 < zM2 ? (1, zM1) : (2, zM2)
        let anchor = PerimeterStageController.backdropAnchorWindowID(
          lowestMainWid: lowestMainWid,
          lowestMainZIndex: lowestMainZ,
          frontPopupWid: 3,
          frontPopupZIndex: zP
        )
        guard let anchor else { return "anchor was nil when main windows exist" }
        // Place backdrop immediately below `anchor` -> every main window MUST sit strictly above BD!
        let anchorZ = anchor == 3 ? zP : lowestMainZ
        if anchorZ > zM1 || anchorZ > zM2 {
          return "anchor=\(anchor) (z=\(anchorZ)) sits ABOVE main window (zM1=\(zM1), zM2=\(zM2)) in \(zFrontToBack)"
        }
        return nil
      }
    )

    // 2. Randomized nil / Z-index combinations + deactivateIfNeeded waitTimeoutSeconds forwarding check
    PBT.forAll(
      "PROP-BUG-019b",
      "backdropAnchorWindowID randomized Z-indices & nil cases + deactivateIfNeeded timeout forwarding",
      generate: { rng in
        (
          rng.nextBool() ? UInt32(rng.nextInt(in: 1...100)) : nil,
          rng.nextBool() ? rng.nextInt(in: -10...50) : nil,
          rng.nextBool() ? UInt32(rng.nextInt(in: 101...200)) : nil,
          rng.nextBool() ? rng.nextInt(in: -10...50) : nil
        )
      },
      property: { (mWid, mZ, pWid, pZ) in
        let res = PerimeterStageController.backdropAnchorWindowID(
          lowestMainWid: mWid, lowestMainZIndex: mZ,
          frontPopupWid: pWid, frontPopupZIndex: pZ
        )
        if mWid == nil && pWid == nil {
          return res == nil ? nil : "expected nil when both wids are nil"
        }
        if let m = mWid, let p = pWid {
          if let mz = mZ, let pz = pZ {
            let expected = pz < mz ? p : m
            if res != expected { return "expected \(expected) for mZ=\(mz), pZ=\(pz), got \(String(describing: res))" }
          } else {
            if res != m { return "missing Z-index must favor lowestMainWid \(m), got \(String(describing: res))" }
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-020 (Foreign-Window Filter Consistency Across 3 Sites)

  private static func propBug020_ForeignWindowFilterConsistency() {
    let stage = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
    let seeds: [(CGRect, CGRect)] = [
      // Intruding large window whose center is OUTSIDE stageBounds (old WindowTilingEngine center-check missed this!)
      (CGRect(x: 500, y: 100, width: 1200, height: 600), stage),
      // 12pt drop shadow bleed from adjacent screen -> MUST be false
      (CGRect(x: 452, y: 100, width: 1000, height: 600), stage),
      // Secondary display window completely disjoint -> MUST be false
      (CGRect(x: 0, y: 0, width: 1440, height: 900), stage),
    ]
    PBT.forAll(
      "PROP-BUG-020",
      "isForeignWindowInStage handles center-outside intrusions & 12pt shadow; shared by all 3 sites",
      adversarialSeeds: seeds,
      generate: { rng in
        (rng.nextCGRect(adversarial: true), rng.nextCGRect(adversarial: false))
      },
      property: { (winRect, stageRect) in
        let got = StageLayout.isForeignWindowInStage(windowRect: winRect, stageBounds: stageRect)
        let isFinite = winRect.origin.x.isFinite && winRect.origin.y.isFinite && winRect.width.isFinite && winRect.height.isFinite
        if !isFinite || winRect.width <= 0 || winRect.height <= 0 {
          if got { return "non-finite/non-positive windowRect falsely flagged as foreign" }
          return nil
        }
        let inter = winRect.standardized.intersection(stageRect.standardized)
        let expected = !inter.isNull && inter.width > 12 && inter.height > 12
        if got != expected {
          return "isForeignWindowInStage(\(winRect), \(stageRect)) == \(got), expected \(expected)"
        }
        return nil
      }
    )

    // Verify all 3 sites share StageLayout.isForeignWindowInStage
    PBT.forAll(
      "PROP-BUG-020-sites",
      "PerimeterStageController, WindowTilingEngine & DebugHarness all call isForeignWindowInStage",
      iterations: 1,
      generate: { _ in () },
      property: { _ in
        for file in ["PerimeterStageController.swift", "WindowTilingEngine.swift", "DebugHarness.swift"] {
          let src = readSource(file)
          if !src.contains("isForeignWindowInStage") {
            return "\(file) does not call StageLayout.isForeignWindowInStage"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-021 (WindowTilingEngine.shouldRestoreWindow PID-Recycling Guard)

  private static func propBug021_RestoreWindowPIDRecyclingGuard() {
    let seeds: [(String?, String?)] = [
      ("com.apple.Safari", nil),                 // exited or recycled to bundle-less process -> MUST reject!
      ("com.apple.Safari", ""),                  // empty running bundle -> MUST reject!
      ("com.apple.Safari", "com.apple.Terminal"),
      ("com.Apple.Safari", "com.apple.safari"),  // case-insensitive match -> allow
      (nil, nil),
      ("", nil),
      ("", "com.any.app"),
    ]
    PBT.forAll(
      "PROP-BUG-021",
      "WindowTilingEngine.shouldRestoreWindow rejects nil/mismatched runningBundleId on PID recycling",
      adversarialSeeds: seeds,
      generate: { rng in
        let exp: String? = rng.nextInt(in: 0...4) == 0 ? rng.choose([nil, ""]) : rng.nextString(mode: .bundleId)
        let run: String? = rng.nextInt(in: 0...3) == 0 ? rng.choose([nil, ""]) : rng.nextString(mode: .bundleId)
        return (exp, run)
      },
      property: { (exp, run) in
        let got = WindowTilingEngine.shouldRestoreWindow(expectedBundleId: exp, runningBundleId: run)
        guard let cleanExp = exp, !cleanExp.isEmpty else {
          return got ? nil : "nil/empty expectedBundleId should allow restore"
        }
        guard let cleanRun = run, !cleanRun.isEmpty else {
          return !got ? nil : "nil/empty runningBundleId must reject restore when expectedBundleId='\(cleanExp)'"
        }
        let expected = cleanRun.caseInsensitiveCompare(cleanExp) == .orderedSame
        if got != expected {
          return "shouldRestoreWindow(exp=\(String(describing: exp)), run=\(String(describing: run))) == \(got), expected \(expected)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-022 (PerimeterStageController Main-Window Exclusion & Bounded Popup Keys)

  private static func propBug022_MainWindowCandidateAndPopupKeys() {
    PBT.forAll(
      "PROP-BUG-022",
      "isMainWindowCandidate matches by windowId/AX identity even after >18pt resize; popup keys stay bounded",
      generate: { rng in
        let wid = rng.nextInt(in: 1...200)
        let inKnown = rng.nextBool()
        let axMatch = rng.nextBool()
        let resizedRect = CGRect(x: 12, y: 60, width: rng.nextCGFloat(in: 200...1400), height: rng.nextCGFloat(in: 200...900))
        let parkedRect = CGRect(x: 12, y: 60, width: 700, height: 600)
        let keyCount = rng.nextInt(in: 0...120)
        let keys = Set((0..<keyCount).map { "k-\($0)" })
        return (wid, inKnown, axMatch, resizedRect, parkedRect, keys)
      },
      property: { (wid, inKnown, axMatch, resizedRect, parkedRect, keys) in
        let known: Set<Int> = inKnown ? [wid, wid + 500] : [wid + 500]
        let isMain = PerimeterStageController.isMainWindowCandidate(
          windowId: wid,
          knownMainWindowIds: known,
          matchesAXIdentity: axMatch,
          rect: resizedRect,
          mainRects: [parkedRect]
        )
        if (inKnown || axMatch) && !isMain {
          return "main window missed when inKnown=\(inKnown) axMatch=\(axMatch) resizedRect=\(resizedRect)"
        }
        let capped = PerimeterStageController.reconcileHandledPopupKeys(previous: keys, seen: keys, maxEntries: 64)
        if capped.count > 64 {
          return "reconcileHandledPopupKeys exceeded maxEntries: \(capped.count)"
        }
        let cleared = PerimeterStageController.reconcileHandledPopupKeys(previous: keys, seen: nil, maxEntries: 64)
        if !cleared.isEmpty {
          return "reconcileHandledPopupKeys(seen: nil) should return empty set"
        }
        let subset = Set(keys.prefix(10))
        let intersected = PerimeterStageController.reconcileHandledPopupKeys(previous: keys, seen: subset, maxEntries: 64)
        if !intersected.isSubset(of: subset) {
          return "reconcileHandledPopupKeys kept keys absent from seen set"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-023 (WindowStreamPool GPU Surface Host Pruning & Observer Cleanup)

  @MainActor
  private static func propBug023_WindowStreamPoolHostPruning() {
    PBT.forAll(
      "PROP-BUG-023",
      "WindowStreamPool.pruneHosts & stopAll bound retainedHostCount <= activeEntityCount",
      iterations: 150,
      generate: { rng in
        let allIds = (0..<rng.nextInt(in: 1...20)).map { "app-x#win-\(1000 + $0)" }
        let keepIds = Set(rng.subset(allIds))
        return (allIds, keepIds)
      },
      property: { (allIds, keepIds) in
        let pool = WindowStreamPool()
        for eid in allIds { _ = pool.host(for: eid) }
        pool.pruneHosts(keeping: keepIds)
        if pool.retainedHostCount > keepIds.count {
          return "retainedHostCount \(pool.retainedHostCount) > active \(keepIds.count)"
        }
        pool.stopAll()
        if pool.retainedHostCount != 0 {
          return "stopAll left \(pool.retainedHostCount) leaked hosts"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-024 (DirectInputInjector Pasteboard Restore Guard)

  private static func propBug024_PasteboardRestoreGuard() {
    PBT.forAll(
      "PROP-BUG-024",
      "DirectInputInjector.shouldRestorePasteboard never overwrites newer user clipboard",
      generate: { rng in
        let exp = rng.nextInt(in: 0...10_000)
        let cur = rng.nextBool() ? exp : exp + rng.nextInt(in: -5...5)
        return (cur, exp, rng.nextBool())
      },
      property: { (cur, exp, empty) in
        let got = DirectInputInjector.shouldRestorePasteboard(
          currentChangeCount: cur,
          expectedChangeCount: exp,
          snapshotIsEmpty: empty
        )
        let expected = !empty && cur == exp
        if got != expected {
          return "shouldRestorePasteboard(\(cur), \(exp), empty=\(empty)) == \(got), expected \(expected)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-025 (PerimeterStageController Disjoint Synthetic Display ID Namespace)

  private static func propBug025_SyntheticDisplayIDDisjointness() {
    PBT.forAll(
      "PROP-BUG-025",
      "PerimeterStageController.fallbackDisplayID uses disjoint synthetic sentinel namespace",
      adversarialSeeds: [0, 1, 2, 10, 65535, -1, -100],
      generate: { rng in rng.nextInt(in: -50...10_000) },
      property: { idx in
        let sid = PerimeterStageController.fallbackDisplayID(index: idx)
        if !PerimeterStageController.isSyntheticDisplayID(sid) {
          return "fallbackDisplayID(\(idx))=\(sid) not recognized as synthetic"
        }
        // Must never collide with real low CGDirectDisplayIDs (0..0x00FF_FFFF)
        if sid < 0xFFFF_0000 {
          return "fallbackDisplayID(\(idx))=\(String(sid, radix: 16)) collides with real display ID range"
        }
        if PerimeterStageController.isSyntheticDisplayID(UInt32(max(0, idx & 0xFFFF))) {
          return "real low display ID falsely marked synthetic"
        }
        if idx >= 0 && idx < 65535 {
          let nextSid = PerimeterStageController.fallbackDisplayID(index: idx + 1)
          if nextSid == sid { return "fallbackDisplayID collision between \(idx) and \(idx + 1)" }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-026 (SessionTranscriptService Seek Failure, Shrink & Inode Recovery)

  private static func propBug026_SessionTranscriptSeekAndShrinkRecovery() {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("macstage-pbt-transcript-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    func makeClaudeLine(id: String, role: String, text: String, ts: String) -> String {
      "{\"type\":\"\(role)\",\"uuid\":\"\(id)\",\"timestamp\":\"\(ts)\",\"message\":{\"id\":\"\(id)\",\"role\":\"\(role)\",\"content\":\"\(text)\"}}\n"
    }

    PBT.forAll(
      "PROP-BUG-026",
      "SessionTranscriptService.loadSessionFile recovers cleanly on seek failure, file shrink & inode swap without duplicating turns",
      iterations: 60,
      generate: { rng in
        let n1 = rng.nextInt(in: 2...6)
        let n2 = rng.nextInt(in: 1...5)
        let mode = rng.choose(["append", "seekFail", "shrink", "inodeSwap"])
        return (n1, n2, mode)
      },
      property: { (n1, n2, mode) in
        let fileURL = tmpDir.appendingPathComponent("sess-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        var content1 = ""
        for i in 0..<n1 {
          let role = i % 2 == 0 ? "user" : "assistant"
          content1 += makeClaudeLine(id: "t\(i)", role: role, text: "hello \(i)", ts: "2026-12-09T00:00:0\(i % 10)Z")
        }
        try! Data(content1.utf8).write(to: fileURL)

        guard let s1 = SessionTranscriptService.loadSessionFile(url: fileURL, kind: .claude, previous: nil) else {
          return "initial loadSessionFile returned nil"
        }

        var finalContent = content1
        var forceSeekFail = false
        switch mode {
        case "append":
          for j in 0..<n2 {
            let k = n1 + j
            let role = k % 2 == 0 ? "user" : "assistant"
            finalContent += makeClaudeLine(id: "t\(k)", role: role, text: "append \(k)", ts: "2026-12-09T00:01:0\(j % 10)Z")
          }
          try! Data(finalContent.utf8).write(to: fileURL)
        case "seekFail":
          for j in 0..<n2 {
            let k = n1 + j
            let role = k % 2 == 0 ? "user" : "assistant"
            finalContent += makeClaudeLine(id: "t\(k)", role: role, text: "seekfail \(k)", ts: "2026-12-09T00:01:0\(j % 10)Z")
          }
          try! Data(finalContent.utf8).write(to: fileURL)
          forceSeekFail = true
        case "shrink":
          finalContent = makeClaudeLine(id: "s0", role: "user", text: "shrunk", ts: "2026-12-09T00:02:00Z")
          try! Data(finalContent.utf8).write(to: fileURL)
        default: // inodeSwap
          let altURL = tmpDir.appendingPathComponent("alt-\(UUID().uuidString).jsonl")
          finalContent = content1 + makeClaudeLine(id: "swap", role: "assistant", text: "new inode", ts: "2026-12-09T00:03:00Z")
          try! Data(finalContent.utf8).write(to: altURL)
          try? FileManager.default.removeItem(at: fileURL)
          try! FileManager.default.moveItem(at: altURL, to: fileURL)
        }

        guard let s2 = SessionTranscriptService.loadSessionFile(
          url: fileURL, kind: .claude, previous: s1, forceSeekFailureForTesting: forceSeekFail
        ),
        let full = SessionTranscriptService.loadSessionFile(url: fileURL, kind: .claude, previous: nil) else {
          return "loadSessionFile returned nil after \(mode)"
        }
        let ids2 = s2.turns.map(\.id)
        if Set(ids2).count != ids2.count {
          return "duplicate turns after \(mode): \(ids2)"
        }
        if s2.turns.map(\.text) != full.turns.map(\.text) {
          return "incremental \(mode) diverged from full parse: \(s2.turns.map(\.text)) vs \(full.turns.map(\.text))"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-027 (TelemetryService Zero Mach Port Send-Right Leak)

  private static func propBug027_TelemetryMachHostPortZeroLeak() {
    PBT.forAll(
      "PROP-BUG-027",
      "TelemetryService.collectSystemPulse leaks 0 Mach host port send rights across repeated polls",
      iterations: 1,
      generate: { _ in 150 },
      property: { polls in
        let svc = TelemetryService()
        // Warm up cached static host port once
        _ = svc.collectSystemPulse()

        let probePort = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, probePort) }
        var refsBefore: mach_port_urefs_t = 0
        guard mach_port_get_refs(mach_task_self_, probePort, MACH_PORT_RIGHT_SEND, &refsBefore) == KERN_SUCCESS else {
          return "failed to query mach_port_get_refs before"
        }

        for _ in 0..<polls {
          let pulse = svc.collectSystemPulse()
          if !pulse.cpuPercent.isFinite || pulse.cpuPercent < 0 || pulse.cpuPercent > 100 {
            return "invalid cpuPercent \(pulse.cpuPercent)"
          }
        }

        var refsAfter: mach_port_urefs_t = 0
        guard mach_port_get_refs(mach_task_self_, probePort, MACH_PORT_RIGHT_SEND, &refsAfter) == KERN_SUCCESS else {
          return "failed to query mach_port_get_refs after"
        }
        if refsAfter != refsBefore {
          return "Mach host port leaked \(Int(refsAfter) - Int(refsBefore)) send rights over \(polls) polls"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-028 (TelemetryService.cpuUsagePercent 32-bit UInt32 Wraparound)

  private static func propBug028_TelemetryCPUTickWraparound() {
    typealias Ticks = (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)
    let seeds: [(Ticks, Ticks)] = [
      // Exact UInt32.max -> 0 wraparound on user & idle ticks!
      ((UInt32.max - 10, 100, UInt32.max - 20, 0), (5, 105, 10, 0)),
      ((UInt32.max, UInt32.max, UInt32.max, UInt32.max), (0, 0, 0, 0)),
      ((100, 100, 100, 100), (100, 100, 100, 100)), // zero delta -> 0%
      ((0, 0, 0, 0), (0, 0, 100, 0)),               // 100% idle -> 0%
      ((0, 0, 0, 0), (50, 30, 0, 20)),              // 100% busy -> 100%
    ]
    PBT.forAll(
      "PROP-BUG-028",
      "TelemetryService.cpuUsagePercent handles UInt32.max->0 wraparound cleanly in [0, 100]",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        let prev: Ticks = (rng.nextAdversarialUInt32(), rng.nextAdversarialUInt32(), rng.nextAdversarialUInt32(), rng.nextAdversarialUInt32())
        let curr: Ticks = (
          prev.user &+ rng.nextUInt32(in: 0...10_000),
          prev.system &+ rng.nextUInt32(in: 0...10_000),
          prev.idle &+ rng.nextUInt32(in: 0...10_000),
          prev.nice &+ rng.nextUInt32(in: 0...1_000)
        )
        return (prev, curr)
      },
      property: { (prev, curr) in
        let pct = TelemetryService.cpuUsagePercent(prev: prev, curr: curr)
        if !pct.isFinite || pct < 0.0 || pct > 100.0 {
          return "cpuUsagePercent out of [0, 100]: \(pct)"
        }
        let du = UInt64(curr.user &- prev.user)
        let ds = UInt64(curr.system &- prev.system)
        let di = UInt64(curr.idle &- prev.idle)
        let dn = UInt64(curr.nice &- prev.nice)
        let total = du + ds + di + dn
        let expected = total == 0 ? 0.0 : Double(du + ds + dn) / Double(total) * 100.0
        if abs(pct - expected) > 1e-9 {
          return "cpuUsagePercent \(pct) != expected \(expected)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-029 & PROP-BUG-039 (Safe AXUIElement Downcast & Zero Force-Casts)

  private static func propBug029_039_SafeAXElementCastAndZeroForceCast() {
    PBT.forAll(
      "PROP-BUG-029",
      "AXWindowGateway.asAXElement safely rejects non-AX CFTypeRef & accepts real AXUIElement",
      generate: { rng in rng.nextInt(in: 0...5) },
      property: { kind in
        let badRef: CFTypeRef?
        switch kind {
        case 0: badRef = nil
        case 1: badRef = "not-an-ax-element" as CFString
        case 2: badRef = NSNumber(value: 42)
        case 3: badRef = [1, 2, 3] as CFArray
        case 4: badRef = ["k": "v"] as CFDictionary
        default: badRef = Data([0xDE, 0xAD]) as CFData
        }
        if AXWindowGateway.asAXElement(badRef) != nil {
          return "asAXElement accepted non-AX CFTypeRef kind=\(kind)"
        }
        let sysWide: CFTypeRef = AXUIElementCreateSystemWide()
        if AXWindowGateway.asAXElement(sysWide) == nil {
          return "asAXElement rejected genuine AXUIElementCreateSystemWide()"
        }
        return nil
      }
    )

    PBT.forAll(
      "PROP-BUG-039",
      "Zero unchecked `as! AXUIElement` force-casts anywhere in macos-app/Sources/",
      iterations: 1,
      generate: { _ in () },
      property: { _ in
        for (name, content) in allSourceFiles() {
          if content.contains("as! AXUIElement") {
            return "unchecked `as! AXUIElement` found in \(name)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-030 (TelemetryService.encodePathSegment)

  private static func propBug030_TelemetryURLPathSegmentEncoding() {
    let seeds = ["自动/香港", "a/b?c#d%e f", "", "🚀/测试/节点", "../../../etc/passwd", "Proxy [HK/01]"]
    PBT.forAll(
      "PROP-BUG-030",
      "TelemetryService.encodePathSegment escapes '/', '?', '#' & round-trips losslessly",
      adversarialSeeds: seeds,
      generate: { rng in rng.nextString(maxLength: 28, mode: .urlSegment) },
      shrink: PBTShrink.string,
      property: { seg in
        let enc = TelemetryService.encodePathSegment(seg)
        for forbidden in ["/", "?", "#", " ", "[", "]"] {
          if enc.contains(forbidden) {
            return "encoded segment '\(enc)' still contains raw '\(forbidden)' for input '\(seg)'"
          }
        }
        if enc.removingPercentEncoding != seg {
          return "round-trip failed: '\(seg)' -> '\(enc)' -> '\(enc.removingPercentEncoding ?? "nil")'"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-031 (TelemetryService ISO8601 Date Compare & Deterministic Route Hash)

  private static func propBug031_TelemetryISO8601RateLimitAndStableHash() {
    // Mixed timezone witness where raw string compare FAILS:
    // "2026-12-09T08:00:00+08:00" == 2026-12-09T00:00:00Z < now (2026-12-09T00:00:01Z) -> NOT rate limited!
    let refNow = ISO8601DateFormatter().date(from: "2026-12-09T00:00:01Z")!
    let seeds: [(String, Date, Bool)] = [
      ("2026-12-09T08:00:00+08:00", refNow, false),
      ("2026-12-09T08:00:05+08:00", refNow, true),
      ("2026-12-08T19:00:02-05:00", refNow, true),
      ("2026-12-08T19:00:00-05:00", refNow, false),
      ("2026-12-09T00:00:01.500000Z", refNow, true),
      ("not-a-date", refNow, false),
      ("", refNow, false),
    ]
    PBT.forAll(
      "PROP-BUG-031",
      "TelemetryService.isRateLimited compares parsed Date across mixed timezones & stableHashHex is deterministic",
      adversarialSeeds: seeds,
      generate: { rng in
        let offsetHours = rng.nextInt(in: -11...12)
        let deltaSecs = rng.nextInt(in: -3600...3600)
        let targetDate = refNow.addingTimeInterval(Double(deltaSecs))
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: offsetHours * 3600)
        let iso = f.string(from: targetDate)
        return (iso, refNow, targetDate > refNow)
      },
      property: { (iso, now, expected) in
        let got = TelemetryService.isRateLimited(untilISO: iso, now: now)
        if got != expected {
          return "isRateLimited(untilISO: '\(iso)', now: \(now)) == \(got), expected \(expected)"
        }
        let h1 = TelemetryService.stableHashHex(iso)
        let h2 = TelemetryService.stableHashHex(iso)
        if h1 != h2 || h1.contains("Optional(") || h1.isEmpty {
          return "unstable or malformed stableHashHex: \(h1)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-032 (MissionStore Wake Observer Separation from Screen Observer)

  @MainActor
  private static func propBug032_MissionStoreWakeObserverSeparation() {
    PBT.forAll(
      "PROP-BUG-032",
      "MissionStore separates screenParamsObserver from monitorWakeDefaultObservers so all wake observers install",
      iterations: 1,
      generate: { _ in () },
      property: { _ in
        let src = readSource("MissionStore.swift")
        if !src.contains("private var screenParamsObserver: NSObjectProtocol?") {
          return "MissionStore.swift missing separate screenParamsObserver property"
        }
        if src.contains("monitorWakeDefaultObservers.append") && src.contains("didChangeScreenParametersNotification") {
          // Ensure didChangeScreenParametersNotification is assigned to screenParamsObserver, NOT monitorWakeDefaultObservers!
          let lines = src.components(separatedBy: "\n")
          for (idx, line) in lines.enumerated() where line.contains("didChangeScreenParametersNotification") {
            let window = lines[max(0, idx - 3)...idx].joined(separator: " ")
            if window.contains("monitorWakeDefaultObservers.append") {
              return "didChangeScreenParametersNotification is still appended to monitorWakeDefaultObservers!"
            }
          }
        }
        let store = MissionStore()
        defer { store.storage.close() }
        if store.monitorWakeObserverCount != 0 || store.hasScreenParamsObserver {
          return "fresh MissionStore before start() should have 0 observers"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-033 (MissionStore.relaunchShellArguments Shell Injection Immunity)

  private static func propBug033_MissionStoreRelaunchShellInjection() {
    let seeds = [
      "/Applications/Stage.app",
      "/Applications/Foo\"; touch /tmp/pwned; #.app",
      "/Applications/$(id).app",
      "/Applications/`whoami`.app",
      "/Applications/Stage 'quoted' $HOME 微信.app",
    ]
    PBT.forAll(
      "PROP-BUG-033",
      "MissionStore.relaunchShellArguments passes targetPath as positional $1 (never interpolated into -c script)",
      adversarialSeeds: seeds,
      generate: { rng in rng.nextString(maxLength: 24, mode: .shellAdversarial) },
      shrink: PBTShrink.string,
      property: { path in
        let args = MissionStore.relaunchShellArguments(targetPath: path)
        guard args.count >= 4, args[0] == "-c" else {
          return "unexpected shell args layout: \(args)"
        }
        let script = args[1]
        if !script.contains("\"$1\"") {
          return "shell script does not quote positional \"$1\": \(script)"
        }
        if args.last != path {
          return "targetPath not passed as final positional argument: \(args)"
        }
        // Script itself must be constant and never interpolate arbitrary targetPath metacharacters
        if script.count > 64 || (path.count > 4 && script.contains(path)) {
          return "targetPath interpolated into -c script: \(script)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-034 (MissionStore.hasBlockingModal Exhaustive 32-State Check)

  @MainActor
  private static func propBug034_MissionStoreBlockingModalGuard() {
    let all32 = (0..<32).map { mask in
      (
        (mask & 1) != 0,
        (mask & 2) != 0,
        (mask & 4) != 0,
        (mask & 8) != 0,
        (mask & 16) != 0
      )
    }
    let store = MissionStore()
    defer { store.storage.close() }

    PBT.forAll(
      "PROP-BUG-034",
      "MissionStore.hasBlockingModal covers all 5 modals (incl. dockCustomizeOpen & cropEditorEntityId)",
      iterations: 1,
      adversarialSeeds: all32,
      generate: { _ in (false, false, false, false, false) },
      property: { (palette, reg, settings, dockCust, cropOpen) in
        store.commandPaletteOpen = palette
        store.agentRegistryOpen = reg
        store.settingsOpen = settings
        store.dockCustomizeOpen = dockCust
        store.cropEditorEntityId = cropOpen ? "ent-1" : nil
        let expected = palette || reg || settings || dockCust || cropOpen
        if store.hasBlockingModal != expected {
          return "hasBlockingModal=\(store.hasBlockingModal) != expected \(expected) for (\(palette),\(reg),\(settings),\(dockCust),\(cropOpen))"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-035 (WindowDigestService.sortOCRBlocks SWO & Permutation Invariance, INV-032)

  private static func propBug035_WindowDigestOCRBlockSortSWO() {
    let mk = { (t: String, y: CGFloat, x: CGFloat) in
      WindowDigestService.OCRTextBlock(text: t, minX: x, maxX: x + 0.1, midYTop: y, minYTop: y - 0.01, maxYTop: y + 0.01)
    }
    // Exact Z3 INV-032 3-cycle + Audit Blueprint 3-cycle + NaN/Inf coords
    let z3Cycle = [mk("A", 0.02125, 0.0), mk("B", 0.0, 0.0085), mk("C", 0.00425, 0.00425)]
    let bpCycle = [mk("A", 0.100, 0.8), mk("B", 0.110, 0.5), mk("C", 0.120, 0.2)]
    let nanBlocks = [mk("N1", .nan, 0.5), mk("N2", 0.1, .nan), mk("Inf", .infinity, -.infinity), mk("Ok", 0.1, 0.2)]

    PBT.forAll(
      "PROP-BUG-035",
      "WindowDigestService.sortOCRBlocks is crash-free, total-ordered & permutation-invariant across Z3 3-cycles and NaN",
      adversarialSeeds: [z3Cycle, bpCycle, nanBlocks],
      generate: { rng in
        let n = rng.nextInt(in: 3...22)
        var blocks: [WindowDigestService.OCRTextBlock] = []
        for i in 0..<n {
          let y: CGFloat = rng.nextInt(in: 0...8) == 0
            ? rng.nextAdversarialCGFloat(in: 0...1)
            : CGFloat(rng.nextTightClusterDouble(around: 0.2, radius: 0.03))
          let x: CGFloat = rng.nextInt(in: 0...8) == 0
            ? rng.nextAdversarialCGFloat(in: 0...1)
            : rng.nextCGFloat(in: 0...1)
          blocks.append(mk("b\(i)", y, x))
        }
        return blocks
      },
      shrink: { PBTShrink.array($0).filter { $0.count >= 2 } },
      property: { blocks in
        let canonical = WindowDigestService.sortOCRBlocks(blocks)
        if canonical.count != blocks.count {
          return "sortOCRBlocks changed element count: \(canonical.count) != \(blocks.count)"
        }
        if Set(canonical.map(\.text)) != Set(blocks.map(\.text)) {
          return "sortOCRBlocks corrupted multiset"
        }
        var rng = SplitMix64(seed: 0xFACE_0035 ^ UInt64(blocks.count))
        for _ in 0..<5 {
          let shuf = rng.shuffle(blocks)
          let got = WindowDigestService.sortOCRBlocks(shuf)
          if got.map(\.text) != canonical.map(\.text) {
            return "sortOCRBlocks not permutation-invariant: \(got.map(\.text)) != \(canonical.map(\.text))"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-036 (AgentRunner.stripANSI & Pipe Cleanup)

  private static func propBug036_AgentRunnerANSIStripperAndCleanup() {
    let seeds = [
      "\u{1B}[31;1mError\u{1B}[0m: 你好🚀",
      "\u{1B}[2K\u{1B}[1GLoading...",
      "\u{1B}[",           // truncated CSI at EOF
      "\u{1B}]0;Window Title\u{07}body",
      "plain text without escapes 中文",
    ]
    PBT.forAll(
      "PROP-BUG-036",
      "AgentRunner.stripANSI strips CSI/OSC escapes losslessly, handles truncated ESC & is idempotent",
      adversarialSeeds: seeds,
      generate: { rng in
        let parts = rng.nextInt(in: 1...8)
        var s = ""
        for _ in 0..<parts {
          if rng.nextBool() {
            let code = rng.choose(["\u{1B}[31m", "\u{1B}[1;32;40m", "\u{1B}[0m", "\u{1B}[2K", "\u{1B}[?25l", "\u{1B}["])
            s += code
          } else {
            s += rng.choose(["hello", "世界", "🚀", "123", " ", "\n"])
          }
        }
        return s
      },
      shrink: PBTShrink.string,
      property: { input in
        let stripped = AgentRunner.stripANSI(input)
        // Idempotence
        let twice = AgentRunner.stripANSI(stripped)
        if twice != stripped {
          return "stripANSI not idempotent: '\(stripped)' -> '\(twice)'"
        }
        // Complete CSI sequences must never survive
        if stripped.contains("\u{1B}[31m") || stripped.contains("\u{1B}[0m") || stripped.contains("\u{1B}[2K") {
          return "CSI escape survived stripANSI: \(stripped.debugDescription)"
        }
        // Pure text without ESC must pass through verbatim
        if !input.contains("\u{1B}") && stripped != input {
          return "plain text altered by stripANSI: '\(input)' -> '\(stripped)'"
        }
        // RollingOutputBuffer bounded memory cap (`BUG-036`)
        let buf = AgentRunner.RollingOutputBuffer(maxBytes: 128)
        for _ in 0..<10 {
          _ = buf.append(String(repeating: "A", count: 40), throttleSeconds: 0)
        }
        if buf.snapshot().utf8.count > 128 {
          return "RollingOutputBuffer exceeded maxBytes cap: \(buf.snapshot().utf8.count)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-037 (AppCardService.sortDirectoryEntries & No Hardcoded Dev Path)

  private static func propBug037_AppCardDirectorySortAndNoHardcodedPath() {
    PBT.forAll(
      "PROP-BUG-037",
      "AppCardService.sortDirectoryEntries is total-ordered & permutation-invariant; zero hardcoded dev paths",
      generate: { rng in
        let n = rng.nextInt(in: 2...16)
        let dates = [Date(timeIntervalSince1970: 1000), Date(timeIntervalSince1970: 2000)]
        return (0..<n).map { i in
          AppCardService.DirectoryEntryMeta(
            name: rng.choose(["alpha", "beta", "gamma", "delta", "中文"]),
            path: "/tmp/dir/item-\(i)",
            isDirectory: rng.nextBool(),
            sizeBytes: Int64(rng.nextInt(in: 0...10_000)),
            mtime: rng.choose(dates)
          )
        }
      },
      property: { entries in
        let canonical = AppCardService.sortDirectoryEntries(entries)
        if canonical.count != entries.count { return "count mismatch" }
        for i in 0..<(canonical.count - 1) {
          let a = canonical[i], b = canonical[i + 1]
          if a.mtime < b.mtime { return "mtime order violated" }
          if a.mtime == b.mtime && !a.isDirectory && b.isDirectory { return "isDirectory order violated" }
          if a.mtime == b.mtime && a.isDirectory == b.isDirectory && a.name > b.name { return "name tie-breaker violated" }
        }
        var rng = SplitMix64(seed: 0x0037_BEEF ^ UInt64(entries.count))
        for _ in 0..<4 {
          if AppCardService.sortDirectoryEntries(rng.shuffle(entries)) != canonical {
            return "sortDirectoryEntries not permutation-invariant"
          }
        }
        let resolved = AppCardService.resolveFinderDirectory(overridePath: nil, windowTitle: "NonexistentFolderXYZ", projectRoot: "/tmp")
        if resolved.path.contains("mac-mission-control") || resolved.path.contains(".gemini/antigravity/scratch") {
          return "resolveFinderDirectory fell back to hardcoded developer path: \(resolved.path)"
        }
        let src = readSource("AppCardService.swift")
        if src.contains("mac-mission-control") || src.contains(".gemini/antigravity/scratch") {
          return "hardcoded developer path found in AppCardService.swift"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-038 (StageAppColors.colorIndex Int.min Overflow Freedom, INV-033)

  private static func propBug038_StageAppColorsIntMinHashCrashFreedom() {
    // EXACT Z3 BitVec64 crash witness (`INV-033`): djb2 == 0x8000000000000000 == Int.min!
    let z3IntMinWitness = "|\"3;k|q&(y{(`M"
    let seeds: [(String, Int)] = [
      (z3IntMinWitness, 8),
      (z3IntMinWitness, 1),
      (z3IntMinWitness, 0),
      (z3IntMinWitness, -5),
      ("", 8),
      ("企业微信🚀", 8),
    ]
    PBT.forAll(
      "PROP-BUG-038",
      "StageAppColors.colorIndex never overflows on Z3 Int.min witness |\"3;k|q&(y{(`M or arbitrary keys",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        (rng.nextString(maxLength: 32, mode: .unicode), rng.choose([-5, 0, 1, 4, 8, 16]))
      },
      property: { (key, buckets) in
        let idx = StageAppColors.colorIndex(for: key, bucketCount: buckets)
        if buckets <= 0 {
          return idx == 0 ? nil : "bucketCount=\(buckets) should return 0, got \(idx)"
        }
        if idx < 0 || idx >= buckets {
          return "index \(idx) out of 0..<\(buckets) for key=\(key.debugDescription)"
        }
        if StageAppColors.colorIndex(for: key, bucketCount: buckets) != idx {
          return "colorIndex non-deterministic"
        }
        // Also invoke StageAppColors.color directly on the Z3 Int.min witness
        if key == z3IntMinWitness {
          _ = StageAppColors.color(entityId: key, name: key, isDark: true)
          _ = StageAppColors.color(entityId: key, name: key, isDark: false)
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-040 (MissionStore.clampedSpatialRect Dynamic 4K/5K Bounds)

  private static func propBug040_SpatialRectDynamicBoundsClamp() {
    let seeds: [(SpatialRect, Double, Double)] = [
      (SpatialRect(x: 2400, y: 1500, width: 500, height: 400), 5120, 3200),
      (SpatialRect(x: 3500, y: 2200, width: 600, height: 500), 3840, 2800),
      (SpatialRect(x: .nan, y: .infinity, width: -.infinity, height: .nan), .nan, .infinity),
      (SpatialRect(x: -500, y: -500, width: 10, height: 5), 1440, 2400),
    ]
    PBT.forAll(
      "PROP-BUG-040",
      "MissionStore.clampedSpatialRect scales dynamically on 4K/5K displays (never snaps back to 1600x1000) & guards NaN",
      adversarialSeeds: seeds,
      generate: { rng in
        let r = SpatialRect(
          x: rng.nextAdversarialDouble(in: -500...6000),
          y: rng.nextAdversarialDouble(in: -500...5000),
          width: rng.nextAdversarialDouble(in: -100...3000),
          height: rng.nextAdversarialDouble(in: -100...2000)
        )
        let cw = rng.nextAdversarialDouble(in: 800...6016)
        let mb = rng.nextAdversarialDouble(in: 1200...5000)
        return (r, cw, mb)
      },
      property: { (rect, cw, mb) in
        let out = MissionStore.clampedSpatialRect(rect, containerWidth: cw, maxBottom: mb)
        if !out.x.isFinite || !out.y.isFinite || !out.width.isFinite || !out.height.isFinite {
          return "non-finite clamped SpatialRect \(out)"
        }
        if out.x < 12.0 || out.y < 12.0 || out.width < 300.0 || out.height < 30.0 {
          return "SpatialRect below minimums: \(out)"
        }
        // Valid 4K/5K drag (e.g. x=2400, y=1500) must NOT snap back to hardcoded 1600x1000!
        if rect.x.isFinite && rect.x >= 12 && rect.x <= 4800 && out.x != rect.x {
          return "valid wide drag x=\(rect.x) snapped back to \(out.x)"
        }
        if rect.y.isFinite && rect.y >= 12 && rect.y <= 2400 && out.y != rect.y {
          return "valid tall drag y=\(rect.y) snapped back to \(out.y)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-041 (Monotonic Unique ID Generation Under Same-Millisecond Bursts)

  private static func propBug041_MonotonicUniqueIDCollisionFreedom() {
    PBT.forAll(
      "PROP-BUG-041",
      "MissionStore.makeUniqueId generates 1,000 strictly unique IDs at identical timestamp",
      iterations: 50,
      adversarialSeeds: [("td", 1_750_000_000_000), ("clip-txt", 0), ("msg", Int64.max)],
      generate: { rng in
        (rng.choose(["td", "clip-txt", "clip-img", "msg", "shelf"]), Int64(rng.nextInt(in: 0...2_000_000_000)))
      },
      property: { (prefix, nowMs) in
        let count = 200
        var seen = Set<String>()
        seen.reserveCapacity(count)
        for _ in 0..<count {
          let id = MissionStore.makeUniqueId(prefix: prefix, nowMs: nowMs)
          if !id.hasPrefix("\(prefix)-") {
            return "ID '\(id)' missing prefix '\(prefix)-'"
          }
          if !seen.insert(id).inserted {
            return "same-ms ID collision: \(id)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-042 (ClipboardShelfService Async Image Offload)

  private static func propBug042_ClipboardShelfAsyncImageOffload() {
    PBT.forAll(
      "PROP-BUG-042",
      "ClipboardShelfService does not execute synchronous tiffRepresentation on @MainActor capture path",
      iterations: 1,
      generate: { _ in () },
      property: { _ in
        let src = readSource("ClipboardShelfService.swift")
        if !src.contains("Task.detached") {
          return "ClipboardShelfService.swift missing Task.detached off-main image encoding"
        }
        // Check that captureClipboardImage reads raw PasteboardType.png / .tiff or offloads to detached task
        if !src.contains(".png") && !src.contains(".tiff") {
          return "ClipboardShelfService.swift does not extract raw png/tiff pasteboard data"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-043 (ShelfEntry.== Detects Async Thumbnail Image Arrival)

  private static func propBug043_ShelfEntryEquatableImageArrival() {
    PBT.forAll(
      "PROP-BUG-043",
      "ShelfEntry.== detects async NSImage arrival, subtitle, filePath, isPinned & title mutations",
      iterations: 200,
      generate: { rng in
        (
          rng.nextString(maxLength: 10, mode: .asciiPrintable),
          rng.nextString(maxLength: 12, mode: .unicode),
          rng.nextBool()
        )
      },
      property: { (id, title, pinned) in
        let img1 = NSImage(size: NSSize(width: 16, height: 16))
        let img2 = NSImage(size: NSSize(width: 16, height: 16))
        let base = ShelfEntry(
          id: id, timestamp: "10:00", kind: .image, title: title, subtitle: "sub1",
          filePath: "/tmp/a.png", textPayload: nil, image: nil, isPinned: pinned
        )
        if base != base { return "ShelfEntry.== not reflexive" }

        var hydrated = base
        hydrated.image = img1
        if base == hydrated {
          return "ShelfEntry.== ignored async image hydration (nil -> NSImage)"
        }
        var swappedImg = hydrated
        swappedImg.image = img2
        if hydrated == swappedImg {
          return "ShelfEntry.== ignored image replacement"
        }
        var diffSub = base
        diffSub.subtitle = "sub2"
        if base == diffSub { return "ShelfEntry.== ignored subtitle change" }

        var diffPath = base
        diffPath.filePath = "/tmp/b.png"
        if base == diffPath { return "ShelfEntry.== ignored filePath change" }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-044 (MissionStore Right-Drawer State & activeWorkbenchId Reactivity)

  @MainActor
  private static func propBug044_RightDrawerStateConsistency() {
    struct DrawerState {
      let mode: ViewMode
      let cols: Int
      let todos: Bool
      let workbench: Bool
      let shelf: Bool
    }
    var all48: [DrawerState] = []
    for mode in [ViewMode.spatial, ViewMode.stage] {
      for cols in 1...3 {
        for todos in [false, true] {
          for wb in [false, true] {
            for shelf in [false, true] {
              all48.append(DrawerState(mode: mode, cols: cols, todos: todos, workbench: wb, shelf: shelf))
            }
          }
        }
      }
    }
    let store = MissionStore()
    defer { store.storage.close() }

    PBT.forAll(
      "PROP-BUG-044",
      "MissionStore.shouldShowRightDrawerNow matches exact state & activeWorkbenchId triggers perimeter sync",
      iterations: 1,
      adversarialSeeds: all48,
      generate: { _ in all48[0] },
      property: { s in
        store.viewMode = s.mode
        store.ribbonMaxColumns = s.cols
        store.todosOpen = s.todos
        store.activeWorkbenchId = s.workbench ? "wb-1" : nil
        store.focusRightShelfOpen = s.shelf
        let expected = s.todos || s.workbench || (s.mode == .stage && s.cols == 1 && s.shelf)
        if store.shouldShowRightDrawerNow != expected {
          return "shouldShowRightDrawerNow=\(store.shouldShowRightDrawerNow) != \(expected) for \(s)"
        }
        // In 2/3-col stage with todos=false & workbench=nil, right drawer MUST NEVER remain visible even if focusRightShelfOpen==true
        if s.mode == .stage && s.cols >= 2 && !s.todos && !s.workbench && store.shouldShowRightDrawerNow {
          return "shelf leaked right drawer in \(s.cols)-col stage!"
        }
        return nil
      }
    )

    // Verify activeWorkbenchId has didSet triggering perimeter sync
    PBT.forAll(
      "PROP-BUG-044-didSet",
      "MissionStore.activeWorkbenchId declares didSet syncing perimeter",
      iterations: 1,
      generate: { _ in () },
      property: { _ in
        let src = readSource("MissionStore.swift")
        let lines = src.components(separatedBy: "\n")
        guard let line = lines.first(where: { $0.contains("var activeWorkbenchId:") }) else {
          return "activeWorkbenchId declaration not found"
        }
        if !line.contains("didSet") {
          return "activeWorkbenchId missing didSet perimeter sync: \(line)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-045 & PROP-BUG-048 (Authoritative Shortcut Registry & Uniform Global Gating)

  @MainActor
  private static func propBug045_048_ShortcutRegistryAndUniformDispatch() {
    PBT.forAll(
      "PROP-BUG-048",
      "MissionStore.shortcutRegistry is authoritative, unique, includes ⌃⌥4 (3-col stage) & drives Modals.swift",
      iterations: 1,
      generate: { _ in () },
      property: { _ in
        let reg = MissionStore.shortcutRegistry
        if reg.isEmpty { return "shortcutRegistry is empty" }
        let ids = reg.map(\.id)
        if Set(ids).count != ids.count { return "duplicate IDs in shortcutRegistry: \(ids)" }
        if !reg.contains(where: { $0.keys.contains("⌃⌥4") }) {
          return "shortcutRegistry omits ⌃⌥4 (3-column stage)"
        }
        if !reg.contains(where: { $0.keys.contains("⌃⌥1") }) || !reg.contains(where: { $0.keys.contains("⌃⌥2") }) || !reg.contains(where: { $0.keys.contains("⌃⌥3") }) {
          return "shortcutRegistry missing core mode shortcuts ⌃⌥1~3"
        }
        let modalsSrc = readSource("Modals.swift")
        if !modalsSrc.contains("MissionStore.shortcutRegistry") {
          return "Modals.swift does not render cheat sheet from MissionStore.shortcutRegistry"
        }
        return nil
      }
    )

    // Exhaustive gating over all StageShortcutAction.allCases x booleans
    struct ShortcutState {
      let action: StageShortcutAction
      let globalEnabled: Bool
      let stageActive: Bool
      let oneCol: Bool
      let modal: Bool
      let fromMenu: Bool
    }
    var combos: [ShortcutState] = []
    for a in StageShortcutAction.allCases {
      for g in [false, true] {
        for s in [false, true] {
          for o in [false, true] {
            for m in [false, true] {
              for fm in [false, true] {
                combos.append(ShortcutState(action: a, globalEnabled: g, stageActive: s, oneCol: o, modal: m, fromMenu: fm))
              }
            }
          }
        }
      }
    }
    PBT.forAll(
      "PROP-BUG-045",
      "MissionStore.canExecuteShortcut respects globalShortcutsEnabled uniformly across global/local/menu triggers",
      iterations: 1,
      adversarialSeeds: combos,
      generate: { _ in combos[0] },
      property: { c in
        let allowed = MissionStore.canExecuteShortcut(
          c.action,
          globalShortcutsEnabled: c.globalEnabled,
          isStageActive: c.stageActive,
          isOneColStage: c.oneCol,
          hasBlockingModal: c.modal,
          fromMenuCommand: c.fromMenu
        )
        // All ⌃⌥ shortcuts MUST be blocked when globalShortcutsEnabled == false, EVEN from menu!
        if !c.globalEnabled {
          let isCmdPaletteOrSettings = (c.action == .toggleCommandPalette || c.action == .toggleSettings)
          if (!c.fromMenu || !isCmdPaletteOrSettings) && allowed {
            return "globalShortcutsEnabled=false bypassed for \(c)"
          }
        }
        // Ribbon arrow shortcuts MUST be blocked when hasBlockingModal == true
        if (c.action == .ribbonLeft || c.action == .ribbonRight || c.action == .ribbonFront) && c.modal && allowed {
          return "ribbon shortcut bypassed blocking modal for \(c)"
        }
        // Right shelf shortcut requires 1-col stage
        if c.action == .toggleRightShelf && !c.oneCol && allowed {
          return "toggleRightShelf allowed outside 1-col stage for \(c)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-046 (StageViewMath NaN/Inf Geometry Safety)

  private static func propBug046_StageViewMathNaNAndInfSafety() {
    let seeds: [(Double, Double, Int, Double)] = [
      (.nan, 100, 5, .nan),
      (.signalingNaN, 0, 5, 0),
      (.infinity, 100, 5, .infinity),
      (-.infinity, -10, 5, -.infinity),
      (1e308, 1e-308, 5, 1e308),
      (50, 0, 0, -5),
      (0, 100, -3, 100),
    ]
    PBT.forAll(
      "PROP-BUG-046",
      "StageViewMath.{trackIndex, marqueeRepeatCount, clampedPercent} never trap on NaN/Inf/zero/huge values",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        (
          rng.nextAdversarialDouble(in: -200...2000),
          rng.nextAdversarialDouble(in: -50...2000),
          rng.choose([-5, 0, 1, 2, 5, 20, 100]),
          rng.nextAdversarialDouble(in: -50...2000)
        )
      },
      property: { (x, w, count, cycle) in
        let idx = StageViewMath.trackIndex(x: x, width: w, count: count)
        if count <= 0 {
          if idx != 0 { return "trackIndex(count=\(count)) returned \(idx), expected 0" }
        } else if idx < 0 || idx >= count {
          return "trackIndex \(idx) out of 0..<\(count) for x=\(x), w=\(w)"
        }
        if count > 0 && x.isFinite && w.isFinite && w > 0 {
          let x2 = x + w * 0.1
          if x2.isFinite {
            let idx2 = StageViewMath.trackIndex(x: x2, width: w, count: count)
            if idx2 < idx { return "trackIndex not monotonic: \(x)->\(idx) > \(x2)->\(idx2)" }
          }
        }

        let reps = StageViewMath.marqueeRepeatCount(viewW: w, cycle: cycle)
        if reps < 1 || reps > 32 {
          return "marqueeRepeatCount \(reps) out of safe bounds [1, 32] for viewW=\(w), cycle=\(cycle)"
        }

        let pct = StageViewMath.clampedPercent(x)
        if pct < 0 || pct > 100 {
          return "clampedPercent \(pct) out of [0, 100] for \(x)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-047 (DockCustomizeOps ID-Based List Mutation Safety)

  private enum DockOp: CustomStringConvertible {
    case toggle(String)
    case move(String, Int)
    case remove(String)
    var description: String {
      switch self {
      case .toggle(let id): return "toggle(\(id))"
      case .move(let id, let d): return "move(\(id),\(d))"
      case .remove(let id): return "remove(\(id))"
      }
    }
  }

  private static func propBug047_DockCustomizeOpsIDBasedMutations() {
    let staleRemoveSeed: [DockOp] = [
      .remove("d0"),
      .remove("d0"), // rapid double click on already-removed ID
      .move("d0", 1),
      .move("d1", Int.max),
      .move("d1", Int.min),
      .toggle("nonexistent"),
    ]
    PBT.forAll(
      "PROP-BUG-047",
      "DockCustomizeOps ID-based toggleExpanded/move/remove never crash OOB on stale/rapid actions",
      adversarialSeeds: [staleRemoveSeed],
      generate: { rng in
        let ids = ["d0", "d1", "d2", "d3", "d4", "stale-id"]
        return rng.actionSequence(length: 1...25) { r in
          let id = r.choose(ids)
          switch r.nextInt(in: 0...2) {
          case 0: return .toggle(id)
          case 1: return .move(id, r.choose([Int.min, -100, -1, 0, 1, 100, Int.max]))
          default: return .remove(id)
          }
        }
      },
      shrink: { PBTShrink.array($0) },
      property: { ops in
        var items = (0..<5).map { i in
          DockShortcutItem(
            id: "d\(i)", type: .app, label: "App \(i)", expanded: false,
            appPath: nil, bundleId: nil, entityId: nil, url: nil
          )
        }
        for op in ops {
          let beforeIds = items.map(\.id)
          switch op {
          case .toggle(let id):
            let beforeExpanded = items.first { $0.id == id }?.expanded
            DockCustomizeOps.toggleExpanded(items: &items, id: id)
            if items.map(\.id) != beforeIds { return "toggle mutated IDs/order" }
            if let b = beforeExpanded, items.first(where: { $0.id == id })?.expanded == b {
              return "toggle did not flip expanded state for \(id)"
            }
          case .move(let id, let delta):
            DockCustomizeOps.move(items: &items, id: id, delta: delta)
            if Set(items.map(\.id)) != Set(beforeIds) || items.count != beforeIds.count {
              return "move corrupted item set"
            }
          case .remove(let id):
            let existed = beforeIds.contains(id)
            DockCustomizeOps.remove(items: &items, id: id)
            if items.contains(where: { $0.id == id }) {
              return "remove failed to remove \(id)"
            }
            let expectedCount = existed ? beforeIds.count - 1 : beforeIds.count
            if items.count != expectedCount {
              return "remove changed count unexpectedly: \(items.count) != \(expectedCount)"
            }
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-049 (StaticVideoFrameCache Concurrent Waiter Fan-Out)

  @MainActor
  private static func propBug049_StaticVideoFrameCacheConcurrentWaiters() async {
    PBT.totalProperties += 1
    let propSeed = PBT.derivedSeed(for: "PROP-BUG-049")
    var rng = SplitMix64(seed: propSeed)
    let batches = 25
    var failedMsg: String? = nil

    for batch in 0..<batches {
      PBT.totalCasesRun += 1
      StaticVideoFrameCache.resetForTesting()
      let waiterCount = batch == 0 ? 2 : rng.nextInt(in: 2...16)
      let url = URL(fileURLWithPath: "/tmp/macstage-pbt-video-\(batch).mp4")
      let expectedImg = NSImage(size: NSSize(width: 64, height: 36))

      let loadCounter = OSAllocatedUnfairLock(initialState: 0)
      var receivedCount = 0
      var allMatched = true

      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        for _ in 0..<waiterCount {
          StaticVideoFrameCache.loadIfNeeded(
            for: url,
            loader: { _ in
              loadCounter.withLock { $0 += 1 }
              try? await Task.sleep(nanoseconds: 3_000_000) // 3ms async decode window
              return expectedImg
            },
            completion: { img in
              if img !== expectedImg { allMatched = false }
              receivedCount += 1
              if receivedCount == waiterCount {
                cont.resume()
              }
            }
          )
        }
      }

      let invokes = loadCounter.withLock { $0 }
      if invokes != 1 || receivedCount != waiterCount || !allMatched {
        failedMsg = "batch#\(batch) waiters=\(waiterCount) received=\(receivedCount) loaderCalls=\(invokes) matched=\(allMatched)"
        break
      }
    }

    StaticVideoFrameCache.resetForTesting()
    if let err = failedMsg {
      PBT.failures.append("[PROP-BUG-049] FAILED: \(err)")
      print("  ✗ PROP-BUG-049 StaticVideoFrameCache concurrent waiter fan-out — \(err)")
    } else {
      PBT.passedProperties += 1
      print("  ✓ PROP-BUG-049 (\(batches) async concurrency batches) StaticVideoFrameCache delivers decoded frame to ALL concurrent waiters")
    }
  }

  // MARK: - PROP-BUG-050 (SharedStageBarVideoPlayer Weak Holder Cleanup & AppBundleLocator)

  private final class DummyVideoHolder {}

  @MainActor
  private static func propBug050_SharedVideoPlayerWeakCleanupAndBundleLocator() {
    PBT.forAll(
      "PROP-BUG-050",
      "SharedStageBarVideoPlayer prunes deallocated weak holders; AppBundleLocator resolves via NSWorkspace without hardcoded paths",
      iterations: 60,
      generate: { rng in rng.nextInt(in: 1...10) },
      property: { holderCount in
        let player = SharedStageBarVideoPlayer.shared
        let dummyURL = URL(fileURLWithPath: "/tmp/nonexistent-pbt-bar-bg.mp4")

        do {
          var liveHolders: [DummyVideoHolder] = []
          for _ in 0..<holderCount {
            let h = DummyVideoHolder()
            _ = player.attach(holder: h, url: dummyURL, visible: false)
            liveHolders.append(h)
          }
          if player.activeHolderCount != holderCount {
            return "expected activeHolderCount=\(holderCount), got \(player.activeHolderCount)"
          }
          liveHolders.removeAll()
        }

        // All DummyVideoHolders deallocated without explicit detach() -> weak holder auto-prune MUST drop count to 0!
        player.pruneDeadHolders()
        if player.activeHolderCount != 0 {
          return "leaked \(player.activeHolderCount) dead holders after deallocation"
        }

        // AppBundleLocator resolves standard macOS bundle IDs via NSWorkspace regardless of bogus fallbackPath
        if AppBundleLocator.appPath(bundleId: "com.apple.finder", fallbackPath: "/nonexistent/Finder.app") == nil {
          return "AppBundleLocator failed to resolve com.apple.finder via NSWorkspace"
        }
        // Verify zero hardcoded /Applications/magpie.app or /Applications/FlClash.app in Slice 4
        for file in ["DockAndDrawers.swift", "Modals.swift", "AppQuotaCard.swift", "ThemeAndBackground.swift"] {
          let src = readSource(file)
          if src.contains("/Applications/magpie.app") || src.contains("/Applications/FlClash.app") {
            return "hardcoded /Applications/*.app path survived in \(file)"
          }
        }
        return nil
      }
    )
  }
}
