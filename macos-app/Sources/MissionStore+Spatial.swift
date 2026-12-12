import Cocoa
import Darwin
import Foundation
import os
import SwiftUI

private final class DarkModeScriptRunner: @unchecked Sendable {
  static let shared = DarkModeScriptRunner()
  private let queue = DispatchQueue(label: "macstage.appearance.osascript", qos: .userInitiated)
  private let stateLock = NSLock()
  private var activeProcess: Process?

  private func cancelActiveProcess() {
    let prev: Process? = stateLock.withLock { let p = activeProcess; activeProcess = nil; return p }
    if let prev, prev.isRunning {
      let pid = prev.processIdentifier
      prev.terminate()
      if pid > 0 {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
          if prev.isRunning { kill(pid, SIGKILL) }
        }
      }
    }
  }

  func runAsync(dark: Bool, timeoutSeconds: TimeInterval, captureError: Bool, completion: @escaping @Sendable (Int32, String) -> Void) {
    cancelActiveProcess()
    queue.async { [self] in
      let result = executeSyncOnSerialQueue(dark: dark, timeoutSeconds: timeoutSeconds, captureError: captureError)
      completion(result.0, result.1)
    }
  }

  func runExitRestoreBounded(dark: Bool, timeoutSeconds: TimeInterval = 0.5) {
    cancelActiveProcess()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "tell application \"System Events\" to tell appearance preferences to set dark mode to \(dark ? "true" : "false")"]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    let sem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in sem.signal() }
    do {
      try p.run()
      let pid = p.processIdentifier
      let clampedTimeout = max(0.1, min(0.5, timeoutSeconds))
      if sem.wait(timeout: .now() + clampedTimeout) == .timedOut, p.isRunning {
        p.terminate()
        if pid > 0 {
          usleep(120_000)
          if p.isRunning { kill(pid, SIGKILL) }
        }
      }
    } catch {}
  }

  private func executeSyncOnSerialQueue(dark: Bool, timeoutSeconds: TimeInterval, captureError: Bool) -> (Int32, String) {
    let p = Process()
    let pipe = captureError ? Pipe() : nil
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "tell application \"System Events\" to tell appearance preferences to set dark mode to \(dark ? "true" : "false")"]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = pipe ?? FileHandle.nullDevice

    let errBuf = OSAllocatedUnfairLock<Data>(initialState: Data())
    let maxErrBytes = 65_536
    let sem = DispatchSemaphore(value: 0)
    let didSignal = OSAllocatedUnfairLock<Bool>(initialState: false)
    let signalOnce: @Sendable () -> Void = {
      let should = didSignal.withLock { if $0 { return false }; $0 = true; return true }
      if should { sem.signal() }
    }
    if let readHandle = pipe?.fileHandleForReading {
      readHandle.readabilityHandler = { h in
        let chunk = (try? h.read(upToCount: 4096)) ?? Data()
        if chunk.isEmpty {
          h.readabilityHandler = nil
          return
        }
        errBuf.withLock { buf in
          if buf.count < maxErrBytes {
            buf.append(chunk.prefix(maxErrBytes - buf.count))
          }
        }
      }
    }
    p.terminationHandler = { _ in signalOnce() }
    stateLock.withLock { activeProcess = p }
    defer {
      stateLock.withLock { if activeProcess === p { activeProcess = nil } }
      if let rh = pipe?.fileHandleForReading { rh.readabilityHandler = nil; try? rh.close() }
      if let wh = pipe?.fileHandleForWriting { try? wh.close() }
    }
    do {
      try p.run()
      try? pipe?.fileHandleForWriting.close()
      let pid = p.processIdentifier
      let clampedTimeout = max(0.2, min(5.0, timeoutSeconds))
      if sem.wait(timeout: .now() + clampedTimeout) == .timedOut, p.isRunning {
        p.terminate()
        if sem.wait(timeout: .now() + 0.2) == .timedOut, p.isRunning, pid > 0 {
          kill(pid, SIGKILL)
          _ = sem.wait(timeout: .now() + 0.15)
        }
      }
      if let rh = pipe?.fileHandleForReading {
        rh.readabilityHandler = nil
        if let tail = try? rh.read(upToCount: 4096), !tail.isEmpty {
          errBuf.withLock { buf in
            if buf.count < maxErrBytes { buf.append(tail.prefix(maxErrBytes - buf.count)) }
          }
        }
      }
      let errStr = errBuf.withLock { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
      return (p.isRunning ? -1 : p.terminationStatus, errStr)
    } catch {
      return (-1, error.localizedDescription)
    }
  }
}

extension MissionStore {
  nonisolated static func clampedSpatialRect(_ rect: SpatialRect, containerWidth: Double, maxBottom: Double = 2400) -> SpatialRect {
    let cw = (containerWidth.isFinite && containerWidth > 0) ? containerWidth : 1400
    let w = max(300, min(rect.width.isFinite ? rect.width : 452, max(1120, cw - 24))), h = max(30, min(rect.height.isFinite ? rect.height : 340, 860))
    return SpatialRect(x: max(12, min(rect.x.isFinite ? rect.x : 24, max(cw, 4800))), y: max(12, min(rect.y.isFinite ? rect.y : 22, max(maxBottom.isFinite ? maxBottom : 2400, 2400))), width: w, height: h)
  }
  private func layoutWaterfallCards(resetExisting: Bool) {
    let items = spatialVisibleEntities(); var colY = [22.0, 22.0, 22.0]; let colW = 452.0, gapX = 22.0, gapY = 24.0
    if !resetExisting { for e in items { if let ex = spatialRects[e.id] { let c = min(2, max(0, Int(((ex.x - 24) / (colW + gapX)).rounded()))); colY[c] = max(colY[c], ex.y + ex.height + gapY) } } }
    for e in items {
      if resetExisting || spatialRects[e.id] == nil { let h = (transcriptService.supportsStructuredTranscript(for: e) ? 280.0 : 272.0) + 64, c = colY.indices.min { colY[$0] < colY[$1] } ?? 0; spatialRects[e.id] = SpatialRect(x: 24 + Double(c) * (colW + gapX), y: colY[c], width: colW, height: h); colY[c] += h + gapY }
      if !spatialZOrder.contains(e.id) { spatialZOrder.append(e.id) }
    }
  }
  func ensureSpatialDefaults() { layoutWaterfallCards(resetExisting: false) }
  func resetSpatialLayout(silent: Bool = false) { layoutWaterfallCards(resetExisting: true); storage.saveSetting(key: "spatial_geometries", value: spatialRects); if !silent { showToast("已将所有应用整齐平铺到实时舞台") } }
  func spatialVisibleEntities() -> [StageEntity] {
    var list: [StageEntity] = [], seen = Set<String>()
    for pid in EntityID.spatialPriority { if let e = entities.first(where: { $0.id == pid }), seen.insert(e.id).inserted { list.append(e) } }
    for e in entities where !seen.contains(e.id) && (e.windowCount > 0 || spatialCollapsedIds.contains(e.id)) { if list.count >= 16 { break }; seen.insert(e.id); list.append(e) }
    if list.isEmpty { for e in entities where !seen.contains(e.id) && e.isRunning { if list.count >= 16 { break }; seen.insert(e.id); list.append(e) } }
    return list
  }
  func effectiveCropROI(for entity: StageEntity) -> CropROI { customCropROIs[entity.id]?.clamped() ?? .full }
  func effectiveROIAspect(for entity: StageEntity) -> Double {
    let sz: CGSize = captureService.windowSizesByEntityId[entity.id].flatMap { $0.width > 10 && $0.height > 10 ? $0 : nil } ?? entity.windowBounds.flatMap { $0.width > 10 && $0.height > 10 ? CGSize(width: $0.width, height: $0.height) : nil } ?? CGSize(width: 1200, height: 800)
    let roi = effectiveCropROI(for: entity).clamped(); return min(2.45, max(0.45, max(120, roi.width * Double(sz.width)) / max(100, roi.height * Double(sz.height))))
  }
  func saveCropROI(entityId: String, roi: CropROI?) {
    customCropROIs[entityId] = roi?.clamped(); syncCaptureTargets(); storage.saveSetting(key: "crop_rois", value: customCropROIs)
    if let e = entities.first(where: { $0.id == entityId }) {
      if let ex = spatialRects[entityId] { updateSpatialRect(entityId, rect: SpatialRect(x: ex.x, y: ex.y, width: ex.width, height: min(740, max(190, (ex.width / effectiveROIAspect(for: e)).rounded())) + 64), persist: true) }
      Task { [weak self] in guard let self, !self.hasShutDown else { return }; await self.captureService.captureImmediate(for: e.id) }
    }
    showToast(roi == nil ? "已恢复智能完整景框" : "已保存自定义取景框并适配卡片比例")
  }
  func setCardInteracting(_ interacting: Bool) { captureService.isPausedForInteraction = interacting }
  func isSpatialCardLive(_ entityId: String) -> Bool { spatialLiveOverrideIds.contains(entityId) ? true : (spatialDigestOverrideIds.contains(entityId) ? false : spatialDisplayStyle == .livePreview) }
  func toggleSpatialDisplayStyle() {
    spatialDisplayStyle = spatialDisplayStyle == .nativeDigest ? .livePreview : .nativeDigest; spatialLiveOverrideIds.removeAll(); spatialDigestOverrideIds.removeAll()
    syncCaptureTargets(); storage.saveSetting(key: "spatial_display_style", value: spatialDisplayStyle.rawValue)
    showToast(spatialDisplayStyle == .nativeDigest ? "已切换为原生会话摘要卡（低负载）" : "已切换为实时桌面画面预览")
  }
  func toggleSingleCardLiveMode(_ entityId: String) { if isSpatialCardLive(entityId) { spatialLiveOverrideIds.remove(entityId); spatialDigestOverrideIds.insert(entityId) } else { spatialDigestOverrideIds.remove(entityId); spatialLiveOverrideIds.insert(entityId) }; syncCaptureTargets() }

  func syncCaptureTargets() {
    var specsById: [String: CaptureTargetSpec] = [:], digestTargets: [(entity: StageEntity, roi: CropROI)] = []
    func upsert(_ e: StageEntity, high: Bool, size: CGSize = .zero, hw: Bool = true) { let ex = specsById[e.id]; specsById[e.id] = CaptureTargetSpec(entity: e, highPriority: (ex?.highPriority ?? false) || high, cropROI: effectiveCropROI(for: e), targetPointSize: size != .zero ? size : (ex?.targetPointSize ?? .zero), useHardwareCrop: hw) }
    if viewMode == .spatial {
      let rects = effectiveSpatialRects()
      for e in spatialVisibleEntities() where e.windowCount > 0 && !spatialCollapsedIds.contains(e.id) {
        let roi = effectiveCropROI(for: e), r = rects[e.id] ?? SpatialRect(x: 24, y: 22, width: 452, height: 380)
        if isSpatialCardLive(e.id) { upsert(e, high: e.id == hoveredStageEntityId, size: CGSize(width: r.width, height: max(190, r.height - 64)), hw: roi != .full) } else if AppProfile.isSelfDrawnChatApp(bundleId: e.bundleId, name: e.name) { digestTargets.append((e, roi)) }
      }
      for it in shortcuts where it.type == .appLiveCrop { if let t = entities.first(where: { $0.id == it.entityId || ($0.bundleId == it.bundleId && it.bundleId != nil) }), specsById[t.id] == nil { upsert(t, high: false, size: CGSize(width: 240, height: 60), hw: false) } }
    }
    if let eid = cropEditorEntityId, let e = entities.first(where: { $0.id == eid }) { upsert(e, high: true, size: CGSize(width: 1100, height: 760), hw: false) }
    captureService.updateSpecs(Array(specsById.values)); digestService.updateSpecs(digestTargets)
  }
  func bringToFront(_ entityId: String) { spatialZOrder.removeAll { $0 == entityId }; spatialZOrder.append(entityId) }
  func updateSpatialRect(_ entityId: String, rect: SpatialRect, persist: Bool) {
    spatialRects[entityId] = Self.clampedSpatialRect(rect, containerWidth: spatialContainerWidth, maxBottom: (spatialRects.values.map { $0.y + $0.height }.max() ?? 1200) + 1200)
    guard persist else { return }; syncCaptureTargets(); spatialPersistTask?.cancel()
    spatialPersistTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard !Task.isCancelled, let self, !self.hasShutDown else { return }
      self.storage.saveSetting(key: "spatial_geometries", value: self.spatialRects)
      self.spatialPersistTask = nil
    }
  }
  func autoLayoutRects(containerWidth: Double) -> [String: SpatialRect] {
    let pad = 20.0, gap = 18.0, minW = 380.0, usable = max(minW, (containerWidth.isFinite ? containerWidth : 1400) - pad * 2)
    let cols = max(1, min(4, Int((usable + gap) / (minW + gap)))), colW = ((usable - Double(cols - 1) * gap) / Double(cols)).rounded(.down)
    var colY = Array(repeating: 12.0, count: cols), out: [String: SpatialRect] = [:]
    for e in spatialVisibleEntities() { let h = autoCardHeight(for: e, width: colW), c = colY.indices.min { colY[$0] < colY[$1] } ?? 0; out[e.id] = SpatialRect(x: pad + Double(c) * (colW + gap), y: colY[c], width: colW, height: h); colY[c] += h + gap }
    return out
  }
  func autoCardHeight(for ent: StageEntity, width: Double) -> Double {
    if spatialCollapsedIds.contains(ent.id) { return 30 }; if isSpatialCardLive(ent.id) && ent.windowCount > 0 { return min(560, max(190, (width / effectiveROIAspect(for: ent)).rounded())) + 64 }
    if transcriptService.supportsStructuredTranscript(for: ent) { return 430 }; return AppProfile.isSelfDrawnChatApp(bundleId: ent.bundleId, name: ent.name) ? 380 : (appCardService.snapshot(for: ent.id) != nil ? 300 : 220)
  }
  func effectiveSpatialRects() -> [String: SpatialRect] { spatialAutoArrange ? autoLayoutRects(containerWidth: spatialContainerWidth) : spatialRects }
  func setSpatialAutoArrange(_ on: Bool) {
    guard spatialAutoArrange != on else { return }
    if !on { for (id, r) in autoLayoutRects(containerWidth: spatialContainerWidth) { spatialRects[id] = r }; storage.saveSetting(key: "spatial_geometries", value: spatialRects) }
    spatialAutoArrange = on; storage.saveSetting(key: "spatial_auto_arrange", value: on ? "on" : "off"); syncCaptureTargets()
  }
  func leaveAutoArrangeForManualEdit() { guard spatialAutoArrange else { return }; setSpatialAutoArrange(false); showToast("已切到手动布局，点右上「自动排布」可恢复") }

  private func withEntityAXWindow(_ e: StageEntity, _ body: @escaping @Sendable (AXUIElement?) -> Void) {
    guard let e = latestWindow(for: e), e.pid > 0, let pid = pid_t(exactly: e.pid),
          let wid = e.windowId, wid > 0, UInt32(exactly: wid) != nil else { body(nil); return }
    let title = e.windowTitle, hint = e.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
    DispatchQueue.global(qos: .userInitiated).async {
      var owner: pid_t = 0
      guard let window = AXWindowGateway.findWindow(pid: pid, windowTitle: title, boundsHint: hint, windowId: wid),
            AXUIElementGetPid(window, &owner) == .success, owner == pid,
            AXWindowGateway.windowID(of: window).map(Int.init) == wid else { body(nil); return }
      body(window)
    }
  }
  func closeEntityWindow(_ entity: StageEntity) {
    guard entity.pid > 0, entity.windowCount > 0 else { return }
    guard isAccessibilityAuthorized else { showToast("需要「辅助功能」权限才能关闭窗口"); return }
    let pid = pid_t(entity.pid)
    guard Self.canSafelyQuit(pid: pid), let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
      showToast("\(entity.name) 进程已结束"); return
    }
    let entBid = entity.bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    if !entBid.isEmpty && !entBid.lowercased().hasPrefix("unknown."), let rBid = running.bundleIdentifier, rBid.caseInsensitiveCompare(entBid) != .orderedSame {
      showToast("无法关闭 \(entity.name)（窗口进程已变更）"); return
    }
    let name = entity.windowBadge ?? entity.name, entityId = entity.id
    withEntityAXWindow(entity) { [weak self] win in
      var ok = false, btn: CFTypeRef?
      if let win {
        AXWindowGateway.applyTimeout(win, seconds: 0.4)
        if AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute as CFString, &btn) == .success, let el = AXWindowGateway.asAXElement(btn) {
          AXWindowGateway.applyTimeout(el, seconds: 0.4)
          ok = AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
        }
      }
      DispatchQueue.main.async {
        guard let self, !self.hasShutDown else { return }
        if ok {
          if self.spatialPeekEntityId == entityId { self.closeSpatialPeek(restoreWindow: false) }
          self.showToast("已请求关闭「\(name)」的窗口")
          Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, !self.hasShutDown else { return }
            await self.refreshEntities()
            if self.viewMode == .stage && self.isPerimeterStageActive { self.perimeterStage.syncStageLayout(forceRetile: true) }
          }
        } else {
          self.showToast("\(name) 没有可关闭的窗口")
        }
      }
    }
  }
  func toggleCollapseEntityCard(_ entity: StageEntity) {
    let col = !spatialCollapsedIds.contains(entity.id); if col { spatialCollapsedIds.insert(entity.id) } else { spatialCollapsedIds.remove(entity.id) }
    if !spatialAutoArrange, var r = spatialRects[entity.id] { r.height = col ? 30 : max(r.height, 360); spatialRects[entity.id] = r }
    syncCaptureTargets(); guard entity.pid > 0, !col || entity.windowCount > 0, isAccessibilityAuthorized else { return }
    withEntityAXWindow(entity) { if let win = $0 { AXWindowGateway.setBool(win, attribute: kAXMinimizedAttribute as CFString, value: col) } }
  }
  func openCropEditor(_ entityId: String) { openExclusiveModal(nil); tilingEngine.undockAndRestore(reactivateMacStage: false, restoreWindows: false); cropEditorEntityId = entityId; syncCaptureTargets() }
  func closeCropEditor() { guard cropEditorEntityId != nil else { return }; cropEditorEntityId = nil; syncCaptureTargets() }

  func openSpatialPeek(_ entityId: String) {
    guard viewMode == .spatial, !isPerimeterStageActive, let e = entities.first(where: { $0.id == entityId }) else { return }
    guard let live = latestWindow(for: e), live.windowCount > 0, live.pid > 0 else { showToast("\(e.name) 没有可放大的窗口，双击可进入聚焦"); return }; guard isAccessibilityAuthorized else { showToast("需要「辅助功能」权限才能放大真实窗口"); return }
    guard let vf = (tilingEngine.mainMacStageWindow()?.screen ?? NSScreen.main)?.visibleFrame else { return }
    let w = min(vf.width * 0.78, 1500), h = min(vf.height * 0.86, 1000), rect = NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)
    tilingEngine.allowReborrow(entityId)
    recordEntityUse(entityId); if activeEntityId != entityId { activeEntityId = entityId }; bringToFront(entityId); spatialPeekEntityId = entityId; tilingEngine.isSpatialPeekActive = true
    if spatialPeekActivateObserver == nil { spatialPeekActivateObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { guard let self, !self.hasShutDown, self.viewMode == .spatial, !self.isPerimeterStageActive else { return }; self.closeSpatialPeek() } } }
    tilingEngine.tileRealWindows(slots: [(live, rect)], activeEntityId: entityId, activateTargetApp: true)
  }
  func closeSpatialPeek(restoreWindow: Bool = true) {
    guard spatialPeekEntityId != nil else { return }; spatialPeekEntityId = nil; tilingEngine.isSpatialPeekActive = false
    if let o = spatialPeekActivateObserver { NotificationCenter.default.removeObserver(o); spatialPeekActivateObserver = nil }
    if restoreWindow { tilingEngine.undockAndRestore(reactivateMacStage: false, restoreWindows: true) }
  }

  func isSystemCurrentlyDark() -> Bool { (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"] as? String)?.lowercased() == "dark" }
  private func applyThemeTone(_ tone: ThemeTone, syncPerimeter: Bool = true) { if theme != tone { theme = tone }; storage.saveSetting(key: "theme", value: tone.rawValue); if syncPerimeter { syncPerimeterIfActive() } }
  func installSystemAppearanceObserver() {
    guard systemThemeObserver == nil else { return }
    systemThemeObserver = DistributedNotificationCenter.default().addObserver(forName: .init("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, !self.hasShutDown, Date() >= self.suppressSystemThemeObserverUntil, self.themePreference == .system else { return }
        let r: ThemeTone = self.isSystemCurrentlyDark() ? .dusk : .gallery
        if self.theme != r { self.applyThemeTone(r) }
      }
    }
  }
  func removeSystemAppearanceObserver() { if let o = systemThemeObserver { DistributedNotificationCenter.default().removeObserver(o); systemThemeObserver = nil } }
  func cycleThemePreference() { setThemePreference(themePreference == .system ? .gallery : (themePreference == .gallery ? .dusk : .system), userInitiated: true) }
  func setRestoreSystemThemeOnExit(_ enabled: Bool) { guard restoreSystemThemeOnExit != enabled else { return }; restoreSystemThemeOnExit = enabled; storage.saveSetting(key: "restore_system_theme_on_exit", value: enabled) }
  func setStageBarsDynamicBackground(_ enabled: Bool) { guard stageBarsDynamicBackground != enabled else { return }; stageBarsDynamicBackground = enabled; storage.saveSetting(key: "stage_bars_dynamic_bg", value: enabled); showToast(enabled ? "已开启舞台上下栏动态背景（中间区域保持静态）" : "已关闭舞台上下栏动态背景") }
  func openAutomationSettings() { if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(u) }; showToast("请在「系统设置 → 隐私与安全性 → 自动化」中允许 MacStage 控制 System Events") }
  private func overrideSystemDark(_ dark: Bool, notify: Bool) { if originalSystemDarkMode == nil { originalSystemDarkMode = isSystemCurrentlyDark() }; didOverrideSystemAppearance = true; applySystemDarkMode(dark, notifyOnError: notify) }

  func setThemePreference(_ pref: ThemePreference, userInitiated: Bool = true) {
    if themePreference != pref { themePreference = pref }
    if userInitiated { hasExplicitThemePreference = true; storage.saveSetting(key: "theme_preference", value: pref.rawValue) }
    if pref == .system {
      let restored = (didOverrideSystemAppearance && syncAppsWithStageTheme) ? originalSystemDarkMode : nil; didOverrideSystemAppearance = false; originalSystemDarkMode = nil
      if let orig = restored { applySystemDarkMode(orig, notifyOnError: false) }
      let res: ThemeTone = (restored ?? isSystemCurrentlyDark()) ? .dusk : .gallery
      if lastAppearanceSyncError != nil { lastAppearanceSyncError = nil }
      applyThemeTone(res)
      if userInitiated { showToast("外观已设为跟随电脑（当前\(res == .dusk ? "黑夜" : "白天")）") }; return
    }
    let dark = pref == .dusk; applyThemeTone(dark ? .dusk : .gallery)
    if syncAppsWithStageTheme && (userInitiated || hasExplicitThemePreference) { overrideSystemDark(dark, notify: userInitiated); if userInitiated { showToast(dark ? "已切换黑夜模式（同步所有 App）" : "已切换白天模式（同步所有 App）") } }
    else if userInitiated { showToast(dark ? "已切换黑夜模式（仅 MacStage）" : "已切换白天模式（仅 MacStage）") }
  }
  func setSyncAppsWithStageTheme(_ enabled: Bool) {
    guard syncAppsWithStageTheme != enabled else { return }; syncAppsWithStageTheme = enabled; storage.saveSetting(key: "sync_apps_theme", value: enabled)
    guard enabled else { if lastAppearanceSyncError != nil { lastAppearanceSyncError = nil }; showToast("已关闭系统外观同步（仅切换 MacStage 自身）"); return }
    guard themePreference != .system else { showToast("已开启所有 App 跟随（切到白天/黑夜时生效）"); return }
    hasExplicitThemePreference = true; storage.saveSetting(key: "theme_preference", value: themePreference.rawValue); overrideSystemDark(themePreference == .dusk, notify: true); showToast("已开启所有 App 跟随 Stage 外观")
  }
  func applyInitialAppearanceOnLaunch() {
    if themePreference == .system { let r: ThemeTone = isSystemCurrentlyDark() ? .dusk : .gallery; if theme != r { applyThemeTone(r, syncPerimeter: false) }; return }
    if hasExplicitThemePreference && syncAppsWithStageTheme { overrideSystemDark(themePreference == .dusk, notify: false) }
  }
  func restoreSystemAppearanceOnExitIfNeeded() {
    guard restoreSystemThemeOnExit, didOverrideSystemAppearance, let orig = originalSystemDarkMode else { return }
    didOverrideSystemAppearance = false; originalSystemDarkMode = nil
    if isSystemCurrentlyDark() != orig { DarkModeScriptRunner.shared.runExitRestoreBounded(dark: orig, timeoutSeconds: 0.5) }
  }
  func applySystemDarkMode(_ dark: Bool, notifyOnError: Bool) {
    appearanceSyncGeneration &+= 1; let gen = appearanceSyncGeneration
    if isSystemCurrentlyDark() == dark { if lastAppearanceSyncError != nil { lastAppearanceSyncError = nil }; return }
    suppressSystemThemeObserverUntil = Date().addingTimeInterval(1.8)
    DarkModeScriptRunner.shared.runAsync(dark: dark, timeoutSeconds: 4.0, captureError: true) { [weak self] code, err in
      Task { @MainActor [weak self] in
        guard let self, !self.hasShutDown, self.appearanceSyncGeneration == gen else { return }
        if code == 0 {
          if self.lastAppearanceSyncError != nil { self.lastAppearanceSyncError = nil }
        } else if err.contains("-1743") || err.localizedCaseInsensitiveContains("not authorized") {
          self.lastAppearanceSyncError = "缺少「自动化 → 系统事件」权限，无法同步其他 App 外观"
          if notifyOnError { self.showToast("需授权控制「系统事件」才能同步所有 App 外观（按 ⌘, 打开设置前往授权）") }
        } else {
          self.lastAppearanceSyncError = "系统外观同步失败：\(err.isEmpty ? "osascript 退出码 \(code)" : String(err.prefix(90)))"
          if notifyOnError { self.showToast("系统外观同步失败，请在快捷设置中查看权限") }
        }
      }
    }
  }
}
