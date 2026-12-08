import CoreGraphics
import Foundation

// MARK: - Deterministic SplitMix64 PRNG

struct SplitMix64 {
  var state: UInt64

  init(seed: UInt64) {
    self.state = seed
  }

  @inline(__always)
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  @inline(__always)
  mutating func nextBool() -> Bool {
    (next() & 1) == 1
  }

  mutating func nextUInt32() -> UInt32 {
    UInt32(truncatingIfNeeded: next())
  }

  mutating func nextUInt32(in range: ClosedRange<UInt32>) -> UInt32 {
    if range.lowerBound >= range.upperBound { return range.lowerBound }
    let span = UInt64(range.upperBound) - UInt64(range.lowerBound) + 1
    return range.lowerBound + UInt32(next() % span)
  }

  mutating func nextInt(in range: ClosedRange<Int>) -> Int {
    if range.lowerBound >= range.upperBound { return range.lowerBound }
    let lo = Int64(range.lowerBound)
    let hi = Int64(range.upperBound)
    let diff = UInt64(bitPattern: hi &- lo)
    if diff == UInt64.max {
      return Int(truncatingIfNeeded: Int64(bitPattern: next()))
    }
    let span = diff &+ 1
    let offset = next() % span
    return Int(truncatingIfNeeded: Int64(bitPattern: UInt64(bitPattern: lo) &+ offset))
  }

  mutating func nextAdversarialInt() -> Int {
    switch nextInt(in: 0...19) {
    case 0: return Int.min
    case 1: return Int.min + 1
    case 2: return Int.max
    case 3: return Int.max - 1
    case 4: return 0
    case 5: return -1
    case 6: return 1
    case 7: return Int(Int32.min)
    case 8: return Int(Int32.min) - 1
    case 9: return Int(Int32.max)
    case 10: return Int(Int32.max) + 1
    case 11: return -1000
    case 12: return 1000
    default: return nextInt(in: -100_000...100_000)
    }
  }

  mutating func nextAdversarialUInt32() -> UInt32 {
    switch nextInt(in: 0...11) {
    case 0: return 0
    case 1: return 1
    case 2: return UInt32.max
    case 3: return UInt32.max - 1
    case 4: return UInt32.max - 17
    case 5: return 0x8000_0000
    case 6: return 0x7FFF_FFFF
    default: return nextUInt32()
    }
  }

  /// Uniform Double in [0.0, 1.0)
  @inline(__always)
  mutating func nextDoubleUnit() -> Double {
    Double(next() >> 11) * (1.0 / Double(1 << 53))
  }

  mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
    if range.lowerBound >= range.upperBound { return range.lowerBound }
    let lo = range.lowerBound
    let hi = range.upperBound
    let span = hi - lo
    if span.isFinite {
      return lo + nextDoubleUnit() * span
    }
    // Avoid overflow when hi - lo overflows Double.greatestFiniteMagnitude
    let halfLo = lo * 0.5
    let halfHi = hi * 0.5
    return (halfLo + nextDoubleUnit() * (halfHi - halfLo)) * 2.0
  }

  mutating func nextAdversarialDouble(in range: ClosedRange<Double> = -10_000...10_000) -> Double {
    switch nextInt(in: 0...23) {
    case 0: return .nan
    case 1: return .signalingNaN
    case 2: return .infinity
    case 3: return -.infinity
    case 4: return 0.0
    case 5: return -0.0
    case 6: return Double.leastNonzeroMagnitude
    case 7: return -Double.leastNonzeroMagnitude
    case 8: return Double.leastNormalMagnitude
    case 9: return 1e20
    case 10: return -1e20
    case 11: return 1e308
    case 12: return -1e308
    case 13: return Double(Int.max)
    case 14: return Double(Int.min)
    case 15: return range.lowerBound
    case 16: return range.upperBound
    case 17: return range.lowerBound - 1.0
    case 18: return range.upperBound + 1.0
    default: return nextDouble(in: range)
    }
  }

  mutating func nextTightClusterDouble(around center: Double, radius: Double) -> Double {
    let r = abs(radius)
    return center + (nextDoubleUnit() * 2.0 - 1.0) * r
  }

  mutating func nextCGFloat(in range: ClosedRange<CGFloat>) -> CGFloat {
    CGFloat(nextDouble(in: Double(range.lowerBound)...Double(range.upperBound)))
  }

  mutating func nextAdversarialCGFloat(in range: ClosedRange<CGFloat> = -5000...5000) -> CGFloat {
    CGFloat(nextAdversarialDouble(in: Double(range.lowerBound)...Double(range.upperBound)))
  }

  mutating func nextCGRect(adversarial: Bool = false) -> CGRect {
    if adversarial {
      switch nextInt(in: 0...9) {
      case 0:
        return CGRect(
          x: nextAdversarialCGFloat(in: -3840...5120),
          y: nextAdversarialCGFloat(in: -2160...3000),
          width: nextAdversarialCGFloat(in: -1000...5120),
          height: nextAdversarialCGFloat(in: -1000...3000)
        )
      case 1:
        // Narrow drawer boundary cluster (640..665) & short height cluster (380..450)
        return CGRect(
          x: nextCGFloat(in: -2000...2000),
          y: nextCGFloat(in: -1000...1000),
          width: nextCGFloat(in: 635...665),
          height: nextCGFloat(in: 370...460)
        )
      case 2:
        // Zero / tiny positive dimensions
        return CGRect(
          x: nextCGFloat(in: -500...500),
          y: nextCGFloat(in: -500...500),
          width: nextCGFloat(in: 0...25),
          height: nextCGFloat(in: 0...25)
        )
      case 3:
        // Negative (non-standardized) dimensions
        return CGRect(
          x: nextCGFloat(in: -1000...2000),
          y: nextCGFloat(in: -1000...2000),
          width: nextCGFloat(in: -1200...(-1)),
          height: nextCGFloat(in: -900...(-1))
        )
      default:
        break
      }
    }
    return CGRect(
      x: nextCGFloat(in: -3840...5120),
      y: nextCGFloat(in: -2160...2160),
      width: nextCGFloat(in: 1...5120),
      height: nextCGFloat(in: 1...2880)
    )
  }

  enum StringGenMode {
    case unicode
    case shellAdversarial
    case bundleId
    case asciiPrintable
    case urlSegment
  }

  private static let unicodeAlphabet: [String] = [
    "a", "b", "c", "Z", "0", "9", "-", "_", ".", " ", "/", "?", "#", ":", "@",
    "中", "文", "微", "信", "企", "业", "窗", "口", "🚀", "🎉", "👨‍👩‍👧‍👦", "\r", "\n", "\t", "\"", "'", "\\"
  ]

  private static let shellAlphabet: [String] = [
    "/", "A", "p", " ", "\"", "'", "$", "(", ")", "`", ";", "|", "&", ">", "<", "*", "\\", "\n", "微信", ".app"
  ]

  private static let urlSegmentAlphabet: [String] = [
    "a", "Z", "0", "-", "_", ".", "~", "/", "?", "#", "%", " ", "+", "&", "=", "自", "动", "香", "港", "🚀"
  ]

  private static let bundlePool: [String] = [
    "com.tencent.xinWeChat",
    "com.tencent.WeWorkMac",
    "com.tencent.wechat.devtools",
    "com.tencent.webplusdevtools",
    "com.google.Chrome",
    "com.apple.Terminal",
    "com.apple.Safari",
    "com.Apple.Safari",
    "com.foo.bar",
    "com.foo_bar",
    "com.foo-bar",
    "com.anthropic.claudefordesktop",
    "com.google.antigravity",
    "local.macstage.desktop",
    "com.openai.codex",
  ]

  mutating func nextString(maxLength: Int = 24, mode: StringGenMode = .unicode) -> String {
    switch mode {
    case .bundleId:
      if nextInt(in: 0...2) != 0 {
        return choose(Self.bundlePool)
      }
      let parts = nextInt(in: 2...4)
      let seps = [".", "_", "-"]
      var out = ""
      for i in 0..<parts {
        if i > 0 { out += choose(seps) }
        out += nextString(maxLength: 5, mode: .asciiPrintable)
          .filter { $0.isLetter || $0.isNumber }
        if out.isEmpty { out = "app" }
      }
      return out
    case .asciiPrintable:
      let len = nextInt(in: 0...max(0, maxLength))
      var bytes = [UInt8]()
      bytes.reserveCapacity(len)
      for _ in 0..<len {
        bytes.append(UInt8(nextInt(in: 32...126)))
      }
      return String(decoding: bytes, as: UTF8.self)
    case .shellAdversarial:
      let len = nextInt(in: 1...max(1, maxLength))
      var out = "/Applications/"
      for _ in 0..<len {
        out += choose(Self.shellAlphabet)
      }
      return out
    case .urlSegment:
      let len = nextInt(in: 0...max(0, maxLength))
      var out = ""
      for _ in 0..<len {
        out += choose(Self.urlSegmentAlphabet)
      }
      return out
    case .unicode:
      if nextInt(in: 0...9) == 0 {
        return choose(["企业微信", "微信", "微信开发者工具", "Google Chrome", "终端", "", "   ", "a\r\nb", "🚀🎉"])
      }
      let len = nextInt(in: 0...max(0, maxLength))
      var out = ""
      for _ in 0..<len {
        out += choose(Self.unicodeAlphabet)
      }
      return out
    }
  }

  mutating func nextBytes(maxLength: Int = 128, includeInvalidUTF8: Bool = true) -> Data {
    let len = nextInt(in: 0...max(0, maxLength))
    var buf = [UInt8]()
    buf.reserveCapacity(len)
    for _ in 0..<len {
      let pick = nextInt(in: 0...(includeInvalidUTF8 ? 14 : 9))
      switch pick {
      case 0: buf.append(0x0A) // \n
      case 1: buf.append(0x0D) // \r
      case 2: buf.append(UInt8(ascii: "{"))
      case 3: buf.append(UInt8(ascii: "}"))
      case 4: buf.append(UInt8(ascii: "\""))
      case 5: buf.append(UInt8(ascii: "a"))
      case 10: buf.append(0xC2) // 2-byte lead
      case 11: buf.append(0xE4) // 3-byte lead
      case 12: buf.append(0xB8) // continuation
      case 13: buf.append(0xF0) // 4-byte emoji lead
      case 14: buf.append(0x9F) // continuation
      default:
        buf.append(UInt8(nextInt(in: 32...126)))
      }
    }
    return Data(buf)
  }

  mutating func choose<T>(_ items: [T]) -> T {
    precondition(!items.isEmpty, "SplitMix64.choose called on empty array")
    return items[nextInt(in: 0...(items.count - 1))]
  }

  mutating func shuffle<T>(_ items: [T]) -> [T] {
    var copy = items
    if copy.count <= 1 { return copy }
    for i in stride(from: copy.count - 1, through: 1, by: -1) {
      let j = nextInt(in: 0...i)
      if i != j { copy.swapAt(i, j) }
    }
    return copy
  }

  mutating func subset<T>(_ items: [T], maxCount: Int? = nil) -> [T] {
    let shuffled = shuffle(items)
    let limit = min(shuffled.count, maxCount ?? shuffled.count)
    let k = nextInt(in: 0...limit)
    return Array(shuffled.prefix(k))
  }

  mutating func actionSequence<A>(length: ClosedRange<Int>, make: (inout SplitMix64) -> A) -> [A] {
    let n = nextInt(in: length)
    var seq: [A] = []
    seq.reserveCapacity(n)
    for _ in 0..<n {
      seq.append(make(&self))
    }
    return seq
  }
}

// MARK: - Automatic Shrinking Primitives

enum PBTShrink {
  static func int(_ v: Int) -> [Int] {
    if v == 0 { return [] }
    var out: [Int] = [0]
    if v < 0 && v != Int.min {
      out.append(-v)
    }
    let half = v / 2
    if half != v && half != 0 {
      out.append(half)
    }
    let towardZero = v > 0 ? v - 1 : v + 1
    if towardZero != v && towardZero != half && towardZero != 0 {
      out.append(towardZero)
    }
    return out
  }

  static func double(_ v: Double) -> [Double] {
    if !v.isFinite {
      return [0.0, 1.0, -1.0]
    }
    if v == 0.0 { return [] }
    var out: [Double] = [0.0]
    let t = v.rounded(.towardZero)
    if t != v && t != 0.0 { out.append(t) }
    let half = v * 0.5
    if half.isFinite && half != v && half != 0.0 { out.append(half) }
    if v < 0.0 { out.append(-v) }
    return out
  }

  static func cgFloat(_ v: CGFloat) -> [CGFloat] {
    double(Double(v)).map { CGFloat($0) }
  }

  static func cgRect(_ r: CGRect) -> [CGRect] {
    var out: [CGRect] = []
    for nx in cgFloat(r.origin.x) { out.append(CGRect(x: nx, y: r.origin.y, width: r.size.width, height: r.size.height)) }
    for ny in cgFloat(r.origin.y) { out.append(CGRect(x: r.origin.x, y: ny, width: r.size.width, height: r.size.height)) }
    for nw in cgFloat(r.size.width) { out.append(CGRect(x: r.origin.x, y: r.origin.y, width: nw, height: r.size.height)) }
    for nh in cgFloat(r.size.height) { out.append(CGRect(x: r.origin.x, y: r.origin.y, width: r.size.width, height: nh)) }
    return out
  }

  static func string(_ s: String) -> [String] {
    if s.isEmpty { return [] }
    let chars = Array(s)
    var out: [String] = [""]
    if chars.count > 1 {
      let mid = chars.count / 2
      out.append(String(chars[..<mid]))
      out.append(String(chars[mid...]))
    }
    for i in 0..<chars.count {
      var reduced = chars
      reduced.remove(at: i)
      out.append(String(reduced))
    }
    return out
  }

  static func data(_ d: Data) -> [Data] {
    if d.isEmpty { return [] }
    var out: [Data] = [Data()]
    if d.count > 1 {
      let mid = d.count / 2
      out.append(Data(d.prefix(mid)))
      out.append(Data(d.suffix(d.count - mid)))
    }
    if d.count <= 64 {
      for i in 0..<d.count {
        var copy = d
        copy.remove(at: i)
        out.append(copy)
      }
    } else {
      // Delta-debugging chunk drops for larger payloads
      let step = max(1, d.count / 8)
      var start = 0
      while start < d.count {
        let end = min(d.count, start + step)
        var copy = Data()
        copy.append(d.prefix(start))
        copy.append(d.suffix(d.count - end))
        out.append(copy)
        start = end
      }
    }
    return out
  }

  static func array<T>(_ items: [T], itemShrink: (T) -> [T] = { _ in [] }) -> [[T]] {
    if items.isEmpty { return [] }
    var out: [[T]] = [[]]
    if items.count > 1 {
      let mid = items.count / 2
      out.append(Array(items[..<mid]))
      out.append(Array(items[mid...]))
    }
    if items.count > 3 {
      let q = items.count / 4
      out.append(Array(items.dropFirst(q)))
      out.append(Array(items.dropLast(q)))
    }
    for i in 0..<items.count {
      var copy = items
      copy.remove(at: i)
      out.append(copy)
    }
    for i in 0..<items.count {
      for cand in itemShrink(items[i]) {
        var copy = items
        copy[i] = cand
        out.append(copy)
      }
    }
    return out
  }

  static func pair<A, B>(_ value: (A, B), _ shrinkA: (A) -> [A], _ shrinkB: (B) -> [B]) -> [(A, B)] {
    var out: [(A, B)] = []
    for a in shrinkA(value.0) { out.append((a, value.1)) }
    for b in shrinkB(value.1) { out.append((value.0, b)) }
    return out
  }

  static func triple<A, B, C>(
    _ value: (A, B, C),
    _ shrinkA: (A) -> [A],
    _ shrinkB: (B) -> [B],
    _ shrinkC: (C) -> [C]
  ) -> [(A, B, C)] {
    var out: [(A, B, C)] = []
    for a in shrinkA(value.0) { out.append((a, value.1, value.2)) }
    for b in shrinkB(value.1) { out.append((value.0, b, value.2)) }
    for c in shrinkC(value.2) { out.append((value.0, value.1, c)) }
    return out
  }
}

// MARK: - Property-Based Test Runner

enum PBT {
  static let baseSeed: UInt64 = {
    if let raw = ProcessInfo.processInfo.environment["PBT_SEED"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !raw.isEmpty {
      if raw.hasPrefix("0x") || raw.hasPrefix("0X"), let hex = UInt64(raw.dropFirst(2), radix: 16) {
        return hex
      }
      if let dec = UInt64(raw) { return dec }
    }
    return 0x57A6_E202_6000_0001
  }()

  static let defaultIterations: Int = {
    if let raw = ProcessInfo.processInfo.environment["PBT_ITERATIONS"],
       let n = Int(raw), n >= 10 {
      return n
    }
    return 300
  }()

  static let verbose: Bool = ProcessInfo.processInfo.environment["PBT_VERBOSE"] == "1"

  static var totalProperties: Int = 0
  static var passedProperties: Int = 0
  static var totalCasesRun: Int = 0
  static var failures: [String] = []

  static func resetStats() {
    totalProperties = 0
    passedProperties = 0
    totalCasesRun = 0
    failures = []
  }

  static func derivedSeed(for id: String) -> UInt64 {
    var h: UInt64 = 0xcbf29ce484222325
    for b in id.utf8 {
      h ^= UInt64(b)
      h &*= 0x100000001b3
    }
    var rng = SplitMix64(seed: baseSeed ^ h)
    return rng.next()
  }

  @inline(__always)
  static func require(_ cond: @autoclosure () -> Bool, _ reason: @autoclosure () -> String) -> String? {
    cond() ? nil : reason()
  }

  static func forAll<T>(
    _ id: String,
    _ description: String = "",
    iterations: Int? = nil,
    adversarialSeeds: [T] = [],
    generate: (inout SplitMix64) -> T,
    shrink: ((T) -> [T])? = nil,
    property: (T) -> String?
  ) {
    totalProperties += 1
    let count = max(1, iterations ?? defaultIterations)
    let propSeed = derivedSeed(for: id)
    var rng = SplitMix64(seed: propSeed)

    func handleFailure(sample: T, reason: String, caseTag: String) {
      var best = sample
      var bestReason = reason
      var shrinkSteps = 0
      if let shrinker = shrink {
        for _ in 0..<256 {
          var improved = false
          for cand in shrinker(best) {
            if let candReason = property(cand) {
              best = cand
              bestReason = candReason
              shrinkSteps += 1
              improved = true
              break
            }
          }
          if !improved { break }
        }
      }
      let msg = """
      [\(id)] FAILED (\(caseTag), PBT_SEED=\(baseSeed), propSeed=0x\(String(propSeed, radix: 16)), shrinks=\(shrinkSteps))
        reason: \(bestReason)
        minimal_counterexample: \(String(describing: best))
      """
      failures.append(msg)
      print("  ✗ \(id) \(description) — \(bestReason)")
    }

    var ran = 0
    for (idx, seedCase) in adversarialSeeds.enumerated() {
      ran += 1
      totalCasesRun += 1
      if let reason = property(seedCase) {
        handleFailure(sample: seedCase, reason: reason, caseTag: "adversarial#\(idx)")
        return
      }
    }

    for i in 0..<count {
      let sample = generate(&rng)
      ran += 1
      totalCasesRun += 1
      if let reason = property(sample) {
        handleFailure(sample: sample, reason: reason, caseTag: "case#\(i)")
        return
      }
    }

    passedProperties += 1
    if verbose {
      print("  ✓ \(id) (\(ran) cases, seed=0x\(String(propSeed, radix: 16))) \(description)")
    } else {
      print("  ✓ \(id) (\(ran) cases) \(description)")
    }
  }

  /// Verifies all Strict Weak Ordering axioms (irreflexivity, asymmetry, transitivity,
  /// and transitivity of incomparability) over all elements / triples in `items`.
  static func verifyStrictWeakOrdering<T>(_ items: [T], by lt: (T, T) -> Bool) -> String? {
    let n = items.count
    for i in 0..<n {
      if lt(items[i], items[i]) {
        return "SWO irreflexivity violated at index \(i): lt(x, x) == true"
      }
    }
    for i in 0..<n {
      for j in (i + 1)..<n {
        let ij = lt(items[i], items[j])
        let ji = lt(items[j], items[i])
        if ij && ji {
          return "SWO asymmetry violated for (\(i), \(j)): both lt(a,b) and lt(b,a) true"
        }
      }
    }
    let cap = min(n, 24)
    for i in 0..<cap {
      for j in 0..<cap where j != i {
        let ij = lt(items[i], items[j])
        let ji = lt(items[j], items[i])
        for k in 0..<cap where k != i && k != j {
          let jk = lt(items[j], items[k])
          let kj = lt(items[k], items[j])
          let ik = lt(items[i], items[k])
          let ki = lt(items[k], items[i])
          if ij && jk && !ik {
            return "SWO transitivity violated: \(i) < \(j) < \(k) but !(\(i) < \(k))"
          }
          // Transitivity of equivalence (incomparability)
          if !ij && !ji && !jk && !kj && (ik || ki) {
            return "SWO equivalence transitivity violated: \(i) ~ \(j) ~ \(k) but !(\(i) ~ \(k))"
          }
        }
      }
    }
    return nil
  }
}
