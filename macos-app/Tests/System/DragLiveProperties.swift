import AppKit

@MainActor enum DragLiveProperties {
  static func run() {
    PBT.forAll("PROP-DRAG-01", "A stage drag can cross to the primary or a secondary screen in AppKit points",
               adversarialSeeds: [0, 1, 2, 3, 4095, 65535], generate: { $0.nextInt(in: 0...65535) },
               shrink: PBTShrink.int) { n in
      let w = CGFloat(800 + n % 2400), h = CGFloat(600 + n % 1400)
      let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
      let origins = [CGPoint(x: -w, y: -180), CGPoint(x: 1440, y: -180),
                     CGPoint(x: -100, y: 900), CGPoint(x: 100, y: -h)]
      let second = CGRect(origin: origins[n % origins.count], size: CGSize(width: w, height: h))
      let frames = [primary, second]
      for src in frames.indices {
        let dest = frames[1 - src]
        let point = CGPoint(x: dest.midX, y: dest.midY)
        let delta = CGSize(width: point.x - frames[src].midX, height: frames[src].midY - point.y)
        if StageDisplayDrag.target(at: point, translation: delta, source: src, frames: frames) != 1 - src {
          return "missed a cross-screen release from \(src)"
        }
        if StageDisplayDrag.target(at: point, translation: delta, source: 1 - src, frames: frames) != nil {
          return "a same-screen drag rewrote the display preference"
        }
      }
      return nil
    }

    PBT.forAll("PROP-DRAG-02", "Clicks, short drags, stale screens and invalid coordinates leave the stage in place",
               adversarialSeeds: [0, 5, 6, 7], generate: { $0.nextInt(in: 0...200) },
               shrink: PBTShrink.int) { n in
      let frames = [CGRect(x: -1440, y: -180, width: 1440, height: 900),
                    CGRect(x: 0, y: 0, width: 1920, height: 1080)]
      let delta = CGSize(width: n, height: 0), seam = CGPoint(x: 0, y: 100)
      let actual = StageDisplayDrag.target(at: seam, translation: delta, source: 0, frames: frames)
      guard actual == (n >= 6 ? 1 : nil) else { return "incorrect movement threshold or shared edge" }
      let badPoints = [CGPoint(x: -1, y: 800), CGPoint(x: 1920, y: 500),
                       CGPoint(x: CGFloat.nan, y: 0), CGPoint(x: 700, y: CGFloat.infinity)]
      for point in badPoints {
        if StageDisplayDrag.target(at: point, translation: delta, source: 0, frames: frames) != nil {
          return "accepted a gap or invalid release"
        }
      }
      if StageDisplayDrag.target(at: seam, translation: delta, source: 2, frames: frames) != nil ||
         StageDisplayDrag.target(at: seam, translation: delta, source: 0, frames: [frames[0]]) != nil ||
         StageDisplayDrag.target(at: seam, translation: CGSize(width: CGFloat.infinity, height: 0), source: 0, frames: frames) != nil {
        return "accepted stale display list or nonfinite movement"
      }
      return nil
    }
  }
}
