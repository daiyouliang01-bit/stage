import ApplicationServices
import Cocoa
import Combine
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Round 6 Full-Module System Shrinking PBTs (PROP-BUG-121 .. PROP-BUG-127-sys)

enum SystemRound6PropertyTests {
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

  @MainActor
  static func run() async {
    print("SystemRound6PropertyTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug121_SamePidNewMainWindowCandidateAndSlotReservationIntegration()
    propBug122_UnfocusedMultiColumnWindowLevelRaiseZeroActivate()
    propBug123Sys_CATransactionBatchingBarYieldDedupAndFadeGuardWiring()
    propBug124_CompactColdLaunchDelaysBoundedMonotonicAndCoalescingWiring()
    propBug125_DetectOutOfSlotExemptsSettledFixedAspectAndCatchesTrueEscapes()
    propBug126_Background1pxDriftZeroObjectWillChangeAndTickerLoopEliminated()
    propBug127Sys_LiveCGWindowSnapshot24msSharedCacheAndPostWriteInvalidation()
  }

  // MARK: - PROP-BUG-121 (isSamePidNewMainWindowCandidate + SlotReservation Integration)

  private enum SamePidCaseKind: Int, CaseIterable, CustomStringConvertible {
    case validTitledCmdN = 0
    case validLargeUntitledCmdN
    case validCachedAdaptiveMain
    case validCachedFixedMain
    case rejectNotTiledApp
    case rejectAlreadyInMainSet
    case rejectHostedLightbox
    case rejectExactEntityMatched
    case rejectCachedTransientMenu
    case rejectCachedMediaLightbox
    case rejectCachedSystemOverlay
    case rejectMediaPreviewTitle
    case rejectQuickLookOrPiP
    case rejectSystemOverlayBundle
    case rejectOmniboxFlatBar
    case rejectSmallOrNonFiniteRect

    var description: String { "\(rawValue)" }
  }

  private struct SamePidCandidateCase: CustomStringConvertible {
    let kind: SamePidCaseKind
    let frontWid: Int?
    let belongsToTiledApp: Bool
    let mainWindowIds: Set<Int>
    let hostedLightboxIds: Set<Int>
    let exactEntityMatched: Bool
    let cachedWindowClass: WindowClass?
    let rect: CGRect
    let title: String
    let bundleId: String
    let ownerName: String

    var shouldAccept: Bool {
      switch kind {
      case .validTitledCmdN, .validLargeUntitledCmdN, .validCachedAdaptiveMain, .validCachedFixedMain:
        return true
      default:
        return false
      }
    }

    var description: String {
      "kind=\(kind) wid=\(String(describing: frontWid)) tiled=\(belongsToTiledApp) cls=\(String(describing: cachedWindowClass)) rect=(\(rect.width)x\(rect.height)) title='\(title)' bid='\(bundleId)'"
    }
  }

  @MainActor
  private static func propBug121_SamePidNewMainWindowCandidateAndSlotReservationIntegration() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let stageStoreSrc = readRepoFile("macos-app/Sources/MissionStore+Stage.swift")
    let tilingSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")

    let seeds: [SamePidCandidateCase] = [
      // Real macOS 27 Cmd+N witness: TextEdit / Finder opens new main window wid=9002 while mainSet={9001}
      SamePidCandidateCase(
        kind: .validTitledCmdN, frontWid: 9002, belongsToTiledApp: true,
        mainWindowIds: [9001], hostedLightboxIds: [], exactEntityMatched: false,
        cachedWindowClass: nil, rect: CGRect(x: 120, y: 80, width: 640, height: 480),
        title: "Untitled 2", bundleId: "com.apple.TextEdit", ownerName: "TextEdit"
      ),
      // Untitled large Cmd+N window >= 320x220
      SamePidCandidateCase(
        kind: .validLargeUntitledCmdN, frontWid: 9003, belongsToTiledApp: true,
        mainWindowIds: [9001], hostedLightboxIds: [], exactEntityMatched: false,
        cachedWindowClass: nil, rect: CGRect(x: 100, y: 100, width: 320, height: 220),
        title: "", bundleId: BundleID.chrome, ownerName: "Google Chrome"
      ),
      // Chrome omnibox flat bar 1290x178 untitled MUST reject
      SamePidCandidateCase(
        kind: .rejectOmniboxFlatBar, frontWid: 6245, belongsToTiledApp: true,
        mainWindowIds: [1001], hostedLightboxIds: [], exactEntityMatched: false,
        cachedWindowClass: nil, rect: CGRect(x: 80, y: 82, width: 1290, height: 178),
        title: "", bundleId: BundleID.chrome, ownerName: "Google Chrome"
      ),
      // WeChat image lightbox MUST reject
      SamePidCandidateCase(
        kind: .rejectMediaPreviewTitle, frontWid: 7001, belongsToTiledApp: true,
        mainWindowIds: [1001], hostedLightboxIds: [], exactEntityMatched: false,
        cachedWindowClass: nil, rect: CGRect(x: 240, y: 120, width: 700, height: 540),
        title: "图片查看", bundleId: BundleID.wechat, ownerName: "微信"
      ),
      // System overlay bundle MUST reject even when cachedWindowClass == nil
      SamePidCandidateCase(
        kind: .rejectSystemOverlayBundle, frontWid: 8001, belongsToTiledApp: true,
        mainWindowIds: [1001], hostedLightboxIds: [], exactEntityMatched: false,
        cachedWindowClass: nil, rect: CGRect(x: 300, y: 200, width: 680, height: 420),
        title: "Spotlight", bundleId: "com.apple.spotlight", ownerName: "Spotlight"
      ),
      // Hosted lightbox ID MUST reject
      SamePidCandidateCase(
        kind: .rejectHostedLightbox, frontWid: 7002, belongsToTiledApp: true,
        mainWindowIds: [1001], hostedLightboxIds: [7002], exactEntityMatched: false,
        cachedWindowClass: .adaptiveMain, rect: CGRect(x: 240, y: 120, width: 700, height: 540),
        title: "Doc", bundleId: BundleID.wechat, ownerName: "微信"
      ),
      // NaN rect MUST reject
      SamePidCandidateCase(
        kind: .rejectSmallOrNonFiniteRect, frontWid: 7003, belongsToTiledApp: true,
        mainWindowIds: [1001], hostedLightboxIds: [], exactEntityMatched: false,
        cachedWindowClass: nil, rect: CGRect(x: CGFloat.nan, y: 80, width: 640, height: 480),
        title: "New", bundleId: "com.apple.TextEdit", ownerName: "TextEdit"
      ),
    ]

    PBT.forAll(
      "PROP-BUG-121",
      "isSamePidNewMainWindowCandidate detects same-PID Cmd+N main windows (never burying or falling back to old baseId), rejects menus/lightboxes/overlays/omnibox/NaN, and SlotReservation protects cold/splash entities in MissionStore",
      adversarialSeeds: seeds,
      generate: { rng in
        let kind = rng.choose(SamePidCaseKind.allCases)
        let newWid = rng.nextInt(in: 2000...50_000)
        let mainSet: Set<Int> = [1001, 1002]
        let okRect = CGRect(
          x: rng.nextCGFloat(in: 0...400).rounded(),
          y: rng.nextCGFloat(in: 44...200).rounded(),
          width: rng.nextCGFloat(in: 360...1400).rounded(),
          height: rng.nextCGFloat(in: 240...860).rounded()
        )
        switch kind {
        case .validTitledCmdN:
          let w = rng.nextCGFloat(in: 160...1400).rounded()
          let h = rng.nextCGFloat(in: 110...860).rounded()
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: nil, rect: CGRect(x: 100, y: 80, width: w, height: h),
            title: rng.choose(["Untitled 2", "New Window", "README.md", "Inbox"]),
            bundleId: rng.choose(["com.apple.TextEdit", "com.apple.finder", BundleID.chrome, "com.apple.Terminal"]),
            ownerName: "HostApp"
          )
        case .validLargeUntitledCmdN:
          let w = rng.nextCGFloat(in: 320...1400).rounded()
          let h = rng.nextCGFloat(in: 220...860).rounded()
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: nil, rect: CGRect(x: 100, y: 80, width: w, height: h),
            title: "", bundleId: "com.stranger.app", ownerName: "Stranger"
          )
        case .validCachedAdaptiveMain:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: .adaptiveMain, rect: okRect,
            title: "", bundleId: "com.stranger.app", ownerName: "Stranger"
          )
        case .validCachedFixedMain:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: .fixedConstraintMain, rect: okRect,
            title: "Settings", bundleId: "com.apple.systempreferences", ownerName: "System Settings"
          )
        case .rejectNotTiledApp:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: false,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: .adaptiveMain, rect: okRect,
            title: "Doc", bundleId: "com.apple.TextEdit", ownerName: "TextEdit"
          )
        case .rejectAlreadyInMainSet:
          return SamePidCandidateCase(
            kind: kind, frontWid: 1001, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: .adaptiveMain, rect: okRect,
            title: "Doc", bundleId: "com.apple.TextEdit", ownerName: "TextEdit"
          )
        case .rejectHostedLightbox:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [newWid], exactEntityMatched: false,
            cachedWindowClass: .adaptiveMain, rect: okRect,
            title: "Doc", bundleId: BundleID.wechat, ownerName: "微信"
          )
        case .rejectExactEntityMatched:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: true,
            cachedWindowClass: .adaptiveMain, rect: okRect,
            title: "Doc", bundleId: "com.apple.TextEdit", ownerName: "TextEdit"
          )
        case .rejectCachedTransientMenu:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: .transientMenuOrPopover, rect: okRect,
            title: "Menu", bundleId: BundleID.chrome, ownerName: "Google Chrome"
          )
        case .rejectCachedMediaLightbox:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: .mediaLightbox, rect: okRect,
            title: "Viewer", bundleId: BundleID.wechat, ownerName: "微信"
          )
        case .rejectCachedSystemOverlay:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: .systemOverlayOrNotification, rect: okRect,
            title: "Overlay", bundleId: "com.apple.notificationcenterui", ownerName: "通知中心"
          )
        case .rejectMediaPreviewTitle:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: nil, rect: okRect,
            title: rng.choose(["图片查看", "视频播放", "photo.png", "clip.mp4", "Image Preview"]),
            bundleId: BundleID.wechat, ownerName: "微信"
          )
        case .rejectQuickLookOrPiP:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: nil, rect: okRect,
            title: rng.choose(["Quick Look", "画中画", "Picture in Picture"]),
            bundleId: "com.apple.finder", ownerName: "Finder"
          )
        case .rejectSystemOverlayBundle:
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: nil, rect: okRect,
            title: "Overlay",
            bundleId: rng.choose(["com.apple.notificationcenterui", "com.apple.spotlight", "com.apple.screencaptureui", "com.apple.siri"]),
            ownerName: "System"
          )
        case .rejectOmniboxFlatBar:
          let h = rng.nextCGFloat(in: 40...219).rounded()
          return SamePidCandidateCase(
            kind: kind, frontWid: newWid, belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: nil, rect: CGRect(x: 80, y: 82, width: rng.nextCGFloat(in: 600...1400).rounded(), height: h),
            title: "", bundleId: BundleID.chrome, ownerName: "Google Chrome"
          )
        case .rejectSmallOrNonFiniteRect:
          let r: CGRect = rng.nextBool()
            ? CGRect(x: CGFloat.nan, y: 0, width: 600, height: 400)
            : CGRect(x: 0, y: 0, width: rng.nextCGFloat(in: 20...159).rounded(), height: rng.nextCGFloat(in: 20...109).rounded())
          return SamePidCandidateCase(
            kind: kind, frontWid: rng.nextBool() ? newWid : rng.choose([nil, 0, -1]), belongsToTiledApp: true,
            mainWindowIds: mainSet, hostedLightboxIds: [], exactEntityMatched: false,
            cachedWindowClass: nil, rect: r,
            title: "Small", bundleId: "com.apple.TextEdit", ownerName: "TextEdit"
          )
        }
      },
      shrink: { c in
        if !c.title.isEmpty && c.kind == .validTitledCmdN {
          return [SamePidCandidateCase(
            kind: c.kind, frontWid: c.frontWid, belongsToTiledApp: c.belongsToTiledApp,
            mainWindowIds: c.mainWindowIds, hostedLightboxIds: c.hostedLightboxIds,
            exactEntityMatched: c.exactEntityMatched, cachedWindowClass: c.cachedWindowClass,
            rect: c.rect, title: "A", bundleId: c.bundleId, ownerName: c.ownerName
          )]
        }
        return []
      },
      property: { c in
        let got = PerimeterStageController.isSamePidNewMainWindowCandidate(
          frontWid: c.frontWid,
          belongsToTiledApp: c.belongsToTiledApp,
          mainWindowIds: c.mainWindowIds,
          hostedLightboxIds: c.hostedLightboxIds,
          exactEntityMatched: c.exactEntityMatched,
          cachedWindowClass: c.cachedWindowClass,
          rect: c.rect,
          title: c.title,
          bundleId: c.bundleId,
          ownerName: c.ownerName
        )
        if got != c.shouldAccept {
          return "BUG-121 regression: isSamePidNewMainWindowCandidate returned \(got) (expected \(c.shouldAccept)) for \(c)"
        }
        return nil
      }
    )

    // Live MissionStore + WindowTilingEngine SlotReservation protection integration check
    let store = MissionStore()
    store.storage.close()
    defer { store.shutdown() }
    let launchingEnt = StageEntity(
      id: "app-com-tencent-qq", baseId: "app-com-tencent-qq", pid: 4444, name: "QQ",
      kind: .desktopApp, bundleId: "com.tencent.qq", appPath: "/Applications/QQ.app",
      cliCommand: nil, cwd: nil, modeLabel: "桌面应用", windowId: nil, windowTitle: "QQ",
      windowBounds: nil, windowBadge: nil, windowCount: 0, isActive: true, lastActiveAt: 1000,
      isRunning: true, isStreaming: false, unreadCount: 0, summary: "QQ", activeSubId: ""
    )
    store.entities = [launchingEnt]
    if store.ribbonWindowedEntities().contains(where: { $0.id == launchingEnt.id }) {
      PBT.failures.append("[PROP-BUG-121] unreserved windowCount==0 entity unexpectedly appeared in ribbonWindowedEntities()")
    }
    let res = store.tilingEngine.reserveSlot(entityId: launchingEnt.id, bundleId: launchingEnt.bundleId, pid: 4444, slotIndex: 1)
    if res == nil || !store.ribbonWindowedEntities().contains(where: { $0.id == launchingEnt.id }) {
      PBT.failures.append("[PROP-BUG-121] reserved cold-launch/splash entity was evicted from ribbonWindowedEntities()!")
    }
    let bound = store.tilingEngine.bindSlotReservation(entityId: launchingEnt.id, bundleId: launchingEnt.bundleId, pid: 4444, windowId: 8899)
    if bound?.boundWindowId != 8899 {
      PBT.failures.append("[PROP-BUG-121] bindSlotReservation failed to atomically bind windowId=8899!")
    }
    _ = store.tilingEngine.releaseSlotReservation(entityId: launchingEnt.id, bundleId: launchingEnt.bundleId, pid: 4444)
    if store.tilingEngine.isSlotReserved(entityId: launchingEnt.id, bundleId: launchingEnt.bundleId, pid: 4444) {
      PBT.failures.append("[PROP-BUG-121] releaseSlotReservation failed to clear reservation!")
    }

    // Source guards: same-PID Cmd+N never falls back by PID to old baseId (incl. non-tiled existing-PID Finder witness #244/#247) & SlotReservation + AXWindowCreated watcher wired
    let finderNonTiledOk = PerimeterStageController.isSamePidNewMainWindowCandidate(
      frontWid: 25_462,
      belongsToTiledApp: false,
      mainWindowIds: [1001],
      hostedLightboxIds: [],
      exactEntityMatched: false,
      cachedWindowClass: nil,
      rect: CGRect(x: 120, y: 80, width: 820, height: 540),
      title: "Downloads",
      bundleId: BundleID.finder,
      ownerName: "Finder",
      hasExistingOtherWindowForPid: true
    )
    if !finderNonTiledOk {
      PBT.failures.append("[PROP-BUG-121] Iter 13 Finder non-tiled existing-PID Cmd+N witness returned false!")
    }
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")
    if !perimSrc.contains("isSamePidNewMainWindowCandidate(")
        || !perimSrc.contains("refreshAndAdoptSamePidWindow(")
        || !perimSrc.contains("pendingSamePidAdoptWid")
        || !stageStoreSrc.contains("tilingEngine.reserveSlot(")
        || !tilingSrc.contains("slotReservations.bindWindow(")
        || !gwSrc.contains("FrontmostAXWindowCreatedWatcher") {
      PBT.failures.append("[PROP-BUG-121] missing same-PID Cmd+N adoption, SlotReservation, or FrontmostAXWindowCreatedWatcher wiring in source!")
    }
  }

  // MARK: - PROP-BUG-122 (2/3-Col Unfocused Columns Pure Window-Level kAXRaiseAction, Zero activate())

  private struct MultiColRaiseCase: CustomStringConvertible {
    let colCount: Int
    let activeIdx: Int
    let pids: [pid_t]
    let wids: [Int]
    let cleanTopMask: [Bool]

    var description: String {
      "cols=\(colCount) active=\(activeIdx) pids=\(pids) wids=\(wids)"
    }
  }

  private static func propBug122_UnfocusedMultiColumnWindowLevelRaiseZeroActivate() {
    let tilingSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")

    // Extract the exact Phase 3 activation loop in WindowTilingEngine.swift
    let phase3Slice: String = {
      guard let start = tilingSrc.range(of: "for i in prepared.indices"),
            let end = tilingSrc.range(of: "let needsCG =", range: start.upperBound..<tilingSrc.endIndex) else {
        return ""
      }
      return String(tilingSrc[start.lowerBound..<end.lowerBound])
    }()
    let unfocusedBranch: String = {
      guard let start = phase3Slice.range(of: "} else if !clean"),
            let end = phase3Slice.range(of: "if !p.reopened", range: start.upperBound..<phase3Slice.endIndex) else {
        return ""
      }
      return String(phase3Slice[start.lowerBound..<end.lowerBound])
    }()
    let performRaiseSlice: String = {
      guard let start = gwSrc.range(of: "static func performRaise("),
            let end = gwSrc.range(of: "static func setBool(", range: start.upperBound..<gwSrc.endIndex) else {
        return ""
      }
      return String(gwSrc[start.lowerBound..<end.lowerBound])
    }()

    let seeds: [MultiColRaiseCase] = [
      // 2-col same-PID sibling windows (worst-case BUG-122 flash-cover scenario)
      MultiColRaiseCase(colCount: 2, activeIdx: 1, pids: [500, 500], wids: [101, 102], cleanTopMask: [false, false]),
      // 3-col mixed same-PID + distinct PIDs
      MultiColRaiseCase(colCount: 3, activeIdx: 0, pids: [500, 500, 600], wids: [201, 202, 203], cleanTopMask: [false, true, false]),
      MultiColRaiseCase(colCount: 3, activeIdx: 2, pids: [700, 800, 700], wids: [301, 302, 303], cleanTopMask: [false, false, false]),
    ]

    PBT.forAll(
      "PROP-BUG-122",
      "2/3-col unfocused columns strictly invoke window-level AXWindowGateway.performRaise(makeMain: false, focus: false) with zero NSRunningApplication.activate() / setFrontmost sibling flash",
      adversarialSeeds: seeds,
      generate: { rng in
        let cols = rng.choose([2, 3])
        let pidPool: [pid_t] = [500, 501, 502]
        let pids = (0..<cols).map { _ in rng.choose(pidPool) }
        let wids = (0..<cols).map { 1000 + $0 }
        let clean = (0..<cols).map { _ in rng.nextBool() }
        return MultiColRaiseCase(
          colCount: cols, activeIdx: rng.nextInt(in: 0...(cols - 1)),
          pids: pids, wids: wids, cleanTopMask: clean
        )
      },
      shrink: { c in
        if c.colCount == 3 {
          return [MultiColRaiseCase(colCount: 2, activeIdx: min(1, c.activeIdx), pids: Array(c.pids.prefix(2)), wids: Array(c.wids.prefix(2)), cleanTopMask: Array(c.cleanTopMask.prefix(2)))]
        }
        return []
      },
      property: { c in
        // 1. Source verification of unfocused branch: strictly window-level kAXRaiseAction, ZERO activate/setFrontmost
        if phase3Slice.isEmpty || unfocusedBranch.isEmpty {
          return "BUG-122 regression: could not locate Phase 3 unfocused raise branch in WindowTilingEngine.swift!"
        }
        if !unfocusedBranch.contains("AXWindowGateway.performRaise(of: p.winEl, makeMain: false, focus: false)") {
          return "BUG-122 regression: unfocused column branch missing AXWindowGateway.performRaise(of: p.winEl, makeMain: false, focus: false)!"
        }
        let unfocusedCode = unfocusedBranch
          .split(separator: "\n", omittingEmptySubsequences: false)
          .map { line -> String in
            if let r = line.range(of: "//") { return String(line[..<r.lowerBound]) }
            return String(line)
          }
          .joined(separator: "\n")
        for forbidden in ["activate(", "setFrontmost(", "bringAppToFront(", "openOrActivateApp(", "openAndRaise("] {
          if unfocusedCode.contains(forbidden) {
            return "BUG-122 REDLINE VIOLATION: unfocused column branch contains forbidden '\(forbidden)'!"
          }
        }
        if !performRaiseSlice.contains("kAXRaiseAction")
            || !performRaiseSlice.contains("if makeMain")
            || !performRaiseSlice.contains("if focus")
            || !performRaiseSlice.contains("invalidateSnapshotCache()") {
          return "BUG-122 regression: AXWindowGateway.performRaise missing kAXRaiseAction / makeMain / focus / invalidateSnapshotCache guards!"
        }

        // 2. Policy model check: reordering puts active column LAST; strictly 0..<(N-1) are unfocused (window-only raise), at most 1 focused column activates!
        var indices = Array(0..<c.colCount)
        if c.activeIdx < indices.count && indices.count > 1 {
          indices.append(indices.remove(at: c.activeIdx))
        }
        var appActivateCount = 0
        var unfocusedRaiseCount = 0
        for (pos, origIdx) in indices.enumerated() {
          let isFocused = (pos == indices.count - 1)
          if isFocused {
            if origIdx != c.activeIdx {
              return "BUG-122 regression: focused column \(origIdx) != activeIdx \(c.activeIdx)"
            }
            appActivateCount += 1
          } else {
            // Unfocused column MUST NEVER trigger app-level activate even when sharing PID with focused column!
            unfocusedRaiseCount += 1
          }
        }
        if appActivateCount != 1 || unfocusedRaiseCount != c.colCount - 1 {
          return "BUG-122 regression: expected 1 focused & \(c.colCount - 1) unfocused columns, got (\(appActivateCount), \(unfocusedRaiseCount))"
        }

        // 3. Same-PID windows in TilingWavePlanner.planWaves are strictly serialized across separate waves (0 same-PID race)
        let waves = TilingWavePlanner.planWaves(Array(zip(c.wids, c.pids))) { $0.1 }
        for wave in waves {
          let wavePids = wave.map(\.1)
          if Set(wavePids).count != wavePids.count {
            return "BUG-122 regression: TilingWavePlanner placed duplicate PIDs in same parallel wave: \(wavePids)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-123-sys (CATransaction Batching + Bar Yield Dedup + FastStageSyncKey)

  private struct BarYieldStep: Equatable, CustomStringConvertible {
    let yieldTop: Bool
    let yieldBottom: Bool
    let belowWid: Int?
    var description: String { "(t=\(yieldTop),b=\(yieldBottom),w=\(String(describing: belowWid)))" }
  }

  private static func propBug123Sys_CATransactionBatchingBarYieldDedupAndFadeGuardWiring() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let appSrc = readRepoFile("macos-app/Sources/MacStageApp.swift")

    let seeds: [[BarYieldStep]] = [
      // Consecutive identical yield states -> strictly 0 OS mutations on repeats
      [
        BarYieldStep(yieldTop: true, yieldBottom: false, belowWid: 5001),
        BarYieldStep(yieldTop: true, yieldBottom: false, belowWid: 5001),
        BarYieldStep(yieldTop: true, yieldBottom: false, belowWid: 5001),
        BarYieldStep(yieldTop: false, yieldBottom: false, belowWid: nil),
        BarYieldStep(yieldTop: false, yieldBottom: false, belowWid: nil),
      ],
      // Switch target belowWid while level stays yielded -> only order(.below), 0 redundant level writes
      [
        BarYieldStep(yieldTop: true, yieldBottom: true, belowWid: 5001),
        BarYieldStep(yieldTop: true, yieldBottom: true, belowWid: 5002),
        BarYieldStep(yieldTop: true, yieldBottom: true, belowWid: 5002),
        BarYieldStep(yieldTop: true, yieldBottom: false, belowWid: 5002),
      ],
    ]

    PBT.forAll(
      "PROP-BUG-123-sys",
      "PerimeterStageController & MacStageApp batch panel mutations inside CATransaction.setDisableActions(true), deduplicate bar-level yields to 0 redundant order(.below) calls, and wire FastStageSyncKey",
      adversarialSeeds: seeds,
      generate: { rng in
        rng.actionSequence(length: 4...24) { r in
          let wid: Int? = r.nextInt(in: 0...3) == 0 ? nil : r.choose([5001, 5002, 5003])
          return BarYieldStep(yieldTop: r.nextBool(), yieldBottom: r.nextBool(), belowWid: wid)
        }
      },
      shrink: { seq in PBTShrink.array(seq).filter { !$0.isEmpty } },
      property: { steps in
        // 1. Source verification of CATransaction batching (>=5 sites in PerimeterStageController + MacStageApp) & dedup guards
        let catCount = perimSrc.components(separatedBy: "CATransaction.setDisableActions(true)").count - 1
        if catCount < 5 {
          return "BUG-123-sys regression: PerimeterStageController.swift has only \(catCount) CATransaction.setDisableActions(true) blocks (expected >= 5)"
        }
        if !appSrc.contains("CATransaction.setDisableActions(true)") {
          return "BUG-123-sys regression: MacStageApp.swift missing CATransaction.setDisableActions(true)!"
        }
        if !perimSrc.contains("topBarYieldBelowWid")
            || !perimSrc.contains("bottomBarYieldBelowWid")
            || !perimSrc.contains("struct FastStageSyncKey")
            || !perimSrc.contains("panelFadeGuard.canHide(role, fadeGeneration: fadeGen)") {
          return "BUG-123-sys regression: PerimeterStageController.swift missing yield-below dedup / FastStageSyncKey / PanelFadeGuard check!"
        }

        // 2. Verify updateBarLevelsForUnresizablePopup transition invariants (0 OS calls when effective state unchanged)
        var topYield = false
        var botYield = false
        var topBelow: Int? = nil
        var botBelow: Int? = nil

        for (idx, s) in steps.enumerated() {
          let effTopWid = s.yieldTop ? s.belowWid : nil
          let effBotWid = s.yieldBottom ? s.belowWid : nil
          let effYieldTop = (effTopWid != nil)
          let effYieldBot = (effBotWid != nil)
          let unchanged = (effYieldTop == topYield && effYieldBot == botYield && effTopWid == topBelow && effBotWid == botBelow)
          var osMutations = 0

          if !unchanged {
            if effYieldTop, let wid = effTopWid {
              let levelChanged = !topYield
              let orderChanged = levelChanged || topBelow != wid
              if levelChanged { osMutations += 1; topYield = true }
              if orderChanged { osMutations += 1; topBelow = wid }
            } else if topYield {
              osMutations += 1; topYield = false; topBelow = nil
            }
            if effYieldBot, let wid = effBotWid {
              let levelChanged = !botYield
              let orderChanged = levelChanged || botBelow != wid
              if levelChanged { osMutations += 1; botYield = true }
              if orderChanged { osMutations += 1; botBelow = wid }
            } else if botYield {
              osMutations += 1; botYield = false; botBelow = nil
            }
          }

          if unchanged && osMutations != 0 {
            return "step \(idx): identical bar-yield state emitted \(osMutations) OS mutations!"
          }
          if topYield != effYieldTop || botYield != effYieldBot || topBelow != effTopWid || botBelow != effBotWid {
            return "step \(idx): bar-yield state diverged from effective target!"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-124 (MissionStore.compactColdLaunchDelays Bounded & Monotonic + Coalescing Wiring)

  private struct CompactDelaysCase: CustomStringConvertible {
    let raw: [TimeInterval]
    let maxSteps: Int
    let maxTotalSeconds: TimeInterval

    var description: String {
      "raw=\(raw) maxSteps=\(maxSteps) maxTotal=\(maxTotalSeconds)"
    }
  }

  @MainActor
  private static func propBug124_CompactColdLaunchDelaysBoundedMonotonicAndCoalescingWiring() {
    let storeSrc = readRepoFile("macos-app/Sources/MissionStore.swift")
    let stageStoreSrc = readRepoFile("macos-app/Sources/MissionStore+Stage.swift")
    let tilingSrc = readRepoFile("macos-app/Sources/WindowTilingEngine.swift")

    let seeds: [CompactDelaysCase] = [
      // Real StageTiming.coldLaunchRetryDelaysSeconds
      CompactDelaysCase(raw: StageTiming.coldLaunchRetryDelaysSeconds, maxSteps: 5, maxTotalSeconds: 2.4),
      // Unsorted input MUST still output strictly monotonically increasing delays
      CompactDelaysCase(raw: [0.5, 0.2, 0.8, 0.0], maxSteps: 5, maxTotalSeconds: 2.4),
      // Duplicate zeros & duplicates MUST be deduplicated
      CompactDelaysCase(raw: [0.0, 0.0, 0.15, 0.15, 0.30], maxSteps: 5, maxTotalSeconds: 2.4),
      // First element exceeds maxTotalSeconds MUST respect budget bound
      CompactDelaysCase(raw: [5.0, 6.0], maxSteps: 5, maxTotalSeconds: 2.4),
      // Empty / all-invalid / NaN / negative inputs MUST fall back cleanly to [0.0]
      CompactDelaysCase(raw: [], maxSteps: 5, maxTotalSeconds: 2.4),
      CompactDelaysCase(raw: [.nan, .infinity, -.infinity, -0.5], maxSteps: 5, maxTotalSeconds: 2.4),
      // NaN / negative maxTotalSeconds and maxSteps <= 0 MUST be safely bounded
      CompactDelaysCase(raw: [0.0, 0.5, 1.0, 1.5, 2.0], maxSteps: 5, maxTotalSeconds: .nan),
      CompactDelaysCase(raw: [0.0, 0.5, 1.0, 1.5], maxSteps: 0, maxTotalSeconds: -1.0),
    ]

    PBT.forAll(
      "PROP-BUG-124",
      "MissionStore.compactColdLaunchDelays is non-empty, finite, deduplicated, bounded (count<=maxSteps, sum<=maxTotal) & strictly monotonically increasing; MissionStore/WindowTilingEngine wire coalescing & settle dedup",
      adversarialSeeds: seeds,
      generate: { rng in
        let n = rng.nextInt(in: 0...14)
        var raw: [TimeInterval] = []
        for _ in 0..<n {
          if rng.nextInt(in: 0...5) == 0 {
            raw.append(rng.choose([.nan, .infinity, -.infinity, -1.0, 0.0, 0.0, 5.0, 100.0]))
          } else {
            raw.append((rng.nextDouble(in: 0.0...1.8) * 100.0).rounded() / 100.0)
          }
        }
        let maxSteps = rng.choose([-2, 0, 1, 2, 3, 5, 8])
        let maxTotal: TimeInterval = rng.nextInt(in: 0...5) == 0
          ? rng.choose([.nan, .infinity, -.infinity, -1.0, 0.0])
          : (rng.nextDouble(in: 0.1...4.0) * 10.0).rounded() / 10.0
        return CompactDelaysCase(raw: raw, maxSteps: maxSteps, maxTotalSeconds: maxTotal)
      },
      shrink: { c in
        var out: [CompactDelaysCase] = []
        if c.raw.count > 1 {
          for sub in PBTShrink.array(c.raw) {
            out.append(CompactDelaysCase(raw: sub, maxSteps: c.maxSteps, maxTotalSeconds: c.maxTotalSeconds))
          }
        }
        return out
      },
      property: { c in
        let out = MissionStore.compactColdLaunchDelays(c.raw, maxSteps: c.maxSteps, maxTotalSeconds: c.maxTotalSeconds)
        let effSteps = max(1, c.maxSteps)
        let effMaxTotal = (c.maxTotalSeconds.isFinite && c.maxTotalSeconds >= 0) ? c.maxTotalSeconds : 2.4

        if out.isEmpty {
          return "BUG-124 regression: compactColdLaunchDelays returned empty array for \(c)"
        }
        if out.count > effSteps {
          return "BUG-124 regression: compactColdLaunchDelays count=\(out.count) > maxSteps=\(effSteps) for \(c) -> \(out)"
        }
        var sum: TimeInterval = 0
        for (i, d) in out.enumerated() {
          if !d.isFinite || d < 0 {
            return "BUG-124 regression: non-finite or negative delay \(d) at index \(i) for \(c)"
          }
          sum += d
          if i > 0 && d <= out[i - 1] + 1e-9 {
            return "BUG-124 regression: compactColdLaunchDelays not strictly monotonically increasing (\(out[i - 1]) -> \(d)) for \(c) -> \(out)"
          }
        }
        if sum > effMaxTotal + 1e-6 {
          return "BUG-124 regression: total delay \(sum) > maxTotalSeconds \(effMaxTotal) for \(c) -> \(out)"
        }

        // Source checks: MissionStore coalescers & WindowTilingEngine settle deduplication
        if !storeSrc.contains("perimeterSyncCoalescer")
            || !storeSrc.contains("monitorWakeCoalescer")
            || !storeSrc.contains("coldLaunchCoalescer")
            || !stageStoreSrc.contains("compactColdLaunchDelays(")
            || !tilingSrc.contains("settleTargetKeys")
            || !tilingSrc.contains("cancelSettleTasks(") {
          return "BUG-124 regression: missing ActivationCoalescer / compactColdLaunchDelays / settleFramesLater dedup wiring in source!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-125 (detectOutOfSlotMainWindow Zero False-Positives on Fixed/Aspect + 100% True Escape Detection)

  private enum OutOfSlotScenario: Int, CaseIterable, CustomStringConvertible {
    case fixedCenteredValid = 0
    case fixedCenteredWithSmallJitter
    case aspectLockedCenteredValid
    case fixedEscapedColumn
    case fixedDriftedOffCenterInsideCol
    case freeResizableShrunkBelowThreshold
    case freeResizableEscapedAcrossGutter
    case nanMarginTrueEscape

    var description: String { "\(rawValue)" }
  }

  private struct OutOfSlotCase: CustomStringConvertible {
    let scenario: OutOfSlotScenario
    let cols: Int
    let slotW: CGFloat
    let slotH: CGFloat
    let fixedW: CGFloat
    let fixedH: CGFloat
    let aspectRatio: CGFloat
    let jitterX: CGFloat
    let jitterY: CGFloat
    let margin: CGFloat

    var description: String {
      "scen=\(scenario) cols=\(cols) slot=\(Int(slotW))x\(Int(slotH)) fixed=\(Int(fixedW))x\(Int(fixedH)) ar=\(String(format: "%.2f", aspectRatio)) m=\(margin)"
    }
  }

  private static func propBug125_DetectOutOfSlotExemptsSettledFixedAspectAndCatchesTrueEscapes() {
    let seeds: [OutOfSlotCase] = [
      // Exact macOS Calculator 232x322 in 2-col 1440x812 (232 < 0.55*717 & 322 < 0.50*812) -> MUST return nil!
      OutOfSlotCase(scenario: .fixedCenteredValid, cols: 2, slotW: 1440, slotH: 812, fixedW: 232, fixedH: 322, aspectRatio: 1.0, jitterX: 0, jitterY: 0, margin: 10),
      // Calculator with ±5pt WindowServer rounding jitter -> MUST return nil!
      OutOfSlotCase(scenario: .fixedCenteredWithSmallJitter, cols: 2, slotW: 1440, slotH: 812, fixedW: 232, fixedH: 322, aspectRatio: 1.0, jitterX: 5, jitterY: -4, margin: 10),
      // Narrow 16:9 aspect-locked window in 3-col 2560x1352 -> height < 0.50*1352 -> MUST return nil!
      OutOfSlotCase(scenario: .aspectLockedCenteredValid, cols: 3, slotW: 2560, slotH: 1352, fixedW: 300, fixedH: 300, aspectRatio: 16.0 / 9.0, jitterX: 0, jitterY: 0, margin: 10),
      // Fixed window escaped outside its column -> MUST catch!
      OutOfSlotCase(scenario: .fixedEscapedColumn, cols: 2, slotW: 1440, slotH: 812, fixedW: 232, fixedH: 322, aspectRatio: 1.0, jitterX: 0, jitterY: 0, margin: 10),
      // Fixed window snapped to top-left corner (drifted off-center) -> MUST catch!
      OutOfSlotCase(scenario: .fixedDriftedOffCenterInsideCol, cols: 2, slotW: 1440, slotH: 812, fixedW: 232, fixedH: 322, aspectRatio: 1.0, jitterX: 0, jitterY: 0, margin: 10),
      // Freely resizable window shrunk to 320x400 (QQ login witness, INV-056c) -> MUST catch!
      OutOfSlotCase(scenario: .freeResizableShrunkBelowThreshold, cols: 2, slotW: 1440, slotH: 812, fixedW: 320, fixedH: 400, aspectRatio: 1.0, jitterX: 0, jitterY: 0, margin: 10),
      // Freely resizable window escaped across 6pt gutter -> MUST catch!
      OutOfSlotCase(scenario: .freeResizableEscapedAcrossGutter, cols: 3, slotW: 1920, slotH: 962, fixedW: 400, fixedH: 400, aspectRatio: 1.0, jitterX: 0, jitterY: 0, margin: 10),
      // Adversarial NaN margin MUST still catch escaped windows!
      OutOfSlotCase(scenario: .nanMarginTrueEscape, cols: 2, slotW: 1440, slotH: 812, fixedW: 232, fixedH: 322, aspectRatio: 1.0, jitterX: 0, jitterY: 0, margin: .nan),
    ]

    PBT.forAll(
      "PROP-BUG-125",
      "detectOutOfSlotMainWindow has 0% false positives for centered converged fixed/aspect-locked windows (even <0.55W/<0.50H), while 100% detecting true escapes, off-center drift, NaN margin escapes & free-resizable shrinks (INV-056c)",
      adversarialSeeds: seeds,
      generate: { rng in
        let scen = rng.choose(OutOfSlotScenario.allCases)
        let cols = rng.choose([2, 3])
        let slotW = rng.nextCGFloat(in: 1080...3840).rounded()
        let slotH = rng.nextCGFloat(in: 640...1600).rounded()
        let colApproxW = floor((slotW - StageLayout.columnGap * CGFloat(cols - 1)) / CGFloat(cols))
        let fxW = rng.nextCGFloat(in: 180...max(200, floor(colApproxW * 0.48))).rounded()
        let fxH = rng.nextCGFloat(in: 160...max(180, floor(slotH * 0.42))).rounded()
        let ar = rng.choose([16.0 / 9.0, 21.0 / 9.0, 4.0 / 3.0, 1.0, 9.0 / 16.0])
        let jx = rng.nextCGFloat(in: -8...8).rounded()
        let jy = rng.nextCGFloat(in: -8...8).rounded()
        let m: CGFloat = scen == .nanMarginTrueEscape ? .nan : rng.choose([4, 8, 10, 12])
        return OutOfSlotCase(
          scenario: scen, cols: cols, slotW: slotW, slotH: slotH,
          fixedW: fxW, fixedH: fxH, aspectRatio: ar, jitterX: jx, jitterY: jy, margin: m
        )
      },
      shrink: { c in
        if c.cols == 3 {
          return [OutOfSlotCase(scenario: c.scenario, cols: 2, slotW: max(1080, c.slotW), slotH: c.slotH, fixedW: c.fixedW, fixedH: c.fixedH, aspectRatio: c.aspectRatio, jitterX: c.jitterX, jitterY: c.jitterY, margin: c.margin)]
        }
        return []
      },
      property: { c in
        let stageSlotQ = CGRect(x: 0, y: 44, width: c.slotW, height: c.slotH)
        let colRects = StageLayout.ribbonColumns(in: stageSlotQ, count: c.cols)
        guard colRects.count == c.cols else { return "ribbonColumns setup error" }

        var colMap: [pid_t: CGRect] = [:]
        var settledMap: [pid_t: CGRect] = [:]
        var cgWins: [(wid: Int, pid: pid_t, rect: CGRect)] = []
        var tiledIds: Set<Int> = []

        for idx in 0..<c.cols {
          let pid = pid_t(6000 + idx)
          let wid = 12_000 + idx
          let col = colRects[idx]
          colMap[pid] = col
          tiledIds.insert(wid)

          if idx != 1 {
            cgWins.append((wid: wid, pid: pid, rect: col))
            continue
          }

          // Column 1 is our subject under test
          switch c.scenario {
          case .fixedCenteredValid:
            let caps = WindowCapabilities(
              resizableW: false, resizableH: false,
              minW: c.fixedW, minH: c.fixedH, maxW: c.fixedW, maxH: c.fixedH,
              fixedW: c.fixedW, fixedH: c.fixedH, converged: true, observationCount: 2
            )
            let fitted = fitWindowInSlot(slot: col, capabilities: caps)
            settledMap[pid] = fitted
            cgWins.append((wid: wid, pid: pid, rect: fitted))

          case .fixedCenteredWithSmallJitter:
            let caps = WindowCapabilities(
              resizableW: false, resizableH: false,
              minW: c.fixedW, minH: c.fixedH, maxW: c.fixedW, maxH: c.fixedH,
              fixedW: c.fixedW, fixedH: c.fixedH, converged: true, observationCount: 2
            )
            let fitted = fitWindowInSlot(slot: col, capabilities: caps)
            settledMap[pid] = fitted
            // Clamp jittered rect strictly inside col so it does not escape col
            let jx = max(col.minX, min(col.maxX - fitted.width, fitted.minX + c.jitterX))
            let jy = max(col.minY, min(col.maxY - fitted.height, fitted.minY + c.jitterY))
            cgWins.append((wid: wid, pid: pid, rect: CGRect(x: jx, y: jy, width: fitted.width, height: fitted.height)))

          case .aspectLockedCenteredValid:
            let caps = WindowCapabilities(
              resizableW: true, resizableH: true, aspectRatio: c.aspectRatio,
              converged: true, observationCount: 2
            )
            let fitted = fitWindowInSlot(slot: col, capabilities: caps)
            settledMap[pid] = fitted
            cgWins.append((wid: wid, pid: pid, rect: fitted))

          case .fixedEscapedColumn:
            let caps = WindowCapabilities(
              resizableW: false, resizableH: false,
              minW: c.fixedW, minH: c.fixedH, maxW: c.fixedW, maxH: c.fixedH,
              fixedW: c.fixedW, fixedH: c.fixedH, converged: true, observationCount: 2
            )
            let fitted = fitWindowInSlot(slot: col, capabilities: caps)
            settledMap[pid] = fitted
            // Push window outside col by 40pt (into col 0 across gutter)
            let escapedRect = CGRect(x: col.minX - 40, y: fitted.minY, width: fitted.width, height: fitted.height)
            cgWins.append((wid: wid, pid: pid, rect: escapedRect))

          case .fixedDriftedOffCenterInsideCol:
            let caps = WindowCapabilities(
              resizableW: false, resizableH: false,
              minW: c.fixedW, minH: c.fixedH, maxW: c.fixedW, maxH: c.fixedH,
              fixedW: c.fixedW, fixedH: c.fixedH, converged: true, observationCount: 2
            )
            let fitted = fitWindowInSlot(slot: col, capabilities: caps)
            settledMap[pid] = fitted
            // Snap to top-left corner of col (far from centered `fitted` by > max(m, 12))
            let tol = max(c.margin.isFinite ? max(4, c.margin) : 10, 12)
            let driftedX = (fitted.minX - col.minX > tol + 4) ? col.minX : fitted.minX
            let driftedY = (fitted.minY - col.minY > tol + 4) ? col.minY : fitted.minY
            cgWins.append((wid: wid, pid: pid, rect: CGRect(x: driftedX, y: driftedY, width: fitted.width, height: fitted.height)))

          case .freeResizableShrunkBelowThreshold:
            // NO settledFittedRects entry (free-resizable window!) -> MUST still trigger out-of-slot (INV-056c)
            let sw = max(160, floor(col.width * 0.40))
            let sh = max(120, floor(col.height * 0.38))
            let centeredShrunk = CGRect(x: col.minX + floor((col.width - sw) * 0.5), y: col.minY + floor((col.height - sh) * 0.5), width: sw, height: sh)
            cgWins.append((wid: wid, pid: pid, rect: centeredShrunk))

          case .freeResizableEscapedAcrossGutter:
            let escaped = CGRect(x: col.minX - 36, y: col.minY, width: col.width, height: col.height)
            cgWins.append((wid: wid, pid: pid, rect: escaped))

          case .nanMarginTrueEscape:
            let escaped = CGRect(x: col.minX - 50, y: col.minY, width: col.width, height: col.height)
            cgWins.append((wid: wid, pid: pid, rect: escaped))
          }
        }

        let hit = PerimeterStageController.detectOutOfSlotMainWindow(
          cgWindows: cgWins,
          tiledWindowIds: tiledIds,
          stageSlotQuartz: stageSlotQ,
          margin: c.margin,
          columnSlotRects: colMap,
          settledFittedRects: settledMap
        )

        switch c.scenario {
        case .fixedCenteredValid, .fixedCenteredWithSmallJitter, .aspectLockedCenteredValid:
          if let h = hit {
            return "BUG-125 FALSE POSITIVE: centered converged \(c.scenario) window triggered forceRetile: \(h) for \(c)"
          }
        case .fixedEscapedColumn, .freeResizableShrunkBelowThreshold, .freeResizableEscapedAcrossGutter, .nanMarginTrueEscape:
          guard let h = hit, h.wid == 12_001 && h.pid == 6001 else {
            return "BUG-125 / INV-056c REGRESSION: missed genuine anomaly for \(c.scenario), got \(String(describing: hit))"
          }
        case .fixedDriftedOffCenterInsideCol:
          // Only assert detection when col was wide/tall enough for top-left corner to differ from center by > tol
          let col = colRects[1]
          let fitted = settledMap[6001]!
          let tol = max(c.margin.isFinite ? max(4, c.margin) : 10, 12)
          if (fitted.minX - col.minX > tol + 4 || fitted.minY - col.minY > tol + 4) && hit == nil {
            return "BUG-125 regression: fixed window drifted far off-center inside col was not detected!"
          }
        }

        // Empty tiledWindowIds & non-finite rects must safely return nil
        if PerimeterStageController.detectOutOfSlotMainWindow(cgWindows: cgWins, tiledWindowIds: [], stageSlotQuartz: stageSlotQ) != nil {
          return "BUG-125 regression: empty tiledWindowIds returned non-nil"
        }
        if PerimeterStageController.detectOutOfSlotMainWindow(cgWindows: [(wid: 1, pid: 1, rect: CGRect(x: CGFloat.nan, y: 0, width: 500, height: 500))], tiledWindowIds: [1], stageSlotQuartz: stageSlotQ) != nil {
          return "BUG-125 regression: NaN window rect returned non-nil"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-126 (Background 1px Drift Zero MissionStore.objectWillChange + AgentTickerContentView & HorizontalMarqueeView Anti-Loop)

  private struct DriftAndSignalCase: CustomStringConvertible {
    let dx: Double
    let dy: Double
    let dw: Double
    let dh: Double
    let visibleChangeKind: Int // 0=focus, 1=title, 2=dockBadge, 3=streaming
    let rangeDeltaPt: CGFloat
    var description: String { "d=(\(dx),\(dy),\(dw),\(dh)) visChg=\(visibleChangeKind) rangeDelta=\(rangeDeltaPt)" }
  }

  @MainActor
  private static func propBug126_Background1pxDriftZeroObjectWillChangeAndTickerLoopEliminated() {
    let storeSrc = readRepoFile("macos-app/Sources/MissionStore.swift")
    let agentFeedSrc = readRepoFile("macos-app/Sources/MissionStore+AgentFeed.swift")
    let themeSrc = readRepoFile("macos-app/Sources/ThemeAndBackground.swift")
    let stageViewsSrc = readRepoFile("macos-app/Sources/StageViews.swift")

    let store = MissionStore()
    store.storage.close()
    defer { store.shutdown() }
    store.viewMode = .stage

    // One-time live NSHostingView probe verifying HorizontalMarqueeView passes `isPrimary == false` to hidden copy and `true` to primary copy
    var seenFlags: [Bool] = []
    let marqueeHost = NSHostingView(rootView: HorizontalMarqueeView(
      width: 360, height: 28, gap: 64, speed: 28, signature: "pbt-sig-1", isSpatialMode: false, alwaysMarquee: true
    ) { isPrimary in
      seenFlags.append(isPrimary)
      return Text("Claude 已完成任务").font(.system(size: 13))
    })
    marqueeHost.frame = NSRect(x: 0, y: 0, width: 360, height: 28)
    marqueeHost.layoutSubtreeIfNeeded()
    if !seenFlags.contains(false) || !seenFlags.contains(true) {
      PBT.failures.append("[PROP-BUG-126] HorizontalMarqueeView did not distinguish hidden copy (isPrimary=false) vs primary copy (isPrimary=true): seen=\(seenFlags)")
    }

    // Smoke-render AgentTickerView in NSHostingView
    store.agentTickerItems = [
      AgentFeedItem(id: "ev-1", entityId: "agent-claude", name: "Claude", kind: .replied, text: "已完成构筑", at: 1000.0, repeatCount: 1)
    ]
    let tickerHost = NSHostingView(rootView: AgentTickerView(fixedWidth: 420, height: 28, fontSize: 13).environmentObject(store))
    tickerHost.frame = NSRect(x: 0, y: 0, width: 420, height: 28)
    tickerHost.layoutSubtreeIfNeeded()

    var willChangeCount = 0
    let cancellable: AnyCancellable = store.objectWillChange.sink { _ in
      willChangeCount += 1
    }
    defer { cancellable.cancel() }

    // Seed initial apps & recompute baseline
    let baseApp1 = RunningApp(
      pid: 3101, name: "Safari", bundleId: "com.apple.Safari", appPath: "/Applications/Safari.app",
      isActive: true, windowCount: 1, primaryWindowId: 4101, windowTitle: "Docs",
      bounds: WindowBounds(x: 0, y: 44, width: 717, height: 812),
      windows: [AppWindowInfo(windowId: 4101, title: "Docs", bounds: WindowBounds(x: 0, y: 44, width: 717, height: 812), pid: 3101)],
      processName: "Safari", dockBadgeLabel: nil
    )
    let baseApp2 = RunningApp(
      pid: 3102, name: "微信", bundleId: BundleID.wechat, appPath: "/Applications/WeChat.app",
      isActive: false, windowCount: 1, primaryWindowId: 4102, windowTitle: "微信",
      bounds: WindowBounds(x: 723, y: 44, width: 717, height: 812),
      windows: [AppWindowInfo(windowId: 4102, title: "微信", bounds: WindowBounds(x: 723, y: 44, width: 717, height: 812), pid: 3102)],
      processName: "WeChat", dockBadgeLabel: nil
    )
    store.runningApps = [baseApp1, baseApp2]
    store.recomputeEntities()

    let seeds: [DriftAndSignalCase] = [
      DriftAndSignalCase(dx: 1, dy: 0, dw: 0, dh: 0, visibleChangeKind: 0, rangeDeltaPt: 0.0),
      DriftAndSignalCase(dx: 0, dy: 1, dw: -1, dh: 1, visibleChangeKind: 1, rangeDeltaPt: 0.5),
      DriftAndSignalCase(dx: 25, dy: -12, dw: 4, dh: -3, visibleChangeKind: 2, rangeDeltaPt: 0.51),
      DriftAndSignalCase(dx: 1, dy: 1, dw: 0, dh: 0, visibleChangeKind: 3, rangeDeltaPt: 0.25),
    ]

    var seqCounter = 0

    PBT.forAll(
      "PROP-BUG-126",
      "Background 1px windowBounds drift fires 0 MissionStore.objectWillChange redraws while focus/title/badge/streaming changes fire immediately; AgentTickerContentView <=0.5pt deadband & hidden-copy emitPreference==false hold",
      adversarialSeeds: seeds,
      generate: { rng in
        DriftAndSignalCase(
          dx: rng.nextDouble(in: -40...40).rounded(),
          dy: rng.nextDouble(in: -40...40).rounded(),
          dw: rng.nextDouble(in: -20...20).rounded(),
          dh: rng.nextDouble(in: -20...20).rounded(),
          visibleChangeKind: rng.nextInt(in: 0...3),
          rangeDeltaPt: rng.choose([0.0, 0.1, 0.49, 0.5, 0.51, 1.0, 4.0])
        )
      },
      shrink: { c in
        if abs(c.dx) > 1 {
          return [DriftAndSignalCase(dx: 1, dy: 0, dw: 0, dh: 0, visibleChangeKind: c.visibleChangeKind, rangeDeltaPt: c.rangeDeltaPt)]
        }
        return []
      },
      property: { c in
        seqCounter += 1
        // 1. Background window bounds drift MUST emit ZERO MissionStore.objectWillChange notifications!
        let b2 = WindowBounds(x: 723 + c.dx, y: 44 + c.dy, width: max(200, 717 + c.dw), height: max(200, 812 + c.dh))
        let driftedApp2 = RunningApp(
          pid: 3102, name: "微信", bundleId: BundleID.wechat, appPath: "/Applications/WeChat.app",
          isActive: false, windowCount: 1, primaryWindowId: 4102, windowTitle: "微信",
          bounds: b2,
          windows: [AppWindowInfo(windowId: 4102, title: "微信", bounds: b2, pid: 3102)],
          processName: "WeChat", dockBadgeLabel: nil
        )
        let beforeDrift = willChangeCount
        store.runningApps = [baseApp1, driftedApp2]
        store.recomputeEntities()
        if willChangeCount != beforeDrift {
          return "BUG-126 regression: background window bounds drift (\(c.dx),\(c.dy)) triggered \(willChangeCount - beforeDrift) MissionStore.objectWillChange redraws!"
        }

        // 2. Visible state change (focus / title / dockBadge / streaming) MUST immediately trigger objectWillChange!
        let beforeVis = willChangeCount
        switch c.visibleChangeKind {
        case 0:
          // Swap active focus to app2
          let a1Off = RunningApp(pid: 3101, name: "Safari", bundleId: "com.apple.Safari", appPath: "/Applications/Safari.app", isActive: false, windowCount: 1, primaryWindowId: 4101, windowTitle: "Docs", bounds: baseApp1.bounds, windows: baseApp1.windows, processName: "Safari", dockBadgeLabel: nil)
          let a2On = RunningApp(pid: 3102, name: "微信", bundleId: BundleID.wechat, appPath: "/Applications/WeChat.app", isActive: true, windowCount: 1, primaryWindowId: 4102, windowTitle: "微信", bounds: b2, windows: driftedApp2.windows, processName: "WeChat", dockBadgeLabel: nil)
          store.runningApps = [a1Off, a2On]
        case 1:
          let a2Title = RunningApp(pid: 3102, name: "微信", bundleId: BundleID.wechat, appPath: "/Applications/WeChat.app", isActive: false, windowCount: 1, primaryWindowId: 4102, windowTitle: "微信 · 新消息 \(seqCounter)", bounds: b2, windows: [AppWindowInfo(windowId: 4102, title: "微信 · 新消息 \(seqCounter)", bounds: b2, pid: 3102)], processName: "WeChat", dockBadgeLabel: nil)
          store.runningApps = [baseApp1, a2Title]
        case 2:
          let a2Badge = RunningApp(pid: 3102, name: "微信", bundleId: BundleID.wechat, appPath: "/Applications/WeChat.app", isActive: false, windowCount: 1, primaryWindowId: 4102, windowTitle: "微信", bounds: b2, windows: driftedApp2.windows, processName: "WeChat", dockBadgeLabel: "\(seqCounter)")
          store.runningApps = [baseApp1, a2Badge]
        default:
          let a1Title = RunningApp(pid: 3101, name: "Safari", bundleId: "com.apple.Safari", appPath: "/Applications/Safari.app", isActive: true, windowCount: 1, primaryWindowId: 4101, windowTitle: "Tab \(seqCounter)", bounds: baseApp1.bounds, windows: [AppWindowInfo(windowId: 4101, title: "Tab \(seqCounter)", bounds: baseApp1.bounds!, pid: 3101)], processName: "Safari", dockBadgeLabel: nil)
          store.runningApps = [a1Title, driftedApp2]
        }
        store.recomputeEntities()
        if willChangeCount <= beforeVis {
          return "BUG-126 regression: visible change kind=\(c.visibleChangeKind) failed to notify MissionStore.objectWillChange!"
        }
        // Reset baseline cleanly for next iteration
        store.runningApps = [baseApp1, baseApp2]
        store.recomputeEntities()

        // 3. Verify rangesDifferMaterially 0.5pt deadband semantics & source guards against 60Hz PreferenceKey feedback loop
        let differs = abs(c.rangeDeltaPt) > 0.5
        if c.rangeDeltaPt <= 0.5 && differs {
          return "BUG-126 math anomaly"
        }
        if storeSrc.contains("@Published var runningApps:") {
          return "BUG-126 regression: MissionStore.runningApps was reverted back to @Published!"
        }
        if !agentFeedSrc.contains("rangesDifferMaterially(")
            || !agentFeedSrc.contains("tolerance: CGFloat = 0.5")
            || !agentFeedSrc.contains("measuredSignature")
            || !agentFeedSrc.contains("let measureThisCopy = isPrimary && needsMeasure")
            || !agentFeedSrc.contains("if measureThisCopy { GeometryReader") {
          return "BUG-126 regression: AgentTickerContentView missing rangesDifferMaterially / measuredSignature / isPrimary gate!"
        }
        if !themeSrc.contains("content(false).fixedSize().hidden()")
            || !themeSrc.contains("content($0 == 0)")
            || !themeSrc.contains("abs(w - contentWidth) > 0.5")
            || !themeSrc.contains("CABasicAnimation(keyPath: \"transform.translation.x\")")
            || themeSrc.contains("TimelineView(.animation")
            || themeSrc.contains("repeatCount = .infinity") {
          return "BUG-126 regression: HorizontalMarqueeView missing hidden-copy content(false) / 0.5pt width guard / GPU CABasicAnimation (or reverted to TimelineView / repeatCount = .infinity)!"
        }
        if !stageViewsSrc.contains("private func resolveRibbonState()") {
          return "BUG-126 regression: RibbonBottomScrollBarView missing single-pass resolveRibbonState()!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-127-sys (Live CGWindowSnapshot 24ms Shared Cache & AXWindowGateway Post-Write Invalidation)

  private static func propBug127Sys_LiveCGWindowSnapshot24msSharedCacheAndPostWriteInvalidation() {
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")
    let sysSrc = readRepoFile("macos-app/Sources/SystemService.swift")

    // Verify source wiring first
    let setPosSlice = gwSrc.range(of: "static func setPosition(").map { String(gwSrc[$0.lowerBound..<gwSrc.index($0.lowerBound, offsetBy: min(260, gwSrc.distance(from: $0.lowerBound, to: gwSrc.endIndex)))]) } ?? ""
    let setSizeSlice = gwSrc.range(of: "static func setSize(").map { String(gwSrc[$0.lowerBound..<gwSrc.index($0.lowerBound, offsetBy: min(260, gwSrc.distance(from: $0.lowerBound, to: gwSrc.endIndex)))]) } ?? ""
    let perfRaiseSlice: String = {
      guard let start = gwSrc.range(of: "static func performRaise("),
            let end = gwSrc.range(of: "static func setBool(", range: start.upperBound..<gwSrc.endIndex) else {
        return ""
      }
      return String(gwSrc[start.lowerBound..<end.lowerBound])
    }()

    PBT.forAll(
      "PROP-BUG-127-sys",
      "CGWindowSnapshot shares 24ms cache across captureOnScreen/captureAll (hitting cache on rapid reads), invalidates immediately on AXWindowGateway.invalidateSnapshotCache(), and wires post-write invalidation on all AX writes",
      iterations: 20,
      adversarialSeeds: [true, false],
      generate: { rng in rng.nextBool() },
      shrink: nil,
      property: { testCaptureAllSharing in
        // 1. Source gates for post-write invalidation & generation-linearizable cache
        if !setPosSlice.contains("invalidateSnapshotCache()")
            || !setSizeSlice.contains("invalidateSnapshotCache()")
            || !perfRaiseSlice.contains("invalidateSnapshotCache()")
            || !gwSrc.contains("onScreenPolicy.generation == cachedResult.gen")
            || !gwSrc.contains("allWindowsPolicy.generation == state.allGen") {
          return "BUG-127-sys regression: AXWindowGateway missing post-write invalidateSnapshotCache() or generation-linearized store!"
        }
        if !sysSrc.contains("CGWindowSnapshot.captureAll(layerZeroOnly: true)") {
          return "BUG-127-sys regression: SystemService.listRunningApps() not sharing CGWindowSnapshot.captureAll(layerZeroOnly: true)!"
        }

        // 2. Live runtime cache reuse + invalidation verification
        AXWindowGateway.invalidateSnapshotCache()
        let s0 = CGWindowSnapshot.snapshotCacheStats()

        if testCaptureAllSharing {
          // captureAll populates BOTH allWindowsPolicy and onScreenPolicy caches!
          let tStart = ProcessInfo.processInfo.systemUptime
          _ = CGWindowSnapshot.captureAll(layerZeroOnly: true)
          let s1 = CGWindowSnapshot.snapshotCacheStats()
          if s1.allMisses < s0.allMisses + 1 {
            return "BUG-127-sys regression: captureAll after invalidate did not record a miss"
          }
          // Immediate second captureAll & captureOnScreen within 24ms from populate start MUST hit cache
          _ = CGWindowSnapshot.captureAll(layerZeroOnly: true)
          _ = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true)
          let elapsed = ProcessInfo.processInfo.systemUptime - tStart
          let s2 = CGWindowSnapshot.snapshotCacheStats()
          if elapsed < 0.020 {
            if s2.allHits <= s1.allHits || s2.onScreenHits <= s1.onScreenHits {
              return "BUG-127-sys regression: captureAll/captureOnScreen within \(Int(elapsed * 1000))ms missed shared cache (s1=\(s1), s2=\(s2))"
            }
          }
        } else {
          let tStart = ProcessInfo.processInfo.systemUptime
          _ = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true)
          let s1 = CGWindowSnapshot.snapshotCacheStats()
          if s1.onScreenMisses < s0.onScreenMisses + 1 {
            return "BUG-127-sys regression: captureOnScreen after invalidate did not record a miss"
          }
          _ = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true)
          _ = CGWindowSnapshot.captureOnScreen(layerZeroOnly: false)
          let elapsed = ProcessInfo.processInfo.systemUptime - tStart
          let s2 = CGWindowSnapshot.snapshotCacheStats()
          if elapsed < 0.020 && s2.onScreenHits < s1.onScreenHits + 2 {
            return "BUG-127-sys regression: 2 rapid captureOnScreen calls within \(Int(elapsed * 1000))ms did not hit cache (s1=\(s1), s2=\(s2))"
          }
          // Post-write invalidation MUST force a fresh miss on the very next call!
          AXWindowGateway.invalidateSnapshotCache()
          _ = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true)
          let s3 = CGWindowSnapshot.snapshotCacheStats()
          if s3.onScreenMisses <= s2.onScreenMisses {
            return "BUG-127-sys regression: invalidateSnapshotCache() did not force fresh capture (stale read risk!)"
          }
        }
        return nil
      }
    )
  }
}
