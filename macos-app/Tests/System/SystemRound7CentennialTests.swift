import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Round 7 Centennial Robustness System Adversarial Tests (PROP-CENT-06 .. PROP-CENT-09)

enum SystemRound7CentennialTests {
  // CI may lack a GUI session. Keep the positive launch-time witness deterministic.
  private final class RestoreProcess: NSRunningApplication, @unchecked Sendable {
    override var processIdentifier: pid_t { 1234 }
    override var bundleIdentifier: String? { "test.stage.document" }
    override var launchDate: Date? { Date(timeIntervalSince1970: 1_700_000_000) }
    override var isTerminated: Bool { false }
  }

  private static let repoRoot: String = {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .path
  }()

  private static func readRepoFile(_ relPath: String) -> String {
    (try? String(contentsOfFile: "\(repoRoot)/\(relPath)", encoding: .utf8)) ?? ""
  }

  private static func checkProp(_ id: String, _ desc: String, _ body: () -> String?) {
    PBT.forAll(id, desc, iterations: 1, adversarialSeeds: [0], generate: { _ in 0 }, shrink: { _ in [] }, property: { _ in body() })
  }

  private static func makeEntity(
    id: String,
    baseId: String? = nil,
    pid: Int = 1001,
    name: String = "Google Chrome",
    bundleId: String = BundleID.chrome,
    appPath: String? = "/Applications/Google Chrome.app",
    windowId: Int? = 500,
    windowCount: Int = 1,
    lastActiveAt: Double = 100,
    windowBounds: WindowBounds? = WindowBounds(x: 0, y: 0, width: 1200, height: 800)
  ) -> StageEntity {
    StageEntity(
      id: id,
      baseId: baseId ?? id,
      pid: pid,
      name: name,
      kind: .desktopApp,
      bundleId: bundleId,
      appPath: appPath,
      cliCommand: nil,
      cwd: nil,
      modeLabel: "App",
      windowId: windowId,
      windowTitle: name,
      windowBounds: windowBounds,
      windowBadge: nil,
      windowCount: windowCount,
      isActive: false,
      lastActiveAt: lastActiveAt,
      isRunning: true,
      isStreaming: false,
      unreadCount: 0,
      summary: "",
      activeSubId: "",
      processName: name,
      dockBadgeLabel: nil
    )
  }

  @MainActor
  static func run() async {
    print("SystemRound7CentennialTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propCent06_BottomRailZeroMisquitAndStageViewMathExtremes()
    propCent07_MissionStoreQuitProtectionFocusUsageSanitizeAndTransientPopover()
    propCent08_WindowTilingBubbleGuardCircuitBreakerAndMultiColOutOfSlot()
    await propCent09_SingleStreamVideoTelemetrySSRFAndAgentRunnerGrandchild()
    await propCent10_RealAppIconCacheHitAndBottomBarVisualGuards()
  }

  // MARK: - PROP-CENT-06: Bottom rail zero-misquit + StageViewMath numerical/geometry extremes + UI guards

  private struct ContextHitCase: CustomStringConvertible {
    let x: Double
    let width: Double
    let count: Int
    var description: String { "x=\(x) w=\(width) n=\(count)" }
  }

  @MainActor
  private static func propCent06_BottomRailZeroMisquitAndStageViewMathExtremes() {
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")
    let appSrc = readRepoFile("macos-app/Sources/MacStageApp.swift")

    let seeds: [ContextHitCase] = [
      ContextHitCase(x: -1, width: 500, count: 3),
      ContextHitCase(x: 500.1, width: 500, count: 3),
      ContextHitCase(x: .nan, width: 500, count: 3),
      ContextHitCase(x: .infinity, width: 500, count: 3),
      ContextHitCase(x: -.infinity, width: 500, count: 3),
      ContextHitCase(x: 50, width: 0, count: 3),
      ContextHitCase(x: 50, width: -100, count: 3),
      ContextHitCase(x: 50, width: .nan, count: 3),
      ContextHitCase(x: 50, width: 500, count: 0),
      ContextHitCase(x: 0, width: 500, count: 4),
      ContextHitCase(x: 500, width: 500, count: 4),
      ContextHitCase(x: 249.9, width: 500, count: 4),
      ContextHitCase(x: 250.1, width: 500, count: 4),
    ]

    PBT.forAll(
      "PROP-CENT-06",
      "StageViewMath.resolveContextTarget never falls back on invalid/out-of-bounds coords, safeFinite/safePreviewPanelSize survive NaN/Inf/extreme frames, and UI source guards hold",
      iterations: 200,
      adversarialSeeds: seeds,
      generate: { rng in
        let vals: [Double] = [-10, -0.01, 0, 1, 250, 500, 501, .nan, .infinity, -.infinity, 1e200]
        let x = rng.nextBool() ? vals[rng.nextInt(in: 0...(vals.count - 1))] : Double(rng.nextInt(in: -50...600))
        let w = rng.nextBool() ? vals[rng.nextInt(in: 0...(vals.count - 1))] : Double(rng.nextInt(in: 1...1200))
        let n = rng.nextInt(in: 0...8)
        return ContextHitCase(x: x, width: w, count: n)
      },
      shrink: { _ in [] },
      property: { c in
        let ordered = (0..<c.count).map { i in makeEntity(id: "ent-\(i)", pid: 1000 + i, name: "App\(i)", windowId: 100 + i) }
        let hit = StageViewMath.resolveContextTarget(x: c.x, width: c.width, ordered: ordered)
        let validInput = !ordered.isEmpty && c.x.isFinite && c.width.isFinite && c.width > 0 && c.x >= 0 && c.x <= c.width
        if !validInput {
          if hit != nil { return "invalid hit (\(c)) fell back to \(hit!.id) instead of nil" }
        } else {
          let expectedIdx = StageViewMath.trackIndex(x: c.x, width: c.width, count: ordered.count)
          guard let h = hit, h.id == ordered[expectedIdx].id else {
            return "valid hit mismatch for \(c): got \(String(describing: hit?.id)) expected \(ordered[expectedIdx].id)"
          }
        }

        // Numerical extremes for safeFinite / safeCGFloat / safePreviewPanelSize
        let f = StageViewMath.safeFinite(c.x, min: 0, max: 1000, fallback: 42)
        if !f.isFinite || f < 0 || f > 1000 { return "safeFinite out of range: \(f)" }
        let cg = StageViewMath.safeCGFloat(CGFloat(c.width), min: 1, max: 500, fallback: 10)
        if !cg.isFinite || cg < 1 || cg > 500 { return "safeCGFloat out of range: \(cg)" }
        let sz = StageViewMath.safePreviewPanelSize(
          imageSize: CGSize(width: CGFloat(c.x), height: CGFloat(c.width)),
          screenVisibleFrame: CGRect(x: 0, y: 0, width: CGFloat(c.width), height: 10),
          barHeight: 40
        )
        if !sz.width.isFinite || !sz.height.isFinite || sz.width <= 0 || sz.height <= 0 {
          return "safePreviewPanelSize produced non-finite/non-positive size: \(sz)"
        }
        return nil
      }
    )

    checkProp("PROP-CENT-06-src", "UI source guards verify RibbonRightClickMenuOverlay, single Window, no invalid SF Symbol & no activeId fallback") {
      guard stageViewsSrc.contains("RibbonRightClickMenuOverlay") else { return "StageViews.swift missing RibbonRightClickMenuOverlay" }
      guard stageViewsSrc.contains("关闭此窗口") && stageViewsSrc.contains("sameProcessWindowCount") else { return "StageViews.swift missing window-close/sameProcessWindowCount split" }
      guard !stageViewsSrc.contains("hoveredEnt ?? idToIndex[activeId]") else { return "StageViews.swift still contains dangerous hoveredEnt ?? activeId fallback" }
      guard !headerSrc.contains("arrow.up.left.and.down.right") else { return "AmbientHeaderView.swift still contains invalid SF Symbol arrow.up.left.and.down.right" }
      guard appSrc.contains("Window(\"MacStage\", id: \"main\")") && appSrc.contains("dismissModalIfActive") else {
        return "MacStageApp.swift missing single Window or dismissModalIfActive guard"
      }
      return nil
    }
  }

  // MARK: - PROP-CENT-07: MissionStore.resolveQuitTarget, sanitizeFocusUsage, relaunchShellArguments, TransientPopover

  private struct QuitCase: CustomStringConvertible {
    let scenario: Int
    let pid: Int
    let ownPid: pid_t
    var description: String { "scenario=\(scenario) pid=\(pid) ownPid=\(ownPid)" }
  }

  @MainActor
  private static func propCent07_MissionStoreQuitProtectionFocusUsageSanitizeAndTransientPopover() {
    let seeds: [QuitCase] = (0...7).map { QuitCase(scenario: $0, pid: $0 >= 5 ? 0 : 4000 + $0, ownPid: 9999) }
    PBT.forAll(
      "PROP-CENT-07",
      "MissionStore.resolveQuitTarget rejects PID reuse/non-regular/terminated/ownPid/multi-instance ambiguity and resolves strictly verified targets",
      iterations: 160,
      adversarialSeeds: seeds,
      generate: { rng in
        QuitCase(scenario: rng.nextInt(in: 0...7), pid: rng.nextInt(in: 100...9000), ownPid: 9999)
      },
      shrink: { _ in [] },
      property: { c in
        let chrome = makeEntity(id: EntityID.chrome, pid: c.scenario >= 5 ? 0 : c.pid, name: "Google Chrome", bundleId: BundleID.chrome)
        switch c.scenario {
        case 0: // Exact valid PID + bundleId
          let res = MissionStore.resolveQuitTarget(
            entity: chrome, ownPid: c.ownPid,
            lookupByPid: { p in QuitTargetCandidate(pid: p, bundleId: BundleID.chrome, appPath: chrome.appPath, processName: "Google Chrome", localizedName: "Google Chrome", isRegularApp: true, isTerminated: false) },
            lookupByBundleId: { _ in [] }
          )
          return res == .resolved(pid_t(chrome.pid)) ? nil : "expected .resolved, got \(res)"
        case 1: // PID reused by different bundleId!
          let res = MissionStore.resolveQuitTarget(
            entity: chrome, ownPid: c.ownPid,
            lookupByPid: { p in QuitTargetCandidate(pid: p, bundleId: "com.apple.Finder", appPath: "/System/Library/CoreServices/Finder.app", processName: "Finder", localizedName: "Finder", isRegularApp: true, isTerminated: false) },
            lookupByBundleId: { _ in [] }
          )
          if case .rejected = res { return nil }
          return "PID reuse with mismatched bundleId was NOT rejected: \(res)"
        case 2: // Non-regular helper process
          let res = MissionStore.resolveQuitTarget(
            entity: chrome, ownPid: c.ownPid,
            lookupByPid: { p in QuitTargetCandidate(pid: p, bundleId: BundleID.chrome, appPath: chrome.appPath, processName: "Google Chrome Helper", localizedName: "Helper", isRegularApp: false, isTerminated: false) },
            lookupByBundleId: { _ in [] }
          )
          if case .rejected = res { return nil }
          return "non-regular process was NOT rejected: \(res)"
        case 3: // Terminated process
          let res = MissionStore.resolveQuitTarget(
            entity: chrome, ownPid: c.ownPid,
            lookupByPid: { p in QuitTargetCandidate(pid: p, bundleId: BundleID.chrome, appPath: chrome.appPath, processName: "Google Chrome", localizedName: "Google Chrome", isRegularApp: true, isTerminated: true) },
            lookupByBundleId: { _ in [] }
          )
          if case .rejected = res { return nil }
          return "terminated process was NOT rejected: \(res)"
        case 4: // Own PID protection
          let selfEnt = makeEntity(id: "self", pid: Int(c.ownPid), name: "MacStage", bundleId: "local.macstage.desktop")
          let res = MissionStore.resolveQuitTarget(
            entity: selfEnt, ownPid: c.ownPid,
            lookupByPid: { p in QuitTargetCandidate(pid: p, bundleId: "local.macstage.desktop", appPath: nil, processName: "MacStage", localizedName: "MacStage", isRegularApp: true, isTerminated: false) },
            lookupByBundleId: { _ in [] }
          )
          if case .rejected = res { return nil }
          return "ownPid was NOT rejected: \(res)"
        case 5: // pid<=0 with 2 Chrome instances -> MUST return .ambiguousMultipleInstances(2)
          let res = MissionStore.resolveQuitTarget(
            entity: chrome, ownPid: c.ownPid,
            lookupByPid: { _ in nil },
            lookupByBundleId: { _ in [
              QuitTargetCandidate(pid: 689, bundleId: BundleID.chrome, appPath: chrome.appPath, processName: "Google Chrome", localizedName: "Google Chrome", isRegularApp: true, isTerminated: false),
              QuitTargetCandidate(pid: 28839, bundleId: BundleID.chrome, appPath: chrome.appPath, processName: "Google Chrome", localizedName: "Google Chrome", isRegularApp: true, isTerminated: false),
            ] }
          )
          return res == .ambiguousMultipleInstances(2) ? nil : "expected ambiguousMultipleInstances(2), got \(res)"
        case 6: // pid<=0 with unique single instance -> .resolved
          let res = MissionStore.resolveQuitTarget(
            entity: chrome, ownPid: c.ownPid,
            lookupByPid: { _ in nil },
            lookupByBundleId: { _ in [
              QuitTargetCandidate(pid: 689, bundleId: BundleID.chrome, appPath: chrome.appPath, processName: "Google Chrome", localizedName: "Google Chrome", isRegularApp: true, isTerminated: false),
            ] }
          )
          return res == .resolved(689) ? nil : "expected resolved(689), got \(res)"
        default: // pid<=0 with unknown. bundleId -> .rejected
          let unk = makeEntity(id: "app-unknown-10", pid: 0, name: "Unknown", bundleId: "unknown.10")
          let res = MissionStore.resolveQuitTarget(entity: unk, ownPid: c.ownPid, lookupByPid: { _ in nil }, lookupByBundleId: { _ in [] })
          if case .rejected = res { return nil }
          return "unknown bundleId with pid<=0 was NOT rejected: \(res)"
        }
      }
    )

    checkProp("PROP-CENT-07-hygiene", "sanitizeFocusUsage prunes dead #win-/unknown keys, relaunchShellArguments waits for PID, and TransientPopover drives hasBlockingModal") {
      let now = 1_750_000_000.0
      var raw: [String: FocusUsageStat] = [
        "app-chrome": FocusUsageStat(score: 50, last: now),
        "app-chrome#win-999": FocusUsageStat(score: 100, last: now),
        "app-chrome#win-alive": FocusUsageStat(score: 45, last: now),
        "app-unknown-77568": FocusUsageStat(score: 90, last: now),
        "app-chrome#pid-28839": FocusUsageStat(score: 80, last: now),
      ]
      for i in 0..<300 {
        raw["app-extra-\(i)"] = FocusUsageStat(score: 1.0 + Double(i % 5), last: now - Double(i))
      }
      let cleaned = MissionStore.sanitizeFocusUsage(raw, aliveIds: ["app-chrome", "app-chrome#win-alive"], now: now)
      if cleaned["app-chrome#win-999"] != nil || cleaned["app-unknown-77568"] != nil || cleaned["app-chrome#pid-28839"] != nil {
        return "dead ephemeral keys survived sanitizeFocusUsage"
      }
      if cleaned["app-chrome"] == nil || cleaned["app-chrome#win-alive"] == nil {
        return "alive keys wrongly dropped by sanitizeFocusUsage"
      }
      if cleaned.count > 256 {
        return "sanitizeFocusUsage exceeded cap: \(cleaned.count)"
      }

      let args = MissionStore.relaunchShellArguments(targetPath: "/Applications/MacStage.app", waitForPid: 4321)
      guard args.count >= 4, args[0] == "-c", args[1].contains("kill -0"), args.contains("/Applications/MacStage.app"), args.contains("4321") else {
        return "relaunchShellArguments missing PID wait logic: \(args)"
      }

      // TransientPopover registration drives hasBlockingModal on a clean MissionStore (no start() / no disk writes)
      let store = MissionStore()
      defer { store.storage.close() }
      let popId = UUID()
      if store.hasBlockingModal { return "fresh store unexpectedly hasBlockingModal=true" }
      store.registerTransientPopover(popId)
      if !store.hasBlockingModal { return "registerTransientPopover failed to set hasBlockingModal=true" }
      store.unregisterTransientPopover(popId)
      if store.hasBlockingModal { return "unregisterTransientPopover failed to clear hasBlockingModal" }
      return nil
    }
  }

  // MARK: - PROP-CENT-08: WindowTilingEngine crash recovery/bubble guard + AXWindowGateway PID circuit + multi-col out-of-slot + DirectInputInjector

  @MainActor
  private static func propCent08_WindowTilingBubbleGuardCircuitBreakerAndMultiColOutOfSlot() {
    let axSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")

    checkProp("PROP-CENT-08-journal", "WindowTilingEngine rejects Chrome translate bubbles/sheets/dialogs/fullscreen, validates launch epoch & clamps offscreen restores") {
      let stdMeta = AXWindowGateway.WindowAXMetadata(
        windowId: 100, role: "AXWindow", subrole: "AXStandardWindow", title: "Google Chrome",
        frame: CGRect(x: 0, y: 50, width: 1200, height: 800),
        isModal: false, isSheet: false, isDialogOrFloating: false, hasParentWindow: false, isMainCandidate: true,
        hasCloseButton: true, hasZoomButton: true, hasMinimizeButton: true, hasFullScreenButton: true,
        isMinimized: false, isFullScreen: false, sizeSettable: true, positionSettable: true, isUtilityPalette: false
      )
      // Valid main window accepted
      if !WindowTilingEngine.isJournalEligibleWindow(meta: stdMeta, frame: CGRect(x: 0, y: 50, width: 1200, height: 800), bundleId: BundleID.chrome) {
        return "valid Chrome standard window rejected"
      }
      // 288x125 Chrome translate bubble (exact #9 incident!) rejected
      var bubble = stdMeta
      bubble.title = "翻译此页？"
      bubble.subrole = "AXUnknown"
      bubble.isMainCandidate = false
      if WindowTilingEngine.isJournalEligibleWindow(meta: bubble, frame: CGRect(x: 635, y: 154, width: 288, height: 125), bundleId: BundleID.chrome) {
        return "288x125 Chrome translate bubble wrongly allowed into viewport journal"
      }
      // Sheet / dialog / floating / fullscreen / utility rejected
      var sheet = stdMeta; sheet.isSheet = true
      var dialog = stdMeta; dialog.isDialogOrFloating = true
      var fs = stdMeta; fs.isFullScreen = true
      var util = stdMeta; util.isUtilityPalette = true
      for (name, m) in [("sheet", sheet), ("dialog", dialog), ("fullscreen", fs), ("utility", util)] {
        if WindowTilingEngine.isJournalEligibleWindow(meta: m, frame: CGRect(x: 0, y: 50, width: 900, height: 600), bundleId: BundleID.chrome) {
          return "\(name) window wrongly allowed into viewport journal"
        }
      }

      // canSafelyRestoreEntry checks PID, runningApp, bundleId, and launchDate epoch drift (1 ms or more)
      let liveApp = RestoreProcess()
      let appLaunch = 1_700_000_000.0
      let goodEntry = BorrowJournalEntry(entityId: "self", pid: Int(liveApp.processIdentifier), bundleId: liveApp.bundleIdentifier ?? "", windowTitle: "T", x: 100, y: 100, width: 800, height: 600, windowId: 1, processLaunchEpoch: appLaunch)
      if !WindowTilingEngine.canSafelyRestoreEntry(goodEntry, runningApp: liveApp) {
        return "valid live-process entry failed canSafelyRestoreEntry"
      }
      if WindowTilingEngine.canSafelyRestoreEntry(goodEntry, runningApp: nil) {
        return "nil runningApp passed canSafelyRestoreEntry"
      }
      for drift in [-60.0, -0.002, 0.002, 60.0] {
        var drifted = goodEntry
        drifted.processLaunchEpoch = appLaunch + drift
        if WindowTilingEngine.canSafelyRestoreEntry(drifted, runningApp: liveApp) {
          return "PID-reused entry with \(drift)s launchEpoch drift passed canSafelyRestoreEntry"
        }
      }
      if goodEntry.matchesLaunch(nil) { return "missing process launch accepted for timestamped entry" }
      // Headless AppKit can report the running test executable as terminated
      // with PID -1. Such a handle must not authorize a restore.
      let current = NSRunningApplication.current
      let actual = BorrowJournalEntry(entityId: "current", pid: Int(ProcessInfo.processInfo.processIdentifier),
        bundleId: current.bundleIdentifier, windowTitle: "T", x: 100, y: 100, width: 800, height: 600,
        windowId: 1, processLaunchEpoch: current.launchDate?.timeIntervalSince1970)
      if WindowTilingEngine.canSafelyRestoreEntry(actual, runningApp: current) == current.isTerminated {
        return "test runner restore disagreed with its AppKit lifecycle"
      }
      let wrongBundle = BorrowJournalEntry(entityId: "self", pid: Int(liveApp.processIdentifier), bundleId: "com.some.other.app", windowTitle: "T", x: 100, y: 100, width: 800, height: 600, windowId: 1, processLaunchEpoch: appLaunch)
      if WindowTilingEngine.canSafelyRestoreEntry(wrongBundle, runningApp: liveApp) {
        return "mismatched bundleId passed canSafelyRestoreEntry"
      }

      // clampRestoreFrame clamps disconnected external monitor coords back inside surviving screen
      let primary = CGRect(x: 0, y: 25, width: 1440, height: 875)
      let offscreen = CGRect(x: 2600, y: 200, width: 1000, height: 700)
      let clamped = WindowTilingEngine.clampRestoreFrame(offscreen, availableQuartzScreens: [primary])
      if clamped.minX < primary.minX || clamped.maxX > primary.maxX || clamped.minY < primary.minY || clamped.maxY > primary.maxY {
        return "clamped frame escaped primary screen: \(clamped) vs \(primary)"
      }
      return nil
    }

    checkProp("PROP-CENT-08-circuit", "AXWindowGateway PID circuit breaker opens after 3 true timeouts, ignores fast non-timeout errors, resets on invalidateCache; multi-col same-PID out-of-slot & pasteboard guard hold") {
      let testPid: pid_t = 999_991
      AXWindowGateway.invalidateCache(forPid: testPid)
      defer { AXWindowGateway.invalidateCache(forPid: testPid) }
      let t0 = 50_000.0
      // Fast non-timeout .cannotComplete (<0.05s) must NOT open circuit even 5 times
      for i in 0..<5 {
        AXWindowGateway.recordAXOutcome(pid: testPid, error: .cannotComplete, elapsedSeconds: 0.005, timeoutSeconds: 0.5, now: t0 + Double(i))
      }
      if AXWindowGateway.isPidCircuitOpen(testPid, now: t0 + 6) {
        return "fast non-timeout .cannotComplete wrongly tripped PID circuit breaker"
      }
      // 3 consecutive true timeouts open circuit
      for i in 0..<3 {
        AXWindowGateway.recordAXOutcome(pid: testPid, error: .cannotComplete, elapsedSeconds: 0.45, timeoutSeconds: 0.5, now: t0 + 10 + Double(i))
      }
      if !AXWindowGateway.isPidCircuitOpen(testPid, now: t0 + 13) {
        return "3 consecutive true AX timeouts failed to open PID circuit breaker"
      }
      AXWindowGateway.invalidateCache(forPid: testPid)
      if AXWindowGateway.isPidCircuitOpen(testPid, now: t0 + 13) {
        return "invalidateCache(forPid:) failed to reset PID circuit breaker"
      }

      // FrontmostAXWindowCreatedWatcher detach-before-assign guard
      if let attachRange = axSrc.range(of: "func attach(pid:"),
         let detachRange = axSrc.range(of: "detach()", range: attachRange.upperBound..<axSrc.endIndex),
         let assignRange = axSrc.range(of: "self.onWindowCreated = onWindowCreated", range: attachRange.upperBound..<axSrc.endIndex) {
        if detachRange.lowerBound > assignRange.lowerBound {
          return "FrontmostAXWindowCreatedWatcher.attach still assigns onWindowCreated BEFORE detach()"
        }
      } else {
        return "could not locate FrontmostAXWindowCreatedWatcher.attach pattern"
      }

      // Same-PID 2-column out-of-slot detection via windowSlotRects (even when columnSlotRects omits duplicate pid)
      let stageSlot = CGRect(x: 0, y: 44, width: 1440, height: 816)
      let col0 = CGRect(x: 0, y: 44, width: 717, height: 816)
      let col1 = CGRect(x: 723, y: 44, width: 717, height: 816)
      let escapedWin = (wid: 202, pid: pid_t(689), rect: CGRect(x: 0, y: 44, width: 1400, height: 816)) // col1 expanded across col0!
      let goodWin = (wid: 201, pid: pid_t(689), rect: col0)
      let detected = PerimeterStageController.detectOutOfSlotMainWindow(
        cgWindows: [goodWin, escapedWin],
        tiledWindowIds: [201, 202],
        stageSlotQuartz: stageSlot,
        columnSlotRects: [:],
        windowSlotRects: [201: col0, 202: col1]
      )
      guard detected?.wid == 202 else {
        return "same-PID 2-col window escape not detected via windowSlotRects: \(String(describing: detected))"
      }

      // DirectInputInjector pasteboard restore contract
      if !DirectInputInjector.shouldRestorePasteboard(currentChangeCount: 10, expectedChangeCount: 10, snapshotIsEmpty: false) {
        return "shouldRestorePasteboard rejected valid matching changeCount"
      }
      if DirectInputInjector.shouldRestorePasteboard(currentChangeCount: 11, expectedChangeCount: 10, snapshotIsEmpty: false) {
        return "shouldRestorePasteboard allowed clobbering user's newer pasteboard"
      }
      if DirectInputInjector.shouldRestorePasteboard(currentChangeCount: 10, expectedChangeCount: 10, snapshotIsEmpty: true) {
        return "shouldRestorePasteboard tried to restore empty snapshot"
      }
      return nil
    }
  }

  // MARK: - PROP-CENT-09: Single-stream video, WindowStreamPool, TelemetryService SSRF, ShelfEntry, AgentRunner grandchild pipe

  @MainActor
  private static func propCent09_SingleStreamVideoTelemetrySSRFAndAgentRunnerGrandchild() async {
    let themeSrc = readRepoFile("macos-app/Sources/ThemeAndBackground.swift")

    checkProp("PROP-CENT-09-media-ssrf", "SharedStageBarVideoPlayer single-stream & shutdown, CaptureTargetSpec & non-lazy existingLayerHost, TelemetryService loopback SSRF guard, ShelfEntry.==") {
      // Video player shutdown + source guards
      SharedStageBarVideoPlayer.shared.shutdown()
      if SharedStageBarVideoPlayer.shared.activeHolderCount != 0 {
        return "SharedStageBarVideoPlayer.activeHolderCount != 0 after shutdown"
      }
      if themeSrc.contains("AVPlayerLooper") {
        return "ThemeAndBackground.swift still contains AVPlayerLooper (root cause of FigFilePlayer -12843)"
      }
      if themeSrc.contains(".lockFocus()") {
        return "ThemeAndBackground.swift still contains unsafe .lockFocus()"
      }

      // CaptureTargetSpec ignores lastActiveAt / windowBounds jitter
      let e1 = makeEntity(id: "app-chrome", pid: 689, windowId: 500, lastActiveAt: 100, windowBounds: WindowBounds(x: 0, y: 0, width: 1200, height: 800))
      let e2 = makeEntity(id: "app-chrome", pid: 689, windowId: 500, lastActiveAt: 999, windowBounds: WindowBounds(x: 1, y: 1, width: 1201, height: 800))
      let e3 = makeEntity(id: "app-chrome", pid: 689, windowId: 501, lastActiveAt: 100)
      if CaptureTargetSpec(entity: e1, highPriority: true, cropROI: .full) != CaptureTargetSpec(entity: e2, highPriority: true, cropROI: .full) {
        return "CaptureTargetSpec wrongly differed on lastActiveAt/windowBounds jitter"
      }
      if CaptureTargetSpec(entity: e1, highPriority: true, cropROI: .full) == CaptureTargetSpec(entity: e3, highPriority: true, cropROI: .full) {
        return "CaptureTargetSpec ignored windowId change"
      }

      // WindowStreamPool & LiveWindowCaptureService.existingLayerHost/snapshotNSImage must NOT lazily allocate hosts
      let pool = WindowStreamPool()
      if pool.existingHost(for: "non-existent-entity") != nil || pool.retainedHostCount != 0 {
        return "WindowStreamPool.existingHost lazily allocated host: count=\(pool.retainedHostCount)"
      }
      let capSvc = LiveWindowCaptureService()
      let missingHost = capSvc.existingLayerHost(for: "non-existent-entity")
      let missingImg = capSvc.snapshotNSImage(for: "non-existent-entity")
      let stillMissing = capSvc.existingLayerHost(for: "non-existent-entity")
      if missingHost != nil || missingImg != nil || stillMissing != nil {
        return "existingLayerHost/snapshotNSImage lazily allocated host"
      }

      // TelemetryService loopback URL normalization & SSRF rejection
      guard let u1 = TelemetryService.normalizedLoopbackControllerURL(":9090", groupName: "Proxy"),
            u1.host == "127.0.0.1", u1.port == 9090 else {
        return "normalizedLoopbackControllerURL failed for :9090"
      }
      guard let u2 = TelemetryService.normalizedLoopbackControllerURL("0.0.0.0:9091", groupName: "Proxy"),
            u2.host == "127.0.0.1", u2.port == 9091 else {
        return "normalizedLoopbackControllerURL failed for 0.0.0.0:9091"
      }
      for evil in ["evil.com:9090", "1.2.3.4:9090", "http://example.com:9090", "169.254.169.254:80", ""] {
        if let leaked = TelemetryService.normalizedLoopbackControllerURL(evil, groupName: "Proxy") {
          return "SSRF host was NOT rejected: \(evil) -> \(leaked)"
        }
      }

      // ShelfEntry.== detects textPayload changes
      let s1 = ShelfEntry(id: "s1", timestamp: "12:00", kind: .text, title: "T", subtitle: "S", filePath: nil, textPayload: "hello", image: nil, isPinned: false)
      var s2 = s1; s2.textPayload = "world"
      if s1 == s2 { return "ShelfEntry.== ignored textPayload change" }
      return nil
    }

    // Real grandchild-pipe non-deadlock test for AgentRunner
    let fm = FileManager.default
    let scriptPath = "/tmp/macstage_cent09_\(UInt32.random(in: 10_000...999_999)).sh"
    let scriptBody = """
    #!/bin/sh
    echo "hello-from-child"
    (sleep 8) &
    exit 0
    """
    var grandchildErr: String? = nil
    do {
      try scriptBody.write(toFile: scriptPath, atomically: true, encoding: .utf8)
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)
      defer { try? fm.removeItem(atPath: scriptPath) }

      let runner = AgentRunner()
      let t0 = ProcessInfo.processInfo.systemUptime
      var doneResult: (String, Bool, Bool)?
      let started = runner.runPrompt(
        entityId: "test-grandchild",
        bundleId: "local.test.cli",
        cliCommand: "/bin/sh",
        prompt: scriptPath,
        cwd: "/tmp",
        onChunk: { _ in },
        onDone: { txt, ok, cancelled in doneResult = (txt, ok, cancelled) }
      )
      if !started {
        grandchildErr = "AgentRunner.runPrompt failed to spawn test script"
      } else {
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        while doneResult == nil && ProcessInfo.processInfo.systemUptime < deadline {
          try? await Task.sleep(nanoseconds: 30_000_000)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        if let res = doneResult {
          if !res.1 || res.2 {
            grandchildErr = "grandchild runPrompt finished with unexpected status: ok=\(res.1) cancelled=\(res.2) txt=\(res.0)"
          } else if elapsed > 2.0 {
            grandchildErr = "grandchild pipe drain stalled for \(elapsed)s (expected <2s)"
          } else if !runner.runningEntityIds.isEmpty {
            grandchildErr = "runningEntityIds not cleared after completion: \(runner.runningEntityIds)"
          }
        } else {
          runner.cancelAll()
          grandchildErr = "AgentRunner deadlocked waiting for grandchild holding stdout open (>2.5s)"
        }
        runner.cancelAll()
      }
    } catch {
      grandchildErr = "failed to prepare grandchild test script: \(error)"
    }

    checkProp("PROP-CENT-09-runner", "AgentRunner finishes in <2s without deadlocking when child spawns sleep grandchild holding stdout pipe, and cancelAll clears runningEntityIds") {
      grandchildErr
    }
  }

  // MARK: - PROP-CENT-10: RealAppIconCache live rasterization, concurrent cache-hit state sync, transparent overlay & B3 Z-order guard

  @MainActor
  private static func propCent10_RealAppIconCacheHitAndBottomBarVisualGuards() async {
    let themeSrc = readRepoFile("macos-app/Sources/ThemeAndBackground.swift")
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")
    let tilingSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")

    // Live runtime test: AppIconCache.loadAsync produces a real non-transparent colored icon for Calculator.app / Finder.app
    let probePath = FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app")
      ? "/System/Applications/Calculator.app"
      : "/System/Library/CoreServices/Finder.app"
    let probeBid = probePath.contains("Calculator") ? "com.apple.calculator" : "com.apple.finder"
    let loadedIcon = await AppIconCache.loadAsync(appPath: probePath, bundleId: probeBid)
    var iconErr: String? = nil
    if let img = loadedIcon {
      var rect = NSRect(x: 0, y: 0, width: 64, height: 64)
      if let cg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil),
         cg.width >= 32, cg.height >= 32,
         let data = cg.dataProvider?.data as Data?, !data.isEmpty {
        // Verify icon is NOT all-zero transparent blank
        let nonZero = data.contains { $0 != 0 }
        if !nonZero { iconErr = "AppIconCache rasterized blank all-zero icon for \(probePath)" }
      } else {
        iconErr = "AppIconCache returned invalid/empty CGImage for \(probePath)"
      }
    } else {
      iconErr = "AppIconCache.loadAsync returned nil for \(probePath)"
    }

    checkProp("PROP-CENT-10-visual", "AppIconCache renders non-blank icons, RealAppIconView/FinderFileIconView sync @State loaded on concurrent cache hit, RibbonRightClickMenuNSView is transparent & B3 Z-order check wired") {
      if let iconErr { return iconErr }
      guard themeSrc.contains("if loaded?.key != key { loaded = (key, cached) }"),
            !themeSrc.contains("AppIconCache.icon(for: appPath, bundleId: bundleId) == nil else { return }") else {
        return "RealAppIconView regressed concurrent cache-hit @State loaded sync!"
      }
      guard themeSrc.contains("kCVPixelBufferIOSurfacePropertiesKey") && themeSrc.contains("self?.syncVis()") else {
        return "SharedStageBarVideoPlayer/SharedVideoHostNSView missing IOSurface property or next-tick syncVis()"
      }
      guard stageViewsSrc.contains("NSColor.clear.cgColor") && stageViewsSrc.contains("isOpaque") else {
        return "RibbonRightClickMenuNSView missing explicit transparent layer settings"
      }
      guard tilingSrc.contains("isWindowCleanlyAtTopAboveBackdrop") else {
        return "WindowTilingEngine missing B3 isWindowCleanlyAtTopAboveBackdrop Z-order guard"
      }
      return nil
    }
  }
}
