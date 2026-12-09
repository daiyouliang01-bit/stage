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
}
