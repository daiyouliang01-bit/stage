import Cocoa
import Foundation
import SwiftUI

extension MissionStore {
  /// Dynamic spatial rect clamp scaling with multi-display width and canvas extent (`BUG-040`).
  nonisolated static func clampedSpatialRect(_ rect: SpatialRect, containerWidth: Double, maxBottom: Double = 2400) -> SpatialRect {
    let safeContainer = (containerWidth.isFinite && containerWidth > 0) ? containerWidth : 1400
    let w = max(300.0, min(rect.width.isFinite ? rect.width : 452.0, max(1120.0, safeContainer - 24.0)))
    let h = max(30.0, min(rect.height.isFinite ? rect.height : 340.0, 860.0))
    return SpatialRect(x: max(12.0, min(rect.x.isFinite ? rect.x : 24.0, max(safeContainer, 4800.0))),
                       y: max(12.0, min(rect.y.isFinite ? rect.y : 22.0, max(maxBottom.isFinite ? maxBottom : 2400.0, 2400.0))), width: w, height: h)
  }

  private func layoutWaterfallCards(resetExisting: Bool) {
    let items = spatialVisibleEntities(); var colY = [22.0, 22.0, 22.0]; let colW = 452.0, gapX = 22.0, gapY = 24.0
    if !resetExisting {
      for ent in items {
        if let ex = spatialRects[ent.id] {
          let col = min(2, max(0, Int(((ex.x - 24.0) / (colW + gapX)).rounded())))
          colY[col] = max(colY[col], ex.y + ex.height + gapY)
        }
      }
    }
    for ent in items {
      if resetExisting || spatialRects[ent.id] == nil {
        let totalH = (transcriptService.supportsStructuredTranscript(for: ent) ? 280.0 : 272.0) + 64.0
        let col = colY.indices.min(by: { colY[$0] < colY[$1] }) ?? 0
        spatialRects[ent.id] = SpatialRect(x: 24.0 + Double(col) * (colW + gapX), y: colY[col], width: colW, height: totalH)
        colY[col] += totalH + gapY
      }
      if !spatialZOrder.contains(ent.id) { spatialZOrder.append(ent.id) }
    }
  }

  func ensureSpatialDefaults() { layoutWaterfallCards(resetExisting: false) }

  func resetSpatialLayout(silent: Bool = false) {
    layoutWaterfallCards(resetExisting: true); storage.saveSetting(key: "spatial_geometries", value: spatialRects)
    if !silent { showToast("已将所有应用整齐平铺到实时舞台") }
  }

  func spatialVisibleEntities() -> [StageEntity] {
    var list: [StageEntity] = [], seen = Set<String>()
    for pid in EntityID.spatialPriority { if let e = entities.first(where: { $0.id == pid }), seen.insert(e.id).inserted { list.append(e) } }
    for e in entities where !seen.contains(e.id) && (e.windowCount > 0 || spatialCollapsedIds.contains(e.id)) {
      if list.count >= 16 { break }; seen.insert(e.id); list.append(e)
    }
    if list.isEmpty {
      for e in entities where !seen.contains(e.id) && e.isRunning {
        if list.count >= 16 { break }; seen.insert(e.id); list.append(e)
      }
    }
    return list
  }

  func effectiveCropROI(for entity: StageEntity) -> CropROI { customCropROIs[entity.id]?.clamped() ?? .full }

  func effectiveROIAspect(for entity: StageEntity) -> Double {
    let sz: CGSize = captureService.windowSizesByEntityId[entity.id].flatMap { $0.width > 10 && $0.height > 10 ? $0 : nil }
      ?? entity.windowBounds.flatMap { $0.width > 10 && $0.height > 10 ? CGSize(width: $0.width, height: $0.height) : nil } ?? CGSize(width: 1200, height: 800)
    let roi = effectiveCropROI(for: entity).clamped()
    return min(2.45, max(0.45, max(120.0, roi.width * Double(sz.width)) / max(100.0, roi.height * Double(sz.height))))
  }

  func saveCropROI(entityId: String, roi: CropROI?) {
    customCropROIs[entityId] = roi?.clamped(); syncCaptureTargets(); storage.saveSetting(key: "crop_rois", value: customCropROIs)
    if let ent = entities.first(where: { $0.id == entityId }) {
      if let ex = spatialRects[entityId] {
        let nextH = min(740.0, max(190.0, (ex.width / effectiveROIAspect(for: ent)).rounded())) + 64.0
        updateSpatialRect(entityId, rect: SpatialRect(x: ex.x, y: ex.y, width: ex.width, height: nextH), persist: true)
      }
      Task { await captureService.captureImmediate(for: ent.id) }
    }
    showToast(roi == nil ? "已恢复智能完整景框" : "已保存自定义取景框并适配卡片比例")
  }

  func setCardInteracting(_ interacting: Bool) { captureService.isPausedForInteraction = interacting }
  func setHoveredStageEntity(_ id: String?) { guard hoveredStageEntityId != id else { return }; hoveredStageEntityId = id; if viewMode == .spatial { syncCaptureTargets() } }

  func isSpatialCardLive(_ entityId: String) -> Bool {
    if spatialLiveOverrideIds.contains(entityId) { return true }
    return spatialDigestOverrideIds.contains(entityId) ? false : (spatialDisplayStyle == .livePreview)
  }

  func toggleSpatialDisplayStyle() {
    spatialDisplayStyle = (spatialDisplayStyle == .nativeDigest) ? .livePreview : .nativeDigest
    spatialLiveOverrideIds.removeAll(); spatialDigestOverrideIds.removeAll()
    syncCaptureTargets(); storage.saveSetting(key: "spatial_display_style", value: spatialDisplayStyle.rawValue)
    showToast(spatialDisplayStyle == .nativeDigest ? "已切换为原生会话摘要卡（低负载）" : "已切换为实时桌面画面预览")
  }

  func toggleSingleCardLiveMode(_ entityId: String) {
    if isSpatialCardLive(entityId) { spatialLiveOverrideIds.remove(entityId); spatialDigestOverrideIds.insert(entityId) }
    else { spatialDigestOverrideIds.remove(entityId); spatialLiveOverrideIds.insert(entityId) }
    syncCaptureTargets()
  }

  func syncCaptureTargets() {
    var specsById: [String: CaptureTargetSpec] = [:], digestTargets: [(entity: StageEntity, roi: CropROI)] = []
    func upsert(_ e: StageEntity, high: Bool, size: CGSize = .zero, hw: Bool = true) {
      let ex = specsById[e.id]
      specsById[e.id] = CaptureTargetSpec(entity: e, highPriority: (ex?.highPriority ?? false) || high, cropROI: effectiveCropROI(for: e),
                                          targetPointSize: size != .zero ? size : (ex?.targetPointSize ?? .zero), useHardwareCrop: hw)
    }
    if viewMode == .spatial {
      let rects = effectiveSpatialRects()
      for ent in spatialVisibleEntities() where ent.windowCount > 0 && !spatialCollapsedIds.contains(ent.id) {
        let roi = effectiveCropROI(for: ent), r = rects[ent.id] ?? SpatialRect(x: 24, y: 22, width: 452, height: 380)
        if isSpatialCardLive(ent.id) { upsert(ent, high: ent.id == hoveredStageEntityId, size: CGSize(width: r.width, height: max(190, r.height - 64)), hw: roi != .full) }
        else if AppProfile.isSelfDrawnChatApp(bundleId: ent.bundleId, name: ent.name) { digestTargets.append((ent, roi)) }
      }
      for item in shortcuts where item.type == .appLiveCrop {
        if let t = entities.first(where: { $0.id == item.entityId || ($0.bundleId == item.bundleId && item.bundleId != nil) }), specsById[t.id] == nil {
          upsert(t, high: false, size: CGSize(width: 240, height: 60), hw: false)
        }
      }
    }
    if let eid = cropEditorEntityId, let ent = entities.first(where: { $0.id == eid }) { upsert(ent, high: true, size: CGSize(width: 1100, height: 760), hw: false) }
    captureService.updateSpecs(Array(specsById.values)); digestService.updateSpecs(digestTargets)
  }

  func bringToFront(_ entityId: String) { spatialZOrder.removeAll { $0 == entityId }; spatialZOrder.append(entityId) }

  func updateSpatialRect(_ entityId: String, rect: SpatialRect, persist: Bool) {
    let maxY = (spatialRects.values.map { $0.y + $0.height }.max() ?? 1200) + 1200
    spatialRects[entityId] = Self.clampedSpatialRect(rect, containerWidth: spatialContainerWidth, maxBottom: maxY)
    guard persist else { return }
    syncCaptureTargets(); spatialPersistTask?.cancel()
    spatialPersistTask = Task { try? await Task.sleep(nanoseconds: 350_000_000); if !Task.isCancelled { storage.saveSetting(key: "spatial_geometries", value: spatialRects) } }
  }

  func autoLayoutRects(containerWidth: Double) -> [String: SpatialRect] {
    let pad = 20.0, gap = 18.0, minW = 380.0
    let usable = max(minW, (containerWidth.isFinite ? containerWidth : 1400) - pad * 2)
    let cols = max(1, min(4, Int((usable + gap) / (minW + gap)))), colW = ((usable - Double(cols - 1) * gap) / Double(cols)).rounded(.down)
    var colY = Array(repeating: 12.0, count: cols), out: [String: SpatialRect] = [:]
    for ent in spatialVisibleEntities() {
      let h = autoCardHeight(for: ent, width: colW), col = colY.indices.min(by: { colY[$0] < colY[$1] }) ?? 0
      out[ent.id] = SpatialRect(x: pad + Double(col) * (colW + gap), y: colY[col], width: colW, height: h); colY[col] += h + gap
    }
    return out
  }

  func autoCardHeight(for ent: StageEntity, width: Double) -> Double {
    if spatialCollapsedIds.contains(ent.id) { return 30 }
    if isSpatialCardLive(ent.id) && ent.windowCount > 0 { return min(560, max(190, (width / effectiveROIAspect(for: ent)).rounded())) + 64 }
    if transcriptService.supportsStructuredTranscript(for: ent) { return 430 }
    if AppProfile.isSelfDrawnChatApp(bundleId: ent.bundleId, name: ent.name) { return 380 }
    return appCardService.snapshot(for: ent.id) != nil ? 300 : 220
  }

  func effectiveSpatialRects() -> [String: SpatialRect] { spatialAutoArrange ? autoLayoutRects(containerWidth: spatialContainerWidth) : spatialRects }

  func setSpatialAutoArrange(_ on: Bool) {
    guard spatialAutoArrange != on else { return }
    if !on { for (id, r) in autoLayoutRects(containerWidth: spatialContainerWidth) { spatialRects[id] = r }; storage.saveSetting(key: "spatial_geometries", value: spatialRects) }
    spatialAutoArrange = on; storage.saveSetting(key: "spatial_auto_arrange", value: on ? "on" : "off"); syncCaptureTargets()
  }

  func leaveAutoArrangeForManualEdit() { guard spatialAutoArrange else { return }; setSpatialAutoArrange(false); showToast("已切到手动布局，点右上「自动排布」可恢复") }

  func closeEntityWindow(_ entity: StageEntity) {
    guard entity.pid > 0, entity.windowCount > 0 else { return }
    guard isAccessibilityAuthorized else { showToast("需要「辅助功能」权限才能关闭窗口"); return }
    let pid = pid_t(entity.pid), title = entity.windowTitle, name = entity.name, wid = entity.windowId
    let boundsHint = entity.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      var ok = false
      if let win = AXWindowGateway.findWindow(pid: pid, windowTitle: title, boundsHint: boundsHint, windowId: wid) {
        var btn: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute as CFString, &btn) == .success, let el = AXWindowGateway.asAXElement(btn) {
          ok = AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
        }
      }
      DispatchQueue.main.async { self?.showToast(ok ? "已关闭 \(name) 的窗口" : "\(name) 没有可关闭的窗口") }
    }
  }

  func toggleCollapseEntityCard(_ entity: StageEntity) {
    let collapsing = !spatialCollapsedIds.contains(entity.id)
    if collapsing { spatialCollapsedIds.insert(entity.id) } else { spatialCollapsedIds.remove(entity.id) }
    if !spatialAutoArrange, var r = spatialRects[entity.id] { r.height = collapsing ? 30 : max(r.height, 360); spatialRects[entity.id] = r }
    syncCaptureTargets()
    guard entity.pid > 0, collapsing ? entity.windowCount > 0 : true, isAccessibilityAuthorized else { return }
    let pid = pid_t(entity.pid), title = entity.windowTitle, wid = entity.windowId
    let boundsHint = entity.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
    DispatchQueue.global(qos: .userInitiated).async {
      if let win = AXWindowGateway.findWindow(pid: pid, windowTitle: title, boundsHint: boundsHint, windowId: wid) { AXWindowGateway.setBool(win, attribute: kAXMinimizedAttribute as CFString, value: collapsing) }
    }
  }

  func openCropEditor(_ entityId: String) { tilingEngine.undockAndRestore(reactivateMacStage: false, restoreWindows: false); cropEditorEntityId = entityId; syncCaptureTargets() }
  func closeCropEditor() { cropEditorEntityId = nil; syncCaptureTargets() }
}
