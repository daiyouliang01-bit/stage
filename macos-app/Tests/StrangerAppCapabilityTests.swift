import CoreGraphics
import Foundation

// MARK: - Round 2 Pure Core PBTs: Stranger-App Capabilities, Adaptive Framing & Identity (BUG-051, 053, 054, 058, 074 / INV-036..038, 042)

enum StrangerAppCapabilityTests {
  static func run() {
    print("StrangerAppCapabilityTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug051_MultiPIDAndEmptyBundleEntityMerger()
    propBug053a_AdaptiveSlotFittingAndColumnDegradation()
    propBug053b_LyapunovConvergenceAndRegistryIsolation()
    propBug054_UniversalWindowRoleClassification()
    propBug074_CompactStrangerWindowAdmission()
    propBug081_ExternalLaunchAutoAdoptionFSM()
    propBug083_BackdropZOrderSandwichAndPermutations()
    propBug085_PersistentCapabilityStoreAndSQLiteRoundTrip()
    propBug086_TilingWavePlannerAndPrewarmIds()
    propBug088_GridStepAspectFixedAxisOptimalityAndBitwiseIdempotence()
    propBug089_UtilityPaletteDisambiguation()
    propBug090_CapabilityConstraintBadges()
  }

  private static func isFiniteRect(_ r: CGRect) -> Bool {
    r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite
      && r.minX.isFinite && r.minY.isFinite && r.maxX.isFinite && r.maxY.isFinite
  }

  // MARK: - PROP-BUG-051 (Multi-PID & Empty-BundleId Non-Dropping + Universal Window Badge, INV-042a)

  private struct StrangerAppSpec: CustomStringConvertible {
    let pid: Int
    let bundleId: String
    let name: String
    let windowIds: [Int]
    let windowTitles: [String]
    let isActive: Bool
    var description: String { "(pid=\(pid),bid=\(bundleId.debugDescription),name=\(name),wids=\(windowIds))" }
  }

  private static func propBug051_MultiPIDAndEmptyBundleEntityMerger() {
    // Exact INV-042a / BUG-051 witnesses:
    // 1. Two distinct empty-bundleId stranger apps -> BOTH emitted with distinct IDs
    let twoEmptyBundles: [StrangerAppSpec] = [
      StrangerAppSpec(pid: 101, bundleId: "", name: "ToolA", windowIds: [10], windowTitles: ["Main"], isActive: true),
      StrangerAppSpec(pid: 202, bundleId: "", name: "ToolB", windowIds: [20], windowTitles: ["Main"], isActive: false),
    ]
    // 2. Two empty-bundleId apps with identical name & distinct PIDs
    let sameNameEmptyBundles: [StrangerAppSpec] = [
      StrangerAppSpec(pid: 301, bundleId: "", name: "Python", windowIds: [31], windowTitles: ["Server 1"], isActive: false),
      StrangerAppSpec(pid: 302, bundleId: "", name: "Python", windowIds: [32], windowTitles: ["Server 2"], isActive: true),
    ]
    // 3. Synthetic unknown.<pid> stranger apps
    let syntheticBundles: [StrangerAppSpec] = [
      StrangerAppSpec(pid: 401, bundleId: "unknown.401", name: "JavaApp", windowIds: [41], windowTitles: ["W1"], isActive: false),
      StrangerAppSpec(pid: 402, bundleId: "unknown.402", name: "JavaApp", windowIds: [42], windowTitles: ["W2"], isActive: false),
    ]
    // 4. Multi-PID same real bundleId (`open -n -a Terminal`): BOTH PIDs' windows preserved with per-window pid!
    let multiPidTerminal: [StrangerAppSpec] = [
      StrangerAppSpec(pid: 501, bundleId: "com.apple.Terminal", name: "Terminal", windowIds: [51, 52], windowTitles: ["zsh - Terminal", "logs - Terminal"], isActive: false),
      StrangerAppSpec(pid: 502, bundleId: "com.apple.Terminal", name: "Terminal", windowIds: [53], windowTitles: ["build - Terminal"], isActive: true),
    ]
    // 5. Case-mixed same bundleId + MacStage exclusion
    let caseMixedAndSelf: [StrangerAppSpec] = [
      StrangerAppSpec(pid: 601, bundleId: "com.apple.TextEdit", name: "TextEdit", windowIds: [61], windowTitles: ["Doc A - TextEdit"], isActive: false),
      StrangerAppSpec(pid: 602, bundleId: "COM.APPLE.TEXTEDIT", name: "TextEdit", windowIds: [62], windowTitles: ["Doc B - TextEdit"], isActive: true),
      StrangerAppSpec(pid: 999, bundleId: BundleID.macStage.uppercased(), name: "MacStage", windowIds: [99], windowTitles: ["Stage"], isActive: false),
    ]

    PBT.forAll(
      "PROP-BUG-051",
      "EntityMerger preserves all empty-bundleId & multi-PID stranger apps/windows with unique IDs & universal badges",
      adversarialSeeds: [twoEmptyBundles, sameNameEmptyBundles, syntheticBundles, multiPidTerminal, caseMixedAndSelf],
      generate: { rng in
        let n = rng.nextInt(in: 1...8)
        let bundlePool = ["", "", "unknown.100", "com.apple.Terminal", "com.apple.TextEdit", "com.microsoft.VSCode", "com.stranger.tool", "org.blenderfoundation.blender"]
        let namePool = ["ToolA", "ToolB", "Terminal", "TextEdit", "Code", "Blender", "Python", "ONLYOFFICE"]
        var out: [StrangerAppSpec] = []
        var nextWid = 100
        for i in 0..<n {
          let pid = 1000 + i * 17 + rng.nextInt(in: 0...5)
          var bid = rng.choose(bundlePool)
          if bid.hasPrefix("unknown.") { bid = "unknown.\(pid)" }
          let winCnt = rng.nextInt(in: 1...3)
          var wids: [Int] = [], titles: [String] = []
          for j in 0..<winCnt {
            nextWid += 1
            wids.append(nextWid)
            let suffix = rng.choose(["Safari", "Visual Studio Code", "ONLYOFFICE", "Zed", "CustomApp", "Project\(j)"])
            titles.append(rng.nextBool() ? "Doc\(j) - \(suffix)" : (rng.nextBool() ? "" : "Tab\(j) — \(suffix)"))
          }
          out.append(StrangerAppSpec(
            pid: pid, bundleId: bid, name: rng.choose(namePool),
            windowIds: wids, windowTitles: titles, isActive: i == 0 && rng.nextBool()
          ))
        }
        return out
      },
      shrink: { PBTShrink.array($0) },
      property: { specs in
        var expectedWidsByPid: [Int: Int] = [:]
        let runningApps: [RunningApp] = specs.map { s in
          let wins = zip(s.windowIds, s.windowTitles).map { wid, title in
            if s.bundleId.caseInsensitiveCompare(BundleID.macStage) != .orderedSame {
              expectedWidsByPid[wid] = s.pid
            }
            return AppWindowInfo(windowId: wid, title: title, bounds: WindowBounds(x: 40, y: 40, width: 800, height: 600), pid: s.pid)
          }
          return RunningApp(
            pid: s.pid, name: s.name, bundleId: s.bundleId, appPath: "/Applications/\(s.name).app",
            isActive: s.isActive, windowCount: wins.count, primaryWindowId: wins.first?.windowId,
            windowTitle: wins.first?.title ?? "", bounds: wins.first?.bounds, windows: wins
          )
        }
        let out = EntityMerger.merge(EntityMerger.Input(
          agents: [], runningApps: runningApps, messages: [], runningAgentIds: [],
          windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp", now: 1000
        ))
        // 1. Global uniqueness of entity IDs
        let ids = out.entities.map(\.id)
        if Set(ids).count != ids.count {
          return "duplicate entity IDs emitted: \(ids)"
        }
        // 2. MacStage never emitted
        if out.entities.contains(where: { $0.bundleId.caseInsensitiveCompare(BundleID.macStage) == .orderedSame }) {
          return "MacStage leaked into merged entities"
        }
        // 3. Every non-MacStage window across ALL empty-bundleId and multi-PID apps MUST be preserved with exact per-window PID!
        let emittedByWid: [Int: StageEntity] = Dictionary(
          out.entities.compactMap { e in e.windowId.map { ($0, e) } },
          uniquingKeysWith: { a, _ in a }
        )
        for (wid, expectedPid) in expectedWidsByPid {
          guard let ent = emittedByWid[wid] else {
            return "window \(wid) (pid=\(expectedPid)) was dropped by EntityMerger! emitted=\(emittedByWid.keys.sorted())"
          }
          if ent.pid != expectedPid {
            return "window \(wid) lost per-window pid: got \(ent.pid), expected \(expectedPid)"
          }
        }
        // 4. Universal windowBadge strips app-name suffixes (BUG-058)
        for appName in ["Safari", "Visual Studio Code", "ONLYOFFICE", "Zed", "MyStrangeApp"] {
          let b = EntityMerger.windowBadge(title: "Report - \(appName)", fallbackIndex: 0, alias: nil, totalWindows: 2, appName: appName)
          if b == appName {
            return "windowBadge failed to strip app suffix \(appName) from 'Report - \(appName)', got \(String(describing: b))"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-053a (fitWindowInSlot & planAdaptiveColumns, INV-036a / INV-036b)

  private struct FitSlotCase: CustomStringConvertible {
    let slot: CGRect
    let caps: WindowCapabilities
    let peerCaps: [WindowCapabilities]
    let desiredCols: Int
    var description: String {
      "slot=(\(slot.minX),\(slot.minY),\(slot.width)x\(slot.height)) res=(\(caps.resizableW),\(caps.resizableH)) fix=(\(String(describing: caps.fixedW)),\(String(describing: caps.fixedH))) min=(\(String(describing: caps.minW)),\(String(describing: caps.minH))) max=(\(String(describing: caps.maxW)),\(String(describing: caps.maxH))) ar=\(String(describing: caps.aspectRatio)) grid=(\(String(describing: caps.gridStepW)),\(String(describing: caps.gridStepH))) cols=\(desiredCols)"
    }
  }

  private static func propBug053a_AdaptiveSlotFittingAndColumnDegradation() {
    let calcCaps = WindowCapabilities(resizableW: false, resizableH: false, fixedW: 232, fixedH: 322)
    let fixed600Caps = WindowCapabilities(resizableW: false, resizableH: false, fixedW: 600, fixedH: 480) // Z3 INV-036a witness 1
    let pro900Caps = WindowCapabilities(minW: 900, minH: 500)                                           // Z3 INV-036a witness 2 (>860 cap)
    let aspect16x9 = WindowCapabilities(aspectRatio: 16.0 / 9.0)
    let termGrid = WindowCapabilities(gridStepW: 12, gridStepH: 18, gridBaseW: 4, gridBaseH: 28)
    let nanCaps = WindowCapabilities(
      minW: .nan, minH: -.infinity, maxW: .infinity, maxH: -50,
      fixedW: .nan, fixedH: .infinity, aspectRatio: .nan,
      gridStepW: .nan, gridStepH: -4, gridBaseW: .nan, gridBaseH: .infinity,
      settleTolerance: .nan
    )
    let invertedMinMax = WindowCapabilities(minW: 700, minH: 600, maxW: 300, maxH: 200)

    let seeds: [FitSlotCase] = [
      FitSlotCase(slot: CGRect(x: 0, y: 40, width: 1400, height: 800), caps: calcCaps, peerCaps: [WindowCapabilities()], desiredCols: 2),
      FitSlotCase(slot: CGRect(x: 0, y: 40, width: 1400, height: 800), caps: fixed600Caps, peerCaps: [WindowCapabilities(), WindowCapabilities()], desiredCols: 3),
      FitSlotCase(slot: CGRect(x: 0, y: 40, width: 1410, height: 800), caps: pro900Caps, peerCaps: [WindowCapabilities()], desiredCols: 2),
      FitSlotCase(slot: CGRect(x: 0, y: 40, width: 1200, height: 900), caps: aspect16x9, peerCaps: [aspect16x9], desiredCols: 2),
      FitSlotCase(slot: CGRect(x: 0, y: 40, width: 1205, height: 803), caps: termGrid, peerCaps: [termGrid], desiredCols: 2),
      FitSlotCase(slot: CGRect(x: 0, y: 40, width: 1200, height: 800), caps: nanCaps, peerCaps: [nanCaps], desiredCols: 2),
      FitSlotCase(slot: CGRect(x: 0, y: 40, width: 1000, height: 700), caps: invertedMinMax, peerCaps: [WindowCapabilities()], desiredCols: 2),
      FitSlotCase(slot: CGRect(x: CGFloat.nan, y: 0, width: 1000, height: 700), caps: calcCaps, peerCaps: [], desiredCols: 1),
      FitSlotCase(slot: CGRect(x: 0, y: 0, width: 0, height: 700), caps: calcCaps, peerCaps: [], desiredCols: 1),
    ]

    PBT.forAll(
      "PROP-BUG-053a",
      "fitWindowInSlot & planAdaptiveColumns guarantee containment, centering, idempotence, aspect/grid bounds & zero-overlap column degradation (INV-036)",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        let slot: CGRect = rng.nextInt(in: 0...9) == 0
          ? rng.nextCGRect(adversarial: true)
          : CGRect(
            x: rng.nextCGFloat(in: -1920...2560),
            y: rng.nextCGFloat(in: 0...500),
            width: rng.nextCGFloat(in: 240...2560),
            height: rng.nextCGFloat(in: 180...1440)
          )
        func genCaps(_ r: inout SplitMix64) -> WindowCapabilities {
          var c = WindowCapabilities()
          switch r.nextInt(in: 0...6) {
          case 0: // Fixed-size stranger app
            c.resizableW = false; c.resizableH = false
            c.fixedW = r.nextCGFloat(in: 160...1100); c.fixedH = r.nextCGFloat(in: 110...900)
          case 1: // Fixed-width, resizable height (e.g. System Settings)
            c.resizableW = false; c.fixedW = r.nextCGFloat(in: 300...950)
            c.minH = r.nextCGFloat(in: 200...500)
          case 2: // Min/Max bounded (including >860pt pro apps)
            c.minW = r.nextCGFloat(in: 200...1100); c.maxW = r.nextBool() ? r.nextCGFloat(in: 400...1600) : nil
            c.minH = r.nextCGFloat(in: 150...700); c.maxH = r.nextBool() ? r.nextCGFloat(in: 300...1200) : nil
          case 3: // Aspect-ratio locked
            c.aspectRatio = r.choose([16.0 / 9.0, 4.0 / 3.0, 1.0, 9.0 / 16.0, 2.35])
          case 4: // Terminal character-grid stepped
            c.gridStepW = r.choose([7, 8, 9, 10, 12, 14]); c.gridBaseW = r.nextCGFloat(in: 0...32)
            c.gridStepH = r.choose([14, 16, 18, 20, 24]); c.gridBaseH = r.nextCGFloat(in: 0...48)
          case 5: // Adversarial IEEE-754 bounds
            c.minW = r.nextAdversarialCGFloat(in: -100...1200)
            c.maxW = r.nextAdversarialCGFloat(in: -100...1200)
            c.aspectRatio = r.nextBool() ? r.nextAdversarialCGFloat(in: -2...25) : nil
            c.gridStepW = r.nextBool() ? r.nextAdversarialCGFloat(in: -10...80) : nil
            c.settleTolerance = r.nextAdversarialCGFloat(in: -10...100)
          default:
            break
          }
          return c
        }
        let mainCaps = genCaps(&rng)
        let peerCount = rng.nextInt(in: 0...2)
        var peers: [WindowCapabilities] = []
        for _ in 0..<peerCount { peers.append(genCaps(&rng)) }
        return FitSlotCase(slot: slot, caps: mainCaps, peerCaps: peers, desiredCols: rng.nextInt(in: 1...3))
      },
      shrink: { c in
        PBTShrink.cgRect(c.slot).map { FitSlotCase(slot: $0, caps: c.caps, peerCaps: c.peerCaps, desiredCols: c.desiredCols) }
      },
      property: { c in
        let fitted = fitWindowInSlot(slot: c.slot, capabilities: c.caps)
        if !isFiniteRect(fitted) || fitted.width < 0 || fitted.height < 0 {
          return "fitWindowInSlot emitted non-finite or negative rect: \(fitted)"
        }
        if StageLayout.isFiniteRect(c.slot) {
          let s = c.slot.standardized
          if s.width > 0 && s.height > 0 {
            // 1. Strict containment inside slot (zero overflow!)
            if fitted.minX < s.minX || fitted.maxX > s.maxX || fitted.minY < s.minY || fitted.maxY > s.maxY {
              return "fitted \(fitted) escaped slot \(s)"
            }
            // 2. Sub-point geometry assertions (when slot endpoints have < 1pt IEEE-754 Float64 resolution, i.e. < 2^52)
            let exactFP = s.minX.ulp < 1.0 && s.maxX.ulp < 1.0 && s.minY.ulp < 1.0 && s.maxY.ulp < 1.0
            if exactFP {
              // Centering symmetry (floor((s - w)/2) => 0 <= rightMargin - leftMargin <= 1 + eps)
              let lm = fitted.minX - s.minX
              let rm = s.maxX - fitted.maxX
              let tm = fitted.minY - s.minY
              let bm = s.maxY - fitted.maxY
              if lm < -1e-6 || rm < -1e-6 || tm < -1e-6 || bm < -1e-6 {
                return "negative margin in fitted \(fitted) inside \(s)"
              }
              if rm - lm < -1e-3 || rm - lm > 2.0 + 1e-3 || bm - tm < -1e-3 || bm - tm > 2.0 + 1e-3 {
                return "centering asymmetric: lm=\(lm), rm=\(rm), tm=\(tm), bm=\(bm)"
              }
              // 3. Feasible fixed/min/max honored when no aspect/grid conflict
              let sc = c.caps.sanitized()
              if sc.aspectRatio == nil && sc.gridStepW == nil, let fw = sc.fixedW, fw <= s.width {
                if abs(fitted.width - fw) > 1e-6 {
                  return "feasible fixedW=\(fw) not honored in slotW=\(s.width): got \(fitted.width)"
                }
              }
              if sc.aspectRatio == nil && sc.gridStepH == nil, let fh = sc.fixedH, fh <= s.height {
                if abs(fitted.height - fh) > 1e-6 {
                  return "feasible fixedH=\(fh) not honored in slotH=\(s.height): got \(fitted.height)"
                }
              }
              // 4. Aspect ratio honored when feasible
              if let ar = sc.aspectRatio, sc.fixedW == nil, sc.fixedH == nil, fitted.height > 1e-3, fitted.width > 1e-3 {
                let actualAr = fitted.width / fitted.height
                if abs(actualAr - ar) / max(ar, 0.05) > 1e-3 {
                  return "aspect ratio \(ar) violated: got \(actualAr) (\(fitted.width)x\(fitted.height))"
                }
              }
              // 5. Idempotence: fit(fit(slot, caps), caps) == fit(slot, caps)
              let idem = fitWindowInSlot(slot: fitted, capabilities: c.caps)
              if abs(idem.minX - fitted.minX) > 1e-6 || abs(idem.minY - fitted.minY) > 1e-6
                || abs(idem.width - fitted.width) > 1e-6 || abs(idem.height - fitted.height) > 1e-6 {
                return "fitWindowInSlot not idempotent: first=\(fitted), second=\(idem)"
              }
            } else {
              // Even at extreme 1e231..1e308 IEEE-754 coordinates, re-fitting MUST remain finite & contained
              let idem = fitWindowInSlot(slot: fitted, capabilities: c.caps)
              if !isFiniteRect(idem) || idem.width < 0 || idem.height < 0 || idem.minX < s.minX || idem.maxX > s.maxX || idem.minY < s.minY || idem.maxY > s.maxY {
                return "extreme-coord re-fit escaped or non-finite: \(idem) in \(s)"
              }
            }
          }
        }

        // 6. planAdaptiveColumns: strict column degradation + zero neighbor overlap
        let allCaps = [c.caps] + c.peerCaps
        let plan = planAdaptiveColumns(stageSlot: c.slot, capabilities: allCaps, desiredCols: c.desiredCols)
        if plan.columnSlots.count != plan.effectiveCols || plan.fittedRects.count != plan.effectiveCols {
          return "planAdaptiveColumns count mismatch: cols=\(plan.effectiveCols), slots=\(plan.columnSlots.count), fitted=\(plan.fittedRects.count)"
        }
        if plan.effectiveCols > min(c.desiredCols, allCaps.count) {
          return "planAdaptiveColumns exceeded desiredCols"
        }
        for i in 0..<plan.effectiveCols {
          let cs = plan.columnSlots[i], fr = plan.fittedRects[i]
          if !isFiniteRect(cs) || !isFiniteRect(fr) { return "non-finite plan rect" }
          if fr.minX < cs.minX || fr.maxX > cs.maxX || fr.minY < cs.minY || fr.maxY > cs.maxY {
            return "fittedRect[\(i)]=\(fr) escaped columnSlot[\(i)]=\(cs)"
          }
          // If multi-column accepted, EVERY window's effectiveMinWidth MUST fit inside column width (no >860 or fixed-size overflow!)
          if plan.effectiveCols > 1 {
            let req = allCaps[i].effectiveMinWidth
            if req > 0 && cs.width + 1e-6 < ceil(req) {
              return "multi-column plan failed to degrade for effectiveMinWidth=\(req) > colW=\(cs.width)"
            }
          }
        }
        for (a, b) in zip(plan.fittedRects, plan.fittedRects.dropFirst()) {
          if a.maxX > b.minX + 1e-6 {
            return "adjacent fittedRects overlapped: \(a) vs \(b)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-053b (Lyapunov Convergence <= 3 Steps & Per-Entity Isolation, INV-037a / INV-037b)

  private enum StrangerArchetype: CaseIterable, CustomStringConvertible {
    case fixedSizeCalc        // 232x322 non-resizable Calculator
    case fixedWidthSettings   // 715xH System Settings
    case wideProMinWidth      // 920pt minW Blender/DaVinci
    case maxSizeClamped       // 420x500 maxW/H
    case aspect16x9Player     // 16:9 QuickTime / video
    case terminalGrid12x18    // 12x18 character-grid Terminal
    case adversarialJitter    // 500 <-> 509 ping-pong oscillator
    case accessDeniedUIPI     // OS denied move/resize

    var description: String {
      switch self {
      case .fixedSizeCalc: return "fixedSizeCalc"
      case .fixedWidthSettings: return "fixedWidthSettings"
      case .wideProMinWidth: return "wideProMinWidth"
      case .maxSizeClamped: return "maxSizeClamped"
      case .aspect16x9Player: return "aspect16x9Player"
      case .terminalGrid12x18: return "terminalGrid12x18"
      case .adversarialJitter: return "adversarialJitter"
      case .accessDeniedUIPI: return "accessDeniedUIPI"
      }
    }
  }

  private static func propBug053b_LyapunovConvergenceAndRegistryIsolation() {
    struct ObsStep: CustomStringConvertible {
      let reqW, reqH, actW, actH: CGFloat
      let hint: ResizableHint
      var description: String { "req=(\(reqW)x\(reqH)) act=(\(actW)x\(actH))" }
    }

    // 1. Exhaustive archetype simulation (INV-037b) + arbitrary adversarial response sequences (INV-037a)
    let jitterSeq: [ObsStep] = (0..<6).map { i in
      ObsStep(reqW: 700, reqH: 700, actW: i % 2 == 0 ? 500 : 509, actH: 700, hint: .unknown)
    }
    let calcSeq: [ObsStep] = [
      ObsStep(reqW: 1400, reqH: 800, actW: 232, actH: 322, hint: .fixed),
    ]
    let nanSeq: [ObsStep] = [
      ObsStep(reqW: .nan, reqH: 800, actW: .infinity, actH: -10, hint: .unknown),
      ObsStep(reqW: 700, reqH: .nan, actW: 0, actH: 0, hint: .unknown),
      ObsStep(reqW: -5, reqH: -5, actW: .nan, actH: .nan, hint: .unknown),
    ]

    PBT.forAll(
      "PROP-BUG-053b",
      "WindowCapabilities Lyapunov convergence <= 3 mismatches across all 8 stranger archetypes & per-entity CapabilityRegistry isolation (INV-037)",
      iterations: 300,
      adversarialSeeds: [jitterSeq, calcSeq, nanSeq],
      generate: { rng in
        let n = rng.nextInt(in: 3...8)
        return (0..<n).map { _ in
          let hint: ResizableHint = switch rng.nextInt(in: 0...4) {
          case 0: .fixed
          case 1: .resizable(false, true)
          case 2: .accessDeniedHint
          default: .unknown
          }
          return ObsStep(
            reqW: rng.nextInt(in: 0...5) == 0 ? rng.nextAdversarialCGFloat(in: -50...1500) : rng.nextCGFloat(in: 200...1600),
            reqH: rng.nextInt(in: 0...5) == 0 ? rng.nextAdversarialCGFloat(in: -50...1000) : rng.nextCGFloat(in: 150...1000),
            actW: rng.nextInt(in: 0...5) == 0 ? rng.nextAdversarialCGFloat(in: -50...1500) : rng.nextCGFloat(in: 160...1400),
            actH: rng.nextInt(in: 0...5) == 0 ? rng.nextAdversarialCGFloat(in: -50...1000) : rng.nextCGFloat(in: 110...1000),
            hint: hint
          )
        }
      },
      shrink: { PBTShrink.array($0) },
      property: { steps in
        // A. Arbitrary adversarial OS response sequence MUST converge within <= 3 consecutive mismatches
        var caps = WindowCapabilities()
        var mismatchesWithoutConv = 0
        for st in steps {
          let req = CGRect(x: 0, y: 0, width: st.reqW, height: st.reqH)
          let act = CGRect(x: 0, y: 0, width: st.actW, height: st.actH)
          let outcome = caps.observeActualFrame(requested: req, actual: act, hint: st.hint)
          if outcome == .updated {
            mismatchesWithoutConv += 1
            if mismatchesWithoutConv >= WindowCapabilities.maxUnsettledObservations {
              return "Lyapunov bound violated: \(mismatchesWithoutConv) consecutive .updated without converging!"
            }
          } else {
            mismatchesWithoutConv = 0
            if !caps.converged {
              return "outcome=\(outcome) but caps.converged == false"
            }
          }
          if caps.consecutiveMismatches > WindowCapabilities.maxUnsettledObservations {
            return "consecutiveMismatches \(caps.consecutiveMismatches) exceeded bound \(WindowCapabilities.maxUnsettledObservations)"
          }
        }

        // B. Closed-loop simulation across all 8 stranger archetypes on diverse slot sizes (INV-037b)
        for arch in StrangerArchetype.allCases {
          for slot in [CGRect(x: 0, y: 40, width: 1400, height: 800), CGRect(x: 0, y: 40, width: 700, height: 750), CGRect(x: 0, y: 40, width: 460, height: 600)] {
            var c = WindowCapabilities()
            var stepsTaken = 0
            for step in 0..<10 {
              if c.converged { break }
              let target = fitWindowInSlot(slot: slot, capabilities: c)
              stepsTaken += 1
              let actW: CGFloat
              let actH: CGFloat
              let hint: ResizableHint
              switch arch {
              case .fixedSizeCalc: (actW, actH, hint) = (232, 322, .fixed)
              case .fixedWidthSettings: (actW, actH, hint) = (715, target.height, .resizable(false, true))
              case .wideProMinWidth: (actW, actH, hint) = (max(target.width, 920), target.height, .unknown)
              case .maxSizeClamped: (actW, actH, hint) = (min(target.width, 420), min(target.height, 500), .unknown)
              case .aspect16x9Player:
                let r: CGFloat = 16.0 / 9.0
                actW = target.width > target.height * r ? target.height * r : target.width
                actH = target.width > target.height * r ? target.height : target.width / r
                hint = .unknown
              case .terminalGrid12x18:
                (actW, actH, hint) = (max(120, floor(target.width / 12) * 12), max(120, floor(target.height / 18) * 18), .unknown)
              case .adversarialJitter:
                (actW, actH, hint) = (step % 2 == 0 ? 500 : 509, target.height, .unknown)
              case .accessDeniedUIPI:
                (actW, actH, hint) = (640, 480, .accessDeniedHint)
              }
              let actual = CGRect(x: target.minX, y: target.minY, width: actW, height: actH)
              c.observeActualFrame(requested: target, actual: actual, hint: hint)
            }
            if !c.converged || stepsTaken > WindowCapabilities.maxUnsettledObservations {
              return "archetype \(arch) in \(slot.size) failed to converge in <=3 steps: converged=\(c.converged), steps=\(stepsTaken)"
            }
            // Zero-oscillation settle check: once converged, centered fixed window is settled against its fitted target!
            if arch == .fixedSizeCalc {
              let fitted = fitWindowInSlot(slot: slot, capabilities: c)
              if !c.isSettledFor(current: fitted, target: fitted) {
                return "fixedSizeCalc not settled at its own centered fitted rect \(fitted) -> ping-pong!"
              }
            }
          }
        }

        // C. Per-entity CapabilityRegistry isolation (INV-037a same-bundle 2-window witness):
        //    w2 settling at 480 MUST NEVER erase w1's learned minW=540!
        var reg = CapabilityRegistry()
        for _ in 0..<4 {
          reg.observe(key: "ide#win-1", requested: CGRect(x: 0, y: 0, width: 480, height: 700), actual: CGRect(x: 0, y: 0, width: 540, height: 700))
          reg.observe(key: "ide#win-2", requested: CGRect(x: 0, y: 0, width: 480, height: 700), actual: CGRect(x: 0, y: 0, width: 480, height: 700))
        }
        let c1 = reg.getOrDefault("ide#win-1"), c2 = reg.getOrDefault("ide#win-2")
        if c1.effectiveMinWidth < 539 || !c1.converged || !c2.converged {
          return "CapabilityRegistry cross-window contamination: c1.minW=\(c1.effectiveMinWidth) conv=\(c1.converged), c2.conv=\(c2.converged)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-054 (Universal WindowRole Classification & Safe-Zone Clamp, INV-038)

  private struct RoleCase: CustomStringConvertible {
    let isMainCandidate, hasOwner, isDialogOrFloating, isSheet: Bool
    let rect: CGRect
    let parentRect: CGRect?
    var description: String {
      "main=\(isMainCandidate) owner=\(hasOwner) dlg=\(isDialogOrFloating) sheet=\(isSheet) r=\(rect) p=\(String(describing: parentRect))"
    }
  }

  private static func propBug054_UniversalWindowRoleClassification() {
    let seeds: [RoleCase] = [
      // Multi-window stranger app's 2nd unowned main window (BUG-054): MUST be .main (never hijacked as popup!)
      RoleCase(isMainCandidate: false, hasOwner: false, isDialogOrFloating: false, isSheet: false,
               rect: CGRect(x: 100, y: 100, width: 900, height: 700), parentRect: nil),
      // Frameless Electron AXUnknown main window: MUST be .main!
      RoleCase(isMainCandidate: true, hasOwner: false, isDialogOrFloating: false, isSheet: false,
               rect: CGRect(x: 0, y: 40, width: 1200, height: 800), parentRect: nil),
      // Full-rect AXSheet matching parent (INV-038a witness): MUST be .sheet, NEVER .main!
      RoleCase(isMainCandidate: true, hasOwner: true, isDialogOrFloating: false, isSheet: true,
               rect: CGRect(x: 0, y: 40, width: 1200, height: 800), parentRect: CGRect(x: 0, y: 40, width: 1200, height: 800)),
      // Compact stranger dialog/alert (150x100): >= minPopup(120x80) & isDialog -> .popup!
      RoleCase(isMainCandidate: false, hasOwner: true, isDialogOrFloating: true, isSheet: false,
               rect: CGRect(x: 300, y: 300, width: 150, height: 100), parentRect: CGRect(x: 0, y: 40, width: 1200, height: 800)),
      // Tiny tooltip/HUD (80x30): -> .utility!
      RoleCase(isMainCandidate: false, hasOwner: true, isDialogOrFloating: true, isSheet: false,
               rect: CGRect(x: 300, y: 300, width: 80, height: 30), parentRect: CGRect(x: 0, y: 40, width: 1200, height: 800)),
      // Compact manageable main app (Stickies 300x140): -> .main!
      RoleCase(isMainCandidate: true, hasOwner: false, isDialogOrFloating: false, isSheet: false,
               rect: CGRect(x: 50, y: 50, width: 300, height: 140), parentRect: nil),
      // Non-finite rect: -> .utility!
      RoleCase(isMainCandidate: true, hasOwner: false, isDialogOrFloating: false, isSheet: false,
               rect: CGRect(x: CGFloat.nan, y: 0, width: 800, height: 600), parentRect: nil),
    ]

    let safeRect = CGRect(x: 0, y: 84, width: 1174, height: 776)
    let stageBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)

    PBT.forAll(
      "PROP-BUG-054-role",
      "classifyWindowRole never misclassifies main/sheet/dialog windows & clampRoleRect clamps strictly popups/sheets into safeRect (INV-038)",
      iterations: 350,
      adversarialSeeds: seeds,
      generate: { rng in
        let r: CGRect = rng.nextInt(in: 0...8) == 0
          ? rng.nextCGRect(adversarial: true)
          : CGRect(
            x: rng.nextCGFloat(in: -500...2000),
            y: rng.nextCGFloat(in: -200...1200),
            width: rng.choose([60, 100, 140, 160, 232, 420, 900, 1400]),
            height: rng.choose([30, 70, 95, 110, 140, 322, 650, 850])
          )
        let p: CGRect? = rng.nextBool()
          ? CGRect(x: 0, y: 40, width: rng.choose([0, 80, 900, 1400]), height: rng.choose([0, 60, 600, 800]))
          : nil
        return RoleCase(
          isMainCandidate: rng.nextBool(),
          hasOwner: rng.nextBool(),
          isDialogOrFloating: rng.nextBool(),
          isSheet: rng.nextBool(),
          rect: r,
          parentRect: p
        )
      },
      property: { c in
        let role = classifyWindowRole(
          isMainCandidate: c.isMainCandidate, hasOwner: c.hasOwner,
          isDialogOrFloating: c.isDialogOrFloating, isSheet: c.isSheet,
          rect: c.rect, parentRect: c.parentRect
        )
        let finitePos = StageLayout.isFiniteRect(c.rect) && c.rect.standardized.width > 0 && c.rect.standardized.height > 0
        if !finitePos {
          if role != .utility { return "non-finite/zero rect classified as \(role), expected .utility" }
          return nil
        }
        let r = c.rect.standardized
        // 1. Sheet ALWAYS .sheet (never tiled as .main!)
        if c.isSheet && role != .sheet {
          return "sheet window misclassified as \(role)"
        }
        // 2. Dialog/Floating NEVER .main
        if c.isDialogOrFloating && !c.isSheet && role == .main {
          return "dialog/floating window misclassified as .main"
        }
        // 3. Main unowned non-sheet non-dialog manageable window ALWAYS .main (never hijacked as popup!)
        if c.isMainCandidate && !c.hasOwner && !c.isSheet && !c.isDialogOrFloating
          && r.width >= StageLayout.minManageableWindowWidth && r.height >= StageLayout.minManageableWindowHeight {
          if role != .main { return "manageable unowned main candidate misclassified as \(role)" }
        }
        // 4. Unowned 2nd main document window (no parentRect, >= manageable) NEVER hijacked as popup!
        if !c.hasOwner && !c.isSheet && !c.isDialogOrFloating && c.parentRect == nil
          && r.width >= StageLayout.minManageableWindowWidth && r.height >= StageLayout.minManageableWindowHeight {
          if role != .main { return "2nd unowned main window misclassified as \(role)" }
        }
        // 5. clampRoleRect semantics
        let clamped = clampRoleRect(role: role, rect: c.rect, safeRect: safeRect, stageBounds: stageBounds)
        switch role {
        case .main, .utility:
          if clamped != nil { return "clampRoleRect unexpectedly clamped \(role)" }
        case .popup, .sheet:
          guard let cl = clamped, isFiniteRect(cl) else { return "clampRoleRect returned nil/non-finite for \(role)" }
          if cl.minX < safeRect.minX - 1e-6 || cl.maxX > safeRect.maxX + 1e-6
            || cl.minY < safeRect.minY - 1e-6 || cl.maxY > safeRect.maxY + 1e-6 {
            return "clamped \(role) rect \(cl) escaped safeRect \(safeRect)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-074 (Compact Stranger-App Window Admission Floor 160x110)

  private static func propBug074_CompactStrangerWindowAdmission() {
    let seeds: [(CGFloat, CGFloat)] = [
      (300, 140), // macOS Stickies (previously dropped by 220x150!)
      (300, 120), // Mini player (previously dropped!)
      (232, 322), // macOS Calculator (previously dropped off-screen by 400x280!)
      (160, 110), // Exact lower boundary -> admitted
      (159.9, 110), // Just below width floor -> rejected
      (160, 109.9), // Just below height floor -> rejected
      (1, 1),     // 1px menubar/helper ghost -> rejected
      (0, 0), (-200, -150), (.nan, 300), (300, .infinity),
    ]
    PBT.forAll(
      "PROP-BUG-074",
      "StageLayout compact stranger-app floor (160x110) admits Stickies/Calculator/mini-players while rejecting <160x110 & non-finite ghosts",
      adversarialSeeds: seeds,
      generate: { rng in
        (rng.nextAdversarialCGFloat(in: -50...1200), rng.nextAdversarialCGFloat(in: -50...900))
      },
      property: { (w, h) in
        if StageLayout.minManageableWindowWidth != 160 || StageLayout.minManageableWindowHeight != 110 {
          return "minManageableWindow constants drifted: \(StageLayout.minManageableWindowWidth)x\(StageLayout.minManageableWindowHeight)"
        }
        let ok = StageLayout.isManageableWindowSize(width: w, height: h)
        let expected = w.isFinite && h.isFinite && w >= 160 && h >= 110
        if ok != expected {
          return "isManageableWindowSize(\(w), \(h)) == \(ok), expected \(expected)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-081 (External-Launch Auto-Adoption FSM, Non-Manageable Immunity & Anti-Recursion, INV-051a)

  private static func propBug081_ExternalLaunchAutoAdoptionFSM() {
    let baseMain = ForegroundActivationInput(
      frontPid: 900, frontBundleId: "com.apple.systempreferences",
      isOwnApp: false, isRegularActivationPolicy: true, isTransientSystemOverlay: false,
      hasBlockingModal: false, isInProgrammaticGraceWindow: false, isWithinAntiThrashCooldown: false,
      isOnStageDisplay: true, belongsToTiledApp: false, windowRole: .main,
      frontWindowId: 202, matchedEntityId: "app-system-settings", isVisibleInCurrentRibbon: false
    )
    var coldNewLaunch = baseMain; coldNewLaunch.matchedEntityId = nil
    var alreadyTiled = baseMain; alreadyTiled.isVisibleInCurrentRibbon = true
    var childPopup = baseMain; childPopup.belongsToTiledApp = true; childPopup.windowRole = .popup; childPopup.frontWindowId = 303
    var childSheet = baseMain; childSheet.belongsToTiledApp = true; childSheet.windowRole = .sheet; childSheet.frontWindowId = 304
    var spotlightOverlay = baseMain; spotlightOverlay.frontBundleId = "com.apple.Spotlight"
    var raycastOverlay = baseMain; raycastOverlay.frontBundleId = "com.raycast.macos"
    var imeOverlay = baseMain; imeOverlay.frontBundleId = "com.apple.inputmethod.SCIM"
    var inGrace = baseMain; inGrace.isInProgrammaticGraceWindow = true
    var inCooldown = baseMain; inCooldown.isWithinAntiThrashCooldown = true
    var offDisplay = baseMain; offDisplay.isOnStageDisplay = false
    var accessoryApp = baseMain; accessoryApp.isRegularActivationPolicy = false
    var fullscreenApp = baseMain; fullscreenApp.isNativeFullScreen = true
    var utilityPalette = baseMain; utilityPalette.isUtilityPalette = true
    var inactiveStage = baseMain; inactiveStage.stageActive = false

    let seeds = [
      baseMain, coldNewLaunch, alreadyTiled, childPopup, childSheet,
      spotlightOverlay, raycastOverlay, imeOverlay, inGrace, inCooldown,
      offDisplay, accessoryApp, fullscreenApp, utilityPalette, inactiveStage,
    ]
    let bundles = [
      "com.apple.systempreferences", "com.apple.calculator", "com.apple.Safari",
      "com.apple.Spotlight", "com.raycast.macos", "com.runningwithcrayons.Alfred",
      "com.apple.inputmethod.SCIM", "com.apple.controlcenter", "com.apple.notificationcenterui",
      "com.stranger.pro", "",
    ]
    let roles: [WindowRole] = [.main, .popup, .sheet, .utility]

    PBT.forAll(
      "PROP-BUG-081",
      "classifyForegroundActivation adopts external main apps, ignores overlays/grace/off-display, clamps child popups & prevents recursion (INV-051a)",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        ForegroundActivationInput(
          frontPid: pid_t(rng.choose([-1, 0, 101, 500, 900])),
          frontBundleId: rng.choose(bundles),
          isOwnApp: rng.nextInt(in: 0...6) == 0,
          isRegularActivationPolicy: rng.nextInt(in: 0...5) != 0,
          isTransientSystemOverlay: rng.nextInt(in: 0...6) == 0,
          hasBlockingModal: rng.nextInt(in: 0...6) == 0,
          isInProgrammaticGraceWindow: rng.nextInt(in: 0...4) == 0,
          isWithinAntiThrashCooldown: rng.nextInt(in: 0...5) == 0,
          isOnStageDisplay: rng.nextInt(in: 0...5) != 0,
          belongsToTiledApp: rng.nextInt(in: 0...3) == 0,
          windowRole: rng.choose(roles),
          frontWindowId: rng.choose([nil, 0, -1, 101, 202]),
          matchedEntityId: rng.choose([nil, "", "   ", "app-sys", "app-calc"]),
          isVisibleInCurrentRibbon: rng.nextInt(in: 0...3) == 0,
          stageActive: rng.nextInt(in: 0...7) != 0,
          isNativeFullScreen: rng.nextInt(in: 0...6) == 0,
          isUtilityPalette: rng.nextInt(in: 0...6) == 0
        )
      },
      property: { inp in
        let dec = classifyForegroundActivation(inp)
        let isOverlay = inp.isTransientSystemOverlay || isTransientSystemOverlayBundleId(inp.frontBundleId)
        let cleanEid = inp.matchedEntityId.flatMap {
          let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t
        }
        // 1. Non-manageable / overlay / own app / modal / fullscreen / utility palette ALWAYS ignored
        if !inp.stageActive || inp.isOwnApp || !inp.isRegularActivationPolicy || isOverlay
            || inp.hasBlockingModal || inp.isNativeFullScreen || inp.isUtilityPalette || inp.windowRole == .utility {
          if dec != .ignoreNonManageable {
            return "non-manageable input produced \(dec) instead of .ignoreNonManageable: \(inp)"
          }
          return nil
        }
        // 2. Child popup/sheet of already-tiled app -> clampTransientPopup (when wid > 0)
        if inp.belongsToTiledApp && (inp.windowRole == .popup || inp.windowRole == .sheet) {
          if let wid = inp.frontWindowId, wid > 0 {
            if dec != .clampTransientPopup(windowId: wid) {
              return "tiled app popup/sheet produced \(dec), expected .clampTransientPopup(\(wid))"
            }
          } else if dec != .ignoreNonManageable {
            return "popup without valid wid produced \(dec)"
          }
          return nil
        }
        // 3. Already tiled & visible -> 0ms highlight only (never re-adopts!)
        if let eid = cleanEid, inp.isVisibleInCurrentRibbon {
          if dec != .alreadyTiledVisible(entityId: eid) {
            return "already-tiled visible entity produced \(dec), expected .alreadyTiledVisible(\(eid))"
          }
          return nil
        }
        // 4. Grace window, cooldown, off-display, non-main, or invalid pid -> ignoreNonManageable (zero recursion!)
        if inp.isInProgrammaticGraceWindow || inp.isWithinAntiThrashCooldown
            || !inp.isOnStageDisplay || inp.windowRole != .main || inp.frontPid <= 0 {
          if dec != .ignoreNonManageable {
            return "guarded activation produced \(dec), expected .ignoreNonManageable: \(inp)"
          }
          return nil
        }
        // 5. External or newly launched regular main app on Stage display -> MUST auto-adopt!
        let expected = AdoptionDecision.adoptNewOrExternalApp(entityId: cleanEid, pid: inp.frontPid, bundleId: inp.frontBundleId)
        if dec != expected {
          return "external main app on Stage produced \(dec), expected \(expected)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-083 (Deterministic Backdrop Z-Order Action Across All 120 Permutations & #143 Sandwich Witness, INV-051b)

  private struct ZOrderSimCase: CustomStringConvertible {
    let entries: [ZOrderWindowEntry]
    let backdropWid: Int
    let targetWids: [Int]
    let stageBounds: CGRect
    var description: String {
      "stack=\(entries.map(\.windowId)) bd=\(backdropWid) targets=\(targetWids)"
    }
  }

  private static func applyZOrderAction(
    _ action: BackdropZOrderAction,
    stack: [ZOrderWindowEntry],
    backdropWid: Int
  ) -> [ZOrderWindowEntry] {
    var out = stack
    let bdEntry = out.first(where: { $0.windowId == backdropWid }) ?? ZOrderWindowEntry(windowId: backdropWid, bounds: nil, isOwnStageWindow: true)
    switch action {
    case .noOp:
      return out
    case .anchorBelow(let anchorWid):
      out.removeAll { $0.windowId == backdropWid }
      if let idx = out.firstIndex(where: { $0.windowId == anchorWid }) {
        out.insert(bdEntry, at: idx + 1)
      } else {
        out.append(bdEntry)
      }
      return out
    case .hoistBackdropThenRaiseTargets(let targetWids):
      let tSet = Set(targetWids)
      var raised: [ZOrderWindowEntry] = []
      for tw in targetWids {
        if let e = out.first(where: { $0.windowId == tw }) {
          raised.append(e)
        } else {
          raised.append(ZOrderWindowEntry(windowId: tw, bounds: CGRect(x: 100, y: 100, width: 600, height: 500), isOwnStageWindow: false))
        }
      }
      let rest = out.filter { $0.windowId != backdropWid && !tSet.contains($0.windowId) }
      return raised + [bdEntry] + rest
    }
  }

  private static func propBug083_BackdropZOrderSandwichAndPermutations() {
    let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let inStage = CGRect(x: 100, y: 80, width: 700, height: 600)
    let otherScreen = CGRect(x: 1600, y: 80, width: 700, height: 600)

    // Exact #143 sandwich witness: [Target_C(101), Displaced_A(99), Target_B(102), Backdrop(50)]
    let sandwich = ZOrderSimCase(
      entries: [
        ZOrderWindowEntry(windowId: 101, bounds: inStage),
        ZOrderWindowEntry(windowId: 99, bounds: inStage),
        ZOrderWindowEntry(windowId: 102, bounds: inStage),
        ZOrderWindowEntry(windowId: 50, bounds: stage, isOwnStageWindow: true),
      ],
      backdropWid: 50, targetWids: [101, 102], stageBounds: stage
    )
    // Exact #143 top-leak witness: [Displaced_A(99), Target_C(101), Target_B(102), Backdrop(50)]
    let topLeak = ZOrderSimCase(
      entries: [
        ZOrderWindowEntry(windowId: 99, bounds: inStage),
        ZOrderWindowEntry(windowId: 101, bounds: inStage),
        ZOrderWindowEntry(windowId: 102, bounds: inStage),
        ZOrderWindowEntry(windowId: 50, bounds: stage, isOwnStageWindow: true),
      ],
      backdropWid: 50, targetWids: [101, 102], stageBounds: stage
    )
    // Foreign on OTHER screen above backdrop MUST NOT trigger needless hoist!
    let otherScreenClean = ZOrderSimCase(
      entries: [
        ZOrderWindowEntry(windowId: 88, bounds: otherScreen),
        ZOrderWindowEntry(windowId: 101, bounds: inStage),
        ZOrderWindowEntry(windowId: 50, bounds: stage, isOwnStageWindow: true),
        ZOrderWindowEntry(windowId: 99, bounds: inStage),
      ],
      backdropWid: 50, targetWids: [101], stageBounds: stage
    )

    // Exhaustively generate all 5! = 120 permutations of [T1, T2, Displaced_A, Foreign_X, BD]
    let fiveItems: [ZOrderWindowEntry] = [
      ZOrderWindowEntry(windowId: 101, bounds: inStage),
      ZOrderWindowEntry(windowId: 102, bounds: inStage),
      ZOrderWindowEntry(windowId: 99, bounds: inStage),
      ZOrderWindowEntry(windowId: 77, bounds: inStage),
      ZOrderWindowEntry(windowId: 50, bounds: stage, isOwnStageWindow: true),
    ]
    func permutations<T>(_ arr: [T]) -> [[T]] {
      if arr.count <= 1 { return [arr] }
      var res: [[T]] = []
      for i in 0..<arr.count {
        var rest = arr; let head = rest.remove(at: i)
        for p in permutations(rest) { res.append([head] + p) }
      }
      return res
    }
    let all120Seeds = permutations(fiveItems).map {
      ZOrderSimCase(entries: $0, backdropWid: 50, targetWids: [101, 102], stageBounds: stage)
    }

    PBT.forAll(
      "PROP-BUG-083",
      "computeBackdropZOrderAction eliminates sandwich & top-leak bugs across all 120 permutations + randomized stacks with strict idempotence (INV-051b)",
      iterations: 200,
      adversarialSeeds: [sandwich, topLeak, otherScreenClean] + all120Seeds,
      generate: { rng in
        let tCount = rng.nextInt(in: 1...3)
        let targetWids = (0..<tCount).map { 100 + $0 }
        var pool: [ZOrderWindowEntry] = targetWids.map { ZOrderWindowEntry(windowId: $0, bounds: inStage) }
        let foreignCount = rng.nextInt(in: 0...4)
        for i in 0..<foreignCount {
          let rect = rng.nextInt(in: 0...3) == 0 ? otherScreen : inStage
          pool.append(ZOrderWindowEntry(windowId: 200 + i, bounds: rect, isOwnStageWindow: false))
        }
        if rng.nextInt(in: 0...6) != 0 {
          pool.append(ZOrderWindowEntry(windowId: 50, bounds: stage, isOwnStageWindow: true))
        }
        if rng.nextBool() {
          pool.append(ZOrderWindowEntry(windowId: 51, bounds: stage, isOwnStageWindow: true))
        }
        return ZOrderSimCase(entries: rng.shuffle(pool), backdropWid: 50, targetWids: targetWids, stageBounds: stage)
      },
      shrink: { c in
        PBTShrink.array(c.entries).filter { !$0.isEmpty }.map {
          ZOrderSimCase(entries: $0, backdropWid: c.backdropWid, targetWids: c.targetWids, stageBounds: c.stageBounds)
        }
      },
      property: { c in
        // Explicit regression checks on exact #143 sandwich & top-leak
        if c.entries.map(\.windowId) == [101, 99, 102, 50] && c.targetWids == [101, 102] {
          let act = computeBackdropZOrderAction(stack: c.entries, backdropWindowId: 50, targetWindowIds: [101, 102], stageBounds: stage)
          if act == .noOp { return "BUG-083 sandwich witness [101, 99, 102, 50] returned .noOp!" }
        }
        if c.entries.map(\.windowId) == [99, 101, 102, 50] && c.targetWids == [101, 102] {
          let act = computeBackdropZOrderAction(stack: c.entries, backdropWindowId: 50, targetWindowIds: [101, 102], stageBounds: stage)
          if act == .noOp { return "BUG-083 top-leak witness [99, 101, 102, 50] returned .noOp!" }
        }

        let action = computeBackdropZOrderAction(
          stack: c.entries, backdropWindowId: c.backdropWid, targetWindowIds: c.targetWids, stageBounds: c.stageBounds
        )
        let after = applyZOrderAction(action, stack: c.entries, backdropWid: c.backdropWid)
        guard let bdPos = after.firstIndex(where: { $0.windowId == c.backdropWid }) else {
          return "backdrop \(c.backdropWid) missing after applying \(action)"
        }
        let targetSet = Set(c.targetWids)
        // 1. EVERY target window MUST be strictly above backdrop
        for tw in c.targetWids {
          guard let tPos = after.firstIndex(where: { $0.windowId == tw }) else {
            return "target window \(tw) missing after applying \(action)"
          }
          if tPos >= bdPos {
            return "target \(tw) at idx \(tPos) not above backdrop at idx \(bdPos) after \(action)"
          }
        }
        // 2. ZERO on-stage non-target non-own windows may remain above backdrop!
        for (idx, e) in after.enumerated() where idx < bdPos {
          if e.windowId == c.backdropWid || e.isOwnStageWindow || targetSet.contains(e.windowId) { continue }
          if StageLayout.isForeignWindowInStage(windowRect: e.bounds, stageBounds: c.stageBounds) {
            return "foreign/displaced window \(e.windowId) survived above backdrop at idx \(idx) < \(bdPos) after \(action)"
          }
        }
        // 3. Strict idempotence: re-running on normalized stack MUST be .noOp!
        let second = computeBackdropZOrderAction(
          stack: after, backdropWindowId: c.backdropWid, targetWindowIds: c.targetWids, stageBounds: c.stageBounds
        )
        if second != .noOp {
          return "computeBackdropZOrderAction not idempotent: after \(action) second pass returned \(second)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-085 (Persistent CapabilityStore Corruption/NaN/Scale/LRU/TTL/1-Shot & SQLite Temp-DB Round-Trip, INV-047)

  private static func propBug085_PersistentCapabilityStoreAndSQLiteRoundTrip() {
    let corruptPayloads: [String] = [
      "",
      "{not valid json",
      "[]",
      // Corrupt consecutiveMismatches=99 with converged=false (#143 witness) + minW > maxW + huge confidence 1e30!
      """
      {"version":1,"records":[
        {"key":"app.corrupt","scaleMilli":2000,"updatedAt":1000,"confidence":1e30,"ttlSeconds":3600,
         "capabilities":{"resizableW":true,"resizableH":true,"minW":600,"maxW":400,"consecutiveMismatches":99,"converged":false,"settleTolerance":6}},
        {"key":"","scaleMilli":2000,"updatedAt":1000,"confidence":1,"ttlSeconds":3600,"capabilities":{}},
        {"key":"app.badscale","scaleMilli":0,"updatedAt":1000,"confidence":1,"ttlSeconds":3600,"capabilities":{}},
        {"key":"app.negtime","scaleMilli":2000,"updatedAt":-50,"confidence":1,"ttlSeconds":3600,"capabilities":{}},
        {"key":"app.denied","scaleMilli":2000,"updatedAt":1000,"confidence":1,"ttlSeconds":3600,"capabilities":{"accessDenied":true,"fixedW":500}},
        {"key":"app.huge","scaleMilli":2000,"updatedAt":1000,"confidence":1,"ttlSeconds":3600,"capabilities":{"fixedW":999999}}
      ]}
      """,
      // Legacy bare array format with stale TTL record
      """
      [{"key":"app.stale","scaleMilli":2000,"updatedAt":10,"ttlSeconds":100,"capabilities":{"fixedW":232,"fixedH":322}}]
      """,
    ]

    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("macstage-pbt-085-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    PBT.forAll(
      "PROP-BUG-085",
      "CapabilityStore resists corrupt/NaN/stale JSON, isolates 8 DPI scales, enforces LRU/converged/1-shot warm hit & round-trips through SQLite StorageService (INV-047)",
      iterations: 200,
      adversarialSeeds: corruptPayloads,
      generate: { rng in
        if rng.nextInt(in: 0...4) == 0 { return rng.nextString(maxLength: 60, mode: .unicode) }
        let key = rng.choose(["com.apple.calculator", "com.apple.systempreferences", "com.apple.Terminal", "org.blenderfoundation.blender", ""])
        let sc = rng.choose([0, 400, 1000, 1250, 1500, 2000, 3000, 9999])
        let upd = rng.choose([-10.0, 0.0, 500.0, 1000.0, 5000.0])
        let cm = rng.choose([-5, 0, 2, 3, 99])
        let minW = rng.choose([-10.0, 0.0, 300.0, 600.0, 900.0, 50000.0])
        let maxW = rng.choose([200.0, 400.0, 800.0, 1400.0])
        let conf = rng.choose(["1", "5", "0.5", "1e30"])
        return """
        {"version":1,"records":[{"key":"\(key)","scaleMilli":\(sc),"updatedAt":\(upd),"confidence":\(conf),"ttlSeconds":1000,
        "capabilities":{"minW":\(minW),"maxW":\(maxW),"consecutiveMismatches":\(cm),"converged":false,"settleTolerance":6}}]}
        """
      },
      property: { rawJSON in
        // 1. scaleToMilli safety on adversarial Float64 values (incl. 1e300 / NaN / -Inf)
        for sf in [CGFloat.nan, .infinity, -.infinity, -2.0, 0.0, 0.5, 1.0, 1.5, 2.0, 3.0, 1e20, 1e300] {
          let sm = CapabilityStore.scaleToMilli(sf)
          if !CapabilityStore.isValidScaleMilli(sm) {
            return "scaleToMilli(\(sf)) returned invalid scaleMilli=\(sm)"
          }
        }

        // 2. Corrupt/arbitrary JSON decode never crashes and every surviving entry satisfies INV-047 invariants
        let now = 1005.0
        let decoded = CapabilityStore.decodeJSON(Data(rawJSON.utf8), now: now)
        if decoded.count > CapabilityStore.maxEntries {
          return "decoded.count \(decoded.count) exceeded maxEntries"
        }
        for rec in decoded.allRecords {
          if !rec.isValid { return "invalid record survived decodeJSON: \(rec)" }
          if rec.capabilities.consecutiveMismatches > WindowCapabilities.maxUnsettledObservations {
            return "unclamped consecutiveMismatches survived: \(rec.capabilities.consecutiveMismatches)"
          }
          if rec.capabilities.consecutiveMismatches >= WindowCapabilities.maxUnsettledObservations && !rec.capabilities.converged {
            return "INV-047 violation: cm >= 3 but converged == false after decodeJSON!"
          }
          if let lo = rec.capabilities.minW, let hi = rec.capabilities.maxW, lo > hi {
            return "inverted minW=\(lo) > maxW=\(hi) survived decodeJSON"
          }
        }
        if rawJSON.contains("app.corrupt") {
          guard let cc = decoded.lookup(key: "app.corrupt", scaleMilli: 2000, now: now) else {
            return "app.corrupt valid-salvage record lost on decodeJSON"
          }
          if cc.minW != 600 || cc.maxW != 600 || cc.consecutiveMismatches != 3 || !cc.converged {
            return "app.corrupt sanitization wrong: \(cc)"
          }
          if decoded.lookup(key: "app.denied", scaleMilli: 2000, now: now) != nil {
            return "accessDenied record was not rejected from CapabilityStore"
          }
          if decoded.lookup(key: "app.huge", scaleMilli: 2000, now: now) != nil {
            return "oversized 999999pt dimension record was not rejected"
          }
        }

        // 3. Scale-bucket isolation across 8 DPIs, TTL/clock-skew eviction, LRU cap, reset(key:) & 1-shot warm hit
        var store = CapabilityStore(maxEntries: 6, defaultTTLSeconds: 1000)
        let calcCaps = WindowCapabilities(resizableW: false, resizableH: false, fixedW: 232, fixedH: 322, converged: true)
        store.upsert(key: "com.apple.calculator", scaleMilli: 2000, capabilities: calcCaps, now: 1000)
        for sc in [1000, 1250, 1500, 1750, 2000, 2250, 2500, 3000] {
          let hit = store.lookup(key: "com.apple.calculator", scaleMilli: sc, now: 1050)
          if (hit != nil) != (sc == 2000) {
            return "scale isolation failed for scaleMilli=\(sc): hit=\(String(describing: hit))"
          }
        }
        // Expired TTL & clock skew
        if store.lookup(key: "com.apple.calculator", scaleMilli: 2000, now: 2001) != nil {
          return "TTL expiry failed at now=2001"
        }
        if store.lookup(key: "com.apple.calculator", scaleMilli: 2000, now: 999) != nil {
          return "clock-skew guard failed at now=999 < updatedAt=1000"
        }
        // 1-shot warm hit (INV-047b): first fit is immediately settled with 0 resize bounce!
        let slot = CGRect(x: 0, y: 40, width: 1170, height: 760)
        let (warmRect, isWarm) = store.warmFit(key: "com.apple.calculator", scaleMilli: 2000, slot: slot, now: 1050)
        if !isWarm || abs(warmRect.width - 232) > 1e-6 || abs(warmRect.height - 322) > 1e-6 {
          return "1-shot warmFit failed for Calculator: warm=\(isWarm), rect=\(warmRect)"
        }
        var verifyCaps = store.lookup(key: "com.apple.calculator", scaleMilli: 2000, now: 1050)!
        let outcome = verifyCaps.observeActualFrame(requested: warmRect, actual: warmRect, hint: .fixed)
        if outcome != .settled || !verifyCaps.isSettledFor(current: warmRect, target: warmRect) {
          return "warm hit bounced instead of settling in 1 frame: outcome=\(outcome)"
        }
        // LRU cap bound
        for i in 0..<12 {
          store.upsert(key: "app.lru.\(i)", scaleMilli: 2000, capabilities: WindowCapabilities(minW: CGFloat(300 + i * 10)), now: 1000 + Double(i))
          if store.count > 6 { return "LRU cap exceeded: count=\(store.count) > 6" }
        }
        // reset(key:) removes all scale buckets of that key without touching peers
        store.upsert(key: "app.reset.me", scaleMilli: 1000, capabilities: WindowCapabilities(minW: 420), now: 1020)
        store.upsert(key: "app.reset.me", scaleMilli: 2000, capabilities: WindowCapabilities(minW: 420), now: 1021)
        store.upsert(key: "app.keep.me", scaleMilli: 2000, capabilities: WindowCapabilities(minW: 510), now: 1022)
        store.reset(key: "app.reset.me")
        if store.lookup(key: "app.reset.me", scaleMilli: 1000, now: 1025) != nil
            || store.lookup(key: "app.reset.me", scaleMilli: 2000, now: 1025) != nil {
          return "reset(key:) left stale scale bucket behind"
        }
        if store.lookup(key: "app.keep.me", scaleMilli: 2000, now: 1025)?.minW != 510 {
          return "reset(key:) accidentally wiped sibling app.keep.me"
        }

        // 4. Real StorageService SQLite temp-DB persistence round-trip (sampled on seed pass to stay fast)
        if rawJSON.isEmpty {
          let dbPath = tmpDir.appendingPathComponent("cap-rt-\(UUID().uuidString).db").path
          let svc = StorageService(dbPath: dbPath)
          guard let blob = store.encodeJSON() else { return "CapabilityStore.encodeJSON returned nil" }
          svc.saveCapabilityStore(blob)
          guard let loadedBlob = svc.loadCapabilityStore() else {
            return "StorageService.loadCapabilityStore returned nil after saveCapabilityStore"
          }
          let rehydrated = CapabilityStore.decodeJSON(loadedBlob, now: 1025)
          if rehydrated.lookup(key: "app.keep.me", scaleMilli: 2000, now: 1025)?.minW != 510 {
            return "SQLite StorageService round-trip lost persisted capability record"
          }
          svc.deleteSetting(key: StorageService.capabilityStoreKey)
          if svc.loadCapabilityStore() != nil {
            return "StorageService.deleteSetting failed to clear capabilityStoreKey"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-086 (TilingWavePlanner Per-PID Serialization, Distinct-PID Concurrency & Displaced IDs, INV-048)

  private struct WaveJob: Equatable, CustomStringConvertible {
    let id: Int
    let pid: pid_t
    var description: String { "j\(id)(p\(pid))" }
  }

  private static func propBug086_TilingWavePlannerAndPrewarmIds() {
    let seeds: [[WaveJob]] = [
      [],
      [WaveJob(id: 0, pid: 100), WaveJob(id: 1, pid: 200), WaveJob(id: 2, pid: 300)],
      [WaveJob(id: 0, pid: 100), WaveJob(id: 1, pid: 100), WaveJob(id: 2, pid: 100)],
      [WaveJob(id: 0, pid: 100), WaveJob(id: 1, pid: 200), WaveJob(id: 2, pid: 100), WaveJob(id: 3, pid: 200)],
      [WaveJob(id: 0, pid: 0), WaveJob(id: 1, pid: -1), WaveJob(id: 2, pid: 100)],
    ]

    PBT.forAll(
      "PROP-BUG-086",
      "TilingWavePlanner.groupByPid & planWaves serialize same-PID FIFO, separate distinct PIDs for concurrency, and displacedEntityIds is exact (INV-048)",
      iterations: 300,
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 0...14)
        let pidPool: [pid_t] = [-1, 0, 100, 200, 300, 400]
        return (0..<n).map { i in WaveJob(id: i, pid: rng.choose(pidPool)) }
      },
      shrink: { PBTShrink.array($0) },
      property: { jobs in
        // 1. groupByPid: pairwise disjoint PIDs across groups, exact multiset bijection, exact FIFO order within each PID!
        let groups = TilingWavePlanner.groupByPid(jobs, pidOf: \.pid)
        let flattened = groups.flatMap { $0 }
        if flattened.count != jobs.count || Set(flattened.map(\.id)) != Set(jobs.map(\.id)) {
          return "groupByPid lost/duplicated jobs: in=\(jobs.count) out=\(flattened.count)"
        }
        var seenGroupPids = Set<pid_t>()
        for g in groups {
          guard let first = g.first else { return "groupByPid emitted empty group" }
          let normPid: pid_t = first.pid > 0 ? first.pid : 0
          if !seenGroupPids.insert(normPid).inserted {
            return "groupByPid split pid=\(normPid) across multiple concurrent groups!"
          }
          for item in g {
            let p: pid_t = item.pid > 0 ? item.pid : 0
            if p != normPid { return "groupByPid mixed pid \(p) into group \(normPid)" }
          }
          let expectedFIFO = jobs.filter { ($0.pid > 0 ? $0.pid : 0) == normPid }.map(\.id)
          if g.map(\.id) != expectedFIFO {
            return "groupByPid broke same-PID FIFO order: got \(g.map(\.id)) != \(expectedFIFO)"
          }
        }

        // 2. planWaves: every parallel wave has strictly distinct positive PIDs, exact bijection, FIFO preserved per PID
        let waves = TilingWavePlanner.planWaves(jobs, pidOf: \.pid)
        let waveFlat = waves.flatMap { $0 }
        if waveFlat.count != jobs.count || Set(waveFlat.map(\.id)) != Set(jobs.map(\.id)) {
          return "planWaves lost/duplicated jobs"
        }
        var lastWaveByPid: [pid_t: [Int]] = [:]
        for w in waves {
          var wavePids = Set<pid_t>()
          for item in w {
            if item.pid > 0 && !wavePids.insert(item.pid).inserted {
              return "planWaves placed two jobs of same pid=\(item.pid) into the same parallel wave!"
            }
            if item.pid > 0 { lastWaveByPid[item.pid, default: []].append(item.id) }
          }
        }
        for (pid, ids) in lastWaveByPid {
          let expected = jobs.filter { $0.pid == pid }.map(\.id)
          if ids != expected { return "planWaves broke FIFO order for pid=\(pid): \(ids) != \(expected)" }
        }

        // 3. displacedEntityIds: exact set difference preserving order & deduplicating
        let prev = jobs.prefix(jobs.count / 2).map { "e-\($0.pid)" }
        let next = jobs.suffix(jobs.count - jobs.count / 2).map { "e-\($0.pid)" }
        let disp = TilingWavePlanner.displacedEntityIds(prevVisible: prev, nextVisible: next)
        let nextSet = Set(next)
        if Set(disp).count != disp.count { return "displacedEntityIds emitted duplicates: \(disp)" }
        if disp.contains(where: { nextSet.contains($0) }) { return "displacedEntityIds included still-visible ID: \(disp)" }
        for p in prev where !nextSet.contains(p) {
          if !disp.contains(p) { return "displacedEntityIds missed displaced ID '\(p)'" }
        }

        // 4. Pure WindowCapabilities.swift neighborPrewarmIds safety (incl. Int.max freeSlots!)
        let ord = jobs.map { "w-\($0.id)" }
        let pw = neighborPrewarmIds(ordered: ord, offset: 1, freeSlots: 2, pinnedCount: 1)
        if pw.count > 2 || Set(pw).count != pw.count {
          return "neighborPrewarmIds returned invalid output: \(pw)"
        }
        _ = neighborPrewarmIds(ordered: ord, offset: 0, freeSlots: Int.max, pinnedCount: 1)
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-088 (Single-Axis Fixed Preservation Under AspectRatio, Exact (k+1) Grid Snap Bitwise Idempotence & Terminal Non-Locking, INV-049)

  private struct GridAspectCase: CustomStringConvertible {
    let slot: CGRect
    let caps: WindowCapabilities
    var description: String { "slot=\(slot) caps=\(caps)" }
  }

  private static func propBug088_GridStepAspectFixedAxisOptimalityAndBitwiseIdempotence() {
    let seeds: [GridAspectCase] = [
      // Exact #143 Witness 1: fixedW=400, fixedH=nil, aspectRatio=1.0, slot=800x300 MUST keep w == 400!
      GridAspectCase(slot: CGRect(x: 0, y: 40, width: 800, height: 300),
                     caps: WindowCapabilities(resizableW: false, resizableH: true, fixedW: 400, aspectRatio: 1.0)),
      // Symmetric single-axis fixedH=260, fixedW=nil, aspectRatio=2.0, slot=300x600 MUST keep h == 260!
      GridAspectCase(slot: CGRect(x: 0, y: 40, width: 300, height: 600),
                     caps: WindowCapabilities(resizableW: true, resizableH: false, fixedH: 260, aspectRatio: 2.0)),
      // Exact #143 Witness 2: w=799.999999995, base=0, step=8 MUST snap to 792 (NEVER unaligned 799.999999995)!
      GridAspectCase(slot: CGRect(x: 0, y: 40, width: 799.999999995, height: 600),
                     caps: WindowCapabilities(gridStepW: 8, gridBaseW: 0)),
      // Exact #143 Witness 3: non-dyadic base=0.1, step=2.1, k=61 -> w1=128.2 -> re-fit MUST stay exact 128.2 (bitwise idempotent!)
      GridAspectCase(slot: CGRect(x: 0, y: 40, width: 130.0, height: 600),
                     caps: WindowCapabilities(gridStepW: 2.1, gridBaseW: 0.1)),
      // Both axes grid-stepped terminal
      GridAspectCase(slot: CGRect(x: 10, y: 40, width: 717, height: 816),
                     caps: WindowCapabilities(minW: 240, minH: 160, gridStepW: 8, gridStepH: 16, gridBaseW: 12, gridBaseH: 28)),
    ]

    PBT.forAll(
      "PROP-BUG-088",
      "fitWindowInSlot preserves single-axis fixed under aspectRatio, snaps grids with exact (k+1) bitwise idempotence & never falsely locks terminal resizableH (INV-049)",
      iterations: 350,
      adversarialSeeds: seeds,
      generate: { rng in
        let slot = CGRect(
          x: rng.nextCGFloat(in: -1920...2560).rounded(),
          y: rng.nextCGFloat(in: 0...400).rounded(),
          width: rng.choose([128.2, 130.0, 476.0, 717.0, 799.999999995, 800.0, 1170.0, 1440.0, rng.nextCGFloat(in: 200...2000)]),
          height: rng.choose([260.0, 300.0, 600.0, 728.0, 816.0, rng.nextCGFloat(in: 200...1400)])
        )
        var c = WindowCapabilities()
        switch rng.nextInt(in: 0...3) {
        case 0: // single-axis fixedW + aspectRatio
          c.resizableW = false; c.fixedW = rng.nextCGFloat(in: 200...900).rounded()
          c.aspectRatio = rng.choose([0.5, 1.0, 4.0 / 3.0, 16.0 / 9.0, 2.0])
        case 1: // single-axis fixedH + aspectRatio
          c.resizableH = false; c.fixedH = rng.nextCGFloat(in: 180...700).rounded()
          c.aspectRatio = rng.choose([0.5, 1.0, 4.0 / 3.0, 16.0 / 9.0, 2.0])
        case 2: // grid-stepped (including non-dyadic steps!)
          c.gridStepW = rng.choose([2.1, 7.3, 8.0, 9.0, 10.0, 12.0, 16.0])
          c.gridBaseW = rng.choose([0.0, 0.1, 4.0, 12.0, 24.0])
          c.gridStepH = rng.choose([2.1, 14.0, 16.0, 18.0, 20.0])
          c.gridBaseH = rng.choose([0.0, 0.1, 28.0, 32.0])
          c.minW = 100; c.minH = 100
        default: // free aspect ratio
          c.aspectRatio = rng.choose([0.5, 4.0 / 3.0, 1.0, 16.0 / 9.0, sqrt(2.0), 21.0 / 9.0])
        }
        return GridAspectCase(slot: slot, caps: c)
      },
      shrink: { c in
        PBTShrink.cgRect(c.slot).map { GridAspectCase(slot: $0, caps: c.caps) }
      },
      property: { c in
        let r1 = fitWindowInSlot(slot: c.slot, capabilities: c.caps)
        let r2 = fitWindowInSlot(slot: r1, capabilities: c.caps)
        let s = c.slot.standardized
        // 1. Strict containment
        if r1.minX < s.minX || r1.maxX > s.maxX || r1.minY < s.minY || r1.maxY > s.maxY {
          return "r1=\(r1) escaped slot=\(s)"
        }
        // 2. Exact bitwise idempotence: fit(fit(slot)) == fit(slot)!
        if r1 != r2 {
          return "fitWindowInSlot NOT bitwise idempotent: r1=\(r1) vs r2=\(r2)"
        }
        let sc = c.caps.sanitized()
        // 3. Single-axis fixed MUST NEVER be mutated by aspectRatio!
        if let fw = sc.fixedW, fw <= s.width {
          if r1.width != fw { return "fixedW=\(fw) was mutated to \(r1.width) under aspectRatio=\(String(describing: sc.aspectRatio))!" }
        }
        if let fh = sc.fixedH, fh <= s.height {
          if r1.height != fh { return "fixedH=\(fh) was mutated to \(r1.height) under aspectRatio=\(String(describing: sc.aspectRatio))!" }
        }
        // 4. Exact grid-step alignment & maximality (adding 1 step exceeds ub!)
        if sc.aspectRatio == nil && sc.fixedW == nil, let step = sc.gridStepW {
          let base = sc.gridBaseW ?? 0
          let ub = min(sc.maxW ?? s.width, s.width)
          let lb = min(sc.minW ?? 0, ub)
          if ub >= base {
            let k = max(0, floor((ub - base) / step))
            let kStar = (base + (k + 1) * step <= ub) ? (k + 1) : k
            let expected = base + kStar * step
            if expected >= lb && expected > 0 && expected <= ub {
              if r1.width != expected {
                return "grid snap W suboptimal/unaligned: got \(r1.width), expected \(expected) (base=\(base), step=\(step), ub=\(ub))"
              }
            }
          }
        }
        // 5. Terminal (baseH=28, cellH=16) across 20 varying slot heights MUST NEVER falsely lock resizableH = false!
        if abs(c.slot.width - 717) < 1e-6 && c.caps.gridStepH == 16 {
          var termCaps = WindowCapabilities()
          let heights: [CGFloat] = [728, 735, 729, 740, 723, 737, 731, 744, 719, 733, 725, 739, 727, 741, 721, 736, 730, 743, 722, 734]
          for h in heights {
            let slotH = CGRect(x: 0, y: 40, width: 717, height: h)
            let req = fitWindowInSlot(slot: slotH, capabilities: termCaps)
            let snappedH = 28 + floor(max(0, req.height - 28) / 16) * 16
            let actual = CGRect(x: req.minX, y: req.minY, width: req.width, height: snappedH)
            termCaps.observeActualFrame(requested: req, actual: actual)
            if !termCaps.resizableH || termCaps.fixedH != nil {
              return "BUG-088 regression: terminal resizableH falsely locked at slotH=\(h): \(termCaps)"
            }
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-089 (Pro Software Utility Palette Classification — Never Hijacks Main or Gets Popup-Clamped)

  private static func propBug089_UtilityPaletteDisambiguation() {
    struct PaletteCase: CustomStringConvertible {
      let subrole: String
      let role: String
      let isModal: Bool
      let isMain: Bool
      let hasTitle: Bool
      let size: CGSize
      var description: String { "sub=\(subrole) role=\(role) modal=\(isModal) main=\(isMain) title=\(hasTitle) sz=\(size)" }
    }
    let seeds: [PaletteCase] = [
      PaletteCase(subrole: "AXFloatingWindow", role: "AXWindow", isModal: false, isMain: false, hasTitle: true, size: CGSize(width: 240, height: 520)),
      PaletteCase(subrole: "AXSystemFloatingWindow", role: "AXWindow", isModal: false, isMain: false, hasTitle: true, size: CGSize(width: 260, height: 400)),
      PaletteCase(subrole: "AXInspector", role: "AXWindow", isModal: false, isMain: false, hasTitle: true, size: CGSize(width: 300, height: 600)),
      PaletteCase(subrole: "AXUtility", role: "AXWindow", isModal: false, isMain: false, hasTitle: true, size: CGSize(width: 220, height: 300)),
      PaletteCase(subrole: "AXDrawer", role: "AXWindow", isModal: false, isMain: false, hasTitle: false, size: CGSize(width: 200, height: 500)),
      PaletteCase(subrole: "", role: "AXPopover", isModal: false, isMain: false, hasTitle: false, size: CGSize(width: 320, height: 240)),
      // Modal floating/dialog MUST NOT be classified as utility palette — it must remain popup/sheet!
      PaletteCase(subrole: "AXFloatingWindow", role: "AXWindow", isModal: true, isMain: false, hasTitle: true, size: CGSize(width: 360, height: 220)),
      PaletteCase(subrole: "AXDialog", role: "AXWindow", isModal: false, isMain: false, hasTitle: true, size: CGSize(width: 400, height: 240)),
      PaletteCase(subrole: "AXSheet", role: "AXSheet", isModal: false, isMain: false, hasTitle: false, size: CGSize(width: 500, height: 300)),
      PaletteCase(subrole: "AXStandardWindow", role: "AXWindow", isModal: false, isMain: true, hasTitle: true, size: CGSize(width: 1200, height: 800)),
    ]
    let subroles = ["AXFloatingWindow", "AXSystemFloatingWindow", "AXInspector", "AXUtility", "AXDrawer", "AXDialog", "AXSystemDialog", "AXSheet", "AXStandardWindow", "AXUnknown", ""]
    let roles = ["AXWindow", "AXPopover", "AXSheet", ""]
    let safe = CGRect(x: 0, y: 44, width: 1170, height: 760)
    let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)

    PBT.forAll(
      "PROP-BUG-089",
      "isUtilityPalette classifies non-modal floating toolbars/inspectors as .utility (never .main or clamped .popup) while preserving modal dialogs & sheets",
      iterations: 250,
      adversarialSeeds: seeds,
      generate: { rng in
        PaletteCase(
          subrole: rng.choose(subroles),
          role: rng.choose(roles),
          isModal: rng.nextBool(),
          isMain: rng.nextBool(),
          hasTitle: rng.nextBool(),
          size: CGSize(width: rng.choose([80, 150, 240, 420, 1200]), height: rng.choose([40, 100, 240, 520, 800]))
        )
      },
      property: { c in
        let isPal = isUtilityPalette(subrole: c.subrole, role: c.role, isModal: c.isModal, isMain: c.isMain, hasTitle: c.hasTitle, size: c.size)
        let isSheet = (c.subrole == "AXSheet" || c.role == "AXSheet")
        let isDialog = (c.subrole == "AXDialog" || c.subrole == "AXSystemDialog")
        let isPaletteSub = ["AXFloatingWindow", "AXSystemFloatingWindow", "AXInspector", "AXUtility", "AXDrawer"].contains(c.subrole) || c.role == "AXPopover"

        if c.isModal && isPal { return "modal window misclassified as utility palette: \(c)" }
        if (isSheet || isDialog) && isPal { return "sheet/dialog misclassified as utility palette: \(c)" }
        if !c.isModal && !isSheet && !isDialog && isPaletteSub && !isPal {
          return "non-modal floating palette not detected: \(c)"
        }

        let rect = CGRect(x: 200, y: 200, width: c.size.width, height: c.size.height)
        let role = classifyWindowRole(
          isMainCandidate: c.subrole == "AXStandardWindow" || c.isMain,
          hasOwner: !c.isMain,
          isDialogOrFloating: isDialog || isPaletteSub || c.isModal,
          isSheet: isSheet,
          rect: rect,
          parentRect: CGRect(x: 0, y: 44, width: 1200, height: 800),
          isUtilityPalette: isPal
        )
        if isPal {
          if role != .utility { return "utility palette classified as \(role) instead of .utility: \(c)" }
          if clampRoleRect(role: role, rect: rect, safeRect: safe, stageBounds: stage) != nil {
            return "utility palette was unexpectedly popup-clamped!"
          }
        }
        if isSheet && role != .sheet { return "sheet misclassified as \(role)" }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-090-badge (WindowCapabilities.constraintBadgeLabel & constraintBadgeText Determinism & Extreme-Value Safety)

  private static func propBug090_CapabilityConstraintBadges() {
    let seeds: [WindowCapabilities] = [
      WindowCapabilities(),
      WindowCapabilities(resizableW: false, resizableH: false, fixedW: 232, fixedH: 322),
      WindowCapabilities(resizableW: false, fixedW: 715),
      WindowCapabilities(resizableH: false, fixedH: 480),
      WindowCapabilities(aspectRatio: 16.0 / 9.0),
      WindowCapabilities(gridStepW: 8, gridStepH: 16),
      WindowCapabilities(minW: 820),
      WindowCapabilities(minW: 200), // <= 240 -> free window -> nil badge
      // Adversarial huge/NaN/Inf values MUST NEVER trap Int(round(...))!
      WindowCapabilities(fixedW: 1e20, fixedH: 400),
      WindowCapabilities(minW: 1e308),
      WindowCapabilities(minW: .infinity, fixedW: .nan, aspectRatio: .nan, gridStepW: .infinity),
    ]

    PBT.forAll(
      "PROP-BUG-090-badge",
      "WindowCapabilities.constraintBadgeLabel & constraintBadgeText classify fixed/aspect/grid/wide/free windows deterministically without trapping on extreme Float64 values",
      iterations: 200,
      adversarialSeeds: seeds,
      generate: { rng in
        WindowCapabilities(
          minW: rng.nextBool() ? rng.nextAdversarialCGFloat(in: -50...2000) : nil,
          fixedW: rng.nextInt(in: 0...4) == 0 ? rng.nextAdversarialCGFloat(in: -50...1500) : nil,
          fixedH: rng.nextInt(in: 0...4) == 0 ? rng.nextAdversarialCGFloat(in: -50...1500) : nil,
          aspectRatio: rng.nextInt(in: 0...4) == 0 ? rng.nextAdversarialCGFloat(in: -1...10) : nil,
          gridStepW: rng.nextInt(in: 0...4) == 0 ? rng.nextAdversarialCGFloat(in: -5...80) : nil,
          gridStepH: rng.nextInt(in: 0...4) == 0 ? rng.nextAdversarialCGFloat(in: -5...80) : nil
        )
      },
      property: { caps in
        let s = caps.sanitized()
        let label = caps.constraintBadgeLabel
        let text = caps.constraintBadgeText
        if (label == nil) != (text == nil) {
          return "label/text presence mismatch: label=\(String(describing: label)) vs text=\(String(describing: text))"
        }
        if s.fixedW != nil || s.fixedH != nil {
          if label != "固定尺寸" { return "fixed window got label \(String(describing: label))" }
        } else if s.aspectRatio != nil {
          if label != "比例锁定" { return "aspect window got label \(String(describing: label))" }
        } else if s.gridStepW != nil || s.gridStepH != nil {
          if label != "网格对齐" { return "grid window got label \(String(describing: label))" }
        } else if let mw = s.minW, mw > StageLayout.minRibbonColumnWidth {
          if label != "宽窗" { return "wide window minW=\(mw) got label \(String(describing: label))" }
        } else {
          if label != nil { return "free window got unexpected badge \(String(describing: label))" }
        }
        return nil
      }
    )
  }
}
