import Cocoa

@MainActor enum FitLiveProperties {
  static func run() {
    PBT.forAll("PROP-LIFECYCLE-01", "Only a confirmed close releases a window, and a sibling never inherits its state",
               adversarialSeeds: Array(0...15), generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      let mini = n & 1 != 0, invalid = n & 2 != 0, absent = n & 4 != 0, visible = n & 8 != 0
      let state = StageWindowStatus.confirmed(minimized: mini, invalidReference: invalid, absentFromAX: absent, onScreen: visible)
      let key = StageWindowKey(pid: 100, window: n + 1)
      if key.matches(pid: 100, window: n + 2) || key.matches(pid: 101, window: n + 1) { return "identity collision" }
      if (state == .closed) != (!visible && !mini && invalid && absent) { return "unconfirmed close" }
      if (state == .minimized) != (!visible && mini) { return "minimize lost" }
      return nil
    }
    PBT.forAll("PROP-FIT-02", "Single-column drift is detected unless the fitted constraint explains it",
               iterations: 80, adversarialSeeds: [13,58,65,96], generate: { $0.nextInt(in: 13...250) }, shrink: PBTShrink.int) { n in
      let slot = CGRect(x: 1440, y: 44, width: 1650, height: 962)
      let frame = slot.insetBy(dx: 0, dy: CGFloat(n) / 2)
      for constrained in [true, false] {
        let drift = PerimeterStageController.detectOutOfSlotMainWindow(cgWindows: [(123,812,frame)],
          tiledWindowIds: [123], stageSlotQuartz: slot, windowSlotRects: [123:slot],
          windowFittedRects: constrained ? [123:frame] : [:])
        if (drift == nil) != constrained { return "unexpected resizing decision" }
      }
      return nil
    }
    PBT.forAll("PROP-FIT-01", "Warm starts remeasure resizable upper bounds without discarding fixed dimensions or minimums",
               iterations: 80, adversarialSeeds: [0,1,2,3,4,5], generate: { $0.nextInt(in: 0...1600) }, shrink: PBTShrink.int) { n in
      // A prior 904pt observation left two 29pt gaps in a 962pt slot.
      let slot = CGRect(x: -1440, y: 44, width: 1650 + n, height: 962 + n / 2)
      let scale = n % 2 == 0 ? 1000 : 2000
      let fixedWidth = n % 3 == 1
      let key = n % 2 == 0 ? "app-documents" : "local.documents"
      var old = WindowCapabilities(resizableW: !fixedWidth, minW: fixedWidth ? 510 : 500,
        maxW: fixedWidth ? 510 : (n == 0 ? nil : 1100), maxH: 904, fixedW: fixedWidth ? 510 : nil)
      let previous = old.fit(in: slot)
      old.observeActualFrame(requested: previous, actual: previous)
      var storage = CapabilityStore()
      storage.upsert(key: key, scaleMilli: scale, capabilities: old, now: Date().timeIntervalSince1970)
      let engine = WindowTilingEngine()
      engine.loadPersistedCapabilities(from: storage.encodeJSON(), currentScaleMilli: scale)
      let caps = engine.capabilities(for: "app-documents", bundleId: "local.documents")
      let next = caps.reconciledWithLiveWindowSize(previous.size).fit(in: slot)
      guard caps.effectiveMinWidth == (fixedWidth ? 510 : 500) else { return "minimum or fixed axis lost" }
      guard next.height == slot.height, next.width == (fixedWidth ? 510 : slot.width) else {
        return "stale limit still enforced: \(next.size) in \(slot.size)"
      }
      return nil
    }
  }
}
