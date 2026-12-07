import Foundation

/// 聚焦左栏排序（纯逻辑，可单测）。
/// 分组：① 正在输出 / 有未读 / 前台 → ② 运行且有窗口 → ③ 运行无窗口 → ④ 未运行；
/// 组内按「常用分」（使用次数按半衰期衰减，即 frecency）降序，再按最近活跃、名称。
struct FocusUsageStat: Codable, Equatable {
  var score: Double
  var last: Double
}

struct FocusRailCandidate {
  let id: String
  let name: String
  let isActive: Bool
  let isStreaming: Bool
  let unreadCount: Int
  let isRunning: Bool
  let hasWindow: Bool
  let lastActiveAt: Double
}

enum FocusRailOrder {
  /// 常用分半衰期：3 天不用，分数减半
  static let halfLifeSeconds: Double = 3 * 86_400

  static func decayedScore(_ stat: FocusUsageStat?, now: Double) -> Double {
    guard let stat else { return 0 }
    let dt = max(0, now - stat.last)
    return stat.score * pow(0.5, dt / halfLifeSeconds)
  }

  /// 记一次使用：旧分衰减到现在再 +1
  static func bump(_ stat: FocusUsageStat?, now: Double) -> FocusUsageStat {
    FocusUsageStat(score: decayedScore(stat, now: now) + 1, last: now)
  }

  static func group(_ c: FocusRailCandidate) -> Int {
    if c.isStreaming || c.unreadCount > 0 || c.isActive { return 0 }
    if c.isRunning && c.hasWindow { return 1 }
    if c.isRunning { return 2 }
    return 3
  }

  static func order(_ items: [FocusRailCandidate], usage: [String: FocusUsageStat], now: Double) -> [String] {
    items.sorted { a, b in
      let ga = group(a), gb = group(b)
      if ga != gb { return ga < gb }
      let sa = decayedScore(usage[a.id], now: now), sb = decayedScore(usage[b.id], now: now)
      if abs(sa - sb) > 0.001 { return sa > sb }
      if a.lastActiveAt != b.lastActiveAt { return a.lastActiveAt > b.lastActiveAt }
      return a.name.localizedStandardCompare(b.name) == .orderedAscending
    }.map(\.id)
  }

  /// 使用记录只保留分数最高的 limit 条，避免无限增长
  static func pruned(_ usage: [String: FocusUsageStat], now: Double, limit: Int = 80) -> [String: FocusUsageStat] {
    guard usage.count > limit else { return usage }
    let keep = usage.sorted { decayedScore($0.value, now: now) > decayedScore($1.value, now: now) }.prefix(limit)
    return Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
  }
}
