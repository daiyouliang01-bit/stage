import Cocoa
import Foundation
import SwiftUI

struct StageShortcutDescriptor: Identifiable, Equatable {
  let id, keys, label: String
  let isGlobal: Bool
}

enum StageShortcutAction: String, CaseIterable, Equatable {
  case toggleCommandPalette, toggleSettings, modeSpatial, modeStage1Col, modeStage2Col, modeStage3Col
  case cycleTheme, toggleRightShelf, ribbonLeft, ribbonRight, ribbonFront
}

extension MissionStore {
  static let shortcutRegistry: [StageShortcutDescriptor] = [
    .init(id: "cmd-palette", keys: "⌘K / ⌃⌥K", label: "打开或关闭命令面板", isGlobal: true),
    .init(id: "cmd-settings", keys: "⌘, / ⌃⌥,", label: "打开或关闭快捷设置", isGlobal: true),
    .init(id: "mode-spatial", keys: "⌃⌥1", label: "切换到空间模式", isGlobal: true),
    .init(id: "mode-stage-1", keys: "⌃⌥2", label: "切换到舞台 1 栏聚焦", isGlobal: true),
    .init(id: "mode-stage-2", keys: "⌃⌥3", label: "切换到舞台 2 栏并排", isGlobal: true),
    .init(id: "mode-stage-3", keys: "⌃⌥4", label: "切换到舞台 3 栏并排", isGlobal: true),
    .init(id: "cycle-theme", keys: "⌃⌥D", label: "循环切换外观（跟随 / 白天 / 黑夜）", isGlobal: true),
    .init(id: "toggle-shelf", keys: "⌃⌥S", label: "展开或收起 1 栏右侧中转篮", isGlobal: true),
    .init(id: "ribbon-scroll", keys: "⌃⌥← / →", label: "向左 / 向右滚动舞台窗口条", isGlobal: true),
    .init(id: "ribbon-front", keys: "⌃⌥↑", label: "舞台窗口条回到最前排", isGlobal: true),
  ]

  nonisolated static func canExecuteShortcut(
    _ action: StageShortcutAction, globalShortcutsEnabled: Bool, isStageActive: Bool,
    isOneColStage: Bool, hasBlockingModal: Bool, fromMenuCommand: Bool = false
  ) -> Bool {
    if !globalShortcutsEnabled { guard fromMenuCommand && (action == .toggleCommandPalette || action == .toggleSettings) else { return false } }
    switch action {
    case .toggleRightShelf: return isOneColStage
    case .ribbonLeft, .ribbonRight, .ribbonFront: return isStageActive && !hasBlockingModal
    default: return true
    }
  }

  private func windowedEntityMap() -> (ordered: [StageEntity], byId: [String: StageEntity]) {
    let alive = entities.filter { $0.windowCount > 0 && $0.pid > 0 }
    let byId = Dictionary(alive.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return (RibbonStrip.reconcileBaseOrder(existing: ribbonBaseOrderIds, aliveIds: alive.map(\.id)).compactMap { byId[$0] }, byId)
  }

  func ribbonWindowedEntities() -> [StageEntity] { windowedEntityMap().ordered }

  func ribbonViewport(offset overrideOffset: Int? = nil) -> RibbonStrip.Viewport {
    let desired = max(1, min(3, ribbonMaxColumns))
    let cap = (viewMode == .stage && perimeterStage.isActive) ? max(1, min(desired, ribbonEffectiveColumns)) : desired
    let off = overrideOffset ?? ribbonOffset, allIds = windowedEntityMap().ordered.map(\.id)
    if overrideOffset == nil {
      let key = "\(cap)|\(off)|\(ribbonPinnedIds.joined(separator: ","))|\(allIds.joined(separator: ","))"
      if key == cachedRibbonViewportKey, let cached = cachedRibbonViewport { return cached }
      let vp = RibbonStrip.viewport(allIds: allIds, pinnedIds: ribbonPinnedIds, cap: cap, offset: off)
      cachedRibbonViewportKey = key; cachedRibbonViewport = vp
      return vp
    }
    return RibbonStrip.viewport(allIds: allIds, pinnedIds: ribbonPinnedIds, cap: cap, offset: off)
  }

  func ribbonFittedLayout(slot: CGRect? = nil, offset: Int? = nil, currentCap: Int? = nil, anchorId: String? = nil) -> RibbonStrip.FittedViewport {
    let (windowed, byId) = windowedEntityMap()
    return RibbonStrip.fitViewport(
      allIds: windowed.map(\.id), pinnedIds: ribbonPinnedIds, desiredCap: max(1, min(3, ribbonMaxColumns)),
      currentCap: currentCap, offset: offset ?? ribbonOffset, anchorId: anchorId, slot: slot ?? perimeterStage.lastRibbonSlotRect,
      minWidthForId: { [weak self] id in guard let self, let e = byId[id] else { return 0 }; return self.tilingEngine.knownMinWidth(for: e) }
    )
  }

  private func applyFittedRibbon(_ f: RibbonStrip.FittedViewport) {
    if ribbonEffectiveColumns != f.viewport.cap { ribbonEffectiveColumns = f.viewport.cap }
    if ribbonOffset != f.viewport.offset { ribbonOffset = f.viewport.offset }
    if ribbonIds != f.viewport.visibleIds { ribbonIds = f.viewport.visibleIds }
  }

  @discardableResult
  private func commitRibbonChange(anchorId: String?, offset: Int? = nil, currentCap: Int? = nil, syncCapture: Bool = true) -> RibbonStrip.FittedViewport {
    let fitted = ribbonFittedLayout(offset: offset, currentCap: currentCap ?? max(1, min(ribbonMaxColumns, ribbonEffectiveColumns)), anchorId: anchorId)
    applyFittedRibbon(fitted)
    if viewMode == .stage {
      // BUG-093: Dispatch Stage tiling FIRST with precomputed fit (zero duplicate ribbonFittedLayout, zero premature capture churn).
      perimeterStage.markProgrammaticSwitch()
      perimeterStage.syncStageLayout(forceRetile: true, precomputedFit: fitted)
      if syncCapture { syncCaptureTargets() }
    } else if syncCapture {
      syncCaptureTargets()
    }
    return fitted
  }

  func ribbonOrderedEntities() -> [StageEntity] {
    let (windowed, byId) = windowedEntityMap(), vp = ribbonViewport()
    let fresh = vp.orderedIds.compactMap { byId[$0] }, key = vp.orderedIds.joined(separator: ",") + "#\(windowed.count)"
    if key != cachedRibbonOrderedKey || !fresh.elementsEqual(cachedRibbonOrdered, by: { $0.isVisuallyEquivalent(to: $1) }) {
      cachedRibbonOrderedKey = key; cachedRibbonOrdered = fresh
    }
    return cachedRibbonOrdered
  }

  func ribbonVisibleEntities() -> [StageEntity] { let byId = windowedEntityMap().byId; return ribbonViewport().visibleIds.compactMap { byId[$0] } }

  func selectEntity(_ id: String) {
    // BUG-090: Optimistic <1ms active highlight before async AX tiling finishes.
    activeEntityId = id
    recordEntityUse(id)
    if viewMode == .stage {
      lastManualFocusSelectAt = Date(); ribbonAnchorEntityId = id
      perimeterStage.markProgrammaticSwitch()
      let fitted = ribbonFittedLayout(currentCap: max(1, min(ribbonMaxColumns, ribbonEffectiveColumns)), anchorId: id)
      applyFittedRibbon(fitted)
      bringToFront(id)
      perimeterStage.syncStageLayout(forceRetile: true, precomputedFit: fitted)
      syncCaptureTargets()
    } else {
      bringToFront(id); syncCaptureTargets()
    }
  }

  func enterTrueWindowStage(_ entityId: String) {
    recordEntityUse(entityId); activeEntityId = entityId; ribbonAnchorEntityId = entityId; bringToFront(entityId)
    let wasStage = (viewMode == .stage), changedCols = (ribbonMaxColumns != 1)
    if changedCols { setRibbonMaxColumns(1) }
    if !wasStage { setViewMode(.stage) } else if !changedCols { perimeterStage.syncStageLayout(forceRetile: true) }
  }

  func syncPerimeterIfActive() { if viewMode == .stage { perimeterStage.syncStageLayout(forceRetile: false) } }
  func toggleFocusRightShelf() { focusRightShelfOpen.toggle() }

  func focusOrderedEntities(freezeOrder: Bool) -> [StageEntity] {
    let byId = Dictionary(entities.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    if freezeOrder && !frozenFocusOrderIds.isEmpty {
      let set = Set(frozenFocusOrderIds)
      return frozenFocusOrderIds.compactMap { byId[$0] } + entities.filter { !set.contains($0.id) }
    }
    let orderIds = FocusRailOrder.order(entities.map {
      FocusRailCandidate(id: $0.id, name: $0.name, isActive: $0.isActive, isStreaming: $0.isStreaming,
                         unreadCount: $0.unreadCount, isRunning: $0.isRunning, hasWindow: $0.windowCount > 0, lastActiveAt: $0.lastActiveAt)
    }, usage: focusUsage, now: Date().timeIntervalSince1970)
    frozenFocusOrderIds = orderIds; lastFocusOrderRefreshAt = Date()
    return orderIds.compactMap { byId[$0] }
  }

  nonisolated static let focusUsageDefaultsKey = "macstage.focusUsage"

  func recordEntityUse(_ id: String) {
    let now = Date().timeIntervalSince1970
    focusUsage[id] = FocusRailOrder.bump(focusUsage[id], now: now)
    focusUsage = FocusRailOrder.pruned(focusUsage, now: now)
    // BUG-093: Immediate in-memory update, debounced background UserDefaults JSON encode (0ms main-thread I/O).
    let snapshot = focusUsage, defaultsKey = Self.focusUsageDefaultsKey
    focusUsageSaveTask?.cancel()
    focusUsageSaveTask = Task.detached(priority: .utility) {
      try? await Task.sleep(nanoseconds: UInt64(StageTiming.focusUsageSaveDebounceSeconds * 1_000_000_000))
      guard !Task.isCancelled else { return }
      if let data = try? JSONEncoder().encode(snapshot) { UserDefaults.standard.set(data, forKey: defaultsKey) }
    }
  }

  static func loadFocusUsage() -> [String: FocusUsageStat] {
    UserDefaults.standard.data(forKey: focusUsageDefaultsKey).flatMap { try? JSONDecoder().decode([String: FocusUsageStat].self, from: $0) } ?? [:]
  }

  func setWindowAlias(_ entityId: String, alias: String) {
    let t = alias.trimmingCharacters(in: .whitespacesAndNewlines)
    windowAliases[entityId] = t.isEmpty ? nil : t
    recomputeEntities(); storage.saveSetting(key: "window_aliases", value: windowAliases)
    showToast(t.isEmpty ? "已清除窗口备注名" : "已标注窗口名：\(t)")
  }

  func setViewMode(_ mode: ViewMode) {
    guard viewMode != mode else { return }
    pendingDeminiaturizeMode = nil
    if mode != .spatial { closeSpatialPeek(restoreWindow: false) }
    viewMode = mode; appCardService.isScanningAllowed = (mode == .spatial)
    syncCaptureTargets(); perimeterStage.syncStageLayout(forceRetile: mode == .stage)
    storage.saveSetting(key: "view_mode", value: mode.rawValue)
  }

  func setRibbonMaxColumns(_ cols: Int) {
    let clamped = max(1, min(3, cols)); guard ribbonMaxColumns != clamped else { return }
    ribbonMaxColumns = clamped
    commitRibbonChange(anchorId: ribbonAnchorEntityId ?? activeEntityId, currentCap: ribbonEffectiveColumns)
    storage.saveSetting(key: "ribbon_max_columns", value: clamped)
  }

  func reorderRibbonEntity(id: String, toIndex: Int) {
    let res = RibbonStrip.reorder(orderedIds: ribbonViewport().orderedIds, pinnedIds: ribbonPinnedIds, fromId: id, toIndex: toIndex)
    guard res.baseOrderIds != ribbonBaseOrderIds || res.pinnedIds != ribbonPinnedIds else { return }
    ribbonBaseOrderIds = res.baseOrderIds
    if res.pinnedIds != ribbonPinnedIds { ribbonPinnedIds = res.pinnedIds; storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds) }
    storage.saveSetting(key: "ribbon_base_order_ids", value: ribbonBaseOrderIds)
    ribbonAnchorEntityId = id; commitRibbonChange(anchorId: id)
  }

  func restoreAllBorrowedWindowsNow() {
    let count = tilingEngine.activeJournalCount
    guard count > 0 else { showToast("当前没有待归还的舞台窗口"); return }
    if viewMode == .stage {
      perimeterStage.deactivateIfNeeded(reactivateMainWindow: true, restoreWindows: true)
      viewMode = .spatial; syncCaptureTargets(); storage.saveSetting(key: "view_mode", value: ViewMode.spatial.rawValue)
    } else { tilingEngine.undockAndRestore(reactivateMacStage: true, restoreWindows: true) }
    showToast("已归还 \(count) 个外部窗口到原始位置与尺寸")
  }

  func setRibbonOffset(_ target: Int, focusEdge: Int = 0) {
    let cur = ribbonViewport()
    let stepped = RibbonStrip.viewport(allIds: ribbonWindowedEntities().map(\.id), pinnedIds: ribbonPinnedIds, cap: cur.cap, offset: target)
    let visScroll = Array(stepped.visibleIds.dropFirst(stepped.frozenCount))
    let anchor = (focusEdge < 0 ? visScroll.first : visScroll.last) ?? stepped.visibleIds.last
    ribbonAnchorEntityId = anchor
    let fitted = ribbonFittedLayout(offset: stepped.offset, currentCap: cur.cap, anchorId: anchor)
    let changed = ribbonOffset != fitted.viewport.offset || ribbonIds != fitted.viewport.visibleIds || ribbonEffectiveColumns != fitted.viewport.cap
    applyFittedRibbon(fitted)
    if !fitted.viewport.visibleIds.isEmpty, !fitted.viewport.visibleIds.contains(activeEntityId) {
      let next = anchor ?? fitted.viewport.visibleIds[0]; activeEntityId = next; recordEntityUse(next)
    }
    lastManualFocusSelectAt = Date()
    if changed {
      if viewMode == .stage {
        perimeterStage.markProgrammaticSwitch()
        perimeterStage.syncStageLayout(forceRetile: true, precomputedFit: fitted)
      }
      syncCaptureTargets()
    }
  }

  func scrollRibbon(delta: Int, silentAtEdge: Bool = false) {
    let cur = ribbonViewport(), next = RibbonStrip.step(in: cur, delta: delta)
    if next == cur.offset { if !silentAtEdge && cur.maxOffset > 0 { showToast(delta < 0 ? "已在连排最前排" : "已在连排最末尾") }; return }
    setRibbonOffset(next, focusEdge: delta)
  }

  func scrollRibbonToFront() { setRibbonOffset(0, focusEdge: -1) }

  func focusRibbonEntity(_ entityId: String) {
    // BUG-090: Optimistic <1ms active highlight before async AX tiling.
    activeEntityId = entityId; ribbonAnchorEntityId = entityId; lastManualFocusSelectAt = Date(); recordEntityUse(entityId)
    commitRibbonChange(anchorId: entityId)
  }

  // MARK: - Round 3 Single-Window Capability Reset, Single-Window Return & External Auto-Adoption (BUG-081, BUG-090)

  func capabilityBadge(for entity: StageEntity) -> String? {
    tilingEngine.capabilityBadge(for: entity)
  }

  func capabilityBadge(for entityId: String) -> String? {
    if let ent = entities.first(where: { $0.id == entityId }) { return tilingEngine.capabilityBadge(for: ent) }
    return tilingEngine.capabilityBadge(for: entityId)
  }

  func resetWindowCapabilities(for entity: StageEntity) {
    tilingEngine.resetCapabilities(for: entity.id, bundleId: entity.bundleId)
    showToast("已重置「\(entity.windowBadge ?? entity.name)」的窗口适配学习")
    if viewMode == .stage { perimeterStage.syncStageLayout(forceRetile: true) }
  }

  func resetCapability(for entityId: String) {
    if let ent = entities.first(where: { $0.id == entityId }) {
      resetWindowCapabilities(for: ent)
    } else {
      tilingEngine.resetCapabilities(for: entityId, bundleId: "")
      showToast("已重置窗口适配学习")
      if viewMode == .stage { perimeterStage.syncStageLayout(forceRetile: true) }
    }
  }

  @discardableResult
  func returnSingleBorrowedWindow(_ entityId: String) -> Bool {
    let label = entityLabel(entityId)
    guard tilingEngine.returnSingleWindow(entityId: entityId) else {
      showToast("「\(label)」当前没有已借出的原位记录")
      return false
    }
    showToast("已将「\(label)」归还到原始位置与尺寸")
    return true
  }

  @discardableResult
  func returnSingleWindow(_ entityId: String) -> Bool {
    returnSingleBorrowedWindow(entityId)
  }

  func adoptExternalEntity(_ entityId: String) {
    guard viewMode == .stage, perimeterStage.isActive else { return }
    guard entities.contains(where: { $0.id == entityId && $0.windowCount > 0 && $0.pid > 0 }) else { return }
    perimeterStage.markProgrammaticSwitch()
    focusRibbonEntity(entityId)
  }

  /// Handles a tiled stranger app destroying its initial login/splash window and opening its real main window (`BUG-101`).
  func handleTiledAppWindowReplacement(pid: pid_t, newWindowId: Int, newRect: CGRect) {
    guard viewMode == .stage, perimeterStage.isActive, pid > 0 else { return }
    let sysSvc = systemService
    Task { [weak self] in
      let apps = await Task.detached(priority: .userInitiated) { sysSvc.listRunningApps() }.value
      guard let self, self.viewMode == .stage, self.perimeterStage.isActive else { return }
      if self.runningApps != apps { self.runningApps = apps }
      self.recomputeEntities()
      let windowed = self.ribbonWindowedEntities()
      let target = windowed.first(where: { $0.windowId == newWindowId })
        ?? windowed.first(where: { $0.pid == Int(pid) && self.ribbonDisplayedIds.contains($0.id) })
        ?? windowed.first(where: { $0.pid == Int(pid) })
      if let ent = target {
        self.tilingEngine.invalidateWindowAndReconcileCapabilities(pid: pid, entityId: ent.id, bundleId: ent.bundleId, liveSize: newRect.size)
        self.perimeterStage.markProgrammaticSwitch()
        if !self.ribbonDisplayedIds.contains(ent.id) {
          self.focusRibbonEntity(ent.id)
        } else {
          self.perimeterStage.syncStageLayout(forceRetile: true)
        }
      } else {
        AXWindowGateway.invalidateCache(forPid: pid)
        self.perimeterStage.syncStageLayout(forceRetile: true)
      }
    }
  }

  func refreshAndAdoptForegroundApp(pid: pid_t, bundleId: String) {
    guard viewMode == .stage, perimeterStage.isActive, pid > 0 else { return }
    // BUG-098: Do not reset an already-running stepped cold-launch watcher for the same PID.
    if coldLaunchAdoptPid == pid, let existing = coldLaunchAdoptTask, !existing.isCancelled { return }
    coldLaunchAdoptTask?.cancel()
    coldLaunchAdoptPid = pid
    let sysSvc = systemService
    coldLaunchAdoptTask = Task { [weak self] in
      defer {
        Task { @MainActor [weak self] in
          if self?.coldLaunchAdoptPid == pid {
            self?.coldLaunchAdoptTask = nil
            self?.coldLaunchAdoptPid = 0
          }
        }
      }
      for delay in StageTiming.coldLaunchRetryDelaysSeconds {
        if delay > 0 {
          try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        guard !Task.isCancelled, let self, self.viewMode == .stage, self.perimeterStage.isActive else { return }
        let apps = await Task.detached(priority: .userInitiated) { sysSvc.listRunningApps() }.value
        guard !Task.isCancelled, self.viewMode == .stage, self.perimeterStage.isActive else { return }
        if self.runningApps != apps { self.runningApps = apps }
        self.recomputeEntities()
        let windowed = self.ribbonWindowedEntities()
        let match = windowed.first(where: { $0.pid == Int(pid) })
          ?? (!bundleId.isEmpty ? windowed.first(where: { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame }) : nil)
        if let target = match {
          let frontNow = NSWorkspace.shared.frontmostApplication
          let stillFront = frontNow?.processIdentifier == pid
            || (!bundleId.isEmpty && frontNow?.bundleIdentifier?.caseInsensitiveCompare(bundleId) == .orderedSame)
          guard stillFront else { return }
          if let bounds = target.windowBounds, let stageQ = self.perimeterStage.activeStageQuartzBounds {
            let r = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
            if !StageLayout.isForeignWindowInStage(windowRect: r, stageBounds: stageQ) { return }
          }
          self.perimeterStage.recordExternalAdoption(entityId: target.id)
          self.adoptExternalEntity(target.id)
          return
        }
        // If the launched process already terminated, stop retrying early.
        if NSRunningApplication(processIdentifier: pid)?.isTerminated == true { return }
      }
    }
  }

  private func entityLabel(_ id: String) -> String { entities.first(where: { $0.id == id }).map { $0.windowBadge ?? $0.name } ?? id }

  private func applyPinnedIds(_ next: [String], anchorId: String?, offset: Int? = nil, syncCapture: Bool = false) -> RibbonStrip.Viewport {
    ribbonPinnedIds = next; storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds)
    return commitRibbonChange(anchorId: anchorId, offset: offset, syncCapture: syncCapture).viewport
  }

  func togglePinRibbonEntity(_ id: String) {
    let res = RibbonStrip.togglePin(id, in: ribbonPinnedIds), label = entityLabel(id)
    let vp = applyPinnedIds(res.next, anchorId: res.pinned ? id : (ribbonAnchorEntityId ?? activeEntityId))
    showToast(res.pinned ? (vp.orderedIds.count > vp.cap && vp.pinnedCount >= vp.cap ? "已固定「\(label)」（\(vp.cap) 栏锁定前 \(vp.frozenCount) 列常驻，留 1 栏可滚动）" : "已锁定「\(label)」常驻左侧（滑动时不移走）") : "已取消固定「\(label)」")
  }

  func pinRibbonEntityToFront(_ id: String) {
    ribbonAnchorEntityId = id; activeEntityId = id
    _ = applyPinnedIds(RibbonStrip.pinToFirst(id, in: ribbonPinnedIds), anchorId: id, offset: 0)
    showToast("已将「\(entityLabel(id))」固定到第 1 位")
  }

  func togglePinToFrontRibbonEntity(_ id: String) {
    let res = RibbonStrip.togglePinToFirst(id, in: ribbonPinnedIds), label = entityLabel(id)
    activeEntityId = id
    if res.pinned {
      ribbonAnchorEntityId = id; recordEntityUse(id); lastManualFocusSelectAt = Date()
      let vp = applyPinnedIds(res.next, anchorId: id, offset: 0, syncCapture: true)
      showToast(vp.orderedIds.count > vp.cap && vp.pinnedCount >= vp.cap ? "已置顶「\(label)」到第 1 位（\(vp.cap) 栏常驻前 \(vp.frozenCount) 列，双击可取消）" : "已置顶「\(label)」到第 1 位（再次双击取消）")
    } else { _ = applyPinnedIds(res.next, anchorId: id, syncCapture: true); showToast("已取消置顶「\(label)」") }
  }

  func movePinnedRibbonEntity(_ id: String, delta: Int) {
    let updated = RibbonStrip.movePin(id, in: ribbonPinnedIds, delta: delta); guard updated != ribbonPinnedIds else { return }
    _ = applyPinnedIds(updated, anchorId: ribbonAnchorEntityId ?? activeEntityId)
  }

  func clearPinnedRibbonEntities() {
    guard !ribbonPinnedIds.isEmpty else { return }
    _ = applyPinnedIds([], anchorId: ribbonAnchorEntityId ?? activeEntityId); showToast("已清空连排前排固定")
  }

  private nonisolated static let keyCodeMap: [UInt16: StageShortcutAction] = [
    40: .toggleCommandPalette, 43: .toggleSettings, 18: .modeSpatial, 19: .modeStage1Col, 20: .modeStage2Col,
    21: .modeStage3Col, 2: .cycleTheme, 1: .toggleRightShelf, 123: .ribbonLeft, 124: .ribbonRight, 126: .ribbonFront,
  ]

  private nonisolated static func matchStageGlobalShortcut(_ event: NSEvent) -> StageShortcutAction? {
    event.modifierFlags.intersection([.control, .option, .command, .shift]) == [.control, .option] ? keyCodeMap[event.keyCode] : nil
  }

  @discardableResult
  func handleStageShortcut(_ action: StageShortcutAction, fromMenuCommand: Bool = false) -> Bool {
    guard Self.canExecuteShortcut(action, globalShortcutsEnabled: globalShortcutsEnabled, isStageActive: viewMode == .stage && perimeterStage.isActive,
                                  isOneColStage: viewMode == .stage && ribbonMaxColumns == 1, hasBlockingModal: hasBlockingModal, fromMenuCommand: fromMenuCommand) else { return false }
    switch action {
    case .toggleCommandPalette: let n = !commandPaletteOpen; setCommandPaletteOpen(n); if n { NSApp.activate(ignoringOtherApps: true) }
    case .toggleSettings: let n = !settingsOpen; setSettingsOpen(n); if n { NSApp.activate(ignoringOtherApps: true) }
    case .modeSpatial: setViewMode(.spatial); NSApp.activate(ignoringOtherApps: true)
    case .modeStage1Col: setRibbonMaxColumns(1); setViewMode(.stage)
    case .modeStage2Col: setRibbonMaxColumns(2); setViewMode(.stage)
    case .modeStage3Col: setRibbonMaxColumns(3); setViewMode(.stage)
    case .cycleTheme: cycleThemePreference()
    case .toggleRightShelf: toggleFocusRightShelf()
    case .ribbonLeft: scrollRibbon(delta: -1)
    case .ribbonRight: scrollRibbon(delta: 1)
    case .ribbonFront: scrollRibbonToFront()
    }
    return true
  }

  func installRibbonShortcutMonitors() {
    guard ribbonGlobalKeyMonitor == nil && ribbonLocalKeyMonitor == nil else { return }
    ribbonGlobalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
      if let a = Self.matchStageGlobalShortcut(e) { Task { @MainActor [weak self] in _ = self?.handleStageShortcut(a) } }
    }
    ribbonLocalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      guard let self, let a = Self.matchStageGlobalShortcut(e) else { return e }
      return self.handleStageShortcut(a) ? nil : e
    }
  }

  func removeRibbonShortcutMonitors() {
    if let m = ribbonGlobalKeyMonitor { NSEvent.removeMonitor(m); ribbonGlobalKeyMonitor = nil }
    if let m = ribbonLocalKeyMonitor { NSEvent.removeMonitor(m); ribbonLocalKeyMonitor = nil }
  }

  func explicitActivateEntityApp(_ e: StageEntity) { if e.pid > 0 { tilingEngine.allowExplicitExternalActivation(pid: e.pid) } else { systemService.activateApp(bundleId: e.bundleId) } }
  func resumeAfterWindowReopen() { appCardService.isScanningAllowed = (viewMode == .spatial); captureService.start(); syncCaptureTargets() }
  func zoomOrExitStage() { setViewMode(.spatial) }
  func openApplicationsFolderInFinder() { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true)) }

  private func exitStageAndPauseCapture() {
    perimeterStage.deactivateIfNeeded(reactivateMainWindow: false, restoreWindows: true)
    appCardService.isScanningAllowed = false; captureService.stop(); viewMode = .spatial
  }

  func closeStageWindow() {
    pendingDeminiaturizeMode = nil; exitStageAndPauseCapture()
    tilingEngine.mainMacStageWindow()?.orderOut(nil)
    storage.saveSetting(key: "view_mode", value: ViewMode.spatial.rawValue)
  }

  func minimizeStageWindow() {
    let saved = viewMode; exitStageAndPauseCapture()
    guard let win = tilingEngine.mainMacStageWindow() else { return }
    if saved == .stage { pendingDeminiaturizeMode = saved }
    installDeminiaturizeObserverIfNeeded(for: win)
    win.ignoresMouseEvents = false; win.level = .normal; win.alphaValue = 1; win.orderFront(nil); win.miniaturize(nil)
  }

  func openMacApplicationsLauncher() {
    for path in ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"] where FileManager.default.fileExists(atPath: path) {
      let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.addsToRecentItems = false
      NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: cfg) { [weak self] _, err in
        if err != nil { Task { @MainActor in self?.openApplicationsFolderInFinder() } }
      }
      return
    }
    openApplicationsFolderInFinder()
  }

  func setDockLauncherEnabled(_ enabled: Bool) {
    guard dockLauncherEnabled != enabled else { return }
    dockLauncherEnabled = enabled; storage.saveSetting(key: "dock_launcher_enabled", value: enabled)
    showToast(enabled ? "已在底栏启用程序坞启动区" : "已隐藏底栏程序坞启动区")
  }

  func setDockLauncherInlineCount(_ count: Int) {
    let c = max(0, min(10, count)); guard dockLauncherInlineCount != c else { return }
    dockLauncherInlineCount = c; storage.saveSetting(key: "dock_launcher_inline_count", value: c)
  }

  func refreshSystemDockStatus() { systemDockAutoHidden = SystemDockReader.isSystemDockAutoHidden() }

  func importAppsFromSystemDock(showFeedback: Bool = true) {
    Task.detached(priority: .utility) {
      let items = SystemDockReader.loadInstalledSystemDockApps(), autoHidden = SystemDockReader.isSystemDockAutoHidden()
      await MainActor.run { [weak self] in
        guard let self else { return }
        self.dockLauncherApps = items; self.systemDockAutoHidden = autoHidden; self.storage.saveSetting(key: "dock_launcher_apps", value: items)
        if showFeedback { self.showToast("已从系统程序坞导入 \(items.count) 个常用 App") }
      }
    }
  }

  func removeDockLauncherApp(id: String) {
    let updated = dockLauncherApps.filter { $0.id != id }; guard updated.count != dockLauncherApps.count else { return }
    dockLauncherApps = updated; storage.saveSetting(key: "dock_launcher_apps", value: updated)
  }

  func launchOrFocusDockApp(_ item: SystemDockAppItem) {
    let lowerBid = item.bundleId.lowercased()
    if let ent = entities.first(where: { (!lowerBid.isEmpty && $0.bundleId.lowercased() == lowerBid) || $0.appPath == item.appPath }), ent.windowCount > 0 {
      if viewMode == .stage { focusRibbonEntity(ent.id) } else { openSpatialPeek(ent.id) }; return
    }
    let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.addsToRecentItems = true
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: item.appPath), configuration: cfg) { [weak self] _, err in
      if let err { Task { @MainActor in self?.showToast("无法打开「\(item.name)」：\(err.localizedDescription)") } }
    }
    showToast("正在打开「\(item.name)」")
  }

  func openSystemDockSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") { NSWorkspace.shared.open(url) }
    showToast("请在「桌面与程序坞」中打开「自动隐藏和显示程序坞」")
  }

  func refreshAvailableDisplays() { let list = PerimeterStageController.currentDisplayDescriptors(); if availableDisplays != list { availableDisplays = list } }

  func preferredStageDisplayMatch() -> StageDisplayDescriptor? {
    StageLayout.matchPreferredDisplay(available: availableDisplays, preferredKey: stageDisplayPreferenceKey, preferredNameFallback: stageDisplayPreferenceName)
  }

  func setStageDisplayPreference(_ display: StageDisplayDescriptor?) {
    let k = display?.persistenceKey ?? "", n = display?.rawName ?? ""
    if stageDisplayPreferenceKey != k { stageDisplayPreferenceKey = k; storage.saveSetting(key: "stage_display_pref_key", value: k) }
    if stageDisplayPreferenceName != n { stageDisplayPreferenceName = n; storage.saveSetting(key: "stage_display_pref_name", value: n) }
    if viewMode == .stage { perimeterStage.relocateToPreferredScreen() }
    showToast(display.map { viewMode == .stage ? "舞台已切换到「\($0.name)」" : "舞台将在「\($0.name)」显示" } ?? "舞台屏幕：已设为跟随空间主窗")
  }

  func cycleStageDisplay() {
    refreshAvailableDisplays()
    guard availableDisplays.count >= 2 else { showToast("当前仅检测到 1 块显示器"); return }
    let curId = activeStageDisplayID ?? PerimeterStageController.displayID(for: tilingEngine.mainMacStageWindow()?.screen) ?? availableDisplays.first?.id
    guard let nextId = StageLayout.nextStageDisplayID(available: availableDisplays, currentDisplayID: curId),
          let target = availableDisplays.first(where: { $0.id == nextId }) else { return }
    setStageDisplayPreference(target)
  }
}
