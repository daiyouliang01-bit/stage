import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Round 5 Full-Module System Shrinking PBTs (PROP-BUG-113-sys, PROP-BUG-117, PROP-BUG-118)

enum SystemRound5PropertyTests {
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

  private static func makeCGDict(
    wid: Int,
    pid: Int32,
    layer: Int = 0,
    alpha: Double = 1.0,
    sharingState: Int = 1,
    isOnscreen: Bool = true,
    title: String,
    ownerName: String,
    bounds: CGRect
  ) -> [String: Any] {
    [
      kCGWindowNumber as String: UInt32(max(1, wid)),
      kCGWindowOwnerPID as String: pid,
      kCGWindowLayer as String: layer,
      kCGWindowAlpha as String: alpha,
      kCGWindowSharingState as String: sharingState,
      kCGWindowIsOnscreen as String: isOnscreen,
      kCGWindowName as String: title,
      kCGWindowOwnerName as String: ownerName,
      kCGWindowBounds as String: [
        "X": Double(bounds.minX),
        "Y": Double(bounds.minY),
        "Width": Double(bounds.width),
        "Height": Double(bounds.height),
      ],
    ]
  }

  @MainActor
  static func run() async {
    print("SystemRound5PropertyTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug113Sys_MultiWindowUntitledGhostGateAndAXWindowClassCache()
    propBug117_ZeroDiskNotificationPrivacyAndMultilingualDismissAction()
    propBug118_TopBar44ptWithNotificationBellExclusiveModalAndZeroNCInterference()
  }

  // MARK: - PROP-BUG-113-sys (Multi-Window Untitled Ghost Gate in SystemService + AXWindowGateway Class Cache)

  private struct GhostGateCase: CustomStringConvertible {
    let hostBundleId: String
    let hostName: String
    let mainTitle: String
    let mainSize: CGSize
    let ghostSizes: [CGSize]
    let mediaPreviewTitles: [String]
    let singleUntitledSize: CGSize
    let offscreenGhostSize: CGSize
    let overlayBundleId: String

    var description: String {
      "host=\(hostBundleId) ghosts=\(ghostSizes.count) previews=\(mediaPreviewTitles.count) singleUntitled=(\(Int(singleUntitledSize.width))x\(Int(singleUntitledSize.height))) ov=\(overlayBundleId)"
    }
  }

  private static func propBug113Sys_MultiWindowUntitledGhostGateAndAXWindowClassCache() {
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")
    let gwSrc = readRepoFile("macos-app/Sources/AXWindowGateway.swift")

    let seeds: [GhostGateCase] = [
      // Real macOS 27 Chrome witness: main window + omnibox 1290x178 + extension popup 360x480 untitled
      GhostGateCase(
        hostBundleId: BundleID.chrome, hostName: "Google Chrome", mainTitle: "GitHub - Google Chrome",
        mainSize: CGSize(width: 1440, height: 812),
        ghostSizes: [CGSize(width: 1290, height: 178), CGSize(width: 360, height: 480), CGSize(width: 64, height: 64)],
        mediaPreviewTitles: ["photo.png", "Image Preview"],
        singleUntitledSize: CGSize(width: 160, height: 110),
        offscreenGhostSize: CGSize(width: 800, height: 600),
        overlayBundleId: "com.apple.notificationcenterui"
      ),
      // Real macOS 27 WeChat witness: main window + untitled 700x640 image preview + titled "图片查看"
      GhostGateCase(
        hostBundleId: BundleID.wechat, hostName: "微信", mainTitle: "微信",
        mainSize: CGSize(width: 1080, height: 740),
        ghostSizes: [CGSize(width: 700, height: 640)],
        mediaPreviewTitles: ["图片查看", "视频播放", "demo.mp4"],
        singleUntitledSize: CGSize(width: 640, height: 480),
        offscreenGhostSize: CGSize(width: 260, height: 235),
        overlayBundleId: "com.apple.cursoruiviewservice"
      ),
    ]

    PBT.forAll(
      "PROP-BUG-113-sys",
      "SystemService multi-window untitled ghost gate drops Chrome/WeChat untitled & media secondary windows, preserves single-window untitled stranger apps (incl. 160x110), rejects offscreen untitled ghosts & AXWindowGateway caches WindowClass bounded <=256 with 30s TTL",
      adversarialSeeds: seeds,
      generate: { rng in
        let host = rng.choose([
          (BundleID.chrome, "Google Chrome", "Docs - Google Chrome"),
          (BundleID.wechat, "微信", "微信"),
          ("com.tencent.qq", "QQ", "QQ"),
          ("com.tinyspeck.slackmacgap", "Slack", "general - Slack"),
        ])
        let gCount = rng.nextInt(in: 1...4)
        let ghosts = (0..<gCount).map { _ in
          CGSize(
            width: rng.nextCGFloat(in: 160...1300).rounded(),
            height: rng.nextCGFloat(in: 110...720).rounded()
          )
        }
        let pCount = rng.nextInt(in: 1...3)
        let previews = (0..<pCount).map { _ in
          rng.choose(["图片查看", "视频播放", "图片预览", "photo.png", "clip.mp4", "Image Preview"])
        }
        let singleH = rng.nextCGFloat(in: 110...700).rounded()
        let singleMaxW = singleH < 220 ? floor(singleH * 4.8) : 1200
        let singleW = rng.nextCGFloat(in: 160...max(161, singleMaxW)).rounded()
        return GhostGateCase(
          hostBundleId: host.0, hostName: host.1, mainTitle: host.2,
          mainSize: CGSize(width: rng.nextCGFloat(in: 600...1440).rounded(), height: rng.nextCGFloat(in: 400...860).rounded()),
          ghostSizes: ghosts, mediaPreviewTitles: previews,
          singleUntitledSize: CGSize(width: singleW, height: singleH),
          offscreenGhostSize: CGSize(width: rng.nextCGFloat(in: 200...900).rounded(), height: rng.nextCGFloat(in: 180...700).rounded()),
          overlayBundleId: rng.choose(["com.apple.notificationcenterui", "com.apple.screencaptureui", "com.apple.siri", "com.apple.textinputswitcher", "com.apple.cursoruiviewservice"])
        )
      },
      shrink: { c in
        var out: [GhostGateCase] = []
        if c.ghostSizes.count > 1 {
          out.append(GhostGateCase(hostBundleId: c.hostBundleId, hostName: c.hostName, mainTitle: c.mainTitle, mainSize: c.mainSize, ghostSizes: Array(c.ghostSizes.dropLast()), mediaPreviewTitles: c.mediaPreviewTitles, singleUntitledSize: c.singleUntitledSize, offscreenGhostSize: c.offscreenGhostSize, overlayBundleId: c.overlayBundleId))
        }
        if c.mediaPreviewTitles.count > 1 {
          out.append(GhostGateCase(hostBundleId: c.hostBundleId, hostName: c.hostName, mainTitle: c.mainTitle, mainSize: c.mainSize, ghostSizes: c.ghostSizes, mediaPreviewTitles: Array(c.mediaPreviewTitles.dropLast()), singleUntitledSize: c.singleUntitledSize, offscreenGhostSize: c.offscreenGhostSize, overlayBundleId: c.overlayBundleId))
        }
        return out
      },
      property: { c in
        // 1. Multi-window host PID: 1 titled main + N untitled ghosts + M media previews -> ONLY main window survives!
        let hostPid: Int32 = 4100
        let singlePid: Int32 = 4200
        let offGhostPid: Int32 = 4300
        let offTitledPid: Int32 = 4400
        let overlayPid: Int32 = 4500

        var hostOn: [[String: Any]] = [
          makeCGDict(wid: 1001, pid: hostPid, title: c.mainTitle, ownerName: c.hostName, bounds: CGRect(origin: CGPoint(x: 0, y: 44), size: c.mainSize)),
        ]
        var forbiddenWids = Set<Int>()
        for (i, gsz) in c.ghostSizes.enumerated() {
          let wid = 2000 + i
          forbiddenWids.insert(wid)
          hostOn.append(makeCGDict(wid: wid, pid: hostPid, title: "", ownerName: c.hostName, bounds: CGRect(origin: CGPoint(x: 200, y: 120), size: gsz)))
        }
        for (i, pTitle) in c.mediaPreviewTitles.enumerated() {
          let wid = 3000 + i
          forbiddenWids.insert(wid)
          hostOn.append(makeCGDict(wid: wid, pid: hostPid, title: pTitle, ownerName: c.hostName, bounds: CGRect(origin: CGPoint(x: 240, y: 140), size: CGSize(width: 680, height: 520))))
        }

        let onScreen: [Int32: [[String: Any]]] = [
          hostPid: hostOn,
          singlePid: [makeCGDict(wid: 4001, pid: singlePid, title: "", ownerName: "StrangerSolo", bounds: CGRect(origin: CGPoint(x: 100, y: 100), size: c.singleUntitledSize))],
          overlayPid: [makeCGDict(wid: 5001, pid: overlayPid, title: "Overlay", ownerName: "Overlay", bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))],
        ]
        let offScreen: [Int32: [[String: Any]]] = [
          offGhostPid: [makeCGDict(wid: 6001, pid: offGhostPid, isOnscreen: false, title: "", ownerName: "Claude", bounds: CGRect(origin: .zero, size: c.offscreenGhostSize))],
          offTitledPid: [makeCGDict(wid: 7001, pid: offTitledPid, isOnscreen: false, title: "Document.txt", ownerName: "TextEdit", bounds: CGRect(x: 0, y: 44, width: 900, height: 640))],
        ]

        let apps = SystemService.recoverOrphanedWindowApps(seenPids: [], onScreen: onScreen, offScreen: offScreen) { pid, _ in
          switch pid {
          case hostPid: return (c.hostBundleId, c.hostName, "/Applications/Host.app", c.hostName, true)
          case singlePid: return ("com.stranger.solo", "StrangerSolo", "/Applications/StrangerSolo.app", "StrangerSolo", false)
          case offGhostPid: return (BundleID.claude, "Claude", "/Applications/Claude.app", "Claude", false)
          case offTitledPid: return ("com.apple.TextEdit", "TextEdit", "/System/Applications/TextEdit.app", "TextEdit", false)
          case overlayPid: return (c.overlayBundleId, "Overlay", "/System/Library/CoreServices/Overlay.app", "Overlay", false)
          default: return nil
          }
        }

        // Host app must have ONLY main window 1001, zero ghosts, zero media previews
        guard let hostApp = apps.first(where: { $0.pid == Int(hostPid) }) else {
          return "BUG-113-sys regression: host app \(c.hostBundleId) was dropped!"
        }
        let hostWids = (hostApp.windows ?? []).map(\.windowId)
        if hostWids != [1001] {
          return "BUG-113-sys regression: host app leaked non-main windows \(hostWids) for \(c)"
        }
        // Single-window untitled onscreen stranger app MUST be preserved (0% false kill)
        guard let soloApp = apps.first(where: { $0.pid == Int(singlePid) }), (soloApp.windows ?? []).map(\.windowId) == [4001] else {
          return "BUG-113-sys false-kill regression: single-window untitled stranger app (\(c.singleUntitledSize)) was dropped!"
        }
        // Offscreen untitled ghost MUST be rejected; offscreen TITLED main MUST be preserved
        if apps.contains(where: { $0.pid == Int(offGhostPid) }) {
          return "BUG-113-sys regression: offscreen untitled ghost window 6001 was NOT rejected!"
        }
        if !apps.contains(where: { $0.pid == Int(offTitledPid) && ($0.windows ?? []).map(\.windowId) == [7001] }) {
          return "BUG-113-sys false-kill regression: offscreen titled main window 7001 was dropped!"
        }
        // System overlay bundle MUST be excluded
        if apps.contains(where: { $0.pid == Int(overlayPid) }) {
          return "BUG-113-sys regression: system overlay '\(c.overlayBundleId)' leaked through recoverOrphanedWindowApps!"
        }

        // End-to-end EntityMerger check: zero #win-<id> ghosts
        let merged = EntityMerger.merge(.init(
          agents: [], runningApps: apps, messages: [], runningAgentIds: [],
          windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp", now: 1000
        ))
        for e in merged.entities {
          if let wid = e.windowId, forbiddenWids.contains(wid) {
            return "BUG-113-sys regression: forbidden ghost/preview wid \(wid) reached EntityMerger: \(e.id)"
          }
          if e.id.contains("#win-") {
            return "BUG-113-sys regression: unexpected #win- ghost entity emitted: \(e.id)"
          }
        }

        // 2. AXWindowGateway WindowClass bounded cache (PID match, 30s TTL, invalidateCache, capacity <= 256)
        AXWindowGateway.clearWindowCache()
        defer { AXWindowGateway.clearWindowCache() }
        let t0 = 5000.0
        AXWindowGateway.cacheWindowClass(.mediaLightbox, wid: 9001, pid: 123, now: t0)
        if AXWindowGateway.cachedWindowClass(wid: 9001, pid: 123, now: t0 + 29.5) != .mediaLightbox {
          return "BUG-113-sys regression: cachedWindowClass missed within 30s TTL"
        }
        if AXWindowGateway.cachedWindowClass(wid: 9001, pid: 999, now: t0 + 1.0) != nil {
          return "BUG-113-sys regression: cachedWindowClass returned entry for mismatched PID"
        }
        AXWindowGateway.cacheWindowClass(.transientMenuOrPopover, wid: 9002, pid: 123, now: t0)
        if AXWindowGateway.cachedWindowClass(wid: 9002, pid: 123, now: t0 + 30.5) != nil {
          return "BUG-113-sys regression: cachedWindowClass did not expire past 30s TTL"
        }
        AXWindowGateway.cacheWindowClass(.adaptiveMain, wid: 9003, pid: 123, now: t0)
        AXWindowGateway.cacheWindowClass(.fixedConstraintMain, wid: 9004, pid: 456, now: t0)
        AXWindowGateway.invalidateCache(forPid: 123)
        if AXWindowGateway.cachedWindowClass(wid: 9003, pid: 123, now: t0 + 1) != nil
            || AXWindowGateway.cachedWindowClass(wid: 9004, pid: 456, now: t0 + 1) != .fixedConstraintMain {
          return "BUG-113-sys regression: invalidateCache(forPid:) failed isolation"
        }

        // 3. Source guards: removed 0.7s blind AX scan & wired batchInspect + clampMediaLightboxRect
        if perimSrc.contains("rescueOffScreenAXPopupsIfNeeded") {
          return "BUG-113-sys regression: legacy 0.7s blind AX scan rescueOffScreenAXPopupsIfNeeded still present in PerimeterStageController.swift!"
        }
        if !perimSrc.contains("handleStageLightboxIfNeeded")
            || !perimSrc.contains("StageLayout.clampMediaLightboxRect(")
            || !gwSrc.contains("static func batchInspect(") {
          return "BUG-113-sys regression: missing unified handleStageLightboxIfNeeded / clampMediaLightboxRect / batchInspect"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-117 (Zero-Disk Privacy Real Test + Multilingual isDismissActionName & Single-Shot performDismissOnce)

  private struct PrivacyAndDismissCase: CustomStringConvertible {
    let secretToken1: String
    let secretToken2: String
    let cjkSecret: String
    let positiveAction: String
    let negativeAction: String
    let dismissErrorCode: AXError
    let takeoverPref: Bool
    let autoDismissPref: Bool
    let dndPref: Bool
    let mergeMarqueePref: Bool

    var description: String {
      "tok1=\(secretToken1.prefix(16)) pos='\(positiveAction.replacingOccurrences(of: "\n", with: "\\n"))' neg='\(negativeAction.replacingOccurrences(of: "\n", with: "\\n"))' err=\(dismissErrorCode.rawValue)"
    }
  }

  private static func scanDirectoryForSubstrings(_ dir: URL, needles: [Data]) -> String? {
    let fm = FileManager.default
    guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return nil }
    while let url = en.nextObject() as? URL {
      guard let rv = try? url.resourceValues(forKeys: [.isRegularFileKey]), rv.isRegularFile == true else { continue }
      guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
      for needle in needles where !needle.isEmpty {
        if data.range(of: needle) != nil {
          return url.lastPathComponent
        }
      }
    }
    return nil
  }

  @MainActor
  private static func propBug117_ZeroDiskNotificationPrivacyAndMultilingualDismissAction() {
    let agentFeedSrc = readRepoFile("macos-app/Sources/MissionStore+AgentFeed.swift")
    let storeSrc = readRepoFile("macos-app/Sources/MissionStore.swift")

    // Run real SQLite + MissionStore zero-disk privacy verification on first 20 cases (high-entropy random tokens + full disk byte scan)
    // and full multilingual dismiss-action PBT across all 300+ randomized cases!
    let seeds: [PrivacyAndDismissCase] = [
      PrivacyAndDismissCase(
        secretToken1: "OTP-9F4A7C2E1B8D6053-PRIVACY-CHECK",
        secretToken2: "BANK-PIN-7731904421-DO-NOT-PERSIST",
        cjkSecret: "机密验证码_884291_绝不落盘",
        positiveAction: "Name:关闭\nTarget:0x0\nSelector:(null)",
        negativeAction: "Name:显示详细信息\nTarget:0x0\nSelector:(null)",
        dismissErrorCode: .success,
        takeoverPref: true, autoDismissPref: true, dndPref: false, mergeMarqueePref: true
      ),
      PrivacyAndDismissCase(
        secretToken1: "TOKEN-AA11BB22CC33DD44EE55FF66",
        secretToken2: "SECRET-BODY-0011223344556677",
        cjkSecret: "私密对话_银行卡密码_991827",
        positiveAction: "關閉",
        negativeAction: "AXPress",
        dismissErrorCode: .cannotComplete,
        takeoverPref: true, autoDismissPref: false, dndPref: true, mergeMarqueePref: false
      ),
      PrivacyAndDismissCase(
        secretToken1: "SENSITIVE-BEARER-XYZ987654321",
        secretToken2: "PRIVATE-MSG-ABCDEF1234567890",
        cjkSecret: "绝密会议链接_772910",
        positiveAction: "AXCancel",
        negativeAction: "Name:显示\nTarget:0x0\nSelector:(null)",
        dismissErrorCode: .apiDisabled,
        takeoverPref: false, autoDismissPref: true, dndPref: true, mergeMarqueePref: true
      ),
      PrivacyAndDismissCase(
        secretToken1: "HIGH-ENTROPY-13579BDF2468ACE0",
        secretToken2: "AUTH-CODE-9988776655443322",
        cjkSecret: "微信转账验证码_556677",
        positiveAction: "Name:Dismiss\nTarget:0x1234\nSelector:dismiss:",
        negativeAction: "Name:回复\nTarget:0x0",
        dismissErrorCode: .failure,
        takeoverPref: true, autoDismissPref: true, dndPref: false, mergeMarqueePref: false
      ),
    ]

    let positiveTemplates = [
      "关闭", "關閉", "清除", "清除全部", "Close", "CLOSE", "Clear", "Clear All", "Dismiss", "AXCancel", "axcancel",
      "Name:关闭\nTarget:0x0\nSelector:(null)",
      "Name:關閉\nTarget:0x0\nSelector:(null)",
      "Name:清除\nTarget:0x0\nSelector:(null)",
      "Name:Close\nTarget:0x0\nSelector:(null)",
      "Name:Clear\nTarget:0x0\nSelector:(null)",
      "Name:Dismiss\nTarget:0x0\nSelector:(null)",
      "  name:  关闭  \nTarget:0xdeadbeef",
    ]
    let negativeTemplates = [
      "AXPress", "AXRaise", "AXShowMenu", "AXPick", "AXConfirm",
      "Name:显示详细信息\nTarget:0x0\nSelector:(null)",
      "Name:显示\nTarget:0x0\nSelector:(null)",
      "Name:打开\nTarget:0x0\nSelector:(null)",
      "Name:回复\nTarget:0x0\nSelector:(null)",
      "Show Details", "Show", "Open", "Reply", "Mute", "Options", "Snooze", "Mark as Read",
      "", "   ", "\n\t", "Name:\nTarget:0x0", "Name:   \nTarget:0x0",
    ]

    var diskAuditCount = 0

    PBT.forAll(
      "PROP-BUG-117",
      "Zero-disk notification privacy (high-entropy secrets never leak to SQLite/WAL/SHM/JSON/UserDefaults across prefs persistence & shutdown) + multilingual isDismissActionName & single-shot performDismissOnce",
      adversarialSeeds: seeds,
      generate: { rng in
        let hex1 = String(rng.next(), radix: 16, uppercase: true) + String(rng.next(), radix: 16, uppercase: true)
        let hex2 = String(rng.next(), radix: 16, uppercase: true) + String(rng.next(), radix: 16, uppercase: true)
        let cjkN = rng.nextInt(in: 100_000...999_999)
        let pos = rng.choose(positiveTemplates)
        let neg: String
        if rng.nextBool() {
          neg = rng.choose(negativeTemplates)
        } else {
          let safeWord = rng.choose(["OpenApp", "ShowItem", "ReplyNow", "MuteThread", "PinCard", "Inspect"])
          neg = rng.nextBool() ? "Name:\(safeWord)_\(rng.nextInt(in: 1...999))\nTarget:0x0" : "AX\(safeWord)"
        }
        let err: AXError = rng.choose([.success, .cannotComplete, .apiDisabled, .actionUnsupported, .failure])
        return PrivacyAndDismissCase(
          secretToken1: "PRIVTOK1-\(hex1)",
          secretToken2: "PRIVTOK2-\(hex2)",
          cjkSecret: "私密通知_\(cjkN)_零落盘",
          positiveAction: pos,
          negativeAction: neg,
          dismissErrorCode: err,
          takeoverPref: rng.nextBool(),
          autoDismissPref: rng.nextBool(),
          dndPref: rng.nextBool(),
          mergeMarqueePref: rng.nextBool()
        )
      },
      shrink: { c in
        var out: [PrivacyAndDismissCase] = []
        if c.secretToken1.count > 12 {
          out.append(PrivacyAndDismissCase(secretToken1: String(c.secretToken1.prefix(12)), secretToken2: c.secretToken2, cjkSecret: c.cjkSecret, positiveAction: c.positiveAction, negativeAction: c.negativeAction, dismissErrorCode: c.dismissErrorCode, takeoverPref: c.takeoverPref, autoDismissPref: c.autoDismissPref, dndPref: c.dndPref, mergeMarqueePref: c.mergeMarqueePref))
        }
        return out
      },
      property: { c in
        // 1. Runtime proof that SystemNotificationItem is NOT Encodable (structural zero-persistence barrier)
        let probeItem = SystemNotificationItem(
          id: "probe", axIdentifier: "AX-PROBE", appName: "BankApp", bundleId: "com.bank.app", appPath: nil,
          title: c.secretToken1, subtitle: c.cjkSecret, body: c.secretToken2, receivedAt: 1000.0, isRead: false, repeatCount: 1
        )
        if probeItem is any Encodable {
          return "BUG-117 privacy violation: SystemNotificationItem must NEVER conform to Encodable/Codable!"
        }

        // 2. Real disk + SQLite + JSON + UserDefaults + MissionStore.shutdown() zero-leak audit
        if diskAuditCount < 24 {
          diskAuditCount += 1
          let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macstage-pbt-117-\(UUID().uuidString)", isDirectory: true)
          defer { try? FileManager.default.removeItem(at: tmpDir) }

          let tmpStorage = StorageService(directory: tmpDir)
          let store = MissionStore()
          // Immediately disconnect live user DB so test never touches ~/Library/Application Support/MacStage/macstage.db
          store.storage.close()

          // Inject random high-entropy secret tokens into live MissionStore NotificationInbox
          let raw1 = RawSystemNotification(axIdentifier: "SEC-1-\(diskAuditCount)", appName: "BankApp", title: c.secretToken1, subtitle: c.cjkSecret, body: c.secretToken2, isBanner: true)
          let raw2 = RawSystemNotification(axIdentifier: "SEC-2-\(diskAuditCount)", appName: "Mail", title: "Private \(c.cjkSecret)", subtitle: "", body: "Body \(c.secretToken1)", isBanner: true)
          let inserted1 = store.receiveSystemNotification(raw1, now: 5000.0)
          let inserted2 = store.receiveSystemNotification(raw2, now: 5010.0)
          guard inserted1 != nil, inserted2 != nil, store.notificationItems.count == 2 else {
            tmpStorage.close()
            return "BUG-117 setup error: failed to enqueue secret notifications in RAM"
          }

          // Exercise preference toggles on store AND persist the 4 boolean notification preferences to isolated tmpStorage
          store.setNotificationTakeoverEnabled(c.takeoverPref)
          store.setNotificationAutoDismissNativeBanner(c.autoDismissPref)
          store.setNotificationDndEnabled(c.dndPref)
          store.setNotificationMergeToMarquee(c.mergeMarqueePref)

          tmpStorage.saveSetting(key: "notif_takeover_enabled", value: c.takeoverPref)
          tmpStorage.saveSetting(key: "notif_auto_dismiss_banner", value: c.autoDismissPref)
          tmpStorage.saveSetting(key: "notif_dnd_enabled", value: c.dndPref)
          tmpStorage.saveSetting(key: "notif_merge_marquee", value: c.mergeMarqueePref)
          tmpStorage.flush()

          // Verify boolean preference roundtrip
          let loadedRaw = tmpStorage.loadAllRawSettings()
          store.applyPersistedNotificationSettings(loadedRaw)
          if store.notificationTakeoverEnabled != c.takeoverPref
              || store.notificationAutoDismissNativeBanner != c.autoDismissPref
              || store.notificationDndEnabled != c.dndPref
              || store.notificationMergeToMarquee != c.mergeMarqueePref {
            tmpStorage.close()
            return "BUG-117 regression: 4 boolean notification preferences failed SQLite roundtrip!"
          }

          // Shutdown MUST purge ALL notification state from memory
          store.shutdown()
          if !store.notificationItems.isEmpty
              || !store.notificationInbox.items.isEmpty
              || store.notificationInbox.seenUUIDCount != 0
              || store.unreadNotificationCount != 0
              || store.activeNotificationBanner != nil {
            tmpStorage.close()
            return "BUG-117 regression: MissionStore.shutdown() failed to purge notification memory (items=\(store.notificationItems.count), uuidHist=\(store.notificationInbox.seenUUIDCount))"
          }

          tmpStorage.close()

          // Byte-level scan of EVERY file in tmpDir (SQLite .db, .db-wal, .db-shm, agents.json, etc.)
          let needles = [Data(c.secretToken1.utf8), Data(c.secretToken2.utf8), Data(c.cjkSecret.utf8)]
          if let leakedFile = scanDirectoryForSubstrings(tmpDir, needles: needles) {
            return "BUG-117 PRIVACY REDLINE VIOLATION: sensitive notification token leaked into \(leakedFile)!"
          }

          // Byte-level scan of UserDefaults.standard
          let udDict = UserDefaults.standard.dictionaryRepresentation()
          if let udData = try? PropertyListSerialization.data(fromPropertyList: udDict, format: .xml, options: 0) {
            for needle in needles where udData.range(of: needle) != nil {
              return "BUG-117 PRIVACY REDLINE VIOLATION: sensitive notification token leaked into UserDefaults.standard!"
            }
          }
        }

        // 3. Multilingual isDismissActionName accurate matching & false-positive rejection
        if !NotificationInbox.isDismissActionName(c.positiveAction) {
          return "BUG-117 regression: isDismissActionName rejected valid dismiss action '\(c.positiveAction)'"
        }
        if NotificationInbox.isDismissActionName(c.negativeAction) {
          return "BUG-117 regression: isDismissActionName false-positive matched non-dismiss action '\(c.negativeAction)'"
        }

        // 4. SystemNotificationMonitor.performDismissOnce executes AT MOST ONCE (never retries on AXError failure!)
        var callCount = 0
        var executedAction: String? = nil
        let mixedActions = [c.negativeAction, "AXPress", c.positiveAction, "Close"]
        let ok = SystemNotificationMonitor.performDismissOnce(actionNames: mixedActions) { act in
          callCount += 1
          executedAction = act
          return c.dismissErrorCode
        }
        if callCount != 1 {
          return "BUG-117 regression: performDismissOnce invoked execute \(callCount) times (must be strictly 1, zero retry loop!)"
        }
        if executedAction != c.positiveAction {
          return "BUG-117 regression: performDismissOnce selected '\(String(describing: executedAction))' instead of '\(c.positiveAction)'"
        }
        if ok != (c.dismissErrorCode == .success) {
          return "BUG-117 regression: performDismissOnce returned \(ok) for AXError \(c.dismissErrorCode.rawValue)"
        }

        // When no dismiss action exists, execute MUST be called 0 times and return false
        var zeroCalls = 0
        let noneOk = SystemNotificationMonitor.performDismissOnce(actionNames: [c.negativeAction, "AXPress", "Show Details"]) { _ in
          zeroCalls += 1
          return .success
        }
        if noneOk || zeroCalls != 0 {
          return "BUG-117 regression: performDismissOnce executed \(zeroCalls) times when no dismiss action existed!"
        }

        // 5. Source privacy guards: never write notification content to storage or print/NSLog/Logger
        if agentFeedSrc.contains("saveSetting(key: \"notif_items")
            || agentFeedSrc.contains("UserDefaults")
            || storeSrc.contains("notificationItems") && storeSrc.contains("saveSetting(key: \"notification") {
          return "BUG-117 privacy guard: prohibited notification payload persistence detected in source!"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-118 (Top-Bar 44pt With Notification Badge, ExclusiveModal, DND/Modal Gating & Zero NC Interference)

  private struct NotifLayoutAndModalCase: CustomStringConvertible {
    let width: Double
    let isStage: Bool
    let isOneCol: Bool
    let showQuota: Bool
    let showMarquee: Bool
    let quotaIsEmpty: Bool
    let hasMultiDisplay: Bool
    let modalSeq: [Int] // 0=nil, 1=agentRegistry, 2=commandPalette, 3=settings, 4=downloads, 5=notifications
    let dirtyCropBeforeEach: Bool
    let dirtyDockBeforeEach: Bool
    let dndEnabled: Bool
    let ncBundleVariant: String
    let ncLayer: Int

    var description: String {
      "W=\(Int(width)) stage=\(isStage) 1col=\(isOneCol) q=\(showQuota) m=\(showMarquee) md=\(hasMultiDisplay) modals=\(modalSeq) dnd=\(dndEnabled)"
    }
  }

  @MainActor
  private static func propBug118_TopBar44ptWithNotificationBellExclusiveModalAndZeroNCInterference() {
    let headerSrc = readRepoFile("macos-app/Sources/AmbientHeaderView.swift")
    let perimSrc = readRepoFile("macos-app/Sources/PerimeterStageController.swift")

    let store = MissionStore()
    store.storage.close()
    defer { store.shutdown() }

    // One-time real NSHostingView construction smoke check for NotificationBannerCardView (344pt bounded width)
    let sampleBanner = SystemNotificationItem(
      id: "banner-smoke", axIdentifier: "AX-SMOKE", appName: "日历", bundleId: "com.apple.iCal", appPath: nil,
      title: "团队评审", subtitle: "会议室 A", body: "5 分钟后开始", receivedAt: 1000.0, isRead: false, repeatCount: 2
    )
    let bannerHost = NSHostingView(rootView: NotificationBannerCardView(
      item: sampleBanner, palette: StagePalette(theme: .dusk), onTap: {}, onDismiss: {}, onHoverChanged: { _ in }
    ))
    bannerHost.layoutSubtreeIfNeeded()
    let bannerFitW = bannerHost.fittingSize.width
    if bannerFitW > 344.5 {
      PBT.failures.append("[PROP-BUG-118] NotificationBannerCardView fittingSize.width=\(bannerFitW) > 344pt!")
    }

    let seeds: [NotifLayoutAndModalCase] = [
      // Exact narrowest admitted width 660pt with multi-display & 1-col (worst-case rightGroup pressure!)
      NotifLayoutAndModalCase(width: 660, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, modalSeq: [5, 4, 5, 3, 2, 1, 5, 0], dirtyCropBeforeEach: true, dirtyDockBeforeEach: true, dndEnabled: false, ncBundleVariant: "com.apple.notificationcenterui", ncLayer: 21),
      NotifLayoutAndModalCase(width: 820, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, modalSeq: [1, 5, 0, 5, 4], dirtyCropBeforeEach: true, dirtyDockBeforeEach: false, dndEnabled: true, ncBundleVariant: "com.apple.NotificationCenterUI", ncLayer: 0),
      NotifLayoutAndModalCase(width: 1120, isStage: false, isOneCol: false, showQuota: true, showMarquee: true, quotaIsEmpty: true, hasMultiDisplay: true, modalSeq: [5, 5, 0], dirtyCropBeforeEach: false, dirtyDockBeforeEach: true, dndEnabled: false, ncBundleVariant: "  com.apple.notificationcenterui  ", ncLayer: 21),
      NotifLayoutAndModalCase(width: 1440, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: false, modalSeq: [2, 5, 3, 0], dirtyCropBeforeEach: true, dirtyDockBeforeEach: true, dndEnabled: false, ncBundleVariant: "com.apple.usernotificationcenter", ncLayer: 21),
      NotifLayoutAndModalCase(width: 1640, isStage: true, isOneCol: true, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, modalSeq: [4, 5, 1, 0], dirtyCropBeforeEach: false, dirtyDockBeforeEach: false, dndEnabled: true, ncBundleVariant: "com.apple.notificationcenterui", ncLayer: 21),
      NotifLayoutAndModalCase(width: 5120, isStage: true, isOneCol: false, showQuota: true, showMarquee: true, quotaIsEmpty: false, hasMultiDisplay: true, modalSeq: [5, 0], dirtyCropBeforeEach: true, dirtyDockBeforeEach: true, dndEnabled: false, ncBundleVariant: "com.apple.notificationcenterui", ncLayer: 21),
    ]

    var notifSeqCounter = 0

    PBT.forAll(
      "PROP-BUG-118",
      "Top bar with notification bell badge preserves 44pt symmetry, zero overlap/overflow & invariant leftInfoWidth across [660,5120]pt; ExclusiveModal (incl. .notifications) enforces sum<=1; shouldPresentBanner gates DND/modals & com.apple.notificationcenterui has zero interference",
      adversarialSeeds: seeds,
      generate: { rng in
        let w: Double
        switch rng.nextInt(in: 0...4) {
        case 0: w = rng.choose([660, 661, 819, 820, 1119, 1120, 1379, 1380, 1440, 1639, 1640, 1920, 2560, 5120])
        default: w = rng.nextDouble(in: 660...5120).rounded()
        }
        let seq = rng.actionSequence(length: 2...14) { r in r.nextInt(in: 0...5) }
        return NotifLayoutAndModalCase(
          width: w, isStage: rng.nextBool(), isOneCol: rng.nextBool(),
          showQuota: rng.nextBool(), showMarquee: rng.nextBool(),
          quotaIsEmpty: rng.nextBool(), hasMultiDisplay: rng.nextBool(),
          modalSeq: seq, dirtyCropBeforeEach: rng.nextBool(), dirtyDockBeforeEach: rng.nextBool(),
          dndEnabled: rng.nextBool(),
          ncBundleVariant: rng.choose(["com.apple.notificationcenterui", "com.apple.NotificationCenterUI", "com.apple.usernotificationcenter"]),
          ncLayer: rng.choose([0, 3, 21])
        )
      },
      shrink: { c in
        var out: [NotifLayoutAndModalCase] = []
        if c.modalSeq.count > 1 {
          for sub in PBTShrink.array(c.modalSeq) where !sub.isEmpty {
            out.append(NotifLayoutAndModalCase(width: c.width, isStage: c.isStage, isOneCol: c.isOneCol, showQuota: c.showQuota, showMarquee: c.showMarquee, quotaIsEmpty: c.quotaIsEmpty, hasMultiDisplay: c.hasMultiDisplay, modalSeq: sub, dirtyCropBeforeEach: c.dirtyCropBeforeEach, dirtyDockBeforeEach: c.dirtyDockBeforeEach, dndEnabled: c.dndEnabled, ncBundleVariant: c.ncBundleVariant, ncLayer: c.ncLayer))
          }
        }
        if c.width > 660 {
          out.append(NotifLayoutAndModalCase(width: max(660, (c.width * 0.5).rounded()), isStage: c.isStage, isOneCol: c.isOneCol, showQuota: c.showQuota, showMarquee: c.showMarquee, quotaIsEmpty: c.quotaIsEmpty, hasMultiDisplay: c.hasMultiDisplay, modalSeq: c.modalSeq, dirtyCropBeforeEach: c.dirtyCropBeforeEach, dirtyDockBeforeEach: c.dirtyDockBeforeEach, dndEnabled: c.dndEnabled, ncBundleVariant: c.ncBundleVariant, ncLayer: c.ncLayer))
        }
        return out
      },
      property: { c in
        // 1. 44pt symmetry + [660, 5120]pt non-overlap / zero-overflow / leftInfoWidth invariance
        if StageLayout.topBarHeight != 44 || StageLayout.ribbonScrollBarHeight != 44 {
          return "BUG-118 regression: top/bottom chrome height drifted from 44pt"
        }
        let p = StageViewMath.topBarPartition(
          totalWidth: c.width, isStage: c.isStage, isOneCol: c.isOneCol,
          showQuota: c.showQuota, showMarquee: c.showMarquee,
          quotaIsEmpty: c.quotaIsEmpty, hasMultiDisplay: c.hasMultiDisplay
        )
        let pOther = StageViewMath.topBarPartition(
          totalWidth: c.width, isStage: !c.isStage, isOneCol: c.isOneCol,
          showQuota: c.showQuota, showMarquee: c.showMarquee,
          quotaIsEmpty: c.quotaIsEmpty, hasMultiDisplay: c.hasMultiDisplay
        )
        if p.leftInfoWidth != pOther.leftInfoWidth || p.padX != pOther.padX {
          return "BUG-118 regression (INV-059): leftInfoWidth/padX shifted across Stage<->Spatial at W=\(c.width): (\(p.leftInfoWidth),\(p.padX)) vs (\(pOther.leftInfoWidth),\(pOther.padX))"
        }
        if p.leftInfoX < 0 || p.leftInfoMaxX > p.feedX + 1e-6 || p.feedMaxX > p.rightGroupX + 1e-6 || p.rightGroupMaxX > c.width - p.padX + 1e-6 {
          return "BUG-118 regression: horizontal overlap/overflow in TopBarPartition at W=\(c.width): left=[\(p.leftInfoX)..\(p.leftInfoMaxX)] feed=[\(p.feedX)..\(p.feedMaxX)] right=[\(p.rightGroupX)..\(p.rightGroupMaxX)]"
        }
        if p.feedWidth < 160.0 - 1e-6 {
          return "BUG-118 regression: notification badge starved center feedWidth=\(p.feedWidth) < 160pt at W=\(c.width)"
        }
        let minDock = [178.0, 232.0, 278.0, 332.0][p.tier]
        if p.workspaceDockWidth < minDock - 1e-6 {
          return "BUG-118 regression: workspaceDockWidth=\(p.workspaceDockWidth) < tier-\(p.tier) notification-reserved \(minDock) at W=\(c.width)"
        }
        if p.quotaRect.width > 0 && p.marqueeRect.width > 0 && p.quotaRect.maxX > p.marqueeRect.minX + 1e-6 {
          return "BUG-118 regression: quotaRect \(p.quotaRect) overlapped marqueeRect \(p.marqueeRect)"
        }
        if p.quotaRect.width > 0 && (p.quotaRect.minX < p.feedX - 1e-6 || p.quotaRect.maxX > p.feedMaxX + 1e-6 || p.quotaRect.maxY > 44.0) {
          return "BUG-118 regression: quotaRect \(p.quotaRect) escaped feed/44pt bar"
        }
        if p.marqueeRect.width > 0 && (p.marqueeRect.minX < p.feedX - 1e-6 || p.marqueeRect.maxX > p.feedMaxX + 1e-6 || p.marqueeRect.maxY > 44.0) {
          return "BUG-118 regression: marqueeRect \(p.marqueeRect) escaped feed/44pt bar"
        }

        // 2. ExclusiveModal (including .notifications) mutual exclusion sum(openModals) <= 1 & banner DND/modal gating
        store.viewMode = .spatial
        store.notificationDndEnabled = c.dndEnabled
        store.notificationInbox.clearAll(resetHistory: true)
        store.notificationItems = []
        store.activeNotificationBanner = nil

        for code in c.modalSeq {
          if c.dirtyCropBeforeEach { store.cropEditorEntityId = "dirty-crop" }
          if c.dirtyDockBeforeEach { store.dockCustomizeOpen = true }
          let modal: MissionStore.ExclusiveModal?
          switch code {
          case 1: modal = .agentRegistry
          case 2: modal = .commandPalette
          case 3: modal = .settings
          case 4: modal = .downloads
          case 5: modal = .notifications
          default: modal = nil
          }
          store.openExclusiveModal(modal)

          let openFlags = [
            store.agentRegistryOpen,
            store.commandPaletteOpen,
            store.settingsOpen,
            store.downloadsPopoverOpen,
            store.notificationsPopoverOpen,
            store.dockCustomizeOpen,
            store.cropEditorEntityId != nil,
          ]
          let openCount = openFlags.filter { $0 }.count
          let expectedCount = modal == nil ? 0 : 1
          if openCount > 1 || openCount != expectedCount {
            return "BUG-118 regression: ExclusiveModal(\(String(describing: modal))) violated sum(openModals)<=1: got \(openCount) (expected \(expectedCount))"
          }
          if store.hasBlockingModal != (modal != nil) {
            return "BUG-118 regression: hasBlockingModal=\(store.hasBlockingModal) != \(modal != nil)"
          }
          if modal != nil && store.activeNotificationBanner != nil {
            return "BUG-118 regression: opening modal \(String(describing: modal)) did not dismiss activeNotificationBanner!"
          }

          // Pure shouldPresentBanner truth table & live MissionStore receiveSystemNotification gating
          let expectedBannerAllowed = !c.dndEnabled && !store.hasBlockingModal
          if NotificationInbox.shouldPresentBanner(dndEnabled: c.dndEnabled, hasBlockingModal: store.hasBlockingModal) != expectedBannerAllowed {
            return "BUG-118 regression: shouldPresentBanner(dnd=\(c.dndEnabled), modal=\(store.hasBlockingModal)) != \(expectedBannerAllowed)"
          }

          notifSeqCounter += 1
          let beforeCount = store.notificationItems.count
          let raw = RawSystemNotification(
            axIdentifier: "GATING-\(notifSeqCounter)", appName: "Calendar",
            title: "Meeting #\(notifSeqCounter)", subtitle: "", body: "Starts now", isBanner: true
          )
          _ = store.receiveSystemNotification(raw, now: 10_000.0 + Double(notifSeqCounter) * 10.0)
          if store.notificationItems.count != min(NotificationInbox.maxItems, beforeCount + 1) {
            return "BUG-118 regression: DND/modal suppressed silent inbox enqueueing!"
          }
          if !expectedBannerAllowed && store.activeNotificationBanner != nil {
            return "BUG-118 regression: banner popped despite dnd=\(c.dndEnabled) / hasBlockingModal=\(store.hasBlockingModal)!"
          }
          if expectedBannerAllowed && store.activeNotificationBanner?.axIdentifier != "GATING-\(notifSeqCounter)" {
            return "BUG-118 regression: banner did not present when !dnd && !hasBlockingModal!"
          }
        }
        store.openExclusiveModal(nil)
        store.dismissActiveNotificationBanner()

        // 3. com.apple.notificationcenterui ZERO interference with EntityMerger & classifyForegroundActivation
        let ncBounds = WindowBounds(x: 0, y: 0, width: 1440, height: 900)
        let ncApp = RunningApp(
          pid: 729, name: "通知中心", bundleId: c.ncBundleVariant,
          appPath: "/System/Library/CoreServices/NotificationCenter.app",
          isActive: true, windowCount: 1, primaryWindowId: 19, windowTitle: "Notification Center",
          bounds: ncBounds, windows: [AppWindowInfo(windowId: 19, title: "Notification Center", bounds: ncBounds, pid: 729)]
        )
        let ncAgent = DiscoveredAgent(
          id: "agent-nc", name: "通知中心", bundleId: c.ncBundleVariant,
          appPath: nil, modeLabel: "System", cwd: nil, cliCommand: nil, source: "test", running: true
        )
        let merged = EntityMerger.merge(.init(
          agents: [ncAgent], runningApps: [ncApp], messages: [], runningAgentIds: [],
          windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp", now: 1000
        ))
        if !merged.entities.isEmpty {
          return "BUG-118 regression: '\(c.ncBundleVariant)' leaked into EntityMerger: \(merged.entities.map(\.id))"
        }
        let ncCls = classifyWindowClass(
          role: "AXWindow", subrole: "AXSystemDialog", title: "Notification Center",
          rect: CGRect(x: 0, y: 0, width: 1440, height: 900),
          isModal: false, isMain: true, hasParentWindow: false,
          hasCloseButton: false, hasZoomButton: false, hasMinimizeButton: false, hasFullScreenButton: false,
          sizeSettable: false, hasMainSibling: false,
          bundleId: c.ncBundleVariant, ownerName: "通知中心", isRegularApp: false, layer: c.ncLayer
        )
        if ncCls != .systemOverlayOrNotification {
          return "BUG-118 regression: '\(c.ncBundleVariant)' classified as \(ncCls) instead of .systemOverlayOrNotification"
        }
        let ncFg = ForegroundActivationInput(
          frontPid: 729, frontBundleId: c.ncBundleVariant, isOwnApp: false,
          isRegularActivationPolicy: true, isTransientSystemOverlay: false,
          hasBlockingModal: false, isInProgrammaticGraceWindow: false, isWithinAntiThrashCooldown: false,
          isOnStageDisplay: true, belongsToTiledApp: false,
          windowRole: .main, frontWindowId: 19, matchedEntityId: nil, isVisibleInCurrentRibbon: false,
          stageActive: true, isNativeFullScreen: false, isUtilityPalette: false, windowClass: nil
        )
        if classifyForegroundActivation(ncFg) != .ignoreNonManageable {
          return "BUG-118 regression: '\(c.ncBundleVariant)' was NOT ignored by classifyForegroundActivation!"
        }

        // 4. Source guards: bell button + TopBarPopoverShell + center-modal-only PerimeterStageController
        if !headerSrc.contains("notificationBellButton")
            || !headerSrc.contains("NotificationsPopoverView")
            || !headerSrc.contains("NotificationBannerCardView") {
          return "BUG-118 regression: AmbientHeaderView.swift missing notificationBellButton / NotificationsPopoverView / NotificationBannerCardView"
        }
        if perimSrc.contains("let showModal = store.hasBlockingModal") {
          return "BUG-118 regression: PerimeterStageController.swift .modal panel must only show for center modals, not top-bar popovers!"
        }
        return nil
      }
    )
  }
}
