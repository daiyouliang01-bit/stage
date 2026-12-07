import Foundation

enum AgentActivityFeedTests {
  static func sig(_ id: String, streaming: Bool = false, unread: Int = 0, turn: String? = nil,
                  role: String? = nil, preview: String = "", updated: Double = 0) -> AgentSignal {
    AgentSignal(id: id, name: id, isStreaming: streaming, unreadCount: unread, lastTurnId: turn,
                lastTurnRole: role, lastAssistantPreview: preview, sessionUpdatedAt: updated)
  }

  static func run() {
    test("首轮只建基线，不产生事件") {
      var feed = AgentActivityFeed()
      let changed = feed.ingest([sig("claude", turn: "t1", role: "assistant", preview: "旧回复")], now: 100)
      check(!changed && feed.events.isEmpty, "启动时不刷旧消息")
    }

    test("新回复 / 完成 / 开始 / 新消息") {
      var feed = AgentActivityFeed()
      feed.ingest([sig("claude", turn: "t1", role: "user"), sig("omp", streaming: true), sig("wechat")], now: 100)
      feed.ingest([sig("claude", turn: "t2", role: "assistant", preview: "改好了"), sig("omp"), sig("wechat", unread: 2)], now: 110)
      let kinds = Set(feed.events.map(\.kind))
      check(kinds == [.replied, .finished, .message], "got \(kinds)")
      check(feed.events.first { $0.kind == .replied }?.text == "回复：改好了", "回复预览")
      check(feed.events.first { $0.kind == .message }?.text == "2 条新消息", "未读增量")
      feed.ingest([sig("claude", turn: "t2", role: "assistant"), sig("omp", streaming: true), sig("wechat", unread: 2)], now: 120)
      check(feed.events.first?.kind == .started, "再次开始执行排在最前")
    }

    test("滚动列表：实时状态在前，事件在后") {
      var feed = AgentActivityFeed()
      feed.ingest([sig("codex", turn: "a", role: "assistant")], now: 0)
      feed.ingest([sig("codex", turn: "b", role: "assistant", preview: "done")], now: 10)
      let signals = [sig("omp", streaming: true), sig("claude", turn: "x", role: "user", updated: 60),
                     sig("wechat", unread: 3), sig("codex", turn: "b", role: "assistant")]
      let items = feed.tickerItems(signals, now: 100)
      check(items.map(\.kind) == [.working, .thinking, .unread, .replied], "got \(items.map(\.kind))")
      let stale = feed.tickerItems([sig("claude", turn: "x", role: "user", updated: 0)], now: 500)
      check(!stale.contains { $0.kind == .thinking }, "会话 2 分钟没动就不算处理中")
    }

    test("事件 15 分钟后过期") {
      var feed = AgentActivityFeed()
      feed.ingest([sig("a", streaming: true)], now: 0)
      feed.ingest([sig("a")], now: 10)
      check(feed.events.count == 1, "已完成")
      feed.ingest([sig("a")], now: 10 + AgentActivityFeed.eventTTL + 1)
      check(feed.events.isEmpty, "过期清除")
    }
  }
}
