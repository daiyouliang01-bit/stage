import AppKit

/// Event timestamps are monotonic seconds. Do not carry over a wheel remainder
/// across touch sequences, or dispatch more switches during inertial scrolling.
struct StageGestureState {
  private var distance: CGFloat = 0
  private var lastWheel = -Double.infinity, lastStep = -Double.infinity
  private var origin: CGPoint?, latest: CGPoint?
  private var maximumContacts = 0, lastTouch = -Double.infinity
  private var handled = false

  mutating func wheel(x: CGFloat, y: CGFloat, precise: Bool, phase: NSEvent.Phase,
                      momentum: Bool, time: Double) -> Int? {
    if phase.contains(.began) || time - lastWheel > 0.20 { distance = 0 }
    guard time.isFinite, x.isFinite, y.isFinite, !momentum,
          phase.intersection([.cancelled, .ended, .mayBegin]).isEmpty else {
      distance = 0
      return nil
    }
    guard time > lastWheel, maximumContacts < 3 || time - lastTouch > 0.35 else { return nil }
    lastWheel = time
    let delta = abs(x) > abs(y) ? -x : -y
    guard delta != 0 else { return nil }
    let threshold: CGFloat = precise ? 28 : 1
    if distance.sign != delta.sign { distance = 0 }
    distance = min(threshold, max(-threshold, distance + delta))
    guard abs(distance) >= threshold, time - lastStep >= 0.16 else { return nil }
    lastStep = time
    distance = 0
    return delta > 0 ? 1 : -1
  }

  /// Some apps deliver a touch sequence, others only an AppKit swipe.
  /// When contacts are available, reject four-finger gestures and pinches.
  mutating func contacts(count: Int, center: CGPoint, time: Double) -> Int? {
    guard time.isFinite, time >= lastTouch else { return nil }
    if time - lastTouch > 0.35 { resetTouches() }
    lastTouch = time
    maximumContacts = max(maximumContacts, count)
    if count == 3 && maximumContacts == 3 {
      if origin == nil { origin = center }
      latest = center
      distance = 0
    }
    guard count == 0 else { return nil }
    defer { resetTouches() }
    guard maximumContacts == 3, let origin, let latest else { return nil }
    let dx = origin.x - latest.x, dy = origin.y - latest.y
    guard abs(dx) >= 0.12, abs(dx) > 1.6 * abs(dy) else { return nil }
    return swipe(x: dx, y: 0, time: time)
  }

  private mutating func resetTouches() {
    origin = nil
    latest = nil
    maximumContacts = 0
    handled = false
  }

  mutating func swipe(x: CGFloat, y: CGFloat, time: Double) -> Int? {
    guard x.isFinite, x != 0, y == 0, time.isFinite, time - lastStep >= 0.24 else { return nil }
    if time - lastTouch > 0.35 { resetTouches() }
    guard !handled, maximumContacts == 0 || maximumContacts == 3 else { return nil }
    handled = maximumContacts > 0
    lastStep = time
    distance = 0
    // NSEvent.deltaX is positive for a left swipe.
    return x > 0 ? 1 : -1
  }
}

@MainActor final class StageGestureController {
  private let canHandle: () -> Bool
  private let onStep, onSwipe: (Int) -> Void
  private weak var ribbon: NSWindow?
  private var state = StageGestureState()
  nonisolated(unsafe) private var monitors = [Any]()

  init(canHandle: @escaping () -> Bool, onStep: @escaping (Int) -> Void, onSwipe: @escaping (Int) -> Void) {
    self.canHandle = canHandle
    self.onStep = onStep
    self.onSwipe = onSwipe
  }

  func start(ribbon: NSWindow) {
    self.ribbon = ribbon
    guard monitors.isEmpty else { return }
    let local = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .gesture, .swipe]) { [weak self] event in
      self?.handle(event) == true ? nil : event
    }
    // Global monitors only observe events delivered to other applications.
    // Ordinary two-finger scrolling in those apps never switches a Stage window.
    let external = NSEvent.addGlobalMonitorForEvents(matching: [.gesture, .swipe]) { [weak self] event in
      _ = self?.handle(event)
    }
    monitors = [local, external].compactMap { $0 }
  }

  private func handle(_ event: NSEvent) -> Bool {
    guard let ribbon, canHandle(), NSEvent.pressedMouseButtons == 0,
          event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
      state = StageGestureState()
      return false
    }
    switch event.type {
    case .scrollWheel:
      guard ribbon.isVisible, event.window === ribbon else { return false }
      if let direction = state.wheel(x: event.scrollingDeltaX, y: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas,
                                     phase: event.phase, momentum: !event.momentumPhase.isEmpty, time: event.timestamp) {
        onStep(direction)
      }
      return true
    case .swipe:
      if let direction = state.swipe(x: event.deltaX, y: event.deltaY, time: event.timestamp) {
        onSwipe(direction)
        return true
      }
    case .gesture:
      let touches = event.allTouches()
      if touches.contains(where: { $0.phase == .cancelled }) { state = StageGestureState(); return false }
      let active = touches.filter { $0.type == .indirect && !$0.isResting && $0.phase != .ended }
      var center = CGPoint.zero
      if active.count == 3 {
        for touch in active {
          center.x += touch.normalizedPosition.x / 3
          center.y += touch.normalizedPosition.y / 3
        }
      }
      if let direction = state.contacts(count: active.count, center: center, time: event.timestamp) { onSwipe(direction) }
    default: break
    }
    return false
  }

  func stop() {
    ribbon = nil
    state = StageGestureState()
    monitors.forEach(NSEvent.removeMonitor)
    monitors.removeAll()
  }

  deinit {
    let tokens = monitors
    if !tokens.isEmpty { DispatchQueue.main.async { tokens.forEach(NSEvent.removeMonitor) } }
  }
}
