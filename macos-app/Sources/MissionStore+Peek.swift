import Cocoa

// 空间模式「单击放大」：临时借用真实窗口到屏幕中央原生操作；点 MacStage 任意处归还原位（ADR-0006）。
extension MissionStore {
  func openSpatialPeek(_ entityId: String) {
    guard viewMode == .spatial, !perimeterStage.isActive,
          let entity = entities.first(where: { $0.id == entityId }) else { return }
    guard entity.windowCount > 0, entity.pid > 0 else {
      showToast("\(entity.name) 没有可放大的窗口，双击可进入聚焦")
      return
    }
    guard isAccessibilityAuthorized else {
      showToast("需要「辅助功能」权限才能放大真实窗口")
      return
    }
    guard let vf = (tilingEngine.mainMacStageWindow()?.screen ?? NSScreen.main)?.visibleFrame else { return }
    let w = min(vf.width * 0.78, 1500), h = min(vf.height * 0.86, 1000)
    let rect = NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)

    recordEntityUse(entityId)
    activeEntityId = entityId
    bringToFront(entityId)
    spatialPeekEntityId = entityId
    tilingEngine.isSpatialPeekActive = true
    if spatialPeekActivateObserver == nil {
      spatialPeekActivateObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, self.viewMode == .spatial, !self.perimeterStage.isActive else { return }
          self.closeSpatialPeek()
        }
      }
    }
    tilingEngine.tileRealWindows(slots: [(entity, rect)], activeEntityId: entityId, activateTargetApp: true)
  }

  func closeSpatialPeek(restoreWindow: Bool = true) {
    guard spatialPeekEntityId != nil else { return }
    spatialPeekEntityId = nil
    tilingEngine.isSpatialPeekActive = false
    if let obs = spatialPeekActivateObserver {
      NotificationCenter.default.removeObserver(obs)
      spatialPeekActivateObserver = nil
    }
    if restoreWindow {
      tilingEngine.undockAndRestore(reactivateMacStage: false, restoreWindows: true)
    }
  }
}
