import ApplicationServices
import Cocoa
import Combine
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Round 2 Full-Module System PBTs (BUG-052..080, Extra INV-038a Witnesses & #116/#120/#127 Unified Single 44pt Top Bar)

enum SystemStrangerAppTests {
  private static let repoRoot: String = {
    let thisFile = URL(fileURLWithPath: #filePath)
    // macos-app/Tests/System/SystemStrangerAppTests.swift -> repo root
    return thisFile
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .path
  }()

  private static func readRepoFile(_ relPath: String) -> String {
    (try? String(contentsOfFile: "\(repoRoot)/\(relPath)", encoding: .utf8)) ?? ""
  }

  @MainActor
  static func run() async {
    print("SystemStrangerAppTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug052_AXWindowHandleCacheAndSymbol()
    propBug053_WindowTilingEngineCapabilityIsolation()
    propBug054_PopupSafeZone2DAndMultiWindowNonHijack()
    propBug055_WordBoundaryAgentDiscoveryAndConfig()
    propBug056_UniversalAppBundleAndElectronDetection()
    propBug057_DirectInputInjectorPidFallback()
    propBug058_WeChatExactPredicateAndUniversalDefaults()
    propBug062_ZeroPersonalMagpieLeakage()
    propBug065_StageViewMathUltrawideRepeatCount()
    propBug067_068_BundleLocatorCacheAndZeroProbing()
    propBug069_HighFrequencyStoreIsolation()
    propBug070_NarrowTopRibbonAndFourStateRow2()
    propBug071_UrgentRestorePolicyAndDedicatedQueue()
    propBug072_PortableBuildAndVerifyScripts()
    propBug073_BilingualAXNoiseAndTimestamps()
    propBug075_TopBarExact44ptZeroDividerOverflow()
    propBug076_MacOS27GhostPidMinusOneRecovery()
    propBug077_LargeBatchQuitPartialRestoreJournalSafety()
    propBug079_UnifiedSingle44ptTopBarCenterAndNoDupColSwitcher()
    propBug080_SpatialHiddenTitlebarZeroBackdropOcclusion()
    propBug082_RightGroupedTopBarAndBottomRailPartitionZeroOverflow()
    propBug086_FastSkipToleranceAndConcurrentWaveWiring()
    propBug087_BorrowJournalMinimizedHiddenFullscreenBijection()
    propBug090_SingleWindowReturnScaleIsolationAndTooltips()
    propBug092_FocusRimAndTopBarActiveIndicatorGeometry()
    propBug093_094_MainActorDeChurnAndDebugHarnessTelemetryContract()
    propBug096_UnclippedModeSwitchAndDockCapsuleBudgets()
    propBug097_1440ptUnclippedContextControlsAndComposerVerticalClearance()
    propBug098_ForegroundManageableWindowPreferenceAndColdLaunchRetries()
    propBug099_TightFastSkipInFlightGraceAndChromeSettled()
    propBug100_BorderlessSmoothFocusMotionNoAppEdgeColorLines()
    propBug101_UnfamiliarAppWindowReplacementCapabilitySelfHealAndOutOfSlotGuard()
  }

  // MARK: - PROP-BUG-052 (AXWindowHandleCache LRU/TTL/PID Validation & _AXUIElementGetWindow)

  private enum CacheOp: CustomStringConvertible {
    case put(wid: CGWindowID, pid: pid_t, tag: Int)
    case get(wid: CGWindowID, pid: pid_t)
    case invalidatePid(pid_t)
    case advance(Double)
    case clear
    var description: String {
      switch self {
      case .put(let w, let p, let t): return "put(w=\(w),p=\(p),t=\(t))"
      case .get(let w, let p): return "get(w=\(w),p=\(p))"
      case .invalidatePid(let p): return "inv(p=\(p))"
      case .advance(let dt): return "dt(\(dt))"
      case .clear: return "clear"
      }
    }
  }

  private static func propBug052_AXWindowHandleCacheAndSymbol() {
    let seedOps: [CacheOp] = [
      .put(wid: 100, pid: 10, tag: 1),
      .get(wid: 100, pid: 20),       // wrong PID -> miss & evict!
      .put(wid: 0, pid: 10, tag: 2), // wid==0 rejected
      .put(wid: 101, pid: 0, tag: 3), // pid==0 rejected
      .put(wid: 102, pid: 10, tag: 4),
      .advance(200.0),               // expired past TTL
      .get(wid: 102, pid: 10),
    ]

    PBT.forAll(
      "PROP-BUG-052",
      "AXWindowHandleCache enforces LRU capacity, TTL expiry, PID validation & _AXUIElementGetWindow availability",
      iterations: 250,
      adversarialSeeds: [seedOps],
      generate: { rng in
        rng.actionSequence(length: 4...40) { r in
          switch r.nextInt(in: 0...4) {
          case 0: return .put(wid: CGWindowID(r.nextInt(in: 0...12)), pid: pid_t(r.nextInt(in: 0...4)), tag: r.nextInt(in: 1...999))
          case 1: return .get(wid: CGWindowID(r.nextInt(in: 0...12)), pid: pid_t(r.nextInt(in: 0...4)))
          case 2: return .invalidatePid(pid_t(r.nextInt(in: 1...4)))
          case 3: return .advance(r.choose([-5.0, 0.0, 1.0, 10.0, 150.0]))
          default: return .clear
          }
        }
      },
      shrink: { PBTShrink.array($0) },
      property: { ops in
        if !AXWindowGateway.hasPrivateWindowIDSymbol {
          return "HIServices _AXUIElementGetWindow symbol unavailable on macOS"
        }
        let cap = 4
        let ttl = 60.0
        var cache = AXWindowHandleCache<Int>(capacity: cap, ttlSeconds: ttl)
        var model: [CGWindowID: (pid: pid_t, tag: Int, storedAt: Double)] = [:]
        var now = 1000.0

        for op in ops {
          switch op {
          case .put(let wid, let pid, let tag):
            cache.put(wid: wid, pid: pid, handle: tag, now: now)
            if wid != 0 && pid > 0 { model[wid] = (pid, tag, now) }
          case .get(let wid, let pid):
            let got = cache.get(wid: wid, expectedPid: pid, now: now)
            if let g = got {
              guard let m = model[wid] else { return "cache returned unstored handle for wid=\(wid)" }
              if m.pid != pid { return "cache returned handle for wrong pid=\(pid) (stored pid=\(m.pid))" }
              let age = now - m.storedAt
              if age > ttl || age < 0 { return "cache returned expired/clock-skewed handle age=\(age)" }
              if g != m.tag { return "cache returned stale tag \(g) != \(m.tag)" }
            }
          case .invalidatePid(let pid):
            cache.invalidate(pid: pid)
            model = model.filter { $0.value.pid != pid }
            for w in 1...12 as ClosedRange<CGWindowID> {
              if cache.get(wid: w, expectedPid: pid, now: now) != nil {
                return "invalidate(pid: \(pid)) left wid=\(w) alive"
              }
            }
          case .advance(let dt):
            now += dt
          case .clear:
            cache.clear(); model.removeAll()
          }
          if cache.count > cap {
            return "cache.count \(cache.count) exceeded capacity \(cap)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-053-sys (WindowTilingEngine Wide Pro MinWidth > 860 & Per-Window Isolation)

  @MainActor
  private static func propBug053_WindowTilingEngineCapabilityIsolation() {
    PBT.forAll(
      "PROP-BUG-053-engine",
      "WindowTilingEngine supports >860pt pro app minWidth (e.g. Blender 960pt), isolates multi-window #win- capabilities & converges <=3 steps",
      iterations: 120,
      generate: { rng in
        (rng.nextCGFloat(in: 870...1800), rng.nextCGFloat(in: 300...650))
      },
      property: { (wideMinW, narrowW) in
        if WindowTilingEngine.maxCredibleMinWidth < 1600 {
          return "maxCredibleMinWidth \(WindowTilingEngine.maxCredibleMinWidth) still truncates wide pro apps"
        }
        let engine = WindowTilingEngine()
        engine.clearKnownMinWidths()
        let ent1 = StageEntity(
          id: "app-stranger-pro", baseId: "app-stranger-pro", pid: 100, name: "Blender", kind: .desktopApp,
          bundleId: "org.blenderfoundation.blender", appPath: nil, cliCommand: nil, cwd: nil, modeLabel: "桌面应用",
          windowId: 10, windowTitle: "Scene 1", windowBounds: nil, windowBadge: nil, windowCount: 2,
          isActive: true, lastActiveAt: 0, isRunning: true, isStreaming: false, unreadCount: 0, summary: "", activeSubId: ""
        )
        let ent2 = StageEntity(
          id: "app-stranger-pro#win-20", baseId: "app-stranger-pro", pid: 100, name: "Blender", kind: .desktopApp,
          bundleId: "org.blenderfoundation.blender", appPath: nil, cliCommand: nil, cwd: nil, modeLabel: "桌面应用",
          windowId: 20, windowTitle: "Inspector", windowBounds: nil, windowBadge: nil, windowCount: 2,
          isActive: false, lastActiveAt: 0, isRunning: true, isStreaming: false, unreadCount: 0, summary: "", activeSubId: ""
        )
        for _ in 0..<3 {
          engine.observeCapability(entityId: ent1.id, requested: CGRect(x: 0, y: 0, width: 700, height: 800), actual: CGRect(x: 0, y: 0, width: wideMinW, height: 800))
          engine.observeCapability(entityId: ent2.id, requested: CGRect(x: 0, y: 0, width: narrowW, height: 800), actual: CGRect(x: 0, y: 0, width: narrowW, height: 800))
        }
        let learned1 = engine.knownMinWidth(for: ent1)
        let learned2 = engine.knownMinWidth(for: ent2)
        if abs(learned1 - wideMinW) > 1.0 {
          return "wide pro app minW=\(wideMinW) not preserved: got \(learned1)"
        }
        if learned2 >= wideMinW - 1.0 {
          return "sibling #win- entity inherited parent wide minW: \(learned2)"
        }
        if !engine.capabilities(for: ent1.id).converged || !engine.capabilities(for: ent2.id).converged {
          return "capabilities failed to converge in <=3 observations"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-054-sys (Extra INV-038a Z3 Witnesses: popupSafeQuartzRect, 2D Safe Zone & Sibling Non-Hijack)

  private struct SafeZoneCase: CustomStringConvertible {
    let primaryH: CGFloat
    let slotAppKit: CGRect
    let stageQ: CGRect
    let popup: CGRect
    var description: String { "primaryH=\(primaryH) slot=\(slotAppKit) popup=\(popup)" }
  }

  private static func propBug054_PopupSafeZone2DAndMultiWindowNonHijack() {
    // Exact Z3 INV-038a Witness 1 (#74): slotH=180 -> old max(topY+200, ...) overflowed +22pt into bottom ribbon bar!
    let witness1 = SafeZoneCase(
      primaryH: 900,
      slotAppKit: CGRect(x: 0, y: 60, width: 1000, height: 180),
      stageQ: CGRect(x: 0, y: 0, width: 1440, height: 900),
      popup: CGRect(x: 200, y: 670, width: 300, height: 220)
    )
    // Exact Z3 INV-038a Witness 2 (#74): popup (800, 200, 500, 300) overlaps rightDrawer by +150pt -> isPopupOutOfSafeZone MUST be true!
    let witness2 = SafeZoneCase(
      primaryH: 900,
      slotAppKit: CGRect(x: 12, y: 76, width: 1138, height: 700),
      stageQ: CGRect(x: 0, y: 0, width: 1440, height: 900),
      popup: CGRect(x: 800, y: 200, width: 500, height: 300)
    )

    PBT.forAll(
      "PROP-BUG-054-sys",
      "PerimeterStageController popupSafeQuartzRect never overflows bottom bar, 2D isPopupOutOfSafeZone catches rightDrawer overlap & sibling docs never hijacked (INV-038a)",
      iterations: 300,
      adversarialSeeds: [witness1, witness2],
      generate: { rng in
        let pH = rng.choose([CGFloat(720), 900, 1080, 1440])
        let slotW = rng.nextCGFloat(in: 360...2000)
        let slotH = rng.nextCGFloat(in: 20...1200)
        let slotY = rng.nextCGFloat(in: 40...200)
        let slot = CGRect(x: rng.nextCGFloat(in: 0...400), y: slotY, width: slotW, height: slotH)
        let stageQ = CGRect(x: slot.minX, y: 0, width: slotW + 266, height: pH)
        let pop = CGRect(
          x: rng.nextCGFloat(in: -200...2400),
          y: rng.nextCGFloat(in: -100...1500),
          width: rng.nextCGFloat(in: 120...900),
          height: rng.nextCGFloat(in: 80...800)
        )
        return SafeZoneCase(primaryH: pH, slotAppKit: slot, stageQ: stageQ, popup: pop)
      },
      property: { c in
        let safe = PerimeterStageController.computePopupSafeQuartzRect(
          stageSlotAppKit: c.slotAppKit, stageQuartz: c.stageQ, primaryH: c.primaryH
        )
        let topBarBotQ = c.primaryH - c.slotAppKit.maxY
        let botBarTopQ = c.primaryH - c.slotAppKit.minY
        // 1. INV-038a Witness 1: safe MUST stay strictly inside [topBarBotQ, botBarTopQ] (zero bottom-bar overflow!)
        if safe.minY < topBarBotQ - 1e-6 || safe.maxY > botBarTopQ + 1e-6 {
          return "popupSafeQuartzRect \(safe) escaped vertical slot [\(topBarBotQ), \(botBarTopQ)]"
        }
        if safe.minX < c.slotAppKit.minX - 1e-6 || safe.maxX > c.slotAppKit.maxX + 1e-6 {
          return "popupSafeQuartzRect \(safe) escaped horizontal slot [\(c.slotAppKit.minX), \(c.slotAppKit.maxX)]"
        }
        // 2. INV-038a Witness 2: 2D OOB check catches horizontal overflow into rightDrawer!
        let oob = PerimeterStageController.isPopupOutOfSafeZone(c.popup, stage: c.stageQ, safe: safe)
        if (c.popup.minX < safe.minX - 3 || c.popup.maxX > safe.maxX + 3 || c.popup.minY < safe.minY - 3 || c.popup.maxY > safe.maxY + 3) && !oob {
          return "isPopupOutOfSafeZone missed 2D overflow: popup=\(c.popup) vs safe=\(safe)"
        }
        // 3. Clamping any popup into safe yields !isPopupOutOfSafeZone when safe is inside stageQ
        if safe.width > 0 && safe.height > 0 && c.stageQ.contains(CGPoint(x: safe.midX, y: safe.midY)) {
          let clamped = StageLayout.clampPopupRect(c.popup, into: safe, stageBounds: c.stageQ)
          if PerimeterStageController.isPopupOutOfSafeZone(clamped, stage: c.stageQ, safe: safe) {
            return "clamped popup \(clamped) still reported OOB vs safe=\(safe)"
          }
        }
        // 4. Full-rect AXSheet / dialog NEVER misclassified as main window (INV-038a Witness 3)
        let mainRect = CGRect(x: 100, y: 100, width: 800, height: 600)
        if PerimeterStageController.isMainWindowCandidate(
          windowId: 50, knownMainWindowIds: [50], matchesAXIdentity: true,
          rect: mainRect, mainRects: [mainRect], isSheet: true
        ) {
          return "full-rect AXSheet was misclassified as main window!"
        }
        if PerimeterStageController.isMainWindowCandidate(
          windowId: 50, knownMainWindowIds: [50], matchesAXIdentity: true,
          rect: mainRect, mainRects: [mainRect], isDialogOrFloating: true
        ) {
          return "dialog/floating window was misclassified as main window!"
        }
        // 5. Multi-window stranger app's 2nd document window NEVER hijacked as popup (BUG-054)
        if PerimeterStageController.shouldTreatCGWindowAsPopup(
          wid: 202, mainTiledWids: [101], siblingDocumentWids: [202],
          belongsToTiledApp: true, isQuickLook: false, rect: mainRect
        ) {
          return "2nd document window of multi-window stranger app was hijacked as popup!"
        }
        if !PerimeterStageController.shouldTreatCGWindowAsPopup(
          wid: 303, mainTiledWids: [101], siblingDocumentWids: [202],
          belongsToTiledApp: true, isQuickLook: false, rect: CGRect(x: 200, y: 200, width: 320, height: 180)
        ) {
          return "true child dialog popup was not recognized"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-055 (Word-Boundary Agent Discovery & Universal agents.json, INV-042b)

  private static func propBug055_WordBoundaryAgentDiscoveryAndConfig() {
    let falsePositives: [(String, String, [String])] = [
      ("com.mongodb.compass", "MongoDB Compass", ["omp"]),
      ("com.apple.Compressor", "Compressor", ["omp"]),
      ("com.stranger.component", "Component Studio", ["omp"]),
      ("com.stranger.extraeditor", "ExtraEditor", ["trae"]),
      ("com.company.acompiler", "ACompiler", ["omp"]),
    ]
    let truePositives: [(String, String, [String])] = [
      ("local.cli.omp", "OMP", ["omp"]),
      ("com.example.omp-desktop", "OMP", ["omp"]),
      ("com.trae.app", "Trae", ["trae"]),
      ("com.anthropic.claudefordesktop", "Claude", ["claude"]),
      ("com.microsoft.VSCode", "Visual Studio Code", ["com.microsoft.vscode", "visual studio code"]),
    ]

    let configRaw = readRepoFile("config/agents.json")
    let parsedCfg = try? JSONDecoder().decode(AgentsConfigFileDTO.self, from: Data(configRaw.utf8))

    PBT.forAll(
      "PROP-BUG-055",
      "SystemService.matchesAgentPattern enforces word/segment boundaries (MongoDB Compass/Compressor NEVER match omp) & agents.json is valid (INV-042b)",
      iterations: 250,
      generate: { rng in
        let prefix = rng.choose(["a", "c", "ex", "re", "de", "un", "pro", "super"])
        let suffix = rng.choose(["ass", "ressor", "onent", "iler", "ute", "ditor", "ing"])
        let needle = rng.choose(["omp", "trae"])
        let word = prefix + needle + suffix
        return ("com.stranger.\(word)", word.capitalized, needle)
      },
      property: { (bid, name, needle) in
        for (fb, fn, pats) in falsePositives {
          if SystemService.matchesAgentPattern(bundleId: fb, appName: fn, patterns: pats) {
            return "false positive: (\(fb), \(fn)) matched \(pats)"
          }
        }
        for (tb, tn, pats) in truePositives {
          if !SystemService.matchesAgentPattern(bundleId: tb, appName: tn, patterns: pats) {
            return "false negative: (\(tb), \(tn)) missed \(pats)"
          }
        }
        // Randomized mid-word embedding MUST NOT match short needle
        if SystemService.matchesAgentPattern(bundleId: bid, appName: name, patterns: [needle]) {
          return "mid-word embedding (\(bid), \(name)) falsely matched '\(needle)'"
        }
        // Live config/agents.json validation: never matches MongoDB Compass or Apple Compressor
        guard let cfg = parsedCfg, !cfg.patterns.isEmpty else {
          return "config/agents.json failed to parse or is empty"
        }
        for pat in cfg.patterns {
          if SystemService.matchesAgentPattern(bundleId: "com.mongodb.compass", appName: "MongoDB Compass", patterns: pat.bundleMatch) {
            return "config/agents.json pattern '\(pat.id)' falsely matched MongoDB Compass!"
          }
          if SystemService.matchesAgentPattern(bundleId: "com.apple.Compressor", appName: "Compressor", patterns: pat.bundleMatch) {
            return "config/agents.json pattern '\(pat.id)' falsely matched Apple Compressor!"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-056 (Utilities/PWA Discovery, Universal Electron/CEF Detection & Compact CGWindow Parser)

  private static func propBug056_UniversalAppBundleAndElectronDetection() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("macstage-pbt-56-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    PBT.forAll(
      "PROP-BUG-056",
      "SystemService discovers Utilities/PWA 1-level subdirs, merges multi-PID apps, parses compact 160x110 CGWindows & AXWindowGateway detects Electron/CEF generically",
      iterations: 30,
      generate: { rng in rng.nextInt(in: 1...4) },
      property: { idx in
        let runRoot = root.appendingPathComponent("r\(idx)-\(UUID().uuidString)", isDirectory: true)
        let utilDir = runRoot.appendingPathComponent("Utilities", isDirectory: true)
        let pwaDir = runRoot.appendingPathComponent("Chrome Apps.localized", isDirectory: true)
        let termApp = utilDir.appendingPathComponent("Terminal.app", isDirectory: true)
        let pwaApp = pwaDir.appendingPathComponent("Linear.app", isDirectory: true)
        let nestedHelper = termApp.appendingPathComponent("Contents/Helpers/Inner.app", isDirectory: true)
        let electronApp = runRoot.appendingPathComponent("StrangeElectron.app", isDirectory: true)
        let electronFw = electronApp.appendingPathComponent("Contents/Frameworks/Electron Framework.framework", isDirectory: true)
        let cefApp = runRoot.appendingPathComponent("StrangeCEF.app", isDirectory: true)
        let cefFw = cefApp.appendingPathComponent("Contents/Frameworks/Chromium Embedded Framework.framework", isDirectory: true)
        let nativeApp = runRoot.appendingPathComponent("PureNative.app", isDirectory: true)
        for d in [termApp, pwaApp, nestedHelper, electronFw, cefFw, nativeApp] {
          try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: runRoot) }

        let found = SystemService.discoverAppBundles(in: [runRoot.path])
        let names = Set(found.map(\.name))
        if !names.contains("Terminal") || !names.contains("Linear") {
          return "discoverAppBundles missed Utilities/PWA subdir apps: \(names)"
        }
        if names.contains("Inner") {
          return "discoverAppBundles descended inside .app bundle and emitted helper Inner.app!"
        }
        AXWindowGateway.clearWindowCache()
        if !AXWindowGateway.isElectronOrCEFBundle(at: electronApp.path) {
          return "failed to detect generic Electron Framework bundle"
        }
        if !AXWindowGateway.isElectronOrCEFBundle(at: cefApp.path) {
          return "failed to detect generic CEF bundle"
        }
        if AXWindowGateway.isElectronOrCEFBundle(at: nativeApp.path) {
          return "falsely classified native AppKit bundle as Electron/CEF"
        }
        // Compact CGWindow parsing (BUG-074)
        let stickies: [String: Any] = [
          kCGWindowNumber as String: UInt32(77),
          kCGWindowName as String: "Sticky Note",
          kCGWindowAlpha as String: 1.0,
          kCGWindowBounds as String: ["X": 100.0, "Y": 100.0, "Width": 300.0, "Height": 140.0],
        ]
        if SystemService.parseCGWindowInfo(stickies, pid: 123) == nil {
          return "parseCGWindowInfo rejected compact 300x140 Stickies window!"
        }
        let invisibleGhost: [String: Any] = [
          kCGWindowNumber as String: UInt32(78),
          kCGWindowAlpha as String: 0.0,
          kCGWindowBounds as String: ["X": 0.0, "Y": 0.0, "Width": 500.0, "Height": 500.0],
        ]
        if SystemService.parseCGWindowInfo(invisibleGhost, pid: 123) != nil {
          return "parseCGWindowInfo admitted alpha=0 invisible ghost window!"
        }
        // Multi-PID instance merging in SystemService
        let r1 = RunningApp(pid: 10, name: "Terminal", bundleId: "com.apple.Terminal", appPath: "/a", isActive: false, windowCount: 1, primaryWindowId: 1, windowTitle: "W1", bounds: WindowBounds(x: 0, y: 0, width: 600, height: 400), windows: [AppWindowInfo(windowId: 1, title: "W1", bounds: WindowBounds(x: 0, y: 0, width: 600, height: 400), pid: 10)])
        let r2 = RunningApp(pid: 20, name: "Terminal", bundleId: "com.apple.Terminal", appPath: "/a", isActive: true, windowCount: 1, primaryWindowId: 2, windowTitle: "W2", bounds: WindowBounds(x: 0, y: 0, width: 600, height: 400), windows: [AppWindowInfo(windowId: 2, title: "W2", bounds: WindowBounds(x: 0, y: 0, width: 600, height: 400), pid: 20)])
        let merged = SystemService.mergeRunningAppInstances([r1, r2])
        if merged.count != 1 || merged[0].windows?.count != 2 {
          return "mergeRunningAppInstances dropped multi-PID windows: \(merged)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-057 (DirectInputInjector PID / unknown.<pid> / windowId Target Resolution)

  private static func propBug057_DirectInputInjectorPidFallback() {
    struct TargetCase {
      let bundleId: String
      let pid: Int?
      let windowId: Int?
      let alivePids: Set<pid_t>
      let bundleToPid: [String: pid_t]
      let windowToPid: [Int: pid_t]
    }
    let seeds: [TargetCase] = [
      TargetCase(bundleId: "", pid: 404, windowId: nil, alivePids: [404], bundleToPid: [:], windowToPid: [:]),
      TargetCase(bundleId: "unknown.505", pid: nil, windowId: nil, alivePids: [505], bundleToPid: [:], windowToPid: [:]),
      TargetCase(bundleId: "", pid: nil, windowId: 99, alivePids: [606], bundleToPid: [:], windowToPid: [99: 606]),
      TargetCase(bundleId: "com.stranger.app", pid: 707, windowId: nil, alivePids: [808], bundleToPid: ["com.stranger.app": 808], windowToPid: [:]),
      TargetCase(bundleId: "", pid: 999, windowId: nil, alivePids: [], bundleToPid: [:], windowToPid: [:]),
    ]

    PBT.forAll(
      "PROP-BUG-057",
      "DirectInputInjector.resolveTargetPid resolves empty-bundleId & multi-instance targets via explicit pid, unknown.<pid> & windowId",
      iterations: 250,
      adversarialSeeds: seeds,
      generate: { rng in
        let alive = Set((0..<rng.nextInt(in: 0...4)).map { _ in pid_t(rng.nextInt(in: 100...999)) })
        let pickAlive: pid_t? = alive.isEmpty ? nil : rng.choose(Array(alive))
        let bid = rng.choose(["", "unknown.\(pickAlive ?? 555)", "com.stranger.app"])
        let explicitPid: Int? = rng.nextBool() ? Int(pickAlive ?? 777) : nil
        let wid: Int? = rng.nextBool() ? 42 : nil
        var bMap: [String: pid_t] = [:], wMap: [Int: pid_t] = [:]
        if let p = pickAlive { bMap["com.stranger.app"] = p; wMap[42] = p }
        return TargetCase(bundleId: bid, pid: explicitPid, windowId: wid, alivePids: alive, bundleToPid: bMap, windowToPid: wMap)
      },
      property: { c in
        let res = DirectInputInjector.resolveTargetPid(
          bundleId: c.bundleId, pid: c.pid, windowId: c.windowId,
          runningByPid: { c.alivePids.contains($0) },
          pidForBundle: { c.bundleToPid[$0] },
          pidForWindow: { c.windowToPid[$0] }
        )
        if let r = res, !c.alivePids.contains(r) {
          return "resolveTargetPid returned dead PID \(r) not in \(c.alivePids)"
        }
        // Empty bundleId with alive explicit PID MUST succeed!
        if c.bundleId.isEmpty, let p = c.pid, p > 0, c.alivePids.contains(pid_t(p)), res != pid_t(p) {
          return "failed to resolve empty-bundleId target with alive explicit pid=\(p): got \(String(describing: res))"
        }
        // Synthetic unknown.<pid> with alive PID MUST succeed!
        if c.pid == nil, c.bundleId.hasPrefix("unknown."), let parsed = pid_t(c.bundleId.dropFirst(8)),
           c.alivePids.contains(parsed), res != parsed {
          return "failed to resolve unknown.\(parsed): got \(String(describing: res))"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-058 (Exact WeChat OCR Predicate & Universal Non-Personal Defaults, INV-042b)

  private static func propBug058_WeChatExactPredicateAndUniversalDefaults() {
    let seeds: [(String, String, Bool)] = [
      (BundleID.wechat, "微信", true),
      (BundleID.wechat.uppercased(), "WeChat", true),
      ("com.tencent.WeWorkMac", "企业微信", false),
      ("com.tencent.webplusdevtools", "微信开发者工具", false),
      ("com.stranger.helper", "微信助手", false),
      ("", "微信", true),
      ("", "WeChat", true),
      ("", "企业微信", false),
    ]
    PBT.forAll(
      "PROP-BUG-058",
      "WindowDigestService.isWeChatEntity separates WeCom/DevTools & MissionStore defaults contain zero Magpie/FlClash/personal drama prompts (INV-042b)",
      iterations: 200,
      adversarialSeeds: seeds,
      generate: { rng in
        let bid = rng.choose([BundleID.wechat, "com.tencent.WeWorkMac", "com.tencent.webplusdevtools", "com.stranger.wechathelper", ""])
        let name = rng.choose(["微信", "WeChat", "企业微信", "微信开发者工具", "微信读书", "Slack"])
        let exp = (bid.caseInsensitiveCompare(BundleID.wechat) == .orderedSame) || (bid.isEmpty && (name == "微信" || name.lowercased() == "wechat"))
        return (bid, name, exp)
      },
      property: { (bid, name, expected) in
        let got = WindowDigestService.isWeChatEntity(bundleId: bid, name: name)
        if got != expected {
          return "isWeChatEntity(\(bid.debugDescription), \(name.debugDescription)) == \(got), expected \(expected)"
        }
        // Clean machine (no Magpie/FlClash installed) -> universalDefaultShortcuts has ZERO Magpie/FlClash dead cards!
        let cleanShortcuts = MissionStore.universalDefaultShortcuts { _, _ in nil }
        if cleanShortcuts.contains(where: { $0.type == .magpie || $0.type == .flclash }) {
          return "universalDefaultShortcuts leaked Magpie/FlClash when uninstalled!"
        }
        if !cleanShortcuts.contains(where: { $0.type == .systemPulse }) || !cleanShortcuts.contains(where: { $0.type == .downloads }) {
          return "universalDefaultShortcuts missing universal System Pulse / Downloads"
        }
        // Installed optional apps are included cleanly when present
        let withOptional = MissionStore.universalDefaultShortcuts { bid, _ in bid == BundleID.flclash ? "/Applications/FlClash.app" : nil }
        if !withOptional.contains(where: { $0.type == .flclash }) || withOptional.contains(where: { $0.type == .magpie }) {
          return "universalDefaultShortcuts did not match installed lookup predicate"
        }
        // Universal initial workbenches have zero personal novel/drama/Veo/GPT-Image-2 hardcoding
        let wbs = MissionStore.universalInitialWorkbenches()
        let dump = wbs.map { $0.name + " " + $0.items.map { $0.title + " " + $0.payloadText }.joined(separator: " ") }.joined(separator: " ")
        for personal in ["Veo 3.1", "GPT-Image-2", "分镜工作台", "长文工作台"] {
          if dump.contains(personal) {
            return "personal prompt '\(personal)' leaked in universalInitialWorkbenches!"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-062 (Zero Personal Magpie Leakage & Standalone Quotas Support)

  private static func propBug062_ZeroPersonalMagpieLeakage() {
    PBT.forAll(
      "PROP-BUG-062",
      "Quota views & widgets drop '不含 Magpie' hardcoding, gate Magpie UI by installation & support standalone quotas.d chips",
      iterations: 1,
      generate: { _ in 0 },
      property: { _ in
        let stageViews = readRepoFile("macos-app/Sources/StageViews.swift")
        let quotaCard = readRepoFile("macos-app/Sources/AppQuotaCard.swift")
        let widgets = readRepoFile("macos-app/Sources/MissionStore+Widgets.swift")
        if stageViews.contains("不含 Magpie") {
          return "StageViews.swift still contains hardcoded '不含 Magpie' copy"
        }
        if widgets.contains("workbuddy.json") {
          return "MissionStore+Widgets.swift still writes personal workbuddy.json example"
        }
        if !widgets.contains("quota-standalone:") {
          return "MissionStore+Widgets.swift missing standalone quotas.d chip support"
        }
        if !quotaCard.contains("isInstalled") && !quotaCard.contains("showMagpie") && !quotaCard.contains("hasMagpie") {
          return "AppQuotaCard.swift appears to render Magpie controls unconditionally"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-065 (StageViewMath.marqueeRepeatCount Ultrawide Coverage, INV-040b)

  private static func propBug065_StageViewMathUltrawideRepeatCount() {
    let seeds: [(Double, Double)] = [
      (960, 184),    // Exact Z3 INV-040b witness!
      (2400, 180),   // 5K/ultrawide witness!
      (5120, 200),
      (10_000, 200),
      (640, 120),
      (.nan, 100), (1440, 0), (.infinity, 100), (-50, 100),
    ]
    PBT.forAll(
      "PROP-BUG-065",
      "StageViewMath.marqueeRepeatCount guarantees full coverage (reps * cycle >= viewW + cycle) up to 64 copies across [640, 10000] (INV-040b)",
      iterations: 350,
      adversarialSeeds: seeds,
      generate: { rng in
        let adv = rng.nextInt(in: 0...6) == 0
        return (
          adv ? rng.nextAdversarialDouble(in: -50...12_000) : rng.nextDouble(in: 640...10_000),
          adv ? rng.nextAdversarialDouble(in: -10...2000) : rng.nextDouble(in: 180...1500)
        )
      },
      property: { (vw, cyc) in
        let reps = StageViewMath.marqueeRepeatCount(viewW: vw, cycle: cyc)
        if reps < 1 || reps > 64 {
          return "marqueeRepeatCount(\(vw), \(cyc)) = \(reps) out of [1, 64]"
        }
        if vw.isFinite, vw >= 640, vw <= 10_000, cyc.isFinite, cyc > 0, (vw / cyc) <= 62.0 {
          if Double(reps) * cyc + 1e-6 < vw + cyc {
            return "blank gap! reps=\(reps) * cycle=\(cyc) < viewW=\(vw) + cycle"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-067 & PROP-BUG-068 (AppBundleLocator Cache & Zero Personal Background Probing)

  private static func propBug067_068_BundleLocatorCacheAndZeroProbing() {
    PBT.forAll(
      "PROP-BUG-067-068",
      "AppBundleLocator caches lookups & TelemetryService skips FlClash/Magpie probes when uninstalled/unconfigured",
      iterations: 100,
      generate: { rng in
        (rng.nextBool(), rng.nextBool(), rng.choose([0, 7890, 7891, 9090, 70000]), rng.nextBool())
      },
      property: { (installed, running, port, hasFiles) in
        // 1. TelemetryService zero-probing gate (BUG-068)
        let probeFC = TelemetryService.shouldProbeFlClash(isInstalled: installed, isRunning: running, configuredPort: port, hasConfigFiles: hasFiles)
        if !installed && !running && !hasFiles && port == 7890 && probeFC {
          return "shouldProbeFlClash returned true for clean user without FlClash!"
        }
        if (installed || running || hasFiles) && !probeFC {
          return "shouldProbeFlClash missed active/installed/configured FlClash"
        }
        let probeMP = TelemetryService.shouldProbeMagpie(isInstalled: installed, isRunning: running, configDirExists: hasFiles)
        if probeMP != (installed || running || hasFiles) {
          return "shouldProbeMagpie mismatch: got \(probeMP)"
        }
        // 2. AppBundleLocator cached lookup determinism (BUG-067)
        let f1 = AppBundleLocator.isInstalled(bundleId: "com.apple.finder")
        let f2 = AppBundleLocator.isInstalled(bundleId: "com.apple.finder")
        let bogus = AppBundleLocator.isInstalled(bundleId: "local.nonexistent.pbt.app.xyz")
        if !f1 || !f2 || bogus {
          return "AppBundleLocator.isInstalled wrong: finder=(\(f1),\(f2)), bogus=\(bogus)"
        }
        // 3. Dedicated blocking-IO queue present in TelemetryService & zero sync tiff/ax stalls
        let telemSrc = readRepoFile("macos-app/Sources/TelemetryService.swift")
        if !telemSrc.contains("macstage.telemetry.io") {
          return "TelemetryService missing dedicated blocking-IO DispatchQueue"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-069 (TelemetryStoreState & LiveFeedState Isolated Off MissionStore.objectWillChange)

  @MainActor
  private static func propBug069_HighFrequencyStoreIsolation() {
    PBT.forAll(
      "PROP-BUG-069",
      "High-frequency telemetry/downloads/marquee updates fire sub-store publishers with ZERO MissionStore.objectWillChange storms",
      iterations: 1,
      generate: { _ in 0 },
      property: { _ in
        let store = MissionStore()
        var storeFires = 0, telemFires = 0, feedFires = 0
        let c1 = store.objectWillChange.sink { storeFires += 1 }
        let c2 = store.telemetryState.objectWillChange.sink { telemFires += 1 }
        let c3 = store.liveFeed.objectWillChange.sink { feedFires += 1 }
        defer { c1.cancel(); c2.cancel(); c3.cancel() }

        store.gateway = GatewayStatus(port: 7890, online: true, latencyMs: 12, engineLabel: "Test")
        store.downloads = [DownloadFile(id: "d1", name: "a.txt", path: "/tmp/a.txt", sizeBytes: 10, modifiedMs: 1, ext: ".txt", isImage: false, previewUrl: nil)]
        store.latestTickerText = "Blender Rendering 72%"
        store.agentTickerItems = [AgentFeedItem(id: "b-1", entityId: "blender", name: "Blender", kind: .progress, text: "72%", at: 100)]

        if storeFires != 0 {
          return "MissionStore.objectWillChange fired \(storeFires) times during high-frequency telemetry/feed updates!"
        }
        if telemFires < 2 || feedFires < 2 {
          return "isolated sub-stores did not publish updates: telemFires=\(telemFires), feedFires=\(feedFires)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-070 (Narrow-Screen Top Ribbon Partition & #76 4-State Row 2 Collapse, INV-043 / INV-044)

  private struct TopBarCase: CustomStringConvertible {
    let w1: Double
    let w2: Double
    let hasQuota: Bool
    let isOneCol: Bool
    let showQuota: Bool
    let showMarquee: Bool
    var description: String { "w1=\(w1) w2=\(w2) q=\(hasQuota) 1c=\(isOneCol) sq=\(showQuota) sm=\(showMarquee)" }
  }

  private static func propBug070_NarrowTopRibbonAndFourStateRow2() {
    let seeds: [TopBarCase] = [
      TopBarCase(w1: 636, w2: 676, hasQuota: true, isOneCol: true, showQuota: true, showMarquee: true),   // Z3 INV-043 witness!
      TopBarCase(w1: 700, w2: 840, hasQuota: true, isOneCol: false, showQuota: true, showMarquee: false),
      TopBarCase(w1: 660, w2: 1440, hasQuota: false, isOneCol: true, showQuota: false, showMarquee: true),
      TopBarCase(w1: 0, w2: 5120, hasQuota: true, isOneCol: true, showQuota: false, showMarquee: false),
      TopBarCase(w1: .nan, w2: .infinity, hasQuota: true, isOneCol: false, showQuota: true, showMarquee: true),
      TopBarCase(w1: -100, w2: 300, hasQuota: true, isOneCol: true, showQuota: true, showMarquee: true),
    ]

    PBT.forAll(
      "PROP-BUG-070",
      "StageViewMath.topRibbonWidths & 4-state row2Widths never overflow [0, 5120], stay monotonic & collapse Row 2 cleanly when both off (INV-043 / INV-044)",
      iterations: 350,
      adversarialSeeds: seeds,
      generate: { rng in
        let a = rng.nextInt(in: 0...6) == 0 ? rng.nextAdversarialDouble(in: -100...5120) : rng.nextDouble(in: 0...5120)
        let b = rng.nextInt(in: 0...6) == 0 ? rng.nextAdversarialDouble(in: -100...5120) : rng.nextDouble(in: 0...5120)
        let lo = (a.isFinite && b.isFinite) ? min(a, b) : a
        let hi = (a.isFinite && b.isFinite) ? max(a, b) : b
        return TopBarCase(w1: lo, w2: hi, hasQuota: rng.nextBool(), isOneCol: rng.nextBool(), showQuota: rng.nextBool(), showMarquee: rng.nextBool())
      },
      property: { c in
        // 1. Narrow-screen topRibbonWidths non-overflow & monotonicity (INV-043)
        let r1 = StageViewMath.topRibbonWidths(totalWidth: c.w1, hasQuotaChips: c.hasQuota, isOneCol: c.isOneCol)
        let r2 = StageViewMath.topRibbonWidths(totalWidth: c.w2, hasQuotaChips: c.hasQuota, isOneCol: c.isOneCol)
        for (w, r) in [(c.w1, r1), (c.w2, r2)] {
          let fields = [r.controlsWidth, r.quotaWidth, r.tickerWidth, r.composerWidth, r.horizontalGap, r.usedWidth]
          if fields.contains(where: { !$0.isFinite || $0 < 0 }) {
            return "topRibbonWidths emitted non-finite/negative width for w=\(w): \(r)"
          }
          let safeW = (w.isFinite && w > 0) ? w : 0
          if r.usedWidth > safeW + 1e-6 {
            return "topRibbonWidths overflowed! usedWidth=\(r.usedWidth) > totalWidth=\(safeW)"
          }
          if safeW >= 636 && r.tickerWidth < 120 {
            return "tickerWidth \(r.tickerWidth) crushed < 120pt on narrow screen w=\(safeW)"
          }
        }
        if c.w1.isFinite && c.w2.isFinite && c.w1 >= 0 && c.w2 >= c.w1 {
          if r2.controlsWidth < r1.controlsWidth || r2.quotaWidth < r1.quotaWidth || r2.tickerWidth < r1.tickerWidth || r2.composerWidth < r1.composerWidth {
            return "topRibbonWidths not monotonic: w1=\(c.w1)->\(r1) vs w2=\(c.w2)->\(r2)"
          }
        }

        // 2. #116 Unified single 44pt top bar: Row 2 merged into Row 1 center (row2Height == 0, effectiveTopBarHeight == 44)
        let row = StageViewMath.row2Widths(totalWidth: c.w1, showQuota: c.showQuota, showMarquee: c.showMarquee)
        let expH = StageViewMath.row2Height(showQuota: c.showQuota, showMarquee: c.showMarquee)
        if expH != 0.0 || row.height != 0.0 {
          return "Row 2 was merged into single 44pt bar (#116), expected row2Height == 0, got expH=\(expH), row=\(row)"
        }
        let safeW1 = (c.w1.isFinite && c.w1 > 0) ? c.w1 : 0
        if row.quotaWidth < 0 || row.marqueeWidth < 0 || row.usedWidth > safeW1 + 1e-6 {
          return "row2Widths overflowed or negative: \(row) for w=\(safeW1)"
        }
        switch (c.showQuota, c.showMarquee) {
        case (false, false):
          if row.quotaWidth != 0 || row.marqueeWidth != 0 {
            return "both-off center partition did not zero out: \(row)"
          }
        case (true, false):
          if row.marqueeWidth != 0 || (safeW1 >= 40 && row.quotaWidth <= 0) {
            return "quota-only center partition invalid: \(row)"
          }
        case (false, true):
          if row.quotaWidth != 0 || (safeW1 >= 40 && row.marqueeWidth <= 0) {
            return "marquee-only center partition invalid: \(row)"
          }
        case (true, true):
          if safeW1 >= 80 && (row.quotaWidth <= 0 || row.marqueeWidth <= 0) {
            return "both-on center partition invalid: \(row)"
          }
        }
        // Verify effectiveTopBarHeight is uniformly 44pt across all 4 states + zero-gap / no-clock / no-PebbleDock contracts
        if Double(StageLayout.effectiveTopBarHeight(showQuota: c.showQuota, showMarquee: c.showMarquee)) != 44.0 {
          return "StageLayout.effectiveTopBarHeight diverged from unified 44pt"
        }
        if StageLayout.outerPad != 0 || StageLayout.margin != 0 || StageLayout.gap != 0 || StageLayout.ribbonScrollBarGap != 0 {
          return "StageLayout zero-edge-gap constants regressed"
        }
        let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")
        let dockSrc = readRepoFile("macos-app/Sources/DockAndDrawers.swift")
        if headerSrc.contains("clockText") || headerSrc.contains("PebbleDockView") || dockSrc.contains("struct PebbleDockView") || dockSrc.contains("struct DockCustomizeSheet") {
          return "#76 regression: clock or custom PebbleDock/DockCustomizeSheet UI survived in header/dock"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-071 (Urgent Restore Policy & Dedicated Restore Queue)

  @MainActor
  private static func propBug071_UrgentRestorePolicyAndDedicatedQueue() {
    let seeds: [Double] = [0, -1, 0.2, 0.5, 0.8, 5.0, .nan, .infinity, -.infinity]
    PBT.forAll(
      "PROP-BUG-071",
      "WindowTilingEngine uses dedicated restoreQueue & short non-retrying urgent restore policy on quit",
      iterations: 200,
      adversarialSeeds: seeds,
      generate: { rng in rng.nextAdversarialDouble(in: -5...10) },
      property: { wait in
        let pol = WindowTilingEngine.restorePolicy(waitTimeoutSeconds: wait)
        if !pol.timeoutSeconds.isFinite || pol.timeoutSeconds <= 0 || pol.timeoutSeconds > 1.0 {
          return "invalid restore timeoutSeconds: \(pol.timeoutSeconds)"
        }
        if !pol.boundedWait.isFinite || pol.boundedWait < 0 || pol.boundedWait > 0.8 {
          return "boundedWait \(pol.boundedWait) exceeded 0.8s safety cap"
        }
        if wait.isFinite && wait > 0 {
          if pol.retryDelayMicros != 0 || pol.timeoutSeconds > 0.4 {
            return "urgent quit restore should have 0 retry delay & <=0.4s timeout, got \(pol)"
          }
        }
        let engine = WindowTilingEngine()
        if !engine.usesDedicatedRestoreQueue {
          return "WindowTilingEngine not using dedicated restoreQueue"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-072 (Portable scripts/build.sh & Universal scripts/verify_stage.py)

  private static func propBug072_PortableBuildAndVerifyScripts() {
    PBT.forAll(
      "PROP-BUG-072",
      "scripts/build.sh auto-detects arch + SDK fallback & scripts/verify_stage.py supports --stranger-apps",
      iterations: 1,
      generate: { _ in 0 },
      property: { _ in
        let buildSh = readRepoFile("scripts/build.sh")
        let verifyPy = readRepoFile("scripts/verify_stage.py")
        if !buildSh.contains("uname -m") {
          return "scripts/build.sh does not auto-detect host architecture via uname -m"
        }
        if buildSh.contains("-target arm64-apple-macosx14.0") {
          return "scripts/build.sh still hardcodes arm64-apple-macosx14.0"
        }
        if !buildSh.contains("MacOSX27.") {
          return "scripts/build.sh missing MacOSX27 beta SDK avoidance fallback"
        }
        if !verifyPy.contains("--stranger-apps") {
          return "scripts/verify_stage.py missing --stranger-apps universal live-test mode"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-073 (Bilingual EN/CJK AX Chrome Noise & Chat Timestamps)

  private static func propBug073_BilingualAXNoiseAndTimestamps() {
    let sharedChrome = ["Close", "Minimize", "Zoom", "Full Screen", "Toolbar", "Title Bar", "Scroll Bar", "Window", "关闭", "最小化", "缩放", "全屏幕", "工具栏", "标题栏"]
    let axOnlyChrome = ["Close Button", "Minimize Button", "Zoom Button", "Enter Full Screen", "Exit Full Screen", "WindowSharingSessionButton", "滚动条"]
    let ocrBoilerplate = ["Press Enter", "Type a message", "Send a message", "New Session", "按 Enter", "新建会话", "任务进度"]
    let chatBoilerplate = ["Send", "Hold to talk", "Voice message", "Reply", "发送", "按住说话", "引用"]
    let realLines = ["Fix memory leak in WindowStreamPool", "Q3 Product Roadmap", "设计评审纪要", "Build Succeeded (0 warnings)"]
    let timestamps = ["Yesterday", "Today 10:30 AM", "Monday", "3:45 PM", "Jan 12", "昨天 14:20", "星期三", "下午 3:05", "09:42"]

    PBT.forAll(
      "PROP-BUG-073",
      "AppCardService & WindowDigestService filter EN/CJK AX chrome/boilerplate noise & recognize bilingual centered chat timestamps",
      iterations: 150,
      generate: { rng in
        (
          rng.choose(sharedChrome + axOnlyChrome + realLines),
          rng.choose(timestamps + realLines),
          rng.nextAdversarialCGFloat(in: -0.2...1.2),
          rng.nextAdversarialCGFloat(in: -0.2...1.2)
        )
      },
      property: { (_, sampleTs, x1, x2) in
        for n in sharedChrome {
          if !AppCardService.isAXChromeNoise(n) {
            return "AppCardService.isAXChromeNoise missed chrome item '\(n)'"
          }
          if !WindowDigestService.isBoilerplateNoise(n, isChat: false, isAgent: false) {
            return "WindowDigestService.isBoilerplateNoise missed chrome item '\(n)'"
          }
        }
        for n in axOnlyChrome {
          if !AppCardService.isAXChromeNoise(n) {
            return "AppCardService.isAXChromeNoise missed AX button item '\(n)'"
          }
        }
        for n in ocrBoilerplate {
          if !WindowDigestService.isBoilerplateNoise(n, isChat: false, isAgent: true) {
            return "WindowDigestService.isBoilerplateNoise missed OCR boilerplate '\(n)'"
          }
        }
        for n in chatBoilerplate {
          if !WindowDigestService.isBoilerplateNoise(n, isChat: true, isAgent: false) {
            return "WindowDigestService.isBoilerplateNoise missed chat boilerplate '\(n)'"
          }
        }
        for r in realLines {
          if AppCardService.isAXChromeNoise(r) {
            return "AppCardService.isAXChromeNoise falsely filtered real content '\(r)'"
          }
          if WindowDigestService.isBoilerplateNoise(r, isChat: true, isAgent: true) {
            return "WindowDigestService.isBoilerplateNoise falsely filtered real content '\(r)'"
          }
        }
        for ts in timestamps {
          if !WindowDigestService.isChatTimestamp(ts, minX: 0.35, maxX: 0.65) {
            return "WindowDigestService.isChatTimestamp missed centered bilingual timestamp '\(ts)'"
          }
          // Left/right message bubbles must NOT be classified as centered timestamps
          if WindowDigestService.isChatTimestamp(ts, minX: 0.05, maxX: 0.40) || WindowDigestService.isChatTimestamp(ts, minX: 0.60, maxX: 0.95) {
            return "isChatTimestamp misclassified non-centered bubble for '\(ts)'"
          }
        }
        // NaN/out-of-range coords must never crash and must return false
        _ = WindowDigestService.isChatTimestamp(sampleTs, minX: x1, maxX: x2)
        if WindowDigestService.isChatTimestamp("10:30", minX: .nan, maxX: 0.6) {
          return "isChatTimestamp returned true for NaN minX"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-075 (.topBar Exact 44pt Unified Height, Zero Layout-Consuming Divider +1pt Overflow)

  private struct TopBarHeightCase: CustomStringConvertible {
    let originX: CGFloat
    let originY: CGFloat
    let width: CGFloat
    let height: CGFloat
    let showQuota: Bool
    let showMarquee: Bool
    let hasRightDrawer: Bool
    var description: String {
      "vis=(\(originX),\(originY),\(width)x\(height)) sq=\(showQuota) sm=\(showMarquee) drawer=\(hasRightDrawer)"
    }
  }

  @MainActor
  private static func propBug075_TopBarExact44ptZeroDividerOverflow() {
    let seeds: [TopBarHeightCase] = [
      // All 4 toggle states on typical MacBook / 4K displays (incl. #110 85pt Divider bug & #116 single-44pt unification)
      TopBarHeightCase(originX: 0, originY: 0, width: 1440, height: 875, showQuota: true, showMarquee: true, hasRightDrawer: false),
      TopBarHeightCase(originX: 0, originY: 0, width: 1440, height: 875, showQuota: true, showMarquee: false, hasRightDrawer: false),
      TopBarHeightCase(originX: 0, originY: 0, width: 1440, height: 875, showQuota: false, showMarquee: true, hasRightDrawer: false),
      TopBarHeightCase(originX: 0, originY: 0, width: 1440, height: 875, showQuota: false, showMarquee: false, hasRightDrawer: false),
      TopBarHeightCase(originX: -1920, originY: 0, width: 649, height: 424, showQuota: true, showMarquee: true, hasRightDrawer: true),
      TopBarHeightCase(originX: 1920, originY: -400, width: 5120, height: 2880, showQuota: false, showMarquee: true, hasRightDrawer: true),
    ]

    // Measure actual SwiftUI single-row 44pt host view via NSHostingView (zero-height overlay hairline vs +1pt Divider).
    let singleTopBarMeasuredHeight: CGFloat = {
      let view = Color.clear
        .frame(height: StageLayout.topBarHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.gray.opacity(0.75)).frame(height: 1) }
      let hv = NSHostingView(rootView: view)
      hv.frame = NSRect(x: 0, y: 0, width: 1440, height: StageLayout.topBarHeight)
      hv.layoutSubtreeIfNeeded()
      return hv.fittingSize.height
    }()

    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let topBarSlice: String = {
      guard let start = perimSrc.range(of: "case .topBar:"),
            let end = perimSrc.range(of: "case .toast:", range: start.upperBound..<perimSrc.endIndex) else {
        return ""
      }
      return String(perimSrc[start.lowerBound..<end.lowerBound])
    }()

    PBT.forAll(
      "PROP-BUG-075",
      "PerimeterStageController .topBar renders exact 44pt unified bar with zero Divider +1pt overflow, zero Row 2 & zero stageSlot overlap across all 4 toggle states",
      iterations: 250,
      adversarialSeeds: seeds,
      generate: { rng in
        TopBarHeightCase(
          originX: rng.nextCGFloat(in: -2560...2560).rounded(),
          originY: rng.nextCGFloat(in: -1440...1440).rounded(),
          width: rng.nextCGFloat(in: 640...5120).rounded(),
          height: rng.nextCGFloat(in: 420...2880).rounded(),
          showQuota: rng.nextBool(),
          showMarquee: rng.nextBool(),
          hasRightDrawer: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [TopBarHeightCase] = []
        if c.width > 1440 { out.append(TopBarHeightCase(originX: c.originX, originY: c.originY, width: 1440, height: c.height, showQuota: c.showQuota, showMarquee: c.showMarquee, hasRightDrawer: c.hasRightDrawer)) }
        if c.height > 900 { out.append(TopBarHeightCase(originX: c.originX, originY: c.originY, width: c.width, height: 900, showQuota: c.showQuota, showMarquee: c.showMarquee, hasRightDrawer: c.hasRightDrawer)) }
        if c.originX != 0 || c.originY != 0 { out.append(TopBarHeightCase(originX: 0, originY: 0, width: c.width, height: c.height, showQuota: c.showQuota, showMarquee: c.showMarquee, hasRightDrawer: c.hasRightDrawer)) }
        return out
      },
      property: { c in
        let expectedH: CGFloat = 44

        // 1. Constant & 4-state arithmetic invariants (unified single 44pt ALWAYS, never 85 or 84!)
        if StageLayout.topBarHeight != 44 || StageLayout.singleRowTopBarHeight != 44 || StageLayout.twoRowTopBarHeight != 44 {
          return "StageLayout topBar constants drifted: top=\(StageLayout.topBarHeight), single=\(StageLayout.singleRowTopBarHeight), two=\(StageLayout.twoRowTopBarHeight)"
        }
        let effH = StageLayout.effectiveTopBarHeight(showQuota: c.showQuota, showMarquee: c.showMarquee)
        if effH != expectedH {
          return "effectiveTopBarHeight=\(effH) != expected \(expectedH) for (sq=\(c.showQuota), sm=\(c.showMarquee))"
        }
        let mathSum = StageLayout.singleRowTopBarHeight + CGFloat(StageViewMath.row2Height(showQuota: c.showQuota, showMarquee: c.showMarquee))
        if mathSum != expectedH {
          return "StageLayout.singleRowTopBarHeight + StageViewMath.row2Height = \(mathSum) != \(expectedH)"
        }

        // 2. StageLayout.compute exact 44pt topBar height, 0pt overlap against stageSlot & exact 2D area conservation
        let vis = CGRect(x: c.originX, y: c.originY, width: c.width, height: c.height)
        let layout = StageLayout.compute(visible: vis, hasRightDrawer: c.hasRightDrawer, topBarHeight: effH)
        if abs(layout.topBar.height - expectedH) > 1e-6 {
          return "layout.topBar.height=\(layout.topBar.height) != \(expectedH) (possible +1pt Divider overflow)"
        }
        if abs(layout.topBar.maxY - vis.maxY) > 1e-6 {
          return "layout.topBar.maxY=\(layout.topBar.maxY) not flush with visible.maxY=\(vis.maxY)"
        }
        if abs(layout.topBar.minY - layout.stageSlot.maxY) > 1e-6 {
          return "topBar/stageSlot seam mismatch: topBar.minY=\(layout.topBar.minY) vs stageSlot.maxY=\(layout.stageSlot.maxY)"
        }
        let inter = layout.topBar.intersection(layout.stageSlot)
        if !inter.isNull && inter.height > 1e-6 && inter.width > 1e-6 {
          return "topBar overlapped stageSlot by \(inter)"
        }
        let expectedSlotH = vis.height - 44.0 - StageLayout.ribbonScrollBarHeight
        if abs(layout.stageSlot.height - expectedSlotH) > 1e-6 {
          return "stageSlot.height=\(layout.stageSlot.height) != full unified height \(expectedSlotH)"
        }

        // 3. Real SwiftUI NSHostingView fitting height must be exact 44pt (zero hairline/Divider inflation)
        if abs(singleTopBarMeasuredHeight - expectedH) > 1e-6 {
          return "NSHostingView single 44pt bar + overlay fitting height=\(singleTopBarMeasuredHeight) != \(expectedH)"
        }

        // 4. Structural guard on PerimeterStageController.swift case .topBar: zero Divider(), zero Row 2 RibbonSelectorStripView
        if topBarSlice.isEmpty {
          return "failed to locate `case .topBar:` in PerimeterStageController.swift"
        }
        if topBarSlice.contains("Divider(") {
          return "BUG-075 regression: layout-consuming Divider() re-introduced inside PerimeterPanelHostView .topBar!"
        }
        if topBarSlice.contains("RibbonSelectorStripView") {
          return "BUG-079 regression: Row 2 RibbonSelectorStripView still mounted inside .topBar!"
        }
        if !topBarSlice.contains("AmbientHeaderView()") || !topBarSlice.contains(".overlay(alignment: .bottom)") {
          return "BUG-075/079 regression: .topBar must render single AmbientHeaderView() with zero-height .overlay(alignment: .bottom) hairline"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-076 (macOS 27 NSRunningApplication.processIdentifier == -1 Orphan Window Recovery)

  private struct SimWinSpec: CustomStringConvertible {
    let wid: UInt32
    let width: Double
    let height: Double
    let alpha: Double
    let title: String
    var isManageable: Bool {
      alpha > 0.01 && width >= Double(StageLayout.minManageableWindowWidth) && height >= Double(StageLayout.minManageableWindowHeight)
    }
    var description: String { "w\(wid)(\(Int(width))x\(Int(height)),a=\(alpha))" }
  }

  private struct SimOrphanApp: CustomStringConvertible {
    let realPid: Int32
    let bundleId: String
    let name: String
    let reportedGhostPid: Bool
    let isRegular: Bool
    let ghostIsActive: Bool
    let recoveredIsActive: Bool
    let ghostBeforeRecovered: Bool
    let onScreen: [SimWinSpec]
    let offScreen: [SimWinSpec]
    var description: String {
      "app(pid=\(realPid),bid=\(bundleId),ghost=\(reportedGhostPid),reg=\(isRegular),on=\(onScreen.count),off=\(offScreen.count))"
    }
  }

  private static func propBug076_MacOS27GhostPidMinusOneRecovery() {
    let makeCGDict: (SimWinSpec, Int32, String) -> [String: Any] = { w, pid, ownerName in
      [
        kCGWindowNumber as String: w.wid,
        kCGWindowOwnerPID as String: pid,
        kCGWindowOwnerName as String: ownerName,
        kCGWindowName as String: w.title,
        kCGWindowAlpha as String: w.alpha,
        kCGWindowBounds as String: ["X": 120.0, "Y": 100.0, "Width": w.width, "Height": w.height],
      ]
    }

    // Exact macOS 27 live-machine witness from #110: TextEdit (PID 3066) reported as pid=-1 with 2 Layer-0 windows!
    let textEditWitness: [SimOrphanApp] = [
      SimOrphanApp(
        realPid: 3066,
        bundleId: "com.apple.TextEdit",
        name: "文本编辑",
        reportedGhostPid: true,
        isRegular: true,
        ghostIsActive: true,
        recoveredIsActive: false, // Even when only ghost claims isActive, real pid=3066 MUST win!
        ghostBeforeRecovered: true,
        onScreen: [
          SimWinSpec(wid: 15114, width: 540, height: 430, alpha: 1.0, title: "未命名.rtf"),
          SimWinSpec(wid: 15116, width: 520, height: 400, alpha: 1.0, title: "notes.txt"),
        ],
        offScreen: []
      ),
      // MacStage itself with orphan CGWindow must NEVER be recovered
      SimOrphanApp(
        realPid: 3099,
        bundleId: BundleID.macStage,
        name: "MacStage",
        reportedGhostPid: true,
        isRegular: true,
        ghostIsActive: false,
        recoveredIsActive: false,
        ghostBeforeRecovered: false,
        onScreen: [SimWinSpec(wid: 15200, width: 1200, height: 800, alpha: 1.0, title: "Stage")],
        offScreen: []
      ),
      // Non-regular helper daemon must NEVER be recovered
      SimOrphanApp(
        realPid: 3105,
        bundleId: "com.vendor.backgroundHelper",
        name: "BgHelper",
        reportedGhostPid: true,
        isRegular: false,
        ghostIsActive: false,
        recoveredIsActive: false,
        ghostBeforeRecovered: true,
        onScreen: [SimWinSpec(wid: 15201, width: 500, height: 400, alpha: 1.0, title: "Daemon")],
        offScreen: []
      ),
    ]

    let offscreenAndGhostTinySeed: [SimOrphanApp] = [
      // Only off-screen manageable windows -> must recover largest off-screen window
      SimOrphanApp(
        realPid: 4010,
        bundleId: "com.apple.Preview",
        name: "预览",
        reportedGhostPid: true,
        isRegular: true,
        ghostIsActive: true,
        recoveredIsActive: true,
        ghostBeforeRecovered: false,
        onScreen: [SimWinSpec(wid: 20001, width: 90, height: 50, alpha: 1.0, title: "Tooltip")],
        offScreen: [
          SimWinSpec(wid: 20002, width: 400, height: 300, alpha: 1.0, title: "Small.pdf"),
          SimWinSpec(wid: 20003, width: 900, height: 700, alpha: 1.0, title: "Big.pdf"),
        ]
      ),
      // Ghost with only alpha=0 invisible window -> must NOT emit ghost windows
      SimOrphanApp(
        realPid: 4020,
        bundleId: "com.stranger.empty",
        name: "EmptyStranger",
        reportedGhostPid: true,
        isRegular: true,
        ghostIsActive: false,
        recoveredIsActive: false,
        ghostBeforeRecovered: true,
        onScreen: [SimWinSpec(wid: 20004, width: 800, height: 600, alpha: 0.0, title: "Hidden")],
        offScreen: []
      ),
    ]

    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let injectorSrc = readRepoFile("macos-app/Sources/DirectInputInjector.swift")

    PBT.forAll(
      "PROP-BUG-076",
      "macOS 27 processIdentifier == -1 recovery restores live pid>0 Layer-0 windows (TextEditx2) and always prefers real pid>0 over ghost -1 in SystemService & EntityMerger",
      iterations: 250,
      adversarialSeeds: [textEditWitness, offscreenAndGhostTinySeed],
      generate: { rng in
        let count = rng.nextInt(in: 1...6)
        let bundlePool = ["com.apple.TextEdit", "com.apple.Preview", "com.apple.calculator", "org.blenderfoundation.blender", "com.stranger.notes", "", BundleID.macStage]
        let namePool = ["文本编辑", "预览", "Calculator", "Blender", "StrangerNotes", "CLIApp"]
        var apps: [SimOrphanApp] = []
        var usedBids = Set<String>()
        var nextWid: UInt32 = 10_000
        for i in 0..<count {
          let pid = Int32(3000 + i * 17 + rng.nextInt(in: 1...10))
          var bid = rng.choose(bundlePool)
          if !bid.isEmpty && !usedBids.insert(bid.lowercased()).inserted {
            bid = "com.stranger.app\(i)"
            usedBids.insert(bid)
          }
          let onCount = rng.nextInt(in: 0...3)
          let offCount = rng.nextInt(in: 0...2)
          var onWins: [SimWinSpec] = [], offWins: [SimWinSpec] = []
          for j in 0..<onCount {
            nextWid += 1
            let manageable = rng.nextInt(in: 0...4) != 0
            onWins.append(SimWinSpec(
              wid: nextWid,
              width: manageable ? rng.nextDouble(in: 160...1200).rounded() : rng.nextDouble(in: 20...140).rounded(),
              height: manageable ? rng.nextDouble(in: 110...900).rounded() : rng.nextDouble(in: 20...100).rounded(),
              alpha: rng.nextInt(in: 0...6) == 0 ? 0.0 : 1.0,
              title: "Doc-\(i)-\(j)"
            ))
          }
          for j in 0..<offCount {
            nextWid += 1
            offWins.append(SimWinSpec(
              wid: nextWid,
              width: rng.nextDouble(in: 120...1000).rounded(),
              height: rng.nextDouble(in: 80...800).rounded(),
              alpha: rng.nextInt(in: 0...5) == 0 ? 0.0 : 1.0,
              title: "Off-\(i)-\(j)"
            ))
          }
          apps.append(SimOrphanApp(
            realPid: pid,
            bundleId: bid,
            name: "\(rng.choose(namePool))-\(i)",
            reportedGhostPid: rng.nextBool(),
            isRegular: rng.nextInt(in: 0...4) != 0,
            ghostIsActive: rng.nextBool(),
            recoveredIsActive: rng.nextBool(),
            ghostBeforeRecovered: rng.nextBool(),
            onScreen: onWins,
            offScreen: offWins
          ))
        }
        return apps
      },
      shrink: { apps in PBTShrink.array(apps) },
      property: { apps in
        var onScreenMap: [Int32: [[String: Any]]] = [:]
        var offScreenMap: [Int32: [[String: Any]]] = [:]
        var seenPids = Set<Int32>()
        var rawBeforeRecovery: [RunningApp] = []
        var byPid: [Int32: SimOrphanApp] = [:]

        for app in apps {
          byPid[app.realPid] = app
          if !app.onScreen.isEmpty {
            onScreenMap[app.realPid] = app.onScreen.map { makeCGDict($0, app.realPid, app.name) }
          }
          if !app.offScreen.isEmpty {
            offScreenMap[app.realPid] = app.offScreen.map { makeCGDict($0, app.realPid, app.name) }
          }
          guard app.isRegular else { continue }
          if app.reportedGhostPid {
            // Mirrors listRunningApps(): only apps with non-empty real bundleIdentifier emit a ghost pid=-1 entry
            if !app.bundleId.isEmpty && app.bundleId != BundleID.macStage {
              rawBeforeRecovery.append(RunningApp(
                pid: -1, name: app.name, bundleId: app.bundleId, appPath: "/Applications/\(app.name).app",
                isActive: app.ghostIsActive, windowCount: 0, primaryWindowId: nil, windowTitle: "", bounds: nil, windows: []
              ))
            }
          } else {
            seenPids.insert(app.realPid)
            guard app.bundleId != BundleID.macStage else { continue }
            let effBid = app.bundleId.isEmpty ? "unknown.\(app.realPid)" : app.bundleId
            var items = (onScreenMap[app.realPid] ?? []).compactMap { SystemService.parseCGWindowInfo($0, pid: Int(app.realPid)) }
            if items.isEmpty, let best = (offScreenMap[app.realPid] ?? []).compactMap({ SystemService.parseCGWindowInfo($0, pid: Int(app.realPid), trim: true) }).max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }) {
              items.append(best)
            }
            let p = items.first
            rawBeforeRecovery.append(RunningApp(
              pid: Int(app.realPid), name: app.name, bundleId: effBid, appPath: "/Applications/\(app.name).app",
              isActive: app.recoveredIsActive, windowCount: items.count, primaryWindowId: p?.windowId, windowTitle: p?.title ?? "", bounds: p?.bounds, windows: items
            ))
          }
        }

        // 1. Run real SystemService.recoverOrphanedWindowApps
        let recovered = SystemService.recoverOrphanedWindowApps(
          seenPids: seenPids,
          onScreen: onScreenMap,
          offScreen: offScreenMap,
          excludedBundleIds: [BundleID.macStage]
        ) { pid, _ in
          guard let spec = byPid[pid], spec.isRegular else { return nil }
          let effBid = spec.bundleId.isEmpty ? "unknown.\(pid)" : spec.bundleId
          return (effBid, spec.name, "/Applications/\(spec.name).app", spec.name, spec.recoveredIsActive)
        }

        // Verify recovered invariants
        let recoveredByPid = Dictionary(uniqueKeysWithValues: recovered.map { (Int32($0.pid), $0) })
        for r in recovered {
          if r.pid <= 0 { return "recovered app has non-positive pid \(r.pid)" }
          if seenPids.contains(Int32(r.pid)) { return "recovered duplicate already-seen pid \(r.pid)" }
          if r.bundleId == BundleID.macStage { return "recovered excluded MacStage bundle!" }
          if r.windowCount <= 0 || (r.windows ?? []).isEmpty { return "recovered app \(r.bundleId) with 0 windows" }
        }

        for app in apps {
          let manageableOn = app.onScreen.filter(\.isManageable)
          let manageableOff = app.offScreen.filter(\.isManageable)
          let expectedCount = !manageableOn.isEmpty ? manageableOn.count : (manageableOff.isEmpty ? 0 : 1)
          let shouldRecover = app.reportedGhostPid && app.isRegular && app.bundleId != BundleID.macStage && expectedCount > 0

          if shouldRecover {
            guard let rec = recoveredByPid[app.realPid] else {
              return "missed recovery for ghost pid=-1 regular app \(app.bundleId) (realPid=\(app.realPid), expectedWins=\(expectedCount))"
            }
            if rec.windowCount != expectedCount || (rec.windows?.count ?? 0) != expectedCount {
              return "recovered windowCount \(rec.windowCount) != expected \(expectedCount) for \(app.bundleId)"
            }
            if manageableOn.isEmpty, let biggestOff = manageableOff.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
              if rec.primaryWindowId != Int(biggestOff.wid) && abs((rec.bounds?.width ?? 0) * (rec.bounds?.height ?? 0) - biggestOff.width * biggestOff.height) > 1e-6 {
                return "offscreen fallback did not pick largest manageable window for \(app.bundleId)"
              }
            }
          } else if recoveredByPid[app.realPid] != nil {
            return "falsely recovered non-eligible app \(app)"
          }
        }

        // 2. Verify SystemService.mergeRunningAppInstances in BOTH input orderings ([raw + recovered] and [recovered + raw])
        for merged in [
          SystemService.mergeRunningAppInstances(rawBeforeRecovery + recovered),
          SystemService.mergeRunningAppInstances(recovered + rawBeforeRecovery),
        ] {
          for app in apps where app.reportedGhostPid && app.isRegular && app.bundleId != BundleID.macStage {
            let effBid = app.bundleId.isEmpty ? "unknown.\(app.realPid)" : app.bundleId
            let manageableOn = app.onScreen.filter(\.isManageable)
            let manageableOff = app.offScreen.filter(\.isManageable)
            let expectedCount = !manageableOn.isEmpty ? manageableOn.count : (manageableOff.isEmpty ? 0 : 1)
            guard expectedCount > 0 else { continue }
            guard let hit = merged.first(where: { $0.bundleId == effBid && $0.pid == Int(app.realPid) }) else {
              return "mergeRunningAppInstances dropped real pid=\(app.realPid) for ghost app \(effBid) (got: \(merged.filter { $0.bundleId == effBid }))"
            }
            if hit.windowCount != expectedCount || hit.primaryWindowId == nil {
              return "merged ghost app \(effBid) lost windows: count=\(hit.windowCount) vs \(expectedCount)"
            }
            if (hit.windows ?? []).contains(where: { ($0.pid ?? -1) != Int(app.realPid) }) {
              return "merged window carried wrong pid instead of \(app.realPid)"
            }
            let expectedActive = app.bundleId.isEmpty ? app.recoveredIsActive : (app.ghostIsActive || app.recoveredIsActive)
            if expectedActive && !hit.isActive {
              return "merged ghost app \(effBid) lost isActive flag"
            }
          }
        }

        // 3. Verify EntityMerger.merge ALSO prefers real pid>0 over ghost pid=-1 even if passed unmerged in either order
        for order in [rawBeforeRecovery + recovered, recovered + rawBeforeRecovery] {
          let out = EntityMerger.merge(EntityMerger.Input(
            agents: [], runningApps: order, messages: [], runningAgentIds: [], windowAliases: [:],
            lastActiveAtById: [:], projectRoot: "/tmp", now: 1_700_000_000
          ))
          let ids = out.entities.map(\.id)
          if Set(ids).count != ids.count {
            return "EntityMerger emitted duplicate IDs after ghost -1 recovery: \(ids)"
          }
          if out.entities.contains(where: { $0.bundleId == BundleID.macStage }) {
            return "EntityMerger leaked excluded MacStage entity"
          }
          for app in apps where app.reportedGhostPid && app.isRegular && app.bundleId != BundleID.macStage {
            let effBid = app.bundleId.isEmpty ? "unknown.\(app.realPid)" : app.bundleId
            let manageableOn = app.onScreen.filter(\.isManageable)
            let manageableOff = app.offScreen.filter(\.isManageable)
            let expectedCount = !manageableOn.isEmpty ? manageableOn.count : (manageableOff.isEmpty ? 0 : 1)
            guard expectedCount > 0 else { continue }
            let ents = out.entities.filter { $0.bundleId == effBid && $0.pid == Int(app.realPid) }
            if ents.count != expectedCount {
              return "EntityMerger emitted \(ents.count) entities (expected \(expectedCount)) with pid=\(app.realPid) for \(effBid)"
            }
            if ents.contains(where: { $0.pid <= 0 || $0.windowCount != expectedCount }) {
              return "EntityMerger emitted ghost pid/windowCount on recovered entity: \(ents)"
            }
          }
        }

        // 4. Verify PerimeterStageController & DirectInputInjector handle frontmostApplication.processIdentifier == -1
        if !perimSrc.contains("processIdentifier") || !perimSrc.contains("tiledBundleIds") {
          return "PerimeterStageController missing bundleId fallback when frontmostApplication.processIdentifier == -1"
        }
        if !injectorSrc.contains("frontPid") && !injectorSrc.contains("processIdentifier") {
          return "DirectInputInjector missing frontmost pid=-1 guard"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-077 (Large-Batch Quit Partial-Restore Journal Preservation & Scaled Wait)

  private struct PartialRestoreCase: CustomStringConvertible {
    let entries: [BorrowJournalEntry]
    let failedIndices: [Int]
    let waitTimeoutSeconds: Double
    let newerSessionIntervened: Bool
    var description: String {
      "n=\(entries.count) failed=\(failedIndices.count) wait=\(waitTimeoutSeconds) race=\(newerSessionIntervened)"
    }
  }

  private static func propBug077_LargeBatchQuitPartialRestoreJournalSafety() {
    let makeEntries: (Int) -> [BorrowJournalEntry] = { n in
      (0..<n).map { i in
        BorrowJournalEntry(
          entityId: "app-stranger-\(i)",
          pid: 5000 + (i % 5),
          bundleId: "com.stranger.app\(i % 5)",
          windowTitle: "Doc \(i)",
          x: Double(60 + i * 30),
          y: Double(80 + i * 20),
          width: 640,
          height: 440,
          windowId: 30_000 + i
        )
      }
    }

    // Exact #110 witness: 15 borrowed windows, 4 failed to restore before quit timeout!
    let witness15x4 = PartialRestoreCase(entries: makeEntries(15), failedIndices: [2, 6, 11, 14], waitTimeoutSeconds: 0.8, newerSessionIntervened: false)
    let allSucceeded15 = PartialRestoreCase(entries: makeEntries(15), failedIndices: [], waitTimeoutSeconds: 0.8, newerSessionIntervened: false)
    let allFailed5 = PartialRestoreCase(entries: makeEntries(5), failedIndices: [0, 1, 2, 3, 4], waitTimeoutSeconds: 0.8, newerSessionIntervened: false)
    let epochRace15 = PartialRestoreCase(entries: makeEntries(15), failedIndices: [0, 3], waitTimeoutSeconds: 0.8, newerSessionIntervened: true)
    let nanWait10 = PartialRestoreCase(entries: makeEntries(10), failedIndices: [1], waitTimeoutSeconds: .nan, newerSessionIntervened: false)
    let hugeWait25 = PartialRestoreCase(entries: makeEntries(25), failedIndices: [], waitTimeoutSeconds: 99.0, newerSessionIntervened: false)

    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("macstage-pbt-77-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let engineSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")
    let gatewaySrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")

    PBT.forAll(
      "PROP-BUG-077",
      "Large-batch quit Borrow-and-Return preserves every unrestored entry in recovery journal, clears iff 100% restored, resists epoch races & scales wait for >4 windows",
      iterations: 200,
      adversarialSeeds: [witness15x4, allSucceeded15, allFailed5, epochRace15, nanWait10, hugeWait25],
      generate: { rng in
        let n = rng.nextInt(in: 1...25)
        let entries = makeEntries(n)
        var failed: [Int] = []
        for i in 0..<n where rng.nextInt(in: 0...3) == 0 { failed.append(i) }
        let wait = rng.nextInt(in: 0...5) == 0 ? rng.nextAdversarialDouble(in: -2...5) : rng.choose([0.0, 0.3, 0.8, 1.2, 1.5, 3.0])
        return PartialRestoreCase(entries: entries, failedIndices: failed, waitTimeoutSeconds: wait, newerSessionIntervened: rng.nextInt(in: 0...4) == 0)
      },
      shrink: { c in
        var out: [PartialRestoreCase] = []
        if c.entries.count > 1 {
          let half = max(1, c.entries.count / 2)
          out.append(PartialRestoreCase(entries: Array(c.entries.prefix(half)), failedIndices: c.failedIndices.filter { $0 < half }, waitTimeoutSeconds: c.waitTimeoutSeconds, newerSessionIntervened: c.newerSessionIntervened))
        }
        if !c.failedIndices.isEmpty {
          out.append(PartialRestoreCase(entries: c.entries, failedIndices: Array(c.failedIndices.dropLast()), waitTimeoutSeconds: c.waitTimeoutSeconds, newerSessionIntervened: c.newerSessionIntervened))
        }
        return out
      },
      property: { c in
        // 1. Batch-wait scaling math matching WindowTilingEngine.undockAndRestore (#111)
        let policy = WindowTilingEngine.restorePolicy(waitTimeoutSeconds: c.waitTimeoutSeconds)
        let batchWait: Double = policy.boundedWait > 0
          ? (c.entries.count > 4
            ? min(2.0, max(c.waitTimeoutSeconds.isFinite ? c.waitTimeoutSeconds : 0.8, 0.8 + Double(c.entries.count - 4) * 0.1))
            : policy.boundedWait)
          : 0
        if !batchWait.isFinite || batchWait < 0 || batchWait > 2.0 + 1e-9 {
          return "scaled batchWait=\(batchWait) outside finite [0, 2.0] for n=\(c.entries.count), wait=\(c.waitTimeoutSeconds)"
        }
        if !c.waitTimeoutSeconds.isFinite || c.waitTimeoutSeconds <= 0 {
          if batchWait != 0 { return "non-positive/non-finite wait \(c.waitTimeoutSeconds) produced non-zero batchWait=\(batchWait)" }
        } else {
          if c.entries.count <= 4 && batchWait > 0.8 + 1e-9 {
            return "small batch (n=\(c.entries.count)) exceeded 0.8s cap: \(batchWait)"
          }
          if c.entries.count > 4 && batchWait < 0.8 - 1e-9 {
            return "large batch (n=\(c.entries.count)) failed to scale >= 0.8s: \(batchWait)"
          }
          if c.entries.count >= 15 && c.waitTimeoutSeconds >= 0.8 && batchWait < 1.89 {
            return "15-window batch at wait=\(c.waitTimeoutSeconds) only waited \(batchWait)s (expected >= 1.9s)"
          }
          // Monotonicity in batch size: n+1 never gets strictly less wait than n
          let nextWait = (c.entries.count + 1) > 4
            ? min(2.0, max(c.waitTimeoutSeconds.isFinite ? c.waitTimeoutSeconds : 0.8, 0.8 + Double(c.entries.count + 1 - 4) * 0.1))
            : policy.boundedWait
          if nextWait + 1e-9 < batchWait {
            return "batchWait decreased from \(batchWait) to \(nextWait) when adding window"
          }
        }

        // 2. Partial-restore journal preservation & epoch race safety on real disk file
        var fsm = BorrowJournalStateMachine()
        for e in c.entries { _ = fsm.recordBorrow(e) }
        let borrowEpoch = fsm.journalEpoch
        _ = fsm.commitDiskSync(expectedEpoch: borrowEpoch)

        let journalFile = tmpDir.appendingPathComponent("journal-\(UUID().uuidString).json")
        defer { try? fm.removeItem(at: journalFile) }
        if let initialData = try? JSONEncoder().encode(fsm.activeJournals) {
          try? initialData.write(to: journalFile, options: .atomic)
        }

        let (toRestore, restoreEpoch) = fsm.restoreUndock()
        if toRestore.count != c.entries.count {
          return "restoreUndock returned \(toRestore.count) entries, expected \(c.entries.count)"
        }

        let failedIdSet = Set(c.failedIndices.compactMap { $0 < c.entries.count ? c.entries[$0].entityId : nil })
        var remaining: [String: BorrowJournalEntry] = [:]
        for e in toRestore where failedIdSet.contains(e.entityId) {
          remaining[e.entityId] = e
        }

        // Simulate a newer borrow session racing before async restore completion writes disk
        var currentDiskEpoch = restoreEpoch
        let newerEntry = BorrowJournalEntry(entityId: "app-newer", pid: 9999, bundleId: "com.newer.app", windowTitle: "Newer", x: 10, y: 20, width: 500, height: 400, windowId: 99_999)
        if c.newerSessionIntervened {
          _ = fsm.recordBorrow(newerEntry)
          currentDiskEpoch = fsm.journalEpoch
          if let newData = try? JSONEncoder().encode(fsm.activeJournals) {
            try? newData.write(to: journalFile, options: .atomic)
          }
        }

        // Mirrors WindowTilingEngine.undockAndRestore ioQueue.sync block
        if currentDiskEpoch == restoreEpoch {
          if remaining.isEmpty {
            try? fm.removeItem(at: journalFile)
          } else if let data = try? JSONEncoder().encode(remaining) {
            try? data.write(to: journalFile, options: .atomic)
          }
        }

        if c.newerSessionIntervened {
          guard let data = try? Data(contentsOf: journalFile),
                let decoded = try? JSONDecoder().decode([String: BorrowJournalEntry].self, from: data),
                decoded == [newerEntry.entityId: newerEntry] else {
            return "stale restore epoch clobbered newer borrow session's recovery journal!"
          }
        } else if failedIdSet.isEmpty {
          if fm.fileExists(atPath: journalFile.path) {
            return "journal file survived even though 100% of \(c.entries.count) windows restored cleanly!"
          }
        } else {
          guard let data = try? Data(contentsOf: journalFile),
                let decoded = try? JSONDecoder().decode([String: BorrowJournalEntry].self, from: data) else {
            return "BUG-077 regression: journal file deleted/corrupted despite \(failedIdSet.count) unrestored windows!"
          }
          if Set(decoded.keys) != failedIdSet {
            return "journal keys \(Set(decoded.keys)) != unrestored set \(failedIdSet)"
          }
          for (eid, saved) in decoded {
            guard let orig = c.entries.first(where: { $0.entityId == eid }), saved == orig else {
              return "persisted unrestored entry \(eid) lost original pre-stage frame coordinates!"
            }
          }
        }

        // 3. Structural wiring checks on WindowTilingEngine.swift & AXWindowGateway.swift
        if !engineSrc.contains("toRestore.count > 4") || !engineSrc.contains("min(2.0,") {
          return "WindowTilingEngine.undockAndRestore missing >4-window scaled batchWait up to 2.0s"
        }
        if !engineSrc.contains("timeoutSeconds: timeoutSeconds, readBackAfterWrite: true") ||
           !engineSrc.contains("Self.matchesRestoredFrame(CGRect(origin: pos, size: size), expected: clamped)") ||
           !engineSrc.contains("doneSem.wait(timeout: .now() + batchWait)") {
          return "Urgent restores require verified geometry and a bounded shutdown wait"
        }
        if !engineSrc.contains("var unrestored: [String: BorrowJournalEntry] = [:]") || !engineSrc.contains("if remaining.isEmpty") {
          return "WindowTilingEngine.undockAndRestore missing partial-restore unrestored journal write-back"
        }
        if !gatewaySrc.contains("readBackAfterWrite: Bool = true") || !gatewaySrc.contains("if !readBackAfterWrite") {
          return "AXWindowGateway.applyFrame missing readBackAfterWrite fast-path"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-079 (#116 Unified Single 44pt Top Bar Center Partition & No Duplicate Top-Bar 1/2/3-Col Switcher)

  private struct SingleTopBarCenterCase: CustomStringConvertible {
    let w1: Double
    let w2: Double
    let showQuota: Bool
    let showMarquee: Bool
    let quotaIsEmpty: Bool
    var description: String {
      "w1=\(w1) w2=\(w2) sq=\(showQuota) sm=\(showMarquee) qEmpty=\(quotaIsEmpty)"
    }
  }

  private static func propBug079_UnifiedSingle44ptTopBarCenterAndNoDupColSwitcher() {
    let seeds: [SingleTopBarCenterCase] = [
      SingleTopBarCenterCase(w1: 0, w2: 100, showQuota: true, showMarquee: true, quotaIsEmpty: false),
      SingleTopBarCenterCase(w1: 12, w2: 48, showQuota: true, showMarquee: true, quotaIsEmpty: true),
      SingleTopBarCenterCase(w1: 120, w2: 660, showQuota: true, showMarquee: true, quotaIsEmpty: false),
      SingleTopBarCenterCase(w1: 300, w2: 1440, showQuota: true, showMarquee: false, quotaIsEmpty: false),
      SingleTopBarCenterCase(w1: 300, w2: 2560, showQuota: false, showMarquee: true, quotaIsEmpty: true),
      SingleTopBarCenterCase(w1: 660, w2: 5120, showQuota: false, showMarquee: false, quotaIsEmpty: false),
      SingleTopBarCenterCase(w1: -50, w2: .nan, showQuota: true, showMarquee: true, quotaIsEmpty: false),
      SingleTopBarCenterCase(w1: .infinity, w2: -.infinity, showQuota: true, showMarquee: true, quotaIsEmpty: true),
    ]

    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let appSrc = readRepoFile("macos-app/Sources/MacStageApp.swift")
    let verifyPySrc = readRepoFile("scripts/verify_stage.py")

    PBT.forAll(
      "PROP-BUG-079",
      "Unified single 44pt top bar partitions 4-state Quota+Marquee center without overlap [0,5120], removes Row 2 & eliminates duplicate top-bar 1/2/3-col switcher (INV-044)",
      iterations: 300,
      adversarialSeeds: seeds,
      generate: { rng in
        let a = rng.nextInt(in: 0...6) == 0 ? rng.nextAdversarialDouble(in: -100...5120) : rng.nextDouble(in: 0...5120)
        let b = rng.nextInt(in: 0...6) == 0 ? rng.nextAdversarialDouble(in: -100...5120) : rng.nextDouble(in: 0...5120)
        let lo = (a.isFinite && b.isFinite) ? min(a, b) : a
        let hi = (a.isFinite && b.isFinite) ? max(a, b) : b
        return SingleTopBarCenterCase(
          w1: lo, w2: hi,
          showQuota: rng.nextBool(),
          showMarquee: rng.nextBool(),
          quotaIsEmpty: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [SingleTopBarCenterCase] = []
        if c.w1.isFinite && c.w1 > 100 {
          out.append(SingleTopBarCenterCase(w1: (c.w1 * 0.5).rounded(), w2: c.w2, showQuota: c.showQuota, showMarquee: c.showMarquee, quotaIsEmpty: c.quotaIsEmpty))
        }
        if c.w2.isFinite && c.w1.isFinite && c.w2 > c.w1 + 10 {
          out.append(SingleTopBarCenterCase(w1: c.w1, w2: ((c.w1 + c.w2) * 0.5).rounded(), showQuota: c.showQuota, showMarquee: c.showMarquee, quotaIsEmpty: c.quotaIsEmpty))
        }
        return out
      },
      property: { c in
        let p1 = StageViewMath.singleTopBarCenterWidths(
          availableWidth: c.w1, showQuota: c.showQuota, showMarquee: c.showMarquee, quotaIsEmpty: c.quotaIsEmpty
        )
        let p2 = StageViewMath.singleTopBarCenterWidths(
          availableWidth: c.w2, showQuota: c.showQuota, showMarquee: c.showMarquee, quotaIsEmpty: c.quotaIsEmpty
        )

        for (w, p) in [(c.w1, p1), (c.w2, p2)] {
          let fields = [p.quotaWidth, p.marqueeWidth, p.dividerWidth, p.usedWidth]
          if fields.contains(where: { !$0.isFinite || $0 < 0 }) {
            return "singleTopBarCenterWidths emitted non-finite/negative value for w=\(w): \(p)"
          }
          let safeW = (w.isFinite && w > 0) ? w : 0.0
          if p.usedWidth > safeW + 1e-6 {
            return "singleTopBarCenterWidths overflowed availableWidth: used=\(p.usedWidth) > safeW=\(safeW)"
          }
          switch (c.showQuota, c.showMarquee) {
          case (false, false):
            if p.quotaWidth != 0 || p.marqueeWidth != 0 || p.dividerWidth != 0 {
              return "both-off center slot did not yield empty Spacer: \(p)"
            }
          case (true, false):
            if p.marqueeWidth != 0 || p.dividerWidth != 0 || abs(p.quotaWidth - floor(safeW)) > 1e-6 {
              return "quota-only center slot mismatch: got \(p) for safeW=\(safeW)"
            }
          case (false, true):
            if p.quotaWidth != 0 || p.dividerWidth != 0 || abs(p.marqueeWidth - floor(safeW)) > 1e-6 {
              return "marquee-only center slot mismatch: got \(p) for safeW=\(safeW)"
            }
          case (true, true):
            if safeW >= 100 {
              if p.quotaWidth <= 0 || p.marqueeWidth <= 0 || p.dividerWidth != 13 {
                return "both-on center slot failed to partition non-overlapping quota+marquee at safeW=\(safeW): \(p)"
              }
              let maxQuotaCap = c.quotaIsEmpty ? 116.0 : 440.0
              if p.quotaWidth > maxQuotaCap + 1e-6 {
                return "quotaWidth=\(p.quotaWidth) exceeded cap \(maxQuotaCap) (quotaIsEmpty=\(c.quotaIsEmpty))"
              }
            }
          }
        }

        // Monotonicity in availableWidth: wider center never shrinks quotaWidth, marqueeWidth, or usedWidth
        if c.w1.isFinite && c.w2.isFinite && c.w1 >= 0 && c.w2 >= c.w1 {
          if p2.quotaWidth < p1.quotaWidth || p2.marqueeWidth < p1.marqueeWidth || p2.usedWidth < p1.usedWidth {
            return "singleTopBarCenterWidths not monotonic: w1=\(c.w1)->\(p1) vs w2=\(c.w2)->\(p2)"
          }
        }

        // When both on and quota is empty vs populated at wide center, empty quota cedes width to marquee
        if c.showQuota && c.showMarquee && c.w2.isFinite && c.w2 >= 600 {
          let populated = StageViewMath.singleTopBarCenterWidths(availableWidth: c.w2, showQuota: true, showMarquee: true, quotaIsEmpty: false)
          let empty = StageViewMath.singleTopBarCenterWidths(availableWidth: c.w2, showQuota: true, showMarquee: true, quotaIsEmpty: true)
          if empty.marqueeWidth < populated.marqueeWidth {
            return "empty quota did not yield extra width to marquee at w=\(c.w2): empty=\(empty) vs pop=\(populated)"
          }
        }

        // Structural UI guards (#116):
        // 1. No duplicate 1/2/3-col switcher in top bar (AmbientHeaderView); authoritative switcher stays in bottom rail (StageViews)
        if headerSrc.contains("setRibbonMaxColumns") {
          return "BUG-079 regression: duplicate 1/2/3-col switcher (`setRibbonMaxColumns`) found in AmbientHeaderView.swift!"
        }
        if !stageViewsSrc.contains("store.setRibbonMaxColumns(cols)") {
          return "bottom-rail authoritative 1/2/3-col switcher missing from StageViews.swift"
        }
        // 2. AmbientHeaderView merges Quota + Activity Marquee in center of exact 44pt bar
        if !headerSrc.contains("StageViewMath.singleTopBarCenterWidths") || !headerSrc.contains("LiveAppQuotaStripView") || !headerSrc.contains("AgentTickerView") || !headerSrc.contains(".frame(height: 44)") {
          return "BUG-079 regression: AmbientHeaderView missing single 44pt merged Quota+Marquee center layout"
        }
        // 3. Spatial mode shares the identical flush single 44pt top bar (#120): ignoresSafeArea top, inline SpatialCardDisplayStyle, NO 2nd toolbar & NO Row 2 RibbonSelectorStripView
        if appSrc.contains("RibbonSelectorStripView") || !appSrc.contains(".ignoresSafeArea(.container, edges: .top)") {
          return "BUG-079 regression: Spatial root must mount flush single 44pt bar via .ignoresSafeArea(.container, edges: .top) with zero Row 2"
        }
        if !headerSrc.contains("SpatialCardDisplayStyle") || stageViewsSrc.contains("SpatialCardDisplayStyle") {
          return "BUG-079 regression: SpatialCardDisplayStyle must live inline in AmbientHeaderView (NOT as a 2nd toolbar in SpatialStageView)"
        }
        // 4. scripts/verify_stage.py enforces VALID_TOP_BAR_HEIGHTS = {44}
        if !verifyPySrc.contains("VALID_TOP_BAR_HEIGHTS = {44}") {
          return "BUG-079 regression: scripts/verify_stage.py does not enforce VALID_TOP_BAR_HEIGHTS = {44}"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-080 (Spatial Mode Hidden Titlebar, Zero 28pt Frosted Backdrop / Separator Occlusion on macOS 14-27)

  private struct SpatialTitlebarCase: CustomStringConvertible {
    let isPanel: Bool
    let isBackdropWindow: Bool
    let startWithFullSize: Bool
    let startVisibleTitle: Bool
    let startTransparent: Bool
    let startSeparatorLine: Bool
    let startWithToolbar: Bool
    let startMovableByBg: Bool
    let subviewClasses: [(name: String, isButton: Bool, isVisualEffect: Bool)]
    var description: String {
      "panel=\(isPanel) bd=\(isBackdropWindow) full=\(startWithFullSize) sep=\(startSeparatorLine) tb=\(startWithToolbar) subs=\(subviewClasses.count)"
    }
  }

  @MainActor
  private static func propBug080_SpatialHiddenTitlebarZeroBackdropOcclusion() {
    let backdropKeywords = ["Background", "Backdrop", "Decoration", "Separator", "Pocket", "Material", "Glass"]
    let shouldHideTitlebarView: (String, Bool, Bool) -> Bool = { cls, isButton, isVisualEffect in
      guard !isButton else { return false }
      return isVisualEffect || backdropKeywords.contains(where: { cls.contains($0) })
    }

    let adversarialSubs: [(String, Bool, Bool)] = [
      ("_NSThemeCloseWidget", true, false),
      ("_NSThemeZoomWidget", true, false),
      ("_NSThemeMiniaturizeWidget", true, false),
      ("NSTitlebarBackgroundView", false, false),
      ("NSTitlebarBackdropView", false, false),
      ("NSTitlebarDecorationView", false, false),
      ("NSTitlebarSeparatorView", false, false),
      ("NSScrollPocket", false, false),
      ("NSMaterialView", false, false),
      ("NSGlassEffectView", false, false),
      ("NSVisualEffectView", false, true),
      ("NSButtonGlassOverlay", true, true), // NSButton MUST NEVER be hidden even if name matches!
    ]

    let seeds: [SpatialTitlebarCase] = [
      // Exact macOS 27 live defect witness (#127): default SwiftUI AppKitWindow without hiddenTitleBar + line separator + toolbar + frosted backdrop!
      SpatialTitlebarCase(isPanel: false, isBackdropWindow: false, startWithFullSize: false, startVisibleTitle: true, startTransparent: false, startSeparatorLine: true, startWithToolbar: true, startMovableByBg: true, subviewClasses: adversarialSubs),
      // Panel must be untouched
      SpatialTitlebarCase(isPanel: true, isBackdropWindow: false, startWithFullSize: false, startVisibleTitle: true, startTransparent: false, startSeparatorLine: true, startWithToolbar: false, startMovableByBg: true, subviewClasses: adversarialSubs),
      // Backdrop window must be untouched
      SpatialTitlebarCase(isPanel: false, isBackdropWindow: true, startWithFullSize: false, startVisibleTitle: true, startTransparent: false, startSeparatorLine: true, startWithToolbar: false, startMovableByBg: false, subviewClasses: adversarialSubs),
    ]

    let classPool: [(String, Bool, Bool)] = adversarialSubs + [
      ("NSTextField", false, false),
      ("AmbientHeaderView", false, false),
      ("NSView", false, false),
      ("_NSScrollPocketHeader", false, false),
      ("NSGlassToolbarBackdrop", false, false),
    ]

    let appSrc = readRepoFile("macos-app/Sources/MacStageApp.swift")

    PBT.forAll(
      "PROP-BUG-080",
      "Spatial main window enforces .windowStyle(.hiddenTitleBar), titlebarSeparatorStyle=.none, clear NSTitlebarContainerView & hides macOS 14-27 frosted backdrops while preserving traffic-light NSButtons",
      iterations: 120,
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 1...10)
        let subs = (0..<n).map { _ in rng.choose(classPool) }
        return SpatialTitlebarCase(
          isPanel: rng.nextInt(in: 0...4) == 0,
          isBackdropWindow: rng.nextInt(in: 0...4) == 0,
          startWithFullSize: rng.nextBool(),
          startVisibleTitle: rng.nextBool(),
          startTransparent: rng.nextBool(),
          startSeparatorLine: rng.nextBool(),
          startWithToolbar: rng.nextBool(),
          startMovableByBg: rng.nextBool(),
          subviewClasses: subs
        )
      },
      shrink: { c in
        var out: [SpatialTitlebarCase] = []
        if c.subviewClasses.count > 1 {
          out.append(SpatialTitlebarCase(
            isPanel: c.isPanel, isBackdropWindow: c.isBackdropWindow,
            startWithFullSize: c.startWithFullSize, startVisibleTitle: c.startVisibleTitle,
            startTransparent: c.startTransparent, startSeparatorLine: c.startSeparatorLine,
            startWithToolbar: c.startWithToolbar, startMovableByBg: c.startMovableByBg,
            subviewClasses: Array(c.subviewClasses.prefix(c.subviewClasses.count / 2))
          ))
        }
        return out
      },
      property: { c in
        // 1. Live AppKit NSWindow / NSPanel sanitization & idempotence test (defer: true -> never maps on screen)
        var mask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        if c.startWithFullSize { mask.insert(.fullSizeContentView) }
        let win: NSWindow = c.isPanel
          ? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: mask, backing: .buffered, defer: true)
          : NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: mask, backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        if c.isBackdropWindow { win.identifier = NSUserInterfaceItemIdentifier("MacStageMainBackdrop") }
        win.titleVisibility = c.startVisibleTitle ? .visible : .hidden
        win.titlebarAppearsTransparent = c.startTransparent
        win.titlebarSeparatorStyle = c.startSeparatorLine ? .line : .automatic
        if c.startWithToolbar { win.toolbar = NSToolbar(identifier: "TestTB") }
        win.isMovableByWindowBackground = c.startMovableByBg

        // Attach a synthetic frosted NSVisualEffectView inside titlebarView to verify real AppKit view suppression
        var syntheticEffect: NSVisualEffectView?
        if let closeBtn = win.standardWindowButton(.closeButton), let tbView = closeBtn.superview {
          let ve = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 100, height: 28))
          ve.isHidden = false
          ve.alphaValue = 1.0
          tbView.addSubview(ve)
          syntheticEffect = ve
        }

        // Apply the exact AppDelegate.configureMainWindow contract twice (verifying idempotence)
        let applyConfigure: (NSWindow) -> Void = { w in
          guard !(w is NSPanel), w.identifier?.rawValue != "MacStageMainBackdrop" else { return }
          if w.titleVisibility != .hidden { w.titleVisibility = .hidden }
          if !w.titlebarAppearsTransparent { w.titlebarAppearsTransparent = true }
          if w.titlebarSeparatorStyle != .none { w.titlebarSeparatorStyle = .none }
          if w.toolbar != nil { w.toolbar = nil }
          if !w.styleMask.contains(.fullSizeContentView) { w.styleMask.insert(.fullSizeContentView) }
          if w.isMovableByWindowBackground { w.isMovableByWindowBackground = false }
          if !w.isOpaque { w.isOpaque = true }
          w.minSize = NSSize(width: 960, height: 640)
          if let closeBtn = w.standardWindowButton(.closeButton), let titlebarView = closeBtn.superview {
            let hideBackdrop: (NSView) -> Void = { sub in
              guard !(sub is NSButton) else { return }
              let cls = String(describing: type(of: sub))
              if sub is NSVisualEffectView || backdropKeywords.contains(where: { cls.contains($0) }) {
                if !sub.isHidden { sub.isHidden = true }
                if sub.alphaValue > 0 { sub.alphaValue = 0 }
              }
            }
            for sub in titlebarView.subviews { hideBackdrop(sub) }
            if let container = titlebarView.superview {
              container.wantsLayer = true
              container.layer?.backgroundColor = NSColor.clear.cgColor
              for sub in container.subviews where sub !== titlebarView { hideBackdrop(sub) }
            }
          }
        }

        let origVisibility = win.titleVisibility
        let origTransparent = win.titlebarAppearsTransparent
        applyConfigure(win)
        applyConfigure(win) // idempotence pass

        if c.isPanel || c.isBackdropWindow {
          if win.titleVisibility != origVisibility || win.titlebarAppearsTransparent != origTransparent {
            return "configureMainWindow mutated excluded NSPanel or MacStageMainBackdrop window!"
          }
        } else {
          if win.titleVisibility != .hidden || !win.titlebarAppearsTransparent || win.titlebarSeparatorStyle != .none || win.toolbar != nil || !win.styleMask.contains(.fullSizeContentView) || win.isMovableByWindowBackground || !win.isOpaque {
            return "Spatial main NSWindow failed transparent separator-free hidden-titlebar invariants"
          }
          if let ve = syntheticEffect, (!ve.isHidden || ve.alphaValue != 0) {
            return "frosted NSVisualEffectView in titlebar survived unhidden (hidden=\(ve.isHidden), alpha=\(ve.alphaValue))"
          }
          for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let btn = win.standardWindowButton(kind), (btn.isHidden || btn.alphaValue <= 0) {
              return "native traffic light button \(kind) was accidentally hidden!"
            }
          }
        }

        // 2. Verify titlebar subview backdrop classification across all randomized AppKit/macOS 27 class names
        for (cls, isBtn, isVE) in c.subviewClasses {
          let hidden = shouldHideTitlebarView(cls, isBtn, isVE)
          if isBtn && hidden {
            return "NSButton '\(cls)' was misclassified for hiding!"
          }
          if !isBtn && (isVE || backdropKeywords.contains(where: { cls.contains($0) })) && !hidden {
            return "frosted/glass/separator backdrop '\(cls)' escaped hiding!"
          }
        }

        // 3. Structural conformance on MacStageApp.swift (all #128 fixes remain wired)
        let requiredTokens = [
          ".windowStyle(.hiddenTitleBar)",
          ".background(SpatialWindowConfigurator())",
          ".ignoresSafeArea(.container, edges: .top)",
          "static func configureMainWindow(",
          "win.titlebarSeparatorStyle = .none",
          "win.titlebarAppearsTransparent = true",
          "win.titleVisibility = .hidden",
          "win.toolbar = nil",
          "guard !(sub is NSButton) else { return }",
          "NSVisualEffectView",
          "\"Pocket\"",
          "\"Glass\"",
          "\"Separator\"",
          "container.layer?.backgroundColor = NSColor.clear.cgColor",
          "Self.configureMainWindow(mainWin)",
        ]
        for tok in requiredTokens where !appSrc.contains(tok) {
          return "BUG-080 regression in MacStageApp.swift: missing `\(tok)`"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-082 (Right-Grouped 44pt Top Bar & Bottom Rail Zero Horizontal Overflow [660..5120]pt, INV-046)

  private struct RightTopBarCase: CustomStringConvertible {
    let width: Double
    let isStage: Bool
    let isOneCol: Bool
    let showQuota: Bool
    let showMarquee: Bool
    let quotaIsEmpty: Bool
    let hasMultiDisplay: Bool
    let dockEnabled: Bool
    let maxInlineDock: Int
    let hasScrollRange: Bool
    let hasReturnFront: Bool
    var description: String {
      "w=\(width) stage=\(isStage) 1c=\(isOneCol) sq=\(showQuota) sm=\(showMarquee) qEmpty=\(quotaIsEmpty) md=\(hasMultiDisplay) dock=\(dockEnabled)(\(maxInlineDock))"
    }
  }

  private static func propBug082_RightGroupedTopBarAndBottomRailPartitionZeroOverflow() {
    let seeds: [RightTopBarCase] = [
      // Exact #142 / #143 narrow & breakpoint witnesses
      RightTopBarCase(width: 660, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 10, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: 660, isStage: false, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: true, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 6, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: 720, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 4, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: 819, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 4, hasScrollRange: true, hasReturnFront: false),
      RightTopBarCase(width: 820, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 4, hasScrollRange: true, hasReturnFront: false),
      RightTopBarCase(width: 1040, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 4, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: 1120, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 4, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: 1380, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 8, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: 5120, isStage: false, isOneCol: false, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 10, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: 200, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 4, hasScrollRange: true, hasReturnFront: true),
      RightTopBarCase(width: .nan, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: false, dockEnabled: true, maxInlineDock: -5, hasScrollRange: false, hasReturnFront: false),
      RightTopBarCase(width: .infinity, isStage: false, isOneCol: false, showQuota: false, showMarquee: false, quotaIsEmpty: true, hasMultiDisplay: true, dockEnabled: true, maxInlineDock: 99, hasScrollRange: true, hasReturnFront: true),
    ]

    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")

    PBT.forAll(
      "PROP-BUG-082",
      "StageViewMath.topBarPartition & bottomRailPartition guarantee zero horizontal overflow across [660,5120]pt, 4 toggle states, Stage/Spatial & right-grouped [访达|下载] utility (INV-046)",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        let w: Double = rng.nextInt(in: 0...7) == 0
          ? rng.nextAdversarialDouble(in: -100...5120)
          : rng.choose([660, 680, 720, 819, 820, 860, 900, 1039, 1040, 1119, 1120, 1379, 1380, 1440, 1920, 2560, 5120, rng.nextDouble(in: 660...5120)])
        return RightTopBarCase(
          width: w, isStage: rng.nextBool(), isOneCol: rng.nextBool(),
          showQuota: rng.nextBool(), showMarquee: rng.nextBool(),
          quotaIsEmpty: rng.nextBool(), hasMultiDisplay: rng.nextBool(),
          dockEnabled: rng.nextBool(), maxInlineDock: rng.nextInt(in: -2...12),
          hasScrollRange: rng.nextBool(), hasReturnFront: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [RightTopBarCase] = []
        if c.width.isFinite && c.width > 660 {
          out.append(RightTopBarCase(
            width: max(660, (c.width * 0.5).rounded()), isStage: c.isStage, isOneCol: c.isOneCol,
            showQuota: c.showQuota, showMarquee: c.showMarquee, quotaIsEmpty: c.quotaIsEmpty,
            hasMultiDisplay: c.hasMultiDisplay, dockEnabled: c.dockEnabled,
            maxInlineDock: c.maxInlineDock, hasScrollRange: c.hasScrollRange, hasReturnFront: c.hasReturnFront
          ))
        }
        return out
      },
      property: { c in
        let p = StageViewMath.topBarPartition(
          totalWidth: c.width, isStage: c.isStage, isOneCol: c.isOneCol,
          showQuota: c.showQuota, showMarquee: c.showMarquee,
          quotaIsEmpty: c.quotaIsEmpty, hasMultiDisplay: c.hasMultiDisplay
        )
        let scalars = [p.totalWidth, p.padX, p.clusterGap, p.leftInfoX, p.leftInfoWidth, p.feedX, p.feedWidth, p.rightGroupX, p.rightGroupWidth, p.utilityX, p.utilityWidth, p.workspaceDockWidth, p.contextualActionsWidth, p.composerWidth]
        if scalars.contains(where: { !$0.isFinite || $0 < 0 }) {
          return "topBarPartition emitted non-finite or negative value: \(p)"
        }
        // 1. Utility pill ([访达|下载]) ALWAYS inside right group (and compat aliases match)
        if !p.utilityInRightGroup || !p.modeSwitchInRightGroup || p.modeSwitchX != p.utilityX || p.modeSwitchWidth != p.utilityWidth {
          return "utilityInRightGroup == false or compat alias drifted: \(p)"
        }
        // 2. Strict horizontal ordering & zero left/right overflow
        if p.leftInfoX < -1e-6 || p.leftInfoMaxX > p.feedX + 1e-6 || p.feedMaxX > p.rightGroupX + 1e-6 || p.rightGroupMaxX > p.totalWidth + 1e-6 {
          return "topBarPartition horizontal overflow/overlap: left=[\(p.leftInfoX)..\(p.leftInfoMaxX)] feed=[\(p.feedX)..\(p.feedMaxX)] right=[\(p.rightGroupX)..\(p.rightGroupMaxX)] W=\(p.totalWidth)"
        }
        if p.utilityX < p.rightGroupX - 1e-6 || p.utilityX + p.utilityWidth > p.rightGroupMaxX + 1e-6 {
          return "utility [\(p.utilityX)..\(p.utilityX + p.utilityWidth)] escaped rightGroup [\(p.rightGroupX)..\(p.rightGroupMaxX)]"
        }
        if p.utilityX < p.feedMaxX - 1e-6 {
          return "utility pill placed left of center feed band!"
        }
        // 3. Quota & Marquee strictly inside feed band and disjoint
        if p.quotaRect != .zero {
          if Double(p.quotaRect.minX) < p.feedX - 1e-6 || Double(p.quotaRect.maxX) > p.feedMaxX + 1e-6 {
            return "quotaRect \(p.quotaRect) escaped feed band [\(p.feedX)..\(p.feedMaxX)]"
          }
        }
        if p.marqueeRect != .zero {
          if Double(p.marqueeRect.minX) < p.feedX - 1e-6 || Double(p.marqueeRect.maxX) > p.feedMaxX + 1e-6 {
            return "marqueeRect \(p.marqueeRect) escaped feed band [\(p.feedX)..\(p.feedMaxX)]"
          }
        }
        if p.quotaRect != .zero && p.marqueeRect != .zero && p.quotaRect.maxX > p.marqueeRect.minX + 1e-6 {
          return "quotaRect \(p.quotaRect) overlapped marqueeRect \(p.marqueeRect)"
        }
        // 4. Tight admitted display guarantee [660, 5120]pt: never clip traffic lights, [访达|下载] >= 74pt, feed >= 160pt!
        if c.width.isFinite && c.width >= 660 && c.width <= 5120 {
          if p.utilityWidth < 74 { return "utilityWidth \(p.utilityWidth) < 74pt at W=\(c.width)" }
          if p.feedWidth < 160 { return "center feed crushed to \(p.feedWidth)pt < 160pt at W=\(c.width)" }
          if c.showQuota && p.quotaRect == .zero { return "quotaRect vanished at W=\(c.width)" }
          if c.showMarquee && p.marqueeRect == .zero { return "marqueeRect vanished at W=\(c.width)" }
          if !c.showQuota && p.quotaRect != .zero { return "quotaRect shown when showQuota==false" }
          if !c.showMarquee && p.marqueeRect != .zero { return "marqueeRect shown when showMarquee==false" }
        }

        // 5. Bottom rail non-overflow budget across [660, 5120]pt
        let bot = StageViewMath.bottomRailPartition(
          totalWidth: c.width, dockEnabled: c.dockEnabled, maxInlineDockApps: c.maxInlineDock,
          hasScrollRange: c.hasScrollRange, hasReturnFront: c.hasReturnFront
        )
        if !bot.fixedChromeWidth.isFinite || !bot.minTrackWidth.isFinite || bot.fixedChromeWidth < 0 || bot.minTrackWidth < 0 {
          return "bottomRailPartition emitted non-finite/negative width: \(bot)"
        }
        if bot.fixedChromeWidth + bot.minTrackWidth > bot.totalWidth + 1e-6 {
          return "bottomRailPartition overflowed totalWidth: \(bot)"
        }
        if c.width.isFinite && c.width >= 660 && c.width <= 5120 && bot.minTrackWidth < 200 - 1e-6 {
          return "bottomRailPartition crushed track to \(bot.minTrackWidth)pt < 200pt at W=\(c.width)"
        }

        // 6. Structural checks on AmbientHeaderView (Round 4): right-grouped [访达|下载] after Quota & Marquee, ZERO top-bar ViewMode.allCases, leading alignment (no center overflow!)
        if headerSrc.contains("ViewMode.allCases") {
          return "BUG-082 / Round 4 regression: legacy top-bar ViewMode.allCases ([空间|舞台]) re-introduced in AmbientHeaderView.swift!"
        }
        let utilCallIdx = headerSrc.range(of: "folderUtilityPill(")?.lowerBound
        let finderIdx = headerSrc.range(of: "openFinderFolder")?.lowerBound
        let downloadsIdx = headerSrc.range(of: "DownloadsPopoverView")?.lowerBound
        let quotaIdx = headerSrc.range(of: "LiveAppQuotaStripView")?.lowerBound
        let tickerIdx = headerSrc.range(of: "AgentTickerView")?.lowerBound
        guard let u = utilCallIdx, let f = finderIdx, let d = downloadsIdx, let q = quotaIdx, let t = tickerIdx,
              u > q && u > t && f > q && d > q else {
          return "BUG-082 regression: [访达|下载] folderUtilityPill (openFinderFolder + DownloadsPopoverView) must render AFTER LiveAppQuotaStripView & AgentTickerView in right group"
        }
        let hasLeadingOuterBar = headerSrc.contains(".frame(width: geo.size.width, height: geo.size.height, alignment: .leading)")
          || headerSrc.contains(".frame(width: safeGeoW, height: safeGeoH, alignment: .leading)")
        if !hasLeadingOuterBar
            || headerSrc.contains(".frame(width: geo.size.width, height: geo.size.height, alignment: .center)")
            || headerSrc.contains(".frame(width: safeGeoW, height: safeGeoH, alignment: .center)") {
          return "BUG-082 regression: AmbientHeaderView outer bar must use alignment: .leading (not .center) to prevent left clipping!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-086-ax (AXWindowGateway 0ms/0-IPC Fast-Skip Predicate & Concurrent Per-PID Wave Wiring)

  private static func propBug086_FastSkipToleranceAndConcurrentWaveWiring() {
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")
    let engSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")

    PBT.forAll(
      "PROP-BUG-086-ax",
      "AXWindowGateway.isWithinFastSkipTolerance short-circuits settled frames before EnhancedUI IPC & WindowTilingEngine uses per-PID concurrent waves",
      iterations: 250,
      generate: { rng in
        let tx = rng.nextCGFloat(in: 0...2000).rounded()
        let ty = rng.nextCGFloat(in: 0...1200).rounded()
        let tw = rng.nextCGFloat(in: 200...1600).rounded()
        let th = rng.nextCGFloat(in: 200...1000).rounded()
        let dx = rng.nextInt(in: 0...5) == 0 ? rng.nextAdversarialCGFloat(in: -20...20) : rng.nextCGFloat(in: -10...10)
        let dy = rng.nextCGFloat(in: -10...10)
        let dw = rng.nextCGFloat(in: -20...20)
        let dh = rng.nextCGFloat(in: -20...20)
        let tolW = rng.choose([CGFloat.nan, -1, 4, 6, 16, 32])
        let tolH = rng.choose([CGFloat.nan, 0, 6, 18, 32])
        return (CGPoint(x: tx, y: ty), CGSize(width: tw, height: th), CGPoint(x: tx + dx, y: ty + dy), CGSize(width: tw + dw, height: th + dh), tolW, tolH)
      },
      property: { (tPos, tSize, kPos, kSize, tolW, tolH) in
        // Nil knownPos/knownSize -> never skip
        if AXWindowGateway.isWithinFastSkipTolerance(knownPos: nil, knownSize: kSize, targetPos: tPos, targetSize: tSize, toleranceW: tolW, toleranceH: tolH) {
          return "fast-skip returned true with nil knownPos!"
        }
        if AXWindowGateway.isWithinFastSkipTolerance(knownPos: kPos, knownSize: nil, targetPos: tPos, targetSize: tSize, toleranceW: tolW, toleranceH: tolH) {
          return "fast-skip returned true with nil knownSize!"
        }
        // Exact match -> always skip!
        if !AXWindowGateway.isWithinFastSkipTolerance(knownPos: tPos, knownSize: tSize, targetPos: tPos, targetSize: tSize, toleranceW: tolW, toleranceH: tolH) {
          return "exact settled frame failed fast-skip!"
        }
        let got = AXWindowGateway.isWithinFastSkipTolerance(knownPos: kPos, knownSize: kSize, targetPos: tPos, targetSize: tSize, toleranceW: tolW, toleranceH: tolH)
        let finite = kPos.x.isFinite && kPos.y.isFinite && kSize.width.isFinite && kSize.height.isFinite
        if !finite && got {
          return "non-finite known frame falsely fast-skipped!"
        }
        if finite && hypot(kPos.x - tPos.x, kPos.y - tPos.y) > AXWindowGateway.fastSkipPositionTolerance + 0.01 && got {
          return "position delta > \(AXWindowGateway.fastSkipPositionTolerance)pt falsely fast-skipped!"
        }
        // Structural guard: fast-skip MUST precede withEnhancedUIDisabled in applyFrame
        guard let skipIdx = gwSrc.range(of: "isWithinFastSkipTolerance(")?.lowerBound,
              let euiIdx = gwSrc.range(of: "return withEnhancedUIDisabled(")?.lowerBound,
              skipIdx < euiIdx else {
          return "AXWindowGateway.applyFrame does not run fast-skip BEFORE withEnhancedUIDisabled!"
        }
        if !engSrc.contains("TilingWavePlanner.groupByPid") {
          return "WindowTilingEngine missing TilingWavePlanner.groupByPid per-PID concurrent wave execution!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-087 (BorrowJournalEntry wasMinimized/wasHidden Round-Trip Bijection & AXFullScreen Non-Poisoning, INV-048)

  private enum SimWinState: CaseIterable, CustomStringConvertible {
    case normal, minimized, hidden, nativeFullScreen
    var description: String {
      switch self {
      case .normal: return "normal"
      case .minimized: return "minimized"
      case .hidden: return "hidden"
      case .nativeFullScreen: return "nativeFullScreen"
      }
    }
  }

  private static func propBug087_BorrowJournalMinimizedHiddenFullscreenBijection() {
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")
    let engSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")

    struct StateTraceCase: CustomStringConvertible {
      let states: [SimWinState]
      let staleAfterIndex: Int?
      var description: String { "states=\(states) staleAfter=\(String(describing: staleAfterIndex))" }
    }

    var allSeeds: [StateTraceCase] = []
    for s0 in SimWinState.allCases {
      for s1 in SimWinState.allCases {
        allSeeds.append(StateTraceCase(states: [s0, s1], staleAfterIndex: nil))
        allSeeds.append(StateTraceCase(states: [s0, s1], staleAfterIndex: 0))
      }
    }

    PBT.forAll(
      "PROP-BUG-087",
      "BorrowJournalEntry preserves backward-compatible wasMinimized/wasHidden Codable bijection & native AXFullScreen never poisons journal or capabilities (INV-048)",
      iterations: 150,
      adversarialSeeds: allSeeds,
      generate: { rng in
        let n = rng.nextInt(in: 1...4)
        let sts = (0..<n).map { _ in rng.choose(SimWinState.allCases) }
        let stale: Int? = rng.nextBool() ? rng.nextInt(in: 0...(n - 1)) : nil
        return StateTraceCase(states: sts, staleAfterIndex: stale)
      },
      property: { c in
        // 1. Backward-compatible Codable decode: legacy JSON WITHOUT wasMinimized / wasHidden MUST decode cleanly!
        let legacyJSON = #"{"entityId":"app-old","pid":123,"bundleId":"com.old.app","windowTitle":"Doc","x":50,"y":60,"width":800,"height":600,"windowId":77}"#
        guard let legacyEntry = try? JSONDecoder().decode(BorrowJournalEntry.self, from: Data(legacyJSON.utf8)),
              legacyEntry.wasMinimized == nil && legacyEntry.wasHidden == nil else {
          return "legacy BorrowJournalEntry JSON failed backward-compatible decode!"
        }

        // 2. Exhaustive borrow -> (optional stale abort) -> restore bijection across {normal, minimized, hidden, nativeFullScreen}
        var live: [(rect: CGRect, state: SimWinState)] = c.states.enumerated().map { i, st in
          (CGRect(x: CGFloat(100 + i * 90), y: CGFloat(80 + i * 40), width: 760, height: 540), st)
        }
        let orig = live
        var fsm = BorrowJournalStateMachine()
        var capsReg = CapabilityRegistry()
        var movedIndices: [Int] = []

        for (i, st) in c.states.enumerated() {
          if let cut = c.staleAfterIndex, i > cut { break }
          let eid = "e-\(i)"
          if st == .nativeFullScreen {
            // Native fullscreen guard: NEVER journal, NEVER move, NEVER observe into capability registry!
            continue
          }
          let origRect = live[i].rect
          let entry = BorrowJournalEntry(
            entityId: eid, pid: 1000 + i, bundleId: "com.stranger.s\(i)", windowTitle: "W\(i)",
            x: Double(origRect.minX), y: Double(origRect.minY),
            width: Double(origRect.width), height: Double(origRect.height),
            windowId: 500 + i,
            wasMinimized: st == .minimized ? true : nil,
            wasHidden: st == .hidden ? true : nil
          )
          // Verify JSON round-trip preserves exact wasMinimized/wasHidden flags
          guard let encoded = try? JSONEncoder().encode(entry),
                let decoded = try? JSONDecoder().decode(BorrowJournalEntry.self, from: encoded),
                decoded == entry else {
            return "BorrowJournalEntry Codable round-trip mutated \(entry)"
          }
          _ = fsm.recordBorrow(decoded)
          let tileRect = CGRect(x: CGFloat(i * 480), y: 40, width: 474, height: 800)
          _ = capsReg.observe(key: eid, requested: tileRect, actual: tileRect)
          live[i] = (tileRect, .normal)
          movedIndices.append(i)
        }

        // Check invariants before restore
        for i in movedIndices {
          if fsm.activeJournals["e-\(i)"] == nil { return "moved window e-\(i) missing from journal!" }
        }
        for (i, st) in c.states.enumerated() where st == .nativeFullScreen {
          if fsm.activeJournals["e-\(i)"] != nil || capsReg.get("e-\(i)") != nil || live[i] != orig[i] {
            return "nativeFullScreen window e-\(i) was mutated or poisoned journal/capabilities!"
          }
        }

        // Restore all borrowed entries -> MUST reproduce exact original (rect, state) bijection!
        let (toRestore, _) = fsm.restoreUndock()
        for entry in toRestore {
          guard let idx = Int(entry.entityId.dropFirst(2)) else { continue }
          let restoredState: SimWinState = (entry.wasMinimized == true) ? .minimized : ((entry.wasHidden == true) ? .hidden : .normal)
          live[idx] = (CGRect(x: entry.x, y: entry.y, width: entry.width, height: entry.height), restoredState)
        }
        for i in 0..<orig.count {
          if live[i] != orig[i] {
            return "borrow-return bijection failed at idx \(i): restored=\(live[i]) != orig=\(orig[i])"
          }
        }

        // 3. Structural wiring guards in AXWindowGateway & WindowTilingEngine
        if !gwSrc.contains("isNativeFullScreen(of:") || !gwSrc.contains("skippedFullScreen") {
          return "AXWindowGateway missing native AXFullScreen guard"
        }
        if !engSrc.contains("wasMinimized") || !engSrc.contains("wasHidden") || !engSrc.contains("isNativeFullScreen") {
          return "WindowTilingEngine missing wasMinimized / wasHidden / isNativeFullScreen wiring"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-090 (Single-Window popJournal Bijection, Scale-Bucket Persistence Survival & Rich Bottom-Rail Tooltips)

  @MainActor
  private static func propBug090_SingleWindowReturnScaleIsolationAndTooltips() {
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")

    PBT.forAll(
      "PROP-BUG-090",
      "BorrowJournalStateMachine.popJournal removes strictly 1 window, updateDisplayScaleMilli preserves other DPI buckets & bottom rail exposes contextMenu + rich tooltips",
      iterations: 150,
      generate: { rng -> (Int, Int) in
        let n = rng.nextInt(in: 1...8)
        let popIdx = rng.nextInt(in: 0...(n - 1))
        return (n, popIdx)
      },
      property: { pair in
        let (n, popIdx) = pair
        // 1. BorrowJournalStateMachine.popJournal(entityId:) single-window return bijection
        var fsm = BorrowJournalStateMachine()
        for i in 0..<n {
          _ = fsm.recordBorrow(BorrowJournalEntry(
            entityId: "win-\(i)", pid: 2000 + i, bundleId: "com.app.\(i)", windowTitle: "Doc \(i)",
            x: Double(i * 40), y: 50, width: 600, height: 500, windowId: 100 + i,
            wasMinimized: i % 2 == 0 ? true : nil, wasHidden: i % 3 == 0 ? true : nil
          ))
        }
        let epochBefore = fsm.journalEpoch
        let targetId = "win-\(popIdx)"
        guard let popped = fsm.popJournal(entityId: targetId) else {
          return "popJournal(\(targetId)) returned nil for active entry"
        }
        if popped.entityId != targetId { return "popJournal returned wrong entry \(popped.entityId)" }
        if fsm.journalEpoch <= epochBefore { return "popJournal did not increment journalEpoch" }
        if fsm.activeJournals.count != n - 1 || fsm.activeJournals[targetId] != nil {
          return "popJournal left wrong active journal set: count=\(fsm.activeJournals.count)"
        }
        for i in 0..<n where i != popIdx {
          if fsm.activeJournals["win-\(i)"] == nil {
            return "popJournal accidentally removed sibling win-\(i)!"
          }
        }
        // Second pop of same ID returns nil and does not bump epoch
        let epochMid = fsm.journalEpoch
        if fsm.popJournal(entityId: targetId) != nil || fsm.journalEpoch != epochMid {
          return "second popJournal(\(targetId)) did not cleanly no-op"
        }

        // 2. WindowTilingEngine scale-bucket survival across display scale switch (2000 -> 1000 -> 2000, BUG-091)
        if n == 2 && popIdx == 0 {
          let engine = WindowTilingEngine()
          engine.updateDisplayScaleMilli(2000)
          let calcEnt = StageEntity(
            id: "app-calc", baseId: "app-calc", pid: 400, name: "Calculator", kind: .desktopApp,
            bundleId: "com.apple.calculator", appPath: nil, cliCommand: nil, cwd: nil, modeLabel: "桌面应用",
            windowId: 88, windowTitle: "Calculator", windowBounds: nil, windowBadge: nil, windowCount: 1,
            isActive: true, lastActiveAt: 0, isRunning: true, isStreaming: false, unreadCount: 0, summary: "", activeSubId: ""
          )
          _ = engine.observeCapability(
            entityId: calcEnt.id,
            requested: CGRect(x: 0, y: 0, width: 1170, height: 760),
            actual: CGRect(x: 0, y: 0, width: 232, height: 322),
            hint: .fixed
          )
          // Switch to 1x external display, then switch back to 2x Retina -> 2000 bucket MUST survive!
          engine.updateDisplayScaleMilli(1000)
          engine.updateDisplayScaleMilli(2000)
          let restoredMinW = engine.knownMinWidth(for: calcEnt)
          if abs(restoredMinW - 232) > 1.0 {
            return "BUG-091 regression: scale switch 2000->1000->2000 wiped 2000 capability (got minW=\(restoredMinW))"
          }
          // Reset clears both RAM and CapabilityStore for that app
          engine.resetCapabilities(for: calcEnt.id, bundleId: calcEnt.bundleId)
          if engine.knownMinWidth(for: calcEnt) != 0 {
            return "BUG-090 regression: resetCapabilities did not clear knownMinWidth"
          }
        }

        // 3. Rich tooltip formatter & structural wiring checks
        let tip = StageViewMath.ribbonPillTooltip(name: "Blender", windowBadge: "Scene.blend", windowTitle: "Scene.blend — Blender", capabilityBadge: "最小宽 920pt")
        if !tip.contains("Blender") || !tip.contains("Scene.blend") || !tip.contains("最小宽 920pt") {
          return "ribbonPillTooltip dropped rich metadata: \(tip)"
        }
        if !stageViewsSrc.contains("resetWindowCapabilities") || !stageViewsSrc.contains("returnSingleBorrowedWindow") || !stageViewsSrc.contains(".contextMenu") {
          return "StageViews.swift missing BUG-090 per-pill contextMenu (resetWindowCapabilities / returnSingleBorrowedWindow)"
        }
        if perimSrc.contains("clearKnownMinWidths()") {
          return "BUG-091 regression: PerimeterStageController still calls destructive clearKnownMinWidths() on display change!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-092 (Active-Column Top-Bar 2pt Indicator & 6pt Gutter Focus Rim Geometry)

  private static func propBug092_FocusRimAndTopBarActiveIndicatorGeometry() {
    PBT.forAll(
      "PROP-BUG-092",
      "StageViewMath.activeColumnIndicatorSegment & gutterFocusSpecs align strictly to active well and stay inside 6pt gutter without intruding into neighbor windows",
      iterations: 300,
      generate: { rng -> (CGFloat, Int, Int) in
        let slotW = rng.nextCGFloat(in: 720...3840).rounded()
        let cols = rng.nextInt(in: 1...3)
        let activeIdx = rng.nextInt(in: 0...(cols - 1))
        return (slotW, cols, activeIdx)
      },
      property: { triple in
        let (slotW, cols, activeIdx) = triple
        let slot = CGRect(x: 0, y: 40, width: slotW, height: 800)
        let wells = StageLayout.ribbonColumns(in: slot, count: cols)
        guard wells.count == cols else { return "failed to build \(cols) columns in \(slotW)" }
        let ids = (0..<cols).map { "col-\($0)" }
        let activeId = ids[activeIdx]

        // 1. Top-bar 2pt active indicator strictly matches active well [minX, maxX] inside [0, slotW]
        guard let seg = StageViewMath.activeColumnIndicatorSegment(
          wells: wells, wellEntityIds: ids, activeEntityId: activeId, topBarWidth: Double(slotW)
        ) else {
          return "activeColumnIndicatorSegment returned nil for valid active well \(activeIdx)"
        }
        let w = wells[activeIdx]
        if abs(seg.minX - w.minX) > 1e-6 || abs(seg.maxX - w.maxX) > 1e-6 || abs(seg.height - 2.0) > 1e-6 {
          return "indicator \(seg) misaligned with active well \(w)"
        }
        if seg.minX < 0 || seg.maxX > slotW + 1e-6 {
          return "indicator \(seg) escaped topBarWidth \(slotW)"
        }

        // 2. Gutter focus specs strictly inside [well[i].maxX, well[i+1].minX], never intruding into neighbor window!
        let specs = StageViewMath.gutterFocusSpecs(wells: wells, wellEntityIds: ids, activeEntityId: activeId)
        if specs.count != max(0, cols - 1) {
          return "gutterFocusSpecs count \(specs.count) != \(max(0, cols - 1))"
        }
        for (i, sp) in specs.enumerated() {
          let gStart = Double(wells[i].maxX), gEnd = Double(wells[i + 1].minX)
          if sp.hairlineX < gStart - 1e-6 || sp.hairlineX > gEnd + 1e-6 {
            return "hairlineX \(sp.hairlineX) escaped gutter [\(gStart)..\(gEnd)]"
          }
          if let rim = sp.activeRimRect {
            if Double(rim.minX) < gStart - 1e-6 || Double(rim.maxX) > gEnd + 1e-6 {
              return "activeRimRect \(rim) intruded into adjacent window outside gutter [\(gStart)..\(gEnd)]!"
            }
            if rim.width > 2.0 + 1e-6 {
              return "activeRimRect width \(rim.width) > 2pt!"
            }
          } else if activeIdx == i || activeIdx == i + 1 {
            return "missing activeRimRect in gutter \(i) adjacent to active column \(activeIdx)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-093 / PROP-BUG-094 (MainActor De-Churn, DebugHarness Telemetry Contract & verify_stage.py Round 3 Gates)

  private static func propBug093_094_MainActorDeChurnAndDebugHarnessTelemetryContract() {
    PBT.forAll(
      "PROP-BUG-093-094",
      "MissionStore+Stage removes main-thread switch churn, DebugHarness preserves all 12 triggers + exports Round 3 telemetry & verify_stage.py checks 6pt gutter + auto-adoption",
      iterations: 1,
      generate: { _ in 0 },
      property: { _ in
        let stageStoreSrc = readRepoFile("macos-app/Sources/MissionStore+Stage.swift")
        let harnessSrc = readRepoFile("macos-app/Sources/DebugHarness.swift")
        let verifySrc = readRepoFile("scripts/verify_stage.py")

        // BUG-093: precomputedFit reuse + debounced background focusUsage save
        if !stageStoreSrc.contains("precomputedFit: fitted") || !stageStoreSrc.contains("focusUsageSaveDebounceSeconds") {
          return "BUG-093 regression in MissionStore+Stage.swift: missing precomputedFit or debounced focusUsage save"
        }

        // BUG-094: ALL 12 original /tmp/macstage-* triggers preserved + new macstage-reset-cap & macstage-return-one
        let requiredTriggers = [
          "macstage-switch-stage", "macstage-switch-focus", "macstage-switch-ribbon", "macstage-switch-spatial",
          "macstage-ribbon-reorder", "macstage-set-ribbon-cols", "macstage-ribbon-pin", "macstage-ribbon-scroll",
          "macstage-toggle-ribbon", "macstage-select-entity", "macstage-spatial-peek", "macstage-dump-request",
          "macstage-reset-cap", "macstage-return-one",
        ]
        for trig in requiredTriggers where !harnessSrc.contains("\"\(trig)\"") {
          return "DebugHarness.swift missing required trigger `\(trig)`"
        }

        // BUG-094: All Round 3 telemetry fields exported in /tmp/macstage-verify-state.json
        let requiredTelemetry = [
          "\"columnGap\"", "\"drawerGap\"", "\"lastSwitchLatencyMs\"", "\"autoAdoptedCount\"",
          "\"persistedCapabilityCount\"", "\"activeColumnIndex\"", "\"lastAdoptedEntityId\"",
          "\"topBarModeSwitchInRightGroup\"", "\"capabilityBadgesByEntityId\"",
        ]
        for key in requiredTelemetry where !harnessSrc.contains(key) {
          return "DebugHarness.swift missing Round 3 telemetry key \(key)"
        }

        // BUG-094: verify_stage.py enforces 6pt gutter (>=4pt tolerance), 4pt drawer gap, 44pt topbar & auto-adoption
        let requiredVerifyTokens = [
          "VALID_TOP_BAR_HEIGHTS = {44}",
          "EXPECTED_COLUMN_GAP_PT = 6",
          "MIN_VISUAL_COLUMN_GAP_PT = 4",
          "EXPECTED_DRAWER_GAP_PT = 4",
          "verify_external_launch_auto_adoption",
          "lastSwitchLatencyMs",
        ]
        for tok in requiredVerifyTokens where !verifySrc.contains(tok) {
          return "scripts/verify_stage.py missing Round 3 live verification gate `\(tok)`"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-096 ([访达|下载] Folder Utility Pill & Workspace-Dock Unclipped Capsule Budgets Across [660..5120]pt)

  @MainActor
  private static func propBug096_UnclippedModeSwitchAndDockCapsuleBudgets() {
    let palette = StagePalette(theme: .dusk)
    func measureFolderUtilityPill(tier0: Bool) -> CGSize {
      let utilSeg: (String, String, Bool) -> AnyView = { title, icon, active in
        AnyView(
          HStack(spacing: 2.5) {
            Image(systemName: icon).font(.system(size: 10.5, weight: active ? .semibold : .medium))
            if !tier0 { Text(title) }
          }
          .stagePill(
            fg: active ? palette.onAccent : palette.textPrimary,
            bg: active ? palette.accent : .clear,
            size: 10.5,
            weight: active ? .semibold : .medium,
            hPad: tier0 ? 8 : 5,
            vPad: 4
          )
          .lineLimit(1)
          .fixedSize(horizontal: true, vertical: false)
        )
      }
      let view = HStack(spacing: 1.5) {
        Button {} label: { utilSeg("访达", "folder", false) }.buttonStyle(.plain)
        Rectangle().fill(palette.rimBorder.opacity(0.6)).frame(width: 0.75, height: 14)
        Button {} label: { utilSeg("下载", "arrow.down.circle", true) }.buttonStyle(.plain)
      }
      .padding(2)
      .stageCapsule(palette: palette, material: true)
      let hv = NSHostingView(rootView: view)
      hv.layoutSubtreeIfNeeded()
      return hv.fittingSize
    }

    let fitCompact = measureFolderUtilityPill(tier0: true)
    let fitStandard = measureFolderUtilityPill(tier0: false)
    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")

    struct ModeBudgetCase: CustomStringConvertible {
      let width: Double
      let isStage: Bool
      let isOneCol: Bool
      let showQuota: Bool
      let showMarquee: Bool
      let hasMultiDisplay: Bool
      var description: String { "w=\(width) stage=\(isStage) 1c=\(isOneCol) sq=\(showQuota) sm=\(showMarquee) md=\(hasMultiDisplay)" }
    }

    let seeds: [ModeBudgetCase] = [
      ModeBudgetCase(width: 660, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, hasMultiDisplay: true),
      ModeBudgetCase(width: 819, isStage: false, isOneCol: true, showQuota: true, showMarquee: true, hasMultiDisplay: true),
      ModeBudgetCase(width: 820, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, hasMultiDisplay: true),
      ModeBudgetCase(width: 1120, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, hasMultiDisplay: true),
      ModeBudgetCase(width: 1440, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, hasMultiDisplay: false),
      ModeBudgetCase(width: 1440, isStage: true, isOneCol: false, showQuota: true, showMarquee: true, hasMultiDisplay: true),
      ModeBudgetCase(width: 1440, isStage: false, isOneCol: true, showQuota: true, showMarquee: true, hasMultiDisplay: true),
      ModeBudgetCase(width: 2560, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, hasMultiDisplay: true),
    ]

    PBT.forAll(
      "PROP-BUG-096",
      "TopBarPartition allocates unclipped [访达|下载] utilityWidth (>=96pt standard / >=88pt compact, >= real NSHostingView fittingSize) & workspaceDockWidth with zero ellipsis or border slice",
      iterations: 300,
      adversarialSeeds: seeds,
      generate: { rng in
        ModeBudgetCase(
          width: rng.choose([660, 720, 819, 820, 1024, 1120, 1280, 1380, 1440, 1512, 1640, 1920, 2560, 5120, rng.nextDouble(in: 660...5120)]),
          isStage: rng.nextBool(), isOneCol: rng.nextBool(),
          showQuota: rng.nextBool(), showMarquee: rng.nextBool(),
          hasMultiDisplay: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [ModeBudgetCase] = []
        if c.width > 660 {
          out.append(ModeBudgetCase(width: max(660, (c.width * 0.5).rounded()), isStage: c.isStage, isOneCol: c.isOneCol, showQuota: c.showQuota, showMarquee: c.showMarquee, hasMultiDisplay: c.hasMultiDisplay))
        }
        return out
      },
      property: { c in
        let p = StageViewMath.topBarPartition(
          totalWidth: c.width, isStage: c.isStage, isOneCol: c.isOneCol,
          showQuota: c.showQuota, showMarquee: c.showMarquee,
          quotaIsEmpty: false, hasMultiDisplay: c.hasMultiDisplay
        )
        if !p.utilityInRightGroup {
          return "BUG-096 regression: utilityInRightGroup == false at W=\(c.width)"
        }
        // 1. Standard widths (>=820pt) MUST give >= 96pt (102pt); compact [660, 820) MUST give >= 88pt!
        if c.width >= 820 {
          if p.utilityWidth < 96.0 {
            return "BUG-096 regression: utilityWidth=\(p.utilityWidth) < 96pt at W=\(c.width) (truncates '[访达|下载]')"
          }
          if Double(fitStandard.width) > p.utilityWidth {
            return "BUG-096 regression: real NSHostingView [访达|下载] width=\(fitStandard.width) exceeds utilityWidth=\(p.utilityWidth) at W=\(c.width)"
          }
        } else if c.width >= 660 {
          if p.utilityWidth < 88.0 {
            return "BUG-096 regression: compact utilityWidth=\(p.utilityWidth) < 88pt at W=\(c.width)"
          }
          if Double(fitCompact.width) > p.utilityWidth {
            return "BUG-096 regression: real compact NSHostingView [访达|下载] width=\(fitCompact.width) exceeds utilityWidth=\(p.utilityWidth) at W=\(c.width)"
          }
        }
        // 2. Vertical fitting height must stay strictly inside 42pt outer frame (zero vertical border slice)
        if fitCompact.height > 42.0 || fitStandard.height > 42.0 {
          return "utility pill capsule height (\(fitCompact.height), \(fitStandard.height)) exceeds 42pt frame!"
        }
        // 3. WorkspaceDock must preserve unclipped slack (incl. multi-display icon) AND never overflow screen
        let minDock = (p.tier == 0 ? 166.0 : (p.tier == 1 ? 206.0 : (p.tier == 2 ? 252.0 : 306.0))) + (c.hasMultiDisplay ? (p.tier == 0 ? 24.0 : 26.0) : 0.0)
        if c.width >= 660 && p.workspaceDockWidth < minDock - 1e-6 {
          return "workspaceDockWidth=\(p.workspaceDockWidth) < required \(minDock) at W=\(c.width)"
        }
        if p.rightGroupMaxX > p.totalWidth + 1e-6 || p.leftInfoMaxX > p.feedX + 1e-6 || p.feedMaxX > p.rightGroupX + 1e-6 {
          return "widened utility/dock caused TopBarPartition horizontal overflow at W=\(c.width): \(p)"
        }
        if !headerSrc.contains(".fixedSize(horizontal: true, vertical: false)")
            || !headerSrc.contains("openFinderFolder")
            || !headerSrc.contains("DownloadsPopoverView") {
          return "BUG-096 regression: AmbientHeaderView missing unclipped [访达|下载] folderUtilityPill or .fixedSize(horizontal: true, vertical: false)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-097 (1440pt Unclipped Contextual Controls, Wide-Screen Inline Composer Threshold & Vertical Clearance)

  @MainActor
  private static func propBug097_1440ptUnclippedContextControlsAndComposerVerticalClearance() {
    let palette = StagePalette(theme: .dusk)
    let store = MissionStore()
    let sampleEnt = StageEntity(
      id: "app-chrome", baseId: "app-chrome", pid: 4242, name: "Google Chrome", kind: .desktopApp,
      bundleId: "com.google.Chrome", appPath: nil, cliCommand: nil, cwd: nil, modeLabel: "桌面应用",
      windowId: 101, windowTitle: "Stage", windowBounds: nil, windowBadge: nil, windowCount: 1,
      isActive: true, lastActiveAt: 0, isRunning: true, isStreaming: false, unreadCount: 0, summary: "", activeSubId: ""
    )

    // Measure REAL SwiftUI 1-col contextual cluster at 1440pt ([paperplane 24] + [收起中转篮] + [前置原窗口 24] + [采集访达])
    let ctx1440View = HStack(spacing: 5) {
      Image(systemName: "paperplane.fill")
        .font(.system(size: 10, weight: .semibold)).foregroundColor(palette.accent)
        .stageIconCircle(palette: palette, size: 24, fill: palette.cardElevatedBg, border: true)
      Label("收起中转篮", systemImage: "sidebar.right")
        .font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.accent)
        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7.5).padding(.vertical, 4.5)
        .stageCapsule(palette: palette, fill: palette.accentSoft)
      Image(systemName: "arrow.up.forward.app")
        .font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textSecondary)
        .stageIconCircle(palette: palette, size: 24, fill: palette.cardElevatedBg, border: true)
      Label("采集访达", systemImage: "doc.viewfinder")
        .font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.textPrimary)
        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7.5).padding(.vertical, 4.5)
        .stageCapsule(palette: palette)
    }
    let ctxHV = NSHostingView(rootView: ctx1440View)
    ctxHV.layoutSubtreeIfNeeded()
    let ctx1440Fit = ctxHV.fittingSize

    // Measure REAL inline FloatingHUDComposer vertical height inside 42pt frame
    let compView = FloatingHUDComposer(entity: sampleEnt, compact: true, shortPlaceholder: true)
      .environmentObject(store)
      .frame(width: 220)
    let compHV = NSHostingView(rootView: compView)
    compHV.layoutSubtreeIfNeeded()
    let compFit = compHV.fittingSize

    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")

    struct ComposerCtxCase: CustomStringConvertible {
      let width: Double
      let isStage: Bool
      let isOneCol: Bool
      let hasMultiDisplay: Bool
      var description: String { "w=\(width) stage=\(isStage) 1c=\(isOneCol) md=\(hasMultiDisplay)" }
    }

    let seeds: [ComposerCtxCase] = [
      ComposerCtxCase(width: 1380, isStage: true, isOneCol: true, hasMultiDisplay: false),
      ComposerCtxCase(width: 1440, isStage: true, isOneCol: true, hasMultiDisplay: false),
      ComposerCtxCase(width: 1440, isStage: true, isOneCol: true, hasMultiDisplay: true),
      ComposerCtxCase(width: 1440, isStage: true, isOneCol: false, hasMultiDisplay: false),
      ComposerCtxCase(width: 1512, isStage: true, isOneCol: true, hasMultiDisplay: false),
      ComposerCtxCase(width: 1639, isStage: true, isOneCol: true, hasMultiDisplay: false),
      ComposerCtxCase(width: 1640, isStage: true, isOneCol: true, hasMultiDisplay: false),
      ComposerCtxCase(width: 1640, isStage: true, isOneCol: false, hasMultiDisplay: true),
      ComposerCtxCase(width: 2560, isStage: true, isOneCol: true, hasMultiDisplay: true),
      ComposerCtxCase(width: 1640, isStage: false, isOneCol: true, hasMultiDisplay: false),
    ]

    PBT.forAll(
      "PROP-BUG-097",
      "1440pt 1-col contextual actions fit real NSHostingView unclipped (no '收起中...'), inline composer activates only at >=1640pt (>=220pt) with Capsule clip & 42pt vertical clearance",
      iterations: 250,
      adversarialSeeds: seeds,
      generate: { rng in
        ComposerCtxCase(
          width: rng.choose([1120, 1280, 1380, 1440, 1512, 1639, 1640, 1728, 1920, 2560, 5120, rng.nextDouble(in: 1120...5120)]),
          isStage: rng.nextBool(), isOneCol: rng.nextBool(), hasMultiDisplay: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [ComposerCtxCase] = []
        if c.width > 1440 {
          out.append(ComposerCtxCase(width: 1440, isStage: c.isStage, isOneCol: c.isOneCol, hasMultiDisplay: c.hasMultiDisplay))
        }
        return out
      },
      property: { c in
        let p = StageViewMath.topBarPartition(
          totalWidth: c.width, isStage: c.isStage, isOneCol: c.isOneCol,
          showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: c.hasMultiDisplay
        )
        // 1. Inline composer MUST stay folded (< 1640pt, incl. 1440pt MacBook Retina!) and open roomy >= 220pt at >= 1640pt in Stage mode
        if c.width < 1640.0 || !c.isStage {
          if p.composerWidth != 0 {
            return "BUG-097 regression: inline composerWidth=\(p.composerWidth) activated prematurely at W=\(c.width), isStage=\(c.isStage)"
          }
        } else {
          if p.composerWidth < 220.0 {
            return "BUG-097 regression: wide-screen inline composerWidth=\(p.composerWidth) < 220pt at W=\(c.width)"
          }
        }
        // 2. At >= 1380pt in 1-col Stage, contextualActionsWidth MUST exceed real measured NSHostingView width of [paperplane + 收起中转篮 + 前置 + 采集访达]!
        if c.isStage && c.isOneCol && c.width >= 1380.0 && p.composerWidth == 0 {
          if Double(ctx1440Fit.width) > p.contextualActionsWidth {
            return "BUG-097 regression: real 1-col contextual actions width=\(ctx1440Fit.width) exceeds contextualActionsWidth=\(p.contextualActionsWidth) at W=\(c.width) (truncates '收起中转篮'!)"
          }
        }
        // 3. At 1440pt single-display 1-col Stage, freeing composer MUST leave generous >= 580pt center feed for Quota + Marquee!
        if c.isStage && c.isOneCol && !c.hasMultiDisplay && abs(c.width - 1440.0) < 1e-6 {
          if p.feedWidth < 580.0 {
            return "BUG-097 regression: 1440pt 1-col center feedWidth=\(p.feedWidth) < 580pt"
          }
        }
        // 4. Vertical clearance: contextual pills & FloatingHUDComposer must fit inside 42pt frame height with zero top/bottom chop!
        if ctx1440Fit.height > 42.0 {
          return "1-col contextual cluster height=\(ctx1440Fit.height) exceeds 42pt vertical budget"
        }
        if compFit.height > 42.0 {
          return "BUG-097 regression: FloatingHUDComposer height=\(compFit.height) exceeds 42pt vertical budget (would clip flat top/bottom!)"
        }
        // 5. Structural guards on AmbientHeaderView: 42pt vertical cluster frames + Capsule clip on FloatingHUDComposer
        if !headerSrc.contains("height: 42, alignment: .trailing)") || !headerSrc.contains("height: 42, alignment: .center)") {
          return "BUG-097 regression: AmbientHeaderView right clusters missing 42pt vertical clearance"
        }
        if !headerSrc.contains(".clipShape(Capsule())") {
          return "BUG-097 regression: AmbientHeaderView inline FloatingHUDComposer missing .clipShape(Capsule())"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-098 (External Cold-Launch Manageable-Window Selection Over L0 Popovers & Stepped 2.5s Cold-Launch Retries)

  private struct ForegroundCGWindowCase: CustomStringConvertible {
    let candidates: [(wid: Int, rect: CGRect)]
    let belongsToTiledApp: Bool
    let mainWindowIds: Set<Int>
    let stageBounds: CGRect
    var description: String {
      let cs = candidates.map { "w\($0.wid)(\(Int($0.rect.width.isFinite ? $0.rect.width : -1))x\(Int($0.rect.height.isFinite ? $0.rect.height : -1)))" }.joined(separator: ",")
      return "tiled=\(belongsToTiledApp) main=\(mainWindowIds.sorted()) cands=[\(cs)]"
    }
  }

  private static func propBug098_ForegroundManageableWindowPreferenceAndColdLaunchRetries() {
    let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)
    // Exact live macOS 27.0.1 Calculator witness (#180):
    // untitled 328x101 L0 tooltip/popover sits in front of real 230x408 AXStandardWindow!
    let macOS27CalcWitness = ForegroundCGWindowCase(
      candidates: [
        (wid: 18529, rect: CGRect(x: 510, y: 141, width: 328, height: 101)),
        (wid: 18524, rect: CGRect(x: 470, y: 234, width: 230, height: 408)),
      ],
      belongsToTiledApp: false, mainWindowIds: [], stageBounds: stage
    )
    // Multi-display external launch: small popover + secondary-screen window + stage-screen window
    let multiDisplayWitness = ForegroundCGWindowCase(
      candidates: [
        (wid: 10, rect: CGRect(x: 200, y: 100, width: 200, height: 60)),
        (wid: 11, rect: CGRect(x: 1600, y: 100, width: 800, height: 600)),
        (wid: 12, rect: CGRect(x: 300, y: 120, width: 640, height: 480)),
      ],
      belongsToTiledApp: false, mainWindowIds: [], stageBounds: stage
    )
    // Already-tiled app with real child dialog (260x140) above main window -> preserve child popup!
    let tiledWithPopupWitness = ForegroundCGWindowCase(
      candidates: [
        (wid: 20, rect: CGRect(x: 400, y: 200, width: 328, height: 40)),  // tiny strip (<120x80) -> skip
        (wid: 21, rect: CGRect(x: 420, y: 220, width: 260, height: 140)), // real child dialog (>=120x80) -> pick!
        (wid: 22, rect: CGRect(x: 0, y: 74, width: 1170, height: 726)),   // tiled main window
      ],
      belongsToTiledApp: true, mainWindowIds: [22], stageBounds: stage
    )
    // Adversarial NaN/Inf/tiny/zero-wid candidates
    let adversarialBad = ForegroundCGWindowCase(
      candidates: [
        (wid: 0, rect: CGRect(x: 100, y: 100, width: 800, height: 600)),
        (wid: 30, rect: CGRect(x: CGFloat.nan, y: 100, width: 800, height: 600)),
        (wid: 31, rect: CGRect(x: 100, y: 100, width: 40, height: 15)),
        (wid: 32, rect: CGRect(x: 100, y: 100, width: 328, height: 101)),
      ],
      belongsToTiledApp: false, mainWindowIds: [], stageBounds: stage
    )

    let seeds = [macOS27CalcWitness, multiDisplayWitness, tiledWithPopupWitness, adversarialBad]
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let stageStoreSrc = readRepoFile("macos-app/Sources/MissionStore+Stage.swift")

    PBT.forAll(
      "PROP-BUG-098",
      "selectForegroundCGWindow prefers manageable on-stage windows over macOS 27 L0 popovers (Calculator 328x101 + 230x408) & stepped cold-launch retries cover >=2.0s without resetting backoff",
      iterations: 350,
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 0...8)
        var cands: [(wid: Int, rect: CGRect)] = []
        var mains: Set<Int> = []
        for i in 0..<n {
          let wid = rng.nextInt(in: 0...8) == 0 ? 0 : (100 + i)
          let rect: CGRect
          switch rng.nextInt(in: 0...5) {
          case 0: // sub-manageable popover/tooltip (like Calculator 328x101)
            rect = CGRect(x: rng.nextCGFloat(in: 0...1000).rounded(), y: rng.nextCGFloat(in: 50...600).rounded(),
                          width: rng.choose([80, 140, 260, 328]), height: rng.choose([30, 60, 95, 101]))
          case 1: // manageable on-stage window (like Calculator 230x408 or Settings 715x680)
            rect = CGRect(x: rng.nextCGFloat(in: 0...900).rounded(), y: rng.nextCGFloat(in: 40...400).rounded(),
                          width: rng.choose([160, 230, 540, 715, 1170]), height: rng.choose([110, 322, 408, 680, 726]))
            if rng.nextBool() { mains.insert(wid) }
          case 2: // manageable off-stage secondary display window
            rect = CGRect(x: 1600 + rng.nextCGFloat(in: 0...400).rounded(), y: 80, width: 800, height: 600)
          case 3: // tiny ghost (<60x20)
            rect = CGRect(x: 100, y: 100, width: rng.choose([1, 30, 59]), height: rng.choose([1, 10, 19]))
          case 4: // adversarial non-finite
            rect = CGRect(x: CGFloat.nan, y: 0, width: 500, height: 400)
          default: // real popup (>=120x80)
            rect = CGRect(x: 200, y: 200, width: rng.choose([120, 260, 380]), height: rng.choose([80, 100, 150]))
          }
          cands.append((wid: wid, rect: rect))
        }
        return ForegroundCGWindowCase(candidates: cands, belongsToTiledApp: rng.nextBool(), mainWindowIds: mains, stageBounds: stage)
      },
      shrink: { c in
        PBTShrink.array(c.candidates).map {
          ForegroundCGWindowCase(candidates: $0, belongsToTiledApp: c.belongsToTiledApp, mainWindowIds: c.mainWindowIds, stageBounds: c.stageBounds)
        }
      },
      property: { c in
        let picked = PerimeterStageController.selectForegroundCGWindow(
          candidates: c.candidates, belongsToTiledApp: c.belongsToTiledApp,
          mainWindowIds: c.mainWindowIds, stageBounds: c.stageBounds
        )
        let valid = c.candidates.filter { $0.wid > 0 && StageLayout.isFiniteRect($0.rect) && $0.rect.width >= 60 && $0.rect.height >= 20 }
        if valid.isEmpty {
          if picked != nil { return "selectForegroundCGWindow returned \(picked!) despite zero valid candidates" }
        } else {
          guard let p = picked else { return "selectForegroundCGWindow returned nil despite \(valid.count) valid candidates" }
          if !valid.contains(where: { $0.wid == p.wid && $0.rect == p.rect }) {
            return "picked window \(p) was not in valid candidate list"
          }
          if !c.belongsToTiledApp {
            let manageable = valid.filter { StageLayout.isManageableWindowSize(width: $0.rect.width, height: $0.rect.height) }
            if !manageable.isEmpty {
              // MUST NEVER return a sub-manageable popover when ANY manageable window exists!
              if !StageLayout.isManageableWindowSize(width: p.rect.width, height: p.rect.height) {
                return "BUG-098 regression: sub-manageable popover \(p) shadowed manageable window(s) \(manageable)!"
              }
              // Prefer an on-stage manageable window whenever one exists!
              let onStage = manageable.filter { StageLayout.isForeignWindowInStage(windowRect: $0.rect, stageBounds: c.stageBounds) }
              if !onStage.isEmpty && !StageLayout.isForeignWindowInStage(windowRect: p.rect, stageBounds: c.stageBounds) {
                return "BUG-098 regression: picked off-stage window \(p) instead of on-stage manageable window \(onStage[0])"
              }
            }
          } else {
            let real = valid.filter { c.mainWindowIds.contains($0.wid) || ($0.rect.width >= WindowCapabilities.minPopupWidth && $0.rect.height >= WindowCapabilities.minPopupHeight) }
            if !real.isEmpty {
              let isReal = c.mainWindowIds.contains(p.wid) || (p.rect.width >= WindowCapabilities.minPopupWidth && p.rect.height >= WindowCapabilities.minPopupHeight)
              if !isReal { return "belongsToTiledApp picked sub-popup strip \(p) instead of real popup/main \(real[0])" }
            }
          }
        }

        // End-to-end witness check: macOS 27 Calculator (328x101 popover + 230x408 main) -> selects 18524 -> auto-adopts!
        if c.candidates.count == 2 && c.candidates[0].wid == 18529 && c.candidates[1].wid == 18524 && !c.belongsToTiledApp {
          guard let sel = picked, sel.wid == 18524 else {
            return "macOS 27 Calculator witness did not pick main window 18524 (got \(String(describing: picked)))"
          }
          let role = classifyWindowRole(isMainCandidate: true, hasOwner: false, isDialogOrFloating: false, isSheet: false, rect: sel.rect, parentRect: nil)
          let dec = classifyForegroundActivation(ForegroundActivationInput(
            frontPid: 777, frontBundleId: "com.apple.calculator",
            isOwnApp: false, isRegularActivationPolicy: true, isTransientSystemOverlay: false,
            hasBlockingModal: false, isInProgrammaticGraceWindow: false, isWithinAntiThrashCooldown: false,
            isOnStageDisplay: StageLayout.isForeignWindowInStage(windowRect: sel.rect, stageBounds: stage),
            belongsToTiledApp: false, windowRole: role, frontWindowId: sel.wid,
            matchedEntityId: nil, isVisibleInCurrentRibbon: false
          ))
          if dec != .adoptNewOrExternalApp(entityId: nil, pid: 777, bundleId: "com.apple.calculator") {
            return "macOS 27 Calculator end-to-end adoption returned \(dec) instead of .adoptNewOrExternalApp!"
          }
        }

        // 98-B stepped cold-launch retry schedule invariants
        let retries = StageTiming.coldLaunchRetryDelaysSeconds
        let launchChecks = StageTiming.externalLaunchCheckDelaysSeconds
        if retries.count < 5 || retries.first != 0.0 || retries.contains(where: { !$0.isFinite || $0 < 0 }) {
          return "BUG-098-B regression: invalid coldLaunchRetryDelaysSeconds=\(retries)"
        }
        let totalRetrySec = retries.reduce(0, +)
        if totalRetrySec < 2.0 || totalRetrySec > 5.0 {
          return "BUG-098-B regression: coldLaunchRetryDelaysSeconds total=\(totalRetrySec)s outside [2.0, 5.0]s"
        }
        if launchChecks.count < 2 || launchChecks.contains(where: { !$0.isFinite || $0 <= 0 }) {
          return "BUG-098-B regression: invalid externalLaunchCheckDelaysSeconds=\(launchChecks)"
        }
        if !perimSrc.contains("selectForegroundCGWindow(") || !perimSrc.contains("externalLaunchCheckDelaysSeconds") {
          return "BUG-098 regression: PerimeterStageController missing selectForegroundCGWindow or externalLaunchCheckDelaysSeconds wiring"
        }
        if !stageStoreSrc.contains("coldLaunchRetryDelaysSeconds") || !stageStoreSrc.contains("coldLaunchAdoptPid") {
          return "BUG-098-B regression: MissionStore+Stage missing stepped coldLaunchRetryDelaysSeconds or in-flight coldLaunchAdoptPid dedup"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-099 (Tight 1.5pt Fast-Skip Guard, In-Flight Programmatic Grace & Verify Chrome Settling)

  private struct Bug099Case: CustomStringConvertible {
    let tx: CGFloat
    let ty: CGFloat
    let tw: CGFloat
    let th: CGFloat
    let dx: CGFloat
    let dy: CGFloat
    let dw: CGFloat
    let dh: CGFloat
    let tolW: CGFloat
    let tolH: CGFloat
    let lastSwitchAt: CFAbsoluteTime
    let elapsed: Double
    let graceSeconds: TimeInterval
    let isTilingInFlight: Bool
    var description: String {
      "posDelta=(\(dx),\(dy)) szDelta=(\(dw),\(dh)) last=\(lastSwitchAt) dt=\(elapsed) grace=\(graceSeconds) inFlight=\(isTilingInFlight)"
    }
  }

  private static func propBug099_TightFastSkipInFlightGraceAndChromeSettled() {
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")
    let engSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let verifyPySrc = readRepoFile("scripts/verify_stage.py")

    let seeds: [Bug099Case] = [
      // Exact live macOS 27 witness (#188): B1b #8 Finder at x=720 vs target x=723 (3pt shift eroded 6pt gutter to 3pt) + A4 Chrome 1028ms > 850ms while Notes tiling is in-flight!
      Bug099Case(
        tx: 723, ty: 74, tw: 717, th: 727, dx: -3.0, dy: 0.0, dw: 0.0, dh: 0.0, tolW: 6, tolH: 6,
        lastSwitchAt: 1000.0, elapsed: 1.028, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: true
      ),
      // 1pt diagonal WindowServer rounding (hypot == sqrt(2) ~= 1.414 <= 1.5pt) must STILL fast-skip!
      Bug099Case(
        tx: 723, ty: 74, tw: 717, th: 727, dx: 1.0, dy: 1.0, dw: 0.0, dh: 0.0, tolW: 6, tolH: 6,
        lastSwitchAt: 1000.0, elapsed: 0.40, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: false
      ),
      // Just outside 1.5pt threshold (dx=1.51) must NOT fast-skip; expired grace with !inFlight allows genuine user adoption!
      Bug099Case(
        tx: 723, ty: 74, tw: 717, th: 727, dx: 1.51, dy: 0.0, dw: 0.0, dh: 0.0, tolW: 32, tolH: 32,
        lastSwitchAt: 1000.0, elapsed: 0.90, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: false
      ),
      // Clock skew / zero / NaN timestamps with inFlight=true vs inFlight=false
      Bug099Case(
        tx: 0, ty: 74, tw: 717, th: 727, dx: 2.0, dy: 0.0, dw: 0.0, dh: 0.0, tolW: .nan, tolH: -1,
        lastSwitchAt: 0.0, elapsed: -5.0, graceSeconds: .nan, isTilingInFlight: true
      ),
      Bug099Case(
        tx: 0, ty: 74, tw: 717, th: 727, dx: -2.0, dy: 1.0, dw: 0.0, dh: 0.0, tolW: 16, tolH: 16,
        lastSwitchAt: 1000.0, elapsed: -0.25, graceSeconds: 0.85, isTilingInFlight: false
      ),
    ]

    PBT.forAll(
      "PROP-BUG-099",
      "Tight 1.5pt fast-skip prevents 3pt gutter erosion (99a), in-flight programmatic grace blocks slow-activation boomerang adoption (99b) & verify_stage waits for chrome animateIn settle (99c)",
      iterations: 350,
      adversarialSeeds: seeds,
      generate: { rng in
        let dx: CGFloat = rng.nextInt(in: 0...4) == 0
          ? rng.choose([-3.0, -2.0, -1.51, -1.0, 0.0, 1.0, 1.51, 2.0, 3.0, .nan])
          : rng.nextCGFloat(in: -6.0...6.0)
        let dy: CGFloat = rng.nextInt(in: 0...4) == 0
          ? rng.choose([-3.0, -1.0, 0.0, 1.0, 3.0])
          : rng.nextCGFloat(in: -4.0...4.0)
        let dw: CGFloat = rng.nextInt(in: 0...2) == 0 ? 0.0 : rng.nextCGFloat(in: -12.0...12.0)
        let dh: CGFloat = rng.nextInt(in: 0...2) == 0 ? 0.0 : rng.nextCGFloat(in: -12.0...12.0)
        let lastAt: CFAbsoluteTime = rng.nextInt(in: 0...6) == 0
          ? rng.choose([0.0, -10.0, .nan, .infinity])
          : rng.nextDouble(in: 100.0...5000.0)
        let dt: Double = rng.nextInt(in: 0...5) == 0
          ? rng.choose([-1.0, 0.0, 0.4, 0.849, 0.85, 1.028, 3.0, .nan])
          : rng.nextDouble(in: -0.5...2.5)
        let grace: TimeInterval = rng.nextInt(in: 0...5) == 0
          ? rng.choose([0.0, -0.5, .nan, StageTiming.programmaticSwitchGraceSeconds])
          : rng.nextDouble(in: 0.1...2.0)
        return Bug099Case(
          tx: rng.nextCGFloat(in: 0...1440).rounded(),
          ty: rng.nextCGFloat(in: 44...400).rounded(),
          tw: rng.nextCGFloat(in: 320...1440).rounded(),
          th: rng.nextCGFloat(in: 300...900).rounded(),
          dx: dx, dy: dy, dw: dw, dh: dh,
          tolW: rng.choose([.nan, -1, 4, 6, 16, 32, 64]),
          tolH: rng.choose([.nan, 0, 6, 18, 32, 64]),
          lastSwitchAt: lastAt,
          elapsed: dt,
          graceSeconds: grace,
          isTilingInFlight: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [Bug099Case] = []
        if c.dx.isFinite && abs(c.dx) > 1.5 {
          out.append(Bug099Case(
            tx: c.tx, ty: c.ty, tw: c.tw, th: c.th, dx: c.dx > 0 ? 2.0 : -2.0, dy: 0, dw: 0, dh: 0,
            tolW: c.tolW, tolH: c.tolH, lastSwitchAt: c.lastSwitchAt, elapsed: c.elapsed,
            graceSeconds: c.graceSeconds, isTilingInFlight: c.isTilingInFlight
          ))
        }
        if c.dw != 0 || c.dh != 0 {
          out.append(Bug099Case(
            tx: c.tx, ty: c.ty, tw: c.tw, th: c.th, dx: c.dx, dy: c.dy, dw: 0, dh: 0,
            tolW: c.tolW, tolH: c.tolH, lastSwitchAt: c.lastSwitchAt, elapsed: c.elapsed,
            graceSeconds: c.graceSeconds, isTilingInFlight: c.isTilingInFlight
          ))
        }
        return out
      },
      property: { c in
        // 1. BUG-099a: fastSkipPositionTolerance == 1.5 (absorbs 1pt sqrt(2) rounding, NEVER skips 3pt shift!)
        if abs(AXWindowGateway.fastSkipPositionTolerance - 1.5) > 1e-9 {
          return "BUG-099a regression: AXWindowGateway.fastSkipPositionTolerance=\(AXWindowGateway.fastSkipPositionTolerance) != 1.5"
        }
        // Exact B1b #8 witness: Finder at x=720 vs target x=723 (3pt shift) MUST NOT fast-skip!
        if AXWindowGateway.isWithinFastSkipTolerance(
          knownPos: CGPoint(x: 720, y: 74), knownSize: CGSize(width: 717, height: 727),
          targetPos: CGPoint(x: 723, y: 74), targetSize: CGSize(width: 717, height: 727),
          toleranceW: 6, toleranceH: 6
        ) {
          return "BUG-099a witness regression: 3pt shift (720 -> 723) was fast-skipped, collapsing 6pt gutter to 3pt!"
        }
        // 1pt diagonal WindowServer rounding (hypot == sqrt(2) <= 1.5) MUST STILL fast-skip!
        if !AXWindowGateway.isWithinFastSkipTolerance(
          knownPos: CGPoint(x: 724, y: 75), knownSize: CGSize(width: 717, height: 727),
          targetPos: CGPoint(x: 723, y: 74), targetSize: CGSize(width: 717, height: 727),
          toleranceW: 6, toleranceH: 6
        ) {
          return "BUG-099a regression: 1pt diagonal WindowServer rounding (sqrt(2) <= 1.5pt) lost fast-skip!"
        }

        let tPos = CGPoint(x: c.tx, y: c.ty)
        let tSize = CGSize(width: c.tw, height: c.th)
        let kPos = CGPoint(x: c.tx + c.dx, y: c.ty + c.dy)
        let kSize = CGSize(width: c.tw + c.dw, height: c.th + c.dh)
        let skipped = AXWindowGateway.isWithinFastSkipTolerance(
          knownPos: kPos, knownSize: kSize, targetPos: tPos, targetSize: tSize,
          toleranceW: c.tolW, toleranceH: c.tolH
        )
        let allFinite = kPos.x.isFinite && kPos.y.isFinite && kSize.width.isFinite && kSize.height.isFinite
        if !allFinite && skipped {
          return "non-finite frame falsely fast-skipped: \(c)"
        }
        if allFinite {
          let dist = hypot(kPos.x - tPos.x, kPos.y - tPos.y)
          if dist > AXWindowGateway.fastSkipPositionTolerance + 1e-6 && skipped {
            return "BUG-099a regression: posDist=\(dist) > \(AXWindowGateway.fastSkipPositionTolerance) falsely fast-skipped (\(c))"
          }
          if dist <= AXWindowGateway.fastSkipPositionTolerance - 1e-6
              && abs(kSize.width - tSize.width) <= 3.0 - 1e-6
              && abs(kSize.height - tSize.height) <= 3.0 - 1e-6
              && !skipped {
            return "tight 1pt rounding case failed to fast-skip (\(c))"
          }
        }

        // 2. BUG-099b: In-flight programmatic tiling grace predicate + end-to-end boomerang prevention!
        let chromeLateGrace = PerimeterStageController.isInProgrammaticSwitchGrace(
          now: 1001.028, lastSwitchAt: 1000.0, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: true
        )
        if !chromeLateGrace {
          return "BUG-099b witness regression: slow Chrome activation (1028ms > 850ms) while Notes tiling is in-flight was NOT protected by grace!"
        }
        let chromeDecision = classifyForegroundActivation(ForegroundActivationInput(
          frontPid: 404, frontBundleId: "com.google.Chrome",
          isOwnApp: false, isRegularActivationPolicy: true, isTransientSystemOverlay: false,
          hasBlockingModal: false, isInProgrammaticGraceWindow: chromeLateGrace,
          isWithinAntiThrashCooldown: false, isOnStageDisplay: true,
          belongsToTiledApp: false, windowRole: .main, frontWindowId: 9001,
          matchedEntityId: "app-chrome", isVisibleInCurrentRibbon: false
        ))
        if chromeDecision != .ignoreNonManageable {
          return "BUG-099b witness regression: late Chrome activation boomerang-adopted over Notes (\(chromeDecision))!"
        }
        // Once tiling finishes AND post-completion grace elapses, genuine external launch MUST still auto-adopt!
        let afterGrace = PerimeterStageController.isInProgrammaticSwitchGrace(
          now: 1002.0 + StageTiming.programmaticSwitchGraceSeconds + 0.05,
          lastSwitchAt: 1002.0, graceSeconds: StageTiming.programmaticSwitchGraceSeconds, isTilingInFlight: false
        )
        if afterGrace {
          return "BUG-099b regression: programmatic grace never expired after completion + graceSeconds!"
        }
        let userDecision = classifyForegroundActivation(ForegroundActivationInput(
          frontPid: 505, frontBundleId: "com.apple.calculator",
          isOwnApp: false, isRegularActivationPolicy: true, isTransientSystemOverlay: false,
          hasBlockingModal: false, isInProgrammaticGraceWindow: afterGrace,
          isWithinAntiThrashCooldown: false, isOnStageDisplay: true,
          belongsToTiledApp: false, windowRole: .main, frontWindowId: 9002,
          matchedEntityId: nil, isVisibleInCurrentRibbon: false
        ))
        if userDecision != .adoptNewOrExternalApp(entityId: nil, pid: 505, bundleId: "com.apple.calculator") {
          return "BUG-099b regression: genuine external launch blocked after grace expiry (\(userDecision))!"
        }

        // Generalized randomized equivalence for isInProgrammaticSwitchGrace
        let now = c.lastSwitchAt + c.elapsed
        let gotGrace = PerimeterStageController.isInProgrammaticSwitchGrace(
          now: now, lastSwitchAt: c.lastSwitchAt, graceSeconds: c.graceSeconds, isTilingInFlight: c.isTilingInFlight
        )
        let expectGrace: Bool = {
          if c.isTilingInFlight { return true }
          guard now.isFinite, c.lastSwitchAt.isFinite, c.graceSeconds.isFinite,
                c.lastSwitchAt > 0, c.graceSeconds > 0 else { return false }
          let dt = now - c.lastSwitchAt
          return dt >= 0 && dt < c.graceSeconds
        }()
        if gotGrace != expectGrace {
          return "isInProgrammaticSwitchGrace mismatch: got \(gotGrace) != expected \(expectGrace) for \(c)"
        }

        // 3. Structural wiring checks across 99a / 99b / 99c
        if !gwSrc.contains("fastSkipPositionTolerance: CGFloat = 1.5") || !gwSrc.contains("> Self.fastSkipPositionTolerance") {
          return "BUG-099a regression: AXWindowGateway missing fastSkipPositionTolerance = 1.5 wiring"
        }
        if !engSrc.contains("var isTilingInFlight: Bool") || !engSrc.contains("inFlightTilingCount") || !engSrc.contains("<= 1.5") {
          return "BUG-099a/b regression: WindowTilingEngine missing isTilingInFlight counter or <= 1.5 Phase 1 fast-skip guard"
        }
        if !perimSrc.contains("isInProgrammaticSwitchGrace(")
            || !perimSrc.contains("store.tilingEngine.isTilingInFlight")
            || !perimSrc.contains("self.markProgrammaticSwitch()") {
          return "BUG-099b regression: PerimeterStageController missing isTilingInFlight grace or onComplete markProgrammaticSwitch()"
        }
        if !verifyPySrc.contains("def chrome_settled(") || !verifyPySrc.contains("chrome_settled(d,") {
          return "BUG-099c regression: scripts/verify_stage.py missing chrome_settled() animateIn settle guard"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-100 (Zero Colored App-Edge Lines + Smooth Borderless Focus Motion)

  private static func propBug100_BorderlessSmoothFocusMotionNoAppEdgeColorLines() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let winChromeSrc = readRepoFile("windows-app/src/ui/chrome.rs")

    PBT.forAll(
      "PROP-BUG-100",
      "Zero colored lines along app window edges; soft ambient top-bar spotlight & gliding bottom-rail glass capsule stay strictly bounded across all widths and column counts",
      iterations: 300,
      generate: { rng -> (CGFloat, Int, Int, Int, Int) in
        let slotW = rng.nextCGFloat(in: 660...3840).rounded()
        let cols = rng.nextInt(in: 1...3)
        let activeCol = rng.nextInt(in: 0...(cols - 1))
        let railCount = rng.nextInt(in: 1...16)
        let activeRail = rng.nextInt(in: 0...(railCount - 1))
        return (slotW, cols, activeCol, railCount, activeRail)
      },
      property: { tuple in
        let (slotW, cols, activeCol, railCount, activeRail) = tuple
        let slot = CGRect(x: 0, y: 40, width: slotW, height: 800)
        let wells = StageLayout.ribbonColumns(in: slot, count: cols)
        let ids = (0..<cols).map { "col-\($0)" }

        // 1. Top-bar borderless ambient spotlight stays strictly within [0, slotW] for all multi-column layouts
        if cols >= 2 {
          guard let seg = StageViewMath.activeColumnIndicatorSegment(
            wells: wells, wellEntityIds: ids, activeEntityId: ids[activeCol], topBarWidth: Double(slotW)
          ), seg.width > 0 else {
            return "activeColumnIndicatorSegment failed for cols=\(cols) activeCol=\(activeCol) slotW=\(slotW)"
          }
          let auraW = min(max(120.0, Double(seg.width) * 0.56), Double(seg.width))
          let auraX = Double(seg.minX) + (Double(seg.width) - auraW) * 0.5
          if auraX < -1e-6 || (auraX + auraW) > Double(slotW) + 1e-6 {
            return "ambient top-bar spotlight [\(auraX)..\(auraX + auraW)] escaped topBarWidth \(slotW)"
          }
        }

        // 2. Bottom-rail liquid gliding glass capsule stays strictly inside [0, trackW]
        let trackW = max(200.0, Double(slotW) - 240.0)
        let segW = trackW / Double(railCount)
        let pillX = Double(activeRail) * segW
        if pillX < -1e-6 || (pillX + segW) > trackW + 1e-6 {
          return "bottom-rail gliding pill [\(pillX)..\(pillX + segW)] escaped trackW \(trackW)"
        }

        // 3. Source guards: ZERO hard colored lines hugging app window edges on macOS & Windows
        if perimSrc.contains("activeAccent.opacity(0.88)")
            || perimSrc.contains(".frame(width: seg.width, height: 2)")
            || perimSrc.contains("palette.ribbonSelectTint.opacity(0.45)") {
          return "BUG-100 regression: PerimeterStageController still paints colored edge lines around app windows!"
        }
        if !perimSrc.contains("BUG-100: Borderless spring-gliding ambient spotlight")
            || !perimSrc.contains("RadialGradient(")
            || perimSrc.contains(".blur(radius: 14)")
            || !perimSrc.contains("RoundedRectangle(cornerRadius: 12, style: .continuous)") {
          return "BUG-100 regression: top-bar spotlight must use GPU-native RadialGradient (zero offscreen .blur(radius: 14)) with rounded smooth transition veil"
        }
        if !stageViewsSrc.contains("BUG-100: Liquid spring-gliding glass focus capsule")
            || !stageViewsSrc.contains(".animation(.spring(response: 0.32, dampingFraction: 0.82), value: activeIdx)") {
          return "BUG-100 regression: RibbonTrackPillsRow missing liquid spring-gliding focus capsule"
        }
        if winChromeSrc.contains("CreatePen(PS_SOLID, 2, accent.to_colorref())")
            || !winChromeSrc.contains("Borderless subtle recessed column surfaces") {
          return "BUG-100 regression: Windows chrome.rs still paints solid 2px colored app-edge box border!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-101 (Unfamiliar / Never-Opened App: Login->Main Replacement, Capability Self-Heal & Anti-Escape)

  private static func propBug101_UnfamiliarAppWindowReplacementCapabilitySelfHealAndOutOfSlotGuard() {
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")
    let engSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let stageStoreSrc = readRepoFile("macos-app/Sources/MissionStore+Stage.swift")

    struct UnfamiliarCase: CustomStringConvertible {
      let loginW, loginH, mainW, mainH: CGFloat
      let slotW, slotH: CGFloat
      let escapeDx: CGFloat
      var description: String {
        "login=\(Int(loginW))x\(Int(loginH)) main=\(Int(mainW))x\(Int(mainH)) slot=\(Int(slotW))x\(Int(slotH)) dx=\(Int(escapeDx))"
      }
    }

    let qqWitness = UnfamiliarCase(loginW: 320, loginH: 448, mainW: 820, mainH: 580, slotW: 1170, slotH: 786, escapeDx: 210)
    PBT.forAll(
      "PROP-BUG-101",
      "Unfamiliar/login-gated apps (e.g. QQ 320x448 -> 820x580) self-heal stale splash capabilities, detect wid replacement, catch rightDrawer escapes & recognize rebranded Electron bundles",
      iterations: 300,
      adversarialSeeds: [qqWitness],
      generate: { rng -> UnfamiliarCase in
        let lw = rng.nextCGFloat(in: 240...460).rounded()
        let lh = rng.nextCGFloat(in: 300...520).rounded()
        let mw = rng.nextCGFloat(in: 620...1100).rounded()
        let mh = rng.nextCGFloat(in: 440...740).rounded()
        let sw = rng.nextCGFloat(in: 900...1600).rounded()
        let sh = rng.nextCGFloat(in: 680...960).rounded()
        let dx = rng.nextCGFloat(in: 40...360).rounded()
        return UnfamiliarCase(loginW: lw, loginH: lh, mainW: mw, mainH: mh, slotW: sw, slotH: sh, escapeDx: dx)
      },
      property: { c in
        // 1. Stale login/splash fixed capability MUST self-heal when real main window opens with contradicting size
        let staleSplash = WindowCapabilities(
          resizableW: false, resizableH: false,
          minW: c.loginW, minH: c.loginH, maxW: c.loginW, maxH: c.loginH,
          fixedW: c.loginW, fixedH: c.loginH, converged: true, observationCount: 2
        )
        let healed = staleSplash.reconciledWithLiveWindowSize(CGSize(width: c.mainW, height: c.mainH))
        if healed.fixedW != nil || healed.fixedH != nil || !healed.resizableW || !healed.resizableH || healed.converged {
          return "BUG-101 regression: stale login capability (\(c.loginW)x\(c.loginH)) did NOT self-heal for main window (\(c.mainW)x\(c.mainH))!"
        }
        // Genuine fixed-size app (Calculator 230x408) whose live size MATCHES cached fixedW/H MUST be preserved!
        let calcCaps = WindowCapabilities(
          resizableW: false, resizableH: false, minW: 230, minH: 408, maxW: 230, maxH: 408,
          fixedW: 230, fixedH: 408, converged: true, observationCount: 2
        )
        let calcKept = calcCaps.reconciledWithLiveWindowSize(CGSize(width: 230, height: 408))
        if calcKept.fixedW != 230 || calcKept.fixedH != 408 || !calcKept.converged {
          return "BUG-101 regression: genuine fixed-size app (Calculator 230x408) was falsely invalidated!"
        }
        // Genuine minW app (System Settings 740pt) whose live width >= 740 MUST be preserved!
        let settingsCaps = WindowCapabilities(resizableW: true, resizableH: true, minW: 740, converged: true, observationCount: 2)
        if settingsCaps.reconciledWithLiveWindowSize(CGSize(width: 740, height: 786)).minW != 740 {
          return "BUG-101 regression: genuine minW=740 app was falsely invalidated!"
        }

        // 2. detectTiledWindowReplacement catches login wid_1001 gone + new main wid_19956 on screen
        let stageQ = CGRect(x: 0, y: 30, width: c.slotW + 270, height: c.slotH + 84)
        let rep = PerimeterStageController.detectTiledWindowReplacement(
          cgWindows: [(wid: 19956, pid: 56133, rect: CGRect(x: 360, y: 156, width: c.mainW, height: c.mainH))],
          tiledWindowIds: [1001],
          tiledPids: [56133],
          stageBounds: stageQ
        )
        guard let rep, rep.pid == 56133, rep.newWid == 19956 else {
          return "BUG-101 regression: failed to detect login->main replacement window for \(c)"
        }
        // When old tiled wid_1001 IS still alive on screen, a sibling/popup wid_2002 MUST NOT trigger replacement!
        let noRep = PerimeterStageController.detectTiledWindowReplacement(
          cgWindows: [
            (wid: 1001, pid: 56133, rect: CGRect(x: 0, y: 74, width: c.slotW, height: c.slotH)),
            (wid: 2002, pid: 56133, rect: CGRect(x: 200, y: 200, width: 320, height: 240))
          ],
          tiledWindowIds: [1001],
          tiledPids: [56133],
          stageBounds: stageQ
        )
        if noRep != nil {
          return "BUG-101 regression: false replacement triggered while original main window wid=1001 was still alive!"
        }

        // 3. detectOutOfSlotMainWindow catches Electron/QQ self-recentering behind rightDrawer while keeping in-slot windows quiet
        let slotQ = CGRect(x: 0, y: 74, width: c.slotW, height: c.slotH)
        let escW = min(c.mainW, c.slotW - 20), escH = min(c.mainH, c.slotH - 20)
        let escapedX = c.slotW - escW + c.escapeDx
        let escaped = PerimeterStageController.detectOutOfSlotMainWindow(
          cgWindows: [(wid: 19956, pid: 56133, rect: CGRect(x: escapedX, y: 156, width: escW, height: escH))],
          tiledWindowIds: [19956],
          stageSlotQuartz: slotQ
        )
        if escaped?.wid != 19956 {
          return "BUG-101 regression: missed out-of-slot rightDrawer escape for \(c)"
        }
        let settledInSlot = PerimeterStageController.detectOutOfSlotMainWindow(
          cgWindows: [(wid: 19956, pid: 56133, rect: CGRect(x: 0, y: 74, width: min(c.mainW, c.slotW), height: min(c.mainH, c.slotH)))],
          tiledWindowIds: [19956],
          stageSlotQuartz: slotQ
        )
        if settledInSlot != nil {
          return "BUG-101 regression: false out-of-slot trigger for properly contained window!"
        }

        // 4. Structural wiring & rebranded Electron detection
        if !gwSrc.contains("helper (renderer).app") || !gwSrc.contains("app.asar") {
          return "BUG-101 regression: AXWindowGateway.isElectronOrCEFBundle missing universal helper/asar detection"
        }
        if !engSrc.contains("reconciledWithLiveWindowSize(") || !engSrc.contains("invalidateWindowAndReconcileCapabilities(") {
          return "BUG-101 regression: WindowTilingEngine missing live-size capability self-heal wiring"
        }
        if !perimSrc.contains("detectTiledWindowReplacement(") || !perimSrc.contains("detectOutOfSlotMainWindow(") || !perimSrc.contains("liveMainPids.contains(ownerPid)") {
          return "BUG-101 regression: PerimeterStageController missing window replacement or out-of-slot self-heal guards"
        }
        if !stageStoreSrc.contains("func handleTiledAppWindowReplacement(") {
          return "BUG-101 regression: MissionStore+Stage missing handleTiledAppWindowReplacement"
        }
        return nil
      }
    )
  }
}
