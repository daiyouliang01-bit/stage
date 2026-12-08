import Foundation

struct FocusUsageStat: Codable, Equatable { var score: Double; var last: Double }

struct FocusRailCandidate {
  let id, name: String; let isActive, isStreaming: Bool; let unreadCount: Int
  let isRunning, hasWindow: Bool; let lastActiveAt: Double
}

enum FocusRailOrder {
  static let halfLifeSeconds: Double = 3 * 86_400

  static func decayedScore(_ stat: FocusUsageStat?, now: Double) -> Double {
    guard let stat, stat.score.isFinite, stat.last.isFinite, now.isFinite, stat.score > 0 else { return 0 }
    let v = stat.score * pow(0.5, max(0, now - stat.last) / halfLifeSeconds)
    return v.isFinite ? v : 0
  }

  static func bump(_ stat: FocusUsageStat?, now: Double) -> FocusUsageStat {
    let t = now.isFinite ? now : 0
    return FocusUsageStat(score: decayedScore(stat, now: t) + 1, last: t)
  }

  static func group(_ c: FocusRailCandidate) -> Int {
    (c.isStreaming || c.unreadCount > 0 || c.isActive) ? 0 : (c.isRunning ? (c.hasWindow ? 1 : 2) : 3)
  }

  static func compare(_ a: FocusRailCandidate, _ b: FocusRailCandidate, usage: [String: FocusUsageStat], now: Double) -> Bool {
    let ga = group(a), gb = group(b); if ga != gb { return ga < gb }
    let ba = scoreBucket(decayedScore(usage[a.id], now: now)), bb = scoreBucket(decayedScore(usage[b.id], now: now))
    if ba != bb { return ba > bb }
    let la = a.lastActiveAt.isFinite ? a.lastActiveAt : -Double.infinity, lb = b.lastActiveAt.isFinite ? b.lastActiveAt : -Double.infinity
    if la != lb { return la > lb }
    let cmp = a.name.localizedStandardCompare(b.name)
    return cmp != .orderedSame ? (cmp == .orderedAscending) : (a.id < b.id)
  }

  static func order(_ items: [FocusRailCandidate], usage: [String: FocusUsageStat], now: Double) -> [String] {
    items.map { ($0, group($0), scoreBucket(decayedScore(usage[$0.id], now: now)), $0.lastActiveAt.isFinite ? $0.lastActiveAt : -Double.infinity) }
      .sorted { a, b in
        if a.1 != b.1 { return a.1 < b.1 }; if a.2 != b.2 { return a.2 > b.2 }; if a.3 != b.3 { return a.3 > b.3 }
        let cmp = a.0.name.localizedStandardCompare(b.0.name)
        return cmp != .orderedSame ? (cmp == .orderedAscending) : (a.0.id < b.0.id)
      }.map(\.0.id)
  }

  static func pruned(_ usage: [String: FocusUsageStat], now: Double, limit: Int = 80) -> [String: FocusUsageStat] {
    guard limit > 0 else { return [:] }
    guard usage.count > limit else { return usage }
    let keep = usage.sorted {
      let sa = scoreBucket(decayedScore($0.value, now: now)), sb = scoreBucket(decayedScore($1.value, now: now))
      return sa != sb ? sa > sb : $0.key < $1.key
    }.prefix(limit)
    return Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
  }

  private static func scoreBucket(_ score: Double) -> Int64 {
    guard score.isFinite, score > 0 else { return 0 }
    let s = (score * 1000.0).rounded()
    return (!s.isFinite || s >= Double(Int64.max)) ? Int64.max : (s <= Double(Int64.min) ? Int64.min : Int64(s))
  }
}
