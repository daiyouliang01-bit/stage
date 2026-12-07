import Foundation

/// 顶栏 Agent 动态（纯逻辑，可单测）：每轮输入各 Agent / 聊天 App 的状态信号，
/// 与上一轮对比产生事件（回复了 / 已完成 / 开始执行 / 新消息），再与实时状态（执行中 / 处理中 / 未读）
/// 合成滚动通知列表。首轮只建立基线、不产生事件，避免启动时刷一堆旧消息。
struct AgentSignal: Equatable {
  let id: String
  let name: String
  let isStreaming: Bool
  let unreadCount: Int
  /// 会话最后一轮的 ID 与角色（"user" / "assistant"），没有会话记录时为 nil
  let lastTurnId: String?
  let lastTurnRole: String?
  let lastAssistantPreview: String
  /// 会话文件最近修改时间（秒）
  let sessionUpdatedAt: Double
}

struct AgentFeedItem: Identifiable, Equatable {
  enum Kind: String { case working, thinking, unread, replied, finished, started, message }
  let id: String
  let entityId: String
  let name: String
  let kind: Kind
  let text: String
  let at: Double
}

struct AgentActivityFeed {
  private(set) var events: [AgentFeedItem] = []
  private var last: [String: AgentSignal] = [:]
  private var hasBaseline = false

  /// 事件保留时长与条数
  static let eventTTL: Double = 15 * 60
  static let maxEvents = 12
  /// 最后一轮是用户消息、且会话文件 2 分钟内还在变 → 视为「处理中」
  static let thinkingWindow: Double = 120

  /// 返回本轮是否产生了新事件
  @discardableResult
  mutating func ingest(_ signals: [AgentSignal], now: Double) -> Bool {
    defer {
      last = Dictionary(signals.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      hasBaseline = true
    }
    events.removeAll { now - $0.at > Self.eventTTL }
    guard hasBaseline else { return false }
    var added: [AgentFeedItem] = []
    for s in signals {
      guard let prev = last[s.id] else { continue }
      if !prev.isStreaming && s.isStreaming {
        added.append(item(s, .started, "开始执行", now))
      } else if prev.isStreaming && !s.isStreaming {
        added.append(item(s, .finished, "已完成", now))
      }
      if s.lastTurnRole == "assistant", let tid = s.lastTurnId, tid != prev.lastTurnId {
        let preview = s.lastAssistantPreview.isEmpty ? "有新回复" : "回复：\(s.lastAssistantPreview)"
        added.append(item(s, .replied, preview, now))
      }
      if s.unreadCount > prev.unreadCount {
        added.append(item(s, .message, "\(s.unreadCount - prev.unreadCount) 条新消息", now))
      }
    }
    guard !added.isEmpty else { return false }
    events = Array((added + events).prefix(Self.maxEvents))
    return true
  }

  /// 滚动列表：实时状态在前（执行中 > 处理中 > 未读），再接最近事件（新的在前），最多 limit 条
  func tickerItems(_ signals: [AgentSignal], now: Double, limit: Int = 8) -> [AgentFeedItem] {
    var live: [AgentFeedItem] = []
    for s in signals where s.isStreaming {
      live.append(liveItem(s, .working, "正在执行…"))
    }
    for s in signals where !s.isStreaming && s.lastTurnRole == "user" && now - s.sessionUpdatedAt < Self.thinkingWindow {
      live.append(liveItem(s, .thinking, "处理中…"))
    }
    for s in signals where s.unreadCount > 0 {
      live.append(liveItem(s, .unread, "\(s.unreadCount) 条未读"))
    }
    let liveIds = Set(live.map(\.entityId))
    // 正在执行的 Agent 不再重复显示它的「开始执行」事件
    let recent = events.filter { !(liveIds.contains($0.entityId) && $0.kind == .started) }
    return Array((live + recent).prefix(limit))
  }

  private func item(_ s: AgentSignal, _ kind: AgentFeedItem.Kind, _ text: String, _ now: Double) -> AgentFeedItem {
    AgentFeedItem(id: "\(s.id)-\(kind.rawValue)-\(Int(now))", entityId: s.id, name: s.name, kind: kind, text: text, at: now)
  }

  /// 实时状态用稳定 ID、不带时间，状态不变时列表保持相等，不会每轮都触发界面刷新
  private func liveItem(_ s: AgentSignal, _ kind: AgentFeedItem.Kind, _ text: String) -> AgentFeedItem {
    AgentFeedItem(id: "\(s.id)-\(kind.rawValue)", entityId: s.id, name: s.name, kind: kind, text: text, at: 0)
  }
}
