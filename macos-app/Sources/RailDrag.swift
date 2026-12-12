import Foundation

/// The press owns the gesture, even when the app list changes under the pointer.
struct RailDrag {
  enum Intent { case tap, reorder, detach, cancel }
  let id: String
  let pid: Int
  let windowID: Int?
  let spatial: Bool
  var intent = Intent.tap
  var x: CGFloat = 0

  func matches(id: String, pid: Int, windowID: Int?, spatial: Bool) -> Bool {
    self.id == id && self.pid == pid && self.windowID == windowID && self.spatial == spatial
  }

  mutating func update(at point: CGPoint, start: CGPoint, width: CGFloat, barHeight: CGFloat = 44) {
    guard point.x.isFinite, point.y.isFinite, start.x.isFinite, start.y.isFinite,
          width.isFinite, width > 0, barHeight.isFinite, barHeight > 0 else { intent = .cancel; return }
    x = min(width, max(0, point.x))
    if intent == .tap && hypot(point.x - start.x, point.y - start.y) < 6 { return }
    // The 36pt app track sits in the vertical center of the 44pt rail.
    let outside = point.x < 0 || point.x > width || abs(point.y - 18) > barHeight / 2
    if !spatial && outside {
      intent = pid > 0 && (windowID ?? 0) > 0 ? .detach : .cancel
    } else {
      intent = spatial && abs(point.x - start.x) < 6 ? .cancel : .reorder
    }
  }
}
