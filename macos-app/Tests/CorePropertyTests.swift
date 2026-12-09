import CoreGraphics
import Foundation

// MARK: - Core Pure Logic Property-Based Tests (PROP-BUG-001 .. PROP-BUG-016 + Prover Invariants)

enum CorePropertyTests {
  static func run() {
    print("CorePropertyTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug001_FocusRailOrderSWO()
    propBug002_StageLayoutGeometryAndNaN()
    propInv005_CropROIClamped()
    propInv006_MultiDisplayResolutionAndShadow()
    propBug003_RibbonReorderAlignmentAndFit()
    propBug004_RibbonOffsetForFractionNaNAndOverflow()
    propBug005_EntityMergerAppIdInjectivity()
    propBug006_EntityMergerGlobalUniquenessAndActiveWindow()
    propBug007_TranscriptIncrementalOversizedAndPartial()
    propBug008_SystemDockReaderURLAndCaseExclusion()
    propBug009_AppQuotaNumericOverflowAndBounds()
    propBug010_QuotaMergerCaseCollisionBalanceFreshnessAndToken()
    propBug011_QuotaFormatShortResetExactHour()
    propBug012_AppQuotaNaNRejectionAndCheckpointOrder()
    propBug013_AppQuotaDeterministicSortOnEqualUpdatedAt()
    propBug014_StorageServiceClampAndBoundedLoad()
    propBug015_AgentActivityFeedUniqueIDsLimitsAndThinking()
    propBug016_FileTailReaderCRLFZeroAndBoundary()
    propInv030_AppProfileAndMarkdownHelpers()
    propBug084_FlushOuterSixPtColumnGutterAndFourPtDrawerGap()
    propBug091_RibbonNeighborPrewarmIds()
    propBug103_Symmetric44ptChromeAndDegenerateHeights()
  }

  // MARK: - PROP-BUG-001 (FocusRailOrder — Strict Weak Ordering, INV-014, INV-015)

  struct FocusCase: CustomStringConvertible {
    let candidates: [FocusRailCandidate]
    let usage: [String: FocusUsageStat]
    let now: Double
    var description: String {
      let summary = candidates.map { c in
        let s = usage[c.id]?.score ?? 0
        return "\(c.id)(g=\(FocusRailOrder.group(c)),s=\(s),last=\(c.lastActiveAt),name=\(c.name))"
      }.joined(separator: ", ")
      return "now=\(now) [\(summary)]"
    }
  }

  private static func propBug001_FocusRailOrderSWO() {
    let now = 1_000_000.0
    // Exact Z3 INV-014 3-cycle + Audit Blueprint 3-cycle + NaN/Inf + Identical-key tie-breaker
    let z3Cycle = FocusCase(
      candidates: [
        FocusRailCandidate(id: "A", name: "Same", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 0.0),
        FocusRailCandidate(id: "B", name: "Same", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 0.0005),
        FocusRailCandidate(id: "C", name: "Same", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 0.00025),
      ],
      usage: [
        "A": FocusUsageStat(score: 0.00125, last: now),
        "B": FocusUsageStat(score: 0.0, last: now),
        "C": FocusUsageStat(score: 0.00025, last: now),
      ],
      now: now
    )
    let blueprintCycle = FocusCase(
      candidates: [
        FocusRailCandidate(id: "A", name: "Same", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 100),
        FocusRailCandidate(id: "B", name: "Same", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 50),
        FocusRailCandidate(id: "C", name: "Same", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 10),
      ],
      usage: [
        "A": FocusUsageStat(score: 1.0000, last: now),
        "B": FocusUsageStat(score: 1.0008, last: now),
        "C": FocusUsageStat(score: 1.0016, last: now),
      ],
      now: now
    )
    let nanAndTieCase = FocusCase(
      candidates: [
        FocusRailCandidate(id: "id-3", name: "App", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: .nan),
        FocusRailCandidate(id: "id-1", name: "App", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 100),
        FocusRailCandidate(id: "id-2", name: "App", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: 100),
        FocusRailCandidate(id: "id-4", name: "App", isActive: false, isStreaming: false, unreadCount: 0, isRunning: true, hasWindow: true, lastActiveAt: .infinity),
      ],
      usage: [
        "id-3": FocusUsageStat(score: .nan, last: now),
        "id-1": FocusUsageStat(score: 2.0, last: now),
        "id-2": FocusUsageStat(score: 2.0, last: now),
        "id-4": FocusUsageStat(score: .infinity, last: .nan),
      ],
      now: now
    )

    PBT.forAll(
      "PROP-BUG-001",
      "FocusRailOrder strict weak ordering, permutation invariance, NaN & pruned(limit<=0) safety",
      adversarialSeeds: [z3Cycle, blueprintCycle, nanAndTieCase],
      generate: { rng in
        let n = rng.nextInt(in: 3...16)
        let nowVal = rng.nextBool() ? 1_000_000.0 : rng.nextDouble(in: 0...2_000_000)
        var items: [FocusRailCandidate] = []
        var usage: [String: FocusUsageStat] = [:]
        let names = ["Same", "Alpha", "Beta", "微信"]
        for i in 0..<n {
          let id = "item-\(i)"
          let score: Double = rng.nextInt(in: 0...4) == 0
            ? rng.nextAdversarialDouble(in: -1...5)
            : rng.nextTightClusterDouble(around: 1.0, radius: 0.0025)
          let lastStat = nowVal - rng.nextDouble(in: -10...1000)
          usage[id] = FocusUsageStat(score: score, last: lastStat)
          let lastAct = rng.nextInt(in: 0...6) == 0
            ? rng.nextAdversarialDouble(in: 0...100)
            : Double(rng.nextInt(in: 0...5)) * 10.0
          items.append(FocusRailCandidate(
            id: id,
            name: rng.choose(names),
            isActive: rng.nextInt(in: 0...5) == 0,
            isStreaming: rng.nextInt(in: 0...6) == 0,
            unreadCount: rng.nextInt(in: 0...5) == 0 ? rng.nextInt(in: 1...3) : 0,
            isRunning: rng.nextInt(in: 0...4) != 0,
            hasWindow: rng.nextInt(in: 0...3) != 0,
            lastActiveAt: lastAct
          ))
        }
        return FocusCase(candidates: items, usage: usage, now: nowVal)
      },
      shrink: { c in
        PBTShrink.array(c.candidates).filter { $0.count >= 2 }.map {
          FocusCase(candidates: $0, usage: c.usage, now: c.now)
        }
      },
      property: { c in
        // 1. Direct Strict Weak Ordering axioms on FocusRailOrder.compare
        if let err = PBT.verifyStrictWeakOrdering(c.candidates, by: { a, b in
          FocusRailOrder.compare(a, b, usage: c.usage, now: c.now)
        }) {
          return err
        }

        // 2. Permutation invariance on FocusRailOrder.order
        let canonical = FocusRailOrder.order(c.candidates, usage: c.usage, now: c.now)
        if canonical.count != c.candidates.count || Set(canonical) != Set(c.candidates.map(\.id)) {
          return "output is not a permutation of input IDs"
        }
        var rng = SplitMix64(seed: 0x1234_5678 ^ UInt64(c.candidates.count))
        for _ in 0..<5 {
          let shuffled = rng.shuffle(c.candidates)
          let got = FocusRailOrder.order(shuffled, usage: c.usage, now: c.now)
          if got != canonical {
            return "permutation invariance violated: \(got) != \(canonical)"
          }
        }

        // 3. Group monotonicity
        let byId = Dictionary(uniqueKeysWithValues: c.candidates.map { ($0.id, $0) })
        for i in 0..<(canonical.count - 1) {
          let g1 = FocusRailOrder.group(byId[canonical[i]]!)
          let g2 = FocusRailOrder.group(byId[canonical[i + 1]]!)
          if g1 > g2 {
            return "group monotonicity violated: \(canonical[i])(g=\(g1)) before \(canonical[i + 1])(g=\(g2))"
          }
        }

        // 4. Decayed score finite >= 0 & pruned negative-limit safety + determinism
        for (_, stat) in c.usage {
          let d = FocusRailOrder.decayedScore(stat, now: c.now)
          if !d.isFinite || d < 0 {
            return "decayedScore non-finite or negative: \(d) for \(stat)"
          }
        }
        if !FocusRailOrder.pruned(c.usage, now: c.now, limit: -5).isEmpty {
          return "pruned(limit: -5) must return empty"
        }
        if !FocusRailOrder.pruned(c.usage, now: c.now, limit: 0).isEmpty {
          return "pruned(limit: 0) must return empty"
        }
        let lim = max(1, c.usage.count / 2)
        let p1 = FocusRailOrder.pruned(c.usage, now: c.now, limit: lim)
        let p2 = FocusRailOrder.pruned(c.usage, now: c.now, limit: lim)
        if Set(p1.keys) != Set(p2.keys) || p1.count > lim {
          return "pruned non-deterministic or exceeded limit"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-002 (StageLayout — Disjointness, Equal-Width, NaN & Clamp, INV-001..004)

  private static func isFiniteRect(_ r: CGRect) -> Bool {
    r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite
      && r.minX.isFinite && r.minY.isFinite && r.maxX.isFinite && r.maxY.isFinite
  }

  private static func rectsOverlap(_ a: CGRect, _ b: CGRect) -> Bool {
    guard a.width > 0 && a.height > 0 && b.width > 0 && b.height > 0 else { return false }
    return a.minX < b.maxX && b.minX < a.maxX && a.minY < b.maxY && b.minY < a.maxY
  }

  private static func propBug002_StageLayoutGeometryAndNaN() {
    // 2a. StageLayout.compute disjointness & containment
    let computeSeeds: [(CGRect, Bool)] = [
      (CGRect(x: 0, y: 0, width: 649, height: 441), true),   // Z3 INV-001b witness
      (CGRect(x: 0, y: 0, width: 641, height: 441), true),
      (CGRect(x: 0, y: 0, width: 655, height: 441), true),
      (CGRect(x: 0, y: 0, width: 660, height: 424), true),
      (CGRect(x: 0, y: 0, width: 800, height: 300), true),   // height < 424
      (CGRect(x: 0, y: 0, width: 400, height: 200), true),
      (CGRect(x: 0, y: 0, width: 0, height: 0), true),
      (CGRect(x: -1920, y: -200, width: 1920, height: 1050), true),
      (CGRect(x: CGFloat.nan, y: 0, width: 1440, height: 900), true),
      (CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 900), false),
      (CGRect(x: 100, y: 100, width: -500, height: -400), true),
    ]
    PBT.forAll(
      "PROP-BUG-002a",
      "StageLayout.compute zero overlap (incl. 640<W<660, H<424) & NaN/negative safety",
      adversarialSeeds: computeSeeds,
      generate: { rng in
        (rng.nextCGRect(adversarial: true), rng.nextBool())
      },
      shrink: { pair in
        PBTShrink.cgRect(pair.0).map { ($0, pair.1) }
      },
      property: { (vis, hasDrawer) in
        let l = StageLayout.compute(visible: vis, hasRightDrawer: hasDrawer)
        let rects = [l.topBar, l.stageSlot, l.ribbonScrollBar, l.rightDrawer, l.leftRail]
        for r in rects {
          if !isFiniteRect(r) || r.width < 0 || r.height < 0 {
            return "non-finite or negative dimension in output: \(r)"
          }
        }
        if rectsOverlap(l.stageSlot, l.topBar) {
          return "stageSlot \(l.stageSlot) overlaps topBar \(l.topBar)"
        }
        if rectsOverlap(l.stageSlot, l.ribbonScrollBar) {
          return "stageSlot \(l.stageSlot) overlaps ribbonScrollBar \(l.ribbonScrollBar)"
        }
        if l.showsRightDrawer && rectsOverlap(l.stageSlot, l.rightDrawer) {
          return "stageSlot \(l.stageSlot) overlaps rightDrawer \(l.rightDrawer)"
        }
        if l.showsRightDrawer && rectsOverlap(l.rightDrawer, l.topBar) {
          return "rightDrawer \(l.rightDrawer) overlaps topBar \(l.topBar)"
        }
        if l.showsRightDrawer && rectsOverlap(l.rightDrawer, l.ribbonScrollBar) {
          return "rightDrawer \(l.rightDrawer) overlaps ribbonScrollBar \(l.ribbonScrollBar)"
        }
        let vStd = vis.standardized
        if isFiniteRect(vis) && vStd.width >= 660 && vStd.height >= 424
          && (vStd.maxX - vStd.minX) >= 660 && (vStd.maxY - vStd.minY) >= 424
          && vStd.minX.ulp < 1.0 && vStd.minY.ulp < 1.0 && vStd.maxX.ulp < 1.0 && vStd.maxY.ulp < 1.0 {
          if l.stageSlot.width <= 0 || l.stageSlot.height <= 0 {
            return "valid visible \(vis) yielded empty stageSlot \(l.stageSlot)"
          }
          // INV-001d: Zero-edge-gap flush geometry & exact 2D area conservation
          let v = vis.standardized
          if abs(l.topBar.minX - v.minX) > 1e-6 || abs(l.topBar.maxX - v.maxX) > 1e-6 || abs(l.topBar.maxY - v.maxY) > 1e-6 {
            return "topBar not flush to visible edges: \(l.topBar) in \(v)"
          }
          if abs(l.ribbonScrollBar.minX - v.minX) > 1e-6 || abs(l.ribbonScrollBar.maxX - v.maxX) > 1e-6 || abs(l.ribbonScrollBar.minY - v.minY) > 1e-6 {
            return "ribbonScrollBar not flush to visible edges: \(l.ribbonScrollBar) in \(v)"
          }
          if abs(l.stageSlot.minX - v.minX) > 1e-6 || abs(l.stageSlot.minY - l.ribbonScrollBar.maxY) > 1e-6 || abs(l.stageSlot.maxY - l.topBar.minY) > 1e-6 {
            return "stageSlot has edge gap: slot=\(l.stageSlot) top=\(l.topBar) bot=\(l.ribbonScrollBar)"
          }
          if l.showsRightDrawer {
            if abs((l.rightDrawer.minX - l.stageSlot.maxX) - StageLayout.drawerGap) > 1e-6 || abs(l.rightDrawer.maxX - v.maxX) > 1e-6 {
              return "rightDrawer gap/flush violated: slot=\(l.stageSlot) drawer=\(l.rightDrawer) vis=\(v)"
            }
          } else if abs(l.stageSlot.maxX - v.maxX) > 1e-6 {
            return "stageSlot right edge not flush: \(l.stageSlot) in \(v)"
          }
          // INV-044 (#116): Unified single 44pt top bar across ALL 4 (showQuota, showMarquee) states + exact 2D area conservation
          for (sq, sm) in [(true, true), (true, false), (false, true), (false, false)] {
            let effH = StageLayout.effectiveTopBarHeight(showQuota: sq, showMarquee: sm)
            if effH != 44.0 {
              return "INV-044 violation: effectiveTopBarHeight(\(sq),\(sm))=\(effH) != 44"
            }
            let unified = StageLayout.compute(visible: vis, hasRightDrawer: hasDrawer, topBarHeight: effH)
            if abs(unified.topBar.height - 44.0) > 1e-6 || abs(unified.stageSlot.height - l.stageSlot.height) > 1e-6 {
              return "unified 44pt top bar diverged for (\(sq),\(sm)): \(unified)"
            }
          }
          let totalArea = l.topBar.width * l.topBar.height
            + l.ribbonScrollBar.width * l.ribbonScrollBar.height
            + l.stageSlot.width * l.stageSlot.height
            + (l.showsRightDrawer ? (l.rightDrawer.width + StageLayout.drawerGap) * l.rightDrawer.height : 0)
          let expectedArea = v.width * v.height
          if abs(totalArea - expectedArea) > max(1.0, expectedArea * 1e-9) {
            return "2D area conservation violated: sum=\(totalArea) vs W*H=\(expectedArea)"
          }
        }
        return nil
      }
    )

    // 2b. ribbonColumns & fitRibbonColumnsZeroOverlap (INV-002a..d)
    struct RibbonColsCase {
      let slot: CGRect
      let minWidths: [CGFloat]
    }
    let colsSeeds: [RibbonColsCase] = [
      RibbonColsCase(slot: CGRect(x: 0, y: 0, width: 20, height: 600), minWidths: [0, 0, 0]),       // INV-002d width<=20
      RibbonColsCase(slot: CGRect(x: 0, y: 0, width: 1000, height: 600), minWidths: [.nan, 400]),   // INV-002d NaN
      RibbonColsCase(slot: CGRect(x: 0, y: 0, width: 1000, height: 600), minWidths: [400, .nan]),
      RibbonColsCase(slot: CGRect(x: 0, y: 0, width: 1000, height: 600), minWidths: [.infinity, 300]),
      RibbonColsCase(slot: CGRect(x: 0, y: 0, width: 0, height: 600), minWidths: [0]),               // n==1 empty slot
      RibbonColsCase(slot: CGRect(x: 0, y: 0, width: -100, height: 600), minWidths: [0]),
      RibbonColsCase(slot: CGRect(x: CGFloat.nan, y: 0, width: 1416, height: 670), minWidths: [300, 300]),
      RibbonColsCase(slot: CGRect(x: 12, y: 46, width: 1416, height: 670), minWidths: [468, 468, 468]),
      RibbonColsCase(slot: CGRect(x: 12, y: 46, width: 1416, height: 670), minWidths: [470, 470, 470]),
      RibbonColsCase(slot: CGRect(x: 12, y: 46, width: 1416, height: 670), minWidths: [473, 300, 300]),
    ]
    PBT.forAll(
      "PROP-BUG-002b",
      "StageLayout ribbonColumns & fitRibbonColumnsZeroOverlap equal-width, zero-overlap & NaN rejection",
      adversarialSeeds: colsSeeds,
      generate: { rng in
        let slot = rng.nextCGRect(adversarial: true)
        let n = rng.nextInt(in: 0...4)
        var mins: [CGFloat] = []
        for _ in 0..<n {
          let w: CGFloat = rng.nextInt(in: 0...5) == 0
            ? rng.nextAdversarialCGFloat(in: -50...900)
            : rng.nextCGFloat(in: 0...800)
          mins.append(w)
        }
        return RibbonColsCase(slot: slot, minWidths: mins)
      },
      property: { c in
        let hasNonFiniteMin = c.minWidths.contains { !$0.isFinite }
        let slotValid = isFiniteRect(c.slot) && c.slot.width > 0 && c.slot.height > 0

        // Check ribbonColumns(in:count:)
        let fixedCols = StageLayout.ribbonColumns(in: c.slot, count: c.minWidths.count)
        for r in fixedCols {
          if !isFiniteRect(r) || r.width <= 0 || r.height <= 0 {
            return "ribbonColumns(count:) returned non-positive/non-finite rect \(r)"
          }
        }
        if fixedCols.count > 1 {
          if Set(fixedCols.map(\.width)).count != 1 { return "ribbonColumns(count:) not equal width" }
          for (a, b) in zip(fixedCols, fixedCols.dropFirst()) {
            if b.minX - a.maxX < StageLayout.columnGap - 1e-6 {
              return "ribbonColumns(count:) violated 6pt gutter: gap=\(b.minX - a.maxX)"
            }
          }
          if fixedCols.last!.maxX > c.slot.maxX + 1e-6 { return "ribbonColumns(count:) exceeded slot" }
        }

        // Check ribbonColumns(in:minWidths:) & fitRibbonColumnsZeroOverlap
        let rMin = StageLayout.ribbonColumns(in: c.slot, minWidths: c.minWidths)
        let rFit = StageLayout.fitRibbonColumnsZeroOverlap(in: c.slot, minWidths: c.minWidths)

        if c.minWidths.isEmpty {
          if let cols = rMin, !cols.isEmpty { return "ribbonColumns(minWidths: []) returned non-empty \(cols)" }
          if let cols = rFit, !cols.isEmpty { return "fitRibbonColumnsZeroOverlap(minWidths: []) returned non-empty \(cols)" }
          return nil
        }
        if hasNonFiniteMin || !slotValid {
          if rMin != nil { return "ribbonColumns(minWidths:) accepted invalid/non-finite input" }
          if rFit != nil { return "fitRibbonColumnsZeroOverlap accepted invalid/non-finite input" }
          return nil
        }

        for (label, optCols) in [("ribbonColumns", rMin), ("fitZeroOverlap", rFit)] {
          guard let cols = optCols else { continue }
          if cols.count != c.minWidths.count { return "\(label) count mismatch" }
          if Set(cols.map(\.width)).count != 1 { return "\(label) widths not strictly equal: \(cols.map(\.width))" }
          let colW = cols[0].width
          if !colW.isFinite || colW <= 0 { return "\(label) non-positive colW \(colW)" }
          for (i, mw) in c.minWidths.enumerated() where mw > 0 {
            if colW + 1e-6 < ceil(mw) {
              return "\(label) violated minWidth[\(i)]=\(mw) with colW=\(colW)"
            }
          }
          if cols.first!.minX < c.slot.minX - 1e-6 || cols.last!.maxX > c.slot.maxX + 1e-6 {
            return "\(label) outside slot \(c.slot): \(cols)"
          }
          for (a, b) in zip(cols, cols.dropFirst()) {
            if b.minX - a.maxX < StageLayout.columnGap - 1e-6 {
              return "\(label) violated >= 6pt gutter: \(a) vs \(b) (gap=\(b.minX - a.maxX))"
            }
          }
        }

        // Permutation invariance on minWidths
        if c.minWidths.count > 1 {
          let rev = Array(c.minWidths.reversed())
          let revFit = StageLayout.fitRibbonColumnsZeroOverlap(in: c.slot, minWidths: rev)
          if (rFit == nil) != (revFit == nil) || (rFit?.map(\.width) != revFit?.map(\.width)) {
            return "fitRibbonColumnsZeroOverlap not permutation invariant on minWidths"
          }
        }
        return nil
      }
    )

    // 2c. clampPopupRect NaN, non-standardized & idempotence (INV-004a/b)
    struct ClampCase {
      let rect: CGRect
      let safe: CGRect
      let stage: CGRect
    }
    let stageStd = CGRect(x: 0, y: 30, width: 1440, height: 870)
    let safeStd = CGRect(x: 12, y: 156, width: 1416, height: 621)
    let clampSeeds: [ClampCase] = [
      ClampCase(rect: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 500), safe: safeStd, stage: stageStd),  // Z3 INV-004b
      ClampCase(rect: CGRect(x: CGFloat.nan, y: CGFloat.infinity, width: 400, height: -CGFloat.infinity), safe: safeStd, stage: stageStd),
      ClampCase(rect: CGRect(x: 500, y: 500, width: -300, height: -200), safe: safeStd, stage: stageStd),
      ClampCase(rect: CGRect(x: 900, y: 900, width: 400, height: 300), safe: CGRect(x: 10, y: 10, width: 80, height: 80), stage: stageStd),
      ClampCase(rect: CGRect(x: 200, y: 200, width: 2000, height: 1500), safe: safeStd, stage: stageStd),
    ]
    PBT.forAll(
      "PROP-BUG-002c",
      "StageLayout.clampPopupRect NaN-safe, standardized, contained & idempotent",
      adversarialSeeds: clampSeeds,
      generate: { rng in
        let safe = CGRect(
          x: rng.nextCGFloat(in: -1000...1000),
          y: rng.nextCGFloat(in: -500...500),
          width: rng.nextCGFloat(in: 20...2000),
          height: rng.nextCGFloat(in: 20...1200)
        )
        let stage = safe.insetBy(dx: -12, dy: -60)
        return ClampCase(rect: rng.nextCGRect(adversarial: true), safe: safe, stage: stage)
      },
      property: { c in
        let out = StageLayout.clampPopupRect(c.rect, into: c.safe, stageBounds: c.stage)
        if !isFiniteRect(out) { return "clampPopupRect returned non-finite rect \(out)" }
        if out.width < 0 || out.height < 0 { return "clampPopupRect returned non-standardized rect \(out)" }
        if c.safe.width > 0 && c.safe.height > 0 {
          if out.minX < c.safe.minX - 1e-6 || out.maxX > c.safe.maxX + 1e-6 ||
             out.minY < c.safe.minY - 1e-6 || out.maxY > c.safe.maxY + 1e-6 {
            return "clamped \(out) escaped safeRect \(c.safe)"
          }
          // Idempotence
          let out2 = StageLayout.clampPopupRect(out, into: c.safe, stageBounds: c.stage)
          if abs(out2.minX - out.minX) > 1e-6 || abs(out2.minY - out.minY) > 1e-6 ||
             abs(out2.width - out.width) > 1e-6 || abs(out2.height - out.height) > 1e-6 {
            return "clampPopupRect not idempotent: \(out) -> \(out2)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-INV-005 (CropROI.clamped IEEE-754) & PROP-INV-006 (Multi-Display & Shadow)

  private static func propInv005_CropROIClamped() {
    let seeds = [
      CropROI(x: .nan, y: .nan, width: .nan, height: .nan),
      CropROI(x: .infinity, y: -.infinity, width: .infinity, height: -.infinity),
      CropROI(x: 0.95, y: 0.95, width: 0.5, height: 0.5),
      CropROI(x: -1, y: -1, width: 0.01, height: 0.01),
    ]
    PBT.forAll(
      "PROP-INV-005",
      "CropROI.clamped() unit-square containment, idempotence & NaN/Inf safety",
      adversarialSeeds: seeds,
      generate: { rng in
        CropROI(
          x: rng.nextAdversarialDouble(in: -2...2),
          y: rng.nextAdversarialDouble(in: -2...2),
          width: rng.nextAdversarialDouble(in: -2...2),
          height: rng.nextAdversarialDouble(in: -2...2)
        )
      },
      property: { roi in
        let c = roi.clamped()
        if !c.x.isFinite || !c.y.isFinite || !c.width.isFinite || !c.height.isFinite {
          return "non-finite clamped ROI \(c)"
        }
        if c.width < 0.18 - 1e-9 || c.width > 1.0 + 1e-9 || c.height < 0.18 - 1e-9 || c.height > 1.0 + 1e-9 {
          return "clamped width/height out of [0.18, 1]: \(c)"
        }
        if c.x < -1e-9 || c.y < -1e-9 || c.x + c.width > 1.0 + 1e-9 || c.y + c.height > 1.0 + 1e-9 {
          return "clamped ROI escapes [0,1]^2: \(c)"
        }
        if c.clamped() != c {
          return "clamped() not idempotent: \(c) -> \(c.clamped())"
        }
        return nil
      }
    )
  }

  private static func propInv006_MultiDisplayResolutionAndShadow() {
    // Multi-display cycle + shadow bleed immunity (INV-003c, INV-006a/b)
    PBT.forAll(
      "PROP-INV-006",
      "Multi-display resolution priority, Hamiltonian cycle & 12pt inter-display shadow immunity",
      generate: { rng in
        let count = rng.nextInt(in: 0...5)
        var displays: [StageDisplayDescriptor] = []
        for i in 0..<count {
          let did = UInt32(10 + i * 7)
          let raw = rng.choose(["Studio Display", "Built-in Retina", "LG UltraFine"])
          displays.append(StageDisplayDescriptor(
            id: did,
            name: "\(raw) #\(i + 1)",
            rawName: raw,
            hardwareKey: rng.nextBool() ? "hw-\(did)" : "",
            widthPt: 1920,
            heightPt: 1080,
            isPrimary: i == 0
          ))
        }
        return displays
      },
      property: { (displays: [StageDisplayDescriptor]) in
        if displays.isEmpty {
          if StageLayout.nextStageDisplayID(available: displays, currentDisplayID: nil) != nil {
            return "nextStageDisplayID must be nil for empty displays"
          }
          if StageLayout.resolveStageDisplayID(
            available: [],
            preferredKey: "",
            preferredNameFallback: "",
            pinnedDisplayID: nil,
            mainWindowDisplayID: nil,
            activeMainDisplayID: nil
          ) != nil {
            return "resolveStageDisplayID must be nil for empty displays"
          }
          return nil
        }
        if displays.count == 1 {
          if StageLayout.nextStageDisplayID(available: displays, currentDisplayID: displays[0].id) != nil {
            return "nextStageDisplayID must be nil for 1 display"
          }
        } else {
          // Verify exact Hamiltonian k-cycle
          var cur: UInt32? = displays[0].id
          var visited: [UInt32] = []
          for _ in 0..<displays.count {
            guard let nxt = StageLayout.nextStageDisplayID(available: displays, currentDisplayID: cur) else {
              return "nextStageDisplayID returned nil for k=\(displays.count)"
            }
            if nxt == cur { return "nextStageDisplayID had fixed point \(nxt)" }
            visited.append(nxt)
            cur = nxt
          }
          if Set(visited) != Set(displays.map(\.id)) || cur != displays[0].id {
            return "nextStageDisplayID failed k-cycle: visited=\(visited)"
          }
        }
        // Shadow bleed <= 12pt must never trigger isForeignWindowInStage
        let stage = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let shadowLeft = CGRect(x: 1440 - 400 + 12, y: 100, width: 400, height: 500)
        if StageLayout.isForeignWindowInStage(windowRect: shadowLeft, stageBounds: stage) {
          return "12pt left shadow bleed falsely flagged as foreign"
        }
        let shadowTop = CGRect(x: 1500, y: 1080 - 12, width: 400, height: 300)
        if StageLayout.isForeignWindowInStage(windowRect: shadowTop, stageBounds: stage) {
          return "12pt top shadow bleed falsely flagged as foreign"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-003 (RibbonStrip.reorder Alignment & fitViewport, INV-008..012)

  struct ReorderCase: CustomStringConvertible {
    let allIds: [String]
    let pinnedIds: [String]
    let fromId: String
    let toIndex: Int
    let cap: Int
    var description: String {
      "all=\(allIds) pinned=\(pinnedIds) from=\(fromId) to=\(toIndex) cap=\(cap)"
    }
  }

  private static func propBug003_RibbonReorderAlignmentAndFit() {
    // Exact Z3/BMC INV-011b counterexample
    let inv011b = ReorderCase(allIds: ["A", "B", "C"], pinnedIds: ["B", "A"], fromId: "A", toIndex: 0, cap: 2)
    let inv011bCap3 = ReorderCase(allIds: ["A", "B", "C", "D"], pinnedIds: ["C", "A", "offline"], fromId: "A", toIndex: 0, cap: 3)
    let outOfBounds = ReorderCase(allIds: ["A", "B"], pinnedIds: ["B"], fromId: "B", toIndex: 99, cap: 1)

    PBT.forAll(
      "PROP-BUG-003",
      "RibbonStrip.reorder pinned-order alignment with viewport, zero snap-back & multiset preservation",
      adversarialSeeds: [inv011b, inv011bCap3, outOfBounds],
      generate: { rng in
        let n = rng.nextInt(in: 1...10)
        let ids = (0..<n).map { "w\($0)" }
        let allIds = rng.shuffle(ids)
        var pinned = rng.subset(ids, maxCount: min(n, 4))
        if rng.nextBool() { pinned.append("offline-pin") }
        pinned = rng.shuffle(pinned)
        let fromId = rng.choose(allIds)
        let toIndex = rng.nextInt(in: -2...(n + 2))
        let cap = rng.nextInt(in: 1...3)
        return ReorderCase(allIds: allIds, pinnedIds: pinned, fromId: fromId, toIndex: toIndex, cap: cap)
      },
      shrink: { c in
        if c.allIds.count <= 2 { return [] }
        return (0..<c.allIds.count).compactMap { idx -> ReorderCase? in
          var reduced = c.allIds
          let removed = reduced.remove(at: idx)
          if removed == c.fromId { return nil }
          return ReorderCase(
            allIds: reduced,
            pinnedIds: c.pinnedIds.filter { $0 != removed },
            fromId: c.fromId,
            toIndex: min(c.toIndex, reduced.count - 1),
            cap: c.cap
          )
        }
      },
      property: { c in
        let vpBefore = RibbonStrip.viewport(allIds: c.allIds, pinnedIds: c.pinnedIds, cap: c.cap, offset: 0)
        let resFromBase = RibbonStrip.reorder(orderedIds: c.allIds, pinnedIds: c.pinnedIds, fromId: c.fromId, toIndex: c.toIndex)
        let resFromVp = RibbonStrip.reorder(orderedIds: vpBefore.orderedIds, pinnedIds: c.pinnedIds, fromId: c.fromId, toIndex: c.toIndex)

        // 1. Both raw allIds and viewport-aligned orderedIds MUST yield identical normalized result
        if resFromBase != resFromVp {
          return "reorder(allIds) \(resFromBase) != reorder(vp.orderedIds) \(resFromVp)"
        }

        // 2. Exact unique element set preserved
        if Set(resFromBase.baseOrderIds) != Set(c.allIds) || resFromBase.baseOrderIds.count != Set(c.allIds).count {
          return "multiset corrupted: \(resFromBase.baseOrderIds) vs \(c.allIds)"
        }

        // 3. Offline pins preserved
        let aliveSet = Set(c.allIds)
        let offlineBefore = c.pinnedIds.filter { !aliveSet.contains($0) }
        let offlineAfter = resFromBase.pinnedIds.filter { !aliveSet.contains($0) }
        if Set(offlineBefore) != Set(offlineAfter) {
          return "offline pins lost: before=\(offlineBefore) after=\(offlineAfter)"
        }

        // 4. Target placement & ZERO SNAP-BACK across all caps 1..3
        let clampedTarget = max(0, min(c.toIndex, resFromBase.baseOrderIds.count - 1))
        if resFromBase.baseOrderIds[clampedTarget] != c.fromId {
          return "fromId '\(c.fromId)' not at clampedTarget \(clampedTarget): got \(resFromBase.baseOrderIds)"
        }
        for checkCap in 1...3 {
          let vpAfter = RibbonStrip.viewport(allIds: resFromBase.baseOrderIds, pinnedIds: resFromBase.pinnedIds, cap: checkCap, offset: 0)
          if vpAfter.orderedIds != resFromBase.baseOrderIds {
            return "snap-back at cap=\(checkCap): vpAfter.orderedIds=\(vpAfter.orderedIds) != base=\(resFromBase.baseOrderIds)"
          }
        }

        // 5. fitViewport invariants (INV-012)
        let slot = CGRect(x: 12, y: 60, width: 1416, height: 670)
        let fitted = RibbonStrip.fitViewport(
          allIds: resFromBase.baseOrderIds,
          pinnedIds: resFromBase.pinnedIds,
          desiredCap: c.cap,
          currentCap: c.cap,
          offset: 0,
          anchorId: c.fromId,
          slot: slot,
          minWidthForId: { $0 == c.fromId ? 520 : 350 }
        )
        if fitted.rects.count != fitted.viewport.visibleIds.count {
          return "fitViewport rects/visibleIds count mismatch"
        }
        if !fitted.viewport.visibleIds.contains(c.fromId) {
          return "fitViewport dropped anchorId \(c.fromId)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-004 (RibbonStrip.offsetForFraction NaN & Int.max, INV-013a/b)

  private static func propBug004_RibbonOffsetForFractionNaNAndOverflow() {
    let seeds: [(Double, Int)] = [
      (.nan, 5),                   // INV-013b NaN
      (.signalingNaN, 10),
      (.infinity, 5),
      (-.infinity, 5),
      (1.0, Int.max),              // INV-013b Int(2^63) trap!
      (0.9999999999999999, Int.max),
      (0.5, Int.max),
      (0.0, Int.max),
      (-1.0, 5),
      (2.0, 5),
      (0.5, 0),
      (0.5, -10),
    ]
    PBT.forAll(
      "PROP-BUG-004",
      "RibbonStrip.offsetForFraction NaN->0, Int.max overflow safety & monotonicity",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        let f = rng.nextAdversarialDouble(in: -0.5...1.5)
        let m: Int = rng.nextInt(in: 0...5) == 0
          ? rng.choose([Int.max, Int.max - 1, 0, -1, -100])
          : rng.nextInt(in: 0...50)
        return (f, m)
      },
      property: { (fraction, maxOffset) in
        let got = RibbonStrip.offsetForFraction(fraction, maxOffset: maxOffset)
        let upper = max(0, maxOffset)
        if got < 0 || got > upper {
          return "offset \(got) out of [0, \(upper)] for fraction=\(fraction)"
        }
        if !fraction.isFinite {
          if got != 0 {
            return "non-finite fraction \(fraction) returned \(got), expected 0"
          }
          return nil
        }
        if fraction <= 0 && got != 0 {
          return "fraction \(fraction) <= 0 returned \(got), expected 0"
        }
        if fraction >= 1 && maxOffset > 0 && got != maxOffset {
          return "fraction \(fraction) >= 1 returned \(got), expected \(maxOffset)"
        }
        if maxOffset > 0 && fraction >= 0 && fraction < 1 {
          let f2 = min(1.0, fraction + 0.05)
          let got2 = RibbonStrip.offsetForFraction(f2, maxOffset: maxOffset)
          if got2 < got {
            return "monotonicity violated: f1=\(fraction)->\(got) > f2=\(f2)->\(got2)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-005 (EntityMerger App ID Injectivity / WeCom Collision, INV-019)

  private static func makeApp(_ name: String, _ bid: String, pid: Int, active: Bool = false, windows: [(Int, String)] = [(1, "Main")]) -> RunningApp {
    let wins = windows.map { AppWindowInfo(windowId: $0.0, title: $0.1, bounds: WindowBounds(x: 0, y: 0, width: 800, height: 600)) }
    return RunningApp(
      pid: pid, name: name, bundleId: bid, appPath: "/Applications/\(name).app",
      isActive: active, windowCount: wins.count, primaryWindowId: wins.first?.windowId,
      windowTitle: wins.first?.title ?? "", bounds: wins.first?.bounds, windows: wins
    )
  }

  private static func propBug005_EntityMergerAppIdInjectivity() {
    let wechatCluster: [(String, String)] = [
      ("微信", "com.tencent.xinWeChat"),
      ("企业微信", "com.tencent.WeWorkMac"),
      ("微信开发者工具", "com.tencent.wechat.devtools"),
      ("微信开发者工具", "com.tencent.webplusdevtools"),
    ]
    let slugCollisionCluster: [(String, String)] = [
      ("FooDot", "com.foo.bar"),
      ("FooUnder", "com.foo_bar"),
      ("FooDash", "com.foo-bar"),
    ]
    PBT.forAll(
      "PROP-BUG-005",
      "EntityMerger distinct bundleIds never collide (incl. 企业微信 & punctuation slug variants)",
      adversarialSeeds: [wechatCluster, slugCollisionCluster],
      generate: { rng in
        let n = rng.nextInt(in: 2...7)
        var pairs: [(String, String)] = []
        var usedLower: Set<String> = [BundleID.macStage.lowercased()]
        for _ in 0..<n {
          let bid = rng.nextString(mode: .bundleId)
          let low = bid.lowercased()
          if low.isEmpty || usedLower.contains(low) { continue }
          usedLower.insert(low)
          let name = rng.choose(["微信", "企业微信", "微信开发者工具", "Google Chrome", "App", rng.nextString(maxLength: 8)])
          pairs.append((name, bid))
        }
        return pairs
      },
      property: { pairs in
        guard pairs.count >= 2 else { return nil }
        // 1. Direct entityId injectivity across distinct lowercased bundleIds
        var ids: [String] = []
        for (name, bid) in pairs {
          let eid = EntityMerger.entityId(forAppBundleId: bid, name: name)
          if bid.lowercased() == BundleID.wechat.lowercased() && eid != EntityID.wechat {
            return "real WeChat did not map to \(EntityID.wechat): got \(eid)"
          }
          if bid.lowercased() != BundleID.wechat.lowercased() && eid == EntityID.wechat {
            return "non-WeChat bundle '\(bid)' (name='\(name)') collided with \(EntityID.wechat)"
          }
          ids.append(eid)
        }
        if Set(ids).count != pairs.count {
          return "entityId collision across distinct bundleIds \(pairs) -> \(ids)"
        }

        // 2. Full EntityMerger.merge preserves all distinct apps
        let apps = pairs.enumerated().map { idx, p in
          makeApp(p.0, p.1, pid: 1000 + idx, windows: [(100 + idx, "Win")])
        }
        let out = EntityMerger.merge(.init(
          agents: [], runningApps: apps, messages: [], runningAgentIds: [],
          windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp/p", now: 1000
        ))
        if out.entities.count != apps.count {
          return "merge silently dropped apps: input=\(pairs.map(\.1)) emitted=\(out.entities.map(\.id))"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-006 (EntityMerger Global ID Uniqueness & Multi-Window Active, INV-016..018)

  private static func propBug006_EntityMergerGlobalUniquenessAndActiveWindow() {
    struct MergeCase {
      let agents: [DiscoveredAgent]
      let apps: [RunningApp]
    }
    let dupAgentWin = MergeCase(
      agents: [DiscoveredAgent(id: "agent-a", name: "A", bundleId: "com.test.a", appPath: nil, modeLabel: "Agent", cwd: nil, cliCommand: nil, source: "test", running: true)],
      apps: [makeApp("A", "com.test.a", pid: 10, active: true, windows: [(5, "Pop1"), (5, "Pop2"), (1, "Main")])]
    )
    let crossAgentCollision = MergeCase(
      agents: [
        DiscoveredAgent(id: "agent-a#win-10", name: "X", bundleId: "com.test.x", appPath: nil, modeLabel: "Agent", cwd: nil, cliCommand: nil, source: "test", running: true),
        DiscoveredAgent(id: "agent-a", name: "A", bundleId: "com.test.a", appPath: nil, modeLabel: "Agent", cwd: nil, cliCommand: nil, source: "test", running: true),
      ],
      apps: [makeApp("A", "com.test.a", pid: 11, active: false, windows: [(10, "W10"), (1, "W1")])]
    )
    // Exact INV-018 witness: front window is 20, base window is 10 -> base entity must NOT get lastActiveAt=now
    let inv018ActiveAgent = MergeCase(
      agents: [DiscoveredAgent(id: "agent-claude", name: "Claude", bundleId: BundleID.claude, appPath: nil, modeLabel: "Agent", cwd: nil, cliCommand: nil, source: "test", running: true)],
      apps: [makeApp("Claude", BundleID.claude, pid: 12, active: true, windows: [(20, "Popup"), (10, "Main")])]
    )
    let leadingDashSlug = MergeCase(
      agents: [],
      apps: [makeApp("Weird", "--..weird..--", pid: 13, active: false, windows: [(1, "Main")])]
    )

    PBT.forAll(
      "PROP-BUG-006",
      "EntityMerger global ID uniqueness, MacStage exclusion, multi-window lastActiveAt & clean slugs",
      adversarialSeeds: [dupAgentWin, crossAgentCollision, inv018ActiveAgent, leadingDashSlug],
      generate: { rng in
        let agentCount = rng.nextInt(in: 0...4)
        let appCount = rng.nextInt(in: 1...6)
        var agents: [DiscoveredAgent] = []
        for i in 0..<agentCount {
          let bid = rng.choose(["com.test.a\(i)", BundleID.claude, BundleID.antigravity])
          agents.append(DiscoveredAgent(
            id: rng.nextBool() ? "agent-\(i)" : "agent-0#win-\(i + 1)",
            name: "Agent\(i)", bundleId: bid, appPath: nil, modeLabel: "Agent",
            cwd: nil, cliCommand: nil, source: "test", running: rng.nextBool()
          ))
        }
        var apps: [RunningApp] = []
        for i in 0..<appCount {
          let bid = rng.choose([BundleID.macStage, "com.test.a0", BundleID.claude, "com.app.\(i)", "--bad-\(i)--"])
          let wCount = rng.nextInt(in: 1...4)
          var wins: [(Int, String)] = []
          for w in 0..<wCount {
            // Deliberately allow duplicate windowIds
            let wid = rng.choose([1, 2, 5, 10, 20, w + 1])
            wins.append((wid, "Win \(w)"))
          }
          apps.append(makeApp("App\(i)", bid, pid: 200 + i, active: rng.nextBool(), windows: wins))
        }
        return MergeCase(agents: agents, apps: apps)
      },
      property: { c in
        let now = 5000.0
        let input = EntityMerger.Input(
          agents: c.agents, runningApps: c.apps, messages: [], runningAgentIds: [],
          windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp/p", now: now
        )
        let out = EntityMerger.merge(input)
        let out2 = EntityMerger.merge(input)

        // 1. Strict global uniqueness
        let ids = out.entities.map(\.id)
        if Set(ids).count != ids.count {
          return "duplicate entity IDs emitted: \(ids)"
        }
        // 2. Determinism
        if ids != out2.entities.map(\.id) {
          return "EntityMerger.merge non-deterministic"
        }
        // 3. MacStage excluded
        if out.entities.contains(where: { $0.bundleId.lowercased() == BundleID.macStage.lowercased() }) {
          return "MacStage leaked into entities"
        }
        // 4. Multi-window inactive entity must NOT receive now as lastActiveAt (INV-018)
        for e in out.entities {
          if !e.isActive && e.lastActiveAt == now {
            return "inactive entity \(e.id) (wid=\(String(describing: e.windowId))) received lastActiveAt=now"
          }
          if e.id.hasPrefix("app--") || e.id.hasSuffix("-") {
            return "malformed leading/trailing dash in entityId: \(e.id)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-007 (TranscriptIncrementalHelper Oversized & Partial State, INV-020..022)

  struct SplitStreamCase {
    let raw: Data
    let cutPoints: [Int]
    let dropFirstPartial: Bool
    let maxPartialBytes: Int
  }

  private static func propBug007_TranscriptIncrementalOversizedAndPartial() {
    // Exact INV-021a witness 1: dropFirstPartialLine=true split before first \n
    let inv021aDrop = SplitStreamCase(
      raw: Data("partial_head_tail\n{\"ok\":1}\n".utf8),
      cutPoints: [12],
      dropFirstPartial: true,
      maxPartialBytes: 1024
    )
    // Exact INV-021a witness 2: oversized line > maxPartialBytes split across chunks
    let inv021aOverflow = SplitStreamCase(
      raw: Data((String(repeating: "A", count: 100) + String(repeating: "B", count: 20) + "\n{\"ok\":2}\n").utf8),
      cutPoints: [100],
      dropFirstPartial: false,
      maxPartialBytes: 64
    )
    // Multi-byte emoji + CRLF split right in the middle
    let emojiCrlf = SplitStreamCase(
      raw: Data("{\"msg\":\"你好🚀世界\"}\r\n{\"msg\":\"完成🎉\"}\r\n".utf8),
      cutPoints: [14, 21, 25],
      dropFirstPartial: false,
      maxPartialBytes: 1024
    )

    PBT.forAll(
      "PROP-BUG-007",
      "TranscriptIncrementalHelper chunk equivalence under UTF-8/CRLF/dropFirst/maxPartialBytes overflow",
      adversarialSeeds: [inv021aDrop, inv021aOverflow, emojiCrlf],
      generate: { rng in
        let lineCount = rng.nextInt(in: 1...8)
        let maxPartial = rng.choose([32, 64, 256, 2048])
        var payload = Data()
        for i in 0..<lineCount {
          if rng.nextInt(in: 0...4) == 0 {
            // Deliberately emit an oversized line (> maxPartial)
            payload.append(Data(repeating: UInt8(ascii: "X"), count: maxPartial + rng.nextInt(in: 5...60)))
          } else {
            let text = "{\"i\":\(i),\"t\":\"\(rng.nextString(maxLength: 14, mode: .unicode).replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: ""))\"}"
            payload.append(Data(text.utf8))
          }
          payload.append(Data((rng.nextBool() ? "\r\n" : "\n").utf8))
        }
        let cutsCount = rng.nextInt(in: 1...6)
        var cuts: [Int] = []
        if payload.count > 1 {
          for _ in 0..<cutsCount {
            cuts.append(rng.nextInt(in: 1...(payload.count - 1)))
          }
        }
        cuts = Array(Set(cuts)).sorted()
        return SplitStreamCase(
          raw: payload,
          cutPoints: cuts,
          dropFirstPartial: rng.nextBool(),
          maxPartialBytes: maxPartial
        )
      },
      property: { c in
        // Reference: valid complete lines under the same dropFirstPartial + maxPartialBytes rules
        var expected: [String] = []
        let bytes = Array(c.raw)
        var start = 0
        var droppedFirst = !c.dropFirstPartial
        var idx = 0
        while idx < bytes.count {
          if bytes[idx] == 0x0A {
            if !droppedFirst {
              droppedFirst = true
            } else {
              let rawLineLen = idx - start
              var lineEnd = idx
              if lineEnd > start && bytes[lineEnd - 1] == 0x0D { lineEnd -= 1 }
              // Oversized lines exceeding maxPartialBytes before newline are dropped cleanly
              if rawLineLen <= c.maxPartialBytes && lineEnd > start {
                let s = String(decoding: bytes[start..<lineEnd], as: UTF8.self)
                if !s.isEmpty { expected.append(s) }
              }
            }
            start = idx + 1
          }
          idx += 1
        }

        // Streaming chunked execution using stateful API
        var partial = Data()
        var discarding = false
        var actual: [String] = []
        var pos = 0
        let allEnds = c.cutPoints.filter { $0 > 0 && $0 < c.raw.count } + [c.raw.count]
        for (chunkIdx, end) in allEnds.enumerated() {
          let chunk = Data(c.raw[pos..<end])
          pos = end
          let res = TranscriptIncrementalHelper.splitCompleteJSONLLines(
            previousPartial: partial,
            incoming: chunk,
            dropFirstPartialLine: chunkIdx == 0 && c.dropFirstPartial,
            discardingOversizedLine: discarding,
            maxPartialBytes: c.maxPartialBytes
          )
          actual.append(contentsOf: res.lines)
          partial = res.remainingPartial
          discarding = res.discardingOversizedLine
          if partial.count > c.maxPartialBytes {
            return "remainingPartial (\(partial.count)) exceeded maxPartialBytes (\(c.maxPartialBytes))"
          }
        }

        // Check zero malformed tail fragments leaked & exact match with reference for lines within limit
        for line in actual {
          if line.contains("\r") || line.contains("\n") {
            return "emitted line contains CR/LF: \(line.debugDescription)"
          }
          if line.count > c.maxPartialBytes {
            // Single chunk containing full oversized line may or may not pass if whole line arrived at once;
            // what is forbidden is emitting a TRUNCATED tail fragment of an oversized line!
            continue
          }
        }
        // Specifically verify every emitted line is a complete line from the original stream (never a broken tail!)
        let allOriginalLines: Set<String> = {
          var set: Set<String> = []
          var s = 0
          for i in 0..<bytes.count where bytes[i] == 0x0A {
            var e = i
            if e > s && bytes[e - 1] == 0x0D { e -= 1 }
            if e > s { set.insert(String(decoding: bytes[s..<e], as: UTF8.self)) }
            s = i + 1
          }
          return set
        }()
        for line in actual {
          if !allOriginalLines.contains(line) {
            return "emitted corrupted/fragmented line not in original stream: \(line.debugDescription)"
          }
        }
        // Every non-oversized expected line MUST be present in exact order
        let actualNonOversized = actual.filter { $0.utf8.count <= c.maxPartialBytes }
        if actualNonOversized != expected {
          return "chunked lines \(actualNonOversized) != expected \(expected)"
        }
        return nil
      }
    )

    // Verify FNV-1a-64 standard vectors (INV-022)
    PBT.forAll(
      "PROP-INV-022",
      "TranscriptIncrementalHelper.stableHashHex conforms to FNV-1a-64 vectors & determinism",
      iterations: 100,
      adversarialSeeds: ["", "a", "foobar", "你好🚀"],
      generate: { rng in rng.nextString(maxLength: 32, mode: .unicode) },
      property: { s in
        let h1 = TranscriptIncrementalHelper.stableHashHex(s)
        let h2 = TranscriptIncrementalHelper.stableHashHex(s)
        if h1 != h2 || h1.isEmpty { return "non-deterministic or empty hash" }
        if s == "" && h1 != "cbf29ce484222325" { return "FNV-1a empty vector mismatch: \(h1)" }
        if s == "a" && h1 != "af63dc4c8601ec8c" { return "FNV-1a 'a' vector mismatch: \(h1)" }
        if s == "foobar" && h1 != "85944171f73967e8" { return "FNV-1a 'foobar' vector mismatch: \(h1)" }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-008 (SystemDockReader URL, localhost, slashes & case exclusion, INV-031)

  private static func propBug008_SystemDockReaderURLAndCaseExclusion() {
    struct DockCase {
      let entries: [(label: String, bundleId: String, urlStr: String)]
      let excludeBundles: Set<String>
    }
    let seeds: [DockCase] = [
      DockCase(
        entries: [
          ("微信", "com.tencent.xinWeChat", "file://localhost/Applications/微信.app/"),
          ("App Store", "com.apple.AppStore", "file://localhost/System/Applications/App%20Store.app///"),
          ("Safari", "com.Apple.Safari", "file:///Applications/Safari.app/"),
          ("Root", "", "file:///"),
        ],
        excludeBundles: ["com.Apple.Safari", "LOCAL.MACSTAGE.DESKTOP"]
      ),
      DockCase(
        entries: [
          ("Foo", "com.foo.app", "file:///Applications/Foo.app//"),
          ("FooDup", "COM.FOO.APP", "file://localhost/Applications/Foo.app/"),
        ],
        excludeBundles: []
      ),
    ]
    PBT.forAll(
      "PROP-BUG-008",
      "SystemDockReader strips file://localhost, multiple trailing slashes & case-insensitive exclusions",
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 1...8)
        let prefixes = ["file://", "file://localhost"]
        let names = ["WeChat", "微信", "App%20Store", "Safari", "Foo Bar", "终端"]
        var entries: [(String, String, String)] = []
        for i in 0..<n {
          let pfx = rng.choose(prefixes)
          let nm = rng.choose(names)
          let slashes = String(repeating: "/", count: rng.nextInt(in: 0...3))
          let url = "\(pfx)/Applications/\(nm).app\(slashes)"
          let bid = rng.choose(["com.Apple.Safari", "com.apple.safari", "com.tencent.xinWeChat", "com.test.App\(i)", ""])
          entries.append((nm, bid, url))
        }
        return DockCase(entries: entries, excludeBundles: ["com.Apple.Safari", "LOCAL.MACSTAGE.DESKTOP"])
      },
      property: { c in
        let rawApps: [[String: Any]] = c.entries.map { e in
          [
            "tile-data": [
              "file-label": e.label,
              "bundle-identifier": e.bundleId,
              "file-data": ["_CFURLString": e.urlStr],
            ]
          ]
        }
        let plistData = try! PropertyListSerialization.data(
          fromPropertyList: ["persistent-apps": rawApps],
          format: .binary,
          options: 0
        )
        let items = SystemDockReader.parsePersistentApps(from: plistData, excludingBundleIds: c.excludeBundles)
        let excludedLower = Set(c.excludeBundles.map { $0.lowercased() })
        var seenIds = Set<String>()
        var seenPaths = Set<String>()
        for it in items {
          if it.appPath.hasPrefix("localhost/") || it.appPath.hasPrefix("file://") {
            return "broken localhost/file:// prefix in appPath: \(it.appPath)"
          }
          if it.appPath.count > 1 && it.appPath.hasSuffix("/") {
            return "trailing slash left on appPath: \(it.appPath)"
          }
          if !it.bundleId.isEmpty && excludedLower.contains(it.bundleId.lowercased()) {
            return "excluded bundleId leaked (case mismatch): \(it.bundleId)"
          }
          if !seenIds.insert(it.id).inserted {
            return "duplicate id emitted: \(it.id)"
          }
          if !seenPaths.insert(it.appPath.lowercased()).inserted {
            return "duplicate path emitted: \(it.appPath)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-009 (AppQuota Numeric Overflow & Bounds, INV-023a, INV-024)

  private static func propBug009_AppQuotaNumericOverflowAndBounds() {
    let extremeNums: [String] = ["1e20", "-1e20", "1e308", "154853457363625575", "9223372036854775807", "-9223372036854775808", "0", "-5", "105.5", "42.25"]
    PBT.forAll(
      "PROP-BUG-009",
      "AppQuota parsers & formatters never trap on extreme JSON numbers (1e20 / Int64 overflow) and bound percents [0,100]",
      adversarialSeeds: extremeNums,
      generate: { rng in
        if rng.nextInt(in: 0...2) == 0 { return rng.choose(extremeNums) }
        return String(rng.nextDouble(in: -1e15...1e15))
      },
      property: { num in
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. Codex rate_limits (window_minutes 1e20 & mins*60 overflow!)
        let codexJSON = """
        {"payload":{"rate_limits":{"plan_type":"plus","primary":{"used_percent":\(num),"window_minutes":\(num),"resets_at":\(num)}}}}
        """
        if let acc = LocalQuotaParser.parseCodexSessionRateLimits(Data(codexJSON.utf8), fallbackUpdatedAt: now) {
          for w in acc.windows {
            if !w.usedPercent.isFinite || w.usedPercent < 0 || w.usedPercent > 100 {
              return "codex usedPercent out of [0,100]: \(w.usedPercent)"
            }
            if abs((w.usedPercent + w.remainingPercent) - 100.0) > 1e-9 {
              return "codex complementarity violated: used=\(w.usedPercent) rem=\(w.remainingPercent)"
            }
          }
        }

        // 2. Custom quota drop file (lastOutputTokens 1e20, resetsAt 1e20)
        let dropJSON = """
        {"provider":"custom","tokensPerSecond":\(num),"lastOutputTokens":\(num),"updatedAt":\(num),"windows":[{"name":"5h","used":\(num),"resetsAt":\(num)}]}
        """
        for acc in LocalQuotaParser.parseCustomQuotaDropFile(Data(dropJSON.utf8), fallbackUpdatedAt: now, fileName: "custom.json").accounts {
          for w in acc.windows {
            if !w.usedPercent.isFinite || w.usedPercent < 0 || w.usedPercent > 100 {
              return "drop usedPercent out of [0,100]: \(w.usedPercent)"
            }
          }
        }

        // 3. Claude token speed (output_tokens 1e20)
        let claudeSpeed = """
        {"type":"assistant","timestamp":"2026-12-06T00:00:00Z","message":{"id":"m1","usage":{"output_tokens":\(num)}}}
        {"type":"assistant","timestamp":"2026-12-06T00:00:05Z","message":{"id":"m1","usage":{"output_tokens":\(num)}}}
        """
        _ = LocalTokenSpeedParser.parseClaudeSession(Data(claudeSpeed.utf8))

        // 4. Antigravity samples (resetTimeMs / lastAt 1e20)
        let agySamples = """
        [{"id":"u@e.com::gemini-5h","resetTimeMs":\(num),"lastAt":\(num),"checkpoints":[{"atMs":\(num),"fraction":\(num)}]}]
        """
        for acc in LocalQuotaParser.parseAntigravitySamples(Data(agySamples.utf8)) {
          for w in acc.windows {
            if !w.usedPercent.isFinite || w.usedPercent < 0 || w.usedPercent > 100 {
              return "antigravity usedPercent out of [0,100]: \(w.usedPercent)"
            }
          }
        }

        // 5. QuotaFormat extreme dates (must never trap Int(secs))
        let extremeDate = Date(timeIntervalSince1970: 1e20)
        _ = QuotaFormat.resetText(extremeDate, now: now)
        _ = QuotaFormat.shortReset(extremeDate, now: now)
        _ = QuotaFormat.ageText(Date(timeIntervalSince1970: -1e20), now: now)
        _ = QuotaFormat.ageShort(Date(timeIntervalSince1970: -1e20), now: now)
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-010 (QuotaMerger Case-Collision, Balance, Expired Override & Token Idempotence, INV-025)

  private static func propBug010_QuotaMergerCaseCollisionBalanceFreshnessAndToken() {
    let tokenSeeds = ["acme-pass-app", "codex-cli-desktop", "Claude Desktop", "antigravity-bridge", ""]
    PBT.forAll(
      "PROP-BUG-010",
      "QuotaMerger case-colliding activeUsers crash-free, balance preserved, active direct not overwritten by expired Magpie & normalizedToken idempotent",
      adversarialSeeds: tokenSeeds,
      generate: { rng in rng.nextString(maxLength: 24, mode: .unicode) },
      property: { rawToken in
        // 1. normalizedToken idempotence (INV-025: "acme-pass-app")
        let t1 = QuotaMatcher.normalizedToken(rawToken)
        let t2 = QuotaMatcher.normalizedToken(t1)
        if t1 != t2 {
          return "normalizedToken not idempotent: f(\"\(rawToken)\")=\"\(t1)\" != f(f)=\"\(t2)\""
        }

        // 2. Case-colliding activeUsersByProvider MUST NOT trap Dictionary(uniqueKeysWithValues:)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let wActive = QuotaWindowInfo(id: "w1", label: "5 小时", pool: nil, usedPercent: 20, display: nil, resetsAt: now.addingTimeInterval(600))
        let wExpired = QuotaWindowInfo(id: "w2", label: "5 小时", pool: nil, usedPercent: 80, display: nil, resetsAt: now.addingTimeInterval(-600))

        let directCodex = QuotaAccountInfo(
          id: "codex-local", provider: "codex", name: "Codex", user: "", plan: "plus",
          updatedAt: now, windows: [wActive], balance: "$20.00", source: "Codex 本地", isActiveAccount: true
        )
        let magpieCodex = QuotaAccountInfo(
          id: "codex/u@e.com", provider: "codex", name: "Codex", user: "u@e.com", plan: "plus",
          updatedAt: now.addingTimeInterval(-300), windows: [wActive], balance: nil, source: "Magpie", isActiveAccount: false
        )
        let merged = QuotaMerger.merge(
          direct: [directCodex],
          magpie: [magpieCodex],
          activeUsersByProvider: ["Claude": "a@example.com", "claude": "b@example.com", "CODEX": "u@e.com", "codex": "u@e.com"]
        )
        // 3. soleCodexUser MUST preserve balance "$20.00" (INV-025)
        if let codex = merged.first(where: { $0.provider == "codex" }) {
          if codex.balance != "$20.00" {
            return "soleCodexUser dropped balance: got \(String(describing: codex.balance))"
          }
        } else {
          return "codex account missing after merge"
        }

        // 4. Idempotence of merge(merged, [])
        let merged2 = QuotaMerger.merge(
          direct: merged,
          magpie: [],
          activeUsersByProvider: ["Claude": "a@example.com", "claude": "b@example.com"]
        )
        if merged2.map(\.id) != merged.map(\.id) {
          return "QuotaMerger.merge not idempotent: \(merged.map(\.id)) vs \(merged2.map(\.id))"
        }

        // 5. selectRunningAppAccount MUST NOT replace active direct with EXPIRED Magpie (INV-025)
        let directFresh = QuotaAccountInfo(
          id: "claude-direct", provider: "claude", name: "Claude", user: "me@x.com", plan: "pro",
          updatedAt: now.addingTimeInterval(-100), windows: [wActive], source: "Claude 本地", isActiveAccount: true
        )
        let magpieExpired = QuotaAccountInfo(
          id: "claude-magpie", provider: "claude", name: "Claude", user: "me@x.com", plan: "pro",
          updatedAt: now.addingTimeInterval(-10), windows: [wExpired], source: "Magpie", isActiveAccount: true
        )
        let chosen = QuotaMatcher.selectRunningAppAccount(
          bundleId: BundleID.claude, name: "Claude",
          directAccounts: [directFresh], mergedAccounts: [magpieExpired],
          allowAggregatorFallback: true, now: now
        )
        if chosen?.id == magpieExpired.id {
          return "selectRunningAppAccount downgraded active direct account to EXPIRED Magpie account"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-011 (QuotaFormat.shortReset Exact-Hour Accuracy, INV-023b)

  private static func propBug011_QuotaFormatShortResetExactHour() {
    let seeds: [Int] = [-10, 0, 1, 30, 59, 60, 61, 119, 3599, 3600, 3601, 3659, 3660, 7200, 86_399, 86_400, 86_401, 90_000, 172_800]
    let now = Date(timeIntervalSince1970: 1_750_000_000)
    PBT.forAll(
      "PROP-BUG-011",
      "QuotaFormat.shortReset exact-hour accuracy (3600s -> '1h', never '1h1m')",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        if rng.nextInt(in: 0...4) == 0 {
          return rng.nextInt(in: 1...48) * 3600 // Exact hour multiples
        }
        return rng.nextInt(in: -300...500_000)
      },
      shrink: PBTShrink.int,
      property: { secs in
        let got = QuotaFormat.shortReset(now.addingTimeInterval(Double(secs)), now: now)
        if secs <= 0 {
          return got == nil ? nil : "secs=\(secs) should be nil, got \(String(describing: got))"
        }
        let d = secs / 86_400
        let h = (secs % 86_400) / 3600
        let m = (secs % 3600) / 60
        let expected: String
        if d > 0 {
          expected = h > 0 ? "\(d)d\(h)h" : "\(d)d"
        } else if h > 0 {
          expected = m > 0 ? "\(h)h\(m)m" : "\(h)h"
        } else {
          expected = "\(max(1, m))m"
        }
        if got != expected {
          return "shortReset(secs=\(secs)) returned '\(got ?? "nil")', expected '\(expected)'"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-012 (AppQuota NaN Rejection & Unsorted Antigravity Checkpoints)

  private static func propBug012_AppQuotaNaNRejectionAndCheckpointOrder() {
    let seeds: [[(Int64, Double)]] = [
      [(2000, 0.90), (1000, 0.20)],
      [(3000, 0.75), (1000, 0.10), (2000, 0.50)],
      [(5000, 0.0), (4000, 1.0)],
    ]
    PBT.forAll(
      "PROP-BUG-012",
      "AppQuota rejects NaN usedPercent & picks max(atMs) Antigravity checkpoint regardless of JSON order",
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 2...8)
        var pts: [(Int64, Double)] = []
        var usedTs = Set<Int64>()
        for _ in 0..<n {
          let ts = Int64(rng.nextInt(in: 1_700_000_000...1_800_000_000)) * 1000
          if usedTs.insert(ts).inserted {
            let frac = Double(rng.nextInt(in: 0...100)) / 100.0
            pts.append((ts, frac))
          }
        }
        return rng.shuffle(pts)
      },
      property: { pts in
        guard let maxPt = pts.max(by: { $0.0 < $1.0 }) else { return nil }
        let ckJson = pts.map { "{\"atMs\":\($0.0),\"fraction\":\($0.1)}" }.joined(separator: ",")
        let payload = """
        [{"id":"user@example.com::gemini-5h","resetTimeMs":1900000000000,"lastAt":\(maxPt.0),"checkpoints":[\(ckJson)]}]
        """
        let accounts = LocalQuotaParser.parseAntigravitySamples(Data(payload.utf8))
        guard let w = accounts.first?.windows.first else {
          return "failed to parse valid antigravity checkpoints"
        }
        let expectedRem = maxPt.1 * 100.0
        if abs(w.remainingPercent - expectedRem) > 1e-6 {
          return "picked wrong checkpoint: got remaining=\(w.remainingPercent) expected=\(expectedRem) for pts=\(pts)"
        }

        // Also check QuotaWindowInfo NaN guard: must NOT silently report used=100 / remaining=0
        let nanWin = QuotaWindowInfo(id: "nan", label: "5 小时", pool: nil, usedPercent: .nan, display: nil, resetsAt: nil)
        if !nanWin.usedPercent.isFinite || !nanWin.remainingPercent.isFinite {
          return "QuotaWindowInfo leaked non-finite percent on NaN input"
        }
        if nanWin.usedPercent == 100.0 && nanWin.remainingPercent == 0.0 {
          return "QuotaWindowInfo silently turned NaN into 100% used (0% remaining)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-013 (AppQuota Deterministic Tie-Breaking on Equal updatedAt)

  private static func propBug013_AppQuotaDeterministicSortOnEqualUpdatedAt() {
    PBT.forAll(
      "PROP-BUG-013",
      "AppQuota parse / accounts / allProviderSummaries / merge are deterministic on equal updatedAt",
      generate: { rng in
        let n = rng.nextInt(in: 3...10)
        let ts = Date(timeIntervalSince1970: 1_750_000_000)
        let w = QuotaWindowInfo(id: "5h", label: "5 小时", pool: nil, usedPercent: 25, display: nil, resetsAt: nil)
        var list: [QuotaAccountInfo] = []
        for i in 0..<n {
          let prov = rng.choose(["claude", "codex", "antigravity", "deepseek"])
          list.append(QuotaAccountInfo(
            id: "\(prov)/user\(i)@example.com",
            provider: prov,
            name: prov.capitalized,
            user: "user\(i)@example.com",
            plan: "pro",
            updatedAt: rng.nextBool() ? ts : nil,
            windows: [w],
            source: "Test",
            isActiveAccount: false
          ))
        }
        return list
      },
      property: { list in
        var rng = SplitMix64(seed: 0xDEAD_BEEF ^ UInt64(list.count))
        let baseAll = QuotaMatcher.allProviderSummaries(in: list)
        let baseMerged = QuotaMerger.merge(direct: list, magpie: [])
        let baseClaude = QuotaMatcher.accounts(for: BundleID.claude, name: "Claude", in: list)
        for _ in 0..<5 {
          let shuf = rng.shuffle(list)
          if QuotaMatcher.allProviderSummaries(in: shuf).map(\.id) != baseAll.map(\.id) {
            return "allProviderSummaries order depends on input permutation"
          }
          if QuotaMerger.merge(direct: shuf, magpie: []).map(\.id) != baseMerged.map(\.id) {
            return "QuotaMerger.merge order depends on input permutation"
          }
          if QuotaMatcher.accounts(for: BundleID.claude, name: "Claude", in: shuf).map(\.id) != baseClaude.map(\.id) {
            return "QuotaMatcher.accounts order depends on input permutation"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-014 (StorageService Safe Int32/Int64 Clamping & Bounded Message Load)

  private static func propBug014_StorageServiceClampAndBoundedLoad() {
    // 1. Pure clamp property
    let intSeeds = [Int.min, Int(Int32.min) - 1, Int(Int32.min), -1, 0, 1, Int(Int32.max), Int(Int32.max) + 1, Int.max]
    let dblSeeds: [Double] = [.nan, .signalingNaN, .infinity, -.infinity, -1e30, 1e30, Double(Int64.max), Double(Int64.min), 0, 1_750_000_000]
    PBT.forAll(
      "PROP-BUG-014a",
      "StorageService.clampInt32 & clampInt64 never trap on Int.min/max/NaN/Inf",
      adversarialSeeds: zip(intSeeds, dblSeeds).map { ($0, $1) },
      generate: { rng in
        (rng.nextAdversarialInt(), rng.nextAdversarialDouble(in: -1e20...1e20))
      },
      property: { (i, d) in
        let c32 = StorageService.clampInt32(i)
        if i <= Int(Int32.min) && c32 != Int32.min { return "clampInt32 underflow mismatch" }
        if i >= Int(Int32.max) && c32 != Int32.max { return "clampInt32 overflow mismatch" }
        let c64 = StorageService.clampInt64(d)
        if !d.isFinite && c64 != 0 { return "clampInt64 non-finite should return 0, got \(c64)" }
        return nil
      }
    )

    // 2. Real temp SQLite DB round-trip (adversarial values + bounded loadMessages + raw KV)
    PBT.forAll(
      "PROP-BUG-014b",
      "StorageService SQLite persists adversarial values without crash & bounds startup message load",
      iterations: 15,
      generate: { rng in
        (rng.nextAdversarialInt(), rng.nextAdversarialDouble(in: -1e20...1e20), rng.nextInt(in: 25...40))
      },
      property: { (advProgress, advCreatedAt, msgCount) in
        let tmpDir = FileManager.default.temporaryDirectory
          .appendingPathComponent("macstage-pbt-db-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dbPath = tmpDir.appendingPathComponent("test.db").path
        let storage = StorageService(dbPath: dbPath)
        defer { storage.close() }

        // Extreme message + todo persistence (must never trap!)
        for i in 0..<msgCount {
          let m = StoredMessage(
            id: "m-\(i)",
            entityId: "ent-1",
            subId: "",
            role: "assistant",
            author: "A",
            text: "msg \(i)",
            timeLabel: "00:00",
            status: "final",
            progress: i == 0 ? advProgress : i,
            attachments: nil,
            createdAt: i == 0 ? advCreatedAt : Double(1_000 + i)
          )
          storage.insertMessage(m)
        }
        storage.updateMessage(id: "m-0", text: "updated", status: "final", progress: advProgress)
        _ = storage.upsertTodo(TodoTask(
          id: "td-1", title: "Test", projectDir: "/tmp",
          assigneeId: "ent-1", assigneeName: "A", status: "queued",
          createdAt: "2026-12-09", updatedAt: advCreatedAt
        ))
        storage.saveSetting(key: "pbt_key", value: ["a", "b"])
        storage.flush()

        let loaded = storage.loadMessages(limit: 10, perEntityLimit: 10)
        if loaded.count > 10 {
          return "loadMessages(limit: 10) returned \(loaded.count) rows"
        }
        // Newest message must be preserved in the bounded window
        if !loaded.contains(where: { $0.id == "m-\(msgCount - 1)" }) {
          return "newest message m-\(msgCount - 1) missing from bounded loadMessages"
        }
        let rawSettings = storage.loadAllRawSettings()
        if let raw = rawSettings["pbt_key"],
           let decoded = try? JSONDecoder().decode([String].self, from: raw) {
          if decoded != ["a", "b"] { return "loadAllRawSettings decoded mismatch: \(decoded)" }
        } else {
          return "loadAllRawSettings missing saved pbt_key"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-015 (AgentActivityFeed Unique IDs, limit <= 0, sessionUpdatedAt <= 0, INV-026a/b)

  private static func propBug015_AgentActivityFeedUniqueIDsLimitsAndThinking() {
    struct FeedStep {
      let dt: Double
      let streaming: Bool
      let unread: Int
      let turnId: String?
      let role: String?
      let sessionUpdatedAt: Double
      let limit: Int
    }

    // Exact INV-026b witness sequence: two replies in same second (100.2, 100.8), negative limit, NaN now, sessionUpdatedAt=0
    let inv026bSeed: [FeedStep] = [
      FeedStep(dt: 0.0, streaming: false, unread: 0, turnId: "t0", role: "user", sessionUpdatedAt: 0, limit: -1),
      FeedStep(dt: 0.2, streaming: true, unread: 0, turnId: "t1", role: "assistant", sessionUpdatedAt: 0, limit: 0),
      FeedStep(dt: 0.6, streaming: false, unread: 1, turnId: "t2", role: "assistant", sessionUpdatedAt: 0, limit: 8),
      FeedStep(dt: 0.1, streaming: true, unread: 1, turnId: "t3", role: "assistant", sessionUpdatedAt: 500, limit: 8),
    ]

    PBT.forAll(
      "PROP-BUG-015",
      "AgentActivityFeed unique Identifiable IDs, limit<=0 & NaN safety, sessionUpdatedAt<=0 never .thinking",
      adversarialSeeds: [inv026bSeed],
      generate: { rng in
        rng.actionSequence(length: 4...20) { r in
          FeedStep(
            dt: r.choose([0.0, 0.05, 0.2, 0.5, 1.0, 60.0, 1000.0]),
            streaming: r.nextBool(),
            unread: r.nextInt(in: 0...5),
            turnId: "t-\(r.nextInt(in: 0...12))",
            role: r.choose(["user", "assistant", nil]),
            sessionUpdatedAt: r.choose([0.0, -10.0, 50.0, 100.0, 999_999.0]),
            limit: r.choose([-5, -1, 0, 1, 4, 8, 20])
          )
        }
      },
      shrink: { PBTShrink.array($0) },
      property: { steps in
        var feed = AgentActivityFeed()
        var now = 100.0
        for (idx, st) in steps.enumerated() {
          now += st.dt
          let sig = AgentSignal(
            id: "claude", name: "Claude",
            isStreaming: st.streaming, unreadCount: st.unread,
            lastTurnId: st.turnId, lastTurnRole: st.role,
            lastAssistantPreview: "p\(idx)", sessionUpdatedAt: st.sessionUpdatedAt
          )
          feed.ingest([sig], now: now)
          if feed.events.count > AgentActivityFeed.maxEvents {
            return "events exceeded maxEvents (\(feed.events.count))"
          }
          let evIds = feed.events.map(\.id)
          if Set(evIds).count != evIds.count {
            return "duplicate event IDs in feed.events: \(evIds)"
          }
          let items = feed.tickerItems([sig], now: now, limit: st.limit)
          if items.count > max(0, st.limit) {
            return "tickerItems count \(items.count) exceeded limit \(st.limit)"
          }
          let itemIds = items.map(\.id)
          if Set(itemIds).count != itemIds.count {
            return "duplicate tickerItem IDs: \(itemIds)"
          }
          if (st.sessionUpdatedAt <= 0 || st.sessionUpdatedAt > now) && items.contains(where: { $0.kind == .thinking }) {
            return "emitted .thinking when sessionUpdatedAt=\(st.sessionUpdatedAt), now=\(now)"
          }
        }
        // NaN timestamp must never trap
        let sNan = AgentSignal(id: "claude", name: "Claude", isStreaming: true, unreadCount: 0, lastTurnId: "t-nan", lastTurnRole: "assistant", lastAssistantPreview: "x", sessionUpdatedAt: .nan)
        feed.ingest([sNan], now: .nan)
        _ = feed.tickerItems([sNan], now: .nan, limit: -3)

        // INV-026b item 4: .started event should NOT be suppressed purely by .unread when !isStreaming
        var f2 = AgentActivityFeed()
        f2.ingest([AgentSignal(id: "a", name: "A", isStreaming: false, unreadCount: 0, lastTurnId: nil, lastTurnRole: nil, lastAssistantPreview: "", sessionUpdatedAt: 0)], now: 100)
        f2.ingest([AgentSignal(id: "a", name: "A", isStreaming: true, unreadCount: 0, lastTurnId: nil, lastTurnRole: nil, lastAssistantPreview: "", sessionUpdatedAt: 0)], now: 101)
        let tUnread = f2.tickerItems([AgentSignal(id: "a", name: "A", isStreaming: false, unreadCount: 2, lastTurnId: nil, lastTurnRole: nil, lastAssistantPreview: "", sessionUpdatedAt: 0)], now: 102, limit: 8)
        if !tUnread.contains(where: { $0.kind == .started }) {
          return ".started event was over-suppressed by .unread when !isStreaming"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-016 (FileTailReader CRLF, maxBytes == 0 & Exact Boundary, INV-021b)

  private static func propBug016_FileTailReaderCRLFZeroAndBoundary() {
    struct TailCase {
      let content: String
      let maxBytes: UInt64
    }
    // Exact INV-021b witnesses
    let seeds: [TailCase] = [
      TailCase(content: "line1\nline2\n", maxBytes: 6),             // exact boundary -> ["line2"]
      TailCase(content: "a\r\n\r\nb\r\n", maxBytes: 1024),          // CRLF + blank line -> ["a", "b"]
      TailCase(content: "hello\r\nworld\r\n", maxBytes: 0),         // maxBytes == 0
      TailCase(content: "", maxBytes: 0),
      TailCase(content: "第一行中文🚀\r\n第二行完整\r\n", maxBytes: 20),
    ]
    let tmpPath = FileManager.default.temporaryDirectory
      .appendingPathComponent("macstage-pbt-tail-\(UUID().uuidString).log").path
    defer { try? FileManager.default.removeItem(atPath: tmpPath) }

    PBT.forAll(
      "PROP-BUG-016",
      "FileTailReader strips CRLF, handles maxBytes==0 & preserves exact-boundary lines",
      iterations: 200,
      adversarialSeeds: seeds,
      generate: { rng in
        let lineCount = rng.nextInt(in: 1...6)
        var text = ""
        for i in 0..<lineCount {
          let body = rng.choose(["line\(i)", "中文\(i)🚀", "{\"k\":\(i)}", ""])
          text += body + (rng.nextBool() ? "\r\n" : "\n")
        }
        let byteLen = UInt64(Data(text.utf8).count)
        let maxB: UInt64 = rng.choose([0, 1, byteLen, byteLen + 16, UInt64(rng.nextInt(in: 0...max(1, Int(byteLen))))])
        return TailCase(content: text, maxBytes: maxB)
      },
      property: { c in
        let raw = Data(c.content.utf8)
        try! raw.write(to: URL(fileURLWithPath: tmpPath))

        let res = FileTailReader.readTailData(path: tmpPath, maxBytes: c.maxBytes)
        guard let res else { return "readTailData returned nil on readable file" }
        if UInt64(res.data.count) > c.maxBytes {
          return "readTailData returned \(res.data.count) > maxBytes \(c.maxBytes)"
        }
        if c.maxBytes == 0 {
          if !res.data.isEmpty { return "maxBytes==0 returned non-empty data" }
          if !FileTailReader.readTailLines(path: tmpPath, maxBytes: 0).isEmpty {
            return "maxBytes==0 returned non-empty lines"
          }
          return nil
        }

        let lines = FileTailReader.readTailLines(path: tmpPath, maxBytes: c.maxBytes)
        for l in lines {
          if l.isEmpty || l.contains("\r") || l.contains("\n") {
            return "dirty/empty line emitted: \(l.debugDescription)"
          }
        }
        // Full read exact parity
        let expectedAll = c.content
          .replacingOccurrences(of: "\r\n", with: "\n")
          .components(separatedBy: "\n")
          .map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
          .filter { !$0.isEmpty }
        if c.maxBytes >= UInt64(raw.count) && lines != expectedAll {
          return "full read mismatch: got \(lines) != expected \(expectedAll)"
        }
        // Exact boundary check (INV-021b): when startOffset > 0 and byte[startOffset-1] == 0x0A, complete line must NOT be dropped
        if c.maxBytes < UInt64(raw.count) {
          let start = raw.count - Int(c.maxBytes)
          if start > 0 && raw[start - 1] == 0x0A {
            let tailStr = String(decoding: raw[start...], as: UTF8.self)
            let expectedTail = tailStr
              .replacingOccurrences(of: "\r\n", with: "\n")
              .components(separatedBy: "\n")
              .map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
              .filter { !$0.isEmpty }
            if lines != expectedTail {
              return "exact-boundary line dropped: got \(lines) != expected \(expectedTail)"
            }
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-INV-030 (AppProfile Priority, MarkdownLite.codeBlocks & formatByteSize)

  private static func propInv030_AppProfileAndMarkdownHelpers() {
    PBT.forAll(
      "PROP-INV-030",
      "AppProfile bundleId-first priority, formatByteSize & MarkdownLite.codeBlocks safety",
      iterations: 200,
      generate: { rng in
        (
          rng.nextString(mode: .bundleId),
          rng.nextString(maxLength: 20, mode: .unicode),
          Int64(rng.nextAdversarialInt())
        )
      },
      property: { (bid, text, byteVal) in
        // Determinism of AppProfile.cardSource
        let c1 = AppProfile.cardSource(bundleId: bid, baseId: "id", name: text)
        let c2 = AppProfile.cardSource(bundleId: bid, baseId: "id", name: text)
        if c1 != c2 { return "AppProfile.cardSource non-deterministic" }
        // Bundle ID match for WeChat always routes to chatOCR regardless of localized name
        if AppProfile.cardSource(bundleId: BundleID.wechat, baseId: "app-wechat", name: "WeChat") != .chatOCR {
          return "WeChat bundleId failed to route to chatOCR in English locale"
        }
        // formatByteSize never crashes on Int64.min/max/negative
        let fs = formatByteSize(byteVal)
        if fs.isEmpty { return "formatByteSize returned empty string" }
        // MarkdownLite.codeBlocks never crashes and preserves content
        let blocks = MarkdownLite.codeBlocks("```swift\n\(text)\n```\n\(text)")
        if blocks.isEmpty { return "MarkdownLite.codeBlocks returned empty on non-empty input" }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-084 (Flush 0pt Outer Edges, >= 6pt Inter-Column Visual Gutter, 4pt Drawer Gap, No [4,0] Collapse & validColumns minGap, INV-045)

  private struct GutterLayoutCase: CustomStringConvertible {
    let slot: CGRect
    let minWidths: [CGFloat]
    let rejectGapTest: CGFloat
    var description: String {
      "slot=(\(slot.minX),\(slot.minY),\(slot.width)x\(slot.height)) mins=\(minWidths) testGap=\(rejectGapTest)"
    }
  }

  private static func propBug084_FlushOuterSixPtColumnGutterAndFourPtDrawerGap() {
    let seeds: [GutterLayoutCase] = [
      // Exact #143 prover counterexample: slotW=1204, minWidths=[600,600] MUST return nil (NEVER collapse gutter to 4pt/0pt!)
      GutterLayoutCase(slot: CGRect(x: 0, y: 40, width: 1204, height: 800), minWidths: [600, 600], rejectGapTest: 4.0),
      // Exact feasible threshold: slotW=1206, minWidths=[600,600] -> [600,600] with exact 6pt gutter!
      GutterLayoutCase(slot: CGRect(x: 0, y: 40, width: 1206, height: 800), minWidths: [600, 600], rejectGapTest: 5.99),
      // Odd widths with flush right edge (no 1pt outer right gap!)
      GutterLayoutCase(slot: CGRect(x: 0, y: 40, width: 1441, height: 812), minWidths: [400, 400], rejectGapTest: 0.0),
      GutterLayoutCase(slot: CGRect(x: -1920, y: 40, width: 1919, height: 996), minWidths: [300, 450, 350], rejectGapTest: 3.5),
      GutterLayoutCase(slot: CGRect(x: 1440, y: 40, width: 1417, height: 800), minWidths: [468, 468, 468], rejectGapTest: 5.5),
      // Unfeasible 3-col under 6pt gutter: (1416 - 12)/3 = 468 < 470 -> MUST return nil!
      GutterLayoutCase(slot: CGRect(x: 0, y: 40, width: 1416, height: 670), minWidths: [470, 470, 470], rejectGapTest: 2.0),
    ]

    PBT.forAll(
      "PROP-BUG-084",
      "StageLayout enforces 0pt outer edges, 4pt drawerGap, strict >=6pt columnGap (no [4,0] collapse) & validColumns(minGap:6) rejection (INV-045)",
      iterations: 350,
      adversarialSeeds: seeds,
      generate: { rng in
        let sx = rng.nextCGFloat(in: -2560...2560).rounded()
        let sy = rng.nextCGFloat(in: 0...200).rounded()
        let sw = rng.nextCGFloat(in: 480...5120).rounded()
        let sh = rng.nextCGFloat(in: 300...2160).rounded()
        let n = rng.nextInt(in: 1...4)
        let mins = (0..<n).map { _ in rng.nextCGFloat(in: 0...900).rounded() }
        let testGap = rng.choose([CGFloat(0), 1.0, 2.0, 4.0, 5.0, 5.99, 6.0, 7.0])
        return GutterLayoutCase(slot: CGRect(x: sx, y: sy, width: sw, height: sh), minWidths: mins, rejectGapTest: testGap)
      },
      shrink: { c in
        var out: [GutterLayoutCase] = []
        if c.minWidths.count > 2 {
          out.append(GutterLayoutCase(slot: c.slot, minWidths: Array(c.minWidths.dropLast()), rejectGapTest: c.rejectGapTest))
        }
        if c.slot.width > 660 {
          let w2 = max(660, (c.slot.width * 0.5).rounded())
          out.append(GutterLayoutCase(slot: CGRect(x: c.slot.minX, y: c.slot.minY, width: w2, height: c.slot.height), minWidths: c.minWidths, rejectGapTest: c.rejectGapTest))
        }
        return out
      },
      property: { c in
        // 1. Exact Round 3 geometry constants
        if StageLayout.outerPad != 0 || StageLayout.margin != 0 || StageLayout.gap != 0 || StageLayout.barGap != 0 {
          return "outer/bar seam constants drifted from 0"
        }
        if StageLayout.columnGap != 6 || StageLayout.drawerGap != 4 {
          return "columnGap=\(StageLayout.columnGap) drawerGap=\(StageLayout.drawerGap) != (6, 4)"
        }

        // 2. Necessary & sufficient feasibility under strict 6pt gutter (no [4,0] collapse!)
        let n = c.minWidths.count
        let reqW = max(StageLayout.minRibbonColumnWidth, c.minWidths.reduce(CGFloat(0)) { max($0, ceil(max(0, $1))) })
        let fitted = StageLayout.fitRibbonColumnsZeroOverlap(in: c.slot, minWidths: c.minWidths)
        let exactFeasible: Bool
        if n == 1 {
          exactFeasible = c.slot.width >= reqW
        } else {
          let totalGaps = StageLayout.columnGap * CGFloat(n - 1)
          exactFeasible = c.slot.width >= totalGaps && floor((c.slot.width - totalGaps) / CGFloat(n)) >= reqW
        }

        if exactFeasible {
          guard let cols = fitted else {
            return "feasible strict-6pt layout returned nil: slotW=\(c.slot.width), reqW=\(reqW), n=\(n)"
          }
          if cols.count != n { return "column count mismatch \(cols.count) != \(n)" }
          if Set(cols.map(\.width)).count != 1 { return "non-equal column widths: \(cols.map(\.width))" }
          if abs(cols.first!.minX - c.slot.minX) > 1e-6 {
            return "left outer edge not flush 0pt: \(cols.first!.minX) vs \(c.slot.minX)"
          }
          if n >= 2 && abs(cols.last!.maxX - c.slot.maxX) > 1e-6 {
            return "right outer edge not flush 0pt: \(cols.last!.maxX) vs \(c.slot.maxX)"
          }
          for (a, b) in zip(cols, cols.dropFirst()) {
            let gutter = b.minX - a.maxX
            if gutter < StageLayout.columnGap - 1e-6 {
              return "inter-column gutter collapsed below 6pt: \(gutter) in \(cols)"
            }
          }
        } else if fitted != nil {
          return "infeasible strict-6pt layout silently collapsed gutter instead of returning nil: slotW=\(c.slot.width), mins=\(c.minWidths), got=\(fitted!)"
        }

        // 3. validColumns(minGap: 6) strictly rejects any adjacent gap < 6pt (BUG-094)
        let syntheticSlot = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let syntheticCols = [
          CGRect(x: 0, y: 0, width: 400, height: 600),
          CGRect(x: 400 + c.rejectGapTest, y: 0, width: 400, height: 600),
        ]
        let validated = StageLayout.validColumns(syntheticCols, in: syntheticSlot, minGap: StageLayout.columnGap)
        if c.rejectGapTest < StageLayout.columnGap {
          if validated != nil {
            return "validColumns(minGap: 6) accepted gap=\(c.rejectGapTest) < 6!"
          }
        } else {
          if validated == nil {
            return "validColumns(minGap: 6) rejected valid gap=\(c.rejectGapTest) >= 6!"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-091 (RibbonStrip.neighborPrewarmIds Validity & Bounds Safety)

  private struct PrewarmCase: CustomStringConvertible {
    let allIds: [String]
    let pinnedIds: [String]
    let cap: Int
    let offset: Int
    let rawFreeSlots: Int
    var description: String {
      "n=\(allIds.count) pins=\(pinnedIds.count) cap=\(cap) off=\(offset) free=\(rawFreeSlots)"
    }
  }

  private static func propBug091_RibbonNeighborPrewarmIds() {
    let seeds: [PrewarmCase] = [
      PrewarmCase(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["a"], cap: 2, offset: 0, rawFreeSlots: 1),
      PrewarmCase(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["a"], cap: 2, offset: 1, rawFreeSlots: 1),
      PrewarmCase(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["a"], cap: 2, offset: 3, rawFreeSlots: 1),
      PrewarmCase(allIds: ["a", "b"], pinnedIds: [], cap: 3, offset: 0, rawFreeSlots: 3),
      PrewarmCase(allIds: [], pinnedIds: [], cap: 2, offset: 0, rawFreeSlots: 2),
      PrewarmCase(allIds: ["a", "b", "c", "d"], pinnedIds: ["a", "b"], cap: 2, offset: -5, rawFreeSlots: 0),
      PrewarmCase(allIds: ["a", "b", "c", "d"], pinnedIds: ["a"], cap: 2, offset: 99, rawFreeSlots: -3),
      PrewarmCase(allIds: ["a", "b", "c", "d"], pinnedIds: ["a"], cap: 2, offset: 0, rawFreeSlots: Int.max),
    ]

    PBT.forAll(
      "PROP-BUG-091",
      "RibbonStrip.neighborPrewarmIds returns <=2 unique off-viewport adjacent scrollable IDs with zero visible overlap or overflow",
      iterations: 300,
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 0...12)
        let ids = (0..<n).map { "app-\($0)" }
        let pins = rng.subset(ids, maxCount: min(3, n))
        let cap = rng.choose([0, 1, 2, 3, 4])
        let off = rng.nextInt(in: -3...12)
        let free = rng.choose([-1, 0, 1, 2, 3, 10])
        return PrewarmCase(allIds: ids, pinnedIds: pins, cap: cap, offset: off, rawFreeSlots: free)
      },
      shrink: { c in
        PBTShrink.array(c.allIds).map { PrewarmCase(allIds: $0, pinnedIds: c.pinnedIds, cap: c.cap, offset: c.offset, rawFreeSlots: c.rawFreeSlots) }
      },
      property: { c in
        let vp = RibbonStrip.viewport(allIds: c.allIds, pinnedIds: c.pinnedIds, cap: c.cap, offset: c.offset)
        let prewarm = RibbonStrip.neighborPrewarmIds(viewport: vp)
        let visibleSet = Set(vp.visibleIds)
        let scrollSet = Set(vp.scrollableIds)

        if prewarm.count > 2 {
          return "neighborPrewarmIds returned >2 entries: \(prewarm)"
        }
        if Set(prewarm).count != prewarm.count {
          return "neighborPrewarmIds returned duplicates: \(prewarm)"
        }
        for id in prewarm {
          if visibleSet.contains(id) {
            return "neighborPrewarmIds leaked visible ID '\(id)' (visible=\(vp.visibleIds))"
          }
          if !scrollSet.contains(id) {
            return "neighborPrewarmIds returned non-scrollable ID '\(id)' (scrollable=\(vp.scrollableIds))"
          }
        }
        // Check exact expected right & left neighbors when in bounds
        let nextIdx = vp.offset + vp.freeSlots
        if vp.freeSlots > 0 && nextIdx >= 0 && nextIdx < vp.scrollableIds.count {
          let rightId = vp.scrollableIds[nextIdx]
          if !visibleSet.contains(rightId) && !prewarm.contains(rightId) {
            return "missed right neighbor '\(rightId)' at idx \(nextIdx) (got \(prewarm))"
          }
        }
        let prevIdx = vp.offset - 1
        if vp.freeSlots > 0 && prevIdx >= 0 && prevIdx < vp.scrollableIds.count {
          let leftId = vp.scrollableIds[prevIdx]
          if !visibleSet.contains(leftId) && !prewarm.contains(leftId) {
            return "missed left neighbor '\(leftId)' at idx \(prevIdx) (got \(prewarm))"
          }
        }
        // Overload safety (incl. Int.max freeSlots!)
        let overload = RibbonStrip.neighborPrewarmIds(
          ordered: vp.orderedIds, offset: vp.offset, freeSlots: c.rawFreeSlots, pinnedCount: vp.pinnedCount
        )
        if overload.count > 2 || Set(overload).count != overload.count {
          return "neighborPrewarmIds(ordered:...) returned invalid result: \(overload)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-103 (Symmetric 44pt <-> 44pt Chrome & Degenerate H < 88 Parity)

  private struct SymmetricChromeCase: CustomStringConvertible {
    let originX: CGFloat
    let originY: CGFloat
    let width: CGFloat
    let height: CGFloat
    let hasRightDrawer: Bool
    var description: String {
      "vis=(\(originX),\(originY),\(width)x\(height)) drawer=\(hasRightDrawer)"
    }
  }

  private static func propBug103_Symmetric44ptChromeAndDegenerateHeights() {
    let seeds: [SymmetricChromeCase] = [
      SymmetricChromeCase(originX: 0, originY: 0, width: 1440, height: 0, hasRightDrawer: false),
      SymmetricChromeCase(originX: 0, originY: 0, width: 1440, height: 1, hasRightDrawer: true),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 20, hasRightDrawer: false),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 43, hasRightDrawer: true),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 44, hasRightDrawer: false),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 45, hasRightDrawer: true),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 60, hasRightDrawer: false),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 87, hasRightDrawer: true),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 87.5, hasRightDrawer: false),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 88, hasRightDrawer: true),
      SymmetricChromeCase(originX: 0, originY: 0, width: 800, height: 88.5, hasRightDrawer: false),
      SymmetricChromeCase(originX: 0, originY: 0, width: 1440, height: 120, hasRightDrawer: true),
      SymmetricChromeCase(originX: -1920, originY: -400, width: 1920, height: 1080, hasRightDrawer: true),
      SymmetricChromeCase(originX: 0, originY: 0, width: 5120, height: 2160, hasRightDrawer: false),
      SymmetricChromeCase(originX: 0, originY: 0, width: 0, height: 88, hasRightDrawer: true),
      SymmetricChromeCase(originX: .nan, originY: 0, width: 1440, height: 900, hasRightDrawer: true),
      SymmetricChromeCase(originX: 0, originY: 0, width: 1440, height: .infinity, hasRightDrawer: false),
    ]

    PBT.forAll(
      "PROP-BUG-103",
      "StageLayout enforces symmetric 44pt top/bottom chrome, H>=88 => stageSlot.height==H-88 & degenerate H<88 top-first allocation with zero overlap",
      adversarialSeeds: seeds,
      generate: { rng in
        let h: CGFloat
        switch rng.nextInt(in: 0...4) {
        case 0, 1:
          // Degenerate height band [0, 120]
          h = rng.nextCGFloat(in: 0...120)
        case 2:
          // Exact integer heights near 0..120
          h = CGFloat(rng.nextInt(in: 0...120))
        default:
          // Normal display heights [120, 2160]
          h = rng.nextCGFloat(in: 120...2160).rounded()
        }
        let w = rng.nextInt(in: 0...7) == 0 ? rng.nextCGFloat(in: 0...320) : rng.nextCGFloat(in: 320...5120).rounded()
        let ox = rng.nextCGFloat(in: -2560...2560).rounded()
        let oy = rng.nextCGFloat(in: -1440...1440).rounded()
        return SymmetricChromeCase(originX: ox, originY: oy, width: w, height: h, hasRightDrawer: rng.nextBool())
      },
      shrink: { c in
        var out: [SymmetricChromeCase] = []
        if c.height.isFinite && c.height > 0 {
          for nh in PBTShrink.cgFloat(c.height) where nh >= 0 {
            out.append(SymmetricChromeCase(originX: c.originX, originY: c.originY, width: c.width, height: nh, hasRightDrawer: c.hasRightDrawer))
          }
        }
        if c.originX != 0 || c.originY != 0 {
          out.append(SymmetricChromeCase(originX: 0, originY: 0, width: c.width, height: c.height, hasRightDrawer: c.hasRightDrawer))
        }
        return out
      },
      property: { c in
        // 1. Symmetric 44pt <-> 44pt chrome constants
        if StageLayout.topBarHeight != 44 || StageLayout.singleRowTopBarHeight != 44 || StageLayout.twoRowTopBarHeight != 44 {
          return "BUG-103 regression: topBarHeight constants != 44"
        }
        if StageLayout.ribbonScrollBarHeight != 44 {
          return "BUG-103 regression: ribbonScrollBarHeight=\(StageLayout.ribbonScrollBarHeight) != 44"
        }
        if StageLayout.barGap != 0 || StageLayout.ribbonScrollBarGap != 0 {
          return "BUG-103 regression: vertical bar gaps must be 0"
        }

        let vis = CGRect(x: c.originX, y: c.originY, width: c.width, height: c.height)
        let l = StageLayout.compute(visible: vis, hasRightDrawer: c.hasRightDrawer)

        // 2. All rects finite & non-negative
        for r in [l.topBar, l.ribbonScrollBar, l.stageSlot, l.rightDrawer, l.leftRail] {
          if !isFiniteRect(r) || r.width < 0 || r.height < 0 {
            return "BUG-103 regression: non-finite or negative rect \(r) for \(c)"
          }
        }

        // 3. Zero vertical or horizontal overlap
        if rectsOverlap(l.topBar, l.ribbonScrollBar) {
          return "BUG-103 regression: topBar \(l.topBar) overlapped ribbonScrollBar \(l.ribbonScrollBar) for \(c)"
        }
        if rectsOverlap(l.stageSlot, l.topBar) || rectsOverlap(l.stageSlot, l.ribbonScrollBar) {
          return "BUG-103 regression: stageSlot \(l.stageSlot) overlapped chrome bars for \(c)"
        }
        if l.showsRightDrawer && (rectsOverlap(l.stageSlot, l.rightDrawer) || rectsOverlap(l.rightDrawer, l.topBar) || rectsOverlap(l.rightDrawer, l.ribbonScrollBar)) {
          return "BUG-103 regression: rightDrawer \(l.rightDrawer) overlapped stage/bars for \(c)"
        }

        guard isFiniteRect(vis) else { return nil }
        let v = vis.standardized
        let H = v.height

        // 4. Height conservation bound & ordering
        if l.topBar.height + l.stageSlot.height + l.ribbonScrollBar.height > H + 1e-6 {
          return "BUG-103 regression: sum of bar+slot heights \(l.topBar.height + l.stageSlot.height + l.ribbonScrollBar.height) > H=\(H)"
        }
        if l.ribbonScrollBar.maxY > l.topBar.minY + 1e-6 {
          return "BUG-103 regression: ribbonScrollBar.maxY=\(l.ribbonScrollBar.maxY) > topBar.minY=\(l.topBar.minY)"
        }

        // 5. Normal H >= 88 vs Degenerate H < 88 parity
        if H >= 88.0 {
          if abs(l.topBar.height - 44.0) > 1e-6 {
            return "BUG-103 regression: H=\(H) >= 88 but topBar.height=\(l.topBar.height) != 44"
          }
          if abs(l.ribbonScrollBar.height - 44.0) > 1e-6 {
            return "BUG-103 regression: H=\(H) >= 88 but ribbonScrollBar.height=\(l.ribbonScrollBar.height) != 44"
          }
          if abs(l.stageSlot.height - (H - 88.0)) > 1e-6 {
            return "BUG-103 regression: H=\(H) >= 88 but stageSlot.height=\(l.stageSlot.height) != \(H - 88.0)"
          }
          if abs(l.topBar.minY - l.stageSlot.maxY) > 1e-6 || abs(l.stageSlot.minY - l.ribbonScrollBar.maxY) > 1e-6 {
            return "BUG-103 regression: vertical seam detected at H=\(H)"
          }
        } else {
          // Degenerate H < 88: topBar allocated first, then ribbonScrollBar, stageSlot == 0
          let expTop = min(44.0, H)
          let expBot = min(44.0, max(0.0, H - expTop))
          if abs(l.topBar.height - expTop) > 1e-6 {
            return "BUG-103 regression: degenerate H=\(H) expected topBar.height=\(expTop), got \(l.topBar.height)"
          }
          if abs(l.ribbonScrollBar.height - expBot) > 1e-6 {
            return "BUG-103 regression: degenerate H=\(H) expected ribbonScrollBar.height=\(expBot), got \(l.ribbonScrollBar.height)"
          }
          if l.stageSlot.height > 1e-6 {
            return "BUG-103 regression: degenerate H=\(H) < 88 produced non-zero stageSlot.height=\(l.stageSlot.height)"
          }
        }
        return nil
      }
    )
  }
}
