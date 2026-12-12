import Cocoa

/// Only the rail and a deliberate window drag change ownership. Activation
/// (including a click on the system Dock) is not a drag.
enum StageHandoff {
  static func destination(stage: CGRect, screens: [CGRect], drop: CGPoint) -> CGRect? {
    let others = screens.filter { StageLayout.isFiniteRect($0) && $0.width >= 200 && $0.height >= 160 &&
      !stage.contains(CGPoint(x: $0.midX, y: $0.midY)) }
    return others.first { $0.contains(drop) } ?? others.first
  }

  static func fit(_ frame: CGRect, in screen: CGRect) -> CGRect {
    let w = min(frame.width, screen.width), h = min(frame.height, screen.height)
    guard !screen.contains(frame) else { return frame }
    return CGRect(x: screen.minX + floor((screen.width-w)/2), y: screen.minY + floor((screen.height-h)/2),
                  width:w, height:h)
  }

  static func neighbor(of id: String, in ids: [String], direction: Int) -> String? {
    guard direction != 0, !ids.isEmpty else { return nil }
    guard let i = ids.firstIndex(of: id) else { return direction > 0 ? ids.first : ids.last }
    let next = i + direction.signum()
    return ids.indices.contains(next) ? ids[next] : nil
  }

  // Quartz coordinates. A drag of text inside a document, an ordinary click,
  // a resize, or grazing the edge of Stage must not claim the window.
  static func didDragIn(from: CGRect, to: CGRect, mouseDown: CGPoint, mouseUp: CGPoint,
                        stage: CGRect, screenCount: Int) -> Bool {
    // A second drag can start on the portion already over Stage. Only the
    // window crossing from partial to full containment transfers ownership.
    let minimum: CGFloat = stage.contains(mouseDown) ? 1 : 12
    guard screenCount > 1, [from,to,stage].allSatisfy({ StageLayout.isFiniteRect($0) && !$0.isEmpty }),
          from.contains(mouseDown), stage.contains(mouseUp),
          !stage.contains(from),
          stage.contains(to),
          hypot(mouseUp.x-mouseDown.x, mouseUp.y-mouseDown.y) >= minimum,
          hypot(to.minX-from.minX, to.minY-from.minY) >= minimum else { return false }
    return true
  }
}

/// Watch only the two endpoints while there are released documents on another
/// screen. Never install a drag-event polling loop or suppress mouse events.
@MainActor final class StageWindowDropMonitor {
  private struct Press {
    let key: StageWindowKey
    let start: CGRect
    let down: CGPoint
    let stage: CGRect
  }
  private var press: Press?
  private var delayed: DispatchWorkItem?
  nonisolated(unsafe) private var global: Any?, local: Any?
  private let stageBounds: () -> CGRect?
  private let isDetached: (StageWindowKey) -> Bool
  private let onDrop: (StageWindowKey) -> Void

  init(stageBounds: @escaping () -> CGRect?, isDetached: @escaping (StageWindowKey) -> Bool,
       onDrop: @escaping (StageWindowKey) -> Void) {
    self.stageBounds = stageBounds
    self.isDetached = isDetached
    self.onDrop = onDrop
  }

  func setEnabled(_ enabled: Bool) {
    guard enabled else {
      if let global { NSEvent.removeMonitor(global) }
      if let local { NSEvent.removeMonitor(local) }
      global = nil; local = nil; press = nil; delayed?.cancel(); delayed = nil
      return
    }
    guard global == nil, local == nil else { return }
    global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
      MainActor.assumeIsolated { self?.handle(event) }
    }
    local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
      MainActor.assumeIsolated { self?.handle(event) }
      return event
    }
  }

  deinit {
    let tokens = [global,local].compactMap { $0 }
    DispatchQueue.main.async { tokens.forEach { NSEvent.removeMonitor($0) } }
  }

  private func handle(_ event: NSEvent) {
    guard let stage = stageBounds(), let point = event.cgEvent?.location else { press = nil; return }
    if event.type == .leftMouseDown {
      press = nil
      delayed?.cancel()
      guard let win = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true, forceRefresh: !stage.contains(point))
        .first(where: { $0.alpha > 0.01 && $0.bounds.contains(point) }), !stage.contains(win.bounds) else { return }
      let key = StageWindowKey(pid: Int(win.pid), window: Int(win.wid))
      if isDetached(key) { press = Press(key:key, start:win.bounds, down:point, stage:stage) }
    } else if let down = press {
      press = nil
      guard stage == down.stage, stage.contains(point) else { return }
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.stageBounds() == stage, self.isDetached(down.key),
              let win = CGWindowSnapshot.captureOnScreen(layerZeroOnly: true, forceRefresh: true)
                .first(where: { down.key.matches(pid:Int($0.pid), window:Int($0.wid)) }),
              StageHandoff.didDragIn(from:down.start, to:win.bounds, mouseDown:down.down, mouseUp:point,
                                     stage:stage, screenCount:NSScreen.screens.count) else { return }
        self.onDrop(down.key)
      }
      delayed = work
      DispatchQueue.main.asyncAfter(deadline: .now()+0.08, execute:work)
    }
  }
}
