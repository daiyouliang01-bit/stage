import Cocoa
import Foundation
import SwiftUI

// 空间模式：卡片布局、裁切、实时画面开关、采集规格与放大弹窗。
// 存储属性仍定义在 MissionStore.swift。

extension MissionStore {
  func ensureSpatialDefaults() {
    let featured = spatialVisibleEntities()
    var colY = [22.0, 22.0, 22.0]
    let colW = 452.0
    let gapX = 22.0
    let gapY = 24.0

    for ent in featured {
      if let existing = spatialRects[ent.id] {
        let col = min(2, max(0, Int(((existing.x - 24.0) / (colW + gapX)).rounded())))
        colY[col] = max(colY[col], existing.y + existing.height + gapY)
      }
    }

    for ent in featured {
      if spatialRects[ent.id] == nil {
        let vpH = transcriptService.supportsStructuredTranscript(for: ent) ? 280.0 : 272.0
        let vpW = colW
        let col = colY.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
        let x = 24.0 + Double(col) * (colW + gapX)
        let y = colY[col]
        let totalH = vpH + 64.0
        spatialRects[ent.id] = SpatialRect(x: x, y: y, width: vpW, height: totalH)
        colY[col] += totalH + gapY
      }
      if !spatialZOrder.contains(ent.id) {
        spatialZOrder.append(ent.id)
      }
    }
  }

  func spatialVisibleEntities() -> [StageEntity] {
    var list: [StageEntity] = []
    let priorityIds = EntityID.spatialPriority
    for pid in priorityIds {
      if let e = entities.first(where: { $0.id == pid }) {
        list.append(e)
      }
    }
    for e in entities where !list.contains(where: { $0.id == e.id }) && (e.windowCount > 0 || spatialCollapsedIds.contains(e.id)) {
      if list.count >= 16 { break }
      list.append(e)
    }
    return list
  }

  func effectiveCropROI(for entity: StageEntity) -> CropROI {
    customCropROIs[entity.id]?.clamped() ?? .full
  }

  func effectiveROIAspect(for entity: StageEntity) -> Double {
    let winSize: CGSize = {
      if let live = captureService.windowSizesByEntityId[entity.id], live.width > 10, live.height > 10 {
        return live
      }
      if let b = entity.windowBounds, b.width > 10, b.height > 10 {
        return CGSize(width: b.width, height: b.height)
      }
      return CGSize(width: 1200, height: 800)
    }()
    let roi = effectiveCropROI(for: entity).clamped()
    let roiW = max(120.0, roi.width * Double(winSize.width))
    let roiH = max(100.0, roi.height * Double(winSize.height))
    return min(2.45, max(0.45, roiW / roiH))
  }

  func saveCropROI(entityId: String, roi: CropROI?) {
    if let roi {
      customCropROIs[entityId] = roi.clamped()
    } else {
      customCropROIs.removeValue(forKey: entityId)
    }
    syncCaptureTargets()
    storage.saveSetting(key: "crop_rois", value: customCropROIs)
    if let ent = entities.first(where: { $0.id == entityId }) {
      let aspect = effectiveROIAspect(for: ent)
      if let existing = spatialRects[entityId] {
        let nextH = min(740.0, max(190.0, (existing.width / aspect).rounded())) + 64.0
        updateSpatialRect(entityId, rect: SpatialRect(x: existing.x, y: existing.y, width: existing.width, height: nextH), persist: true)
      }
      Task { await captureService.captureImmediate(for: ent.id) }
    }
    showToast(roi == nil ? "已恢复智能完整景框" : "已保存自定义取景框并适配卡片比例")
  }

  func setCardInteracting(_ interacting: Bool) {
    captureService.isPausedForInteraction = interacting
  }

  func setHoveredStageEntity(_ id: String?) {
    guard hoveredStageEntityId != id else { return }
    hoveredStageEntityId = id
    if viewMode == .spatial {
      syncCaptureTargets()
    }
  }

  func isSpatialCardLive(_ entityId: String) -> Bool {
    if spatialLiveOverrideIds.contains(entityId) { return true }
    if spatialDigestOverrideIds.contains(entityId) { return false }
    return spatialDisplayStyle == .livePreview
  }

  func toggleSpatialDisplayStyle() {
    spatialDisplayStyle = (spatialDisplayStyle == .nativeDigest) ? .livePreview : .nativeDigest
    spatialLiveOverrideIds.removeAll()
    spatialDigestOverrideIds.removeAll()
    syncCaptureTargets()
    storage.saveSetting(key: "spatial_display_style", value: spatialDisplayStyle.rawValue)
    showToast(spatialDisplayStyle == .nativeDigest ? "已切换为 OMP 式完整原生会话卡（低负载）" : "已切换为实时桌面画面预览")
  }

  func toggleSingleCardLiveMode(_ entityId: String) {
    let currentlyLive = isSpatialCardLive(entityId)
    if currentlyLive {
      spatialLiveOverrideIds.remove(entityId)
      spatialDigestOverrideIds.insert(entityId)
    } else {
      spatialDigestOverrideIds.remove(entityId)
      spatialLiveOverrideIds.insert(entityId)
    }
    syncCaptureTargets()
  }

  func syncCaptureTargets() {
    var specsById: [String: CaptureTargetSpec] = [:]
    var digestTargets: [(entity: StageEntity, roi: CropROI)] = []

    func upsertSpec(
      for entity: StageEntity,
      highPriority: Bool,
      pointSize: CGSize = .zero,
      useHW: Bool = true
    ) {
      let existing = specsById[entity.id]
      specsById[entity.id] = CaptureTargetSpec(
        entity: entity,
        highPriority: (existing?.highPriority ?? false) || highPriority,
        cropROI: effectiveCropROI(for: entity),
        targetPointSize: pointSize != .zero ? pointSize : (existing?.targetPointSize ?? .zero),
        useHardwareCrop: useHW
      )
    }

    switch viewMode {
    case .spatial:
      let effectiveRects = effectiveSpatialRects()
      for ent in spatialVisibleEntities() where ent.windowCount > 0 && !spatialCollapsedIds.contains(ent.id) {
        let roi = effectiveCropROI(for: ent)
        let rect = effectiveRects[ent.id] ?? SpatialRect(x: 24, y: 22, width: 452, height: 380)
        if isSpatialCardLive(ent.id) {
          upsertSpec(
            for: ent,
            highPriority: ent.id == hoveredStageEntityId,
            pointSize: CGSize(width: rect.width, height: max(190, rect.height - 64)),
            useHW: (roi != .full)
          )
        } else {
          if AppProfile.isSelfDrawnChatApp(bundleId: ent.bundleId, name: ent.name) {
            // Only self-drawn chat apps need lightweight OCR bubble digesting; Agents use transcriptService & system apps use appCardService
            digestTargets.append((ent, roi))
          }
        }
      }
    case .stage:
      // Zero screen-capture streams while real OS windows are tiled directly on Perimeter Stage
      break
    }

    if viewMode == .spatial {
      for item in shortcuts where item.type == .appLiveCrop {
        if let target = entities.first(where: { $0.id == item.entityId || ($0.bundleId == item.bundleId && item.bundleId != nil) }),
           specsById[target.id] == nil {
          upsertSpec(for: target, highPriority: false, pointSize: CGSize(width: 240, height: 60), useHW: false)
        }
      }
    }

    if let editorId = cropEditorEntityId,
       let editorEnt = entities.first(where: { $0.id == editorId }) {
      upsertSpec(for: editorEnt, highPriority: true, pointSize: CGSize(width: 1100, height: 760), useHW: false)
    }

    captureService.updateSpecs(Array(specsById.values))
    digestService.updateSpecs(digestTargets)
  }

  func bringToFront(_ entityId: String) {
    spatialZOrder.removeAll { $0 == entityId }
    spatialZOrder.append(entityId)
  }

  func updateSpatialRect(_ entityId: String, rect: SpatialRect, persist: Bool) {
    let clamped = SpatialRect(
      x: max(12, min(rect.x, 1600)),
      y: max(12, min(rect.y, 1000)),
      width: max(300, min(rect.width, 1120)),
      height: max(30, min(rect.height, 860))
    )
    spatialRects[entityId] = clamped
    if persist {
      syncCaptureTargets()
      scheduleSpatialPersist()
    }
  }

  private func scheduleSpatialPersist() {
    spatialPersistTask?.cancel()
    spatialPersistTask = Task {
      try? await Task.sleep(nanoseconds: 350_000_000)
      guard !Task.isCancelled else { return }
      storage.saveSetting(key: "spatial_geometries", value: spatialRects)
    }
  }

  func resetSpatialLayout(silent: Bool = false) {
    let items = spatialVisibleEntities()
    var colY = [22.0, 22.0, 22.0]
    let colW = 452.0
    let gapX = 22.0
    let gapY = 24.0

    for ent in items {
      let vpH = transcriptService.supportsStructuredTranscript(for: ent) ? 280.0 : 272.0
      let vpW = colW
      let col = colY.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
      let x = 24.0 + Double(col) * (colW + gapX)
      let y = colY[col]
      let totalH = vpH + 64.0
      spatialRects[ent.id] = SpatialRect(x: x, y: y, width: vpW, height: totalH)
      colY[col] += totalH + gapY
    }
    storage.saveSetting(key: "spatial_geometries", value: spatialRects)
    if !silent {
      showToast("已将所有应用整齐平铺到实时舞台")
    }
  }

  // MARK: - 自动排布

  /// 按容器宽度算列数（1–4 列），等宽列，卡片按固定顺序依次放进最矮的一列。
  /// 顺序只取决于 spatialVisibleEntities()，内容刷新不会让卡片换位。
  func autoLayoutRects(containerWidth: Double) -> [String: SpatialRect] {
    let pad = 20.0
    let gap = 18.0
    let minW = 380.0
    let usable = max(minW, containerWidth - pad * 2)
    let cols = max(1, min(4, Int((usable + gap) / (minW + gap))))
    let colW = ((usable - Double(cols - 1) * gap) / Double(cols)).rounded(.down)
    var colY = Array(repeating: 12.0, count: cols)
    var out: [String: SpatialRect] = [:]
    for ent in spatialVisibleEntities() {
      let h = autoCardHeight(for: ent, width: colW)
      let col = colY.indices.min(by: { colY[$0] < colY[$1] }) ?? 0
      out[ent.id] = SpatialRect(x: pad + Double(col) * (colW + gap), y: colY[col], width: colW, height: h)
      colY[col] += h + gap
    }
    return out
  }

  func autoCardHeight(for ent: StageEntity, width: Double) -> Double {
    if spatialCollapsedIds.contains(ent.id) { return 30 }
    if isSpatialCardLive(ent.id) && ent.windowCount > 0 {
      return min(560, max(190, (width / effectiveROIAspect(for: ent)).rounded())) + 64
    }
    // 按卡片类型给固定高度，形成错落的瀑布流；只看类型不看条目数，内容刷新时卡片不会跳动
    if transcriptService.supportsStructuredTranscript(for: ent) { return 430 }
    if AppProfile.isSelfDrawnChatApp(bundleId: ent.bundleId, name: ent.name) { return 380 }
    if appCardService.snapshot(for: ent.id) != nil { return 300 }
    return 220
  }

  /// 当前实际生效的卡片位置（自动排布时是计算值，否则是保存值）
  func effectiveSpatialRects() -> [String: SpatialRect] {
    spatialAutoArrange ? autoLayoutRects(containerWidth: spatialContainerWidth) : spatialRects
  }

  func setSpatialAutoArrange(_ on: Bool) {
    guard spatialAutoArrange != on else { return }
    if !on {
      // 以当前自动排布的结果作为手动布局起点，切换时卡片不跳
      for (id, r) in autoLayoutRects(containerWidth: spatialContainerWidth) {
        spatialRects[id] = r
      }
      storage.saveSetting(key: "spatial_geometries", value: spatialRects)
    }
    spatialAutoArrange = on
    storage.saveSetting(key: "spatial_auto_arrange", value: on ? "on" : "off")
    syncCaptureTargets()
  }

  /// 拖动/缩放结束前调用：自动排布下的手动操作意味着用户要自己摆
  func leaveAutoArrangeForManualEdit() {
    guard spatialAutoArrange else { return }
    setSpatialAutoArrange(false)
    showToast("已切到手动布局，点右上「自动排布」可恢复")
  }

  // MARK: - 卡片红黄绿三键

  /// 红色：关闭该 App 的真实窗口（等同点它自己的红色按钮）
  func closeEntityWindow(_ entity: StageEntity) {
    guard entity.pid > 0, entity.windowCount > 0 else { return }
    guard isAccessibilityAuthorized else {
      showToast("需要「辅助功能」权限才能关闭窗口")
      return
    }
    let pid = pid_t(entity.pid)
    let title = entity.windowTitle
    let name = entity.name
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      var ok = false
      if let win = AXWindowGateway.findWindow(pid: pid, windowTitle: title) {
        var btn: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute as CFString, &btn) == .success, let btn {
          ok = AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString) == .success
        }
      }
      DispatchQueue.main.async {
        self?.showToast(ok ? "已关闭 \(name) 的窗口" : "\(name) 没有可关闭的窗口")
      }
    }
  }

  /// 黄色：卡片收成标题条，同时最小化真实窗口；再点一次展开并还原
  func toggleCollapseEntityCard(_ entity: StageEntity) {
    let collapsing = !spatialCollapsedIds.contains(entity.id)
    if collapsing {
      spatialCollapsedIds.insert(entity.id)
    } else {
      spatialCollapsedIds.remove(entity.id)
    }
    if !spatialAutoArrange, var r = spatialRects[entity.id] {
      r.height = collapsing ? 30 : max(r.height, 360)
      spatialRects[entity.id] = r
    }
    syncCaptureTargets()
    guard entity.pid > 0, collapsing ? entity.windowCount > 0 : true, isAccessibilityAuthorized else { return }
    let pid = pid_t(entity.pid)
    let title = entity.windowTitle
    DispatchQueue.global(qos: .userInitiated).async {
      if let win = AXWindowGateway.findWindow(pid: pid, windowTitle: title) {
        AXWindowGateway.setBool(win, attribute: kAXMinimizedAttribute as CFString, value: collapsing)
      }
    }
  }

  func openCropEditor(_ entityId: String) {
    tilingEngine.undockAndRestore(reactivateMacStage: false, restoreWindows: false)
    cropEditorEntityId = entityId
    syncCaptureTargets()
  }

  func closeCropEditor() {
    cropEditorEntityId = nil
    syncCaptureTargets()
  }
}
