import Cocoa
import Foundation
import SwiftUI

struct StageShortcutDescriptor: Identifiable, Equatable { let id, keys, label: String; let isGlobal: Bool }
enum StageShortcutAction: String, CaseIterable, Equatable { case toggleCommandPalette, toggleSettings, modeSpatial, modeStage1Col, modeStage2Col, modeStage3Col, cycleTheme, toggleRightShelf, ribbonLeft, ribbonRight, ribbonFront }

struct QuitTargetCandidate: Equatable, Sendable {
  let pid: pid_t
  let bundleId: String?
  let appPath: String?
  let processName: String?
  let localizedName: String?
  let isRegularApp: Bool
  let isTerminated: Bool
}

enum QuitResolution: Equatable, Sendable {
  case resolved(pid_t)
  case ambiguousMultipleInstances(Int)
  case rejected(String)
}

extension MissionStore {
  static let shortcutRegistry: [StageShortcutDescriptor] = [
    .init(id: "cmd-palette", keys: "⌘K / ⌃⌥K", label: "打开或关闭命令面板", isGlobal: true), .init(id: "cmd-settings", keys: "⌘, / ⌃⌥,", label: "打开或关闭快捷设置", isGlobal: true),
    .init(id: "mode-spatial", keys: "⌃⌥1", label: "切换到空间模式", isGlobal: true), .init(id: "mode-stage-1", keys: "⌃⌥2", label: "切换到舞台 1 栏聚焦", isGlobal: true),
    .init(id: "mode-stage-2", keys: "⌃⌥3", label: "切换到舞台 2 栏并排", isGlobal: true), .init(id: "mode-stage-3", keys: "⌃⌥4", label: "切换到舞台 3 栏并排", isGlobal: true),
    .init(id: "cycle-theme", keys: "⌃⌥D", label: "循环切换外观（跟随 / 白天 / 黑夜）", isGlobal: true), .init(id: "toggle-shelf", keys: "⌃⌥S", label: "展开或收起 1 栏右侧中转篮", isGlobal: true),
    .init(id: "ribbon-scroll", keys: "⌃⌥← / →", label: "向左 / 向右滚动舞台窗口条", isGlobal: true), .init(id: "ribbon-front", keys: "⌃⌥↑", label: "舞台窗口条回到最前排", isGlobal: true),
  ]
  nonisolated static func canExecuteShortcut(_ action: StageShortcutAction, globalShortcutsEnabled: Bool, isStageActive: Bool, isOneColStage: Bool, hasBlockingModal: Bool, fromMenuCommand: Bool = false) -> Bool {
    if !globalShortcutsEnabled { guard fromMenuCommand && (action == .toggleCommandPalette || action == .toggleSettings) else { return false } }
    if action == .toggleRightShelf { return isOneColStage }; return (action == .ribbonLeft || action == .ribbonRight || action == .ribbonFront) ? (isStageActive && !hasBlockingModal) : true
  }

  var unifiedWorkspaceMode: UnifiedWorkspaceMode { viewMode == .spatial ? .spatial : .stage(ribbonMaxColumns) }
  func selectUnifiedMode(_ mode: UnifiedWorkspaceMode) {
    switch mode {
    case .spatial: setViewMode(.spatial)
    case .stage(let cols):
      let c = max(1, min(3, cols)); if spatialPeekEntityId != nil { closeSpatialPeek(restoreWindow: false) }; pendingDeminiaturizeMode = nil
      if ribbonMaxColumns != c { ribbonMaxColumns = c; storage.saveSetting(key: "ribbon_max_columns", value: c) }
      if viewMode != .stage { viewMode = .stage; appCardService.isScanningAllowed = false; storage.saveSetting(key: "view_mode", value: ViewMode.stage.rawValue) }
      commitRibbonChange(anchorId: ribbonAnchorEntityId ?? activeEntityId, currentCap: c)
      syncFrontmostWindowCreatedWatcher()
    }
  }
  nonisolated static func canSafelyQuit(pid: pid_t, ownPid: pid_t = ProcessInfo.processInfo.processIdentifier) -> Bool { pid > 0 && pid != ownPid }
  nonisolated static func matchesQuitIdentity(entity: StageEntity, candidate: QuitTargetCandidate) -> Bool {
    let entBid = entity.bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasRealBid = !entBid.isEmpty && !entBid.lowercased().hasPrefix("unknown.")
    if hasRealBid {
      guard let cBid = candidate.bundleId, cBid.caseInsensitiveCompare(entBid) == .orderedSame else { return false }
      return true
    }
    if let ap = entity.appPath, !ap.isEmpty, let cap = candidate.appPath, !cap.isEmpty {
      return ap == cap
    }
    if let pn = entity.processName, !pn.isEmpty, let cpn = candidate.processName, !cpn.isEmpty {
      return pn.caseInsensitiveCompare(cpn) == .orderedSame
    }
    if let cn = candidate.localizedName, !cn.isEmpty {
      return cn.caseInsensitiveCompare(entity.name) == .orderedSame
    }
    return false
  }
  nonisolated static func resolveQuitTarget(
    entity: StageEntity,
    ownPid: pid_t = ProcessInfo.processInfo.processIdentifier,
    lookupByPid: (pid_t) -> QuitTargetCandidate?,
    lookupByBundleId: (String) -> [QuitTargetCandidate]
  ) -> QuitResolution {
    if entity.pid > 0 {
      let targetPid = pid_t(entity.pid)
      guard canSafelyQuit(pid: targetPid, ownPid: ownPid) else { return .rejected("受保护进程") }
      guard let cand = lookupByPid(targetPid), !cand.isTerminated else { return .rejected("进程已结束") }
      guard cand.isRegularApp else { return .rejected("非前台常规应用") }
      guard matchesQuitIdentity(entity: entity, candidate: cand) else { return .rejected("进程标识已变更") }
      return .resolved(targetPid)
    }
    let bid = entity.bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !bid.isEmpty, !bid.lowercased().hasPrefix("unknown.") else { return .rejected("缺少有效进程标识") }
    let matches = lookupByBundleId(bid).filter { canSafelyQuit(pid: $0.pid, ownPid: ownPid) && !$0.isTerminated && $0.isRegularApp && matchesQuitIdentity(entity: entity, candidate: $0) }
    if matches.count == 1 { return .resolved(matches[0].pid) }
    if matches.count > 1 { return .ambiguousMultipleInstances(matches.count) }
    return .rejected("进程未运行")
  }
  private nonisolated static func quitCandidate(from app: NSRunningApplication) -> QuitTargetCandidate {
    QuitTargetCandidate(pid: app.processIdentifier, bundleId: app.bundleIdentifier, appPath: app.bundleURL?.path, processName: app.executableURL?.lastPathComponent, localizedName: app.localizedName, isRegularApp: app.activationPolicy == .regular, isTerminated: app.isTerminated)
  }
  func sameProcessWindowCount(for entity: StageEntity) -> Int {
    if entity.pid > 0 {
      let matched = entities.filter { $0.pid == entity.pid && $0.windowCount > 0 }
      if !matched.isEmpty { return max(matched.count, matched.map(\.windowCount).max() ?? matched.count) }
    }
    return max(0, entity.windowCount)
  }
  func quitEntityApp(_ entity: StageEntity) {
    let resolution = Self.resolveQuitTarget(
      entity: entity,
      lookupByPid: { NSRunningApplication(processIdentifier: $0).map(Self.quitCandidate) },
      lookupByBundleId: { NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(Self.quitCandidate) }
    )
    let pid: pid_t
    switch resolution {
    case .resolved(let p): pid = p
    case .ambiguousMultipleInstances(let n):
      showToast("检测到 \(n) 个「\(entity.name)」实例，请刷新后指定具体窗口再退出"); return
    case .rejected(let reason):
      showToast("无法安全退出 \(entity.name)（\(reason)）"); return
    }
    guard let target = NSRunningApplication(processIdentifier: pid) else { return }
    let ok = target.terminate()
    if target.isTerminated {
      _ = tilingEngine.releaseBorrowedWindowForQuit(entityId: entity.id, pid: pid)
      if spatialPeekEntityId == entity.id { closeSpatialPeek(restoreWindow: false) }
    }
    showToast(ok ? "已请求退出 \(entity.name)" : "未能退出 \(entity.name)（进程可能已结束）")
    Task { [weak self] in
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard let self, !self.hasShutDown else { return }
      await self.refreshEntities()
      if self.viewMode == .stage && self.isPerimeterStageActive { self.perimeterStage.syncStageLayout(forceRetile: true) }
    }
  }

  private func windowedEntityMap() -> (ordered: [StageEntity], byId: [String: StageEntity]) {
    let now = ProcessInfo.processInfo.systemUptime, hasRes = !tilingEngine.slotReservations.isEmpty
    let alive = entities.compactMap { latestWindow(for: $0) }.filter { e in
      (e.windowCount > 0 && e.pid > 0) || (hasRes && (e.isRunning || e.pid > 0) && tilingEngine.isSlotReserved(entityId: e.id, bundleId: e.bundleId, pid: pid_t(e.pid), now: now))
    }
    let byId = Dictionary(alive.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return (RibbonStrip.reconcileBaseOrder(existing: ribbonBaseOrderIds, aliveIds: alive.map(\.id)).compactMap { byId[$0] }, byId)
  }
  func ribbonWindowedEntities() -> [StageEntity] { windowedEntityMap().ordered }
  func ribbonVisibleEntities() -> [StageEntity] { let byId = windowedEntityMap().byId; return ribbonViewport().visibleIds.compactMap { byId[$0] } }
  func ribbonViewport(offset overrideOffset: Int? = nil) -> RibbonStrip.Viewport {
    let desired = max(1, min(3, ribbonMaxColumns)), cap = (viewMode == .stage && isPerimeterStageActive) ? max(1, min(desired, ribbonEffectiveColumns)) : desired, off = overrideOffset ?? ribbonOffset, allIds = windowedEntityMap().ordered.filter { viewMode != .stage || !tilingEngine.wasReturned($0) }.map(\.id)
    if overrideOffset == nil {
      let key = "\(cap)|\(off)|\(ribbonPinnedIds.joined(separator: ","))|\(allIds.joined(separator: ","))"; if key == cachedRibbonViewportKey, let c = cachedRibbonViewport { return c }
      let vp = RibbonStrip.viewport(allIds: allIds, pinnedIds: ribbonPinnedIds, cap: cap, offset: off); cachedRibbonViewportKey = key; cachedRibbonViewport = vp; return vp
    }
    return RibbonStrip.viewport(allIds: allIds, pinnedIds: ribbonPinnedIds, cap: cap, offset: off)
  }
  func ribbonFittedLayout(slot: CGRect? = nil, offset: Int? = nil, currentCap: Int? = nil, anchorId: String? = nil) -> RibbonStrip.FittedViewport {
    let (win, byId) = windowedEntityMap()
    return RibbonStrip.fitViewport(allIds: win.filter { !tilingEngine.wasReturned($0) }.map(\.id), pinnedIds: ribbonPinnedIds, desiredCap: max(1, min(3, ribbonMaxColumns)), currentCap: currentCap, offset: offset ?? ribbonOffset, anchorId: anchorId, slot: slot ?? perimeterStage.lastRibbonSlotRect, minWidthForId: { [weak self] id in guard let self, let e = byId[id] else { return 0 }; return self.tilingEngine.knownMinWidth(for: e) })
  }
  private func applyFittedRibbon(_ f: RibbonStrip.FittedViewport) { if ribbonEffectiveColumns != f.viewport.cap { ribbonEffectiveColumns = f.viewport.cap }; if ribbonOffset != f.viewport.offset { ribbonOffset = f.viewport.offset }; if ribbonIds != f.viewport.visibleIds { ribbonIds = f.viewport.visibleIds } }
  @discardableResult private func commitRibbonChange(anchorId: String?, offset: Int? = nil, currentCap: Int? = nil, syncCapture: Bool = true) -> RibbonStrip.FittedViewport {
    let fitted = ribbonFittedLayout(offset: offset, currentCap: currentCap ?? max(1, min(ribbonMaxColumns, ribbonEffectiveColumns)), anchorId: anchorId); applyFittedRibbon(fitted)
    if viewMode == .stage { perimeterStage.markProgrammaticSwitch(); perimeterStage.syncStageLayout(forceRetile: true, precomputedFit: fitted) }; if syncCapture { syncCaptureTargets() }; return fitted
  }
  func ribbonDisplaySnapshot() -> (viewport: RibbonStrip.Viewport, ordered: [StageEntity]) {
    let (win, byId) = windowedEntityMap(), vp = ribbonViewport()
    // Keep the detached icon clickable but don't allocate it a column or a swipe step.
    let all = win.count == vp.orderedIds.count ? vp.orderedIds :
      RibbonStrip.viewport(allIds:win.map(\.id), pinnedIds:ribbonPinnedIds, cap:vp.cap, offset:0).orderedIds
    let fresh = all.compactMap { byId[$0] }, key = all.joined(separator: ",") + "#\(win.count)"
    if key != cachedRibbonOrderedKey || !fresh.elementsEqual(cachedRibbonOrdered, by: { $0.isVisuallyEquivalent(to: $1) }) { cachedRibbonOrderedKey = key; cachedRibbonOrdered = fresh }
    return (vp, cachedRibbonOrdered)
  }
  func ribbonOrderedEntities() -> [StageEntity] { ribbonDisplaySnapshot().ordered }
  func isStageWindowDetached(_ entity: StageEntity) -> Bool {
    tilingEngine.manualReturns.contains(entity.id, pid:entity.pid, window:entity.windowId)
  }

  func selectStageWindow(_ id: String) {
    guard let entity = entities.first(where: { $0.id == id }), let live = latestWindow(for:entity),
          let wid = live.windowId, live.pid > 0, wid > 0 else { return }
    let key = StageWindowKey(pid: live.pid, window: wid)
    if tilingEngine.manualReturns.contains(key) { objectWillChange.send() }
    tilingEngine.allowReborrow(id, key:key)
  }

  func detachStageWindow(_ id: String, at point: CGPoint) {
    guard viewMode == .stage, isPerimeterStageActive, !hasBlockingModal,
          let entity = entities.first(where: { $0.id == id }), let live = latestWindow(for:entity),
          !isStageWindowDetached(live), let wid = live.windowId,
          let stage = perimeterStage.activeStageQuartzBounds,
          let primaryHeight = NSScreen.screens.first?.frame.height else { return }
    let key = StageWindowKey(pid:live.pid, window:wid)
    let screens = NSScreen.screens.map { screen -> CGRect in
      let v = screen.visibleFrame
      return CGRect(x:v.minX, y:primaryHeight-v.maxY, width:v.width, height:v.height)
    }
    let target = StageHandoff.destination(stage:stage, screens:screens,
      drop:CGPoint(x:point.x, y:primaryHeight-point.y))
    let label = live.windowBadge ?? live.name
    let accepted = tilingEngine.detachWindow(live, to:target) { [weak self] ok in
      guard let self, self.isPerimeterStageActive, self.tilingEngine.manualReturns.contains(key) else { return }
      if target == nil { self.perimeterStage.placeBehindStage(key) }
      let message = target == nil ? "已移到舞台后方，点底栏可重新接管" : "已移到另一屏，拖回舞台可重新接管"
      self.showToast(ok ? "「\(label)」\(message)" : "已停止接管「\(label)」，未确认窗口位置，点底栏可重接")
    }
    guard accepted else { showToast("暂时无法释放，请检查窗口和辅助功能权限"); return }
    objectWillChange.send()
    let vp = ribbonViewport()
    let next = ribbonDisplayedIds.first { $0 != id && vp.orderedIds.contains($0) }
    if activeEntityId == id { activeEntityId = next ?? vp.visibleIds.first ?? "" }
    if ribbonAnchorEntityId == id { ribbonAnchorEntityId = nil }
    commitRibbonChange(anchorId:ribbonAnchorEntityId ?? activeEntityId)
  }

  func switchStageWindow(_ direction: Int) {
    guard let id = StageHandoff.neighbor(of:activeEntityId, in:ribbonViewport().orderedIds, direction:direction) else { return }
    focusRibbonEntity(id, explicit:false)
  }

  func selectEntity(_ id: String) {
    selectStageWindow(id)
    if activeEntityId != id { activeEntityId = id }
    recordEntityUse(id)
    if viewMode == .stage { lastManualFocusSelectAt = Date(); ribbonAnchorEntityId = id; perimeterStage.markProgrammaticSwitch(); let fitted = ribbonFittedLayout(currentCap: max(1, min(ribbonMaxColumns, ribbonEffectiveColumns)), anchorId: id); applyFittedRibbon(fitted); bringToFront(id); perimeterStage.syncStageLayout(forceRetile: true, precomputedFit: fitted) }
    else { bringToFront(id) }; syncCaptureTargets()
  }
  func enterStageAndFocus(_ entityId: String, columns: Int) {
    selectStageWindow(entityId)
    let c = max(1, min(3, columns))
    if spatialPeekEntityId != nil { closeSpatialPeek(restoreWindow: false) }
    pendingDeminiaturizeMode = nil
    recordEntityUse(entityId)
    if activeEntityId != entityId { activeEntityId = entityId }
    ribbonAnchorEntityId = entityId
    lastManualFocusSelectAt = Date()
    bringToFront(entityId)
    if ribbonMaxColumns != c { ribbonMaxColumns = c; storage.saveSetting(key: "ribbon_max_columns", value: c) }
    if viewMode != .stage { viewMode = .stage; appCardService.isScanningAllowed = false; storage.saveSetting(key: "view_mode", value: ViewMode.stage.rawValue) }
    commitRibbonChange(anchorId: entityId, currentCap: c)
    syncFrontmostWindowCreatedWatcher()
  }
  func enterTrueWindowStage(_ entityId: String) { enterStageAndFocus(entityId, columns: 1) }
  func syncPerimeterIfActive() { if viewMode == .stage { perimeterStage.syncStageLayout(forceRetile: false) }; syncFrontmostWindowCreatedWatcher() }
  func toggleFocusRightShelf() { focusRightShelfOpen.toggle() }
  func focusOrderedEntities(freezeOrder: Bool) -> [StageEntity] {
    let byId = Dictionary(entities.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    if freezeOrder && !frozenFocusOrderIds.isEmpty { let s = Set(frozenFocusOrderIds); return frozenFocusOrderIds.compactMap { byId[$0] } + entities.filter { !s.contains($0.id) } }
    let ids = FocusRailOrder.order(entities.map { FocusRailCandidate(id: $0.id, name: $0.name, isActive: $0.isActive, isStreaming: $0.isStreaming, unreadCount: $0.unreadCount, isRunning: $0.isRunning, hasWindow: $0.windowCount > 0, lastActiveAt: $0.lastActiveAt) }, usage: focusUsage, now: Date().timeIntervalSince1970)
    frozenFocusOrderIds = ids; lastFocusOrderRefreshAt = Date(); return ids.compactMap { byId[$0] }
  }
  nonisolated static let focusUsageDefaultsKey = "macstage.focusUsage"
  nonisolated static func sanitizeFocusUsage(_ raw: [String: FocusUsageStat], aliveIds: Set<String>? = nil, now: Double = Date().timeIntervalSince1970) -> [String: FocusUsageStat] {
    let filtered = raw.filter { k, v in
      guard v.score.isFinite, v.last.isFinite, v.score > 0 else { return false }
      if Self.isEphemeralEntityId(k) { return aliveIds?.contains(k) ?? false }
      return true
    }
    return FocusRailOrder.pruned(filtered, now: now)
  }
  static func loadFocusUsage() -> [String: FocusUsageStat] {
    let raw = UserDefaults.standard.data(forKey: focusUsageDefaultsKey).flatMap { try? JSONDecoder().decode([String: FocusUsageStat].self, from: $0) } ?? [:]
    return sanitizeFocusUsage(raw, aliveIds: nil)
  }
  func recordEntityUse(_ id: String) {
    let now = Date().timeIntervalSince1970
    let aliveIds = Set(entities.map(\.id))
    let stableKey: String
    if let ent = entities.first(where: { $0.id == id }), !Self.isEphemeralEntityId(ent.baseId) {
      stableKey = ent.baseId
    } else if Self.isEphemeralEntityId(id) {
      if let hashIdx = id.firstIndex(of: "#") { stableKey = String(id[..<hashIdx]) } else { stableKey = "" }
    } else {
      stableKey = id
    }
    if !stableKey.isEmpty && !Self.isEphemeralEntityId(stableKey) {
      focusUsage[stableKey] = FocusRailOrder.bump(focusUsage[stableKey], now: now)
    }
    if id != stableKey && !Self.isEphemeralEntityId(id) {
      focusUsage[id] = FocusRailOrder.bump(focusUsage[id], now: now)
    }
    focusUsage = Self.sanitizeFocusUsage(focusUsage, aliveIds: aliveIds, now: now)
    let snap = focusUsage, key = Self.focusUsageDefaultsKey; focusUsageSaveTask?.cancel()
    focusUsageSaveTask = Task.detached(priority: .utility) {
      try? await Task.sleep(nanoseconds: UInt64(StageTiming.focusUsageSaveDebounceSeconds * 1_000_000_000))
      if !Task.isCancelled, let d = try? JSONEncoder().encode(snap) { UserDefaults.standard.set(d, forKey: key) }
    }
  }
  func setWindowAlias(_ entityId: String, alias: String) { let t = alias.trimmingCharacters(in: .whitespacesAndNewlines); windowAliases[entityId] = t.isEmpty ? nil : t; recomputeEntities(); storage.saveSetting(key: "window_aliases", value: windowAliases); showToast(t.isEmpty ? "已清除窗口备注名" : "已标注窗口名：\(t)") }
  func setViewMode(_ mode: ViewMode) { guard viewMode != mode else { return }; pendingDeminiaturizeMode = nil; if mode != .spatial { closeSpatialPeek(restoreWindow: false) }; viewMode = mode; appCardService.isScanningAllowed = (mode == .spatial); syncCaptureTargets(); if mode == .stage || isPerimeterStageActive { perimeterStage.syncStageLayout(forceRetile: mode == .stage) }; syncFrontmostWindowCreatedWatcher(); storage.saveSetting(key: "view_mode", value: mode.rawValue) }
  func setRibbonMaxColumns(_ cols: Int) { let c = max(1, min(3, cols)); if viewMode != .stage { selectUnifiedMode(.stage(c)); return }; guard ribbonMaxColumns != c else { return }; ribbonMaxColumns = c; commitRibbonChange(anchorId: ribbonAnchorEntityId ?? activeEntityId, currentCap: ribbonEffectiveColumns); storage.saveSetting(key: "ribbon_max_columns", value: c) }
  func reorderRibbonEntity(id: String, toIndex: Int) { let r = RibbonStrip.reorder(orderedIds: ribbonOrderedEntities().map(\.id), pinnedIds: ribbonPinnedIds, fromId: id, toIndex: toIndex); guard r.baseOrderIds != ribbonBaseOrderIds || r.pinnedIds != ribbonPinnedIds else { return }; ribbonBaseOrderIds = r.baseOrderIds; if r.pinnedIds != ribbonPinnedIds { ribbonPinnedIds = r.pinnedIds; storage.saveSetting(key: "ribbon_pinned_ids", value: ribbonPinnedIds) }; storage.saveSetting(key: "ribbon_base_order_ids", value: ribbonBaseOrderIds); ribbonAnchorEntityId = id; commitRibbonChange(anchorId: id) }
  func restoreAllBorrowedWindowsNow() {
    let n = tilingEngine.activeJournalCount; guard n > 0 else { showToast("当前没有待归还的舞台窗口"); return }
    if viewMode == .stage { perimeterStage.deactivateIfNeeded(reactivateMainWindow: true, restoreWindows: true); viewMode = .spatial; syncCaptureTargets(); storage.saveSetting(key: "view_mode", value: ViewMode.spatial.rawValue) } else { tilingEngine.undockAndRestore(reactivateMacStage: true, restoreWindows: true) }
    showToast("已归还 \(n) 个外部窗口到原始位置与尺寸")
  }
  func setRibbonOffset(_ target: Int, focusEdge: Int = 0) {
    let cur = ribbonViewport(), stepped = RibbonStrip.viewport(allIds: cur.orderedIds, pinnedIds: ribbonPinnedIds, cap: cur.cap, offset: target)
    let visScroll = Array(stepped.visibleIds.dropFirst(stepped.frozenCount)), anchor = (focusEdge < 0 ? visScroll.first : visScroll.last) ?? stepped.visibleIds.last
    ribbonAnchorEntityId = anchor; let fitted = ribbonFittedLayout(offset: stepped.offset, currentCap: cur.cap, anchorId: anchor)
    let changed = ribbonOffset != fitted.viewport.offset || ribbonIds != fitted.viewport.visibleIds || ribbonEffectiveColumns != fitted.viewport.cap; applyFittedRibbon(fitted)
    if !fitted.viewport.visibleIds.isEmpty, !fitted.viewport.visibleIds.contains(activeEntityId) { let next = anchor.flatMap { fitted.viewport.visibleIds.contains($0) ? $0 : nil } ?? fitted.viewport.visibleIds[0]; if activeEntityId != next { activeEntityId = next }; recordEntityUse(next) }
    lastManualFocusSelectAt = Date(); if changed { if viewMode == .stage { perimeterStage.markProgrammaticSwitch(); perimeterStage.syncStageLayout(forceRetile: true, precomputedFit: fitted) }; syncCaptureTargets() }
  }
  func scrollRibbon(delta: Int, silentAtEdge: Bool = false) { let cur = ribbonViewport(), next = RibbonStrip.step(in: cur, delta: delta); if next == cur.offset { if !silentAtEdge && cur.maxOffset > 0 { showToast(delta < 0 ? "已在连排最前排" : "已在连排最末尾") }; return }; setRibbonOffset(next, focusEdge: delta) }
  func scrollRibbonToFront() { setRibbonOffset(0, focusEdge: -1) }
  func focusRibbonEntity(_ entityId: String) { focusRibbonEntity(entityId, explicit:true) }

  private func focusRibbonEntity(_ entityId: String, explicit: Bool) {
    if explicit { selectStageWindow(entityId) }
    if activeEntityId != entityId { activeEntityId = entityId }
    ribbonAnchorEntityId = entityId
    lastManualFocusSelectAt = Date()
    recordEntityUse(entityId)
    commitRibbonChange(anchorId: entityId)
  }
  func capabilityBadge(for entity: StageEntity) -> String? { tilingEngine.capabilityBadge(for: entity) }
  func capabilityBadge(for entityId: String) -> String? { tilingEngine.capabilities(for: entityId, bundleId: entities.first { $0.id == entityId }?.bundleId ?? "").constraintBadgeText }
  func resetWindowCapabilities(for entity: StageEntity) { resetCapability(for: entity.id, bundleId: entity.bundleId, label: entity.windowBadge ?? entity.name) }
  func resetCapability(for entityId: String, bundleId: String? = nil, label: String? = nil) {
    let e = entities.first { $0.id == entityId }, bid = bundleId ?? e?.bundleId ?? "", name = label ?? e.map { $0.windowBadge ?? $0.name }
    tilingEngine.resetCapabilities(for: entityId, bundleId: bid); showToast(name.map { "已重置「\($0)」的窗口适配学习" } ?? "已重置窗口适配学习"); if viewMode == .stage { perimeterStage.syncStageLayout(forceRetile: true) }
  }
  @discardableResult func returnSingleBorrowedWindow(_ entityId: String) -> Bool {
    let label = entityLabel(entityId)
    let queued = tilingEngine.returnSingleWindow(entityId: entityId) { [weak self] in
      self?.showToast("「\(label)」归还失败，已保留原位记录，可重试")
    }
    if queued && viewMode == .stage { perimeterStage.syncStageLayout(forceRetile: true) }
    showToast(queued ? "已请求归还「\(label)」" : "「\(label)」当前没有已借出的原位记录")
    return queued
  }
  // Passive OS activation must not clear an exclusion or reopen a minimized window.
  func adoptExternalEntity(_ entityId: String) {
    guard viewMode == .stage, isPerimeterStageActive,
          let e = entities.first(where: { $0.id == entityId }), let live = latestWindow(for:e),
          live.windowCount > 0, live.pid > 0, !tilingEngine.wasReturned(live) else { return }
    perimeterStage.markProgrammaticSwitch()
    focusRibbonEntity(entityId, explicit:false)
  }

  nonisolated static func compactColdLaunchDelays(_ raw: [TimeInterval], maxSteps: Int = 5, maxTotalSeconds: TimeInterval = 2.4) -> [TimeInterval] {
    let capSteps = max(1, maxSteps)
    let capTotal: TimeInterval = (maxTotalSeconds.isFinite && maxTotalSeconds >= 0) ? maxTotalSeconds : 2.4
    let sortedValid = raw.filter { $0.isFinite && $0 >= 0 }.sorted()
    var out: [TimeInterval] = [], total: TimeInterval = 0
    for d in sortedValid {
      if out.count >= capSteps { break }
      if let last = out.last, abs(d - last) < 1e-6 { continue }
      let nextTotal = total + d
      guard nextTotal.isFinite && nextTotal <= capTotal else { break }
      out.append(d); total = nextTotal
    }
    return out.isEmpty ? [0.0] : out
  }

  func handleTiledAppWindowReplacement(pid: pid_t, newWindowId: Int, newRect: CGRect) {
    guard viewMode == .stage, isPerimeterStageActive, pid > 0 else { return }
    let curEnt = entities.first(where: { $0.pid == Int(pid) && ribbonDisplayedIds.contains($0.id) }) ?? entities.first(where: { $0.pid == Int(pid) })
    let slotIdx = curEnt.flatMap { ribbonDisplayedIds.firstIndex(of: $0.id) } ?? 0
    _ = tilingEngine.reserveSlot(entityId: curEnt?.id, bundleId: curEnt?.bundleId ?? "", pid: pid, slotIndex: slotIdx)
    windowReplacementTask?.cancel()
    windowReplacementTask = Task { [weak self] in
      guard let self, !self.hasShutDown else { return }; await self.refreshEntities(); guard !Task.isCancelled, !self.hasShutDown, self.viewMode == .stage, self.isPerimeterStageActive else { return }; let win = self.ribbonWindowedEntities().filter { !self.tilingEngine.wasReturned($0) }
      if let e = win.first(where: { $0.windowId == newWindowId }) ?? win.first(where: { $0.pid == Int(pid) && self.ribbonDisplayedIds.contains($0.id) }) ?? win.first(where: { $0.pid == Int(pid) }) {
        if newWindowId > 0 { _ = self.tilingEngine.bindSlotReservation(entityId: e.id, bundleId: e.bundleId, pid: pid, windowId: newWindowId) }
        self.tilingEngine.invalidateWindowAndReconcileCapabilities(pid: pid, entityId: e.id, bundleId: e.bundleId, liveSize: newRect.size); self.perimeterStage.markProgrammaticSwitch()
        if !self.ribbonDisplayedIds.contains(e.id) { self.focusRibbonEntity(e.id, explicit:false) } else { self.perimeterStage.syncStageLayout(forceRetile: true) }
      } else { AXWindowGateway.invalidateCache(forPid: pid); self.perimeterStage.syncStageLayout(forceRetile: true) }
    }
  }
  func refreshAndAdoptForegroundApp(pid: pid_t, bundleId: String) {
    guard viewMode == .stage, isPerimeterStageActive, pid > 0 else { return }
    if coldLaunchAdoptPid == pid, let ex = coldLaunchAdoptTask, !ex.isCancelled { return }
    if case .deferUntil = coldLaunchCoalescer.submit(pid, now: ProcessInfo.processInfo.systemUptime), coldLaunchAdoptPid == pid { return }
    coldLaunchAdoptTask?.cancel(); coldLaunchAdoptPid = pid
    let slotIdx = min(max(0, ribbonMaxColumns - 1), ribbonDisplayedIds.count)
    _ = tilingEngine.reserveSlot(entityId: nil, bundleId: bundleId, pid: pid, slotIndex: slotIdx)
    let schedule = Self.compactColdLaunchDelays(StageTiming.coldLaunchRetryDelaysSeconds)
    coldLaunchAdoptTask = Task { [weak self] in
      var adopted = false
      defer {
        if let self, !self.hasShutDown {
          if !adopted { _ = self.tilingEngine.releaseSlotReservation(entityId: nil, bundleId: "", pid: pid) }
          if self.coldLaunchAdoptPid == pid { self.coldLaunchAdoptTask = nil; self.coldLaunchAdoptPid = 0 }
        }
      }
      for (stepIdx, delay) in schedule.enumerated() {
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        guard !Task.isCancelled, let self, !self.hasShutDown, self.viewMode == .stage, self.isPerimeterStageActive else { return }
        if NSRunningApplication(processIdentifier: pid)?.isTerminated == true { return }
        let isFinalStep = (stepIdx == schedule.count - 1)
        if stepIdx > 0 && !isFinalStep {
          let snaps = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true)
          let hasLiveWin = snaps.contains { $0.pid == pid && $0.alpha > 0.01 && StageLayout.isManageableWindowSize(width: $0.bounds.width, height: $0.bounds.height) }
          if !hasLiveWin { continue }
        }
        await self.refreshEntities(); guard !Task.isCancelled, !self.hasShutDown, self.viewMode == .stage, self.isPerimeterStageActive else { return }
        let win = self.ribbonWindowedEntities()
        let pidMatch = win.first(where: { $0.pid == Int(pid) && $0.windowCount > 0 })
        let singleBundleFallback: StageEntity? = (pidMatch == nil && !bundleId.isEmpty && NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).count == 1)
          ? win.first(where: { $0.bundleId.caseInsensitiveCompare(bundleId) == .orderedSame && $0.windowCount > 0 }) : nil
        if let t = pidMatch ?? singleBundleFallback {
          let f = NSWorkspace.shared.frontmostApplication
          guard f?.processIdentifier == pid || (singleBundleFallback != nil && !bundleId.isEmpty && f?.bundleIdentifier?.caseInsensitiveCompare(bundleId) == .orderedSame) else { return }
          if let b = t.windowBounds, let sq = self.perimeterStage.activeStageQuartzBounds, !StageLayout.isForeignWindowInStage(windowRect: CGRect(x: b.x, y: b.y, width: b.width, height: b.height), stageBounds: sq) { return }
          if let wid = t.windowId, wid > 0 { _ = self.tilingEngine.bindSlotReservation(entityId: t.id, bundleId: t.bundleId, pid: pid, windowId: wid) }
          adopted = true; self.perimeterStage.recordExternalAdoption(entityId: t.id); self.adoptExternalEntity(t.id); return
        }
      }
    }
  }

  private func entityLabel(_ id: String) -> String { entities.first { $0.id == id }.map { $0.windowBadge ?? $0.name } ?? id }
  private func applyPinnedIds(_ next: [String], anchorId: String?, offset: Int? = nil, syncCapture: Bool = false) -> RibbonStrip.Viewport { ribbonPinnedIds = next; storage.saveSetting(key: "ribbon_pinned_ids", value: next); return commitRibbonChange(anchorId: anchorId, offset: offset, syncCapture: syncCapture).viewport }
  private func pinCapSuffix(_ vp: RibbonStrip.Viewport, front: Bool) -> String { vp.orderedIds.count > vp.cap && vp.pinnedCount >= vp.cap ? "（\(vp.cap) 栏\(front ? "常驻前 \(vp.frozenCount) 列，双击可取消" : "锁定前 \(vp.frozenCount) 列常驻，留 1 栏可滚动")）" : (front ? "（再次双击取消）" : "常驻左侧（滑动时不移走）") }
  func togglePinRibbonEntity(_ id: String) { let r = RibbonStrip.togglePin(id, in: ribbonPinnedIds), l = entityLabel(id), vp = applyPinnedIds(r.next, anchorId: r.pinned ? id : (ribbonAnchorEntityId ?? activeEntityId)); showToast(r.pinned ? "已固定「\(l)」\(pinCapSuffix(vp, front: false))" : "已取消固定「\(l)」") }
  func pinRibbonEntityToFront(_ id: String) { ribbonAnchorEntityId = id; if activeEntityId != id { activeEntityId = id }; _ = applyPinnedIds(RibbonStrip.pinToFirst(id, in: ribbonPinnedIds), anchorId: id, offset: 0); showToast("已将「\(entityLabel(id))」固定到第 1 位") }
  func togglePinToFrontRibbonEntity(_ id: String) {
    let r = RibbonStrip.togglePinToFirst(id, in: ribbonPinnedIds), l = entityLabel(id); if activeEntityId != id { activeEntityId = id }
    if r.pinned { ribbonAnchorEntityId = id; recordEntityUse(id); lastManualFocusSelectAt = Date(); let vp = applyPinnedIds(r.next, anchorId: id, offset: 0, syncCapture: true); showToast("已置顶「\(l)」到第 1 位\(pinCapSuffix(vp, front: true))") } else { _ = applyPinnedIds(r.next, anchorId: id, syncCapture: true); showToast("已取消置顶「\(l)」") }
  }
  func clearPinnedRibbonEntities() { guard !ribbonPinnedIds.isEmpty else { return }; _ = applyPinnedIds([], anchorId: ribbonAnchorEntityId ?? activeEntityId); showToast("已清空连排前排固定") }

  private nonisolated static let keyCodeMap: [UInt16: StageShortcutAction] = [40: .toggleCommandPalette, 43: .toggleSettings, 18: .modeSpatial, 19: .modeStage1Col, 20: .modeStage2Col, 21: .modeStage3Col, 2: .cycleTheme, 1: .toggleRightShelf, 123: .ribbonLeft, 124: .ribbonRight, 126: .ribbonFront]
  private nonisolated static func matchShortcut(_ e: NSEvent) -> StageShortcutAction? { e.modifierFlags.intersection([.control, .option, .command, .shift]) == [.control, .option] ? keyCodeMap[e.keyCode] : nil }
  @discardableResult func handleStageShortcut(_ action: StageShortcutAction, fromMenuCommand: Bool = false) -> Bool {
    guard !hasShutDown else { return false }
    guard Self.canExecuteShortcut(action, globalShortcutsEnabled: globalShortcutsEnabled, isStageActive: viewMode == .stage && isPerimeterStageActive, isOneColStage: viewMode == .stage && ribbonMaxColumns == 1, hasBlockingModal: hasBlockingModal, fromMenuCommand: fromMenuCommand) else { return false }
    switch action {
    case .toggleCommandPalette: let n = !commandPaletteOpen; setCommandPaletteOpen(n); if n { NSApp.activate(ignoringOtherApps: true) }
    case .toggleSettings: let n = !settingsOpen; setSettingsOpen(n); if n { NSApp.activate(ignoringOtherApps: true) }
    case .modeSpatial: selectUnifiedMode(.spatial); NSApp.activate(ignoringOtherApps: true)
    case .modeStage1Col: selectUnifiedMode(.stage(1)); case .modeStage2Col: selectUnifiedMode(.stage(2)); case .modeStage3Col: selectUnifiedMode(.stage(3))
    case .cycleTheme: cycleThemePreference(); case .toggleRightShelf: toggleFocusRightShelf(); case .ribbonLeft: scrollRibbon(delta: -1); case .ribbonRight: scrollRibbon(delta: 1); case .ribbonFront: scrollRibbonToFront()
    }; return true
  }
  func installRibbonShortcutMonitors() {
    if ribbonGlobalKeyMonitor == nil {
      ribbonGlobalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
        if let a = Self.matchShortcut(e) { Task { @MainActor [weak self] in guard let self, !self.hasShutDown else { return }; _ = self.handleStageShortcut(a) } }
      }
    }
    if ribbonLocalKeyMonitor == nil {
      ribbonLocalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
        guard let self, !self.hasShutDown, let a = Self.matchShortcut(e) else { return e }
        return self.handleStageShortcut(a) ? nil : e
      }
    }
  }
  func removeRibbonShortcutMonitors() { if let m = ribbonGlobalKeyMonitor { NSEvent.removeMonitor(m); ribbonGlobalKeyMonitor = nil }; if let m = ribbonLocalKeyMonitor { NSEvent.removeMonitor(m); ribbonLocalKeyMonitor = nil } }

  func explicitActivateEntityApp(_ e: StageEntity) { if e.pid > 0 { tilingEngine.allowExplicitExternalActivation(pid: e.pid) } else { systemService.activateApp(bundleId: e.bundleId, pid: nil) } }
  func resumeAfterWindowReopen() { appCardService.isScanningAllowed = (viewMode == .spatial); captureService.start(); syncCaptureTargets() }
  func zoomOrExitStage() { selectUnifiedMode(.spatial) }
  func openApplicationsFolderInFinder() { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true)) }
  private func exitStageAndPauseCapture() { detachFrontmostWindowCreatedWatcher(); if isPerimeterStageActive { perimeterStage.deactivateIfNeeded(reactivateMainWindow: false, restoreWindows: true) }; appCardService.isScanningAllowed = false; captureService.stop(); if viewMode != .spatial { viewMode = .spatial } }
  func closeStageWindow() { pendingDeminiaturizeMode = nil; exitStageAndPauseCapture(); tilingEngine.mainMacStageWindow()?.orderOut(nil); storage.saveSetting(key: "view_mode", value: ViewMode.spatial.rawValue) }
  func minimizeStageWindow() { let saved = viewMode; exitStageAndPauseCapture(); guard let win = tilingEngine.mainMacStageWindow() else { return }; if saved == .stage { pendingDeminiaturizeMode = saved }; installDeminiaturizeObserverIfNeeded(for: win); win.ignoresMouseEvents = false; win.level = .normal; win.alphaValue = 1; win.orderFront(nil); win.miniaturize(nil) }
  func openMacApplicationsLauncher() {
    for p in ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"] where FileManager.default.fileExists(atPath: p) {
      let c = NSWorkspace.OpenConfiguration(); c.activates = true; c.addsToRecentItems = false
      NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: p), configuration: c) { [weak self] _, e in if e != nil { Task { @MainActor in guard let self, !self.hasShutDown else { return }; self.openApplicationsFolderInFinder() } } }; return
    }; openApplicationsFolderInFinder()
  }
  func setDockLauncherEnabled(_ enabled: Bool) { guard dockLauncherEnabled != enabled else { return }; dockLauncherEnabled = enabled; storage.saveSetting(key: "dock_launcher_enabled", value: enabled); showToast(enabled ? "已在底栏启用程序坞启动区" : "已隐藏底栏程序坞启动区") }
  func setDockLauncherInlineCount(_ count: Int) { let c = max(0, min(6, count)); guard dockLauncherInlineCount != c else { return }; dockLauncherInlineCount = c; storage.saveSetting(key: "dock_launcher_inline_count", value: c) }
  func refreshSystemDockStatus() { Task.detached(priority: .utility) { let ah = SystemDockReader.isSystemDockAutoHidden(); await MainActor.run { [weak self] in guard let self, !self.hasShutDown else { return }; if self.systemDockAutoHidden != ah { self.systemDockAutoHidden = ah } } } }
  func importAppsFromSystemDock(showFeedback: Bool = true) { Task.detached(priority: .utility) { let items = SystemDockReader.loadInstalledSystemDockApps(), ah = SystemDockReader.isSystemDockAutoHidden(); await MainActor.run { [weak self] in guard let self, !self.hasShutDown else { return }; self.dockLauncherApps = items; self.systemDockAutoHidden = ah; self.storage.saveSetting(key: "dock_launcher_apps", value: items); if showFeedback { self.showToast("已从系统程序坞导入 \(items.count) 个常用 App") } } } }
  func removeDockLauncherApp(id: String) { let u = dockLauncherApps.filter { $0.id != id }; guard u.count != dockLauncherApps.count else { return }; dockLauncherApps = u; storage.saveSetting(key: "dock_launcher_apps", value: u) }
  func launchOrFocusDockApp(_ item: SystemDockAppItem) {
    let bid = item.bundleId.lowercased()
    let matches = entities.filter { ((!bid.isEmpty && $0.bundleId.lowercased() == bid) || (!item.appPath.isEmpty && $0.appPath == item.appPath)) && $0.windowCount > 0 }
    if let e = matches.first(where: { viewMode == .stage && isStageWindowDetached($0) }) ?? matches.first(where: { $0.id == $0.baseId && !Self.isEphemeralEntityId($0.baseId) }) ?? matches.first {
      if viewMode == .stage { focusRibbonEntity(e.id) } else { openSpatialPeek(e.id) }; return
    }
    if viewMode == .stage && isPerimeterStageActive && !item.bundleId.isEmpty {
      _ = tilingEngine.reserveSlot(entityId: nil, bundleId: item.bundleId, pid: 0, slotIndex: min(max(0, ribbonMaxColumns - 1), ribbonDisplayedIds.count))
    }
    let c = NSWorkspace.OpenConfiguration(); c.activates = true; c.addsToRecentItems = true
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: item.appPath), configuration: c) { [weak self] _, e in if let e { Task { @MainActor in guard let self, !self.hasShutDown else { return }; _ = self.tilingEngine.releaseSlotReservation(entityId: nil, bundleId: item.bundleId, pid: 0); self.showToast("无法打开「\(item.name)」：\(e.localizedDescription)") } } }; showToast("正在打开「\(item.name)」")
  }
  func openSystemDockSettings() { if let u = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") { NSWorkspace.shared.open(u) }; showToast("请在「桌面与程序坞」中打开「自动隐藏和显示程序坞」") }
  func refreshAvailableDisplays() { let l = PerimeterStageController.currentDisplayDescriptors(); if availableDisplays != l { availableDisplays = l } }
  func preferredStageDisplayMatch() -> StageDisplayDescriptor? { StageLayout.matchPreferredDisplay(available: availableDisplays, preferredKey: stageDisplayPreferenceKey, preferredNameFallback: stageDisplayPreferenceName) }
  func setStageDisplayPreference(_ display: StageDisplayDescriptor?) {
    let k = display?.persistenceKey ?? "", n = display?.rawName ?? ""
    if stageDisplayPreferenceKey != k { stageDisplayPreferenceKey = k; storage.saveSetting(key: "stage_display_pref_key", value: k) }; if stageDisplayPreferenceName != n { stageDisplayPreferenceName = n; storage.saveSetting(key: "stage_display_pref_name", value: n) }
    if viewMode == .stage { perimeterStage.relocateToPreferredScreen() }; showToast(display.map { viewMode == .stage ? "舞台已切换到「\($0.name)」" : "舞台将在「\($0.name)」显示" } ?? "舞台屏幕：已设为跟随空间主窗")
  }
  func cycleStageDisplay() {
    refreshAvailableDisplays(); guard availableDisplays.count >= 2 else { showToast("当前仅检测到 1 块显示器"); return }
    let cur = activeStageDisplayID ?? PerimeterStageController.displayID(for: tilingEngine.mainMacStageWindow()?.screen) ?? availableDisplays.first?.id
    guard let next = StageLayout.nextStageDisplayID(available: availableDisplays, currentDisplayID: cur), let t = availableDisplays.first(where: { $0.id == next }) else { return }; setStageDisplayPreference(t)
  }
  func setShowQuotaStrip(_ show: Bool) { guard showQuotaStrip != show else { return }; showQuotaStrip = show; storage.saveSetting(key: "show_quota_strip", value: show); if show { Task { [weak self] in await self?.refreshQuotaAccounts(force: false) } } }
  func setShowActivityMarquee(_ show: Bool) { guard showActivityMarquee != show else { return }; showActivityMarquee = show; storage.saveSetting(key: "show_activity_marquee", value: show); if show { refreshAgentTicker() } }
  func setGlobalShortcutsEnabled(_ enabled: Bool) { guard globalShortcutsEnabled != enabled else { return }; globalShortcutsEnabled = enabled; storage.saveSetting(key: "global_shortcuts_enabled", value: enabled); showToast(enabled ? "已开启全局快捷键（⌃⌥K / ⌃⌥, / ⌃⌥1~4 等）" : "已关闭全局快捷键") }
  func requestScreenCaptureAuth() { Task { [weak self] in guard let self, !self.hasShutDown else { return }; if await self.captureService.triggerNativeScreenPermissionPrompt() { guard !self.hasShutDown else { return }; self.syncCaptureTargets(); self.showToast("已开启 60fps 硬件流实时取景"); return }; if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(u) }; self.showToast("请在系统设置 → 录屏与系统录音中允许 MacStage") } }
  func requestAccessibilityAuth() { DirectInputInjector.resetAndPromptAccessibility(); showToast("已重置旧权限签名！请在弹出的辅助功能面板中开启 MacStage") }
  nonisolated static func relaunchShellArguments(targetPath: String) -> [String] { ["-c", "sleep 0.35 && open \"$1\"", "_", targetPath] }
  nonisolated static func relaunchShellArguments(targetPath: String, waitForPid pid: pid_t) -> [String] {
    ["-c", "i=0; while kill -0 \"$2\" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done; open \"$1\"", "_", targetPath, String(pid)]
  }
  func relaunchApp() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = Self.relaunchShellArguments(targetPath: FileManager.default.fileExists(atPath: "/Applications/MacStage.app") ? "/Applications/MacStage.app" : Bundle.main.bundlePath, waitForPid: ProcessInfo.processInfo.processIdentifier)
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try? p.run()
    NSApp.terminate(nil)
  }
  func applyPersistedSettings(_ raw: [String: Data], installedOptionalPaths: [String: String] = [:], validDockAppPaths: Set<String>? = nil) {
    let dec = JSONDecoder()
    func get<T: Decodable>(_ t: T.Type, _ k: String) -> T? { raw[k].flatMap { try? dec.decode(t, from: $0) } }
    func set<T: Decodable>(_ k: String, _ d: inout T) { if let v = get(T.self, k) { d = v } }
    func capStableDict<V>(_ d: [String: V]) -> [String: V] {
      let filtered = d.filter { !Self.isEphemeralEntityId($0.key) }
      guard filtered.count > Self.maxRetainedPersistentMapEntries else { return filtered }
      return Dictionary(uniqueKeysWithValues: filtered.sorted { $0.key < $1.key }.prefix(Self.maxRetainedPersistentMapEntries).map { ($0.key, $0.value) })
    }
    if let p = get(String.self, "theme").flatMap(ThemeTone.init(rawValue:)) { theme = p }
    if let p = get(String.self, "theme_preference").flatMap(ThemePreference.init(rawValue:)) { themePreference = p; hasExplicitThemePreference = true; theme = p == .system ? (isSystemCurrentlyDark() ? .dusk : .gallery) : (p == .dusk ? .dusk : .gallery) } else { themePreference = theme == .dusk ? .dusk : .gallery; hasExplicitThemePreference = false }
    set("sync_apps_theme", &syncAppsWithStageTheme); set("restore_system_theme_on_exit", &restoreSystemThemeOnExit); set("stage_bars_dynamic_bg", &stageBarsDynamicBackground); set("stage_display_pref_key", &stageDisplayPreferenceKey); set("stage_display_pref_name", &stageDisplayPreferenceName)
    set("global_shortcuts_enabled", &globalShortcutsEnabled); set("quota_allow_aggregator_fallback", &quotaAllowAggregatorFallback); set("show_quota_strip", &showQuotaStrip); set("show_activity_marquee", &showActivityMarquee)
    if let v = get([String: String].self, "quota_provider_bindings") { quotaProviderBindings = capStableDict(v) }
    if let v = get([String].self, "ribbon_pinned_ids") { ribbonPinnedIds = Array(v.filter { !Self.isEphemeralEntityId($0) }.prefix(Self.maxRetainedPersistentMapEntries)) }
    set("dock_launcher_enabled", &dockLauncherEnabled)
    if let v = get([String: SpatialRect].self, "spatial_geometries") {
      spatialRects = capStableDict(v).mapValues { Self.clampedSpatialRect($0, containerWidth: spatialContainerWidth) }
    }
    if let v = get([String: CropROI].self, "crop_rois") { customCropROIs = capStableDict(v).mapValues { $0.clamped() } }
    if let v = get([String: SendKeyStyle].self, "send_key_styles") { sendKeyStyles = capStableDict(v) }
    if let v = get([String: String].self, "window_aliases") { windowAliases = capStableDict(v) }
    if let m = get(String.self, "quota_bar_layout_mode").flatMap(QuotaBarLayoutMode.init(rawValue:)) { quotaBarLayoutMode = m }; if let s = get(String.self, "spatial_display_style").flatMap(SpatialCardDisplayStyle.init(rawValue:)) { spatialDisplayStyle = s }
    var legacyCols: Int?; if let r = get(String.self, "view_mode").flatMap(ViewMode.fromPersisted) { viewMode = r.mode; legacyCols = r.preferredColumns } else if raw["view_mode"] == nil { viewMode = .stage }
    if let v = get(String.self, "spatial_auto_arrange") { spatialAutoArrange = (v != "off") }; if let v = get(String.self, "companion_host_id"), !v.isEmpty { companionHostId = v }
    if let v = get(Double.self, "gateway_port"), v.isFinite, v > 0, v < 65536 { configuredGatewayPort = Int(v) }; if let v = get([String].self, "ribbon_base_order_ids"), !v.isEmpty { ribbonBaseOrderIds = Array(v.prefix(Self.maxRetainedPersistentMapEntries)) }; if let v = get([String].self, "ribbon_ids"), !v.isEmpty { ribbonIds = Array(v.prefix(Self.maxRetainedPersistentMapEntries)) }
    if let v = get(Double.self, "dock_launcher_inline_count"), v.isFinite { dockLauncherInlineCount = max(0, min(6, Int(v))) }
    if let v = get([SystemDockAppItem].self, "dock_launcher_apps"), !v.isEmpty {
      if let validPaths = validDockAppPaths {
        dockLauncherApps = v.filter { validPaths.contains($0.appPath) }
      } else {
        dockLauncherApps = v.filter { !$0.appPath.isEmpty }
      }
    } else { importAppsFromSystemDock(showFeedback: false) }
    if let v = get(Double.self, "ribbon_max_columns"), v.isFinite { let c = max(1, min(3, Int(v))); ribbonMaxColumns = c; ribbonEffectiveColumns = c }; if let c = legacyCols { ribbonMaxColumns = c; ribbonEffectiveColumns = c }
    shortcuts = (get([DockShortcutItem].self, "dock_shortcuts").flatMap { $0.isEmpty ? nil : $0 }) ?? Self.universalDefaultShortcuts { bid, _ in installedOptionalPaths[bid] }
    tilingEngine.loadPersistedCapabilities(from: raw[StorageService.capabilityStoreKey], currentScaleMilli: WindowTilingEngine.screenScaleMilli(NSScreen.main ?? NSScreen.screens.first))
  }
}
