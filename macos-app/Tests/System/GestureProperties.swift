import AppKit

@MainActor enum GestureProperties {
  static func run() {
    PBT.forAll("PROP-GESTURE-01", "Only deliberate ribbon motion steps, never inertia, old remainders or repeated samples",
               adversarialSeeds: [0, 1, 2, 3, 22, 27, 28, 4096], generate: { $0.nextInt(in: 0...8192) }, shrink: PBTShrink.int) { n in
      let sign = n % 2 == 0 ? 1 : -1, horizontal = n % 4 < 2
      var motion = StageGestureState()
      func step(_ delta: CGFloat, at time: Double, phase: NSEvent.Phase = .changed, momentum: Bool = false) -> Int? {
        let v = CGFloat(-sign) * delta
        return motion.wheel(x: horizontal ? v : 0, y: horizontal ? 0 : v, precise: true,
                            phase: phase, momentum: momentum, time: time)
      }
      let small = CGFloat(n % 27 + 1)
      guard step(28, at: 1, phase: .began) == sign,
            step(0, at: 1.01, phase: .ended) == nil,
            step(CGFloat(n + 28), at: 1.25, momentum: true) == nil,
            step(small, at: 2) == nil, step(28 - small, at: 7) == nil,
            step(small, at: 7.01) == sign, step(100, at: 7.01) == nil,
            step(0, at: 7.02, phase: .cancelled) == nil,
            step(.nan, at: 8) == nil, step(.infinity, at: 9) == nil,
            step(28, at: 10) == sign else { return "unexpected ribbon step" }
      return nil
    }
    PBT.forAll("PROP-GESTURE-02", "Three-finger swipes switch once, reject vertical motion, extra fingers and duplicate events",
               adversarialSeeds: [0, 1, 2, 3, 4, 5], generate: { $0.nextInt(in: 0...4096) }, shrink: PBTShrink.int) { n in
      let direction = n % 2 == 0 ? 1 : -1
      let dx = CGFloat(-direction) * (0.16 + CGFloat(n % 15) / 100)
      var state = StageGestureState()
      let center = CGPoint(x: 0.5, y: 0.5)
      let end = CGPoint(x: center.x + dx, y: 0.51)
      guard state.contacts(count: 3, center: center, time: 1) == nil,
            state.contacts(count: 3, center: end, time: 1.04) == nil,
            state.contacts(count: 0, center: .zero, time: 1.05) == direction,
            state.swipe(x: CGFloat(direction), y: 0, time: 1.06) == nil,
            state.swipe(x: 0, y: 1, time: 2) == nil,
            state.swipe(x: CGFloat(-direction), y: 0, time: 3) == -direction else { return "swipe direction or duplicate" }
      for count in [1, 2, 3, 4, 5] {
        var other = StageGestureState()
        let final = count == 3 ? CGPoint(x: end.x, y: 0.93) : end
        guard other.contacts(count: count, center: center, time: 1) == nil,
              other.contacts(count: count, center: final, time: 1.1) == nil,
              other.contacts(count: 0, center: .zero, time: 1.2) == nil else { return "false positive for \(count)" }
      }
      return nil
    }
  }
}
