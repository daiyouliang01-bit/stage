import Cocoa

// 空间模式「单击放大」：把真实窗口临时借到屏幕中央放大，直接原生操作；点 MacStage 任意处归还原位。
// 复用 WindowTilingEngine 的借还机制（ADR-0006），不走镜像 + 事件转发（输入法/拖放/菜单不完整）。
// 双击卡片仍进入聚焦（enterTrueWindowStage）。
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
    guard let rect = spatialPeekTargetRect() else { return }
    recordEntityUse(entityId)
    activeEntityId = entityId
    bringToFront(entityId)
    spatialPeekEntityId = entityId
    tilingEngine.isSpatialPeekActive = true
    installSpatialPeekDismissObserver()
    tilingEngine.tileRealWindows(slots: [(entity, rect)], activeEntityId: entityId, activateTargetApp: true)
  }

  /// 归还放大的窗口。restoreWindow=false 用于转入聚焦/连排：窗口交给环绕舞台接管，退出时统一归还
  func closeSpatialPeek(restoreWindow: Bool = true) {
    guard spatialPeekEntityId != nil else { return }
    spatialPeekEntityId = nil
    tilingEngine.isSpatialPeekActive = false
    if let obs = spatialPeekActivateObserver {
      NotificationCenter.default.removeObserver(obs)
      spatialPeekActivateObserver = nil
    }
    if restoreWindow {
      tilingEngine.undockAndRestore(reactivateMacStage: false, restoreWindows: false)
    }
  }

  /// MacStage 所在屏幕可见区居中，约 78% × 86%
  private func spatialPeekTargetRect() -> NSRect? {
    guard let vf = (tilingEngine.mainMacStageWindow()?.screen ?? NSScreen.main)?.visibleFrame else { return nil }
    let w = min(vf.width * 0.78, 1500)
    let h = min(vf.height * 0.86, 1000)
    return NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)
  }

  /// 窗口借出后目标 App 在前台；用户点回 MacStage（遮罩或任意卡片）即归还
  private func installSpatialPeekDismissObserver() {
    guard spatialPeekActivateObserver == nil else { return }
    spatialPeekActivateObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.viewMode == .spatial, !self.perimeterStage.isActive else { return }
        self.closeSpatialPeek()
      }
    }
  }
}
