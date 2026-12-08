import ApplicationServices
import Cocoa
import SwiftUI

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
  private let allowsKey: Bool

  required init(rootView: Content) {
    self.allowsKey = false
    super.init(rootView: rootView)
  }

  init(rootView: Content, allowsKey: Bool) {
    self.allowsKey = allowsKey
    super.init(rootView: rootView)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }
  /// 仅对含输入框的面板（顶栏发送框 / 右抽屉 / 模态窗）返回 true；左栏等纯按钮面板严格遵守 ADR-0004 不抢 key 焦点
  override var needsPanelToBecomeKey: Bool { allowsKey }
}

private final class StageFloatingPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  init(contentRect: NSRect, allowImmediateKey: Bool = false) {
    super.init(
      contentRect: contentRect,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    self.isFloatingPanel = true
    self.level = .floating
    self.hidesOnDeactivate = false
    self.becomesKeyOnlyIfNeeded = !allowImmediateKey
    self.backgroundColor = .clear
    self.isOpaque = false
    self.hasShadow = true
    self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    self.isMovableByWindowBackground = false
    self.animationBehavior = .none
  }
}

private final class StageBackdropWindow: NSWindow {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init(contentRect: NSRect) {
    super.init(
      contentRect: contentRect,
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    self.identifier = NSUserInterfaceItemIdentifier("MacStageMainBackdrop")
    self.level = .normal
    self.hidesOnDeactivate = false
    self.backgroundColor = NSColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1.0)
    self.isOpaque = true
    self.hasShadow = false
    self.collectionBehavior = [.canJoinAllSpaces]
    self.isMovableByWindowBackground = false
    self.animationBehavior = .none
  }
}

@MainActor
final class PerimeterStageController: ObservableObject {
  private unowned let store: MissionStore
  @Published private(set) var isActive: Bool = false
  @Published var activeWellRectsInBackdrop: [CGRect] = []
  /// 每个槽位对应的实体（与 activeWellRectsInBackdrop 一一对应），以及真窗口尚未就位的槽位
  @Published var wellEntityIds: [String] = []
  @Published var pendingWellIds: Set<String> = []
  /// 前景 GPU 毛玻璃形变过渡遮罩（3↔2↔1 栏 / 中转篮开合时掩盖 App 侧边栏重排与列宽突变）
  @Published var veilWellRects: [CGRect] = []
  @Published var veilWellEntityIds: [String] = []
  /// 最近一次连排的舞台区域，用于在选择 App 时提前判断放不放得下
  private(set) var lastRibbonSlotRect: CGRect = .zero
  /// 当前平铺在舞台上的 App 进程及同包体路径前缀（覆盖 WeChatAppEx / WeApp 等看图与小程序子进程）
  private var tiledPids: Set<pid_t> = []
  private var tiledAppPathPrefixes: [String] = []
  private var tiledOwnerNames: Set<String> = []
  /// 已调整过位置的弹出子窗口 ID（只在新出现时调整一次，不抢用户手动拖拽）
  private var handledPopupWindowIds: Set<Int> = []
  private struct PopupClampRecord {
    var firstSeenAt: CFAbsoluteTime
    var lastSize: CGSize
    var attempts: Int
    var lastAttemptAt: CFAbsoluteTime
  }
  private var popupClampRecords: [Int: PopupClampRecord] = [:]
  private var inFlightPopupWids: Set<Int> = []
  private var topBarYieldedForPopup: Bool = false
  private var bottomBarYieldedForPopup: Bool = false
  private var childWindowWatchTask: Task<Void, Never>?
  private var lastStageSlotRect: NSRect = .zero
  private var lastTiledWellRects: [NSRect] = []
  private var lastTiledEntityRectById: [String: NSRect] = [:]
  private var lastTiledColumnWidths: [CGFloat] = []
  /// 上一批已在舞台上的实体（只给新上台的槽位显示占位）
  private var lastTiledEntityIds: Set<String> = []

  private var backdropWindow: StageBackdropWindow?
  private var transitionVeilPanel: StageFloatingPanel?
  private var veilGeneration: Int = 0
  private var veilDismissStartedGen: Int = -1
  private var topPanel: StageFloatingPanel?
  private var toastPanel: StageFloatingPanel?
  private var rightDrawerPanel: StageFloatingPanel?
  private var ribbonScrollPanel: StageFloatingPanel?
  private var centerCliPanel: StageFloatingPanel?
  private var modalOverlayPanel: StageFloatingPanel?
  private var ribbonWheelMonitor: Any?
  private var wheelAccumDelta: CGFloat = 0
  private var lastWheelStepAt: CFAbsoluteTime = 0

  private var lastLayoutSignature: String = ""
  private var lastTiledColumnCount: Int? = nil
  private var lastRibbonFitNote: String = ""
  private var pinnedStageScreen: NSScreen?
  private var pinnedStageDisplayID: CGDirectDisplayID?
  private var screenParamsObserver: NSObjectProtocol?
  private var handledOffScreenAXPopupKeys: Set<String> = []
  private var lastAXPopupScanAt: CFAbsoluteTime = 0
  private var isRescuingAXPopups: Bool = false
  private var lastSandwichedHealAt: CFAbsoluteTime = 0

  /// 背景窗向下延展覆盖系统 Dock 下方桌面壁纸，同时顶边对齐 `visible.maxY`（菜单栏之下）
  private func backdropFrame(for screen: NSScreen, visible: NSRect) -> NSRect {
    let bottomY = screen.frame.minY
    let topY = visible.maxY
    return NSRect(
      x: screen.frame.minX,
      y: bottomY,
      width: screen.frame.width,
      height: max(visible.height, topY - bottomY)
    )
  }

  private static func displayID(for screen: NSScreen?) -> CGDirectDisplayID? {
    guard let num = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
      return nil
    }
    return CGDirectDisplayID(num.uint32Value)
  }

  private func resolvePinnedStageScreen(mainWin: NSWindow?) -> NSScreen? {
    if let pinned = pinnedStageScreen,
       NSScreen.screens.contains(where: { $0 === pinned }) {
      return pinned
    }
    if let targetId = pinnedStageDisplayID,
       let matchedById = NSScreen.screens.first(where: { Self.displayID(for: $0) == targetId }) {
      pinnedStageScreen = matchedById
      return matchedById
    }
    let chosen = mainWin?.screen ?? NSScreen.main ?? NSScreen.screens.first
    pinnedStageScreen = chosen
    pinnedStageDisplayID = Self.displayID(for: chosen)
    return chosen
  }

  init(store: MissionStore) {
    self.store = store
    // 拔插外接显示器时释放失效屏幕引用并自动重排到当前存活屏，避免 SkyLight invalid display identifier
    screenParamsObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.isActive else { return }
        if let pinned = self.pinnedStageScreen,
           !NSScreen.screens.contains(where: { $0 === pinned }) {
          if let targetId = self.pinnedStageDisplayID,
             let matched = NSScreen.screens.first(where: { Self.displayID(for: $0) == targetId }) {
            self.pinnedStageScreen = matched
          } else {
            self.pinnedStageScreen = nil
            self.pinnedStageDisplayID = nil
          }
        }
        self.lastLayoutSignature = ""
        self.store.tilingEngine.clearKnownMinWidths()
        self.syncStageLayout(forceRetile: true)
      }
    }
  }

  func syncStageLayout(forceRetile: Bool = false) {
    let shouldBePerimeter = (store.viewMode == .stage)

    if !shouldBePerimeter {
      // 切回空间模式采用惰性归还：保留外部窗口舞台尺寸，让二次复切秒开；仅在退出/红黄键/主动归还时还原
      deactivateIfNeeded(reactivateMainWindow: true, restoreWindows: false)
      return
    }

    let mainWin = store.tilingEngine.mainMacStageWindow()
    guard let screen = resolvePinnedStageScreen(mainWin: mainWin) else { return }

    let visible = screen.visibleFrame
    guard visible.width > 640, visible.height > 440 else { return }
    let bdFrame = backdropFrame(for: screen, visible: visible)

    let entering = !isActive
    isActive = true
    store.tilingEngine.isPerimeterModeActive = true
    startChildWindowWatcherIfNeeded()

    ensureWindowsCreated(visible: visible)

    if let backdropWindow {
      backdropWindow.backgroundColor = store.theme == .dusk
        ? NSColor(red: 0.035, green: 0.042, blue: 0.062, alpha: 1.0)
        : NSColor(red: 0.968, green: 0.955, blue: 0.928, alpha: 1.0)
      if backdropWindow.frame != bdFrame {
        backdropWindow.setFrame(bdFrame, display: true)
      }
      backdropWindow.alphaValue = 1
      if entering, let mainWin, mainWin.isVisible {
        // 先让不透明背景窗托在主窗口正下方，再淡出主窗口，避免透出底层其它 App
        backdropWindow.order(.below, relativeTo: mainWin.windowNumber)
      } else if !backdropWindow.isVisible {
        backdropWindow.orderFrontRegardless()
      }
    }

    if let mainWin, mainWin.isVisible {
      if entering {
        NSAnimationContext.runAnimationGroup({ ctx in
          ctx.duration = Self.transitionOut
          mainWin.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak mainWin] in
          MainActor.assumeIsolated {
            if self?.isActive == true { mainWin?.orderOut(nil) }
            mainWin?.alphaValue = 1
          }
        })
      } else {
        mainWin.orderOut(nil)
      }
    }

    let hasRightDrawer = shouldShowRightDrawerNow()

    // 几何计算见 StageLayout（12pt 外边距 / 10pt 内间距 / 统一 40pt 单层底栏）
    let layout = StageLayout.compute(visible: visible, hasRightDrawer: hasRightDrawer)
    let topFrame = layout.topBar
    let rightFrame = layout.rightDrawer
    let stageSlotRect = layout.stageSlot
    let prevStageSlotRect = lastStageSlotRect
    lastStageSlotRect = stageSlotRect

    // Position perimeter floating panels cleanly
    if let topPanel {
      topPanel.ignoresMouseEvents = false
      topPanel.alphaValue = 1
      if topPanel.frame != topFrame {
        topPanel.setFrame(topFrame, display: true)
      }
      if !topPanel.isVisible { topPanel.orderFrontRegardless() }
    }

    if let toastPanel {
      if store.toastMessage != nil {
        let toastY = visible.minY + (layout.showsRibbonScrollBar ? 60 : 18)
        let tf = NSRect(
          x: visible.midX - 240,
          y: toastY,
          width: 480,
          height: 36
        )
        if toastPanel.frame != tf {
          toastPanel.setFrame(tf, display: true)
        }
        if !toastPanel.isVisible { toastPanel.orderFrontRegardless() }
      } else if toastPanel.isVisible {
        toastPanel.orderOut(nil)
      }
    }

    if let ribbonScrollPanel {
      if layout.showsRibbonScrollBar {
        ribbonScrollPanel.ignoresMouseEvents = false
        ribbonScrollPanel.alphaValue = 1
        if ribbonScrollPanel.frame != layout.ribbonScrollBar {
          ribbonScrollPanel.setFrame(layout.ribbonScrollBar, display: true)
        }
        if !ribbonScrollPanel.isVisible { ribbonScrollPanel.orderFrontRegardless() }
        installRibbonWheelMonitorIfNeeded()
      } else if ribbonScrollPanel.isVisible {
        ribbonScrollPanel.orderOut(nil)
      }
    }

    if let rightDrawerPanel {
      let drawerWasVisible = rightDrawerPanel.isVisible
      if hasRightDrawer {
        rightDrawerPanel.ignoresMouseEvents = false
        if rightDrawerPanel.frame != rightFrame {
          rightDrawerPanel.setFrame(rightFrame, display: true)
        }
        if !drawerWasVisible {
          rightDrawerPanel.alphaValue = 1
          rightDrawerPanel.orderFrontRegardless()
          if !entering {
            animateIn(rightDrawerPanel, offset: CGSize(width: 14, height: 0))
          }
        } else if rightDrawerPanel.alphaValue < 0.99 {
          rightDrawerPanel.alphaValue = 1
        }
      } else if drawerWasVisible {
        if entering {
          rightDrawerPanel.orderOut(nil)
        } else {
          animateRightDrawerOut(rightDrawerPanel)
        }
      }
    }

    if entering {
      animateIn(topPanel, offset: CGSize(width: 0, height: 14))
      animateIn(rightDrawerPanel, offset: CGSize(width: 14, height: 0))
      animateIn(ribbonScrollPanel, offset: CGSize(width: 0, height: -12))
    }

    // Handle active sheet/modal when main window is hidden
    let hasModal = (store.agentRegistryOpen || store.commandPaletteOpen || store.settingsOpen || store.dockCustomizeOpen || store.cropEditorEntityId != nil)
    if let modalOverlayPanel {
      if hasModal {
        let wasVisible = modalOverlayPanel.isVisible
        let modalSize: NSSize = {
          if store.commandPaletteOpen { return NSSize(width: 560, height: 440) }
          if store.settingsOpen { return NSSize(width: 500, height: 470) }
          if store.agentRegistryOpen { return NSSize(width: 660, height: 490) }
          return NSSize(width: 680, height: 520)
        }()
        let mf = NSRect(
          x: visible.midX - modalSize.width * 0.5,
          y: visible.midY - modalSize.height * 0.5,
          width: modalSize.width,
          height: modalSize.height
        )
        if modalOverlayPanel.frame != mf {
          modalOverlayPanel.setFrame(mf, display: true)
        }
        if !wasVisible {
          NSApp.activate(ignoringOtherApps: true)
        }
        modalOverlayPanel.makeKeyAndOrderFront(nil)
      } else if modalOverlayPanel.isVisible {
        modalOverlayPanel.orderOut(nil)
      }
    }

    // Compute target slots (Unified 1/2/3 equal zero-overlap wells)
    let targetSlots: [(entity: StageEntity, appKitRect: NSRect)]
    let showCliFallback: Bool

    let maxCols = max(1, min(3, store.ribbonMaxColumns))
    lastRibbonSlotRect = stageSlotRect
    let curCap = max(1, min(maxCols, store.ribbonEffectiveColumns))
    let anchorCandidate = store.ribbonAnchorEntityId ?? store.activeEntityId
    let fitted = store.ribbonFittedLayout(
      slot: stageSlotRect,
      offset: store.ribbonOffset,
      currentCap: curCap,
      anchorId: anchorCandidate
    )
    let vp = fitted.viewport
    if store.ribbonEffectiveColumns != vp.cap {
      store.ribbonEffectiveColumns = vp.cap
    }
    if store.ribbonOffset != vp.offset {
      store.ribbonOffset = vp.offset
    }
    if store.ribbonIds != vp.visibleIds {
      store.ribbonIds = vp.visibleIds
    }
    let byId = Dictionary(store.ribbonWindowedEntities().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let ribbonList = vp.visibleIds.compactMap { byId[$0] }
    let cols = fitted.rects
    let fitNote = fitted.isReduced ? "reduced-\(fitted.desiredCap)->\(vp.cap)-\(Int(stageSlotRect.width))" : ""
    if fitNote != lastRibbonFitNote {
      lastRibbonFitNote = fitNote
      if fitted.isReduced {
        let desiredCap = fitted.desiredCap
        let eqW = Int(floor((stageSlotRect.width - StageLayout.gap * CGFloat(desiredCap - 1)) / CGFloat(desiredCap)))
        let desiredIds = store.ribbonViewport().orderedIds
        let desiredProbe = RibbonStrip.viewport(allIds: desiredIds, pinnedIds: store.ribbonPinnedIds, cap: desiredCap, offset: store.ribbonOffset)
        let blocker = desiredProbe.visibleIds.compactMap { byId[$0] }.max { lhs, rhs in
          store.tilingEngine.knownMinWidth(for: lhs) < store.tilingEngine.knownMinWidth(for: rhs)
        }
        let blockerW = blocker.map { Int(ceil(store.tilingEngine.knownMinWidth(for: $0))) } ?? 0
        let maxColAllow = Int(floor(stageSlotRect.width / CGFloat(desiredCap)))
        if let blocker, blockerW > maxColAllow {
          let label = blocker.windowBadge ?? blocker.name
          store.showToast("「\(label)」最小宽 \(blockerW)pt > \(desiredCap) 栏等宽 \(eqW)pt，已自动降为 \(vp.cap) 栏等宽")
        } else {
          store.showToast("当前屏宽不足以 \(desiredCap) 栏等宽零重叠，已自动降为 \(vp.cap) 栏等宽")
        }
      }
    }
    let displayedIds = ribbonList.map(\.id)
    if store.ribbonDisplayedIds != displayedIds {
      store.ribbonDisplayedIds = displayedIds
    }
    if !displayedIds.isEmpty && !displayedIds.contains(store.activeEntityId) {
      store.activeEntityId = displayedIds[0]
    }
    if ribbonList.isEmpty {
      targetSlots = []
      showCliFallback = true
    } else {
      targetSlots = Array(zip(ribbonList, cols)).map { (entity: $0.0, appKitRect: $0.1) }
      showCliFallback = false
    }

    // 槽位底板：换算到背景窗内的 SwiftUI 坐标（以 bdFrame 顶边为基准）
    let wellSourceRects = targetSlots.isEmpty ? [stageSlotRect] : targetSlots.map(\.appKitRect)
    let swiftWells = StageLayout.backdropLocalRects(wellSourceRects, in: bdFrame)
    if swiftWells != activeWellRectsInBackdrop {
      activeWellRectsInBackdrop = swiftWells
    }
    let wellIds = targetSlots.map(\.entity.id)
    if wellIds != wellEntityIds {
      wellEntityIds = wellIds
    }

    if let centerCliPanel {
      if showCliFallback {
        backdropWindow?.orderFrontRegardless()
        centerCliPanel.setFrame(stageSlotRect, display: true)
        centerCliPanel.orderFrontRegardless()
      } else if centerCliPanel.isVisible {
        centerCliPanel.orderOut(nil)
      }
    }

    let sig = [
      store.viewMode.rawValue,
      store.activeEntityId,
      targetSlots.map { "\($0.entity.id):\(Int($0.appKitRect.minX)),\(Int($0.appKitRect.minY)),\(Int($0.appKitRect.width))x\(Int($0.appKitRect.height))" }.joined(separator: ";")
    ].joined(separator: "|")

    if forceRetile || sig != lastLayoutSignature {
      lastLayoutSignature = sig
      let incomingSet = Set(targetSlots.map(\.entity.id))
      let hasRetained = !lastTiledEntityIds.intersection(incomingSet).isEmpty
      let colCountChanged = (lastTiledColumnCount != store.ribbonEffectiveColumns)
      lastTiledColumnCount = store.ribbonEffectiveColumns
      let oldWidths = lastTiledColumnWidths
      let prevWellRects = lastTiledWellRects
      let prevEntityRectById = lastTiledEntityRectById
      let newWidths = targetSlots.map { $0.appKitRect.width }
      let oldMaxColW = oldWidths.max() ?? 0
      let newMaxColW = newWidths.max() ?? 0
      let slotWidthChanged = prevStageSlotRect.width > 0 && abs(prevStageSlotRect.width - stageSlotRect.width) > 40
      let needsMorphVeil = !entering && !targetSlots.isEmpty && (colCountChanged || slotWidthChanged) && oldMaxColW > 0
      let isWidening = newMaxColW > oldMaxColW + 60

      let allPrevRetained = !lastTiledEntityIds.isEmpty && lastTiledEntityIds.isSubset(of: incomingSet)
      let keepRetainedAboveBackdrop = !entering && (backdropWindow?.isVisible == true) && colCountChanged && allPrevRetained && store.ribbonEffectiveColumns > 1
      if !keepRetainedAboveBackdrop && (entering || !(backdropWindow?.isVisible ?? false) || !hasRetained || colCountChanged || store.ribbonEffectiveColumns == 1) {
        backdropWindow?.orderFrontRegardless()
      }
      if !targetSlots.isEmpty {
        tiledPids = Set(targetSlots.map { pid_t($0.entity.pid) })
        tiledOwnerNames = Set(targetSlots.map(\.entity.name))
        tiledAppPathPrefixes = targetSlots.compactMap { slot in
          guard let p = slot.entity.appPath, p.hasSuffix(".app") else { return nil }
          return p + "/"
        }
        let targetEntityIds = targetSlots.map(\.entity.id)
        let targetRects = targetSlots.map(\.appKitRect)
        // 若列数/槽宽突变（3↔2↔1 栏或中转篮开关）：开启前景 GPU 毛玻璃形变遮罩，掩盖 App 侧边栏异步弹回重排
        var activeVeilGen: Int? = nil
        if needsMorphVeil {
          let unionRect = (prevStageSlotRect.width > 0 ? prevStageSlotRect.union(stageSlotRect) : stageSlotRect)
          let clampedMinY = max(unionRect.minY, layout.ribbonScrollBar.maxY + StageLayout.ribbonScrollBarGap)
          let clampedMaxY = min(unionRect.maxY, layout.topBar.minY - StageLayout.gap)
          let veilFrame = NSRect(
            x: unionRect.minX,
            y: clampedMinY,
            width: max(StageLayout.minSlotWidth, unionRect.width),
            height: max(StageLayout.minSlotHeight, clampedMaxY - clampedMinY)
          )
          let fromRects: [NSRect] = targetSlots.enumerated().map { idx, slot in
            if let oldRect = prevEntityRectById[slot.entity.id] {
              return oldRect
            }
            if idx < prevWellRects.count {
              return prevWellRects[idx]
            }
            return prevWellRects.last ?? (prevStageSlotRect.width > 0 ? prevStageSlotRect : stageSlotRect)
          }
          activeVeilGen = beginMorphVeil(
            frame: veilFrame,
            fromRects: fromRects,
            toRects: targetRects,
            entityIds: targetEntityIds
          )
        }

        // 真窗口就位前槽位里显示占位：栏数/槽宽变动时覆盖全部目标槽，平时仅覆盖新上台槽位
        let incoming = needsMorphVeil
          ? incomingSet
          : incomingSet.subtracting(lastTiledEntityIds)
        lastTiledEntityIds = incomingSet
        lastTiledWellRects = targetRects
        lastTiledColumnWidths = newWidths
        lastTiledEntityRectById = Dictionary(
          targetSlots.map { ($0.entity.id, $0.appKitRect) },
          uniquingKeysWith: { a, _ in a }
        )
        pendingWellIds = incoming
        if !incoming.isEmpty {
          DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.lastLayoutSignature == sig else { return }
            self.pendingWellIds = []
          }
        }

        let primaryH = NSScreen.screens.first?.frame.height ?? 900
        let stageQuartzBounds = CGRect(
          x: screen.frame.minX,
          y: primaryH - screen.frame.maxY,
          width: screen.frame.width,
          height: screen.frame.height
        )

        let dispatchTile = { [weak self] in
          guard let self, self.isActive, self.lastLayoutSignature == sig else { return }
          self.store.tilingEngine.tileRealWindows(
            slots: targetSlots,
            activeEntityId: self.store.activeEntityId,
            activateTargetApp: !hasModal,
            backdropWindowNumber: self.backdropWindow?.windowNumber,
            stageQuartzBounds: stageQuartzBounds
          ) { [weak self] finalTiledIds, minWidthsChanged in
            guard let self else { return }
            self.pendingWellIds = []
            self.anchorBackdropBelowTiledWindows(finalTiledIds)
            if let veilGen = activeVeilGen {
              self.dismissMorphVeil(generation: veilGen, delay: isWidening ? 0.08 : 0.03)
            }
            // Electron 激活后会异步把自己的窗口重排到背景窗下方，完成时可能还没发生；再复查两次（不在下方则不动）
            for delay in [0.3, 0.8] {
              DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.lastLayoutSignature == sig else { return }
                self.anchorBackdropBelowTiledWindows(finalTiledIds.isEmpty ? self.store.tilingEngine.tiledWindowIds : finalTiledIds)
              }
            }
            // 发现新的最小宽度（窗口压到邻列）→ 按真实最小宽度重新分列一次
            if minWidthsChanged, self.store.viewMode == .stage {
              self.syncStageLayout(forceRetile: true)
            }
          }
        }

        if !needsMorphVeil, transitionVeilPanel?.isVisible == true {
          dismissMorphVeil(generation: veilGeneration, delay: 0)
        }
        dispatchTile()
      } else if showCliFallback {
        centerCliPanel?.orderFrontRegardless()
      }
    }
  }

  @MainActor
  private func anchorBackdropBelowTiledWindows(_ tiledIds: [Int]) {
    guard isActive, let backdrop = backdropWindow, !tiledIds.isEmpty else { return }
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
      return
    }
    let bdWid = backdrop.windowNumber
    let targetSet = Set(tiledIds)
    var seenBackdrop = false
    var lowestTargetWid: Int? = nil
    var anyTargetBelowBackdrop = false
    var foreignBelowLowestTarget = false
    for info in list {
      guard let wid = info[kCGWindowNumber as String] as? Int else { continue }
      if wid == bdWid {
        seenBackdrop = true
        continue
      }
      guard (info[kCGWindowLayer as String] as? Int) == 0 else { continue }
      if targetSet.contains(wid) {
        lowestTargetWid = wid
        foreignBelowLowestTarget = false
        if seenBackdrop {
          anyTargetBelowBackdrop = true
        }
      } else if lowestTargetWid != nil && !seenBackdrop {
        foreignBelowLowestTarget = true
      }
    }
    if (anyTargetBelowBackdrop || foreignBelowLowestTarget), let anchorWid = lowestTargetWid {
      backdrop.order(.below, relativeTo: anchorWid)
    }
  }

  /// 当前槽位区域（Quartz 坐标），供 DebugHarness / 几何回归测试比对
  var lastStageSlotQuartzRect: CGRect {
    guard lastStageSlotRect.width > 0, let primaryH = NSScreen.screens.first?.frame.height else { return .zero }
    return CGRect(
      x: lastStageSlotRect.minX,
      y: primaryH - lastStageSlotRect.maxY,
      width: lastStageSlotRect.width,
      height: lastStageSlotRect.height
    )
  }

  /// 舞台上的 App（含 WeChatAppEx / WeApp 等同包体子进程）新开的窗口（微信看图、文件框等）：
  /// 1) 保证背景窗始终压在这些窗口之下；
  /// 2) 若新弹出的非槽位窗口落在另一块屏幕、或顶边被顶栏 L3 面板遮住关闭按钮，自动移入当前舞台可见槽位并置顶。
  @MainActor
  func keepFrontTiledAppAboveBackdrop() {
    guard isActive, let backdrop = backdropWindow, backdrop.isVisible,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }

    let relatedPids = currentRelatedTiledPids()
    guard !relatedPids.isEmpty else { return }
    let ownPid = ProcessInfo.processInfo.processIdentifier
    let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let frontIsStageRelated = relatedPids.contains(frontPid)
    let primaryH = NSScreen.screens.first?.frame.height ?? 900
    let stageScreen = pinnedStageScreen ?? backdrop.screen
    let stageQuartz: CGRect? = stageScreen.map {
      CGRect(x: $0.frame.minX, y: primaryH - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
    }

    let bdWid = backdrop.windowNumber
    let mainTiledSet = Set(store.tilingEngine.tiledWindowIds)
    let frontBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    let safePopupQuartz = stageQuartz.map { popupSafeQuartzRect(stageQuartz: $0, primaryH: primaryH) }
    let nowPopup = CFAbsoluteTimeGetCurrent()
    var seenBackdrop = false
    var lowestMainWid: Int? = nil
    var frontPopupAnchorWid: Int? = nil
    var anyMainBelowBackdrop = false
    var foreignBelowLowestMain = false
    var foreignBetweenMainTargets = false
    var sandwichedPids: [pid_t] = []
    var activePopupIds = Set<Int>()
    var newPopups: [(wid: Int, pid: pid_t, qRect: CGRect, shouldRaise: Bool)] = []
    var yieldTop = false
    var yieldBottom = false
    var yieldWid: Int? = nil

    for info in list {
      guard let wid = info[kCGWindowNumber as String] as? Int else { continue }
      if wid == bdWid { seenBackdrop = true; continue }
      guard (info[kCGWindowLayer as String] as? Int) == 0 else { continue }
      let ownerPid = pid_t((info[kCGWindowOwnerPID as String] as? Int32) ?? 0)
      let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
      let belongs = relatedPids.contains(ownerPid) || (!ownerName.isEmpty && tiledOwnerNames.contains(ownerName))
      let isQuickLookHelper = ownerName.localizedCaseInsensitiveContains("QuickLook")
      let isStandaloneViewer = (ownerPid == frontPid) && (isQuickLookHelper || frontBundleId == "com.apple.Preview")
      let b = info[kCGWindowBounds as String] as? [String: Double]
      let qRect: CGRect? = b.flatMap { dict in
        guard let x = dict["X"], let y = dict["Y"], let w = dict["Width"], let h = dict["Height"] else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
      }
      let isVisibleSize = (qRect?.width ?? 0) >= 60 && (qRect?.height ?? 0) >= 20
      let isPopupSize = (qRect?.width ?? 0) >= 220 && (qRect?.height ?? 0) >= 160

      if mainTiledSet.contains(wid) {
        if foreignBelowLowestMain {
          foreignBetweenMainTargets = true
          if ownerPid > 0 && ownerPid != frontPid && !sandwichedPids.contains(ownerPid) {
            sandwichedPids.append(ownerPid)
          }
        }
        lowestMainWid = wid
        foreignBelowLowestMain = false
        if seenBackdrop { anyMainBelowBackdrop = true }
        continue
      }

      if (belongs || isStandaloneViewer) && isPopupSize, let r = qRect {
        activePopupIds.insert(wid)
        let outOfBounds: Bool = {
          guard let sq = stageQuartz, let safe = safePopupQuartz else { return false }
          let centerInStage = sq.contains(CGPoint(x: r.midX, y: r.midY))
          return !centerInStage || r.minY < safe.minY - 3 || r.maxY > safe.maxY + 3
        }()

        if isQuickLookHelper {
          if outOfBounds, let safe = safePopupQuartz {
            if r.minY < safe.minY - 3 { yieldTop = true }
            if r.maxY > safe.maxY + 3 { yieldBottom = true }
            if yieldWid == nil { yieldWid = wid }
          }
        } else if let existing = popupClampRecords[wid] {
          if outOfBounds {
            let sizeChanged = abs(r.width - existing.lastSize.width) > 8 || abs(r.height - existing.lastSize.height) > 8
            if sizeChanged {
              popupClampRecords[wid] = PopupClampRecord(
                firstSeenAt: nowPopup,
                lastSize: r.size,
                attempts: 1,
                lastAttemptAt: nowPopup
              )
              newPopups.append((wid, ownerPid, r, false))
            } else if nowPopup - existing.firstSeenAt <= 3.5 && existing.attempts < 3 && nowPopup - existing.lastAttemptAt >= 0.45 {
              popupClampRecords[wid]?.attempts += 1
              popupClampRecords[wid]?.lastAttemptAt = nowPopup
              popupClampRecords[wid]?.lastSize = r.size
              newPopups.append((wid, ownerPid, r, false))
            } else if existing.attempts >= 2 && ownerPid == frontPid, let safe = safePopupQuartz {
              if r.minY < safe.minY - 3 { yieldTop = true }
              if r.maxY > safe.maxY + 3 { yieldBottom = true }
              if yieldWid == nil { yieldWid = wid }
            }
          } else {
            popupClampRecords[wid]?.lastSize = r.size
          }
        } else {
          popupClampRecords[wid] = PopupClampRecord(
            firstSeenAt: nowPopup,
            lastSize: r.size,
            attempts: 1,
            lastAttemptAt: nowPopup
          )
          newPopups.append((wid, ownerPid, r, !handledPopupWindowIds.contains(wid)))
        }

        if frontIsStageRelated && ownerPid == frontPid && !seenBackdrop && !foreignBelowLowestMain {
          frontPopupAnchorWid = wid
        }
        continue
      }

      if belongs && !isPopupSize {
        // 舞台 App 的瞬态气泡小窗（如翻译提示）不参与拖拽背景窗，也不视为遮挡
        continue
      }

      if !isQuickLookHelper && isVisibleSize && lowestMainWid != nil && !seenBackdrop {
        foreignBelowLowestMain = true
      }
    }

    handledPopupWindowIds.formIntersection(activePopupIds)
    popupClampRecords = popupClampRecords.filter { activePopupIds.contains($0.key) }
    updateBarLevelsForUnresizablePopup(yieldTop: yieldTop, yieldBottom: yieldBottom, belowWid: yieldWid)

    // 仅在舞台或本应用自身处于前台时把背景窗锚定回舞台窗正下方，密封任何夹在中间的后台窗口；
    // 绝不再把背景窗向下拽到未上台的后台窗口之后。
    if (frontIsStageRelated || frontPid == ownPid),
       (anyMainBelowBackdrop || foreignBelowLowestMain),
       let anchorWid = frontPopupAnchorWid ?? lowestMainWid {
      backdrop.order(.below, relativeTo: anchorWid)
    }

    // 若多栏中某个上台副窗落到未上台外部窗之后（夹心层），静默将其 AXRaise 抬回外部窗之上，再重锚背景窗
    let nowHeal = CFAbsoluteTimeGetCurrent()
    if foreignBetweenMainTargets,
       frontIsStageRelated,
       !sandwichedPids.isEmpty,
       transitionVeilPanel?.isVisible != true,
       AXIsProcessTrusted(),
       nowHeal - lastSandwichedHealAt >= 1.2 {
      lastSandwichedHealAt = nowHeal
      let pidsToHeal = sandwichedPids
      let frontToKeepTop = frontPid
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        for pid in pidsToHeal.reversed() {
          Self.raisePrimaryWindowsSync(pid: pid)
        }
        if frontToKeepTop > 0 {
          Self.raisePrimaryWindowsSync(pid: frontToKeepTop)
        }
        DispatchQueue.main.async {
          guard let self, self.isActive else { return }
          self.anchorBackdropBelowTiledWindows(self.store.tilingEngine.tiledWindowIds)
        }
      }
    }

    for pop in newPopups {
      handledPopupWindowIds.insert(pop.wid)
      relocateStagePopupIfObscuredOrOffScreen(
        wid: pop.wid,
        pid: pop.pid,
        quartzRect: pop.qRect,
        shouldRaise: pop.shouldRaise
      )
    }

    // 补充救援「完全落在离屏坐标」的子弹窗（例如外接屏断开后微信 4.2.0 池化看图窗 wid=32554 留在旧屏坐标，
    // CGWindowList .optionOnScreenOnly 会漏掉它，但前台进程的 kAXWindowsAttribute 会暴露该窗口）
    let nowT = CFAbsoluteTimeGetCurrent()
    if frontIsStageRelated, let sq = stageQuartz, nowT - lastAXPopupScanAt >= 0.7 {
      lastAXPopupScanAt = nowT
      rescueOffScreenAXPopupsIfNeeded(pid: frontPid, stageQuartz: sq, primaryH: primaryH)
    }
  }

  private nonisolated static func raisePrimaryWindowsSync(pid: pid_t) {
    let appEl = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(appEl, seconds: 0.3)
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let wins = winsRef as? [AXUIElement] else {
      return
    }
    for w in wins.prefix(3) {
      AXWindowGateway.applyTimeout(w, seconds: 0.3)
      if AXWindowGateway.bool(of: w, attribute: kAXMinimizedAttribute as CFString) == true { continue }
      guard let sz = AXWindowGateway.size(of: w), sz.width >= 200, sz.height >= 140 else { continue }
      _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
      break
    }
  }

  private func popupSafeQuartzRect(stageQuartz: CGRect, primaryH: CGFloat) -> CGRect {
    let slotTopY = primaryH - lastStageSlotRect.maxY
    let slotBottomY = primaryH - lastStageSlotRect.minY
    // 纵向严格卡在顶栏下沿与底栏上沿之间（各留 2pt 呼吸边距），横向使用整屏舞台宽减左右 12pt 边距
    let topY = slotTopY + 2
    let bottomY = max(topY + 200, slotBottomY - 2)
    return CGRect(
      x: stageQuartz.minX + 12,
      y: topY,
      width: max(240, stageQuartz.width - 24),
      height: bottomY - topY
    )
  }

  private func updateBarLevelsForUnresizablePopup(yieldTop: Bool, yieldBottom: Bool, belowWid: Int?) {
    if let top = topPanel {
      if yieldTop, let wid = belowWid {
        if !topBarYieldedForPopup {
          top.level = .normal
          topBarYieldedForPopup = true
        }
        top.order(.below, relativeTo: wid)
      } else if topBarYieldedForPopup {
        top.level = .floating
        top.orderFrontRegardless()
        topBarYieldedForPopup = false
      }
    }
    if let bot = ribbonScrollPanel {
      if yieldBottom, let wid = belowWid {
        if !bottomBarYieldedForPopup {
          bot.level = .normal
          bottomBarYieldedForPopup = true
        }
        bot.order(.below, relativeTo: wid)
      } else if bottomBarYieldedForPopup {
        bot.level = .floating
        bot.orderFrontRegardless()
        bottomBarYieldedForPopup = false
      }
    }
  }

  private func rescueOffScreenAXPopupsIfNeeded(pid: pid_t, stageQuartz: CGRect, primaryH: CGFloat) {
    guard AXIsProcessTrusted(), lastStageSlotRect.width > 300, !isRescuingAXPopups else { return }
    isRescuingAXPopups = true
    let safeRect = popupSafeQuartzRect(stageQuartz: stageQuartz, primaryH: primaryH)
    let mainQuartzRects: [CGRect] = store.tilingEngine.parkedWindowScreenRects.values.map { r in
      CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
    }
    let knownHandled = handledOffScreenAXPopupKeys

    Task { @MainActor [weak self] in
      let seenKeys = await Task.detached(priority: .utility) {
        Self.scanAndRescueOffScreenAXPopupsSync(
          pid: pid,
          stageQuartz: stageQuartz,
          safeRect: safeRect,
          mainQuartzRects: mainQuartzRects,
          alreadyHandled: knownHandled
        )
      }.value
      guard let self else { return }
      self.isRescuingAXPopups = false
      if let seenKeys {
        self.handledOffScreenAXPopupKeys.formUnion(seenKeys)
        self.handledOffScreenAXPopupKeys.formIntersection(seenKeys)
      } else {
        self.handledOffScreenAXPopupKeys.removeAll()
      }
    }
  }

  private nonisolated static func scanAndRescueOffScreenAXPopupsSync(
    pid: pid_t,
    stageQuartz: CGRect,
    safeRect: CGRect,
    mainQuartzRects: [CGRect],
    alreadyHandled: Set<String>
  ) -> Set<String>? {
    let appEl = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(appEl, seconds: 0.4)
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let wins = winsRef as? [AXUIElement], wins.count >= 2 else {
      return nil
    }
    var seenKeys = Set<String>()
    for w in wins {
      AXWindowGateway.applyTimeout(w, seconds: 0.4)
      if AXWindowGateway.bool(of: w, attribute: kAXMinimizedAttribute as CFString) == true { continue }
      guard let pos = AXWindowGateway.position(of: w), let sz = AXWindowGateway.size(of: w),
            sz.width >= 180, sz.height >= 140 else { continue }
      let isMain = mainQuartzRects.contains { mr in
        abs(pos.x - mr.minX) < 18 && abs(pos.y - mr.minY) < 18
          && abs(sz.width - mr.width) < 18 && abs(sz.height - mr.height) < 18
      }
      if isMain { continue }
      let rect = CGRect(origin: pos, size: sz)
      let key = "\(pid):\(Int(sz.width))x\(Int(sz.height))"
      seenKeys.insert(key)
      let centerInStage = stageQuartz.contains(CGPoint(x: rect.midX, y: rect.midY))
      let topCovered = centerInStage && rect.minY < safeRect.minY - 3
      let bottomCovered = centerInStage && rect.maxY > safeRect.maxY + 3
      if (!centerInStage || topCovered || bottomCovered) && !alreadyHandled.contains(key) {
        let target = StageLayout.clampPopupRect(rect, into: safeRect, stageBounds: stageQuartz)
        if rect.height > target.height + 2 || rect.width > target.width + 2 {
          _ = AXWindowGateway.setSize(of: w, to: target.size)
        }
        _ = AXWindowGateway.applyFrame(
          of: w,
          pid: pid,
          position: target.origin,
          size: target.size,
          retryDelayMicros: 25_000,
          timeoutSeconds: 0.6
        )
        AXWindowGateway.setBool(w, attribute: kAXMainAttribute as CFString, value: true)
        _ = AXUIElementPerformAction(w, kAXRaiseAction as CFString)
      }
    }
    return seenKeys
  }

  private func currentRelatedTiledPids() -> Set<pid_t> {
    var pids = tiledPids
    guard !tiledAppPathPrefixes.isEmpty else { return pids }
    for app in NSWorkspace.shared.runningApplications {
      let path = app.bundleURL?.path ?? app.executableURL?.path ?? ""
      if tiledAppPathPrefixes.contains(where: { path.hasPrefix($0) }) {
        pids.insert(app.processIdentifier)
      }
    }
    return pids
  }

  /// 新弹出的看图窗/子窗口如果落在另一块屏幕，或顶部/底部被上下两栏（L3）盖住，异步先缩尺寸再移入安全区
  private func relocateStagePopupIfObscuredOrOffScreen(
    wid: Int,
    pid: pid_t,
    quartzRect: CGRect,
    shouldRaise: Bool
  ) {
    guard AXIsProcessTrusted(), lastStageSlotRect.width > 300,
          !inFlightPopupWids.contains(wid),
          let primaryH = NSScreen.screens.first?.frame.height else { return }
    let slotQuartz = CGRect(
      x: lastStageSlotRect.minX,
      y: primaryH - lastStageSlotRect.maxY,
      width: lastStageSlotRect.width,
      height: lastStageSlotRect.height
    )
    let stageScreen = pinnedStageScreen ?? backdropWindow?.screen
    let stageQuartz: CGRect = stageScreen.map {
      CGRect(x: $0.frame.minX, y: primaryH - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
    } ?? slotQuartz

    let safeRect = popupSafeQuartzRect(stageQuartz: stageQuartz, primaryH: primaryH)
    let centerInStage = stageQuartz.contains(CGPoint(x: quartzRect.midX, y: quartzRect.midY))
    let topCovered = centerInStage && quartzRect.minY < safeRect.minY - 3
    let bottomCovered = centerInStage && quartzRect.maxY > safeRect.maxY + 3
    let needsClamp = !centerInStage || topCovered || bottomCovered
    guard needsClamp || shouldRaise else { return }

    let mainQuartzRects: [CGRect] = store.tilingEngine.parkedWindowScreenRects.values.map { r in
      CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
    }
    inFlightPopupWids.insert(wid)

    Task.detached(priority: .userInitiated) { [weak self] in
      defer {
        Task { @MainActor [weak self] in
          self?.inFlightPopupWids.remove(wid)
        }
      }
      Self.relocateStagePopupSync(
        pid: pid,
        quartzRect: quartzRect,
        safeRect: safeRect,
        stageQuartz: stageQuartz,
        mainQuartzRects: mainQuartzRects,
        needsClamp: needsClamp,
        shouldRaise: shouldRaise
      )
    }
  }

  private nonisolated static func relocateStagePopupSync(
    pid: pid_t,
    quartzRect: CGRect,
    safeRect: CGRect,
    stageQuartz: CGRect,
    mainQuartzRects: [CGRect],
    needsClamp: Bool,
    shouldRaise: Bool
  ) {
    let appEl = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(appEl, seconds: 0.4)
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let wins = winsRef as? [AXUIElement] else { return }

    // 排除主槽位窗口，绝不在弹窗刚打开时误把主聊天窗 AXRaise 盖住弹窗
    let isMainSlotWindow: (AXUIElement) -> Bool = { w in
      guard let pos = AXWindowGateway.position(of: w), let sz = AXWindowGateway.size(of: w) else { return false }
      return mainQuartzRects.contains { mr in
        abs(pos.x - mr.minX) < 18 && abs(pos.y - mr.minY) < 18
          && abs(sz.width - mr.width) < 18 && abs(sz.height - mr.height) < 18
      }
    }
    let popupCandidates = wins.filter { !isMainSlotWindow($0) }
    let matchedWin = popupCandidates.first(where: { w in
      AXWindowGateway.applyTimeout(w, seconds: 0.4)
      guard let pos = AXWindowGateway.position(of: w), let sz = AXWindowGateway.size(of: w) else { return false }
      return abs(pos.x - quartzRect.minX) < 28 && abs(pos.y - quartzRect.minY) < 28 && abs(sz.width - quartzRect.width) < 28
    }) ?? popupCandidates.first(where: { w in
      guard let sz = AXWindowGateway.size(of: w), sz.width >= 200, sz.height >= 140 else { return false }
      return abs(sz.width - quartzRect.width) < 40 && abs(sz.height - quartzRect.height) < 40
    })
    guard let axWin = matchedWin else { return }

    if needsClamp {
      let target = StageLayout.clampPopupRect(quartzRect, into: safeRect, stageBounds: stageQuartz)
      // 先缩尺寸再移位，防止窗口过高被 WindowServer 顶回菜单栏/顶栏之下
      if quartzRect.height > target.height + 2 || quartzRect.width > target.width + 2 {
        _ = AXWindowGateway.setSize(of: axWin, to: target.size)
      }
      _ = AXWindowGateway.applyFrame(
        of: axWin,
        pid: pid,
        position: target.origin,
        size: target.size,
        retryDelayMicros: 25_000,
        timeoutSeconds: 0.6
      )
    }
    if shouldRaise {
      AXWindowGateway.setBool(axWin, attribute: kAXMainAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
    }
  }

  private func startChildWindowWatcherIfNeeded() {
    guard childWindowWatchTask == nil else { return }
    childWindowWatchTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard let self, self.isActive else { break }
        self.keepFrontTiledAppAboveBackdrop()
      }
    }
  }

  func snapshotPerimeterStageComposite(tiledWindowIds: [Int]) -> NSImage? {
    guard let screen = backdropWindow?.screen ?? topPanel?.screen ?? NSScreen.main ?? NSScreen.screens.first else {
      return nil
    }
    let vis = screen.visibleFrame
    guard vis.width > 100, vis.height > 100 else { return nil }
    let img = NSImage(size: vis.size)
    img.lockFocus()

    let panels: [NSWindow?] = [backdropWindow, centerCliPanel, rightDrawerPanel, ribbonScrollPanel, topPanel, toastPanel]
    for case let win? in panels where win.isVisible {
      guard let cv = win.contentView else { continue }
      let bounds = cv.bounds
      if let rep = cv.bitmapImageRepForCachingDisplay(in: bounds) {
        cv.cacheDisplay(in: bounds, to: rep)
        let dest = NSRect(
          x: win.frame.minX - vis.minX,
          y: win.frame.minY - vis.minY,
          width: win.frame.width,
          height: win.frame.height
        )
        rep.draw(in: dest)
      }
    }

    // Draw labeled slot outlines where live OS windows are hosted above the backdrop
    let tiledSet = Set(tiledWindowIds)
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
       let primaryH = NSScreen.screens.first?.frame.height {
      for info in list {
        guard let wid = info[kCGWindowNumber as String] as? Int, tiledSet.contains(wid),
              let b = info[kCGWindowBounds as String] as? [String: Any],
              let qx = b["X"] as? Double, let qy = b["Y"] as? Double,
              let qw = b["Width"] as? Double, let qh = b["Height"] as? Double else { continue }
        let owner = (info[kCGWindowOwnerName as String] as? String) ?? "App"
        let appKitY = Double(primaryH) - qy - qh
        let rect = NSRect(x: qx - Double(vis.minX), y: appKitY - Double(vis.minY), width: qw, height: qh)
        NSColor.systemOrange.withAlphaComponent(0.10).setFill()
        let path = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        path.fill()
        NSColor.systemOrange.withAlphaComponent(0.75).setStroke()
        path.lineWidth = 2.0
        path.stroke()
        let label = " 真窗已在位: \(owner) (wid=\(wid) \(Int(qw))x\(Int(qh))) " as NSString
        label.draw(at: NSPoint(x: rect.minX + 14, y: rect.maxY - 28), withAttributes: [
          .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
          .foregroundColor: NSColor.white,
          .backgroundColor: NSColor.black.withAlphaComponent(0.65),
        ])
      }
    }

    img.unlockFocus()
    return img
  }

  func deactivateIfNeeded(reactivateMainWindow: Bool, restoreWindows: Bool = false, waitTimeoutSeconds: Double = 0) {
    guard isActive || backdropWindow?.isVisible == true || topPanel?.isVisible == true else {
      if restoreWindows {
        store.tilingEngine.undockAndRestore(reactivateMacStage: reactivateMainWindow, restoreWindows: true)
      }
      return
    }

    isActive = false
    lastLayoutSignature = ""
    lastTiledColumnCount = nil
    lastRibbonFitNote = ""
    pinnedStageScreen = nil
    activeWellRectsInBackdrop = []
    wellEntityIds = []
    pendingWellIds = []
    veilGeneration &+= 1
    veilDismissStartedGen = veilGeneration
    veilWellRects = []
    veilWellEntityIds = []
    lastStageSlotRect = .zero
    lastTiledWellRects = []
    lastTiledEntityRectById = [:]
    lastTiledColumnWidths = []
    transitionVeilPanel?.orderOut(nil)
    transitionVeilPanel?.alphaValue = 1
    tiledPids = []
    tiledAppPathPrefixes = []
    tiledOwnerNames = []
    handledPopupWindowIds = []
    popupClampRecords.removeAll()
    inFlightPopupWids.removeAll()
    updateBarLevelsForUnresizablePopup(yieldTop: false, yieldBottom: false, belowWid: nil)
    handledOffScreenAXPopupKeys = []
    childWindowWatchTask?.cancel()
    childWindowWatchTask = nil
    lastTiledEntityIds = []
    if !store.ribbonDisplayedIds.isEmpty {
      store.ribbonDisplayedIds = []
    }
    store.ribbonEffectiveColumns = store.ribbonMaxColumns
    store.ribbonAnchorEntityId = nil
    store.tilingEngine.isPerimeterModeActive = false

    let reactivateMainWin = reactivateMainWindow ? store.tilingEngine.mainMacStageWindow() : nil
    if let mainWin = reactivateMainWin {
      mainWin.ignoresMouseEvents = false
      mainWin.level = .normal
      mainWin.alphaValue = 1
      if let bd = backdropWindow, bd.isVisible {
        // 先把 100% 不透明的主窗口放到背景窗正下方，再淡出背景窗，全程无底层桌面或外部 App 透出
        mainWin.order(.below, relativeTo: bd.windowNumber)
      } else {
        mainWin.makeKeyAndOrderFront(nil)
      }
    }

    topPanel.map(animateOut)
    toastPanel?.orderOut(nil)
    rightDrawerPanel.map(animateOut)
    ribbonScrollPanel.map(animateOut)
    removeRibbonWheelMonitor()
    centerCliPanel?.orderOut(nil)
    modalOverlayPanel?.orderOut(nil)
    backdropWindow.map(animateOut)

    store.tilingEngine.undockAndRestore(
      reactivateMacStage: reactivateMainWindow,
      restoreWindows: restoreWindows,
      waitTimeoutSeconds: waitTimeoutSeconds
    )

    if let mainWin = reactivateMainWin {
      NSApp.activate(ignoringOtherApps: true)
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.transitionOut + 0.02) { [weak self, weak mainWin] in
        MainActor.assumeIsolated {
          guard self?.isActive != true else { return }
          mainWin?.makeKeyAndOrderFront(nil)
        }
      }
    }
  }

  // MARK: - 切换动效

  private static let transitionIn: TimeInterval = 0.28
  private static let transitionOut: TimeInterval = 0.18

  /// 淡入并从 offset 处滑到目标位置。同一轮 runloop 内设 alpha=0 再动画，不会闪一帧。
  private func animateIn(_ window: NSWindow?, offset: CGSize) {
    guard let window, window.isVisible else { return }
    let target = window.frame
    window.alphaValue = 0
    if offset != .zero {
      window.setFrame(target.offsetBy(dx: offset.width, dy: offset.height), display: false)
    }
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = Self.transitionIn
      ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.0)
      window.animator().alphaValue = 1
      if offset != .zero { window.animator().setFrame(target, display: true) }
    }
  }

  /// 淡出后隐藏；若淡出期间又重新进入舞台则不隐藏。
  private func animateOut(_ window: NSWindow) {
    guard window.isVisible else { return }
    window.ignoresMouseEvents = true
    let finish: () -> Void = { [weak self, weak window] in
      guard let window, window.isVisible, self?.isActive != true else { return }
      window.orderOut(nil)
      window.alphaValue = 1
      window.ignoresMouseEvents = false
    }
    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = Self.transitionOut
      window.animator().alphaValue = 0
    }, completionHandler: {
      MainActor.assumeIsolated { finish() }
    })
    // 保底：主线程忙（首次渲染空间视图）时动画回调可能迟到，到点直接隐藏
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.transitionOut + 0.17) { finish() }
  }

  private func shouldShowRightDrawerNow() -> Bool {
    store.todosOpen
      || store.activeWorkbenchId != nil
      || (store.ribbonMaxColumns == 1 && store.focusRightShelfOpen)
  }

  private func animateRightDrawerOut(_ window: NSWindow) {
    guard window.isVisible else { return }
    window.ignoresMouseEvents = true
    let startFrame = window.frame
    let finish: () -> Void = { [weak self, weak window] in
      guard let self, let window, window.isVisible,
            !self.shouldShowRightDrawerNow() else {
        window?.alphaValue = 1
        window?.ignoresMouseEvents = false
        return
      }
      window.orderOut(nil)
      window.alphaValue = 1
      window.ignoresMouseEvents = false
    }
    NSAnimationContext.runAnimationGroup({ ctx in
      ctx.duration = Self.transitionOut
      ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
      window.animator().alphaValue = 0
      window.animator().setFrame(startFrame.offsetBy(dx: 14, dy: 0), display: true)
    }, completionHandler: {
      MainActor.assumeIsolated { finish() }
    })
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.transitionOut + 0.17) { finish() }
  }

  @discardableResult
  private func beginMorphVeil(
    frame veilFrame: NSRect,
    fromRects: [NSRect],
    toRects: [NSRect],
    entityIds: [String]
  ) -> Int {
    veilGeneration &+= 1
    let gen = veilGeneration
    guard let panel = transitionVeilPanel else { return gen }

    let fromLocal = StageLayout.backdropLocalRects(fromRects, in: veilFrame)
    let toLocal = StageLayout.backdropLocalRects(toRects, in: veilFrame)

    panel.setFrame(veilFrame, display: false)
    var noAnim = Transaction()
    noAnim.disablesAnimations = true
    withTransaction(noAnim) {
      veilWellEntityIds = entityIds
      veilWellRects = fromLocal
    }

    let wasVisible = panel.isVisible
    if !wasVisible {
      panel.alphaValue = 0
    }
    if let topPanel, topPanel.isVisible {
      panel.order(.below, relativeTo: topPanel.windowNumber)
    } else {
      panel.orderFrontRegardless()
    }
    if let rightDrawerPanel, rightDrawerPanel.isVisible {
      panel.order(.below, relativeTo: rightDrawerPanel.windowNumber)
    }

    if !wasVisible {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.08
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        panel.animator().alphaValue = 1
      }
    } else {
      panel.alphaValue = 1
    }

    DispatchQueue.main.async { [weak self] in
      guard let self, self.isActive, self.veilGeneration == gen else { return }
      self.veilWellRects = toLocal
    }

    // 1.8s 硬兜底，防止异常情况下过渡遮罩滞留
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
      guard let self, self.veilGeneration == gen, self.veilDismissStartedGen != gen else { return }
      self.dismissMorphVeil(generation: gen, delay: 0)
    }
    return gen
  }

  private func dismissMorphVeil(generation gen: Int, delay: TimeInterval) {
    let startFade: () -> Void = { [weak self] in
      guard let self, self.veilGeneration == gen, self.veilDismissStartedGen != gen else { return }
      self.veilDismissStartedGen = gen
      guard let panel = self.transitionVeilPanel, panel.isVisible else {
        self.veilWellRects = []
        self.veilWellEntityIds = []
        return
      }
      let finishFade: () -> Void = { [weak self, weak panel] in
        guard let self, let panel, self.veilGeneration == gen else { return }
        panel.orderOut(nil)
        panel.alphaValue = 1
        self.veilWellRects = []
        self.veilWellEntityIds = []
      }
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = 0.15
        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        panel.animator().alphaValue = 0
      }, completionHandler: {
        MainActor.assumeIsolated { finishFade() }
      })
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { finishFade() }
    }

    if delay > 0.005 {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { startFade() }
    } else {
      startFade()
    }
  }

  func shutdown(waitTimeoutSeconds: Double = 0) {
    deactivateIfNeeded(reactivateMainWindow: false, restoreWindows: true, waitTimeoutSeconds: waitTimeoutSeconds)
    if let obs = screenParamsObserver {
      NotificationCenter.default.removeObserver(obs)
      screenParamsObserver = nil
    }
    topPanel?.close()
    toastPanel?.close()
    rightDrawerPanel?.close()
    ribbonScrollPanel?.close()
    transitionVeilPanel?.close()
    removeRibbonWheelMonitor()
    centerCliPanel?.close()
    modalOverlayPanel?.close()
    backdropWindow?.close()
    topPanel = nil
    toastPanel = nil
    rightDrawerPanel = nil
    ribbonScrollPanel = nil
    transitionVeilPanel = nil
    centerCliPanel = nil
    modalOverlayPanel = nil
    backdropWindow = nil
  }

  private func makeHostView<V: View>(_ rootView: V, allowsKey: Bool = false) -> NSView {
    let hv = FirstMouseHostingView(rootView: rootView, allowsKey: allowsKey)
    hv.sizingOptions = []
    return hv
  }

  private func ensureWindowsCreated(visible: NSRect) {
    if backdropWindow == nil {
      let bd = StageBackdropWindow(contentRect: visible)
      bd.contentView = makeHostView(PerimeterBackdropHostView(controller: self).environmentObject(store))
      backdropWindow = bd
    }
    if topPanel == nil {
      let topH = StageLayout.topBarHeight
      let p = StageFloatingPanel(
        contentRect: NSRect(
          x: visible.minX + StageLayout.margin,
          y: visible.maxY - StageLayout.margin - topH,
          width: visible.width - StageLayout.margin * 2,
          height: topH
        ),
        allowImmediateKey: true
      )
      p.contentView = makeHostView(PerimeterTopBarHostView().environmentObject(store), allowsKey: true)
      topPanel = p
    }
    if toastPanel == nil {
      let p = StageFloatingPanel(contentRect: NSRect(x: visible.midX - 240, y: visible.minY + 18, width: 480, height: 36))
      p.ignoresMouseEvents = true
      p.hasShadow = false
      p.contentView = makeHostView(PerimeterToastHostView().environmentObject(store))
      toastPanel = p
    }
    if rightDrawerPanel == nil {
      let p = StageFloatingPanel(
        contentRect: NSRect(x: visible.maxX - 278, y: visible.minY + 12, width: 266, height: 500),
        allowImmediateKey: true
      )
      p.contentView = makeHostView(PerimeterRightDrawerHostView().environmentObject(store), allowsKey: true)
      rightDrawerPanel = p
    }
    if ribbonScrollPanel == nil {
      // 非获焦浮动底条（遵循 ADR-0004）：首击/拖动直接响应，不抢外部 App 焦点；显式锁定 minSize 支持 18pt 高度
      let p = StageFloatingPanel(
        contentRect: NSRect(
          x: visible.minX + StageLayout.margin,
          y: visible.minY + StageLayout.margin,
          width: visible.width - StageLayout.margin * 2,
          height: StageLayout.ribbonScrollBarHeight
        ),
        allowImmediateKey: false
      )
      p.minSize = NSSize(width: 200, height: StageLayout.ribbonScrollBarHeight)
      p.hasShadow = false
      p.contentView = makeHostView(PerimeterRibbonScrollBarHostView().environmentObject(store), allowsKey: false)
      ribbonScrollPanel = p
    }
    if transitionVeilPanel == nil {
      let p = StageFloatingPanel(contentRect: visible, allowImmediateKey: false)
      p.level = .floating
      p.ignoresMouseEvents = true
      p.isOpaque = false
      p.backgroundColor = .clear
      p.hasShadow = false
      p.contentView = makeHostView(StageTransitionVeilHostView(controller: self).environmentObject(store), allowsKey: false)
      transitionVeilPanel = p
    }
    if centerCliPanel == nil {
      let p = StageFloatingPanel(contentRect: NSRect(x: visible.minX + 96, y: visible.minY + 12, width: 700, height: 500))
      p.level = .normal
      p.isFloatingPanel = false
      p.contentView = makeHostView(PerimeterCenterFallbackHostView().environmentObject(store))
      centerCliPanel = p
    }
    if modalOverlayPanel == nil {
      let p = StageFloatingPanel(
        contentRect: NSRect(x: visible.midX - 300, y: visible.midY - 220, width: 600, height: 440),
        allowImmediateKey: true
      )
      p.level = .modalPanel
      p.contentView = makeHostView(PerimeterModalOverlayHostView().environmentObject(store), allowsKey: true)
      modalOverlayPanel = p
    }
  }
  private func installRibbonWheelMonitorIfNeeded() {
    guard ribbonWheelMonitor == nil else { return }
    ribbonWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
      guard let self, self.isActive, self.store.viewMode == .stage,
            let bar = self.ribbonScrollPanel, bar.isVisible, event.window === bar else {
        return event
      }
      // 优先响应横向双指滑动；普通鼠标无横向滚轮时回退用纵向滚轮
      let rawDelta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        ? -event.scrollingDeltaX
        : -event.scrollingDeltaY
      guard abs(rawDelta) > 0.5 else { return nil }
      self.wheelAccumDelta += rawDelta
      let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 28 : 1.5
      let now = CFAbsoluteTimeGetCurrent()
      if abs(self.wheelAccumDelta) >= threshold && now - self.lastWheelStepAt >= 0.22 {
        let dir = self.wheelAccumDelta > 0 ? 1 : -1
        self.wheelAccumDelta = 0
        self.lastWheelStepAt = now
        self.store.scrollRibbon(delta: dir, silentAtEdge: true)
      }
      if event.phase == .ended || event.phase == .cancelled {
        self.wheelAccumDelta = 0
      }
      return nil
    }
  }

  private func removeRibbonWheelMonitor() {
    if let m = ribbonWheelMonitor {
      NSEvent.removeMonitor(m)
      ribbonWheelMonitor = nil
    }
    wheelAccumDelta = 0
  }
}

private struct PerimeterRibbonScrollBarHostView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View {
    if store.viewMode != .stage {
      Color.clear
    } else {
      RibbonBottomScrollBarView()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(store.theme == .dusk ? .dark : .light)
    }
  }
}

// MARK: - SwiftUI Host Views Mounted in Perimeter Panels

private struct PerimeterBackdropHostView: View {
  @EnvironmentObject var store: MissionStore
  @ObservedObject var controller: PerimeterStageController

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    ZStack(alignment: .topLeading) {
      // 背景窗基本被真窗口盖住，不播放动画：全屏 Canvas 30fps 重绘曾吃掉主线程约三分之二时间
      AmbientNatureBackgroundView(theme: store.theme, animated: false)

      ForEach(Array(controller.activeWellRectsInBackdrop.enumerated()), id: \.offset) { idx, well in
        let eid = idx < controller.wellEntityIds.count ? controller.wellEntityIds[idx] : ""
        let isWellPinned = !eid.isEmpty && store.ribbonPinnedIds.contains(eid)
        let isWellActive = !eid.isEmpty && eid == store.activeEntityId
        let wellBorderColor: Color = isWellPinned
          ? palette.ribbonPinTint.opacity(0.62)
          : (isWellActive ? palette.ribbonSelectTint.opacity(0.52) : palette.rimBorder)
        let wellBorderWidth: CGFloat = isWellPinned ? 1.5 : (isWellActive ? 1.25 : 1)
        let pendingEntity = controller.pendingWellIds.contains(eid) ? store.entities.first(where: { $0.id == eid }) : nil
        let snapshotHost: WindowVideoSinkLayerHost? = {
          guard pendingEntity != nil, !eid.isEmpty else { return nil }
          let host = store.captureService.layerHost(for: eid)
          return host.latestContents != nil ? host : nil
        }()
        RoundedRectangle(cornerRadius: 16, style: .continuous)
          .fill(palette.cardBg.opacity(palette.isDark ? 0.42 : 0.50))
          .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
              .strokeBorder(wellBorderColor, lineWidth: wellBorderWidth)
          )
          .overlay {
            // 真窗口就位前的快照代理过渡层（优先复用最新 IOSurface 缓存，无缓存时优雅回退图标名牌；去掉转圈）
            if let ent = pendingEntity {
              ZStack {
                if let snapshotHost {
                  IOSurfaceLayerNSView(
                    host: snapshotHost,
                    contentsGravity: .resizeAspectFill,
                    contentsRect: CGRect(x: 0, y: 0, width: 1, height: 1)
                  )
                  .blur(radius: 3.5)
                  .opacity(0.76)
                  .overlay(palette.cardBg.opacity(palette.isDark ? 0.44 : 0.48))
                  .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                VStack(spacing: 8) {
                  RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: 42, cornerRadius: 10)
                  Text(ent.windowBadge ?? ent.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(palette.textPrimary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .background(palette.cardElevatedBg.opacity(0.72), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                  RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.rimBorder.opacity(0.8), lineWidth: 0.8)
                )
              }
              .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
          }
          .frame(width: well.width, height: well.height)
          .offset(x: well.minX, y: well.minY)
      }
    }
    .animation(.spring(response: 0.36, dampingFraction: 0.86), value: controller.activeWellRectsInBackdrop)
    .animation(.easeOut(duration: 0.22), value: controller.pendingWellIds)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct PerimeterTopBarHostView: View {
  @EnvironmentObject var store: MissionStore

  var body: some View {
    if store.viewMode != .stage {
      Color.clear
    } else {
      let palette = StagePalette(theme: store.theme)
      VStack(spacing: 4) {
        AmbientHeaderView()

        Divider().overlay(palette.rimBorder.opacity(0.65)).padding(.horizontal, 12)

        RibbonSelectorStripView()
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .background {
        if store.stageBarsDynamicBackground {
          StageBarDynamicBackdropView(theme: store.theme, edge: .top)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(
              RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.panelBg)
            )
        }
      }
      .overlay(
        RoundedRectangle(cornerRadius: 18, style: .continuous)
          .strokeBorder(palette.rimBorder, lineWidth: 1)
      )
      .preferredColorScheme(store.theme == .dusk ? .dark : .light)
    }
  }
}

private struct PerimeterToastHostView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View {
    let palette = StagePalette(theme: store.theme)
    Group {
      if let toast = store.toastMessage {
        Text(toast)
          .font(.system(size: 11.5, weight: .medium))
          .foregroundColor(palette.textPrimary)
          .padding(.horizontal, 14)
          .padding(.vertical, 6)
          .background(.ultraThinMaterial, in: Capsule())
          .background(palette.cardElevatedBg, in: Capsule())
          .overlay(Capsule().strokeBorder(palette.accent.opacity(0.45), lineWidth: 1))
      } else {
        Color.clear
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

private struct PerimeterRightDrawerHostView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View {
    let active = store.entities.first(where: { $0.id == store.activeEntityId })
      ?? store.focusOrderedEntities(freezeOrder: true).first

    Group {
      if store.todosOpen {
        TaskDrawerView(width: StageLayout.rightDrawerWidth)
      } else if store.activeWorkbenchId != nil {
        CompanionDrawerView(width: StageLayout.rightDrawerWidth)
      } else if let active {
        FocusClipboardShelfView(shelf: store.shelfService, targetEntity: active)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

private struct PerimeterCenterFallbackHostView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let active = store.entities.first(where: { $0.id == store.activeEntityId })
      ?? store.entities.first

    Group {
      if let active {
        EntityCardContentView(entity: active, hideExpandButton: true, onTap: {})
          .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
          .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
              .strokeBorder(palette.rimBorder, lineWidth: 1)
          )
          .shadow(color: Color.black.opacity(palette.isDark ? 0.36 : 0.10), radius: 18, y: 6)
      } else {
        Color.clear
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

private struct PerimeterModalOverlayHostView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View {
    let palette = StagePalette(theme: store.theme)
    Group {
      if store.commandPaletteOpen {
        CommandPaletteModalView()
      } else if store.settingsOpen {
        QuickSettingsModalView()
      } else if store.agentRegistryOpen {
        AgentRegistryModalView()
      } else if store.dockCustomizeOpen {
        DockCustomizeSheet()
      } else if let cid = store.cropEditorEntityId,
                let ent = store.entities.first(where: { $0.id == cid }) {
        ROICropEditorSheet(entity: ent)
      } else {
        Color.clear
      }
    }
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .background(palette.panelBg, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 20, style: .continuous)
        .strokeBorder(palette.rimBorder, lineWidth: 1)
    )
    .shadow(color: Color.black.opacity(0.32), radius: 24, y: 10)
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

private struct BehindWindowBlurView: NSViewRepresentable {
  let isDark: Bool

  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.blendingMode = .behindWindow
    view.state = .active
    view.material = isDark ? .hudWindow : .popover
    view.wantsLayer = true
    view.layer?.cornerRadius = 16
    view.layer?.masksToBounds = true
    return view
  }

  func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
    nsView.material = isDark ? .hudWindow : .popover
    nsView.state = .active
  }
}

private struct StageTransitionVeilHostView: View {
  @EnvironmentObject var store: MissionStore
  @ObservedObject var controller: PerimeterStageController

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    ZStack(alignment: .topLeading) {
      ForEach(Array(controller.veilWellRects.enumerated()), id: \.offset) { idx, well in
        let eid = idx < controller.veilWellEntityIds.count ? controller.veilWellEntityIds[idx] : ""
        let ent = store.entities.first(where: { $0.id == eid })
        let snapshotHost: WindowVideoSinkLayerHost? = {
          guard !eid.isEmpty else { return nil }
          let host = store.captureService.layerHost(for: eid)
          return host.latestContents != nil ? host : nil
        }()

        ZStack {
          BehindWindowBlurView(isDark: palette.isDark)
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(palette.cardBg.opacity(palette.isDark ? 0.56 : 0.60))

          if let snapshotHost {
            IOSurfaceLayerNSView(
              host: snapshotHost,
              contentsGravity: .resizeAspectFill,
              contentsRect: CGRect(x: 0, y: 0, width: 1, height: 1)
            )
            .blur(radius: 5)
            .opacity(0.32)
          }

          if let ent {
            VStack(spacing: 7) {
              RealAppIconView(
                appPath: ent.appPath,
                bundleId: ent.bundleId,
                fallbackName: ent.name,
                size: 34,
                cornerRadius: 8
              )
              Text(ent.windowBadge ?? ent.name)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(palette.textPrimary)
                .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .background(palette.cardElevatedBg.opacity(0.68), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.rimBorder.opacity(0.75), lineWidth: 0.75)
            )
          }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(palette.rimBorder.opacity(0.85), lineWidth: 1)
        )
        .frame(width: max(40, well.width), height: max(40, well.height))
        .offset(x: well.minX, y: well.minY)
      }
    }
    .animation(.spring(response: 0.30, dampingFraction: 0.88), value: controller.veilWellRects)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}
