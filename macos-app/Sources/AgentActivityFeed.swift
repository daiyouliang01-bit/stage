import Foundation

enum ActivityPriority: Int, Comparable, Equatable, Sendable {
  case low = 0, normal = 1, high = 2, live = 3, urgent = 4
  static func < (l: ActivityPriority, r: ActivityPriority) -> Bool { l.rawValue < r.rawValue }
}

struct AgentSignal: Equatable, Sendable {
  let id, name: String; let isStreaming: Bool; let unreadCount: Int
  let lastTurnId, lastTurnRole: String?; let lastAssistantPreview: String; let sessionUpdatedAt: Double
}

struct UniversalAppSignal: Equatable, Sendable {
  var entityId, appName: String; var windowTitle = ""; var badgeLabel: String? = nil; var progressPct: Double? = nil
  var isBusy = false; var isStreaming = false; var unreadCount = 0
  var lastTurnId: String? = nil; var lastTurnRole: String? = nil; var lastAssistantPreview = ""; var sessionUpdatedAt = 0.0; var statusHint: String? = nil

  init(entityId: String, appName: String, windowTitle: String = "", badgeLabel: String? = nil, progressPct: Double? = nil,
       isBusy: Bool = false, isStreaming: Bool = false, unreadCount: Int = 0, lastTurnId: String? = nil,
       lastTurnRole: String? = nil, lastAssistantPreview: String = "", sessionUpdatedAt: Double = 0, statusHint: String? = nil) {
    self.entityId = entityId; self.appName = appName; self.windowTitle = windowTitle; self.badgeLabel = badgeLabel
    self.progressPct = progressPct; self.isBusy = isBusy; self.isStreaming = isStreaming; self.unreadCount = max(0, unreadCount)
    self.lastTurnId = lastTurnId; self.lastTurnRole = lastTurnRole; self.lastAssistantPreview = lastAssistantPreview
    self.sessionUpdatedAt = sessionUpdatedAt; self.statusHint = statusHint
  }
  init(from s: AgentSignal) {
    self.init(entityId: s.id, appName: s.name, isStreaming: s.isStreaming, unreadCount: s.unreadCount,
              lastTurnId: s.lastTurnId, lastTurnRole: s.lastTurnRole, lastAssistantPreview: s.lastAssistantPreview, sessionUpdatedAt: s.sessionUpdatedAt)
  }
}

struct AgentFeedItem: Identifiable, Equatable, Sendable {
  enum Kind: String, Equatable, Sendable {
    case error, working, progress, thinking, unread, replied, finished, started, message, ready, status
    var defaultPriority: ActivityPriority {
      switch self {
      case .error: return .urgent
      case .working, .progress, .thinking: return .live
      case .unread, .message: return .high
      case .replied, .finished, .started, .ready: return .normal
      case .status: return .low
      }
    }
  }
  let id, entityId, name: String; let kind: Kind; let text: String; let at: Double
  var priority: ActivityPriority; var seq: UInt64; var isLive: Bool; var repeatCount: Int

  init(id: String, entityId: String, name: String, kind: Kind, text: String, at: Double,
       priority: ActivityPriority? = nil, seq: UInt64 = 0, isLive: Bool = false, repeatCount: Int = 1) {
    self.id = id; self.entityId = entityId; self.name = name; self.kind = kind; self.text = text
    self.at = at.isFinite ? at : 0; self.priority = priority ?? kind.defaultPriority; self.seq = seq; self.isLive = isLive; self.repeatCount = max(1, repeatCount)
  }
}

struct ExtractedTitleActivity: Equatable, Sendable {
  let kind: AgentFeedItem.Kind; let priority: ActivityPriority; let summary: String
  let unreadCount: Int?; let progressPct: Double?; let isLive: Bool
}

private enum TitleSignalParser {
  private static let errorWords = ["error", "failed", "failure", "crash", "crashed", "exception", "rate limit", "429", "fatal", "失败", "错误", "崩溃", "限流"]
  private static let progressVerbs = ["downloading", "uploading", "exporting", "rendering", "installing", "updating", "syncing", "cloning", "copying", "moving", "extracting", "下载中", "上传中", "导出中", "渲染中", "安装中", "同步中"]
  private static let busyWords = ["building", "compiling", "running", "indexing", "testing", "analyzing", "thinking", "generating", "processing", "编译中", "构建中", "运行中", "生成中", "索引中", "处理中"]
  private static let doneWords = ["done", "completed", "succeeded", "finished", "passed", "已完成", "完成", "成功"]

  private static func isCJK(_ u: UnicodeScalar) -> Bool { (0x4E00...0x9FFF).contains(u.value) }
  private static func isWord(_ u: UnicodeScalar) -> Bool { CharacterSet.alphanumerics.contains(u) || isCJK(u) }
  private static func hasKw(_ lower: String, _ words: [String]) -> Bool {
    words.contains { w in
      if w.unicodeScalars.contains(where: isCJK) || w.contains(" ") { return lower.contains(w) }
      var start = lower.startIndex
      while let r = lower.range(of: w, range: start..<lower.endIndex) {
        let lOk = r.lowerBound == lower.startIndex || !(lower[lower.index(before: r.lowerBound)].unicodeScalars.last.map(isWord) ?? false)
        let rOk = r.upperBound == lower.endIndex || !(lower[r.upperBound].unicodeScalars.first.map(isWord) ?? false)
        if lOk && rOk { return true }
        start = lower.index(after: r.lowerBound)
      }
      return false
    }
  }
  private static func clip(_ s: String, _ n: Int = 34) -> String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.count <= n ? t : String(t.prefix(n - 1)) + "…" }
  private static func parsePercent(_ text: String) -> Double? {
    let b = Array(text.utf8), n = b.count
    for i in 0..<n {
      if b[i] == 37, i > 0 {
        var j = i - 1, dots = 0
        while j >= 0 && ((b[j] >= 48 && b[j] <= 57) || (b[j] == 46 && dots == 0)) { if b[j] == 46 { dots += 1 }; j -= 1 }
        if j < i - 1, let v = Double(String(decoding: b[(j + 1)..<i], as: UTF8.self)), v.isFinite, v >= 0, v <= 100 { return v }
      } else if (b[i] == 91 || b[i] == 40), i + 4 < n {
        let close: UInt8 = b[i] == 91 ? 93 : 41; var k = i + 1, slash = -1
        while k < n && b[k] != close && k - i <= 14 { if b[k] == 47 { slash = k }; k += 1 }
        if k < n && b[k] == close && slash > i + 1 && slash + 1 < k,
           let num = Int(String(decoding: b[(i + 1)..<slash], as: UTF8.self)),
           let den = Int(String(decoding: b[(slash + 1)..<k], as: UTF8.self)), den > 0, num >= 0, num <= den { return (Double(num) / Double(den)) * 100.0 }
      }
    }
    return nil
  }
  private static func parseUnread(_ text: String) -> Int? {
    let lower = text.lowercased(), b = Array(text.utf8), n = b.count
    for i in 0..<n where b[i] == 40 || b[i] == 91 {
      let close: UInt8 = b[i] == 40 ? 41 : 93; var j = i + 1
      while j < n && b[j] >= 48 && b[j] <= 57 { j += 1 }
      if j > i + 1 && j < n && b[j] == close, let v = Int(String(decoding: b[(i + 1)..<j], as: UTF8.self)), (1...999).contains(v) { return v }
    }
    for m in ["unread", "条未读", "条新消息"] {
      if let r = lower.range(of: m) {
        let d = String(lower[..<r.lowerBound].trimmingCharacters(in: .whitespaces).reversed().prefix(while: \.isNumber).reversed())
        if let v = Int(d), v > 0 { return min(9999, v) }
      }
    }
    for dot in ["• ", "· "] {
      if let r = text.range(of: dot), let v = Int(String(text[r.upperBound...].prefix(while: \.isNumber))), (1...999).contains(v) { return v }
    }
    return nil
  }

  static func extract(prevTitle: String?, currTitle: String, badgeLabel: String?, progressPct: Double?, isBusy: Bool) -> ExtractedTitleActivity? {
    let curr = currTitle.trimmingCharacters(in: .whitespacesAndNewlines), lower = curr.lowercased()
    let prev = prevTitle?.trimmingCharacters(in: .whitespacesAndNewlines), badge = badgeLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !curr.isEmpty && hasKw(lower, errorWords) { return .init(kind: .error, priority: .urgent, summary: clip(curr), unreadCount: nil, progressPct: nil, isLive: false) }
    let pct = progressPct.flatMap { ($0.isFinite && $0 >= 0 && $0 <= 100) ? $0 : nil } ?? parsePercent(curr)
    let hasProg = !curr.isEmpty && hasKw(lower, progressVerbs)
    if let p = pct, p < 100.0 || hasProg {
      let s = curr.isEmpty ? "进度 \(Int(p.rounded()))%" : (hasProg || curr.contains("%") ? clip(curr) : "\(clip(curr, 24)) \(Int(p.rounded()))%")
      return .init(kind: .progress, priority: .live, summary: s, unreadCount: nil, progressPct: p, isLive: true)
    }
    if hasProg { return .init(kind: .progress, priority: .live, summary: clip(curr), unreadCount: nil, progressPct: nil, isLive: true) }
    if isBusy || (!curr.isEmpty && hasKw(lower, busyWords)) { return .init(kind: .working, priority: .live, summary: curr.isEmpty ? "正在运行…" : clip(curr), unreadCount: nil, progressPct: nil, isLive: true) }
    if !badge.isEmpty {
      if let n = Int(String(badge.prefix(while: \.isNumber))), n > 0 {
        return .init(kind: .unread, priority: .high, summary: badge.hasSuffix("+") ? "\(badge) 未读" : "\(n) 条未读", unreadCount: min(9999, n), progressPct: nil, isLive: true)
      }
      return .init(kind: .unread, priority: .high, summary: "有新通知", unreadCount: 1, progressPct: nil, isLive: true)
    }
    if let u = parseUnread(curr) { return .init(kind: .unread, priority: .high, summary: "\(u) 条未读", unreadCount: u, progressPct: nil, isLive: true) }
    if !curr.isEmpty && hasKw(lower, doneWords) && (prev == nil || prev != curr) { return .init(kind: .finished, priority: .normal, summary: clip(curr), unreadCount: nil, progressPct: nil, isLive: false) }
    if let prev, !prev.isEmpty, prev != curr {
      let pl = prev.lowercased()
      if parsePercent(prev) != nil || hasKw(pl, progressVerbs) || hasKw(pl, busyWords) { return .init(kind: .finished, priority: .normal, summary: "已完成", unreadCount: nil, progressPct: nil, isLive: false) }
    }
    return nil
  }
}

func extractTitleActivity(prevTitle: String?, currTitle: String, badgeLabel: String? = nil, progressPct: Double? = nil, isBusy: Bool = false) -> ExtractedTitleActivity? {
  TitleSignalParser.extract(prevTitle: prevTitle, currTitle: currTitle, badgeLabel: badgeLabel, progressPct: progressPct, isBusy: isBusy)
}

struct AgentActivityFeed {
  private(set) var events: [AgentFeedItem] = []
  private var last: [String: AgentSignal] = [:], lastUniversal: [String: UniversalAppSignal] = [:]
  private var lastExtracted: [String: (AgentFeedItem.Kind, String)] = [:]
  private var hasBaseline = false, hasUniversalBaseline = false, nextSeq: UInt64 = 0

  static let eventTTL: Double = 15 * 60, maxEvents = 24, maxPerEntity = 3, thinkingWindow: Double = 120, coalesceCooldown: Double = 30

  static func extractTitleActivity(prevTitle: String?, currTitle: String, badgeLabel: String? = nil, progressPct: Double? = nil, isBusy: Bool = false) -> ExtractedTitleActivity? {
    TitleSignalParser.extract(prevTitle: prevTitle, currTitle: currTitle, badgeLabel: badgeLabel, progressPct: progressPct, isBusy: isBusy)
  }

  static func compareItems(_ a: AgentFeedItem, _ b: AgentFeedItem) -> Bool {
    if a.priority != b.priority { return a.priority > b.priority }
    if a.isLive != b.isLive { return a.isLive && !b.isLive }
    if a.at != b.at { return a.at > b.at }
    if a.seq != b.seq { return a.seq > b.seq }
    return a.entityId != b.entityId ? a.entityId < b.entityId : a.id < b.id
  }

  private static func fairSelect(_ list: [AgentFeedItem], maxPerEntity: Int, limit: Int) -> [AgentFeedItem] {
    guard limit > 0 else { return [] }
    var seenIds = Set<String>(), perEnt: [String: Int] = [:], capped: [AgentFeedItem] = []
    for it in list where seenIds.insert(it.id).inserted {
      let c = perEnt[it.entityId, default: 0]
      if c < maxPerEntity { perEnt[it.entityId] = c + 1; capped.append(it) }
    }
    var out: [AgentFeedItem] = [], picked = Set<Int>(), seenEnt = Set<String>()
    for (i, it) in capped.enumerated() where out.count < limit { if seenEnt.insert(it.entityId).inserted { picked.insert(i); out.append(it) } }
    for (i, it) in capped.enumerated() where out.count < limit && !picked.contains(i) { out.append(it) }
    return out
  }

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
    events = Self.fairSelect(added + events, maxPerEntity: Self.maxEvents, limit: Self.maxEvents)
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

  @discardableResult
  mutating func ingestUniversal(_ signals: [UniversalAppSignal], now: Double) -> Bool {
    let safeNow = now.isFinite ? now : 0
    events.removeAll { !$0.at.isFinite || (safeNow - $0.at) > Self.eventTTL }
    var seen = Set<String>()
    let unique = signals.filter { seen.insert($0.entityId).inserted }
    defer { lastUniversal = Dictionary(unique.map { ($0.entityId, $0) }, uniquingKeysWith: { a, _ in a }); hasUniversalBaseline = true }
    guard hasUniversalBaseline else {
      for s in unique { if let ex = TitleSignalParser.extract(prevTitle: nil, currTitle: s.windowTitle, badgeLabel: s.badgeLabel, progressPct: s.progressPct, isBusy: s.isBusy) { lastExtracted[s.entityId] = (ex.kind, ex.summary) } }
      return false
    }
    var changed = false
    func record(_ s: UniversalAppSignal, _ k: AgentFeedItem.Kind, _ txt: String, _ p: ActivityPriority? = nil) {
      changed = true; nextSeq &+= 1
      if let idx = events.firstIndex(where: { $0.entityId == s.entityId && $0.kind == k && abs(safeNow - $0.at) <= Self.coalesceCooldown }) {
        let old = events[idx]
        events[idx] = AgentFeedItem(id: old.id, entityId: old.entityId, name: s.appName, kind: k, text: txt, at: safeNow, priority: p ?? k.defaultPriority, seq: nextSeq, isLive: false, repeatCount: old.repeatCount + 1)
      } else {
        events.insert(AgentFeedItem(id: "\(s.entityId)-\(k.rawValue)-\(nextSeq)", entityId: s.entityId, name: s.appName, kind: k, text: txt, at: safeNow, priority: p ?? k.defaultPriority, seq: nextSeq), at: 0)
      }
    }
    for s in unique {
      let prev = lastUniversal[s.entityId]
      if let prev {
        if !prev.isStreaming && s.isStreaming { record(s, .started, "开始执行") }
        else if prev.isStreaming && !s.isStreaming { record(s, .finished, "已完成") }
        if s.lastTurnRole == "assistant", let tid = s.lastTurnId, tid != prev.lastTurnId { record(s, .replied, s.lastAssistantPreview.isEmpty ? "有新回复" : "回复：\(s.lastAssistantPreview)") }
        if s.unreadCount > prev.unreadCount { record(s, .message, "\(s.unreadCount - prev.unreadCount) 条新消息") }
      }
      if let ex = TitleSignalParser.extract(prevTitle: prev?.windowTitle, currTitle: s.windowTitle, badgeLabel: s.badgeLabel, progressPct: s.progressPct, isBusy: s.isBusy) {
        if lastExtracted[s.entityId].map({ $0.0 != ex.kind || $0.1 != ex.summary }) ?? true {
          lastExtracted[s.entityId] = (ex.kind, ex.summary)
          if ex.kind == .error || ex.kind == .finished || ex.kind == .progress || ex.kind == .unread { record(s, ex.kind, ex.summary, ex.priority) }
        }
      } else { lastExtracted.removeValue(forKey: s.entityId) }
      let hint = s.statusHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if !hint.isEmpty && hint != (prev?.statusHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") { record(s, .status, hint, .low) }
    }
    if changed { events.sort(by: Self.compareItems); events = Self.fairSelect(events, maxPerEntity: Self.maxPerEntity, limit: Self.maxEvents) }
    return changed
  }

  func universalTickerItems(_ signals: [UniversalAppSignal], now: Double, limit: Int = 8) -> [AgentFeedItem] {
    guard limit > 0 else { return [] }
    let safeNow = now.isFinite ? now : 0
    var seenSig = Set<String>(), workingIds = Set<String>(), cands: [AgentFeedItem] = []
    for s in signals where seenSig.insert(s.entityId).inserted {
      let ex = TitleSignalParser.extract(prevTitle: nil, currTitle: s.windowTitle, badgeLabel: s.badgeLabel, progressPct: s.progressPct, isBusy: s.isBusy)
      if s.isStreaming { workingIds.insert(s.entityId); cands.append(.init(id: "\(s.entityId)-working", entityId: s.entityId, name: s.appName, kind: .working, text: "正在执行…", at: safeNow, priority: .live, isLive: true)) }
      else if s.lastTurnRole == "user" && s.sessionUpdatedAt.isFinite && s.sessionUpdatedAt > 0 && safeNow >= s.sessionUpdatedAt && (safeNow - s.sessionUpdatedAt) < Self.thinkingWindow {
        cands.append(.init(id: "\(s.entityId)-thinking", entityId: s.entityId, name: s.appName, kind: .thinking, text: "处理中…", at: safeNow, priority: .live, isLive: true))
      }
      if let ex {
        switch ex.kind {
        case .error: cands.append(.init(id: "\(s.entityId)-live-error", entityId: s.entityId, name: s.appName, kind: .error, text: ex.summary, at: safeNow, priority: .urgent, isLive: true))
        case .progress: workingIds.insert(s.entityId); cands.append(.init(id: "\(s.entityId)-live-progress", entityId: s.entityId, name: s.appName, kind: .progress, text: ex.summary, at: safeNow, priority: .live, isLive: true))
        case .working where !s.isStreaming: workingIds.insert(s.entityId); cands.append(.init(id: "\(s.entityId)-live-working", entityId: s.entityId, name: s.appName, kind: .working, text: ex.summary, at: safeNow, priority: .live, isLive: true))
        case .unread:
          let cnt = max(s.unreadCount, ex.unreadCount ?? 0)
          cands.append(.init(id: "\(s.entityId)-unread", entityId: s.entityId, name: s.appName, kind: .unread, text: cnt > 0 ? "\(cnt) 条未读" : ex.summary, at: safeNow, priority: .high, isLive: true))
        default: break
        }
      } else if s.unreadCount > 0 { cands.append(.init(id: "\(s.entityId)-unread", entityId: s.entityId, name: s.appName, kind: .unread, text: "\(s.unreadCount) 条未读", at: safeNow, priority: .high, isLive: true)) }
      if let h = s.statusHint?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty { cands.append(.init(id: "\(s.entityId)-status", entityId: s.entityId, name: s.appName, kind: .status, text: h, at: safeNow, priority: .low)) }
    }
    cands.append(contentsOf: events.filter { !(workingIds.contains($0.entityId) && $0.kind == .started) })
    return Self.fairSelect(cands.sorted(by: Self.compareItems), maxPerEntity: limit, limit: limit)
  }

  private mutating func makeEvent(_ s: AgentSignal, _ kind: AgentFeedItem.Kind, _ text: String, _ now: Double) -> AgentFeedItem {
    nextSeq &+= 1; return AgentFeedItem(id: "\(s.id)-\(kind.rawValue)-\(nextSeq)", entityId: s.id, name: s.name, kind: kind, text: text, at: now, seq: nextSeq)
  }
  private func liveItem(_ s: AgentSignal, _ kind: AgentFeedItem.Kind, _ text: String) -> AgentFeedItem {
    AgentFeedItem(id: "\(s.id)-\(kind.rawValue)", entityId: s.id, name: s.name, kind: kind, text: text, at: 0, isLive: true)
  }
}

struct MarqueeFrame: Equatable, Sendable {
  let shouldScroll: Bool; let cycleWidth, primaryOffset, primaryX, secondaryX: Double; let repeatCount: Int
}

func computeMarqueeFrame(viewportWidth: Double, contentWidth: Double, gap: Double = 24, elapsed: Double, speed: Double = 28, alwaysMarquee: Bool = true) -> MarqueeFrame {
  let vw = (viewportWidth.isFinite && viewportWidth > 0) ? min(100_000, viewportWidth) : 140
  let cw = (contentWidth.isFinite && contentWidth > 0) ? min(1_000_000, contentWidth) : 0
  let g = (gap.isFinite && gap >= 0) ? min(10_000, gap) : 24, spd = (speed.isFinite && speed > 0) ? min(240, max(8, speed)) : 28
  let cycle = max(1.0, cw + g), shouldScroll = cw > 0 && (alwaysMarquee || cw > vw + 4.0)
  let rep = cw > 0 ? ((vw / cycle).isFinite ? min(64, max(2, Int(ceil(min(64.0, vw / cycle))) + 2)) : 2) : 1
  let off: Double
  if shouldScroll, elapsed.isFinite, elapsed > 0 {
    let raw = (elapsed.truncatingRemainder(dividingBy: cycle / spd) * spd).truncatingRemainder(dividingBy: cycle)
    off = (raw.isFinite && raw >= 0 && raw < cycle) ? raw : 0
  } else { off = 0 }
  return MarqueeFrame(shouldScroll: shouldScroll, cycleWidth: cycle, primaryOffset: off, primaryX: -off, secondaryX: cycle - off, repeatCount: rep)
}

func advanceMarqueePhase(phase: Double, dt: Double, cycle: Double, speed: Double) -> Double {
  guard cycle.isFinite, cycle >= 1.0 else { return 0 }
  let sp = (phase.isFinite && phase >= 0) ? phase.truncatingRemainder(dividingBy: cycle) : 0
  let spd = (speed.isFinite && speed > 0) ? min(240, max(8, speed)) : 28
  guard dt.isFinite, dt > 0 else { return sp }
  let next = (sp + min(3600.0, dt) * spd).truncatingRemainder(dividingBy: cycle)
  return (next.isFinite && next >= 0 && next < cycle) ? next : 0
}

func marqueeTrackX(tapX: Double, phase: Double, cycle: Double) -> Double {
  guard cycle.isFinite, cycle >= 1.0 else { return 0 }
  let x = (tapX.isFinite && tapX > 0) ? tapX : 0, p = (phase.isFinite && phase >= 0) ? phase.truncatingRemainder(dividingBy: cycle) : 0
  let raw = (x + p).truncatingRemainder(dividingBy: cycle)
  return (raw.isFinite && raw >= 0 && raw < cycle) ? raw : 0
}
