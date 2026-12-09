import CoreGraphics
import Darwin
import Foundation

// MARK: - Round 5 Pure Core Shrinking Property-Based Tests (PROP-BUG-111 .. PROP-BUG-116)

enum Round5CorePropertyTests {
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

  private static func isFiniteRect(_ r: CGRect) -> Bool {
    StageLayout.isFiniteRect(r)
  }

  static func run() {
    print("Round5CorePropertyTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug111_TransientMenusPopoversAndSystemOverlaysNeverGhostOrAdopt()
    propBug112_MediaLightboxNoEntityNoStealAndClampMediaLightboxLaws()
    propBug113_PreAXClassifyCompletenessAndZeroFalseKills()
    propBug114_HostedLightboxZOrderExemptionAndAnchorProtection()
    propBug115_FiveClassPartitionAndSwiftRustClampMediaLightboxParity()
    propBug116_NotificationInboxBoundedRingDualDedupSelfLoopAndMacOS27Parsing()
  }

  // MARK: - PROP-BUG-111 (Transient Menus / Chrome Popups / Omnibox / System Overlays)

  private enum TransientKind: Int, CaseIterable, CustomStringConvertible {
    case chromeOmniboxFlatBar = 0
    case chromeExtensionPopover
    case chromeBorderlessSubPopup
    case chromeContextMenu
    case chromeTooltip
    case borderlessTinyToolbar
    case utilityPalette
    case systemOverlayBundle
    case nonZeroLayerWindow
    case nonRegularProcessWindow

    var description: String {
      switch self {
      case .chromeOmniboxFlatBar: return "chromeOmniboxFlatBar"
      case .chromeExtensionPopover: return "chromeExtensionPopover"
      case .chromeBorderlessSubPopup: return "chromeBorderlessSubPopup"
      case .chromeContextMenu: return "chromeContextMenu"
      case .chromeTooltip: return "chromeTooltip"
      case .borderlessTinyToolbar: return "borderlessTinyToolbar"
      case .utilityPalette: return "utilityPalette"
      case .systemOverlayBundle: return "systemOverlayBundle"
      case .nonZeroLayerWindow: return "nonZeroLayerWindow"
      case .nonRegularProcessWindow: return "nonRegularProcessWindow"
      }
    }
  }

  private struct TransientWindowCase: CustomStringConvertible {
    let kind: TransientKind
    let bundleId: String
    let ownerName: String
    let role: String
    let subrole: String
    let title: String
    let rect: CGRect
    let layer: Int
    let isRegularApp: Bool
    let hasMainSibling: Bool
    let transientWid: Int

    var description: String {
      "kind=\(kind) bid='\(bundleId)' role='\(role)' sub='\(subrole)' title='\(title)' rect=(\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width))x\(Int(rect.height))) L=\(layer) reg=\(isRegularApp)"
    }
  }

  private static let systemOverlayBundles: [String] = [
    "com.apple.notificationcenterui",
    "com.apple.NotificationCenterUI",
    "com.apple.screencaptureui",
    "com.apple.screencapture",
    "com.apple.siri",
    "com.apple.siri.launcher",
    "com.apple.siri.embeddedspeech",
    "com.apple.textinputmenuagent",
    "com.apple.textinputswitcher",
    "com.apple.cursoruiviewservice",
    "com.apple.controlcenter",
    "com.apple.spotlight",
    "com.apple.autofillpanelservice",
    "com.apple.appkit.xpc.openandsavepanelservice",
    "com.apple.safariplatformsupport.helper",
    "com.apple.cuaservice",
    "com.apple.inputmethod.SCIM",
    "com.apple.loginwindow",
  ]

  private static func propBug111_TransientMenusPopoversAndSystemOverlaysNeverGhostOrAdopt() {
    let seeds: [TransientWindowCase] = [
      // Real macOS 27 Chrome omnibox dropdown witness (#205): 1290x178 name=""
      TransientWindowCase(
        kind: .chromeOmniboxFlatBar, bundleId: BundleID.chrome, ownerName: "Google Chrome",
        role: "AXWindow", subrole: "", title: "", rect: CGRect(x: 80, y: 82, width: 1290, height: 178),
        layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: 6245
      ),
      // Chrome extension popover
      TransientWindowCase(
        kind: .chromeExtensionPopover, bundleId: BundleID.chrome, ownerName: "Google Chrome",
        role: "AXPopover", subrole: "", title: "1Password", rect: CGRect(x: 1020, y: 84, width: 360, height: 480),
        layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: 6246
      ),
      // Chrome borderless sub-popup (no traffic light buttons, not AXStandardWindow)
      TransientWindowCase(
        kind: .chromeBorderlessSubPopup, bundleId: BundleID.chrome, ownerName: "Google Chrome",
        role: "AXWindow", subrole: "AXUnknown", title: "", rect: CGRect(x: 960, y: 84, width: 340, height: 420),
        layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: 6247
      ),
      // Chrome right-click context menu
      TransientWindowCase(
        kind: .chromeContextMenu, bundleId: BundleID.chrome, ownerName: "Google Chrome",
        role: "AXMenu", subrole: "", title: "", rect: CGRect(x: 420, y: 310, width: 240, height: 320),
        layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: 6248
      ),
      // Chrome tooltip (L=103 & L=3 64x64 real witness)
      TransientWindowCase(
        kind: .chromeTooltip, bundleId: BundleID.chrome, ownerName: "Google Chrome",
        role: "AXHelpTag", subrole: "", title: "Back", rect: CGRect(x: 100, y: 90, width: 64, height: 64),
        layer: 3, isRegularApp: true, hasMainSibling: true, transientWid: 6249
      ),
      // Real macOS 27 qemu floating toolbar witness (#205): 54x506 sub=AXDialog modal=0 no buttons
      TransientWindowCase(
        kind: .borderlessTinyToolbar, bundleId: "com.qemu.app", ownerName: "qemu",
        role: "AXWindow", subrole: "AXDialog", title: "", rect: CGRect(x: 10, y: 120, width: 54, height: 506),
        layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: 23172
      ),
      // macOS 27 Notification Center overlay (L=21, accessory, full screen)
      TransientWindowCase(
        kind: .systemOverlayBundle, bundleId: "com.apple.notificationcenterui", ownerName: "通知中心",
        role: "AXWindow", subrole: "AXSystemDialog", title: "Notification Center",
        rect: CGRect(x: 0, y: 0, width: 1440, height: 900),
        layer: 21, isRegularApp: false, hasMainSibling: false, transientWid: 19
      ),
      // ScreenCapture / Siri / TextInput / CursorUIViewService overlays
      TransientWindowCase(
        kind: .systemOverlayBundle, bundleId: "com.apple.screencaptureui", ownerName: "screencaptureui",
        role: "AXWindow", subrole: "AXStandardWindow", title: "Screenshot",
        rect: CGRect(x: 200, y: 200, width: 900, height: 600),
        layer: 0, isRegularApp: true, hasMainSibling: false, transientWid: 9001
      ),
      TransientWindowCase(
        kind: .systemOverlayBundle, bundleId: "com.apple.siri", ownerName: "Siri",
        role: "AXWindow", subrole: "AXStandardWindow", title: "Siri",
        rect: CGRect(x: 1040, y: 44, width: 380, height: 520),
        layer: 0, isRegularApp: true, hasMainSibling: false, transientWid: 9002
      ),
      TransientWindowCase(
        kind: .systemOverlayBundle, bundleId: "com.apple.textinputswitcher", ownerName: "TextInputSwitcher",
        role: "AXWindow", subrole: "", title: "",
        rect: CGRect(x: 600, y: 400, width: 260, height: 140),
        layer: 2147483628, isRegularApp: false, hasMainSibling: false, transientWid: 9003
      ),
      TransientWindowCase(
        kind: .systemOverlayBundle, bundleId: "com.apple.cursoruiviewservice", ownerName: "CursorUIViewService",
        role: "AXWindow", subrole: "", title: "",
        rect: CGRect(x: 500, y: 500, width: 312, height: 237),
        layer: 0, isRegularApp: false, hasMainSibling: false, transientWid: 9004
      ),
    ]

    PBT.forAll(
      "PROP-BUG-111",
      "Transient Chrome menus/popups/omnibox/tooltips & system overlays classify to transientMenuOrPopover/systemOverlayOrNotification, emit zero #win-<id> ghosts & always return .ignoreNonManageable",
      adversarialSeeds: seeds,
      generate: { rng in
        let kind = rng.choose(TransientKind.allCases)
        let wid = rng.nextInt(in: 2000...99_999)
        switch kind {
        case .chromeOmniboxFlatBar:
          let h = rng.nextCGFloat(in: 24...219).rounded()
          let minW = max(120.0, floor(h * 5.05) + 2.0)
          let w = rng.nextCGFloat(in: minW...max(minW + 20, 1920)).rounded()
          return TransientWindowCase(
            kind: kind, bundleId: BundleID.chrome, ownerName: "Google Chrome",
            role: "AXWindow", subrole: rng.choose(["", "AXUnknown"]), title: rng.choose(["", "   "]),
            rect: CGRect(x: rng.nextCGFloat(in: 0...400).rounded(), y: rng.nextCGFloat(in: 44...200).rounded(), width: w, height: h),
            layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .chromeExtensionPopover:
          return TransientWindowCase(
            kind: kind, bundleId: BundleID.chrome, ownerName: "Google Chrome",
            role: "AXPopover", subrole: "", title: rng.choose(["", "MetaMask", "Extension"]),
            rect: CGRect(x: rng.nextCGFloat(in: 100...1000).rounded(), y: 80, width: rng.nextCGFloat(in: 180...600).rounded(), height: rng.nextCGFloat(in: 160...640).rounded()),
            layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .chromeBorderlessSubPopup:
          return TransientWindowCase(
            kind: kind, bundleId: BundleID.chrome, ownerName: "Google Chrome",
            role: "AXWindow", subrole: rng.choose(["", "AXUnknown"]), title: rng.choose(["", "Menu", "Popup"]),
            rect: CGRect(x: 400, y: 120, width: rng.nextCGFloat(in: 180...520).rounded(), height: rng.nextCGFloat(in: 120...560).rounded()),
            layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .chromeContextMenu:
          return TransientWindowCase(
            kind: kind, bundleId: BundleID.chrome, ownerName: "Google Chrome",
            role: rng.choose(["AXMenu", "AXMenuBar", "AXMenuItem", "AXScrollArea"]), subrole: "",
            title: rng.choose(["", "Context"]),
            rect: CGRect(x: 200, y: 200, width: rng.nextCGFloat(in: 120...420).rounded(), height: rng.nextCGFloat(in: 80...500).rounded()),
            layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .chromeTooltip:
          let smallW = rng.nextCGFloat(in: 8...119).rounded()
          let smallH = rng.nextCGFloat(in: 8...79).rounded()
          let useHelpTag = rng.nextBool()
          return TransientWindowCase(
            kind: kind, bundleId: BundleID.chrome, ownerName: "Google Chrome",
            role: useHelpTag ? "AXHelpTag" : "AXWindow", subrole: "",
            title: useHelpTag ? "Tooltip" : "",
            rect: CGRect(x: 150, y: 150, width: useHelpTag ? rng.nextCGFloat(in: 40...300).rounded() : smallW, height: useHelpTag ? rng.nextCGFloat(in: 16...90).rounded() : smallH),
            layer: rng.choose([0, 3, 103]), isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .borderlessTinyToolbar:
          let narrowW = rng.nextBool()
          let w = narrowW ? rng.nextCGFloat(in: 12...119).rounded() : rng.nextCGFloat(in: 120...500).rounded()
          let h = narrowW ? rng.nextCGFloat(in: 80...600).rounded() : rng.nextCGFloat(in: 12...79).rounded()
          return TransientWindowCase(
            kind: kind, bundleId: "com.example.tool", ownerName: "Tool",
            role: "AXWindow", subrole: rng.choose(["", "AXDialog", "AXStandardWindow"]), title: "",
            rect: CGRect(x: 20, y: 100, width: w, height: h),
            layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .utilityPalette:
          return TransientWindowCase(
            kind: kind, bundleId: "com.example.editor", ownerName: "Editor",
            role: "AXWindow", subrole: rng.choose(["AXFloatingWindow", "AXSystemFloatingWindow", "AXInspector", "AXUtility", "AXDrawer"]),
            title: rng.choose(["Inspector", "Layers", "Colors"]),
            rect: CGRect(x: 900, y: 120, width: rng.nextCGFloat(in: 180...360).rounded(), height: rng.nextCGFloat(in: 240...700).rounded()),
            layer: 0, isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .systemOverlayBundle:
          let bid = rng.choose(systemOverlayBundles)
          return TransientWindowCase(
            kind: kind, bundleId: bid, ownerName: "SystemOverlay",
            role: "AXWindow", subrole: rng.choose(["AXStandardWindow", "AXSystemDialog", ""]),
            title: rng.choose(["", "Overlay", "Notification Center"]),
            rect: CGRect(x: 0, y: 0, width: rng.nextCGFloat(in: 200...1440).rounded(), height: rng.nextCGFloat(in: 120...900).rounded()),
            layer: rng.choose([0, 3, 21, 24, 103]), isRegularApp: rng.nextBool(), hasMainSibling: false, transientWid: wid
          )
        case .nonZeroLayerWindow:
          let lyr = rng.choose([-10, -1, 1, 3, 21, 24, 103, 1000, 2147483628])
          return TransientWindowCase(
            kind: kind, bundleId: BundleID.chrome, ownerName: "Google Chrome",
            role: "AXWindow", subrole: "AXStandardWindow", title: "Overlay",
            rect: CGRect(x: 100, y: 100, width: 600, height: 400),
            layer: lyr, isRegularApp: true, hasMainSibling: true, transientWid: wid
          )
        case .nonRegularProcessWindow:
          return TransientWindowCase(
            kind: kind, bundleId: "com.vendor.backgroundhelper", ownerName: "HelperAgent",
            role: "AXWindow", subrole: "AXStandardWindow", title: "Helper",
            rect: CGRect(x: 200, y: 200, width: 500, height: 400),
            layer: 0, isRegularApp: false, hasMainSibling: false, transientWid: wid
          )
        }
      },
      shrink: { c in
        var out: [TransientWindowCase] = []
        if c.layer != 0 && c.kind == .nonZeroLayerWindow && c.layer != 3 {
          out.append(TransientWindowCase(kind: c.kind, bundleId: c.bundleId, ownerName: c.ownerName, role: c.role, subrole: c.subrole, title: c.title, rect: c.rect, layer: 3, isRegularApp: c.isRegularApp, hasMainSibling: c.hasMainSibling, transientWid: c.transientWid))
        }
        if !c.title.isEmpty && c.kind != .chromeOmniboxFlatBar {
          out.append(TransientWindowCase(kind: c.kind, bundleId: c.bundleId, ownerName: c.ownerName, role: c.role, subrole: c.subrole, title: "", rect: c.rect, layer: c.layer, isRegularApp: c.isRegularApp, hasMainSibling: c.hasMainSibling, transientWid: c.transientWid))
        }
        return out
      },
      property: { c in
        let cls = classifyWindowClass(
          role: c.role, subrole: c.subrole, title: c.title, rect: c.rect,
          isModal: false, isMain: false, hasParentWindow: c.hasMainSibling,
          hasCloseButton: false, hasZoomButton: false, hasMinimizeButton: false, hasFullScreenButton: false,
          sizeSettable: false, hasMainSibling: c.hasMainSibling,
          bundleId: c.bundleId, ownerName: c.ownerName, isRegularApp: c.isRegularApp, layer: c.layer
        )
        // 1. Must classify strictly into .transientMenuOrPopover or .systemOverlayOrNotification
        guard cls == .transientMenuOrPopover || cls == .systemOverlayOrNotification else {
          return "BUG-111 regression: transient/overlay misclassified as \(cls) for \(c)"
        }
        if cls.isManageableMain || cls.legacyRole != .utility {
          return "BUG-111 regression: \(cls) broke isManageableMain=\(cls.isManageableMain) or legacyRole=\(cls.legacyRole)"
        }
        if c.kind == .systemOverlayBundle {
          if !isTransientSystemOverlayBundleId(c.bundleId) {
            return "BUG-111 regression: isTransientSystemOverlayBundleId('\(c.bundleId)') returned false"
          }
          if cls != .systemOverlayOrNotification {
            return "BUG-111 regression: overlay bundle '\(c.bundleId)' classified as \(cls) instead of .systemOverlayOrNotification"
          }
        }

        // 2. EntityMerger.merge MUST NEVER emit a ghost entity or #win-<id> for overlays or CG-identifiable transient windows
        if c.kind == .systemOverlayBundle {
          let ovApp = RunningApp(
            pid: 729, name: c.ownerName, bundleId: c.bundleId, appPath: "/System/Library/CoreServices/\(c.ownerName).app",
            isActive: true, windowCount: 1, primaryWindowId: c.transientWid, windowTitle: c.title,
            bounds: WindowBounds(x: Double(c.rect.minX), y: Double(c.rect.minY), width: Double(c.rect.width), height: Double(c.rect.height)),
            windows: [AppWindowInfo(windowId: c.transientWid, title: c.title, bounds: WindowBounds(x: Double(c.rect.minX), y: Double(c.rect.minY), width: Double(c.rect.width), height: Double(c.rect.height)), pid: 729)]
          )
          let ovAgent = DiscoveredAgent(
            id: "agent-overlay-\(c.transientWid)", name: c.ownerName, bundleId: c.bundleId,
            appPath: nil, modeLabel: "Overlay", cwd: nil, cliCommand: nil, source: "test", running: true
          )
          let merged = EntityMerger.merge(.init(
            agents: [ovAgent], runningApps: [ovApp], messages: [], runningAgentIds: [],
            windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp", now: 1000
          ))
          if !merged.entities.isEmpty {
            return "BUG-111 regression: EntityMerger leaked overlay '\(c.bundleId)' into entities: \(merged.entities.map(\.id))"
          }
        } else if c.kind == .chromeOmniboxFlatBar || c.kind == .borderlessTinyToolbar || (c.kind == .chromeTooltip && (c.rect.width < 120 || c.rect.height < 80)) {
          let mainWin = AppWindowInfo(windowId: 1001, title: "GitHub - Google Chrome", bounds: WindowBounds(x: 0, y: 44, width: 1440, height: 812), pid: 500)
          let transientWin = AppWindowInfo(windowId: c.transientWid, title: c.title, bounds: WindowBounds(x: Double(c.rect.minX), y: Double(c.rect.minY), width: Double(c.rect.width), height: Double(c.rect.height)), pid: 500)
          let host = RunningApp(
            pid: 500, name: c.ownerName, bundleId: c.bundleId, appPath: "/Applications/Google Chrome.app",
            isActive: true, windowCount: 2, primaryWindowId: c.transientWid, windowTitle: mainWin.title,
            bounds: mainWin.bounds, windows: [transientWin, mainWin]
          )
          let merged = EntityMerger.merge(.init(
            agents: [], runningApps: [host], messages: [], runningAgentIds: [],
            windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp", now: 1000
          ))
          if merged.entities.contains(where: { $0.id.contains("#win-\(c.transientWid)") || $0.windowId == c.transientWid }) {
            return "BUG-111 regression: EntityMerger emitted ghost entity for transient \(c): \(merged.entities.map(\.id))"
          }
          if merged.entities.count != 1 || merged.entities[0].windowId != 1001 {
            return "BUG-111 regression: EntityMerger failed to preserve sole main window 1001: \(merged.entities.map { ($0.id, $0.windowId) })"
          }
        }

        // 3. classifyForegroundActivation MUST ALWAYS return .ignoreNonManageable
        let fgWithClass = ForegroundActivationInput(
          frontPid: 500, frontBundleId: c.bundleId, isOwnApp: false,
          isRegularActivationPolicy: c.isRegularApp, isTransientSystemOverlay: false,
          hasBlockingModal: false, isInProgrammaticGraceWindow: false, isWithinAntiThrashCooldown: false,
          isOnStageDisplay: true, belongsToTiledApp: c.hasMainSibling,
          windowRole: cls.legacyRole, frontWindowId: c.transientWid,
          matchedEntityId: "app-host", isVisibleInCurrentRibbon: false,
          stageActive: true, isNativeFullScreen: false, isUtilityPalette: cls.legacyRole == .utility,
          windowClass: cls
        )
        let dec1 = classifyForegroundActivation(fgWithClass)
        if dec1 != .ignoreNonManageable {
          return "BUG-111 regression: classifyForegroundActivation(windowClass: \(cls)) returned \(dec1) instead of .ignoreNonManageable"
        }
        // Even with windowClass == nil, system overlay bundle / utility role MUST still return .ignoreNonManageable
        var fgNoClass = fgWithClass
        fgNoClass.windowClass = nil
        let dec2 = classifyForegroundActivation(fgNoClass)
        if dec2 != .ignoreNonManageable {
          return "BUG-111 regression: classifyForegroundActivation(windowClass: nil) returned \(dec2) instead of .ignoreNonManageable"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-112 (Media Lightbox Classification, Zero Entity, Non-Steal & clampMediaLightboxRect 5 Laws)

  private enum LightboxFlavor: Int, CaseIterable, CustomStringConvertible {
    case wechatImagePreview = 0
    case videoPlayerPreview
    case quickLook
    case pictureInPicture
    case closeOnlySecondaryPreview
    case modalSheetOrDialog

    var description: String {
      switch self {
      case .wechatImagePreview: return "wechatImagePreview"
      case .videoPlayerPreview: return "videoPlayerPreview"
      case .quickLook: return "quickLook"
      case .pictureInPicture: return "pictureInPicture"
      case .closeOnlySecondaryPreview: return "closeOnlySecondaryPreview"
      case .modalSheetOrDialog: return "modalSheetOrDialog"
      }
    }
  }

  private struct LightboxCase: CustomStringConvertible {
    let flavor: LightboxFlavor
    let bundleId: String
    let ownerName: String
    let title: String
    let rect: CGRect
    let safeRect: CGRect
    let lightboxWid: Int

    var description: String {
      "flavor=\(flavor) title='\(title)' rect=\(rect) safe=\(safeRect)"
    }
  }

  private static func propBug112_MediaLightboxNoEntityNoStealAndClampMediaLightboxLaws() {
    let defaultSafe = CGRect(x: 0, y: 44, width: 1440, height: 812)
    let seeds: [LightboxCase] = [
      // (a) Inside safeRect -> bit-for-bit identity
      LightboxCase(flavor: .wechatImagePreview, bundleId: BundleID.wechat, ownerName: "微信", title: "图片查看", rect: CGRect(x: 320.5, y: 110.25, width: 640.5, height: 480.75), safeRect: defaultSafe, lightboxWid: 21001),
      // (b) Fits inside safeRect but overflows top/left -> pure 2D translation preserving exact width/height bits
      LightboxCase(flavor: .videoPlayerPreview, bundleId: "com.tencent.qq", ownerName: "QQ", title: "clip_preview.mp4", rect: CGRect(x: -120.25, y: 10.5, width: 700.5, height: 640.25), safeRect: defaultSafe, lightboxWid: 21002),
      // (c) Strictly oversized 4K -> proportional downscale (< 1), aspect cross-error <= max(w, h)
      LightboxCase(flavor: .quickLook, bundleId: "com.apple.quicklook.uiservice", ownerName: "QuickLookUIService", title: "Quick Look", rect: CGRect(x: -100, y: -50, width: 3840, height: 2160), safeRect: defaultSafe, lightboxWid: 21003),
      // (d) Extreme ultra-wide aspect ratio
      LightboxCase(flavor: .pictureInPicture, bundleId: "com.apple.PIPAgent", ownerName: "PIPAgent", title: "画中画", rect: CGRect(x: 0, y: 0, width: 10000, height: 10), safeRect: CGRect(x: 0, y: 0, width: 500, height: 500), lightboxWid: 21004),
      // (e) Odd fractional oversize causing floor rounding on one axis
      LightboxCase(flavor: .closeOnlySecondaryPreview, bundleId: BundleID.chrome, ownerName: "Google Chrome", title: "Preview", rect: CGRect(x: 10, y: 10, width: 2001.5, height: 1000.25), safeRect: CGRect(x: 0, y: 44, width: 1000, height: 800), lightboxWid: 21005),
      // (f) NaN / Inf / negative / zero rect & tiny safeRect
      LightboxCase(flavor: .modalSheetOrDialog, bundleId: "com.apple.Safari", ownerName: "Safari", title: "Save", rect: CGRect(x: CGFloat.nan, y: 100, width: 800, height: 600), safeRect: defaultSafe, lightboxWid: 21006),
      LightboxCase(flavor: .wechatImagePreview, bundleId: BundleID.wechat, ownerName: "微信", title: "photo.png", rect: CGRect(x: 100, y: CGFloat.infinity, width: 800, height: 600), safeRect: defaultSafe, lightboxWid: 21007),
      LightboxCase(flavor: .wechatImagePreview, bundleId: BundleID.wechat, ownerName: "微信", title: "图片预览", rect: CGRect(x: 100, y: 100, width: -500, height: -300), safeRect: defaultSafe, lightboxWid: 21008),
      LightboxCase(flavor: .wechatImagePreview, bundleId: BundleID.wechat, ownerName: "微信", title: "视频播放", rect: CGRect(x: 100, y: 100, width: 0, height: 400), safeRect: defaultSafe, lightboxWid: 21009),
      LightboxCase(flavor: .wechatImagePreview, bundleId: BundleID.wechat, ownerName: "微信", title: "图片查看", rect: CGRect(x: 100, y: 100, width: 1000, height: 1000), safeRect: CGRect(x: -1440, y: 44, width: 1440, height: 812), lightboxWid: 21010),
      LightboxCase(flavor: .wechatImagePreview, bundleId: BundleID.wechat, ownerName: "微信", title: "图片查看", rect: CGRect(x: 100, y: 100, width: 800, height: 600), safeRect: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 812), lightboxWid: 21011),
    ]

    PBT.forAll(
      "PROP-BUG-112",
      "Media lightboxes (image/video/QuickLook/PiP/close-only) emit zero entities, never steal main columns & clampMediaLightboxRect satisfies identity, pure translation, proportional downscale, idempotence & NaN safety",
      adversarialSeeds: seeds,
      generate: { rng in
        let flavor = rng.choose(LightboxFlavor.allCases)
        let wid = rng.nextInt(in: 3000...99_999)
        let sx = rng.nextCGFloat(in: -2560...2560).rounded()
        let sy = rng.nextCGFloat(in: -500...500).rounded()
        let sw = rng.nextCGFloat(in: 240...3840).rounded()
        let sh = rng.nextCGFloat(in: 200...2160).rounded()
        let safe = rng.nextInt(in: 0...19) == 0
          ? CGRect(x: rng.nextAdversarialCGFloat(), y: sy, width: rng.nextAdversarialCGFloat(in: -100...2000), height: sh)
          : CGRect(x: sx, y: sy, width: sw, height: sh)

        let rect: CGRect
        switch rng.nextInt(in: 0...5) {
        case 0:
          // Strictly inside safeRect
          let rw = rng.nextCGFloat(in: 120...max(121, min(sw, 1200)))
          let rh = rng.nextCGFloat(in: 80...max(81, min(sh, 900)))
          let rx = sx + rng.nextCGFloat(in: 0...max(0, sw - rw))
          let ry = sy + rng.nextCGFloat(in: 0...max(0, sh - rh))
          rect = CGRect(x: rx, y: ry, width: rw, height: rh)
        case 1:
          // Fits inside safeRect, overflows edge
          let rw = rng.nextCGFloat(in: 120...max(121, sw))
          let rh = rng.nextCGFloat(in: 80...max(81, sh))
          let rx = rng.nextBool() ? (sx - rng.nextCGFloat(in: 5...600)) : (sx + sw - rw + rng.nextCGFloat(in: 5...600))
          let ry = rng.nextBool() ? (sy - rng.nextCGFloat(in: 5...400)) : (sy + sh - rh + rng.nextCGFloat(in: 5...400))
          rect = CGRect(x: rx, y: ry, width: rw, height: rh)
        case 2, 3:
          // Strictly larger than safeRect on at least one axis
          let rw = rng.nextBool() ? (sw + rng.nextCGFloat(in: 1...3000)) : rng.nextCGFloat(in: 120...max(121, sw * 2))
          let rh = (rw <= sw) ? (sh + rng.nextCGFloat(in: 1...2200)) : rng.nextCGFloat(in: 80...max(81, sh * 2.5))
          rect = CGRect(x: sx - rng.nextCGFloat(in: -400...400), y: sy - rng.nextCGFloat(in: -300...300), width: rw, height: rh)
        case 4:
          // Adversarial NaN / Inf / negative / zero
          rect = rng.nextCGRect(adversarial: true)
        default:
          // Arbitrary finite positive rect
          rect = CGRect(
            x: rng.nextCGFloat(in: -3000...4000),
            y: rng.nextCGFloat(in: -1500...2500),
            width: rng.nextCGFloat(in: 120...4500),
            height: rng.nextCGFloat(in: 80...3000)
          )
        }

        switch flavor {
        case .wechatImagePreview:
          let bid = rng.choose([BundleID.wechat, "com.tencent.qq", "com.electron.lark", BundleID.chrome, "com.tinyspeck.slackmacgap"])
          let title = rng.choose(["图片查看", "图片预览", "查看图片", "photo_01.png", "scan.jpg", "meme.webp", "diagram.gif", "Image Preview"])
          return LightboxCase(flavor: flavor, bundleId: bid, ownerName: "HostApp", title: title, rect: rect, safeRect: safe, lightboxWid: wid)
        case .videoPlayerPreview:
          let bid = rng.choose([BundleID.wechat, "com.tencent.qq", BundleID.chrome, "com.apple.Safari"])
          let title = rng.choose(["视频播放", "视频查看", "媒体预览", "demo.mp4", "screen.mov", "movie.mkv", "Video Player", "Media Viewer"])
          return LightboxCase(flavor: flavor, bundleId: bid, ownerName: "HostApp", title: title, rect: rect, safeRect: safe, lightboxWid: wid)
        case .quickLook:
          return LightboxCase(flavor: flavor, bundleId: "com.apple.quicklook.uiservice", ownerName: "QuickLookUIService", title: rng.choose(["Quick Look", "doc.pdf"]), rect: rect, safeRect: safe, lightboxWid: wid)
        case .pictureInPicture:
          return LightboxCase(flavor: flavor, bundleId: "com.apple.PIPAgent", ownerName: "PIPAgent", title: rng.choose(["Picture in Picture", "画中画"]), rect: rect, safeRect: safe, lightboxWid: wid)
        case .closeOnlySecondaryPreview:
          return LightboxCase(flavor: flavor, bundleId: "com.stranger.viewer", ownerName: "Viewer", title: "Secondary Preview", rect: rect, safeRect: safe, lightboxWid: wid)
        case .modalSheetOrDialog:
          return LightboxCase(flavor: flavor, bundleId: "com.stranger.app", ownerName: "App", title: "Confirm", rect: rect, safeRect: safe, lightboxWid: wid)
        }
      },
      shrink: { c in
        var out: [LightboxCase] = []
        for nr in PBTShrink.cgRect(c.rect) {
          out.append(LightboxCase(flavor: c.flavor, bundleId: c.bundleId, ownerName: c.ownerName, title: c.title, rect: nr, safeRect: c.safeRect, lightboxWid: c.lightboxWid))
        }
        return out
      },
      property: { c in
        // Part A: Classification, zero entity emission, and zero main-column hijack on valid >=120x80 media lightboxes
        let validBoxRect = CGRect(x: 240, y: 120, width: 700, height: 520)
        let cls: WindowClass
        switch c.flavor {
        case .wechatImagePreview, .videoPlayerPreview:
          cls = classifyWindowClass(
            role: "AXWindow", subrole: "AXStandardWindow", title: c.title, rect: validBoxRect,
            isModal: false, isMain: false, hasParentWindow: false,
            hasCloseButton: true, hasZoomButton: true, hasMinimizeButton: true, hasFullScreenButton: false,
            sizeSettable: true, hasMainSibling: true, bundleId: c.bundleId, ownerName: c.ownerName
          )
        case .quickLook, .pictureInPicture:
          cls = classifyWindowClass(
            role: "AXWindow", subrole: "AXStandardWindow", title: c.title, rect: validBoxRect,
            isModal: false, isMain: false, hasParentWindow: false,
            hasCloseButton: true, hasZoomButton: false, hasMinimizeButton: false, hasFullScreenButton: false,
            sizeSettable: true, hasMainSibling: false, bundleId: c.bundleId, ownerName: c.ownerName,
            isRegularApp: false, layer: 3
          )
        case .closeOnlySecondaryPreview:
          cls = classifyWindowClass(
            role: "AXWindow", subrole: "AXStandardWindow", title: c.title, rect: validBoxRect,
            isModal: false, isMain: false, hasParentWindow: true,
            hasCloseButton: true, hasZoomButton: false, hasMinimizeButton: false, hasFullScreenButton: false,
            sizeSettable: true, hasMainSibling: true, bundleId: c.bundleId, ownerName: c.ownerName
          )
        case .modalSheetOrDialog:
          cls = classifyWindowClass(
            role: "AXWindow", subrole: "AXDialog", title: c.title, rect: validBoxRect,
            isModal: true, isMain: false, hasParentWindow: true,
            hasCloseButton: true, hasZoomButton: false, hasMinimizeButton: false, hasFullScreenButton: false,
            sizeSettable: false, hasMainSibling: true, bundleId: c.bundleId, ownerName: c.ownerName
          )
        }
        if cls != .mediaLightbox {
          return "BUG-112 regression: \(c.flavor) ('\(c.title)') misclassified as \(cls) instead of .mediaLightbox"
        }
        if cls.isManageableMain || cls.legacyRole != .popup {
          return "BUG-112 regression: .mediaLightbox must have isManageableMain==false and legacyRole==.popup"
        }

        // EntityMerger MUST NOT emit #win-<id> for media preview / QuickLook / PiP secondary windows
        if c.flavor == .wechatImagePreview || c.flavor == .videoPlayerPreview || c.flavor == .quickLook || c.flavor == .pictureInPicture {
          let hostName = c.flavor == .quickLook ? "Finder" : (c.flavor == .pictureInPicture ? "Safari" : c.ownerName)
          let hostBid = c.flavor == .quickLook ? "com.apple.finder" : (c.flavor == .pictureInPicture ? "com.apple.Safari" : c.bundleId)
          let lbTitle = (c.flavor == .quickLook && !c.title.lowercased().contains("quick")) ? "Quick Look" : c.title
          let mainWin = AppWindowInfo(windowId: 1001, title: "主会话窗口", bounds: WindowBounds(x: 0, y: 44, width: 1200, height: 780), pid: 700)
          let lbWin = AppWindowInfo(windowId: c.lightboxWid, title: lbTitle, bounds: WindowBounds(x: 240, y: 120, width: 700, height: 520), pid: 700)
          let host = RunningApp(
            pid: 700, name: hostName, bundleId: hostBid,
            appPath: "/Applications/\(hostName).app", isActive: true, windowCount: 2, primaryWindowId: c.lightboxWid,
            windowTitle: mainWin.title, bounds: mainWin.bounds, windows: [lbWin, mainWin]
          )
          let standaloneQL = RunningApp(
            pid: 701, name: "QuickLookUIService", bundleId: "com.apple.quicklook.uiservice",
            appPath: "/System/Library/Frameworks/QuickLookUI.framework", isActive: false, windowCount: 1,
            primaryWindowId: c.lightboxWid + 1, windowTitle: "Quick Look",
            bounds: WindowBounds(x: 240, y: 120, width: 700, height: 520),
            windows: [AppWindowInfo(windowId: c.lightboxWid + 1, title: "Quick Look", bounds: WindowBounds(x: 240, y: 120, width: 700, height: 520), pid: 701)]
          )
          let merged = EntityMerger.merge(.init(
            agents: [], runningApps: [host, standaloneQL], messages: [], runningAgentIds: [],
            windowAliases: [:], lastActiveAtById: [:], projectRoot: "/tmp", now: 1000
          ))
          if merged.entities.contains(where: { $0.id.contains("#win-\(c.lightboxWid)") || $0.windowId == c.lightboxWid || $0.bundleId.lowercased() == "com.apple.quicklook.uiservice" }) {
            return "BUG-112 regression: EntityMerger materialized media lightbox '\(lbTitle)' into entity: \(merged.entities.map(\.id))"
          }
        }

        // Foreground activation of .mediaLightbox NEVER steals a main column
        let fg = ForegroundActivationInput(
          frontPid: 700, frontBundleId: c.bundleId, isOwnApp: false,
          isRegularActivationPolicy: true, isTransientSystemOverlay: false,
          hasBlockingModal: false, isInProgrammaticGraceWindow: false, isWithinAntiThrashCooldown: false,
          isOnStageDisplay: true, belongsToTiledApp: true,
          windowRole: cls.legacyRole, frontWindowId: c.lightboxWid,
          matchedEntityId: "app-host", isVisibleInCurrentRibbon: false,
          stageActive: true, isNativeFullScreen: false, isUtilityPalette: false,
          windowClass: .mediaLightbox
        )
        if classifyForegroundActivation(fg) != .ignoreNonManageable {
          return "BUG-112 regression: .mediaLightbox triggered non-ignore foreground decision!"
        }

        // Part B: StageLayout.clampMediaLightboxRect 5 mathematical laws
        let out = StageLayout.clampMediaLightboxRect(c.rect, safeRect: c.safeRect)
        // Law 5: NaN / Inf safety -> always finite, non-negative dimensions
        if !isFiniteRect(out) || out.width < 0 || out.height < 0 {
          return "BUG-112 regression (Law 5 NaN/Inf): clampMediaLightboxRect produced non-finite/negative \(out) for \(c)"
        }

        guard isFiniteRect(c.safeRect) else { return nil }
        let safe = c.safeRect.standardized
        guard safe.width > 0, safe.height > 0 else { return nil }

        // Strict containment inside safeRect whenever safeRect is valid positive
        if out.minX < safe.minX || out.maxX > safe.maxX || out.minY < safe.minY || out.maxY > safe.maxY {
          return "BUG-112 regression: output \(out) escaped safeRect \(safe) for input \(c.rect)"
        }

        // Law 4: Strict bit-for-bit idempotence f(f(r)) == f(r)
        let out2 = StageLayout.clampMediaLightboxRect(out, safeRect: safe)
        if out2.origin.x.bitPattern != out.origin.x.bitPattern
            || out2.origin.y.bitPattern != out.origin.y.bitPattern
            || out2.size.width.bitPattern != out.size.width.bitPattern
            || out2.size.height.bitPattern != out.size.height.bitPattern {
          return "BUG-112 regression (Law 4 idempotence): f(f(r))=\(out2) != f(r)=\(out) for \(c)"
        }

        guard isFiniteRect(c.rect) else { return nil }
        let r = c.rect.standardized
        guard r.width > 0, r.height > 0 else { return nil }

        let alreadyInside = r.minX >= safe.minX && r.maxX <= safe.maxX && r.minY >= safe.minY && r.maxY <= safe.maxY
        if alreadyInside {
          // Law 1: Already inside safeRect -> bit-for-bit identity!
          if out.origin.x.bitPattern != r.origin.x.bitPattern
              || out.origin.y.bitPattern != r.origin.y.bitPattern
              || out.size.width.bitPattern != r.size.width.bitPattern
              || out.size.height.bitPattern != r.size.height.bitPattern {
            return "BUG-112 regression (Law 1 identity): inside rect \(r) mutated to \(out) within safe \(safe)"
          }
        } else if r.width <= safe.width && r.height <= safe.height {
          // Law 2: Fits inside safeRect -> pure 2D translation preserving width & height bit-for-bit!
          if out.size.width.bitPattern != r.size.width.bitPattern
              || out.size.height.bitPattern != r.size.height.bitPattern {
            return "BUG-112 regression (Law 2 pure 2D translation): size changed from \(r.size) to \(out.size) within safe \(safe)"
          }
        } else {
          // Law 3: Strictly larger than safeRect -> proportional downscale (scale < 1, never upscales)
          if out.width > r.width || out.height > r.height {
            return "BUG-112 regression (Law 3 no upscale): out=\(out.size) > r=\(r.size)"
          }
          if !(out.width < r.width || out.height < r.height) {
            return "BUG-112 regression (Law 3 strict shrink): out=\(out.size) did not shrink below r=\(r.size)"
          }
          let cross = abs(out.width * r.height - out.height * r.width)
          let bound = max(r.width, r.height)
          if cross > bound + 1e-9 * bound {
            return "BUG-112 regression (Law 3 aspect): |out.w*r.h - out.h*r.w|=\(cross) > max(r.w,r.h)=\(bound) (r=\(r.size), out=\(out.size), safe=\(safe.size))"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-113 (O(1) preAXClassify Completeness & Zero False-Kills)

  private enum PreAXCategory: Int, CaseIterable, CustomStringConvertible {
    case rejectNonZeroLayer = 0
    case rejectLowAlpha
    case rejectUnshared
    case rejectSystemOverlay
    case rejectOwnApp
    case rejectNonRegular
    case rejectTooSmall
    case rejectUntitledFlatBar
    case rejectOffscreenUntitledGhost
    case preserveStandardMain
    case preserveCompactTool160x110
    case preserveSingleWindowUntitledStranger
    case preserveOffscreenTitledMain
    case candidateQuickLookOrPiP
    case candidateMediaPreview

    var description: String { "\(rawValue)" }
  }

  private struct PreAXCase: CustomStringConvertible {
    let category: PreAXCategory
    let layer: Int
    let alpha: Double
    let sharingState: Int
    let bounds: CGRect
    let title: String
    let ownerName: String
    let bundleId: String
    let isOwnApp: Bool
    let isRegularApp: Bool
    let isOnscreen: Bool
    let hasMainSibling: Bool

    var description: String {
      "cat=\(category) L=\(layer) a=\(alpha) share=\(sharingState) b=(\(bounds.width)x\(bounds.height)) title='\(title)' bid='\(bundleId)' own=\(isOwnApp) reg=\(isRegularApp) on=\(isOnscreen) sib=\(hasMainSibling)"
    }
  }

  private static func propBug113_PreAXClassifyCompletenessAndZeroFalseKills() {
    let seeds: [PreAXCase] = [
      // Rejections (0 AX IPC)
      PreAXCase(category: .rejectNonZeroLayer, layer: 21, alpha: 1, sharingState: 1, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), title: "Notification Center", ownerName: "通知中心", bundleId: "com.apple.notificationcenterui", isOwnApp: false, isRegularApp: false, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .rejectLowAlpha, layer: 0, alpha: 0.01, sharingState: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), title: "Invisible", ownerName: "App", bundleId: "com.test.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .rejectLowAlpha, layer: 0, alpha: .nan, sharingState: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), title: "NaN", ownerName: "App", bundleId: "com.test.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .rejectUnshared, layer: 0, alpha: 1, sharingState: 0, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), title: "Private", ownerName: "App", bundleId: "com.test.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .rejectSystemOverlay, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 0, y: 0, width: 500, height: 500), title: "Open", ownerName: "OpenPanel", bundleId: "com.apple.appkit.xpc.openandsavepanelservice", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .rejectTooSmall, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 0, y: 0, width: 119, height: 200), title: "Tiny", ownerName: "App", bundleId: "com.test.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .rejectTooSmall, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 0, y: 0, width: 54, height: 506), title: "", ownerName: "qemu", bundleId: "com.qemu.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: true),
      PreAXCase(category: .rejectUntitledFlatBar, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 80, y: 82, width: 1290, height: 178), title: "", ownerName: "Google Chrome", bundleId: BundleID.chrome, isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: true),
      PreAXCase(category: .rejectOffscreenUntitledGhost, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), title: "", ownerName: "Claude", bundleId: BundleID.claude, isOwnApp: false, isRegularApp: true, isOnscreen: false, hasMainSibling: false),
      // Preservations (0% false kills)
      PreAXCase(category: .preserveCompactTool160x110, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 100, y: 100, width: 160, height: 110), title: "Stickies", ownerName: "Stickies", bundleId: "com.apple.Stickies", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .preserveSingleWindowUntitledStranger, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 100, y: 100, width: 160, height: 110), title: "", ownerName: "StrangerTool", bundleId: "com.stranger.headless", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .preserveOffscreenTitledMain, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 0, y: 44, width: 1000, height: 700), title: "Notes.md", ownerName: "TextEdit", bundleId: "com.apple.TextEdit", isOwnApp: false, isRegularApp: true, isOnscreen: false, hasMainSibling: false),
      // Lightbox candidates
      PreAXCase(category: .candidateQuickLookOrPiP, layer: 3, alpha: 1, sharingState: 1, bounds: CGRect(x: 200, y: 120, width: 640, height: 480), title: "Quick Look", ownerName: "QuickLookUIService", bundleId: "com.apple.quicklook.uiservice", isOwnApp: false, isRegularApp: false, isOnscreen: true, hasMainSibling: false),
      PreAXCase(category: .candidateMediaPreview, layer: 0, alpha: 1, sharingState: 1, bounds: CGRect(x: 200, y: 120, width: 700, height: 640), title: "图片查看", ownerName: "微信", bundleId: BundleID.wechat, isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: true),
    ]

    PBT.forAll(
      "PROP-BUG-113",
      "O(1) preAXClassify prunes 100% of non-L0/low-alpha/unshared/overlay/<120x80/flat-bar/offscreen-untitled ghosts with 0% false kills on standard onscreen mains (incl. 160x110 & single untitled stranger apps)",
      adversarialSeeds: seeds,
      generate: { rng in
        let cat = rng.choose(PreAXCategory.allCases)
        let normalRect = CGRect(
          x: rng.nextCGFloat(in: 0...400).rounded(),
          y: rng.nextCGFloat(in: 44...300).rounded(),
          width: rng.nextCGFloat(in: 160...1920).rounded(),
          height: rng.nextCGFloat(in: 110...1080).rounded()
        )
        switch cat {
        case .rejectNonZeroLayer:
          let lyr = rng.choose([-20, -1, 1, 3, 21, 24, 103, 1000])
          return PreAXCase(category: cat, layer: lyr, alpha: 1.0, sharingState: 1, bounds: normalRect, title: "LayerWin", ownerName: "Chrome", bundleId: BundleID.chrome, isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: rng.nextBool())
        case .rejectLowAlpha:
          let a = rng.choose([0.0, -0.5, 0.005, 0.01, .nan, -.infinity])
          return PreAXCase(category: cat, layer: 0, alpha: a, sharingState: 1, bounds: normalRect, title: "AlphaWin", ownerName: "App", bundleId: "com.example.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false)
        case .rejectUnshared:
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 0, bounds: normalRect, title: "Unshared", ownerName: "App", bundleId: "com.example.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false)
        case .rejectSystemOverlay:
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: normalRect, title: "Sys", ownerName: "System", bundleId: rng.choose(systemOverlayBundles), isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false)
        case .rejectOwnApp:
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: normalRect, title: "Stage", ownerName: "MacStage", bundleId: BundleID.macStage, isOwnApp: true, isRegularApp: true, isOnscreen: true, hasMainSibling: false)
        case .rejectNonRegular:
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: normalRect, title: "Agent", ownerName: "Helper", bundleId: "com.vendor.helper", isOwnApp: false, isRegularApp: false, isOnscreen: true, hasMainSibling: false)
        case .rejectTooSmall:
          let smallW = rng.nextBool()
          let w = smallW ? rng.nextCGFloat(in: 1...119).rounded() : rng.nextCGFloat(in: 120...1400).rounded()
          let h = smallW ? rng.nextCGFloat(in: 1...900).rounded() : rng.nextCGFloat(in: 1...79).rounded()
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: CGRect(x: 10, y: 10, width: w, height: h), title: rng.choose(["", "Small"]), ownerName: "App", bundleId: "com.example.app", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: rng.nextBool())
        case .rejectUntitledFlatBar:
          let h = rng.nextCGFloat(in: 80...219).rounded()
          let minW = floor(h * 5.05) + 2.0
          let w = rng.nextCGFloat(in: minW...max(minW + 20, 2200)).rounded()
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: CGRect(x: 0, y: 80, width: w, height: h), title: rng.choose(["", "  "]), ownerName: "Google Chrome", bundleId: BundleID.chrome, isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: true)
        case .rejectOffscreenUntitledGhost:
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: normalRect, title: rng.choose(["", " \t "]), ownerName: "Claude", bundleId: BundleID.claude, isOwnApp: false, isRegularApp: true, isOnscreen: false, hasMainSibling: rng.nextBool())
        case .preserveStandardMain:
          let title = rng.choose(["README.md", "GitHub - Google Chrome", "终端 — zsh", "计算器", "系统设置", "Scene.blend"])
          return PreAXCase(category: cat, layer: 0, alpha: rng.nextDouble(in: 0.2...1.0), sharingState: rng.choose([1, 2]), bounds: normalRect, title: title, ownerName: "App", bundleId: rng.choose([BundleID.chrome, "com.apple.Terminal", "com.stranger.ide", "com.apple.calculator"]), isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: rng.nextBool())
        case .preserveCompactTool160x110:
          let w = rng.nextCGFloat(in: 160...260).rounded()
          let h = rng.nextCGFloat(in: 110...180).rounded()
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: CGRect(x: 100, y: 100, width: w, height: h), title: rng.choose(["Stickies", "MiniPlayer", "Clock"]), ownerName: "MiniTool", bundleId: "com.stranger.minitool", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false)
        case .preserveSingleWindowUntitledStranger:
          let h = rng.nextCGFloat(in: 110...900).rounded()
          let maxW = h < 220 ? floor(h * 4.8) : 1600
          let w = rng.nextCGFloat(in: 160...max(161, maxW)).rounded()
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: CGRect(x: 80, y: 80, width: w, height: h), title: "", ownerName: "StrangerElectron", bundleId: "com.stranger.electron", isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: false)
        case .preserveOffscreenTitledMain:
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: normalRect, title: "Draft.txt", ownerName: "TextEdit", bundleId: "com.apple.TextEdit", isOwnApp: false, isRegularApp: true, isOnscreen: false, hasMainSibling: false)
        case .candidateQuickLookOrPiP:
          let isQL = rng.nextBool()
          return PreAXCase(category: cat, layer: rng.choose([0, 3, 8]), alpha: 1.0, sharingState: 1, bounds: normalRect, title: isQL ? "Quick Look" : "画中画", ownerName: isQL ? "QuickLookUIService" : "PIPAgent", bundleId: isQL ? "com.apple.quicklook.uiservice" : "com.apple.PIPAgent", isOwnApp: false, isRegularApp: false, isOnscreen: true, hasMainSibling: false)
        case .candidateMediaPreview:
          return PreAXCase(category: cat, layer: 0, alpha: 1.0, sharingState: 1, bounds: normalRect, title: rng.choose(["图片查看", "视频播放", "photo.png", "clip.mp4", "Image Preview"]), ownerName: "微信", bundleId: BundleID.wechat, isOwnApp: false, isRegularApp: true, isOnscreen: true, hasMainSibling: true)
        }
      },
      shrink: { c in
        var out: [PreAXCase] = []
        if c.bounds.width > 160 && c.category == .preserveStandardMain {
          out.append(PreAXCase(category: c.category, layer: c.layer, alpha: c.alpha, sharingState: c.sharingState, bounds: CGRect(x: 0, y: 0, width: 160, height: max(110, c.bounds.height)), title: c.title, ownerName: c.ownerName, bundleId: c.bundleId, isOwnApp: c.isOwnApp, isRegularApp: c.isRegularApp, isOnscreen: c.isOnscreen, hasMainSibling: c.hasMainSibling))
        }
        return out
      },
      property: { c in
        let verdict = preAXClassify(
          layer: c.layer, alpha: c.alpha, sharingState: c.sharingState,
          bounds: c.bounds, title: c.title, ownerName: c.ownerName, bundleId: c.bundleId,
          isOwnApp: c.isOwnApp, isRegularApp: c.isRegularApp,
          isOnscreen: c.isOnscreen, hasMainSibling: c.hasMainSibling
        )
        switch c.category {
        case .rejectNonZeroLayer, .rejectLowAlpha, .rejectUnshared, .rejectSystemOverlay, .rejectOwnApp, .rejectNonRegular:
          if verdict != .rejectSystemOverlay {
            return "BUG-113 regression: expected .rejectSystemOverlay for \(c), got \(verdict)"
          }
        case .rejectTooSmall, .rejectUntitledFlatBar, .rejectOffscreenUntitledGhost:
          if verdict != .rejectTransientMenu {
            return "BUG-113 regression: expected .rejectTransientMenu for \(c), got \(verdict)"
          }
        case .preserveStandardMain, .preserveCompactTool160x110, .preserveSingleWindowUntitledStranger, .preserveOffscreenTitledMain:
          if verdict != .needsAXOrMain {
            return "BUG-113 false-kill regression: standard/stranger main window rejected as \(verdict) for \(c)"
          }
        case .candidateQuickLookOrPiP, .candidateMediaPreview:
          if verdict != .candidateMediaLightbox {
            return "BUG-113 regression: expected .candidateMediaLightbox for \(c), got \(verdict)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-114 (Hosted Lightbox Z-Order Exemption & Anchor Protection)

  private struct ZOrderCase: CustomStringConvertible {
    let stack: [ZOrderWindowEntry]
    let backdropId: Int
    let targetIds: [Int]
    let stageBounds: CGRect

    var description: String {
      let s = stack.map { e in
        let tag = e.windowId == backdropId ? "BD" : (e.isOwnStageWindow ? "OWN" : (targetIds.contains(e.windowId) ? "T" : (e.isHostedLightbox ? "LB" : "F")))
        return "\(tag)#\(e.windowId)"
      }.joined(separator: ",")
      return "targets=\(targetIds) stack=[\(s)]"
    }
  }

  private static func applyZOrderAction(
    _ action: BackdropZOrderAction,
    to stack: [ZOrderWindowEntry],
    backdropId: Int
  ) -> [ZOrderWindowEntry] {
    let bdEntry = stack.first(where: { $0.windowId == backdropId })
      ?? ZOrderWindowEntry(windowId: backdropId, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900), isOwnStageWindow: true)
    switch action {
    case .noOp:
      return stack
    case .anchorBelow(let anchorId):
      var next = stack.filter { $0.windowId != backdropId }
      if let idx = next.firstIndex(where: { $0.windowId == anchorId }) {
        next.insert(bdEntry, at: idx + 1)
      } else {
        next.append(bdEntry)
      }
      return next
    case .hoistBackdropThenRaiseTargets(let raiseIds):
      let raiseSet = Set(raiseIds)
      var raised: [ZOrderWindowEntry] = []
      var seenRaised = Set<Int>()
      for wid in raiseIds where seenRaised.insert(wid).inserted {
        if let e = stack.first(where: { $0.windowId == wid }) {
          raised.append(e)
        } else {
          raised.append(ZOrderWindowEntry(windowId: wid, bounds: CGRect(x: 0, y: 44, width: 700, height: 812), isOwnStageWindow: false))
        }
      }
      let ownAbove = stack.filter { $0.isOwnStageWindow && $0.windowId != backdropId }
      let sunk = stack.filter { !$0.isOwnStageWindow && $0.windowId != backdropId && !raiseSet.contains($0.windowId) }
      return ownAbove + raised + [bdEntry] + sunk
    }
  }

  private static func propBug114_HostedLightboxZOrderExemptionAndAnchorProtection() {
    let stage = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let onStageRect = CGRect(x: 100, y: 100, width: 800, height: 600)
    let offStageRect = CGRect(x: 2000, y: 100, width: 800, height: 600)
    let bdId = 9000

    let seeds: [ZOrderCase] = [
      // Witness 1: Hosted lightbox above tiled target & backdrop -> MUST be .noOp (zero backdrop hoist!)
      ZOrderCase(
        stack: [
          ZOrderWindowEntry(windowId: 501, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: true),
          ZOrderWindowEntry(windowId: 101, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: bdId, bounds: stage, isOwnStageWindow: true, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: 701, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
        ],
        backdropId: bdId, targetIds: [101], stageBounds: stage
      ),
      // Witness 2: Backdrop absent, hosted lightbox is deeper than target -> anchorBelow MUST protect lightbox (501)!
      ZOrderCase(
        stack: [
          ZOrderWindowEntry(windowId: 101, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: 501, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: true),
          ZOrderWindowEntry(windowId: 701, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
        ],
        backdropId: bdId, targetIds: [101], stageBounds: stage
      ),
      // Witness 3: Foreign window sandwiched above backdrop alongside hosted lightbox -> MUST hoist backdrop & raise BOTH lightbox + targets!
      ZOrderCase(
        stack: [
          ZOrderWindowEntry(windowId: 501, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: true),
          ZOrderWindowEntry(windowId: 701, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: 101, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: bdId, bounds: stage, isOwnStageWindow: true, isHostedLightbox: false),
        ],
        backdropId: bdId, targetIds: [101], stageBounds: stage
      ),
      // Witness 4: Hosted lightbox below backdrop -> MUST rescue lightbox above backdrop!
      ZOrderCase(
        stack: [
          ZOrderWindowEntry(windowId: 101, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: bdId, bounds: stage, isOwnStageWindow: true, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: 501, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: true),
        ],
        backdropId: bdId, targetIds: [101], stageBounds: stage
      ),
      // Witness 5: Off-stage foreign window on secondary display above backdrop -> MUST NOT trigger unnecessary hoist!
      ZOrderCase(
        stack: [
          ZOrderWindowEntry(windowId: 702, bounds: offStageRect, isOwnStageWindow: false, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: 501, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: true),
          ZOrderWindowEntry(windowId: 101, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false),
          ZOrderWindowEntry(windowId: bdId, bounds: stage, isOwnStageWindow: true, isHostedLightbox: false),
        ],
        backdropId: bdId, targetIds: [101], stageBounds: stage
      ),
    ]

    PBT.forAll(
      "PROP-BUG-114",
      "Hosted media lightboxes never trigger backdrop hoist, anchorBelow protects targets ∪ hostedLightboxes & genuine on-stage foreign windows are 100% sunk",
      adversarialSeeds: seeds,
      generate: { rng in
        let tCount = rng.nextInt(in: 1...3)
        let targets = (0..<tCount).map { 101 + $0 }
        var entries: [ZOrderWindowEntry] = []
        for wid in targets {
          if rng.nextInt(in: 0...9) != 0 {
            entries.append(ZOrderWindowEntry(windowId: wid, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: false))
          }
        }
        let lbCount = rng.nextInt(in: 0...3)
        for i in 0..<lbCount {
          entries.append(ZOrderWindowEntry(windowId: 501 + i, bounds: onStageRect, isOwnStageWindow: false, isHostedLightbox: true))
        }
        let fCount = rng.nextInt(in: 0...3)
        for i in 0..<fCount {
          let onSt = rng.nextBool()
          entries.append(ZOrderWindowEntry(windowId: 701 + i, bounds: onSt ? onStageRect : offStageRect, isOwnStageWindow: false, isHostedLightbox: false))
        }
        if rng.nextBool() {
          entries.append(ZOrderWindowEntry(windowId: 8001, bounds: CGRect(x: 0, y: 0, width: 1440, height: 44), isOwnStageWindow: true, isHostedLightbox: false))
        }
        if rng.nextInt(in: 0...5) != 0 {
          entries.append(ZOrderWindowEntry(windowId: bdId, bounds: stage, isOwnStageWindow: true, isHostedLightbox: false))
        }
        return ZOrderCase(stack: rng.shuffle(entries), backdropId: bdId, targetIds: targets, stageBounds: stage)
      },
      shrink: { c in
        PBTShrink.array(c.stack).map { ZOrderCase(stack: $0, backdropId: c.backdropId, targetIds: c.targetIds, stageBounds: c.stageBounds) }
      },
      property: { c in
        let action = computeBackdropZOrderAction(
          stack: c.stack, backdropWindowId: c.backdropId,
          targetWindowIds: c.targetIds, stageBounds: c.stageBounds
        )
        let targetSet = Set(c.targetIds)
        let hostedSet = Set(c.stack.filter { !$0.isOwnStageWindow && $0.windowId != c.backdropId && !targetSet.contains($0.windowId) && $0.isHostedLightbox }.map(\.windowId))
        let protectedSet = targetSet.union(hostedSet)

        let bdIdx = c.stack.firstIndex(where: { $0.windowId == c.backdropId })
        let presentTargets = Set(c.stack.filter { !$0.isOwnStageWindow && $0.windowId != c.backdropId && targetSet.contains($0.windowId) }.map(\.windowId))
        let allTargetsPresent = presentTargets == targetSet
        let foreignOnStageIndices = c.stack.enumerated().compactMap { idx, e -> Int? in
          guard e.windowId != c.backdropId, !e.isOwnStageWindow, !protectedSet.contains(e.windowId) else { return nil }
          return StageLayout.isForeignWindowInStage(windowRect: e.bounds, stageBounds: c.stageBounds) ? idx : nil
        }
        let protectedIndices = c.stack.enumerated().compactMap { idx, e -> Int? in
          guard e.windowId != c.backdropId, !e.isOwnStageWindow, protectedSet.contains(e.windowId) else { return nil }
          return idx
        }

        // 1. Clean state (all targets present, bd present, all protected above bd, all on-stage foreign below bd) -> MUST be .noOp
        if let bi = bdIdx, allTargetsPresent,
           protectedIndices.allSatisfy({ $0 < bi }),
           foreignOnStageIndices.allSatisfy({ $0 > bi }) {
          if action != .noOp {
            return "BUG-114 regression: hosted lightbox / clean stack triggered \(action) instead of .noOp for \(c)"
          }
        }

        // 2. If action is .anchorBelow(anchor), anchor MUST be the deepest index of (targets ∪ hostedLightboxes)
        //    and NO on-stage foreign window may sit above anchor!
        if case .anchorBelow(let anchorWid) = action {
          guard let anchorIdx = c.stack.firstIndex(where: { $0.windowId == anchorWid }) else {
            return "BUG-114 regression: anchorBelow returned absent windowId \(anchorWid)"
          }
          if let deepestProtected = protectedIndices.max(), anchorIdx < deepestProtected {
            return "BUG-114 regression: anchorBelow(\(anchorWid)@\(anchorIdx)) buried a target or hosted lightbox at idx \(deepestProtected) for \(c)"
          }
          if foreignOnStageIndices.contains(where: { $0 < anchorIdx }) {
            return "BUG-114 regression: anchorBelow left on-stage foreign window above anchor for \(c)"
          }
        }

        // 3. If action is .hoistBackdropThenRaiseTargets(wids), it MUST protect ALL targets AND ALL hostedLightboxes!
        if case .hoistBackdropThenRaiseTargets(let wids) = action {
          let raisedSet = Set(wids)
          for wid in protectedSet where !raisedSet.contains(wid) {
            return "BUG-114 regression: hoistBackdropThenRaiseTargets omitted protected window \(wid) (targets=\(c.targetIds), hosted=\(hostedSet.sorted()))"
          }
        }

        // 4. Applying action MUST converge in 1 step to a clean .noOp stack with ALL targets & hostedLightboxes above backdrop and ALL on-stage foreigns below backdrop!
        let nextStack = applyZOrderAction(action, to: c.stack, backdropId: c.backdropId)
        guard let nextBdIdx = nextStack.firstIndex(where: { $0.windowId == c.backdropId }) else {
          return "BUG-114 regression: post-action stack missing backdrop"
        }
        for (idx, e) in nextStack.enumerated() where e.windowId != c.backdropId && !e.isOwnStageWindow {
          if protectedSet.contains(e.windowId) && idx > nextBdIdx {
            return "BUG-114 regression: protected window \(e.windowId) ended up BELOW backdrop after \(action)!"
          }
          if !protectedSet.contains(e.windowId)
              && StageLayout.isForeignWindowInStage(windowRect: e.bounds, stageBounds: c.stageBounds)
              && idx < nextBdIdx {
            return "BUG-114 regression: genuine on-stage foreign window \(e.windowId) remained ABOVE backdrop after \(action)!"
          }
        }
        let followUp = computeBackdropZOrderAction(
          stack: nextStack, backdropWindowId: c.backdropId,
          targetWindowIds: c.targetIds, stageBounds: c.stageBounds
        )
        if followUp != .noOp {
          return "BUG-114 regression: post-action stack did not converge to .noOp (got \(followUp)) for \(c)"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-115 (5-Class Partition Mutual Exclusion, legacyRole & Swift <-> Rust clampMediaLightboxRect Zero Deviation)

  // CGRect has exact C ABI layout { double x, y, width, height } matching MsRect in macstage_core.h.
  private typealias RustClampLightboxFn = @convention(c) (CGRect, CGRect) -> CGRect

  private static let rustClampLightboxFFI: RustClampLightboxFn? = {
    let candidates = [
      "\(repoRoot)/core/target/release/libmacstage_core.dylib",
      "\(repoRoot)/core/target/debug/libmacstage_core.dylib",
    ]
    for path in candidates where FileManager.default.fileExists(atPath: path) {
      if let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL),
         let sym = dlsym(handle, "ms_layout_clamp_media_lightbox") {
        return unsafeBitCast(sym, to: RustClampLightboxFn.self)
      }
    }
    return nil
  }()

  /// Exact mirror of Rust `StageLayout::clamp_media_lightbox_rect` (`core/src/layout.rs:618-707`)
  /// for deterministic zero-deviation cross-language verification even when `core/target` is clean.
  private static func rustReferenceClampMediaLightbox(rect: CGRect, safeRect: CGRect) -> CGRect {
    let safe = safeRect.standardized
    let r = rect.standardized
    if r.minX >= safe.minX && r.maxX <= safe.maxX && r.minY >= safe.minY && r.maxY <= safe.maxY {
      return r
    }
    func nudgeOriginInside(_ initial: Double, _ span: Double, _ minEdge: Double, _ maxEdge: Double) -> Double {
      var origin = min(max(initial, minEdge), max(minEdge, maxEdge - span))
      for _ in 0..<4 {
        if origin + span <= maxEdge || origin <= minEdge { break }
        let next = origin.nextDown
        if !next.isFinite || next < minEdge {
          origin = minEdge
          break
        }
        origin = next
      }
      return origin
    }
    if r.width <= safe.width && r.height <= safe.height {
      let x = nudgeOriginInside(Double(r.minX), Double(r.width), Double(safe.minX), Double(safe.maxX))
      let y = nudgeOriginInside(Double(r.minY), Double(r.height), Double(safe.minY), Double(safe.maxY))
      return CGRect(x: x, y: y, width: Double(r.width), height: Double(r.height))
    }
    let rw = Double(r.width), rh = Double(r.height), sw = Double(safe.width), sh = Double(safe.height)
    let scaleW = rw > 0.0 ? sw / rw : 1.0
    let scaleH = rh > 0.0 ? sh / rh : 1.0
    let scale = min(min(scaleW, scaleH), 1.0)
    let rawW = min(min(rw * scale, sw), rw)
    let rawH = min(min(rh * scale, sh), rh)
    var outW = rawW >= 1.0 ? floor(rawW) : max(0.0, rawW)
    var outH = rawH >= 1.0 ? floor(rawH) : max(0.0, rawH)
    let x = nudgeOriginInside(Double(safe.minX) + floor(max(0.0, (sw - outW) * 0.5)), outW, Double(safe.minX), Double(safe.maxX))
    let y = nudgeOriginInside(Double(safe.minY) + floor(max(0.0, (sh - outH) * 0.5)), outH, Double(safe.minY), Double(safe.maxY))
    if x + outW > Double(safe.maxX) { outW = max(0.0, Double(safe.maxX) - x) }
    if y + outH > Double(safe.maxY) { outH = max(0.0, Double(safe.maxY) - y) }
    return CGRect(x: x, y: y, width: outW, height: outH)
  }

  private struct CrossLangParityCase: CustomStringConvertible {
    let rect: CGRect
    let safeRect: CGRect
    let role: String
    let subrole: String
    let title: String
    let isModal: Bool
    let isMain: Bool
    let hasParent: Bool
    let hasClose: Bool
    let hasZoom: Bool
    let hasMin: Bool
    let hasFS: Bool
    let sizeSettable: Bool
    let hasMainSibling: Bool
    let bundleId: String
    let isRegular: Bool
    let layer: Int

    var description: String {
      "r=(\(rect.minX),\(rect.minY),\(rect.width)x\(rect.height)) safe=(\(safeRect.minX),\(safeRect.minY),\(safeRect.width)x\(safeRect.height)) role=\(role) sub=\(subrole) L=\(layer)"
    }
  }

  private static func propBug115_FiveClassPartitionAndSwiftRustClampMediaLightboxParity() {
    let rustCapSrc = readRepoFile("core/src/capability.rs")
    let rustLaySrc = readRepoFile("core/src/layout.rs")
    let winPlatSrc = readRepoFile("windows-app/src/platform/windows.rs")
    let winTilerSrc = readRepoFile("windows-app/src/engine/tiler.rs")

    // Exact golden parity vectors from core/tests/parity_tests.rs:2224-2242
    let safe1440 = CGRect(x: 0, y: 44, width: 1440, height: 812)
    let seeds: [CrossLangParityCase] = [
      // AdaptiveMain + inside identity vector
      CrossLangParityCase(rect: CGRect(x: 320.5, y: 110.25, width: 640.5, height: 480.75), safeRect: safe1440, role: "AXWindow", subrole: "AXStandardWindow", title: "GitHub - Google Chrome", isModal: false, isMain: true, hasParent: false, hasClose: true, hasZoom: true, hasMin: true, hasFS: true, sizeSettable: true, hasMainSibling: false, bundleId: BundleID.chrome, isRegular: true, layer: 0),
      // FixedConstraintMain + pure 2D translation vector
      CrossLangParityCase(rect: CGRect(x: -80.0, y: 10.0, width: 640.5, height: 480.75), safeRect: safe1440, role: "AXWindow", subrole: "AXStandardWindow", title: "计算器", isModal: false, isMain: true, hasParent: false, hasClose: true, hasZoom: false, hasMin: true, hasFS: false, sizeSettable: false, hasMainSibling: false, bundleId: "com.apple.calculator", isRegular: true, layer: 0),
      // MediaLightbox + 4K downscale vector
      CrossLangParityCase(rect: CGRect(x: -100.0, y: -50.0, width: 3840.0, height: 2160.0), safeRect: safe1440, role: "AXWindow", subrole: "AXStandardWindow", title: "图片查看", isModal: false, isMain: false, hasParent: true, hasClose: true, hasZoom: false, hasMin: false, hasFS: false, sizeSettable: true, hasMainSibling: true, bundleId: BundleID.wechat, isRegular: true, layer: 0),
      // TransientMenuOrPopover + negative-origin display vector
      CrossLangParityCase(rect: CGRect(x: -2000.0, y: 20.0, width: 1290.0, height: 178.0), safeRect: CGRect(x: -1920, y: 44, width: 1920, height: 992), role: "AXWindow", subrole: "", title: "", isModal: false, isMain: false, hasParent: true, hasClose: false, hasZoom: false, hasMin: false, hasFS: false, sizeSettable: false, hasMainSibling: true, bundleId: BundleID.chrome, isRegular: true, layer: 0),
      // SystemOverlayOrNotification + odd aspect downscale vector
      CrossLangParityCase(rect: CGRect(x: 50, y: 10, width: 2001.0, height: 1000.0), safeRect: CGRect(x: 0, y: 44, width: 1000, height: 800), role: "AXWindow", subrole: "AXSystemDialog", title: "Notification Center", isModal: false, isMain: false, hasParent: false, hasClose: false, hasZoom: false, hasMin: false, hasFS: false, sizeSettable: false, hasMainSibling: false, bundleId: "com.apple.notificationcenterui", isRegular: false, layer: 21),
    ]

    var seenClasses = Set<WindowClass>()

    PBT.forAll(
      "PROP-BUG-115",
      "5-class WindowClass total-partition mutual exclusion, deterministic legacyRole alignment & Swift <-> Rust core/src/layout.rs clampMediaLightboxRect zero-deviation numerical parity",
      adversarialSeeds: seeds,
      generate: { rng in
        let sx = rng.nextCGFloat(in: -2560...2560).rounded()
        let sy = rng.nextCGFloat(in: -400...400).rounded()
        let sw = rng.nextCGFloat(in: 240...3840).rounded()
        let sh = rng.nextCGFloat(in: 200...2160).rounded()
        let safe = CGRect(x: sx, y: sy, width: sw, height: sh)
        let rect = CGRect(
          x: rng.nextCGFloat(in: -3000...4000).rounded() + rng.choose([0.0, 0.25, 0.5, 0.75]),
          y: rng.nextCGFloat(in: -1500...2500).rounded() + rng.choose([0.0, 0.25, 0.5, 0.75]),
          width: rng.nextCGFloat(in: 40...4200).rounded() + rng.choose([0.0, 0.5]),
          height: rng.nextCGFloat(in: 40...2800).rounded() + rng.choose([0.0, 0.5])
        )
        return CrossLangParityCase(
          rect: rect, safeRect: safe,
          role: rng.choose(["AXWindow", "AXWindow", "AXWindow", "AXMenu", "AXPopover", "AXHelpTag", "AXSheet"]),
          subrole: rng.choose(["AXStandardWindow", "AXStandardWindow", "AXDialog", "AXSheet", "AXFloatingWindow", ""]),
          title: rng.choose(["Main Doc", "图片查看", "photo.png", "Quick Look", "", "Settings"]),
          isModal: rng.nextInt(in: 0...4) == 0,
          isMain: rng.nextBool(),
          hasParent: rng.nextBool(),
          hasClose: rng.nextBool(),
          hasZoom: rng.nextBool(),
          hasMin: rng.nextBool(),
          hasFS: rng.nextBool(),
          sizeSettable: rng.nextBool(),
          hasMainSibling: rng.nextBool(),
          bundleId: rng.choose([BundleID.chrome, BundleID.wechat, "com.apple.Terminal", "com.apple.calculator", "com.apple.notificationcenterui", "com.apple.quicklook.uiservice"]),
          isRegular: rng.nextInt(in: 0...4) != 0,
          layer: rng.choose([0, 0, 0, 3, 21])
        )
      },
      shrink: { c in
        PBTShrink.cgRect(c.rect).filter { isFiniteRect($0) && $0.width > 0 && $0.height > 0 }.map { nr in
          CrossLangParityCase(
            rect: nr, safeRect: c.safeRect, role: c.role, subrole: c.subrole, title: c.title,
            isModal: c.isModal, isMain: c.isMain, hasParent: c.hasParent, hasClose: c.hasClose,
            hasZoom: c.hasZoom, hasMin: c.hasMin, hasFS: c.hasFS, sizeSettable: c.sizeSettable,
            hasMainSibling: c.hasMainSibling, bundleId: c.bundleId, isRegular: c.isRegular, layer: c.layer
          )
        }
      },
      property: { c in
        // 1. Exhaustive 5-class partition & determinism
        let cls1 = classifyWindowClass(
          role: c.role, subrole: c.subrole, title: c.title, rect: c.rect,
          isModal: c.isModal, isMain: c.isMain, hasParentWindow: c.hasParent,
          hasCloseButton: c.hasClose, hasZoomButton: c.hasZoom, hasMinimizeButton: c.hasMin,
          hasFullScreenButton: c.hasFS, sizeSettable: c.sizeSettable, hasMainSibling: c.hasMainSibling,
          bundleId: c.bundleId, ownerName: "App", isRegularApp: c.isRegular, layer: c.layer
        )
        let cls2 = classifyWindowClass(
          role: c.role, subrole: c.subrole, title: c.title, rect: c.rect,
          isModal: c.isModal, isMain: c.isMain, hasParentWindow: c.hasParent,
          hasCloseButton: c.hasClose, hasZoomButton: c.hasZoom, hasMinimizeButton: c.hasMin,
          hasFullScreenButton: c.hasFS, sizeSettable: c.sizeSettable, hasMainSibling: c.hasMainSibling,
          bundleId: c.bundleId, ownerName: "App", isRegularApp: c.isRegular, layer: c.layer
        )
        if cls1 != cls2 {
          return "BUG-115 regression: classifyWindowClass non-deterministic"
        }
        seenClasses.insert(cls1)

        // Exact mutual exclusion & legacyRole mapping across all 5 WindowClass cases
        let expectedRole: WindowRole
        let expectedManageable: Bool
        switch cls1 {
        case .adaptiveMain, .fixedConstraintMain:
          expectedRole = .main; expectedManageable = true
        case .mediaLightbox:
          expectedRole = .popup; expectedManageable = false
        case .transientMenuOrPopover, .systemOverlayOrNotification:
          expectedRole = .utility; expectedManageable = false
        }
        if cls1.legacyRole != expectedRole || cls1.isManageableMain != expectedManageable {
          return "BUG-115 regression: WindowClass.\(cls1) legacyRole=\(cls1.legacyRole) (exp \(expectedRole)) manageable=\(cls1.isManageableMain)"
        }

        // 2. Swift StageLayout.clampMediaLightboxRect vs Rust core/src/layout.rs exact numerical zero deviation
        let swiftOut = StageLayout.clampMediaLightboxRect(c.rect, safeRect: c.safeRect)
        let rustRefOut = rustReferenceClampMediaLightbox(rect: c.rect, safeRect: c.safeRect)
        if swiftOut.origin.x.bitPattern != rustRefOut.origin.x.bitPattern
            || swiftOut.origin.y.bitPattern != rustRefOut.origin.y.bitPattern
            || swiftOut.size.width.bitPattern != rustRefOut.size.width.bitPattern
            || swiftOut.size.height.bitPattern != rustRefOut.size.height.bitPattern {
          return "BUG-115 regression: Swift clampMediaLightboxRect \(swiftOut) diverged from Rust core/src/layout.rs \(rustRefOut) for \(c)"
        }
        // If compiled Rust dylib is present, also verify live C-ABI ms_layout_clamp_media_lightbox bit-for-bit!
        if let ffi = rustClampLightboxFFI {
          let ffiOut = ffi(c.rect, c.safeRect)
          if swiftOut.minX.bitPattern != ffiOut.minX.bitPattern
              || swiftOut.minY.bitPattern != ffiOut.minY.bitPattern
              || swiftOut.width.bitPattern != ffiOut.width.bitPattern
              || swiftOut.height.bitPattern != ffiOut.height.bitPattern {
            return "BUG-115 regression: Swift \(swiftOut) != live Rust C-ABI \(ffiOut)"
          }
        }

        // 3. Cross-platform Rust & Windows parity source anchors
        if !rustCapSrc.contains("pub enum WindowClass")
            || !rustCapSrc.contains("AdaptiveMain")
            || !rustCapSrc.contains("FixedConstraintMain")
            || !rustCapSrc.contains("MediaLightbox")
            || !rustCapSrc.contains("TransientMenuOrPopover")
            || !rustCapSrc.contains("SystemOverlayOrNotification") {
          return "BUG-115 regression: core/src/capability.rs missing 5-class WindowClass definition"
        }
        if !rustLaySrc.contains("pub fn clamp_media_lightbox_rect(") {
          return "BUG-115 regression: core/src/layout.rs missing clamp_media_lightbox_rect"
        }
        if !winPlatSrc.contains("classify_win32_window_class") || !winTilerSrc.contains("clamp_media_lightbox_into_safe_zone") {
          return "BUG-115 regression: windows-app missing 5-class classifier or lightbox safe-zone clamp"
        }
        return nil
      }
    )

    if seenClasses.count < 5 {
      PBT.failures.append("[PROP-BUG-115] coverage warning: only hit \(seenClasses.count)/5 WindowClass variants: \(seenClasses)")
    }
  }

  // MARK: - PROP-BUG-116 (NotificationInbox Bounded Ring, Dual Dedup, Self-Loop, Truncation, Unread & macOS 27 AXDescription)

  private enum InboxOp: Equatable, CustomStringConvertible {
    case seedBaseline([String])
    case ingestNormal(axId: String, app: String, bid: String?, title: String, sub: String, body: String, now: Double, dedupWin: Double)
    case ingestSelfLoop(variant: Int, now: Double)
    case ingestOversized(axId: String, now: Double)
    case ingestDuplicateLast(newAxId: String, dt: Double, dedupWin: Double)
    case ingestEmpty(now: Double)
    case markRead(index: Int)
    case markAllRead
    case dismiss(index: Int)
    case clearAll(resetHistory: Bool)
    case queryMarquee(now: Double, ttl: Double, limit: Int)

    var description: String {
      switch self {
      case .seedBaseline(let ids): return "seed(\(ids.count))"
      case .ingestNormal(let ax, let app, _, let t, _, _, let now, let dw): return "in(\(ax),\(app),\(t.prefix(8)),t=\(now),dw=\(dw))"
      case .ingestSelfLoop(let v, let now): return "self(\(v),t=\(now))"
      case .ingestOversized(let ax, let now): return "big(\(ax),t=\(now))"
      case .ingestDuplicateLast(let ax, let dt, let dw): return "dup(\(ax),dt=\(dt),dw=\(dw))"
      case .ingestEmpty(let now): return "empty(t=\(now))"
      case .markRead(let i): return "read(\(i))"
      case .markAllRead: return "readAll"
      case .dismiss(let i): return "dismiss(\(i))"
      case .clearAll(let r): return "clear(\(r))"
      case .queryMarquee(let now, let ttl, let lim): return "marquee(t=\(now),ttl=\(ttl),lim=\(lim))"
      }
    }
  }

  private struct InboxSeqCase: CustomStringConvertible {
    let ops: [InboxOp]
    let axDescSample: (appName: String, title: String, subtitle: String, body: String, form: Int)

    var description: String { "ops(\(ops.count))=\(ops.prefix(8)) form=\(axDescSample.form) app='\(axDescSample.appName)'" }
  }

  private static func propBug116_NotificationInboxBoundedRingDualDedupSelfLoopAndMacOS27Parsing() {
    // Adversarial seeds targeting every single boundary:
    // 1) Ring buffer overflow (>64 items) + UUID LRU overflow (>256 UUIDs)
    var ringOverflowOps: [InboxOp] = []
    for i in 0..<80 {
      ringOverflowOps.append(.ingestNormal(axId: "UUID-\(i)", app: "Slack", bid: "com.tinyspeck.slackmacgap", title: "Msg \(i)", sub: "", body: "Body \(i)", now: 1000.0 + Double(i) * 10.0, dedupWin: 5.0))
    }
    var uuidLruOps: [InboxOp] = [.seedBaseline((0..<270).map { "BASE-\($0)" })]
    uuidLruOps.append(.ingestNormal(axId: "BASE-269", app: "Mail", bid: "com.apple.mail", title: "DupBase", sub: "", body: "Should reject", now: 2000.0, dedupWin: 5.0))

    // 2) Dual dedup: UUID exact reject + content fingerprint with adversarial dedupWindow < 3.0s & NaN
    let dedupOps: [InboxOp] = [
      .ingestNormal(axId: "U1", app: "WeChat", bid: BundleID.wechat, title: "张三", sub: "", body: "在吗", now: 1000.0, dedupWin: 0.1),
      .ingestNormal(axId: "U1", app: "WeChat", bid: BundleID.wechat, title: "完全不同", sub: "", body: "同UUID拒收", now: 1050.0, dedupWin: 5.0),
      .ingestDuplicateLast(newAxId: "U2", dt: 2.9, dedupWin: 0.0), // minDedupWindow==3.0 MUST merge!
      .ingestDuplicateLast(newAxId: "U3", dt: -2.5, dedupWin: .nan), // out-of-order within default 5.0s MUST merge!
      .ingestDuplicateLast(newAxId: "U4", dt: 10.0, dedupWin: 3.0), // past window -> new item
    ]

    // 3) All self-loop variants + oversized truncation + NaN/Inf/negative timestamps
    let selfAndEdgeOps: [InboxOp] = [
      .ingestSelfLoop(variant: 0, now: 1000.0),
      .ingestSelfLoop(variant: 1, now: 1001.0),
      .ingestSelfLoop(variant: 2, now: 1002.0),
      .ingestSelfLoop(variant: 3, now: 1003.0),
      .ingestSelfLoop(variant: 4, now: 1004.0),
      .ingestSelfLoop(variant: 5, now: 1005.0),
      .ingestOversized(axId: "BIG-1", now: .nan),
      .ingestOversized(axId: "BIG-2", now: .infinity),
      .ingestOversized(axId: "BIG-3", now: -999.0),
      .ingestEmpty(now: 1010.0),
      .queryMarquee(now: .nan, ttl: -5, limit: -1),
      .queryMarquee(now: 200.0, ttl: 9999.0, limit: 4),
    ]

    let seeds: [InboxSeqCase] = [
      InboxSeqCase(ops: ringOverflowOps, axDescSample: ("日历", "团队周会", "会议室 A", "10 分钟后开始", 0)),
      InboxSeqCase(ops: uuidLruOps, axDescSample: ("微信", "张三", "", "晚上一起吃饭吗？", 1)),
      InboxSeqCase(ops: dedupOps, axDescSample: ("脚本编辑器", "脚本编辑器", "", "验证纯正文通知边界", 2)),
      InboxSeqCase(ops: selfAndEdgeOps, axDescSample: ("Google Chrome", "Build Succeeded", "CI Pipeline", "All 128 checks passed", 0)),
    ]

    PBT.forAll(
      "PROP-BUG-116",
      "NotificationInbox enforces <=64 ring, <=256 UUID LRU, >=3.0s content dedup with repeatCount merge, self-loop rejection, 160/400 truncation, unread conservation, NaN/out-of-order immunity & macOS 27 3-form AXDescription parsing",
      adversarialSeeds: seeds,
      generate: { rng in
        let opCount = rng.nextInt(in: 8...45)
        var ops: [InboxOp] = []
        ops.reserveCapacity(opCount)
        var t = 10_000.0
        for i in 0..<opCount {
          let pick = rng.nextInt(in: 0...13)
          switch pick {
          case 0:
            let n = rng.nextInt(in: 1...8)
            ops.append(.seedBaseline((0..<n).map { "SEED-\(i)-\($0)" }))
          case 1, 2, 3, 4:
            let dt = rng.choose([-12.0, -2.0, 0.0, 1.5, 4.0, 12.0, 60.0])
            let ts = rng.nextInt(in: 0...9) == 0 ? rng.choose([.nan, .infinity, -.infinity, -50.0]) : max(0, t + dt)
            if ts.isFinite { t = max(t, ts) }
            let app = rng.choose(["微信", "Slack", "Mail", "日历", "Google Chrome", "Terminal"])
            let bid: String? = rng.choose([BundleID.wechat, "com.tinyspeck.slackmacgap", "com.apple.mail", BundleID.chrome, nil])
            let axId = rng.nextBool() ? "AX-\(rng.nextInt(in: 0...20))" : ""
            ops.append(.ingestNormal(
              axId: axId, app: app, bid: bid,
              title: rng.choose(["Alert \(i % 5)", "会议提醒", "Build #\(i)", ""]),
              sub: rng.choose(["", "Sub \(i % 3)"]),
              body: rng.choose(["Payload \(i % 4)", "测试消息内容", "CI green"]),
              now: ts,
              dedupWin: rng.choose([-5.0, 0.0, 1.5, 3.0, 5.0, .nan])
            ))
          case 5:
            ops.append(.ingestSelfLoop(variant: rng.nextInt(in: 0...5), now: t + 1))
          case 6:
            ops.append(.ingestOversized(axId: "OV-\(i)", now: t + 1))
          case 7, 8:
            ops.append(.ingestDuplicateLast(
              newAxId: "DUP-\(i)",
              dt: rng.choose([-2.5, 0.0, 1.0, 2.99, 3.0, 4.9, 10.0]),
              dedupWin: rng.choose([-2.0, 0.0, 1.0, 3.0, 5.0, .nan])
            ))
          case 9:
            ops.append(.ingestEmpty(now: t))
          case 10:
            ops.append(.markRead(index: rng.nextInt(in: 0...10)))
          case 11:
            ops.append(.dismiss(index: rng.nextInt(in: 0...10)))
          case 12:
            if rng.nextBool() { ops.append(.markAllRead) } else { ops.append(.clearAll(resetHistory: rng.nextBool())) }
          default:
            ops.append(.queryMarquee(now: t + rng.choose([-10.0, 0.0, 30.0, 150.0, .nan]), ttl: rng.choose([-1.0, 60.0, 120.0, 500.0, .nan]), limit: rng.choose([-1, 0, 2, 4])))
          }
        }
        let appName = rng.choose(["微信", "脚本编辑器", "日历", "企业微信", "Google Chrome", "Visual Studio Code", "Slack", "Messages"])
        let form = rng.nextInt(in: 0...2)
        let title = form == 2 ? appName : rng.choose(["新消息", "会议提醒", "Build Passed", "张三"])
        let subtitle = form == 0 ? rng.choose(["研发群", "CI/CD", "会议室 B"]) : ""
        let body = rng.choose(["部署已完成", "10 分钟后开始讨论", "Hello from macOS 27 notification banner"])
        return InboxSeqCase(ops: ops, axDescSample: (appName, title, subtitle, body, form))
      },
      shrink: { c in
        PBTShrink.array(c.ops).map { InboxSeqCase(ops: $0, axDescSample: c.axDescSample) }
      },
      property: { c in
        var inbox = NotificationInbox()
        var lastIngested: (app: String, bid: String?, title: String, sub: String, body: String, at: Double)? = nil

        for (stepIdx, op) in c.ops.enumerated() {
          switch op {
          case .seedBaseline(let ids):
            inbox.seedBaseline(axIdentifiers: ids)
          case .ingestNormal(let axId, let app, let bid, let title, let sub, let body, let now, let dw):
            let res = inbox.ingest(axIdentifier: axId, appName: app, bundleId: bid, appPath: nil, title: title, subtitle: sub, body: body, now: now, dedupWindow: dw)
            if let item = res {
              lastIngested = (item.appName, item.bundleId, item.title, item.subtitle, item.body, item.receivedAt)
            }
          case .ingestSelfLoop(let variant, let now):
            let beforeCount = inbox.items.count
            let beforeUnread = inbox.unreadCount
            let res: SystemNotificationItem?
            switch variant % 6 {
            case 0:
              res = inbox.ingest(axIdentifier: "SELF-\(stepIdx)", appName: "AnyApp", bundleId: BundleID.macStage, title: "Hello", body: "Loop", now: now)
            case 1:
              res = inbox.ingest(axIdentifier: "SELF-\(stepIdx)", appName: "MacStage", bundleId: nil, title: "Hello", body: "Loop", now: now)
            case 2:
              res = inbox.ingest(axIdentifier: "SELF-\(stepIdx)", appName: "MacStage · Stage", bundleId: nil, title: "Hello", body: "Loop", now: now)
            case 3:
              res = inbox.ingest(axIdentifier: "SELF-\(stepIdx)", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", title: "[macstage-probe] ping", body: "probe", now: now)
            case 4:
              res = inbox.ingest(axIdentifier: "SELF-\(stepIdx)", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", title: "Normal", body: "__macstage_probe__123", now: now)
            default:
              res = inbox.ingest(axIdentifier: "SELF-\(stepIdx)", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", title: "stage 探针测试", body: "probe", now: now)
            }
            if res != nil || inbox.items.count != beforeCount || inbox.unreadCount != beforeUnread {
              return "BUG-116 regression: self-loop notification variant \(variant) was NOT rejected at step \(stepIdx)!"
            }
          case .ingestOversized(let axId, let now):
            let bigTitle = String(repeating: "标", count: 260)
            let bigSub = String(repeating: "S", count: 240)
            let bigBody = String(repeating: "正", count: 620)
            if let item = inbox.ingest(axIdentifier: axId, appName: String(repeating: "A", count: 220), bundleId: "com.example.big", title: bigTitle, subtitle: bigSub, body: bigBody, now: now) {
              if item.title.count > NotificationInbox.maxTitleLength
                  || item.subtitle.count > NotificationInbox.maxTitleLength
                  || item.body.count > NotificationInbox.maxBodyLength
                  || item.appName.count > NotificationInbox.maxTitleLength {
                return "BUG-116 regression: field exceeded truncation cap (t=\(item.title.count), s=\(item.subtitle.count), b=\(item.body.count), a=\(item.appName.count))"
              }
              if !item.receivedAt.isFinite || item.receivedAt < 0 {
                return "BUG-116 regression: non-finite/negative receivedAt=\(item.receivedAt)"
              }
            }
          case .ingestDuplicateLast(let newAxId, let dt, let dw):
            guard let prev = lastIngested else { break }
            let prevCleanBid = prev.bid?.trimmingCharacters(in: .whitespacesAndNewlines)
            let prevKey = (prevCleanBid?.isEmpty == false) ? prevCleanBid!.lowercased() : prev.app.lowercased()
            guard let existing = inbox.items.first(where: { item in
              let eb = item.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
              let ek = (eb?.isEmpty == false) ? eb!.lowercased() : item.appName.lowercased()
              return ek == prevKey && item.title == prev.title && item.subtitle == prev.sub && item.body == prev.body
            }) else { break }
            let effWin = dw.isFinite ? max(NotificationInbox.minDedupWindow, dw) : NotificationInbox.defaultDedupWindow
            let targetNow = max(0.0, existing.receivedAt + dt)
            let withinWin = abs(targetNow - existing.receivedAt) <= effWin
            let prevRepeat = existing.repeatCount
            let prevCount = inbox.items.count
            let res = inbox.ingest(axIdentifier: newAxId, appName: prev.app, bundleId: prev.bid, title: prev.title, subtitle: prev.sub, body: prev.body, now: targetNow, dedupWindow: dw)
            if withinWin {
              if res != nil {
                return "BUG-116 regression: content duplicate within effWin=\(effWin)s (dt=\(dt)) inserted new item instead of merging"
              }
              if inbox.items.count != prevCount {
                return "BUG-116 regression: content duplicate changed items.count from \(prevCount) to \(inbox.items.count)"
              }
              if let top = inbox.items.first, top.repeatCount != min(9999, prevRepeat + 1) {
                return "BUG-116 regression: merged repeatCount=\(top.repeatCount) != \(min(9999, prevRepeat + 1))"
              }
            }
          case .ingestEmpty(let now):
            let before = inbox.items.count
            if inbox.ingest(axIdentifier: "EMP-\(stepIdx)", appName: "App", title: "  ", subtitle: "\n", body: "\t", now: now) != nil || inbox.items.count != before {
              return "BUG-116 regression: whitespace-only notification was accepted"
            }
          case .markRead(let i):
            if !inbox.items.isEmpty {
              inbox.markRead(inbox.items[i % inbox.items.count].id)
            }
          case .markAllRead:
            inbox.markAllRead()
            if inbox.unreadCount != 0 {
              return "BUG-116 regression: markAllRead left unreadCount=\(inbox.unreadCount)"
            }
          case .dismiss(let i):
            if !inbox.items.isEmpty {
              let id = inbox.items[i % inbox.items.count].id
              inbox.dismiss(id)
              if inbox.items.contains(where: { $0.id == id }) {
                return "BUG-116 regression: dismiss(\(id)) did not remove item"
              }
            }
          case .clearAll(let resetHistory):
            inbox.clearAll(resetHistory: resetHistory)
            if !inbox.items.isEmpty || inbox.unreadCount != 0 {
              return "BUG-116 regression: clearAll left items or unreadCount"
            }
            if resetHistory && inbox.seenUUIDCount != 0 {
              return "BUG-116 regression: clearAll(resetHistory: true) left seenUUIDCount=\(inbox.seenUUIDCount)"
            }
          case .queryMarquee(let now, let ttl, let limit):
            let mq = inbox.marqueeItems(now: now, ttl: ttl, limit: limit)
            if mq.count > max(0, limit) {
              return "BUG-116 regression: marqueeItems count \(mq.count) > limit \(limit)"
            }
            let safeNow = (now.isFinite && now >= 0) ? now : 0
            let effTTL = (ttl.isFinite && ttl > 0) ? min(120.0, ttl) : 120.0
            for m in mq {
              if m.priority != .high {
                return "BUG-116 regression: marquee item priority \(m.priority) != .high"
              }
              if !m.at.isFinite || safeNow < m.at || (safeNow - m.at) > effTTL + 1e-9 {
                return "BUG-116 regression: marquee item violated 120s TTL (now=\(safeNow), at=\(m.at), ttl=\(effTTL))"
              }
            }
          }

          // Universal invariants after EVERY step
          if inbox.items.count > NotificationInbox.maxItems {
            return "BUG-116 regression: items.count=\(inbox.items.count) > maxItems=64 at step \(stepIdx)"
          }
          if inbox.seenUUIDCount > NotificationInbox.maxUUIDHistory {
            return "BUG-116 regression: seenUUIDCount=\(inbox.seenUUIDCount) > maxUUIDHistory=256 at step \(stepIdx)"
          }
          let computedUnread = inbox.items.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
          if inbox.unreadCount != computedUnread || inbox.unreadCount < 0 || inbox.unreadCount > inbox.items.count {
            return "BUG-116 regression: unreadCount conservation violated (\(inbox.unreadCount) vs \(computedUnread)) at step \(stepIdx)"
          }
          let ids = inbox.items.map(\.id)
          if Set(ids).count != ids.count {
            return "BUG-116 regression: duplicate item IDs in inbox: \(ids)"
          }
          for it in inbox.items {
            if it.title.count > 160 || it.subtitle.count > 160 || it.body.count > 400 || it.appName.count > 160 {
              return "BUG-116 regression: field cap violated on \(it.id)"
            }
            if !it.receivedAt.isFinite || it.receivedAt < 0 || it.repeatCount < 1 {
              return "BUG-116 regression: invalid timestamp/repeatCount on \(it.id)"
            }
          }
        }

        // macOS 27 3-form AXDescription source App name extraction
        let s = c.axDescSample
        let desc: String
        switch s.form {
        case 0: desc = "\(s.appName) \(s.title), \(s.subtitle), \(s.body)"
        case 1: desc = "\(s.appName) \(s.title), \(s.body)"
        default: desc = "\(s.appName) \(s.body)"
        }
        let extracted = NotificationInbox.extractSourceAppName(description: desc, title: s.title, body: s.body)
        if extracted != s.appName {
          return "BUG-116 regression: extractSourceAppName(form=\(s.form), desc='\(desc)', title='\(s.title)', body='\(s.body)') == '\(extracted)', expected '\(s.appName)'"
        }
        // Empty description fallback
        if NotificationInbox.extractSourceAppName(description: "", title: "", body: "") != "系统通知" {
          return "BUG-116 regression: empty extractSourceAppName did not fallback to '系统通知'"
        }
        return nil
      }
    )
  }
}
