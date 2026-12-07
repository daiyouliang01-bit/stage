import Foundation

enum FocusRailOrderTests {
  static func make(_ id: String, active: Bool = false, streaming: Bool = false, unread: Int = 0,
                   running: Bool = true, window: Bool = true, last: Double = 0) -> FocusRailCandidate {
    FocusRailCandidate(id: id, name: id, isActive: active, isStreaming: streaming, unreadCount: unread,
                       isRunning: running, hasWindow: window, lastActiveAt: last)
  }

  static func run() {
    let now = 1_000_000.0

    test("分组：活动 > 有窗口 > 无窗口 > 未运行") {
      let items = [make("off", running: false, window: false), make("bg", window: false),
                   make("win"), make("busy", streaming: true), make("msg", unread: 2)]
      let ids = FocusRailOrder.order(items, usage: [:], now: now)
      check(Set(ids.prefix(2)) == ["busy", "msg"], "正在输出和有未读的在最前")
      check(Array(ids.suffix(3)) == ["win", "bg", "off"], "有窗口 → 无窗口 → 未运行")
    }

    test("组内按常用分排序") {
      var usage: [String: FocusUsageStat] = [:]
      for _ in 0..<5 { usage["often"] = FocusRailOrder.bump(usage["often"], now: now) }
      usage["once"] = FocusRailOrder.bump(nil, now: now)
      let ids = FocusRailOrder.order([make("never", last: now), make("once"), make("often")], usage: usage, now: now)
      check(ids == ["often", "once", "never"], "用得多的在前，没用过的按最近活跃排后")
    }

    test("常用分按 3 天半衰") {
      let s = FocusUsageStat(score: 4, last: now)
      let later = FocusRailOrder.decayedScore(s, now: now + FocusRailOrder.halfLifeSeconds)
      check(abs(later - 2) < 0.0001, "3 天后减半")
      let bumped = FocusRailOrder.bump(s, now: now + FocusRailOrder.halfLifeSeconds)
      check(abs(bumped.score - 3) < 0.0001, "衰减后再 +1")
    }

    test("久未使用的会被新常用超过") {
      let usage = ["old": FocusUsageStat(score: 10, last: now - 20 * 86_400),
                   "new": FocusUsageStat(score: 2, last: now)]
      let ids = FocusRailOrder.order([make("old"), make("new")], usage: usage, now: now)
      check(ids == ["new", "old"], "20 天前的 10 分衰减到不足 2 分")
    }

    test("使用记录上限") {
      var usage: [String: FocusUsageStat] = [:]
      for i in 0..<100 { usage["a\(i)"] = FocusUsageStat(score: Double(i), last: now) }
      let p = FocusRailOrder.pruned(usage, now: now, limit: 80)
      check(p.count == 80 && p["a99"] != nil && p["a0"] == nil, "只留分数最高的 80 条")
    }
  }
}
