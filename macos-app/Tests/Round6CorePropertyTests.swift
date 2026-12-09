import CoreGraphics
import Foundation

// MARK: - Round 6 Pure Core Shrinking Property-Based Tests (PROP-BUG-119 .. PROP-BUG-128)

enum Round6CorePropertyTests {
  private static let repoRoot: String = {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .path
  }()

  private static func readRepoFile(_ relPath: String) -> String {
    (try? String(contentsOfFile: "\(repoRoot)/\(relPath)", encoding: .utf8)) ?? ""
  }

  static func run() {
    print("Round6CorePropertyTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug119_MonotonicBackdropPreTileNeverHoistsAboveTargets()
    propBug120_MonotonicBackdropReconcileRaiseBeforeAnchor()
    propBug121Slot_SlotReservationStoreTTLRollbackBindAndCap()
    propBug123_PanelFrameDiffCacheAndFadeGuardNoRedundantOrStaleHide()
    propBug124Coalescer_ActivationCoalescerBurstLatestNoStarvationAndRollback()
    propBug126Equiv_StageEntityVisualEquivalenceStrictRelationAndDriftImmunity()
    propBug127_SnapshotCachePolicyTTLWriteInvalidationAndClockRollback()
    propBug128_EntityMergerIncrementalBitExactEquivalenceAndShortCircuit()
  }

  // MARK: - PROP-BUG-119 (MonotonicBackdropPolicy.preTileAction & 0 orderFrontRegardless on backdrop)

  private struct PreTileCase: CustomStringConvertible {
    let entering: Bool
    let backdropVisible: Bool
    let hasSurvivingTargets: Bool
    let hasPendingTargets: Bool
    let mainWindowId: CGWindowID?
    let lowestVisibleTargetId: CGWindowID?

    var description: String {
      "enter=\(entering) vis=\(backdropVisible) surv=\(hasSurvivingTargets) pend=\(hasPendingTargets) main=\(String(describing: mainWindowId)) low=\(String(describing: lowestVisibleTargetId))"
    }
  }

  private static func propBug119_MonotonicBackdropPreTileNeverHoistsAboveTargets() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")

    // Exhaustive adversarial seeds covering all 16 boolean states x {nil, 0, valid}
    var seeds: [PreTileCase] = []
    for enter in [false, true] {
      for vis in [false, true] {
        for surv in [false, true] {
          for pend in [false, true] {
            seeds.append(PreTileCase(
              entering: enter, backdropVisible: vis,
              hasSurvivingTargets: surv, hasPendingTargets: pend,
              mainWindowId: enter ? 101 : nil,
              lowestVisibleTargetId: surv ? 202 : nil
            ))
          }
        }
      }
    }
    // Zero / UInt32.max boundary IDs
    seeds.append(PreTileCase(entering: true, backdropVisible: false, hasSurvivingTargets: true, hasPendingTargets: true, mainWindowId: 0, lowestVisibleTargetId: 0))
    seeds.append(PreTileCase(entering: false, backdropVisible: false, hasSurvivingTargets: true, hasPendingTargets: false, mainWindowId: 0, lowestVisibleTargetId: 0))
    seeds.append(PreTileCase(entering: false, backdropVisible: false, hasSurvivingTargets: false, hasPendingTargets: false, mainWindowId: nil, lowestVisibleTargetId: 500))
    seeds.append(PreTileCase(entering: false, backdropVisible: true, hasSurvivingTargets: false, hasPendingTargets: false, mainWindowId: nil, lowestVisibleTargetId: nil))
    seeds.append(PreTileCase(entering: false, backdropVisible: false, hasSurvivingTargets: false, hasPendingTargets: true, mainWindowId: 77, lowestVisibleTargetId: UInt32.max))

    PBT.forAll(
      "PROP-BUG-119",
      "MonotonicBackdropPolicy.preTileAction never hoists backdrop when surviving/pending targets exist, safely orders back/keeps when empty, and PerimeterStageController has 0 backdrop orderFrontRegardless calls",
      adversarialSeeds: seeds,
      generate: { rng in
        let makeWid: (inout SplitMix64) -> CGWindowID? = { r in
          switch r.nextInt(in: 0...4) {
          case 0: return nil
          case 1: return 0
          case 2: return 1
          case 3: return UInt32.max
          default: return r.nextUInt32(in: 1...500_000)
          }
        }
        return PreTileCase(
          entering: rng.nextBool(),
          backdropVisible: rng.nextBool(),
          hasSurvivingTargets: rng.nextBool(),
          hasPendingTargets: rng.nextBool(),
          mainWindowId: makeWid(&rng),
          lowestVisibleTargetId: makeWid(&rng)
        )
      },
      shrink: { c in
        var out: [PreTileCase] = []
        if c.mainWindowId != nil {
          out.append(PreTileCase(entering: c.entering, backdropVisible: c.backdropVisible, hasSurvivingTargets: c.hasSurvivingTargets, hasPendingTargets: c.hasPendingTargets, mainWindowId: nil, lowestVisibleTargetId: c.lowestVisibleTargetId))
        }
        if c.lowestVisibleTargetId != nil {
          out.append(PreTileCase(entering: c.entering, backdropVisible: c.backdropVisible, hasSurvivingTargets: c.hasSurvivingTargets, hasPendingTargets: c.hasPendingTargets, mainWindowId: c.mainWindowId, lowestVisibleTargetId: nil))
        }
        if c.entering {
          out.append(PreTileCase(entering: false, backdropVisible: c.backdropVisible, hasSurvivingTargets: c.hasSurvivingTargets, hasPendingTargets: c.hasPendingTargets, mainWindowId: c.mainWindowId, lowestVisibleTargetId: c.lowestVisibleTargetId))
        }
        return out
      },
      property: { c in
        let act = MonotonicBackdropPolicy.preTileAction(
          entering: c.entering,
          backdropVisible: c.backdropVisible,
          hasSurvivingTargets: c.hasSurvivingTargets,
          hasPendingTargets: c.hasPendingTargets,
          mainWindowId: c.mainWindowId,
          lowestVisibleTargetId: c.lowestVisibleTargetId
        )

        // 1. Must never emit invalid anchorBelowWindow(0)
        if case .anchorBelowWindow(let w) = act, w == 0 {
          return "BUG-119 regression: preTileAction returned invalid .anchorBelowWindow(0) for \(c)"
        }

        // 2. Exact policy verification: never preemptively hoists backdrop
        let validMain: CGWindowID? = c.mainWindowId.flatMap { $0 > 0 ? $0 : nil }
        let validLow: CGWindowID? = c.lowestVisibleTargetId.flatMap { $0 > 0 ? $0 : nil }

        let expected: BackdropTransitionAction
        if c.entering, let m = validMain {
          expected = .anchorBelowWindow(m)
        } else if c.hasSurvivingTargets || c.hasPendingTargets {
          if c.backdropVisible {
            expected = .keepCurrent
          } else if let low = validLow {
            expected = .anchorBelowWindow(low)
          } else {
            expected = .orderBackSafely
          }
        } else if let m = validMain {
          expected = .anchorBelowWindow(m)
        } else {
          expected = c.backdropVisible ? .keepCurrent : .orderBackSafely
        }

        if act != expected {
          return "BUG-119 regression: preTileAction(\(c)) == \(act), expected \(expected)"
        }

        // 3. When targets exist (non-entering), backdrop MUST NEVER anchor below an unrelated mainWindowId or hoist
        if !c.entering && (c.hasSurvivingTargets || c.hasPendingTargets) {
          switch act {
          case .keepCurrent, .orderBackSafely:
            break
          case .anchorBelowWindow(let w):
            if w != validLow {
              return "BUG-119 regression: anchored below \(w) instead of lowestVisibleTargetId \(String(describing: validLow))"
            }
          case .deferUntilTargetsRaised:
            return "BUG-119 regression: preTileAction returned unexpected .deferUntilTargetsRaised"
          }
        }

        // 4. When no targets & no valid main window exist, must return .orderBackSafely or .keepCurrent
        if !c.hasSurvivingTargets && !c.hasPendingTargets && validMain == nil {
          if act != .orderBackSafely && act != .keepCurrent {
            return "BUG-119 regression: empty-target preTileAction returned \(act)"
          }
        }

        // 5. Strict source gate: ZERO backdropWindow?.orderFrontRegardless() / bd.orderFrontRegardless() in PerimeterStageController.swift
        if perimSrc.isEmpty {
          return "BUG-119 setup failure: could not read PerimeterStageController.swift"
        }
        let forbiddenTokens = [
          "backdropWindow?.orderFrontRegardless(",
          "backdropWindow.orderFrontRegardless(",
          "bd.orderFrontRegardless(",
          "bd?.orderFrontRegardless(",
        ]
        for tok in forbiddenTokens {
          if perimSrc.contains(tok) {
            return "BUG-119 SOURCE REDLINE VIOLATION: forbidden '\(tok)' found in PerimeterStageController.swift!"
          }
        }
        if !perimSrc.contains("MonotonicBackdropPolicy.preTileAction(") {
          return "BUG-119 regression: PerimeterStageController.swift missing MonotonicBackdropPolicy.preTileAction("
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-120 (MonotonicBackdropPolicy.reconcileAction & postRaiseAnchorAction Raise-Before-Anchor)

  private struct ReconcileCase: CustomStringConvertible {
    let backdropVisible: Bool
    let anyTargetBelowBackdrop: Bool
    let anyForeignAboveBackdrop: Bool
    let allTargetsPresent: Bool
    let lowestProtectedWindowId: CGWindowID?
    let allProtectedAboveForeign: Bool
    let targetIds: [Int]
    let foreignIds: [Int]
    let hostedIds: [Int]
    let stackPermutationSeed: UInt64

    var description: String {
      "vis=\(backdropVisible) below=\(anyTargetBelowBackdrop) fAbove=\(anyForeignAboveBackdrop) allPres=\(allTargetsPresent) low=\(String(describing: lowestProtectedWindowId)) aboveF=\(allProtectedAboveForeign)"
    }
  }

  private static func propBug120_MonotonicBackdropReconcileRaiseBeforeAnchor() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")

    var seeds: [ReconcileCase] = []
    // Cover all 32 boolean combinations with valid low=501 and also nil/0 buried cases
    for vis in [false, true] {
      for below in [false, true] {
        for fAbove in [false, true] {
          for allPres in [false, true] {
            for aboveF in [false, true] {
              seeds.append(ReconcileCase(
                backdropVisible: vis, anyTargetBelowBackdrop: below, anyForeignAboveBackdrop: fAbove,
                allTargetsPresent: allPres, lowestProtectedWindowId: 501, allProtectedAboveForeign: aboveF,
                targetIds: [501, 502], foreignIds: [801], hostedIds: [601], stackPermutationSeed: 1
              ))
            }
          }
        }
      }
    }
    seeds.append(ReconcileCase(
      backdropVisible: true, anyTargetBelowBackdrop: true, anyForeignAboveBackdrop: true,
      allTargetsPresent: false, lowestProtectedWindowId: nil, allProtectedAboveForeign: false,
      targetIds: [501], foreignIds: [801, 802], hostedIds: [], stackPermutationSeed: 2
    ))
    seeds.append(ReconcileCase(
      backdropVisible: true, anyTargetBelowBackdrop: true, anyForeignAboveBackdrop: true,
      allTargetsPresent: false, lowestProtectedWindowId: 0, allProtectedAboveForeign: false,
      targetIds: [501, 502, 503], foreignIds: [801], hostedIds: [601], stackPermutationSeed: 3
    ))

    PBT.forAll(
      "PROP-BUG-120",
      "MonotonicBackdropPolicy.reconcileAction & postRaiseAnchorAction enforce Raise-Before-Anchor: frame-0 unbury when target is behind backdrop, defer-until-raised on foreign intrusion, monotonic post-raise anchor with 0 blackout frames",
      adversarialSeeds: seeds,
      generate: { rng in
        let low: CGWindowID?
        switch rng.nextInt(in: 0...4) {
        case 0: low = nil
        case 1: low = 0
        case 2: low = UInt32.max
        default: low = rng.nextUInt32(in: 1...100_000)
        }
        let tCount = rng.nextInt(in: 1...3)
        let fCount = rng.nextInt(in: 0...3)
        let hCount = rng.nextInt(in: 0...2)
        return ReconcileCase(
          backdropVisible: rng.nextBool(),
          anyTargetBelowBackdrop: rng.nextBool(),
          anyForeignAboveBackdrop: rng.nextBool(),
          allTargetsPresent: rng.nextBool(),
          lowestProtectedWindowId: low,
          allProtectedAboveForeign: rng.nextBool(),
          targetIds: (0..<tCount).map { 1000 + $0 },
          foreignIds: (0..<fCount).map { 2000 + $0 },
          hostedIds: (0..<hCount).map { 3000 + $0 },
          stackPermutationSeed: rng.next()
        )
      },
      shrink: { c in
        var out: [ReconcileCase] = []
        if c.lowestProtectedWindowId != nil {
          out.append(ReconcileCase(
            backdropVisible: c.backdropVisible, anyTargetBelowBackdrop: c.anyTargetBelowBackdrop,
            anyForeignAboveBackdrop: c.anyForeignAboveBackdrop, allTargetsPresent: c.allTargetsPresent,
            lowestProtectedWindowId: nil, allProtectedAboveForeign: c.allProtectedAboveForeign,
            targetIds: c.targetIds, foreignIds: c.foreignIds, hostedIds: c.hostedIds,
            stackPermutationSeed: c.stackPermutationSeed
          ))
        }
        if c.targetIds.count > 1 {
          out.append(ReconcileCase(
            backdropVisible: c.backdropVisible, anyTargetBelowBackdrop: c.anyTargetBelowBackdrop,
            anyForeignAboveBackdrop: c.anyForeignAboveBackdrop, allTargetsPresent: c.allTargetsPresent,
            lowestProtectedWindowId: c.lowestProtectedWindowId, allProtectedAboveForeign: c.allProtectedAboveForeign,
            targetIds: [c.targetIds[0]], foreignIds: c.foreignIds, hostedIds: c.hostedIds,
            stackPermutationSeed: c.stackPermutationSeed
          ))
        }
        return out
      },
      property: { c in
        let act = MonotonicBackdropPolicy.reconcileAction(
          backdropVisible: c.backdropVisible,
          anyTargetBelowBackdrop: c.anyTargetBelowBackdrop,
          anyForeignAboveBackdrop: c.anyForeignAboveBackdrop,
          allTargetsPresent: c.allTargetsPresent,
          lowestProtectedWindowId: c.lowestProtectedWindowId,
          allProtectedAboveForeign: c.allProtectedAboveForeign
        )
        let validLow: CGWindowID? = c.lowestProtectedWindowId.flatMap { $0 > 0 ? $0 : nil }

        // 1. Clean steady state MUST return .keepCurrent (0 OS ops, idempotent)
        if c.backdropVisible && !c.anyTargetBelowBackdrop && !c.anyForeignAboveBackdrop && c.allTargetsPresent {
          if act != .keepCurrent {
            return "BUG-120 regression: clean steady state returned \(act) instead of .keepCurrent"
          }
        }

        // 2. Frame-0 unbury invariant: whenever any target is buried below backdrop, MUST immediately move backdrop below target or order back!
        if c.anyTargetBelowBackdrop {
          let expectedUnbury: BackdropTransitionAction = validLow.map { .anchorBelowWindow($0) } ?? .orderBackSafely
          if act != expectedUnbury {
            return "BUG-120 regression: buried target did NOT unbury on frame 0: got \(act), expected \(expectedUnbury) for \(c)"
          }
        }

        // 3. Raise-Before-Anchor: when backdrop is visible, targets are NOT buried, and foreign is above / targets not yet above foreign, MUST defer until raised (never hoist first!)
        if c.backdropVisible && !c.anyTargetBelowBackdrop && !(c.allTargetsPresent && c.allProtectedAboveForeign && validLow != nil) && (c.anyForeignAboveBackdrop || !c.allTargetsPresent) {
          if act != .deferUntilTargetsRaised {
            return "BUG-120 regression: reconcileAction did not defer until targets raised: got \(act) for \(c)"
          }
        }

        // 4. postRaiseAnchorAction strictly anchors below valid low or orders back safely
        let post = MonotonicBackdropPolicy.postRaiseAnchorAction(lowestProtectedWindowId: c.lowestProtectedWindowId)
        let expectedPost: BackdropTransitionAction = validLow.map { .anchorBelowWindow($0) } ?? .orderBackSafely
        if post != expectedPost {
          return "BUG-120 regression: postRaiseAnchorAction(\(String(describing: c.lowestProtectedWindowId))) == \(post), expected \(expectedPost)"
        }

        // 5. End-to-end Z-order stack simulation: random initial permutation -> frame-0 reconcile -> raise protected -> postRaiseAnchorAction => 0 buried frames & final steady state == .noOp!
        let bdWid = 9000
        let stageRect = CGRect(x: 0, y: 44, width: 1440, height: 812)
        var rng = SplitMix64(seed: c.stackPermutationSeed)
        var stackIds = rng.shuffle(c.targetIds + c.hostedIds + c.foreignIds + [bdWid])
        let protectedSet = Set(c.targetIds + c.hostedIds)

        func applyAction(_ a: BackdropTransitionAction, to stack: inout [Int]) {
          switch a {
          case .keepCurrent, .deferUntilTargetsRaised:
            break
          case .anchorBelowWindow(let anchor):
            stack.removeAll { $0 == bdWid }
            if let idx = stack.firstIndex(of: Int(anchor)) {
              stack.insert(bdWid, at: idx + 1)
            } else {
              stack.append(bdWid)
            }
          case .orderBackSafely:
            stack.removeAll { $0 == bdWid }
            stack.append(bdWid)
          }
        }

        // Frame 0: check if any protected window is buried below bdWid
        let bdIdx0 = stackIds.firstIndex(of: bdWid) ?? stackIds.count
        let anyBuried0 = stackIds.enumerated().contains { $0.offset > bdIdx0 && protectedSet.contains($0.element) }
        let lowestProt0 = stackIds.last { protectedSet.contains($0) }.map { CGWindowID($0) }
        let step0 = MonotonicBackdropPolicy.reconcileAction(
          backdropVisible: true,
          anyTargetBelowBackdrop: anyBuried0,
          anyForeignAboveBackdrop: true,
          allTargetsPresent: false,
          lowestProtectedWindowId: lowestProt0,
          allProtectedAboveForeign: false
        )
        applyAction(step0, to: &stackIds)

        // After Frame 0, NO protected window may remain below backdrop!
        let bdIdxAfter0 = stackIds.firstIndex(of: bdWid) ?? stackIds.count
        if stackIds.enumerated().contains(where: { $0.offset > bdIdxAfter0 && protectedSet.contains($0.element) }) {
          return "BUG-120 simulation failure: protected window remained buried after frame-0 reconcile (stack=\(stackIds))"
        }

        // Step 1 (Raise): raise all hosted + target windows to top (never moving backdrop above them)
        let toRaise = c.hostedIds + c.targetIds
        stackIds.removeAll { protectedSet.contains($0) }
        stackIds.insert(contentsOf: toRaise, at: 0)
        let bdIdxAfterRaise = stackIds.firstIndex(of: bdWid) ?? stackIds.count
        if stackIds.enumerated().contains(where: { $0.offset > bdIdxAfterRaise && protectedSet.contains($0.element) }) {
          return "BUG-120 simulation failure: blackout frame during raise phase (stack=\(stackIds))"
        }

        // Step 2 (Post-Raise Anchor): monotonically anchor backdrop below lowest protected window
        let lowestProtAfterRaise = stackIds.last { protectedSet.contains($0) }.map { CGWindowID($0) }
        applyAction(MonotonicBackdropPolicy.postRaiseAnchorAction(lowestProtectedWindowId: lowestProtAfterRaise), to: &stackIds)

        // Verify final Z-order: computeBackdropZOrderAction MUST be .noOp!
        let finalEntries: [ZOrderWindowEntry] = stackIds.map { wid in
          ZOrderWindowEntry(
            windowId: wid,
            bounds: CGRect(x: 100, y: 100, width: 600, height: 500),
            isOwnStageWindow: wid == bdWid,
            isHostedLightbox: c.hostedIds.contains(wid)
          )
        }
        let finalCheck = computeBackdropZOrderAction(
          stack: finalEntries, backdropWindowId: bdWid, targetWindowIds: c.targetIds, stageBounds: stageRect
        )
        if finalCheck != .noOp {
          return "BUG-120 simulation failure: post-raise stack \(stackIds) not clean (.noOp), got \(finalCheck)"
        }

        // 6. Source checks on PerimeterStageController.swift
        if !perimSrc.contains("MonotonicBackdropPolicy.reconcileAction(")
            || !perimSrc.contains("MonotonicBackdropPolicy.postRaiseAnchorAction(")
            || !perimSrc.contains("anchorBackdropMonotonicallyAfterRaise(")
            || !perimSrc.contains("backdropRaiseGeneration") {
          return "BUG-120 regression: PerimeterStageController.swift missing Raise-Before-Anchor wiring"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-121-slot (SlotReservationStore TTL, Atomic Bind/Release, Rollback & Cap <= 16)

  private enum SlotOp: Equatable, CustomStringConvertible {
    case reserve(idIdx: Int, hasEntityId: Bool, hasBundleId: Bool, pid: pid_t, slot: Int, ttl: Double?)
    case bind(idIdx: Int, hasEntityId: Bool, hasBundleId: Bool, pid: pid_t, windowId: Int)
    case release(idIdx: Int, hasEntityId: Bool, hasBundleId: Bool, pid: pid_t)
    case advance(Double)
    case rollback(Double)
    case nonFiniteNow(Int) // 0=nan, 1=+inf, 2=-inf
    case prune

    var description: String {
      switch self {
      case .reserve(let i, let e, let b, let p, let s, let ttl):
        return "res(#\(i),e=\(e),b=\(b),p=\(p),s=\(s),ttl=\(String(describing: ttl)))"
      case .bind(let i, let e, let b, let p, let wid):
        return "bind(#\(i),e=\(e),b=\(b),p=\(p),wid=\(wid))"
      case .release(let i, let e, let b, let p):
        return "rel(#\(i),e=\(e),b=\(b),p=\(p))"
      case .advance(let dt): return "adv(\(dt))"
      case .rollback(let dt): return "rollback(-\(dt))"
      case .nonFiniteNow(let k): return "nonFinite(\(k))"
      case .prune: return "prune"
      }
    }
  }

  private static func propBug121Slot_SlotReservationStoreTTLRollbackBindAndCap() {
    let seeds: [[SlotOp]] = [
      // Cold launch via Dock (bundleId only) -> real windowId arrives -> bind + release
      [
        .reserve(idIdx: 0, hasEntityId: false, hasBundleId: true, pid: 0, slot: 1, ttl: 3.0),
        .advance(1.5),
        .bind(idIdx: 0, hasEntityId: true, hasBundleId: true, pid: 4001, windowId: 8801),
        .release(idIdx: 0, hasEntityId: true, hasBundleId: true, pid: 4001),
      ],
      // Clock rollback immediately expires active reservations
      [
        .reserve(idIdx: 1, hasEntityId: true, hasBundleId: true, pid: 4002, slot: 0, ttl: 3.0),
        .rollback(0.05),
        .prune,
      ],
      // TTL exact boundary: valid at t + 2.99, expired at t + 3.0
      [
        .reserve(idIdx: 2, hasEntityId: true, hasBundleId: true, pid: 4003, slot: 2, ttl: 3.0),
        .advance(2.99),
        .advance(0.01),
      ],
      // Capacity overflow stress: 24 distinct reservations must stay <= 16 and evict oldest
      (0..<24).flatMap { i -> [SlotOp] in
        [.reserve(idIdx: i, hasEntityId: true, hasBundleId: true, pid: pid_t(5000 + i), slot: i % 3, ttl: 10.0), .advance(0.05)]
      },
      // Exact IEEE-754 0.5-ULP boundary witness (#242/#250): (1000.0 + 3.329807099073052) - 1000.0 < ttl
      [
        .reserve(idIdx: 11, hasEntityId: true, hasBundleId: true, pid: 4011, slot: 0, ttl: 3.329807099073052),
      ],
      // Invalid windowId <= 0, NaN now, blank identity rejection
      [
        .reserve(idIdx: 3, hasEntityId: false, hasBundleId: false, pid: 0, slot: 0, ttl: nil),
        .reserve(idIdx: 3, hasEntityId: true, hasBundleId: true, pid: 4010, slot: -2, ttl: .nan),
        .bind(idIdx: 3, hasEntityId: true, hasBundleId: true, pid: 4010, windowId: 0),
        .bind(idIdx: 3, hasEntityId: true, hasBundleId: true, pid: 4010, windowId: -7),
        .nonFiniteNow(0),
        .nonFiniteNow(1),
        .nonFiniteNow(2),
      ],
    ]

    PBT.forAll(
      "PROP-BUG-121-slot",
      "SlotReservationStore protects cold-launch/splash->main/Cmd+N within TTL, atomically binds windowId>0 & releases, expires on TTL/NTP clock-rollback/NaN, and enforces deterministic cap <= 16",
      adversarialSeeds: seeds,
      generate: { rng in
        rng.actionSequence(length: 4...36) { r in
          let idx = r.nextInt(in: 0...22)
          let pid = pid_t(4000 + idx)
          switch r.nextInt(in: 0...11) {
          case 0, 1, 2, 3:
            let ttl: Double?
            switch r.nextInt(in: 0...5) {
            case 0: ttl = nil
            case 1: ttl = 0.5
            case 2: ttl = 3.0
            case 3: ttl = 60.0 // clamped to maxTTLSeconds 30.0
            case 4: ttl = r.choose([0.0, -2.0, .nan, .infinity])
            default: ttl = r.nextDouble(in: 0.2...5.0)
            }
            return .reserve(
              idIdx: idx,
              hasEntityId: r.nextBool(),
              hasBundleId: r.nextBool(),
              pid: r.nextBool() ? pid : 0,
              slot: r.nextInt(in: -1...3),
              ttl: ttl
            )
          case 4, 5:
            let wid = r.nextInt(in: 0...4) == 0 ? r.choose([-5, 0]) : r.nextInt(in: 100...99_999)
            return .bind(idIdx: idx, hasEntityId: r.nextBool(), hasBundleId: true, pid: pid, windowId: wid)
          case 6, 7:
            return .release(idIdx: idx, hasEntityId: r.nextBool(), hasBundleId: r.nextBool(), pid: pid)
          case 8, 9:
            return .advance(r.choose([0.05, 0.5, 1.5, 3.0, 31.0]))
          case 10:
            return .rollback(r.choose([0.001, 0.5, 10.0]))
          default:
            return r.nextBool() ? .prune : .nonFiniteNow(r.nextInt(in: 0...2))
          }
        }
      },
      shrink: { ops in PBTShrink.array(ops) },
      property: { ops in
        var store = SlotReservationStore()
        if store.maxReservations != 16 || abs(store.defaultTTLSeconds - 3.0) > 1e-9 {
          return "BUG-121 regression: SlotReservationStore defaults drifted (cap=\(store.maxReservations), ttl=\(store.defaultTTLSeconds))"
        }
        var now: Double = 1000.0

        for (step, op) in ops.enumerated() {
          switch op {
          case .reserve(let idx, let hasEid, let hasBid, let pid, let slot, let ttl):
            let eid: String? = hasEid ? "app-ent-\(idx)" : nil
            let bid = hasBid ? "com.example.app\(idx)" : ""
            let res = store.reserve(entityId: eid, bundleId: bid, pid: pid, slotIndex: slot, now: now, ttlSeconds: ttl)
            let hasIdentity = hasEid || hasBid || pid > 0
            if !hasIdentity {
              if res != nil {
                return "step \(step): reserve accepted empty identity!"
              }
            } else {
              guard let r = res else {
                return "step \(step): reserve failed for valid identity \(op)"
              }
              if r.slotIndex < 0 {
                return "step \(step): reserve allowed negative slotIndex \(r.slotIndex)"
              }
              if !r.ttlSeconds.isFinite || r.ttlSeconds <= 0 || r.ttlSeconds > SlotReservationStore.maxTTLSeconds {
                return "step \(step): reserve produced invalid ttlSeconds \(r.ttlSeconds)"
              }
              if r.isExpired(now: now) {
                return "step \(step): freshly reserved slot immediately expired at now=\(now)"
              }
              if !store.isReserved(entityId: eid ?? "", bundleId: bid, pid: pid, now: now) {
                return "step \(step): freshly reserved slot not reported by isReserved!"
              }
              // Clock rollback must report expired
              if !r.isExpired(now: now - 0.001) {
                return "step \(step): SlotReservation.isExpired failed to trigger on clock rollback!"
              }
              // Expiry at exact reservedAt + ttlSeconds
              if !r.isExpired(now: now + r.ttlSeconds) {
                return "step \(step): SlotReservation.isExpired failed at exact TTL boundary!"
              }
            }

          case .bind(let idx, let hasEid, let hasBid, let pid, let wid):
            let eid: String? = hasEid ? "app-ent-\(idx)" : nil
            let bid = hasBid ? "com.example.app\(idx)" : ""
            let wasReserved = store.isReserved(entityId: eid ?? "", bundleId: bid, pid: pid, now: now)
            let bound = store.bindWindow(entityId: eid, bundleId: bid, pid: pid, windowId: wid, now: now)
            if wid <= 0 {
              if bound != nil {
                return "step \(step): bindWindow accepted non-positive windowId=\(wid)!"
              }
            } else if wasReserved {
              guard let b = bound, b.boundWindowId == wid else {
                return "step \(step): bindWindow(wid=\(wid)) failed to bind active reservation (got \(String(describing: bound)))"
              }
            } else if bound != nil {
              return "step \(step): bindWindow returned non-nil for non-reserved target"
            }

          case .release(let idx, let hasEid, let hasBid, let pid):
            let eid: String? = hasEid ? "app-ent-\(idx)" : nil
            let bid = hasBid ? "com.example.app\(idx)" : ""
            let removed = store.release(entityId: eid, bundleId: bid, pid: pid)
            if removed < 0 {
              return "step \(step): release returned negative count \(removed)"
            }
            if hasEid || hasBid || pid > 0 {
              if store.isReserved(entityId: eid ?? "", bundleId: bid, pid: pid, now: now) {
                return "step \(step): target still reserved immediately after release!"
              }
            }

          case .advance(let dt):
            now += dt

          case .rollback(let dt):
            let prevCount = store.reservations.values.filter { $0.reservedAt > now - dt }.count
            now -= dt
            // All entries created after rolled-back `now` must immediately be considered expired
            if prevCount > 0 {
              let pruned = store.pruneExpired(now: now)
              if pruned < prevCount {
                return "step \(step): clock rollback pruned only \(pruned) < \(prevCount) future-timestamped entries"
              }
            }

          case .nonFiniteNow(let kind):
            let badNow: Double = kind == 0 ? .nan : (kind == 1 ? .infinity : -.infinity)
            if store.reserve(entityId: "app-bad", bundleId: "com.bad", pid: 999, slotIndex: 0, now: badNow) != nil {
              return "step \(step): reserve accepted non-finite now=\(badNow)!"
            }
            if store.bindWindow(entityId: "app-bad", bundleId: "com.bad", pid: 999, windowId: 123, now: badNow) != nil {
              return "step \(step): bindWindow accepted non-finite now=\(badNow)!"
            }
            if !store.reservedEntityIds(now: badNow).isEmpty {
              return "step \(step): reservedEntityIds returned non-empty for non-finite now=\(badNow)!"
            }

          case .prune:
            _ = store.pruneExpired(now: now)
            for r in store.reservations.values where r.isExpired(now: now) {
              return "step \(step): expired entry survived pruneExpired(now: \(now))"
            }
          }

          // Capacity invariant MUST hold after EVERY operation
          if store.count > SlotReservationStore.maxReservations {
            return "step \(step): SlotReservationStore.count=\(store.count) exceeded maxReservations=\(SlotReservationStore.maxReservations)"
          }
        }

        // Dedicated deterministic capacity eviction test: insert 20 strictly increasing timestamps -> oldest 4 (0..3) evicted, newest 16 (4..19) survive!
        var capStore = SlotReservationStore()
        for i in 0..<20 {
          _ = capStore.reserve(entityId: "cap-\(i)", bundleId: "com.cap.\(i)", pid: pid_t(7000 + i), slotIndex: i % 3, now: 5000.0 + Double(i) * 0.01, ttlSeconds: 20.0)
          if capStore.count > 16 {
            return "BUG-121 regression: capStore exceeded 16 at insert #\(i)"
          }
        }
        if capStore.count != 16 {
          return "BUG-121 regression: capStore.count=\(capStore.count), expected 16"
        }
        for i in 0..<4 {
          if capStore.isReserved(entityId: "cap-\(i)", now: 5001.0) {
            return "BUG-121 regression: oldest reservation cap-\(i) was not evicted!"
          }
        }
        for i in 4..<20 {
          if !capStore.isReserved(entityId: "cap-\(i)", now: 5001.0) {
            return "BUG-121 regression: newest reservation cap-\(i) was falsely evicted!"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-123 (PanelFrameDiffCache + PanelFadeGuard + CATransaction Guard)

  private enum FadeOp: Equatable, CustomStringConvertible {
    case show(Int)
    case beginFade(Int)
    case reset(Int)

    var description: String {
      switch self {
      case .show(let p): return "show(\(p))"
      case .beginFade(let p): return "fade(\(p))"
      case .reset(let p): return "reset(\(p))"
      }
    }
  }

  private struct PanelCacheAndFadeCase: CustomStringConvertible {
    let states: [(panel: Int, frame: CGRect, level: Int, alpha: Double, ignoresMouse: Bool, visible: Bool, bgTag: Int)]
    let fadeOps: [FadeOp]

    var description: String {
      "states=\(states.count) fadeOps=\(fadeOps)"
    }
  }

  private static func propBug123_PanelFrameDiffCacheAndFadeGuardNoRedundantOrStaleHide() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")

    let seeds: [PanelCacheAndFadeCase] = [
      // Rapid close -> reopen race: beginFadeOut -> markShown -> old fadeGen MUST NOT hide!
      PanelCacheAndFadeCase(
        states: [
          (0, CGRect(x: 0, y: 856, width: 1440, height: 44), 3, 1.0, false, true, 1),
          (0, CGRect(x: 0, y: 856, width: 1440, height: 44), 3, 1.0, false, true, 1),
          (0, CGRect(x: 0, y: 856, width: 1440, height: 44), 3, 0.9995, false, true, 1), // within 0.001 alpha deadband
          (0, CGRect(x: CGFloat.nan, y: 0, width: CGFloat.infinity, height: 44), 3, Double.nan, false, true, 1),
          (0, CGRect(x: CGFloat.nan, y: 0, width: CGFloat.infinity, height: 44), 3, Double.nan, false, true, 1),
        ],
        fadeOps: [.show(0), .beginFade(0), .show(0), .beginFade(0), .beginFade(0), .show(1)]
      ),
      // Interleaved multi-panel fade/show isolation
      PanelCacheAndFadeCase(
        states: [
          (1, CGRect(x: 1174, y: 44, width: 266, height: 812), 3, 1.0, false, true, 2),
          (2, CGRect(x: 0, y: 0, width: 1440, height: 44), 3, 1.0, false, true, 2),
          (1, CGRect(x: 1174, y: 44, width: 266, height: 812), 3, 0.5, true, true, 2),
          (1, CGRect(x: 1174, y: 44, width: 266, height: 812), 3, 0.5, true, true, 2),
        ],
        fadeOps: [.show(1), .beginFade(1), .show(2), .beginFade(2), .show(2)]
      ),
      // Exact ABA regression witnesses (#242/#247): reset() MUST NOT reuse generation 1!
      PanelCacheAndFadeCase(
        states: [(1, CGRect(x: 0, y: 0, width: 300, height: 300), 3, 1.0, false, true, 1)],
        fadeOps: [.beginFade(1), .reset(1), .beginFade(1)]
      ),
      PanelCacheAndFadeCase(
        states: [(1, CGRect(x: 0, y: 0, width: 300, height: 300), 3, 1.0, false, true, 1)],
        fadeOps: [.beginFade(1), .reset(1), .show(1)]
      ),
    ]

    PBT.forAll(
      "PROP-BUG-123",
      "PanelFrameDiffCache returns needsUpdate==false on identical consecutive commits (0 OS calls) with NaN sanitization, PanelFadeGuard guarantees showGen>fadeGen => canHide==false, and PerimeterStageController uses CATransaction.setDisableActions(true)",
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 2...16)
        var states: [(panel: Int, frame: CGRect, level: Int, alpha: Double, ignoresMouse: Bool, visible: Bool, bgTag: Int)] = []
        for _ in 0..<n {
          let panel = rng.nextInt(in: 0...3)
          let frame: CGRect = rng.nextInt(in: 0...5) == 0
            ? rng.nextCGRect(adversarial: true)
            : CGRect(
              x: rng.nextCGFloat(in: 0...1440).rounded(),
              y: rng.nextCGFloat(in: 0...900).rounded(),
              width: rng.nextCGFloat(in: 100...1440).rounded(),
              height: rng.nextCGFloat(in: 36...900).rounded()
            )
          let alpha: Double = rng.nextInt(in: 0...5) == 0
            ? rng.choose([.nan, .infinity, -.infinity, -0.5, 1.5, 0.0, 1.0])
            : rng.nextDouble(in: 0...1)
          states.append((panel, frame, rng.choose([0, 3, 8]), alpha, rng.nextBool(), rng.nextBool(), rng.nextInt(in: 0...2)))
        }
        let ops: [FadeOp] = rng.actionSequence(length: 2...24) { r in
          let p = r.nextInt(in: 0...3)
          switch r.nextInt(in: 0...5) {
          case 0, 1, 2: return .show(p)
          case 3, 4: return .beginFade(p)
          default: return .reset(p)
          }
        }
        return PanelCacheAndFadeCase(states: states, fadeOps: ops)
      },
      shrink: { c in
        var out: [PanelCacheAndFadeCase] = []
        if c.fadeOps.count > 1 {
          for sub in PBTShrink.array(c.fadeOps) where !sub.isEmpty {
            out.append(PanelCacheAndFadeCase(states: c.states, fadeOps: sub))
          }
        }
        if c.states.count > 1 {
          out.append(PanelCacheAndFadeCase(states: Array(c.states.prefix(c.states.count / 2)), fadeOps: c.fadeOps))
        }
        return out
      },
      property: { c in
        // 1. PanelFrameDiffCache: consecutive identical state ALWAYS yields needsUpdate == false
        var cache = PanelFrameDiffCache<Int>()
        for (idx, s) in c.states.enumerated() {
          let sanitized = PanelVisualState.sanitized(
            frame: s.frame, level: s.level, alpha: s.alpha,
            ignoresMouseEvents: s.ignoresMouse, isVisible: s.visible, backgroundColorTag: s.bgTag
          )
          if !StageLayout.isFiniteRect(sanitized.frame) || !sanitized.alpha.isFinite || sanitized.alpha < 0 || sanitized.alpha > 1 {
            return "BUG-123 regression: PanelVisualState.sanitized failed to sanitize step \(idx): \(sanitized)"
          }
          let prev = cache.state(for: s.panel)
          let d1 = cache.commit(sanitized, for: s.panel)
          if prev == nil && !d1.needsUpdate {
            return "BUG-123 regression: first commit for panel \(s.panel) returned needsUpdate==false!"
          }
          if prev == sanitized && d1.needsUpdate {
            return "BUG-123 regression: identical state returned needsUpdate==true on step \(idx)"
          }
          // Immediate second identical commit MUST return needsUpdate == false (0 OS mutations!)
          let d2 = cache.commit(sanitized, for: s.panel)
          if d2.needsUpdate || d2 != .noChange {
            return "BUG-123 regression: consecutive identical commit returned \(d2) instead of .noChange"
          }
          // Raw unsanitized NaN/Inf state committed consecutively MUST also auto-sanitize to needsUpdate == false (#240)
          var rawCache = PanelFrameDiffCache<Int>()
          let rawNaN = PanelVisualState(frame: CGRect(x: CGFloat.nan, y: 0, width: CGFloat.infinity, height: -10), level: 3, alpha: Double.nan, ignoresMouseEvents: false, isVisible: true, backgroundColorTag: 1)
          _ = rawCache.commit(rawNaN, for: 99)
          let dRaw2 = rawCache.commit(rawNaN, for: 99)
          if dRaw2.needsUpdate || dRaw2 != .noChange {
            return "BUG-123 regression: raw unsanitized NaN PanelVisualState consecutive commit did not return .noChange: \(dRaw2)"
          }
          // Sub-deadband alpha delta (0.0005 <= 0.001) MUST NOT trigger alphaChanged
          var tinyAlpha = sanitized
          tinyAlpha.alpha = sanitized.alpha >= 0.5 ? (sanitized.alpha - 0.0005) : (sanitized.alpha + 0.0005)
          let dTiny = cache.diff(for: s.panel, next: tinyAlpha)
          if dTiny.alphaChanged || dTiny.needsUpdate {
            return "BUG-123 regression: 0.0005 alpha delta triggered redundant update: \(dTiny)"
          }
        }
        // Invalidate forces next commit to report needsUpdate == true
        if let firstPanel = c.states.first?.panel, let st = cache.state(for: firstPanel) {
          cache.invalidate(firstPanel)
          if !cache.commit(st, for: firstPanel).needsUpdate {
            return "BUG-123 regression: post-invalidate commit did not require update"
          }
        }

        // 2. PanelFadeGuard: track EVERY issued fadeGen; ANY subsequent markShown (showGen > fadeGen) or newer beginFadeOut/reset MUST make canHide(fadeGen) == false!
        var guardState = PanelFadeGuard<Int>()
        if guardState.canHide(0, fadeGeneration: 0) {
          return "BUG-123 regression: canHide(fadeGeneration: 0) returned true!"
        }
        var issuedFades: [(panel: Int, fadeGen: UInt64, active: Bool)] = []
        var lastGenByPanel: [Int: UInt64] = [:]

        for (step, op) in c.fadeOps.enumerated() {
          switch op {
          case .show(let p):
            let showGen = guardState.markShown(p)
            if let prev = lastGenByPanel[p], showGen <= prev {
              return "BUG-123 regression (step \(step)): markShown generation not strictly increasing (\(showGen) <= \(prev))"
            }
            lastGenByPanel[p] = showGen
            for i in issuedFades.indices where issuedFades[i].panel == p {
              issuedFades[i].active = false
              if showGen > issuedFades[i].fadeGen && guardState.canHide(p, fadeGeneration: issuedFades[i].fadeGen) {
                return "BUG-123 regression (step \(step)): reopened panel \(p) with showGen=\(showGen) > fadeGen=\(issuedFades[i].fadeGen) STILL allowed canHide==true!"
              }
            }
          case .beginFade(let p):
            let fadeGen = guardState.beginFadeOut(p)
            if let prev = lastGenByPanel[p], fadeGen <= prev {
              return "BUG-123 regression (step \(step)): beginFadeOut generation not strictly increasing"
            }
            lastGenByPanel[p] = fadeGen
            for i in issuedFades.indices where issuedFades[i].panel == p {
              issuedFades[i].active = false
            }
            issuedFades.append((panel: p, fadeGen: fadeGen, active: true))
          case .reset(let p):
            guardState.reset(p)
            lastGenByPanel.removeValue(forKey: p)
            for i in issuedFades.indices where issuedFades[i].panel == p {
              issuedFades[i].active = false
            }
          }

          // Cross-check ALL historical fade tokens across ALL panels (including cross-panel isolation!)
          for rec in issuedFades {
            let can = guardState.canHide(rec.panel, fadeGeneration: rec.fadeGen)
            if can != rec.active {
              return "BUG-123 regression (step \(step)): canHide(panel=\(rec.panel), fadeGen=\(rec.fadeGen)) == \(can), expected \(rec.active)"
            }
          }
        }

        // 3. Source gate: CATransaction.setDisableActions(true) wraps batch updates in PerimeterStageController.swift
        if !perimSrc.contains("CATransaction.setDisableActions(true)")
            || !perimSrc.contains("PanelFrameDiffCache<")
            || !perimSrc.contains("PanelFadeGuard<") {
          return "BUG-123 regression: PerimeterStageController.swift missing CATransaction.setDisableActions(true) / PanelFrameDiffCache / PanelFadeGuard"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-124-coalescer (ActivationCoalescer Burst Rate Limit, Latest Retention, No Starvation & Clock Rollback)

  private enum CoalescerOp: Equatable, CustomStringConvertible {
    case submit(event: Int, dt: Double)
    case flushIfDue(dt: Double)
    case rollbackSubmit(event: Int, backDt: Double)
    case rollbackFlush(backDt: Double)
    case nonFiniteSubmit(event: Int, kind: Int)
    case nonFiniteFlush(kind: Int)
    case reset

    var description: String {
      switch self {
      case .submit(let e, let dt): return "sub(\(e),+\(dt))"
      case .flushIfDue(let dt): return "flush(+\(dt))"
      case .rollbackSubmit(let e, let dt): return "rbSub(\(e),-\(dt))"
      case .rollbackFlush(let dt): return "rbFlush(-\(dt))"
      case .nonFiniteSubmit(let e, let k): return "nfSub(\(e),k=\(k))"
      case .nonFiniteFlush(let k): return "nfFlush(k=\(k))"
      case .reset: return "reset"
      }
    }
  }

  private struct CoalescerCase: CustomStringConvertible {
    let windowSeconds: Double
    let burstCount: Int
    let ops: [CoalescerOp]
    var description: String { "W=\(windowSeconds) burst=\(burstCount) ops=\(ops)" }
  }

  private static func propBug124Coalescer_ActivationCoalescerBurstLatestNoStarvationAndRollback() {
    let seeds: [CoalescerCase] = [
      // Pure burst of 20 events inside W=0.024 -> exactly 1 immediate exec, pending==19, flush at deadline delivers 19
      CoalescerCase(windowSeconds: 0.024, burstCount: 20, ops: [.submit(event: 1, dt: 0.0), .submit(event: 2, dt: 0.005), .submit(event: 3, dt: 0.005), .flushIfDue(dt: 0.005), .flushIfDue(dt: 0.020)]),
      // Exact IEEE-754 0.5-ULP deadline starvation witness (#242/#250): W=0.05 at t0=1000.0
      CoalescerCase(windowSeconds: 0.05, burstCount: 2, ops: [.submit(event: 10, dt: 0.0)]),
      // Clock rollback mid-deferral recovers immediately without hanging
      CoalescerCase(windowSeconds: 0.050, burstCount: 8, ops: [.submit(event: 10, dt: 0.0), .submit(event: 11, dt: 0.01), .rollbackFlush(backDt: 5.0), .submit(event: 12, dt: 0.01), .rollbackSubmit(event: 13, backDt: 2.0)]),
      // Zero window executes every submit immediately
      CoalescerCase(windowSeconds: 0.0, burstCount: 6, ops: [.submit(event: 1, dt: 0.0), .submit(event: 2, dt: 0.0), .submit(event: 3, dt: 0.0)]),
      // Adversarial NaN / Inf / negative window & timestamps
      CoalescerCase(windowSeconds: .nan, burstCount: 5, ops: [.submit(event: 1, dt: 0.0), .nonFiniteSubmit(event: 2, kind: 0), .nonFiniteSubmit(event: 3, kind: 1), .nonFiniteFlush(kind: 2), .submit(event: 4, dt: 0.001)]),
      CoalescerCase(windowSeconds: -1.0, burstCount: 4, ops: [.submit(event: 1, dt: 0.0), .submit(event: 2, dt: 0.005), .flushIfDue(dt: 0.030)]),
      CoalescerCase(windowSeconds: .infinity, burstCount: 4, ops: [.submit(event: 1, dt: 0.0), .submit(event: 2, dt: 0.005), .flushIfDue(dt: 0.030)]),
    ]

    PBT.forAll(
      "PROP-BUG-124-coalescer",
      "ActivationCoalescer coalesces arbitrary N-event bursts in window W to <=1 execution, retains latest pending event without starvation, and is immune to NaN/Inf/NTP clock rollback",
      adversarialSeeds: seeds,
      generate: { rng in
        let w: Double
        switch rng.nextInt(in: 0...6) {
        case 0: w = 0.0
        case 1: w = 0.016
        case 2: w = 0.024
        case 3: w = 0.060
        case 4: w = rng.choose([.nan, .infinity, -.infinity, -0.5, 120.0])
        default: w = rng.nextDouble(in: 0.005...0.250)
        }
        let burst = rng.nextInt(in: 1...30)
        let ops: [CoalescerOp] = rng.actionSequence(length: 3...28) { r in
          let ev = r.nextInt(in: 1...10_000)
          switch r.nextInt(in: 0...11) {
          case 0, 1, 2, 3, 4:
            return .submit(event: ev, dt: r.choose([0.0, 0.002, 0.008, 0.015, 0.030, 0.100]))
          case 5, 6, 7:
            return .flushIfDue(dt: r.choose([0.0, 0.005, 0.025, 0.100]))
          case 8:
            return .rollbackSubmit(event: ev, backDt: r.choose([0.001, 0.5, 10.0]))
          case 9:
            return .rollbackFlush(backDt: r.choose([0.001, 1.0]))
          case 10:
            return r.nextBool() ? .nonFiniteSubmit(event: ev, kind: r.nextInt(in: 0...2)) : .nonFiniteFlush(kind: r.nextInt(in: 0...2))
          default:
            return .reset
          }
        }
        return CoalescerCase(windowSeconds: w, burstCount: burst, ops: ops)
      },
      shrink: { c in
        var out: [CoalescerCase] = []
        if c.ops.count > 1 {
          for sub in PBTShrink.array(c.ops) where !sub.isEmpty {
            out.append(CoalescerCase(windowSeconds: c.windowSeconds, burstCount: c.burstCount, ops: sub))
          }
        }
        if c.burstCount > 2 {
          out.append(CoalescerCase(windowSeconds: c.windowSeconds, burstCount: c.burstCount / 2, ops: c.ops))
        }
        return out
      },
      property: { c in
        // 1. Constructor sanitization
        var burstC = ActivationCoalescer<Int>(windowSeconds: c.windowSeconds)
        let effW = burstC.windowSeconds
        if !effW.isFinite || effW < 0 || effW > ActivationCoalescer<Int>.maxWindowSeconds {
          return "BUG-124 regression: ActivationCoalescer sanitized windowSeconds=\(effW) out of [0, \(ActivationCoalescer<Int>.maxWindowSeconds)]"
        }

        // 2. Burst rate-limit + latest-event retention + zero starvation
        let t0 = 1000.0
        var immediateExecs = 0
        var lastDeadline: Double = t0
        if effW > 0 {
          let stepDt = effW / Double(max(2, c.burstCount + 2))
          for i in 0..<c.burstCount {
            let ti = t0 + Double(i) * stepDt // strictly inside [t0, t0 + effW)
            switch burstC.submit(i, now: ti) {
            case .executeNow(let ev):
              immediateExecs += 1
              if ev != i { return "BUG-124 regression: executeNow returned wrong event \(ev) != \(i)" }
            case .deferUntil(let dl):
              if !dl.isFinite || dl < ti {
                return "BUG-124 regression: deferUntil deadline \(dl) invalid at now=\(ti)"
              }
              lastDeadline = dl
            }
          }
          if immediateExecs > 1 {
            return "BUG-124 regression: burst of \(c.burstCount) events in [t0, t0+W) emitted \(immediateExecs) > 1 executions!"
          }
          if c.burstCount >= 2 {
            // Latest event (burstCount - 1) MUST be retained pending
            if burstC.pendingEvent != c.burstCount - 1 {
              return "BUG-124 regression: pendingEvent=\(String(describing: burstC.pendingEvent)) != latest \(c.burstCount - 1)"
            }
            // Before deadline, flushIfDue MUST return nil
            let midT = t0 + effW * 0.5
            if burstC.flushIfDue(now: midT) != nil {
              return "BUG-124 regression: flushIfDue fired prematurely before window elapsed!"
            }
            // At deadline, flushIfDue MUST deliver latest event (no starvation!)
            let flushed = burstC.flushIfDue(now: max(lastDeadline, t0 + effW))
            if flushed != c.burstCount - 1 {
              return "BUG-124 regression: flushIfDue at deadline returned \(String(describing: flushed)), expected latest \(c.burstCount - 1)"
            }
            if burstC.hasPending {
              return "BUG-124 regression: coalescer still hasPending after flush!"
            }
          }
        }

        // 3. Adversarial randomized sequence (rate bound on monotonic segments, rollback recovery, NaN immunity)
        var coal = ActivationCoalescer<Int>(windowSeconds: c.windowSeconds)
        var now = 2000.0
        var lastMonotonicExecAt: Double? = nil

        for (step, op) in c.ops.enumerated() {
          switch op {
          case .submit(let ev, let dt):
            now += dt
            switch coal.submit(ev, now: now) {
            case .executeNow(let got):
              if got != ev {
                return "step \(step): executeNow returned \(got) != \(ev)"
              }
              if effW > 0, let prevAt = lastMonotonicExecAt, now >= prevAt, (now - prevAt) < effW - 1e-12 {
                return "step \(step): executed twice within window W=\(effW) (dt=\(now - prevAt))!"
              }
              lastMonotonicExecAt = now
              if coal.hasPending {
                return "step \(step): pendingEvent not cleared on executeNow!"
              }
            case .deferUntil(let dl):
              if effW == 0 {
                return "step \(step): windowSeconds==0 unexpectedly deferred event!"
              }
              if !dl.isFinite || dl < now {
                return "step \(step): invalid deferUntil deadline \(dl) < now=\(now)"
              }
              if coal.pendingEvent != ev {
                return "step \(step): pendingEvent not updated to latest \(ev)"
              }
            }

          case .flushIfDue(let dt):
            now += dt
            let wasPending = coal.pendingEvent
            let flushed = coal.flushIfDue(now: now)
            if let f = flushed {
              if f != wasPending {
                return "step \(step): flushIfDue returned \(f) != pending \(String(describing: wasPending))"
              }
              if effW > 0, let prevAt = lastMonotonicExecAt, now >= prevAt, (now - prevAt) < effW - 1e-12 {
                return "step \(step): flushIfDue violated window W=\(effW) (dt=\(now - prevAt))!"
              }
              lastMonotonicExecAt = now
              if coal.hasPending {
                return "step \(step): pendingEvent remained after flushIfDue"
              }
            }

          case .rollbackSubmit(let ev, let backDt):
            now -= backDt
            lastMonotonicExecAt = nil
            // If clock rolled back before lastExecutedAt, submit MUST recover immediately (executeNow)
            let prevLast = coal.lastExecutedAt
            let dec = coal.submit(ev, now: now)
            if let pl = prevLast, now < pl {
              if dec != .executeNow(ev) {
                return "step \(step): clock rollback submit (\(now) < \(pl)) did not immediately recover, got \(dec)"
              }
            }
            if case .executeNow = dec { lastMonotonicExecAt = now }

          case .rollbackFlush(let backDt):
            now -= backDt
            let prevPending = coal.pendingEvent
            let prevLast = coal.lastExecutedAt
            let flushed = coal.flushIfDue(now: now)
            if let pp = prevPending, let pl = prevLast, now < pl {
              if flushed != pp {
                return "step \(step): clock rollback flush (\(now) < \(pl)) starved pending event \(pp)!"
              }
              lastMonotonicExecAt = now
            }

          case .nonFiniteSubmit(let ev, let kind):
            let badNow: Double = kind == 0 ? .nan : (kind == 1 ? .infinity : -.infinity)
            let dec = coal.submit(ev, now: badNow)
            if dec != .executeNow(ev) {
              return "step \(step): non-finite now=\(badNow) submit did not safely executeNow, got \(dec)"
            }
            if let la = coal.lastExecutedAt, !la.isFinite {
              return "step \(step): non-finite now poisoned lastExecutedAt=\(la)!"
            }

          case .nonFiniteFlush(let kind):
            let badNow: Double = kind == 0 ? .nan : (kind == 1 ? .infinity : -.infinity)
            let hadPending = coal.pendingEvent
            let flushed = coal.flushIfDue(now: badNow)
            if flushed != hadPending {
              return "step \(step): non-finite flushIfDue failed to drain pending \(String(describing: hadPending))"
            }
            if let la = coal.lastExecutedAt, !la.isFinite {
              return "step \(step): non-finite flushIfDue poisoned lastExecutedAt=\(la)!"
            }

          case .reset:
            coal.reset()
            lastMonotonicExecAt = nil
            if coal.hasPending || coal.lastExecutedAt != nil {
              return "step \(step): reset() failed to clear state"
            }
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-126-equiv (StageEntity.isVisuallyEquivalent Strict Equivalence + 1px Drift Immunity + Visible Sensitivity)

  private struct EntityTripleCase: CustomStringConvertible {
    let a: StageEntity
    let b: StageEntity
    let c: StageEntity
    let mutateFieldIndex: Int

    var description: String {
      "a.id=\(a.id) b.id=\(b.id) c.id=\(c.id) mutField=\(mutateFieldIndex)"
    }
  }

  private static func makeEntity(
    id: String = "app-com-apple-safari",
    baseId: String = "app-com-apple-safari",
    pid: Int = 1001,
    name: String = "Safari",
    kind: StageEntity.Kind = .desktopApp,
    bundleId: String = "com.apple.Safari",
    appPath: String? = "/Applications/Safari.app",
    cliCommand: String? = nil,
    cwd: String? = nil,
    modeLabel: String = "桌面应用",
    windowId: Int? = 5001,
    windowTitle: String = "Start Page",
    windowBounds: WindowBounds? = WindowBounds(x: 100, y: 44, width: 1200, height: 800),
    windowBadge: String? = nil,
    windowCount: Int = 1,
    isActive: Bool = false,
    lastActiveAt: Double = 1000.0,
    isRunning: Bool = true,
    isStreaming: Bool = false,
    unreadCount: Int = 0,
    summary: String = "Start Page",
    activeSubId: String = "",
    processName: String? = "Safari",
    dockBadgeLabel: String? = nil
  ) -> StageEntity {
    StageEntity(
      id: id, baseId: baseId, pid: pid, name: name, kind: kind, bundleId: bundleId,
      appPath: appPath, cliCommand: cliCommand, cwd: cwd, modeLabel: modeLabel,
      windowId: windowId, windowTitle: windowTitle, windowBounds: windowBounds,
      windowBadge: windowBadge, windowCount: windowCount, isActive: isActive,
      lastActiveAt: lastActiveAt, isRunning: isRunning, isStreaming: isStreaming,
      unreadCount: unreadCount, summary: summary, activeSubId: activeSubId,
      processName: processName, dockBadgeLabel: dockBadgeLabel
    )
  }

  private static func propBug126Equiv_StageEntityVisualEquivalenceStrictRelationAndDriftImmunity() {
    let base = makeEntity()
    var drift1px = base
    drift1px.windowBounds = WindowBounds(x: 101, y: 45, width: 1201, height: 799)
    drift1px.lastActiveAt = 9999.5
    var driftNaN = base
    driftNaN.windowBounds = WindowBounds(x: .nan, y: .infinity, width: -.infinity, height: .nan)
    driftNaN.lastActiveAt = .nan
    var focusChanged = base
    focusChanged.isActive = true

    let seeds: [EntityTripleCase] = (0..<21).map { idx in
      EntityTripleCase(a: base, b: drift1px, c: idx % 2 == 0 ? driftNaN : focusChanged, mutateFieldIndex: idx)
    }

    PBT.forAll(
      "PROP-BUG-126-equiv",
      "StageEntity.isVisuallyEquivalent is a strict equivalence relation (reflexive/symmetric/transitive even with NaN bounds), immune to 1px windowBounds & lastActiveAt drift, and 100% sensitive to every visible field",
      adversarialSeeds: seeds,
      generate: { rng in
        func randEnt(_ r: inout SplitMix64) -> StageEntity {
          let useBase = r.nextInt(in: 0...2) != 0
          let bounds: WindowBounds? = r.nextInt(in: 0...4) == 0
            ? nil
            : WindowBounds(
              x: r.nextInt(in: 0...5) == 0 ? r.choose([.nan, .infinity, -.infinity]) : r.nextDouble(in: -2000...4000),
              y: r.nextDouble(in: -1000...2000),
              width: r.nextDouble(in: 160...3840),
              height: r.nextDouble(in: 110...2160)
            )
          let lastAt = r.nextInt(in: 0...5) == 0 ? Double.nan : r.nextDouble(in: 0...1e9)
          if useBase {
            return makeEntity(windowBounds: bounds, lastActiveAt: lastAt)
          }
          return makeEntity(
            id: r.choose(["app-com-apple-safari", "agent-claude"]),
            baseId: r.choose(["app-com-apple-safari", "agent-claude"]),
            pid: r.choose([1001, 1002]),
            name: r.choose(["Safari", "Claude"]),
            kind: r.nextBool() ? .desktopApp : .agent,
            bundleId: r.choose(["com.apple.Safari", "com.anthropic.claudefordesktop"]),
            appPath: r.choose(["/Applications/Safari.app", nil]),
            cliCommand: r.choose([nil, "claude"]),
            cwd: r.choose([nil, "/tmp"]),
            modeLabel: r.choose(["桌面应用", "Claude Code"]),
            windowId: r.choose([5001, 5002, nil]),
            windowTitle: r.choose(["Start Page", "PR #42"]),
            windowBounds: bounds,
            windowBadge: r.choose([nil, "窗 1"]),
            windowCount: r.choose([0, 1, 2]),
            isActive: r.nextBool(),
            lastActiveAt: lastAt,
            isRunning: r.nextBool(),
            isStreaming: r.nextBool(),
            unreadCount: r.choose([0, 1, 5]),
            summary: r.choose(["Start Page", "Working..."]),
            activeSubId: r.choose(["", "sub-1"]),
            processName: r.choose(["Safari", "Electron", nil]),
            dockBadgeLabel: r.choose([nil, "3"])
          )
        }
        return EntityTripleCase(
          a: randEnt(&rng), b: randEnt(&rng), c: randEnt(&rng),
          mutateFieldIndex: rng.nextInt(in: 0...20)
        )
      },
      shrink: { c in
        if c.mutateFieldIndex > 0 {
          return [EntityTripleCase(a: c.a, b: c.b, c: c.c, mutateFieldIndex: 0)]
        }
        return []
      },
      property: { c in
        // 1. Strict Equivalence Relation axioms over (a, b, c)
        // Reflexivity (even when windowBounds / lastActiveAt contain NaN!)
        if !c.a.isVisuallyEquivalent(to: c.a) || !c.b.isVisuallyEquivalent(to: c.b) || !c.c.isVisuallyEquivalent(to: c.c) {
          return "BUG-126 regression: isVisuallyEquivalent violated reflexivity!"
        }
        // Symmetry
        let ab = c.a.isVisuallyEquivalent(to: c.b), ba = c.b.isVisuallyEquivalent(to: c.a)
        let bc = c.b.isVisuallyEquivalent(to: c.c), cb = c.c.isVisuallyEquivalent(to: c.b)
        let ac = c.a.isVisuallyEquivalent(to: c.c), ca = c.c.isVisuallyEquivalent(to: c.a)
        if ab != ba || bc != cb || ac != ca {
          return "BUG-126 regression: isVisuallyEquivalent violated symmetry!"
        }
        // Transitivity
        if ab && bc && !ac {
          return "BUG-126 regression: isVisuallyEquivalent violated transitivity (a~b && b~c && !(a~c))!"
        }
        if ba && ac && !bc {
          return "BUG-126 regression: isVisuallyEquivalent violated transitivity (b~a && a~c && !(b~c))!"
        }

        // 2. 1px / arbitrary windowBounds & lastActiveAt drift immunity
        var drifted = c.a
        let bx = c.a.windowBounds?.x ?? 100
        let by = c.a.windowBounds?.y ?? 44
        let bw = c.a.windowBounds?.width ?? 800
        let bh = c.a.windowBounds?.height ?? 600
        drifted.windowBounds = WindowBounds(
          x: bx.isFinite ? bx + 1.0 : 101.0,
          y: by.isFinite ? by + 1.0 : 45.0,
          width: bw.isFinite ? bw + 1.0 : 801.0,
          height: bh.isFinite ? bh - 1.0 : 599.0
        )
        drifted.lastActiveAt = c.a.lastActiveAt.isFinite ? c.a.lastActiveAt + 42.0 : 42.0
        if !c.a.isVisuallyEquivalent(to: drifted) || !drifted.isVisuallyEquivalent(to: c.a) {
          return "BUG-126 regression: 1px windowBounds/lastActiveAt drift broke isVisuallyEquivalent!"
        }
        var nilBounds = c.a
        nilBounds.windowBounds = nil
        if !c.a.isVisuallyEquivalent(to: nilBounds) {
          return "BUG-126 regression: nil vs non-nil windowBounds broke isVisuallyEquivalent!"
        }

        // 3. 100% sensitivity to EVERY visible field (21 fields)
        let orig = c.a
        let mutated: StageEntity
        let fieldName: String
        switch c.mutateFieldIndex % 21 {
        case 0:
          fieldName = "id"
          mutated = StageEntity(id: orig.id + "-x", baseId: orig.baseId, pid: orig.pid, name: orig.name, kind: orig.kind, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 1:
          fieldName = "baseId"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId + "-x", pid: orig.pid, name: orig.name, kind: orig.kind, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 2:
          fieldName = "pid"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid + 1, name: orig.name, kind: orig.kind, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 3:
          fieldName = "name"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid, name: orig.name + "!", kind: orig.kind, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 4:
          fieldName = "kind"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid, name: orig.name, kind: orig.kind == .agent ? .desktopApp : .agent, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 5:
          fieldName = "bundleId"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid, name: orig.name, kind: orig.kind, bundleId: orig.bundleId + ".x", appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 6:
          fieldName = "appPath"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid, name: orig.name, kind: orig.kind, bundleId: orig.bundleId, appPath: (orig.appPath ?? "") + "/alt", cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 7:
          fieldName = "cliCommand"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid, name: orig.name, kind: orig.kind, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: (orig.cliCommand ?? "") + "2", cwd: orig.cwd, modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 8:
          fieldName = "cwd"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid, name: orig.name, kind: orig.kind, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: (orig.cwd ?? "") + "/sub", modeLabel: orig.modeLabel, windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 9:
          fieldName = "modeLabel"
          mutated = StageEntity(id: orig.id, baseId: orig.baseId, pid: orig.pid, name: orig.name, kind: orig.kind, bundleId: orig.bundleId, appPath: orig.appPath, cliCommand: orig.cliCommand, cwd: orig.cwd, modeLabel: orig.modeLabel + "2", windowId: orig.windowId, windowTitle: orig.windowTitle, windowBounds: orig.windowBounds, windowBadge: orig.windowBadge, windowCount: orig.windowCount, isActive: orig.isActive, lastActiveAt: orig.lastActiveAt, isRunning: orig.isRunning, isStreaming: orig.isStreaming, unreadCount: orig.unreadCount, summary: orig.summary, activeSubId: orig.activeSubId, processName: orig.processName, dockBadgeLabel: orig.dockBadgeLabel)
        case 10:
          fieldName = "windowId"
          var m = orig; m.windowId = (orig.windowId ?? 0) + 1; mutated = m
        case 11:
          fieldName = "windowTitle"
          var m = orig; m.windowTitle = orig.windowTitle + " (edited)"; mutated = m
        case 12:
          fieldName = "windowBadge"
          var m = orig; m.windowBadge = (orig.windowBadge ?? "") + "#"; mutated = m
        case 13:
          fieldName = "windowCount"
          var m = orig; m.windowCount = orig.windowCount + 1; mutated = m
        case 14:
          fieldName = "isActive"
          var m = orig; m.isActive.toggle(); mutated = m
        case 15:
          fieldName = "isRunning"
          var m = orig; m.isRunning.toggle(); mutated = m
        case 16:
          fieldName = "isStreaming"
          var m = orig; m.isStreaming.toggle(); mutated = m
        case 17:
          fieldName = "unreadCount"
          var m = orig; m.unreadCount = orig.unreadCount + 1; mutated = m
        case 18:
          fieldName = "summary"
          var m = orig; m.summary = orig.summary + "."; mutated = m
        case 19:
          fieldName = "activeSubId"
          var m = orig; m.activeSubId = orig.activeSubId + "1"; mutated = m
        default:
          fieldName = "dockBadgeLabel"
          var m = orig; m.dockBadgeLabel = (orig.dockBadgeLabel ?? "") + "!"; mutated = m
        }
        if orig.isVisuallyEquivalent(to: mutated) || mutated.isVisuallyEquivalent(to: orig) {
          return "BUG-126 regression: isVisuallyEquivalent ignored visible field '\(fieldName)' change!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-127 (SnapshotCachePolicy 24ms TTL, Post-Write Invalidation & NTP Clock Rollback)

  private enum SnapshotOp: Equatable, CustomStringConvertible {
    case read(dt: Double)
    case writeInvalidate
    case rollbackRead(backDt: Double)
    case nonFiniteRead(kind: Int)
    case nonFiniteCapture(kind: Int)

    var description: String {
      switch self {
      case .read(let dt): return "read(+\(dt))"
      case .writeInvalidate: return "writeInvalidate"
      case .rollbackRead(let dt): return "rollbackRead(-\(dt))"
      case .nonFiniteRead(let k): return "nfRead(\(k))"
      case .nonFiniteCapture(let k): return "nfCap(\(k))"
      }
    }
  }

  private struct SnapshotCase: CustomStringConvertible {
    let ttlSeconds: Double
    let ops: [SnapshotOp]
    var description: String { "ttl=\(ttlSeconds) ops=\(ops)" }
  }

  private static func propBug127_SnapshotCachePolicyTTLWriteInvalidationAndClockRollback() {
    let seeds: [SnapshotCase] = [
      // Read burst within 24ms -> strictly 1 IPC, then writeInvalidate -> immediate miss on next read (0 stale read)
      SnapshotCase(ttlSeconds: 0.024, ops: [.read(dt: 0.0), .read(dt: 0.005), .read(dt: 0.010), .read(dt: 0.008), .writeInvalidate, .read(dt: 0.001)]),
      // Exact TTL boundary: valid at +23.9ms, expired at +24.0ms
      SnapshotCase(ttlSeconds: 0.024, ops: [.read(dt: 0.0), .read(dt: 0.0239), .read(dt: 0.0001)]),
      // NTP clock rollback: immediately invalidates and cannot be resurrected when time jumps forward again
      SnapshotCase(ttlSeconds: 0.024, ops: [.read(dt: 0.0), .rollbackRead(backDt: 0.005), .read(dt: 0.006)]),
      // Adversarial NaN / Inf / negative TTL & timestamps
      SnapshotCase(ttlSeconds: .nan, ops: [.read(dt: 0.0), .nonFiniteRead(kind: 0), .nonFiniteCapture(kind: 1), .read(dt: 0.001)]),
      SnapshotCase(ttlSeconds: -1.0, ops: [.read(dt: 0.0), .read(dt: 0.010), .read(dt: 0.020)]),
      SnapshotCase(ttlSeconds: 99.0, ops: [.read(dt: 0.0), .read(dt: 0.5), .read(dt: 0.6)]),
    ]

    PBT.forAll(
      "PROP-BUG-127",
      "SnapshotCachePolicy reuses read-only snapshots within 24ms TTL (<=1 IPC), invalidates immediately after writes or NTP clock rollback now<cachedAt (no resurrection), and guards NaN/Inf",
      adversarialSeeds: seeds,
      generate: { rng in
        let ttl: Double
        switch rng.nextInt(in: 0...4) {
        case 0: ttl = SnapshotCachePolicy.defaultTTLSeconds
        case 1: ttl = rng.choose([.nan, .infinity, -.infinity, 0.0, -0.05, 5.0])
        default: ttl = rng.nextDouble(in: 0.005...0.100)
        }
        let ops: [SnapshotOp] = rng.actionSequence(length: 3...32) { r in
          switch r.nextInt(in: 0...11) {
          case 0, 1, 2, 3, 4, 5:
            return .read(dt: r.choose([0.0, 0.002, 0.008, 0.015, 0.024, 0.050]))
          case 6, 7, 8:
            return .writeInvalidate
          case 9:
            return .rollbackRead(backDt: r.choose([0.0001, 0.010, 5.0]))
          case 10:
            return .nonFiniteRead(kind: r.nextInt(in: 0...2))
          default:
            return .nonFiniteCapture(kind: r.nextInt(in: 0...2))
          }
        }
        return SnapshotCase(ttlSeconds: ttl, ops: ops)
      },
      shrink: { c in
        PBTShrink.array(c.ops).filter { !$0.isEmpty }.map { SnapshotCase(ttlSeconds: c.ttlSeconds, ops: $0) }
      },
      property: { c in
        var policy = SnapshotCachePolicy(ttlSeconds: c.ttlSeconds)
        if abs(SnapshotCachePolicy.defaultTTLSeconds - 0.024) > 1e-9 {
          return "BUG-127 regression: defaultTTLSeconds drifted from 0.024!"
        }
        let effTTL = policy.ttlSeconds
        if !effTTL.isFinite || effTTL <= 0 || effTTL > SnapshotCachePolicy.maxTTLSeconds {
          return "BUG-127 regression: sanitized ttlSeconds=\(effTTL) out of (0, \(SnapshotCachePolicy.maxTTLSeconds)]"
        }

        // Dedicated burst check: 12 reads within [t0, t0 + effTTL) MUST trigger strictly 1 IPC!
        var burstPolicy = SnapshotCachePolicy(ttlSeconds: effTTL)
        var ipcCount = 0
        let bt0 = 500.0
        for i in 0..<12 {
          let ti = bt0 + Double(i) * (effTTL / 14.0)
          if !burstPolicy.shouldReuse(now: ti) {
            ipcCount += 1
            burstPolicy.recordCapture(now: ti)
          }
        }
        if ipcCount != 1 {
          return "BUG-127 regression: 12 read-only queries within TTL=\(effTTL) triggered \(ipcCount) IPCs (expected 1)!"
        }

        // Action sequence oracle verification
        var now = 1000.0
        var oracleCachedAt: Double? = nil
        var prevGen = policy.generation

        for (step, op) in c.ops.enumerated() {
          switch op {
          case .read(let dt):
            now += dt
            let expectedValid: Bool
            if let at = oracleCachedAt {
              let exp = at + effTTL
              expectedValid = (now >= at) && ((now - at) < effTTL) && (!exp.isFinite || now < exp)
            } else {
              expectedValid = false
            }
            if policy.isValid(now: now) != expectedValid {
              return "step \(step): isValid(now=\(now)) != \(expectedValid) (cachedAt=\(String(describing: oracleCachedAt)))"
            }
            let reused = policy.shouldReuse(now: now)
            if reused != expectedValid {
              return "step \(step): shouldReuse(now=\(now)) == \(reused), expected \(expectedValid)"
            }
            if !reused {
              policy.recordCapture(now: now)
              oracleCachedAt = now
              if policy.generation <= prevGen {
                return "step \(step): recordCapture did not advance generation"
              }
              prevGen = policy.generation
            }

          case .writeInvalidate:
            policy.invalidate()
            oracleCachedAt = nil
            if policy.generation <= prevGen {
              return "step \(step): invalidate() did not advance generation"
            }
            prevGen = policy.generation
            if policy.isValid(now: now) || policy.cachedAt != nil {
              return "step \(step): snapshot still valid immediately after invalidate() (stale read risk!)"
            }

          case .rollbackRead(let backDt):
            let oldCached = oracleCachedAt
            now -= backDt
            if let old = oldCached, now < old {
              if policy.isValid(now: now) {
                return "step \(step): NTP clock rollback now=\(now) < cachedAt=\(old) stayed valid!"
              }
              if policy.shouldReuse(now: now) {
                return "step \(step): NTP clock rollback shouldReuse returned true!"
              }
              // Must clear cachedAt on rollback so jumping forward cannot resurrect stale cache
              if policy.cachedAt != nil {
                return "step \(step): NTP clock rollback left cachedAt non-nil (resurrection risk!)"
              }
              oracleCachedAt = nil
            }

          case .nonFiniteRead(let kind):
            let badNow: Double = kind == 0 ? .nan : (kind == 1 ? .infinity : -.infinity)
            if policy.isValid(now: badNow) || policy.shouldReuse(now: badNow) {
              return "step \(step): non-finite now=\(badNow) returned cache hit!"
            }
            if policy.cachedAt != nil {
              return "step \(step): non-finite shouldReuse failed to clear cachedAt"
            }
            oracleCachedAt = nil

          case .nonFiniteCapture(let kind):
            let badNow: Double = kind == 0 ? .nan : (kind == 1 ? .infinity : -.infinity)
            policy.recordCapture(now: badNow)
            oracleCachedAt = nil
            if policy.cachedAt != nil {
              return "step \(step): non-finite recordCapture stored non-nil cachedAt!"
            }
            if policy.generation <= prevGen {
              return "step \(step): recordCapture(nonFinite) did not advance generation"
            }
            prevGen = policy.generation
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-128 (EntityMerger.mergeIncremental vs EntityMerger.merge Bit-Exact Equivalence & Fingerprint Short-Circuit)

  private enum MergeStepOp: Equatable, CustomStringConvertible {
    case unchangedPoll(dt: Double)
    case driftBounds1px(appIdx: Int)
    case changeTitle(appIdx: Int, suffix: Int)
    case switchFocus(appIdx: Int)
    case addCmdNWindow(appIdx: Int, newWid: Int)
    case closeExtraWindow(appIdx: Int)
    case addMessage(entityIdx: Int, streaming: Bool, textId: Int)
    case toggleRunningAgent(agentIdx: Int)
    case setAlias(keyIdx: Int, alias: String?)
    case removeApp(appIdx: Int)
    case addApp(pid: Int, bidIdx: Int)
    case nanNow
    case resetCache

    var description: String {
      switch self {
      case .unchangedPoll(let dt): return "same(+\(dt))"
      case .driftBounds1px(let i): return "drift1px(\(i))"
      case .changeTitle(let i, let s): return "title(\(i),\(s))"
      case .switchFocus(let i): return "focus(\(i))"
      case .addCmdNWindow(let i, let w): return "cmdN(\(i),w=\(w))"
      case .closeExtraWindow(let i): return "closeW(\(i))"
      case .addMessage(let i, let st, let t): return "msg(\(i),s=\(st),t=\(t))"
      case .toggleRunningAgent(let i): return "runAg(\(i))"
      case .setAlias(let i, let a): return "alias(\(i),\(String(describing: a)))"
      case .removeApp(let i): return "rmApp(\(i))"
      case .addApp(let p, let b): return "addApp(\(p),b=\(b))"
      case .nanNow: return "nanNow"
      case .resetCache: return "resetCache"
      }
    }
  }

  private static func bitExactEqual(_ a: EntityMerger.Output, _ b: EntityMerger.Output) -> String? {
    guard a.entities.count == b.entities.count else {
      return "entity count mismatch: \(a.entities.count) vs \(b.entities.count)"
    }
    for (i, (ea, eb)) in zip(a.entities, b.entities).enumerated() {
      if ea.id != eb.id || ea.baseId != eb.baseId || ea.pid != eb.pid || ea.name != eb.name
          || ea.kind != eb.kind || ea.bundleId != eb.bundleId || ea.appPath != eb.appPath
          || ea.cliCommand != eb.cliCommand || ea.cwd != eb.cwd || ea.modeLabel != eb.modeLabel
          || ea.windowId != eb.windowId || ea.windowTitle != eb.windowTitle
          || ea.windowBadge != eb.windowBadge || ea.windowCount != eb.windowCount
          || ea.isActive != eb.isActive || ea.isRunning != eb.isRunning || ea.isStreaming != eb.isStreaming
          || ea.unreadCount != eb.unreadCount || ea.summary != eb.summary || ea.activeSubId != eb.activeSubId
          || ea.processName != eb.processName || ea.dockBadgeLabel != eb.dockBadgeLabel {
        return "entity[\(i)] field mismatch: \(ea.id) vs \(eb.id)"
      }
      if ea.lastActiveAt.bitPattern != eb.lastActiveAt.bitPattern {
        if !(ea.lastActiveAt.isNaN && eb.lastActiveAt.isNaN) {
          return "entity[\(i)] (\(ea.id)) lastActiveAt bitPattern mismatch: \(ea.lastActiveAt) vs \(eb.lastActiveAt)"
        }
      }
      if (ea.windowBounds == nil) != (eb.windowBounds == nil) {
        return "entity[\(i)] (\(ea.id)) windowBounds nil mismatch"
      }
      if let ba = ea.windowBounds, let bb = eb.windowBounds {
        if ba.x.bitPattern != bb.x.bitPattern || ba.y.bitPattern != bb.y.bitPattern
            || ba.width.bitPattern != bb.width.bitPattern || ba.height.bitPattern != bb.height.bitPattern {
          return "entity[\(i)] (\(ea.id)) windowBounds bit mismatch: \(ba) vs \(bb)"
        }
      }
    }
    guard a.lastActiveAtById.count == b.lastActiveAtById.count else {
      return "lastActiveAtById count mismatch: \(a.lastActiveAtById.count) vs \(b.lastActiveAtById.count)"
    }
    for (k, va) in a.lastActiveAtById {
      guard let vb = b.lastActiveAtById[k] else {
        return "lastActiveAtById missing key '\(k)'"
      }
      if va.bitPattern != vb.bitPattern && !(va.isNaN && vb.isNaN) {
        return "lastActiveAtById['\(k)'] bitPattern mismatch: \(va) vs \(vb)"
      }
    }
    return nil
  }

  private static func propBug128_EntityMergerIncrementalBitExactEquivalenceAndShortCircuit() {
    let seeds: [[MergeStepOp]] = [
      // Repeated identical polls -> 1 miss followed by 4 consecutive cache hits (0 re-merges!)
      [.unchangedPoll(dt: 1.5), .unchangedPoll(dt: 1.5), .unchangedPoll(dt: 1.5), .unchangedPoll(dt: 1.5)],
      // Focus switch -> unchanged poll (must update active lastActiveAt bit-exact on cache hit!) -> Cmd+N -> unchanged poll
      [.switchFocus(appIdx: 1), .unchangedPoll(dt: 2.0), .addCmdNWindow(appIdx: 1, newWid: 9100), .unchangedPoll(dt: 1.0), .closeExtraWindow(appIdx: 1), .unchangedPoll(dt: 1.0)],
      // 1px drift -> cache miss (bounds updated bit-exact), then unchanged -> hit
      [.driftBounds1px(appIdx: 0), .unchangedPoll(dt: 1.5), .changeTitle(appIdx: 0, suffix: 7), .unchangedPoll(dt: 1.5)],
      // Empty runningApps + NaN timestamp + cache reset
      [.removeApp(appIdx: 0), .removeApp(appIdx: 0), .removeApp(appIdx: 0), .unchangedPoll(dt: 1.0), .nanNow, .unchangedPoll(dt: 2.0), .resetCache, .unchangedPoll(dt: 1.0)],
      // Streaming + alias churn
      [.addMessage(entityIdx: 0, streaming: true, textId: 1), .unchangedPoll(dt: 1.0), .setAlias(keyIdx: 0, alias: "工作区"), .unchangedPoll(dt: 1.0), .toggleRunningAgent(agentIdx: 0), .unchangedPoll(dt: 1.0)],
    ]

    let bundlePool = [
      ("com.apple.Safari", "Safari"),
      (BundleID.chrome, "Google Chrome"),
      (BundleID.wechat, "微信"),
      ("com.tencent.WeWorkMac", "企业微信"),
      ("com.apple.TextEdit", "TextEdit"),
      ("", "StrangerTool"),
      ("com.apple.notificationcenterui", "通知中心"),
    ]

    PBT.forAll(
      "PROP-BUG-128",
      "EntityMerger.mergeIncremental(_:cache:) is 100% bit-exact with EntityMerger.merge(_:) across random multi-round evolutions and short-circuits unchanged rounds with 0 re-merges",
      adversarialSeeds: seeds,
      generate: { rng in
        rng.actionSequence(length: 4...24) { r in
          switch r.nextInt(in: 0...14) {
          case 0, 1, 2, 3: return .unchangedPoll(dt: r.choose([0.0, 0.5, 1.5, 5.0]))
          case 4: return .driftBounds1px(appIdx: r.nextInt(in: 0...3))
          case 5: return .changeTitle(appIdx: r.nextInt(in: 0...3), suffix: r.nextInt(in: 1...99))
          case 6: return .switchFocus(appIdx: r.nextInt(in: 0...3))
          case 7: return .addCmdNWindow(appIdx: r.nextInt(in: 0...3), newWid: r.nextInt(in: 8000...8999))
          case 8: return .closeExtraWindow(appIdx: r.nextInt(in: 0...3))
          case 9: return .addMessage(entityIdx: r.nextInt(in: 0...2), streaming: r.nextBool(), textId: r.nextInt(in: 1...50))
          case 10: return .toggleRunningAgent(agentIdx: r.nextInt(in: 0...1))
          case 11: return .setAlias(keyIdx: r.nextInt(in: 0...2), alias: r.nextBool() ? "别名\(r.nextInt(in: 1...9))" : nil)
          case 12: return .removeApp(appIdx: r.nextInt(in: 0...3))
          case 13: return .addApp(pid: r.nextInt(in: 3000...3099), bidIdx: r.nextInt(in: 0...(bundlePool.count - 1)))
          default: return r.nextBool() ? .nanNow : .resetCache
          }
        }
      },
      shrink: { ops in PBTShrink.array(ops).filter { !$0.isEmpty } },
      property: { ops in
        let agents: [DiscoveredAgent] = [
          DiscoveredAgent(id: "agent-claude", name: "Claude", bundleId: BundleID.claude, appPath: "/Applications/Claude.app", modeLabel: "Claude Code", cwd: "/tmp", cliCommand: "claude", source: "builtin", running: true),
          DiscoveredAgent(id: "agent-codex", name: "Codex", bundleId: "local.cli.codex", appPath: nil, modeLabel: "Codex CLI", cwd: "/tmp", cliCommand: "codex", source: "cli", running: false),
        ]
        var apps: [RunningApp] = [
          RunningApp(
            pid: 2001, name: "Claude", bundleId: BundleID.claude, appPath: "/Applications/Claude.app",
            isActive: true, windowCount: 1, primaryWindowId: 1001, windowTitle: "Claude Chat",
            bounds: WindowBounds(x: 0, y: 44, width: 720, height: 812),
            windows: [AppWindowInfo(windowId: 1001, title: "Claude Chat", bounds: WindowBounds(x: 0, y: 44, width: 720, height: 812), pid: 2001)],
            processName: "Claude", dockBadgeLabel: nil
          ),
          RunningApp(
            pid: 2002, name: "Safari", bundleId: "com.apple.Safari", appPath: "/Applications/Safari.app",
            isActive: false, windowCount: 1, primaryWindowId: 1002, windowTitle: "Docs - Safari",
            bounds: WindowBounds(x: 726, y: 44, width: 714, height: 812),
            windows: [AppWindowInfo(windowId: 1002, title: "Docs - Safari", bounds: WindowBounds(x: 726, y: 44, width: 714, height: 812), pid: 2002)],
            processName: "Safari", dockBadgeLabel: nil
          ),
          RunningApp(
            pid: 2003, name: "微信", bundleId: BundleID.wechat, appPath: "/Applications/WeChat.app",
            isActive: false, windowCount: 1, primaryWindowId: 1003, windowTitle: "微信",
            bounds: WindowBounds(x: 100, y: 100, width: 900, height: 700),
            windows: [AppWindowInfo(windowId: 1003, title: "微信", bounds: WindowBounds(x: 100, y: 100, width: 900, height: 700), pid: 2003)],
            processName: "WeChat", dockBadgeLabel: "2"
          ),
        ]
        var messages: [StoredMessage] = []
        var runningAgentIds: Set<String> = []
        var aliases: [String: String] = [:]
        var lastActive: [String: Double] = [:]
        var now: Double = 10_000.0
        var cache = EntityMerger.MergeCache()

        // Seed round 0 (expected cache miss)
        let initInput = EntityMerger.Input(
          agents: agents, runningApps: apps, messages: messages,
          runningAgentIds: runningAgentIds, windowAliases: aliases,
          lastActiveAtById: lastActive, projectRoot: "/tmp", now: now
        )
        let r0 = EntityMerger.mergeIncremental(initInput, cache: &cache)
        let ref0 = EntityMerger.merge(initInput)
        if r0.cacheHit { return "BUG-128 regression: cold mergeIncremental reported cacheHit==true!" }
        if let diff = bitExactEqual(r0.output, ref0) {
          return "BUG-128 regression (round 0): \(diff)"
        }
        lastActive = r0.output.lastActiveAtById

        var prevHadNaN = false

        for (step, op) in ops.enumerated() {
          var expectHit = false
          switch op {
          case .unchangedPoll(let dt):
            now += dt
            expectHit = !prevHadNaN && cache.fingerprint != nil

          case .driftBounds1px(let idx):
            if !apps.isEmpty {
              let i = idx % apps.count
              let a = apps[i]
              let nb = a.bounds.map { WindowBounds(x: $0.x + 1, y: $0.y, width: $0.width, height: $0.height) }
              let nwins = a.windows?.map { AppWindowInfo(windowId: $0.windowId, title: $0.title, bounds: WindowBounds(x: $0.bounds.x + 1, y: $0.bounds.y, width: $0.bounds.width, height: $0.bounds.height), pid: $0.pid) }
              apps[i] = RunningApp(pid: a.pid, name: a.name, bundleId: a.bundleId, appPath: a.appPath, isActive: a.isActive, windowCount: a.windowCount, primaryWindowId: a.primaryWindowId, windowTitle: a.windowTitle, bounds: nb, windows: nwins, processName: a.processName, dockBadgeLabel: a.dockBadgeLabel)
            }

          case .changeTitle(let idx, let sfx):
            if !apps.isEmpty {
              let i = idx % apps.count
              let a = apps[i]
              let newT = "\(a.name) #\(sfx)"
              let nwins = a.windows?.enumerated().map { wi, w in AppWindowInfo(windowId: w.windowId, title: wi == 0 ? newT : w.title, bounds: w.bounds, pid: w.pid) }
              apps[i] = RunningApp(pid: a.pid, name: a.name, bundleId: a.bundleId, appPath: a.appPath, isActive: a.isActive, windowCount: a.windowCount, primaryWindowId: a.primaryWindowId, windowTitle: newT, bounds: a.bounds, windows: nwins, processName: a.processName, dockBadgeLabel: a.dockBadgeLabel)
            }

          case .switchFocus(let idx):
            if !apps.isEmpty {
              let target = idx % apps.count
              apps = apps.enumerated().map { i, a in
                RunningApp(pid: a.pid, name: a.name, bundleId: a.bundleId, appPath: a.appPath, isActive: i == target, windowCount: a.windowCount, primaryWindowId: a.primaryWindowId, windowTitle: a.windowTitle, bounds: a.bounds, windows: a.windows, processName: a.processName, dockBadgeLabel: a.dockBadgeLabel)
              }
            }

          case .addCmdNWindow(let idx, let newWid):
            if !apps.isEmpty {
              let i = idx % apps.count
              let a = apps[i]
              var wins = a.windows ?? []
              if !wins.contains(where: { $0.windowId == newWid }) {
                let nb = WindowBounds(x: 120, y: 80, width: 700, height: 540)
                wins.insert(AppWindowInfo(windowId: newWid, title: "New Doc \(newWid)", bounds: nb, pid: a.pid), at: 0)
                apps[i] = RunningApp(pid: a.pid, name: a.name, bundleId: a.bundleId, appPath: a.appPath, isActive: a.isActive, windowCount: wins.count, primaryWindowId: newWid, windowTitle: "New Doc \(newWid)", bounds: nb, windows: wins, processName: a.processName, dockBadgeLabel: a.dockBadgeLabel)
              }
            }

          case .closeExtraWindow(let idx):
            if !apps.isEmpty {
              let i = idx % apps.count
              let a = apps[i]
              if var wins = a.windows, wins.count > 1 {
                wins.removeFirst()
                apps[i] = RunningApp(pid: a.pid, name: a.name, bundleId: a.bundleId, appPath: a.appPath, isActive: a.isActive, windowCount: wins.count, primaryWindowId: wins.first?.windowId, windowTitle: wins.first?.title ?? a.name, bounds: wins.first?.bounds, windows: wins, processName: a.processName, dockBadgeLabel: a.dockBadgeLabel)
              }
            }

          case .addMessage(let eIdx, let streaming, let tId):
            let eid = ["agent-claude", "agent-codex", "app-com-apple-safari"][eIdx % 3]
            messages.append(StoredMessage(id: "m-\(step)-\(tId)", entityId: eid, subId: "", role: "assistant", author: "A", text: "Msg \(tId)", timeLabel: "10:00", status: streaming ? "streaming" : "done", progress: nil, attachments: nil, createdAt: now))

          case .toggleRunningAgent(let aIdx):
            let aid = agents[aIdx % agents.count].id
            if runningAgentIds.contains(aid) { runningAgentIds.remove(aid) } else { runningAgentIds.insert(aid) }

          case .setAlias(let kIdx, let val):
            let eid = ["agent-claude", "app-com-apple-safari", EntityID.wechat][kIdx % 3]
            aliases[eid] = val

          case .removeApp(let idx):
            if !apps.isEmpty { apps.remove(at: idx % apps.count) }

          case .addApp(let pid, let bIdx):
            let (bid, name) = bundlePool[bIdx % bundlePool.count]
            let wid = 6000 + step
            let b = WindowBounds(x: 40, y: 60, width: 640, height: 480)
            apps.append(RunningApp(pid: pid, name: name, bundleId: bid, appPath: "/Applications/\(name).app", isActive: false, windowCount: 1, primaryWindowId: wid, windowTitle: "\(name) Main", bounds: b, windows: [AppWindowInfo(windowId: wid, title: "\(name) Main", bounds: b, pid: pid)], processName: name, dockBadgeLabel: nil))

          case .nanNow:
            now = .nan

          case .resetCache:
            cache.reset()
          }

          let runNow = now.isFinite ? now : (op == .nanNow ? Double.nan : 10_000.0 + Double(step))
          let input = EntityMerger.Input(
            agents: agents, runningApps: apps, messages: messages,
            runningAgentIds: runningAgentIds, windowAliases: aliases,
            lastActiveAtById: lastActive, projectRoot: "/tmp", now: runNow
          )
          let hitsBefore = cache.cacheHits
          let missesBefore = cache.cacheMisses
          let inc = EntityMerger.mergeIncremental(input, cache: &cache)
          let ref = EntityMerger.merge(input)

          if let diff = bitExactEqual(inc.output, ref) {
            return "BUG-128 regression at step \(step) (\(op), hit=\(inc.cacheHit)): \(diff)"
          }
          if expectHit {
            if !inc.cacheHit || cache.cacheHits != hitsBefore + 1 || cache.cacheMisses != missesBefore {
              return "BUG-128 regression at step \(step) (\(op)): unchanged round missed fingerprint short-circuit (hit=\(inc.cacheHit), hits=\(cache.cacheHits), misses=\(cache.cacheMisses))!"
            }
          }
          if !now.isFinite { now = 10_000.0 + Double(step) }
          lastActive = inc.output.lastActiveAtById
          prevHadNaN = lastActive.values.contains { $0.isNaN }
        }
        return nil
      }
    )
  }
}
