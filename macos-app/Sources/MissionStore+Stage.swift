import Cocoa
import Foundation
import SwiftUI

// 统一舞台（1 / 2 / 3 栏）：视图模式切换、自由拖拽重排、外部 App 激活与全局快捷键。真实窗口平铺由 PerimeterStageController 负责。
// 存储属性仍定义在 MissionStore.swift。

extension MissionStore {
  func ribbonWindowedEntities() -> [StageEntity] {
    let alive = entities.filter { $0.windowCount > 0 && $0.pid > 0 }
    let byId = Dictionary(alive.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let stableIds = RibbonStrip.reconcileBaseOrder(existing: ribbonBaseOrderIds, aliveIds: alive.map(\.id))
    return stableIds.compactMap { byId[$0] }
  }

  /// 全量可滚动舞台条当前视口：自定义固定项钉在最前排，其余所有带窗口 App 顺序排后。
  /// 若当前处于舞台模式且自动降栏生效，按实际生效栏数计算冻结列与滚动范围。
  func ribbonViewport(offset overrideOffset: Int? = nil) -> RibbonStrip.Viewport {
    let desired = max(1, min(3, ribbonMaxColumns))
    let cap = (viewMode == .stage && perimeterStage.isActive)
      ? max(1, min(desired, ribbonEffectiveColumns))
      : desired
    let allIds = ribbonWindowedEntities().map(\.id)
    return RibbonStrip.viewport(
      allIds: allIds,
      pinnedIds: ribbonPinnedIds,
      cap: cap,
      offset: overrideOffset ?? ribbonOffset
    )
  }

  /// 计算严格零重叠的舞台自适应视口与槽位矩形（纯计算，不写状态）。
  func ribbonFittedLayout(
    slot overrideSlot: CGRect? = nil,
    offset overrideOffset: Int? = nil,
    currentCap overrideCurrentCap: Int? = nil,
    anchorId: String? = nil
  ) -> RibbonStrip.FittedViewport {
    let desired = max(1, min(3, ribbonMaxColumns))
    let slot = overrideSlot ?? perimeterStage.lastRibbonSlotRect
    let windowed = ribbonWindowedEntities()
    let allIds = windowed.map(\.id)
    let byId = Dictionary(windowed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return RibbonStrip.fitViewport(
      allIds: allIds,
      pinnedIds: ribbonPinnedIds,
      desiredCap: desired,
      currentCap: overrideCurrentCap,
      offset: overrideOffset ?? ribbonOffset,
      anchorId: anchorId,
      slot: slot,
      minWidthForId: { [weak self] id in
        guard let self, let ent = byId[id] else { return 0 }
        return self.tilingEngine.knownMinWidth(for: ent)
      }
    )
  }

  private func applyFittedRibbon(_ fitted: RibbonStrip.FittedViewport) {
    if ribbonEffectiveColumns != fitted.viewport.cap {
      ribbonEffectiveColumns = fitted.viewport.cap
    }
    if ribbonOffset != fitted.viewport.offset {
      ribbonOffset = fitted.viewport.offset
    }
    if ribbonIds != fitted.viewport.visibleIds {
      ribbonIds = fitted.viewport.visibleIds
    }
  }

  /// 连排完整有序列表（固定项在前，未固定项在后）
  func ribbonOrderedEntities() -> [StageEntity] {
    let byId = Dictionary(ribbonWindowedEntities().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return ribbonViewport().orderedIds.compactMap { byId[$0] }
  }

  /// 连排当前视口内应展示的 2 或 3 个实体
  func ribbonVisibleEntities() -> [StageEntity] {
    let byId = Dictionary(ribbonWindowedEntities().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return ribbonViewport().visibleIds.compactMap { byId[$0] }
  }

  func selectEntity(_ id: String) {
    recordEntityUse(id)
    if viewMode == .stage {
      lastManualFocusSelectAt = Date()
      ribbonAnchorEntityId = id
      let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
      let fitted = ribbonFittedLayout(currentCap: curCap, anchorId: id)
      applyFittedRibbon(fitted)
    }
    activeEntityId = id
    bringToFront(id)
    syncCaptureTargets()
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  func enterTrueWindowStage(_ entityId: String) {
    recordEntityUse(entityId)
    activeEntityId = entityId
    ribbonAnchorEntityId = entityId
    bringToFront(entityId)
    let wasStage = (viewMode == .stage)
    let changedCols = (ribbonMaxColumns != 1)
    if changedCols {
      setRibbonMaxColumns(1)
    }
    if !wasStage {
      setViewMode(.stage)
    } else if !changedCols {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  func syncPerimeterIfActive() {
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: false)
    }
  }

  func toggleFocusRightShelf() {
    focusRightShelfOpen.toggle()
  }

  func focusOrderedEntities(freezeOrder: Bool) -> [StageEntity] {
    if freezeOrder && !frozenFocusOrderIds.isEmpty {
      let byId = Dictionary(entities.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      var frozen: [StageEntity] = frozenFocusOrderIds.compactMap { byId[$0] }
      for e in entities where !frozenFocusOrderIds.contains(e.id) {
        frozen.append(e)
      }
      return frozen
    }

    let now = Date().timeIntervalSince1970
    let candidates = entities.map {
      FocusRailCandidate(
        id: $0.id, name: $0.name, isActive: $0.isActive, isStreaming: $0.isStreaming,
        unreadCount: $0.unreadCount, isRunning: $0.isRunning, hasWindow: $0.windowCount > 0,
        lastActiveAt: $0.lastActiveAt
      )
    }
    let orderIds = FocusRailOrder.order(candidates, usage: focusUsage, now: now)
    let byId = Dictionary(entities.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let sorted = orderIds.compactMap { byId[$0] }
    frozenFocusOrderIds = orderIds
    lastFocusOrderRefreshAt = Date()
    return sorted
  }

  /// 记一次「用户主动选用」，计入聚焦左栏常用分
  func recordEntityUse(_ id: String) {
    let now = Date().timeIntervalSince1970
    focusUsage[id] = FocusRailOrder.bump(focusUsage[id], now: now)
    focusUsage = FocusRailOrder.pruned(focusUsage, now: now)
    if let data = try? JSONEncoder().encode(focusUsage) {
      UserDefaults.standard.set(data, forKey: Self.focusUsageDefaultsKey)
    }
  }

  static let focusUsageDefaultsKey = "macstage.focusUsage"

  static func loadFocusUsage() -> [String: FocusUsageStat] {
    guard let data = UserDefaults.standard.data(forKey: focusUsageDefaultsKey),
          let decoded = try? JSONDecoder().decode([String: FocusUsageStat].self, from: data) else { return [:] }
    return decoded
  }

  /// 兼容预留：统一舞台已由底部轨道自由顺序接管
  func refreshFocusRailOrderIfStale() {
    guard viewMode == .stage, ribbonMaxColumns == 1 else { return }
  }

  func setWindowAlias(_ entityId: String, alias: String) {
    let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      windowAliases.removeValue(forKey: entityId)
    } else {
      windowAliases[entityId] = trimmed
    }
    recomputeEntities()
    storage.saveSetting(key: "window_aliases", value: windowAliases)
    showToast(trimmed.isEmpty ? "已清除窗口备注名" : "已标注窗口名：\(trimmed)")
  }

  func setViewMode(_ mode: ViewMode) {
    guard viewMode != mode else { return }
    pendingDeminiaturizeMode = nil
    // 放大中的窗口交给环绕舞台接管（其借用日志保留，退出或主动归还时统一归还）
    if mode != .spatial { closeSpatialPeek(restoreWindow: false) }
    viewMode = mode
    appCardService.isScanningAllowed = (mode == .spatial)
    syncCaptureTargets()
    perimeterStage.syncStageLayout(forceRetile: (mode == .stage))
    storage.saveSetting(key: "view_mode", value: mode.rawValue)
  }

  func setRibbonMaxColumns(_ cols: Int) {
    let clamped = max(1, min(3, cols))
    guard ribbonMaxColumns != clamped else { return }
    ribbonMaxColumns = clamped
    let fitted = ribbonFittedLayout(
      currentCap: ribbonEffectiveColumns,
      anchorId: ribbonAnchorEntityId ?? activeEntityId
    )
    applyFittedRibbon(fitted)
    syncCaptureTargets()
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
    storage.saveSetting(key: "ribbon_max_columns", value: clamped)
  }

  /// 底部轨道自由拖拽重排（支持跨越固定/滚动区边界自动锁定或解锁，持久化基础顺序与固定列表）
  func reorderRibbonEntity(id: String, toIndex: Int) {
    let vp = ribbonViewport()
    let res = RibbonStrip.reorder(
      orderedIds: vp.orderedIds,
      pinnedIds: ribbonPinnedIds,
      fromId: id,
      toIndex: toIndex
    )
    guard res.baseOrderIds != ribbonBaseOrderIds || res.pinnedIds != ribbonPinnedIds else { return }
    ribbonBaseOrderIds = res.baseOrderIds
    if res.pinnedIds != ribbonPinnedIds {
      ribbonPinnedIds = res.pinnedIds
      storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    }
    storage.saveSetting(key: "ribbon_base_order_ids", value: ribbonBaseOrderIds)
    ribbonAnchorEntityId = id
    let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
    let fitted = ribbonFittedLayout(currentCap: curCap, anchorId: id)
    applyFittedRibbon(fitted)
    syncCaptureTargets()
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  /// 主动将所有曾借用/保留尺寸的外部窗口归还到进入舞台前的位置与尺寸
  func restoreAllBorrowedWindowsNow() {
    let count = tilingEngine.activeJournalCount
    guard count > 0 else {
      showToast("当前没有待归还的舞台窗口")
      return
    }
    if viewMode == .stage {
      perimeterStage.deactivateIfNeeded(reactivateMainWindow: true, restoreWindows: true)
      viewMode = .spatial
      syncCaptureTargets()
      storage.saveSetting(key: "view_mode", value: ViewMode.spatial.rawValue)
    } else {
      tilingEngine.undockAndRestore(reactivateMacStage: true, restoreWindows: true)
    }
    showToast("已归还 \(count) 个外部窗口到原始位置与尺寸")
  }

  /// 直接定位连排视口偏移（供底部滚动条拖动与快捷键复用）
  func setRibbonOffset(_ target: Int, focusEdge: Int = 0) {
    let cur = ribbonViewport()
    let allIds = ribbonWindowedEntities().map(\.id)
    let stepped = RibbonStrip.viewport(allIds: allIds, pinnedIds: ribbonPinnedIds, cap: cur.cap, offset: target)
    let visScroll = Array(stepped.visibleIds.dropFirst(stepped.frozenCount))
    let scrollAnchor = (focusEdge < 0 ? visScroll.first : visScroll.last) ?? stepped.visibleIds.last
    ribbonAnchorEntityId = scrollAnchor
    let fitted = ribbonFittedLayout(offset: stepped.offset, currentCap: cur.cap, anchorId: scrollAnchor)
    let changed = (ribbonOffset != fitted.viewport.offset)
      || (ribbonIds != fitted.viewport.visibleIds)
      || (ribbonEffectiveColumns != fitted.viewport.cap)
    applyFittedRibbon(fitted)
    if !fitted.viewport.visibleIds.isEmpty, !fitted.viewport.visibleIds.contains(activeEntityId) {
      let nextActive = scrollAnchor ?? fitted.viewport.visibleIds[0]
      activeEntityId = nextActive
      recordEntityUse(nextActive)
    }
    lastManualFocusSelectAt = Date()
    if changed {
      syncCaptureTargets()
      if viewMode == .stage {
        perimeterStage.syncStageLayout(forceRetile: true)
      }
    }
  }

  /// 按步长滚动连排（-1 向左，+1 向右；左侧冻结的固定列保持不动，仅滚动右侧未固定列）
  func scrollRibbon(delta: Int, silentAtEdge: Bool = false) {
    let cur = ribbonViewport()
    let next = RibbonStrip.step(in: cur, delta: delta)
    if next == cur.offset {
      if !silentAtEdge && cur.maxOffset > 0 {
        showToast(delta < 0 ? "已在连排最前排" : "已在连排最末尾")
      }
      return
    }
    setRibbonOffset(next, focusEdge: delta)
  }

  /// 回到连排最前排（优先看到自定义固定的 App）
  func scrollRibbonToFront() {
    setRibbonOffset(0, focusEdge: -1)
  }

  /// 点击连排条里的任意 App：若为常驻固定列直接聚焦，否则最小滚动把它带入右侧滚动槽位并聚焦
  func focusRibbonEntity(_ entityId: String) {
    ribbonAnchorEntityId = entityId
    let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
    let fitted = ribbonFittedLayout(currentCap: curCap, anchorId: entityId)
    applyFittedRibbon(fitted)
    activeEntityId = entityId
    recordEntityUse(entityId)
    lastManualFocusSelectAt = Date()
    syncCaptureTargets()
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  /// 固定 / 取消固定某 App 到连排左侧常驻列（滑动时不移走，持久化到 ribbon_pinned_ids）
  func togglePinRibbonEntity(_ entityId: String) {
    let label = entities.first(where: { $0.id == entityId }).map { $0.windowBadge ?? $0.name } ?? entityId
    let res = RibbonStrip.togglePin(entityId, in: ribbonPinnedIds)
    ribbonPinnedIds = res.next
    storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
    let fitted = ribbonFittedLayout(
      currentCap: curCap,
      anchorId: res.pinned ? entityId : (ribbonAnchorEntityId ?? activeEntityId)
    )
    applyFittedRibbon(fitted)
    let vp = fitted.viewport
    if res.pinned {
      if vp.orderedIds.count > vp.cap && vp.pinnedCount >= vp.cap {
        showToast("已固定「\(label)」（\(vp.cap) 栏锁定前 \(vp.frozenCount) 列常驻，留 1 栏可滚动）")
      } else {
        showToast("已锁定「\(label)」常驻左侧（滑动时不移走）")
      }
    } else {
      showToast("已取消固定「\(label)」")
    }
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  /// 固定某 App 并直接置顶到第 1 位
  func pinRibbonEntityToFront(_ entityId: String) {
    let label = entities.first(where: { $0.id == entityId }).map { $0.windowBadge ?? $0.name } ?? entityId
    ribbonPinnedIds = RibbonStrip.pinToFirst(entityId, in: ribbonPinnedIds)
    storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    ribbonAnchorEntityId = entityId
    activeEntityId = entityId
    let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
    let fitted = ribbonFittedLayout(offset: 0, currentCap: curCap, anchorId: entityId)
    applyFittedRibbon(fitted)
    showToast("已将「\(label)」固定到第 1 位")
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  /// 双击 App：未固定时置顶并自动排到第 1 位；已固定时取消置顶。
  func togglePinToFrontRibbonEntity(_ entityId: String) {
    let label = entities.first(where: { $0.id == entityId }).map { $0.windowBadge ?? $0.name } ?? entityId
    let res = RibbonStrip.togglePinToFirst(entityId, in: ribbonPinnedIds)
    ribbonPinnedIds = res.next
    storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
    if res.pinned {
      ribbonAnchorEntityId = entityId
      activeEntityId = entityId
      recordEntityUse(entityId)
      lastManualFocusSelectAt = Date()
      let fitted = ribbonFittedLayout(offset: 0, currentCap: curCap, anchorId: entityId)
      applyFittedRibbon(fitted)
      let vp = fitted.viewport
      if vp.orderedIds.count > vp.cap && vp.pinnedCount >= vp.cap {
        showToast("已置顶「\(label)」到第 1 位（\(vp.cap) 栏常驻前 \(vp.frozenCount) 列，双击可取消）")
      } else {
        showToast("已置顶「\(label)」到第 1 位（再次双击取消）")
      }
    } else {
      let fitted = ribbonFittedLayout(currentCap: curCap, anchorId: entityId)
      applyFittedRibbon(fitted)
      activeEntityId = entityId
      showToast("已取消置顶「\(label)」")
    }
    syncCaptureTargets()
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  /// 调整已固定 App 在前排的先后顺序（delta=-1 前移，+1 后移）
  func movePinnedRibbonEntity(_ entityId: String, delta: Int) {
    let updated = RibbonStrip.movePin(entityId, in: ribbonPinnedIds, delta: delta)
    guard updated != ribbonPinnedIds else { return }
    ribbonPinnedIds = updated
    storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
    let fitted = ribbonFittedLayout(currentCap: curCap, anchorId: ribbonAnchorEntityId ?? activeEntityId)
    applyFittedRibbon(fitted)
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  func clearPinnedRibbonEntities() {
    guard !ribbonPinnedIds.isEmpty else { return }
    ribbonPinnedIds = []
    storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    let curCap = max(1, min(ribbonMaxColumns, ribbonEffectiveColumns))
    let fitted = ribbonFittedLayout(currentCap: curCap, anchorId: ribbonAnchorEntityId ?? activeEntityId)
    applyFittedRibbon(fitted)
    showToast("已清空连排前排固定")
    if viewMode == .stage {
      perimeterStage.syncStageLayout(forceRetile: true)
    }
  }

  private enum StageGlobalShortcut {
    case toggleCommandPalette
    case toggleSettings
    case modeSpatial
    case modeStage1Col
    case modeStage2Col
    case modeStage3Col
    case cycleTheme
    case toggleRightShelf
    case ribbonLeft
    case ribbonRight
    case ribbonFront
  }

  private nonisolated static func matchStageGlobalShortcut(_ event: NSEvent) -> StageGlobalShortcut? {
    let flags = event.modifierFlags.intersection([.control, .option, .command, .shift])
    guard flags == [.control, .option] else { return nil }
    switch event.keyCode {
    case 40: return .toggleCommandPalette // K
    case 43: return .toggleSettings       // ,
    case 18: return .modeSpatial          // 1
    case 19: return .modeStage1Col        // 2
    case 20: return .modeStage2Col        // 3
    case 21: return .modeStage3Col        // 4
    case 2: return .cycleTheme            // D
    case 1: return .toggleRightShelf      // S
    case 123: return .ribbonLeft          // Left
    case 124: return .ribbonRight         // Right
    case 126: return .ribbonFront         // Up
    default: return nil
    }
  }

  @discardableResult
  private func handleStageGlobalShortcut(_ action: StageGlobalShortcut) -> Bool {
    guard globalShortcutsEnabled else { return false }
    switch action {
    case .toggleCommandPalette:
      let next = !commandPaletteOpen
      setCommandPaletteOpen(next)
      if next { NSApp.activate(ignoringOtherApps: true) }
      return true
    case .toggleSettings:
      let next = !settingsOpen
      setSettingsOpen(next)
      if next { NSApp.activate(ignoringOtherApps: true) }
      return true
    case .modeSpatial:
      setViewMode(.spatial)
      NSApp.activate(ignoringOtherApps: true)
      return true
    case .modeStage1Col:
      setRibbonMaxColumns(1)
      setViewMode(.stage)
      return true
    case .modeStage2Col:
      setRibbonMaxColumns(2)
      setViewMode(.stage)
      return true
    case .modeStage3Col:
      setRibbonMaxColumns(3)
      setViewMode(.stage)
      return true
    case .cycleTheme:
      cycleThemePreference()
      return true
    case .toggleRightShelf:
      guard viewMode == .stage, ribbonMaxColumns == 1 else { return false }
      toggleFocusRightShelf()
      return true
    case .ribbonLeft:
      guard viewMode == .stage, perimeterStage.isActive,
            !commandPaletteOpen, !agentRegistryOpen, !settingsOpen else { return false }
      scrollRibbon(delta: -1)
      return true
    case .ribbonRight:
      guard viewMode == .stage, perimeterStage.isActive,
            !commandPaletteOpen, !agentRegistryOpen, !settingsOpen else { return false }
      scrollRibbon(delta: 1)
      return true
    case .ribbonFront:
      guard viewMode == .stage, perimeterStage.isActive,
            !commandPaletteOpen, !agentRegistryOpen, !settingsOpen else { return false }
      scrollRibbonToFront()
      return true
    }
  }

  /// 全局 + 本地快捷键监听（外部 App 获焦时也能直接呼出命令面板、设置、切模式/栏数与滚动舞台）：
  /// `⌃⌥K` 命令面板、`⌃⌥,` 快捷设置、`⌃⌥1` 空间、`⌃⌥2/3/4` 舞台 1/2/3 栏、`⌃⌥D` 切换外观、`⌃⌥S` 1 栏中转篮、`⌃⌥←/→/↑` 舞台滚动。
  func installRibbonShortcutMonitors() {
    guard ribbonGlobalKeyMonitor == nil && ribbonLocalKeyMonitor == nil else { return }
    ribbonGlobalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let action = Self.matchStageGlobalShortcut(event) else { return }
      Task { @MainActor [weak self] in
        _ = self?.handleStageGlobalShortcut(action)
      }
    }
    ribbonLocalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, let action = Self.matchStageGlobalShortcut(event) else { return event }
      return self.handleStageGlobalShortcut(action) ? nil : event
    }
  }

  func removeRibbonShortcutMonitors() {
    if let m = ribbonGlobalKeyMonitor {
      NSEvent.removeMonitor(m)
      ribbonGlobalKeyMonitor = nil
    }
    if let m = ribbonLocalKeyMonitor {
      NSEvent.removeMonitor(m)
      ribbonLocalKeyMonitor = nil
    }
  }

  func explicitActivateEntityApp(_ entity: StageEntity) {
    if entity.pid > 0 {
      tilingEngine.allowExplicitExternalActivation(pid: entity.pid)
    } else {
      systemService.activateApp(bundleId: entity.bundleId)
    }
  }

  /// 点 Dock 重开主窗或从最小化还原时恢复卡片采集与录屏同步。
  func resumeAfterWindowReopen() {
    appCardService.isScanningAllowed = (viewMode == .spatial)
    captureService.start()
    syncCaptureTargets()
  }

  /// 舞台三点红键：归还全部外部窗口，关闭浮动舞台并隐藏主窗口（保留后台驻留，点 Dock 图标可重开）。
  func closeStageWindow() {
    pendingDeminiaturizeMode = nil
    perimeterStage.deactivateIfNeeded(reactivateMainWindow: false, restoreWindows: true)
    tilingEngine.mainMacStageWindow()?.orderOut(nil)
    appCardService.isScanningAllowed = false
    captureService.stop()
    viewMode = .spatial
    storage.saveSetting(key: "view_mode", value: ViewMode.spatial.rawValue)
  }

  /// 舞台三点黄键：归还全部外部窗口并将主窗口最小化到 Dock（还原时自动恢复最小化前的模式）。
  func minimizeStageWindow() {
    let savedMode = viewMode
    perimeterStage.deactivateIfNeeded(reactivateMainWindow: false, restoreWindows: true)
    appCardService.isScanningAllowed = false
    captureService.stop()
    viewMode = .spatial
    guard let mainWin = tilingEngine.mainMacStageWindow() else { return }
    if savedMode == .stage {
      pendingDeminiaturizeMode = savedMode
    }
    installDeminiaturizeObserverIfNeeded(for: mainWin)
    mainWin.ignoresMouseEvents = false
    mainWin.level = .normal
    mainWin.alphaValue = 1
    mainWin.orderFront(nil)
    mainWin.miniaturize(nil)
  }

  /// 舞台三点绿键：退出铺满全屏的环绕舞台，返回可自由缩放的空间主窗口。
  func zoomOrExitStage() {
    setViewMode(.spatial)
  }

  /// 打开 macOS 系统应用程序启动器（macOS 26+ 为 Apps.app，旧版回退 Launchpad.app，缺失时在访达打开 /Applications）。
  func openMacApplicationsLauncher() {
    let candidates = [
      "/System/Applications/Apps.app",
      "/System/Applications/Launchpad.app"
    ]
    for path in candidates where FileManager.default.fileExists(atPath: path) {
      let url = URL(fileURLWithPath: path)
      let cfg = NSWorkspace.OpenConfiguration()
      cfg.activates = true
      cfg.addsToRecentItems = false
      NSWorkspace.shared.openApplication(at: url, configuration: cfg) { [weak self] _, error in
        if error != nil {
          Task { @MainActor in
            self?.openApplicationsFolderInFinder()
          }
        }
      }
      return
    }
    openApplicationsFolderInFinder()
  }

  /// 在访达中打开系统 `/Applications` 目录。
  func openApplicationsFolderInFinder() {
    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
  }

  // MARK: - 程序坞接管（方案 A：只读同步系统 Dock + 底栏启动坞）

  func setDockLauncherEnabled(_ enabled: Bool) {
    guard dockLauncherEnabled != enabled else { return }
    dockLauncherEnabled = enabled
    storage.saveSetting(key: "dock_launcher_enabled", value: enabled)
    showToast(enabled ? "已在底栏启用程序坞启动区" : "已隐藏底栏程序坞启动区")
  }

  func setDockLauncherInlineCount(_ count: Int) {
    let clamped = max(0, min(10, count))
    guard dockLauncherInlineCount != clamped else { return }
    dockLauncherInlineCount = clamped
    storage.saveSetting(key: "dock_launcher_inline_count", value: clamped)
  }

  func refreshSystemDockStatus() {
    systemDockAutoHidden = SystemDockReader.isSystemDockAutoHidden()
  }

  func importAppsFromSystemDock(showFeedback: Bool = true) {
    Task.detached(priority: .utility) {
      let items = SystemDockReader.loadInstalledSystemDockApps()
      let autoHidden = SystemDockReader.isSystemDockAutoHidden()
      await MainActor.run { [weak self] in
        guard let self else { return }
        self.dockLauncherApps = items
        self.systemDockAutoHidden = autoHidden
        self.storage.saveSetting(key: "dock_launcher_apps", value: items)
        if showFeedback {
          self.showToast("已从系统程序坞导入 \(items.count) 个常用 App")
        }
      }
    }
  }

  func removeDockLauncherApp(id: String) {
    let updated = dockLauncherApps.filter { $0.id != id }
    guard updated.count != dockLauncherApps.count else { return }
    dockLauncherApps = updated
    storage.saveSetting(key: "dock_launcher_apps", value: updated)
  }

  func launchOrFocusDockApp(_ item: SystemDockAppItem) {
    let lowerBid = item.bundleId.lowercased()
    if let ent = entities.first(where: {
      (!lowerBid.isEmpty && $0.bundleId.lowercased() == lowerBid) || $0.appPath == item.appPath
    }), ent.windowCount > 0 {
      if viewMode == .stage {
        focusRibbonEntity(ent.id)
      } else {
        openSpatialPeek(ent.id)
      }
      return
    }

    let appURL = URL(fileURLWithPath: item.appPath)
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = true
    cfg.addsToRecentItems = true
    NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { [weak self] _, err in
      if let err {
        Task { @MainActor in
          self?.showToast("无法打开「\(item.name)」：\(err.localizedDescription)")
        }
      }
    }
    showToast("正在打开「\(item.name)」")
  }

  func openSystemDockSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") {
      NSWorkspace.shared.open(url)
    }
    showToast("请在「桌面与程序坞」中打开「自动隐藏和显示程序坞」")
  }
}
