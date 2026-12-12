import Foundation

@MainActor enum RailDragProperties {
  static func run() {
    PBT.forAll("PROP-RAIL-01", "Only a stage drag released beyond the app track can detach a window",
               adversarialSeeds: [0,1,2,3,4,5,6,50,256], generate: { $0.nextInt(in: 0...4096) },
               shrink: PBTShrink.int) { n in
      let width = CGFloat(n + 120), distance = CGFloat(n % 55 + 1)
      let start = CGPoint(x: width / 2, y: 18)
      let area = CGRect(x: 0, y: -4, width: width, height: 44)
      for outside in [CGPoint(x: start.x, y: area.minY - distance), CGPoint(x: width / 3, y: area.maxY + distance),
                      CGPoint(x: -distance, y: start.y), CGPoint(x: width + distance, y: start.y)] {
        for spatial in [true, false] {
          var drag = RailDrag(id: "A", pid: 4, windowID: 7, spatial: spatial)
          drag.update(at: outside, start: start, width: width)
          if (drag.intent == .detach) == spatial { return "wrong mode or missed boundary: \(outside)" }
          drag.update(at: CGPoint(x: width-1, y: 38), start: start, width: width)
          if drag.intent != .reorder { return "returning to the track did not cancel detach" }
          drag.update(at: start, start: start, width: width)
          if drag.intent == .tap { return "drag back triggered click" }
        }
      }
      return nil
    }
    PBT.forAll("PROP-RAIL-02", "Jitter, invalid geometry, stale identity and missing native windows cannot release a window",
               adversarialSeeds: [0,1,2,3,4,5], generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      let start = CGPoint(x: 2, y: 2)
      var drag = RailDrag(id: "A", pid: n+1, windowID: 7, spatial: false)
      drag.update(at: CGPoint(x: 2 - (n % 6), y: 2), start: start, width: 240)
      guard drag.intent == .tap else { return "jitter escaped track" }
      guard drag.matches(id: "A", pid: n+1, windowID: 7, spatial: false),
            !drag.matches(id: "A", pid: n+2, windowID: 7, spatial: false),
            !drag.matches(id: "A", pid: n+1, windowID: 8, spatial: false),
            !drag.matches(id: "B", pid: n+1, windowID: 7, spatial: false),
            !drag.matches(id: "A", pid: n+1, windowID: 7, spatial: true) else { return "retargeted gesture" }
      var pending = RailDrag(id: "P", pid: 1, windowID: nil, spatial: false)
      pending.update(at: CGPoint(x: 2, y: -60), start: start, width: 240)
      guard pending.intent == .cancel else { return "released a reserved slot" }
      for invalid in [CGFloat.nan, .infinity, -.infinity] {
        var bad = drag
        bad.update(at: CGPoint(x: invalid, y: -60), start: start, width: 240)
        if bad.intent != .cancel { return "accepted invalid location" }
      }
      return nil
    }
  }
}
