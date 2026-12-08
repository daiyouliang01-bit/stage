import Foundation

struct AgentSignal: Equatable {
  let id, name: String; let isStreaming: Bool; let unreadCount: Int
  let lastTurnId, lastTurnRole: String?; let lastAssistantPreview: String; let sessionUpdatedAt: Double
}

struct AgentFeedItem: Identifiable, Equatable {
  enum Kind: String { case working, thinking, unread, replied, finished, started, message }
  let id, entityId, name: String; let kind: Kind; let text: String; let at: Double
}

struct AgentActivityFeed {
  private(set) var events: [AgentFeedItem] = []
  private var last: [String: AgentSignal] = [:]
  private var hasBaseline = false
  private var nextSeq: UInt64 = 0

  static let eventTTL: Double = 15 * 60, maxEvents = 12, thinkingWindow: Double = 120

  @discardableResult
  mutating func ingest(_ signals: [AgentSignal], now: Double) -> Bool {
    defer { last = Dictionary(signals.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }); hasBaseline = true }
    let safeNow = now.isFinite ? now : 0
    events.removeAll { !$0.at.isFinite || (safeNow - $0.at) > Self.eventTTL }
    guard hasBaseline else { return false }
    var added: [AgentFeedItem] = []
    for s in signals {
      guard let prev = last[s.id] else { continue }
      if !prev.isStreaming && s.isStreaming { added.append(makeEvent(s, .started, "开始执行", safeNow)) }
      else if prev.isStreaming && !s.isStreaming { added.append(makeEvent(s, .finished, "已完成", safeNow)) }
      if s.lastTurnRole == "assistant", let tid = s.lastTurnId, tid != prev.lastTurnId {
        added.append(makeEvent(s, .replied, s.lastAssistantPreview.isEmpty ? "有新回复" : "回复：\(s.lastAssistantPreview)", safeNow))
      }
      if s.unreadCount > prev.unreadCount { added.append(makeEvent(s, .message, "\(s.unreadCount - prev.unreadCount) 条新消息", safeNow)) }
    }
    guard !added.isEmpty else { return false }
    events = Array((added + events).prefix(Self.maxEvents))
    return true
  }

  func tickerItems(_ signals: [AgentSignal], now: Double, limit: Int = 8) -> [AgentFeedItem] {
    guard limit > 0 else { return [] }
    var seen = Set<String>(), live: [AgentFeedItem] = [], workingIds = Set<String>()
    let unique = signals.filter { seen.insert($0.id).inserted }
    for s in unique where s.isStreaming { workingIds.insert(s.id); live.append(liveItem(s, .working, "正在执行…")) }
    for s in unique where !s.isStreaming && s.lastTurnRole == "user" && s.sessionUpdatedAt.isFinite
      && s.sessionUpdatedAt > 0 && now.isFinite && now >= s.sessionUpdatedAt && (now - s.sessionUpdatedAt) < Self.thinkingWindow {
      live.append(liveItem(s, .thinking, "处理中…"))
    }
    for s in unique where s.unreadCount > 0 { live.append(liveItem(s, .unread, "\(s.unreadCount) 条未读")) }
    let recent = events.filter { !(workingIds.contains($0.entityId) && $0.kind == .started) }
    return Array((live + recent).prefix(limit))
  }

  private mutating func makeEvent(_ s: AgentSignal, _ kind: AgentFeedItem.Kind, _ text: String, _ now: Double) -> AgentFeedItem {
    nextSeq &+= 1
    return AgentFeedItem(id: "\(s.id)-\(kind.rawValue)-\(nextSeq)", entityId: s.id, name: s.name, kind: kind, text: text, at: now)
  }

  private func liveItem(_ s: AgentSignal, _ kind: AgentFeedItem.Kind, _ text: String) -> AgentFeedItem {
    AgentFeedItem(id: "\(s.id)-\(kind.rawValue)", entityId: s.id, name: s.name, kind: kind, text: text, at: 0)
  }
}
