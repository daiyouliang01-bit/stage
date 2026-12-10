import Foundation

enum ActivityPriority: Int, Comparable, Equatable, Sendable { case low = 0, normal = 1, high = 2, live = 3, urgent = 4; static func < (l: Self, r: Self) -> Bool { l.rawValue < r.rawValue } }
struct AgentSignal: Equatable, Sendable { let id, name: String; let isStreaming: Bool; let unreadCount: Int; let lastTurnId, lastTurnRole: String?; let lastAssistantPreview: String; let sessionUpdatedAt: Double }
struct UniversalAppSignal: Equatable, Sendable {
  var entityId, appName: String; var windowTitle = ""; var badgeLabel: String? = nil; var progressPct: Double? = nil; var isBusy = false, isStreaming = false; var unreadCount = 0; var lastTurnId: String? = nil, lastTurnRole: String? = nil; var lastAssistantPreview = ""; var sessionUpdatedAt = 0.0; var statusHint: String? = nil
  init(entityId: String, appName: String, windowTitle: String = "", badgeLabel: String? = nil, progressPct: Double? = nil, isBusy: Bool = false, isStreaming: Bool = false, unreadCount: Int = 0, lastTurnId: String? = nil, lastTurnRole: String? = nil, lastAssistantPreview: String = "", sessionUpdatedAt: Double = 0, statusHint: String? = nil) {
    (self.entityId, self.appName, self.windowTitle, self.badgeLabel, self.progressPct, self.isBusy, self.isStreaming, self.unreadCount, self.lastTurnId, self.lastTurnRole, self.lastAssistantPreview, self.sessionUpdatedAt, self.statusHint) = (entityId, appName, windowTitle, badgeLabel, progressPct, isBusy, isStreaming, max(0, unreadCount), lastTurnId, lastTurnRole, lastAssistantPreview, sessionUpdatedAt, statusHint)
  }
  init(from s: AgentSignal) { self.init(entityId: s.id, appName: s.name, isStreaming: s.isStreaming, unreadCount: s.unreadCount, lastTurnId: s.lastTurnId, lastTurnRole: s.lastTurnRole, lastAssistantPreview: s.lastAssistantPreview, sessionUpdatedAt: s.sessionUpdatedAt) }
}
struct AgentFeedItem: Identifiable, Equatable, Sendable {
  enum Kind: String, Equatable, Sendable {
    case error, working, progress, thinking, unread, replied, finished, started, message, ready, status
    var defaultPriority: ActivityPriority { switch self { case .error: return .urgent; case .working, .progress, .thinking: return .live; case .unread, .message: return .high; case .replied, .finished, .started, .ready: return .normal; case .status: return .low } }
  }
  let id, entityId, name: String; let kind: Kind; let text: String; let at: Double; var priority: ActivityPriority; var seq: UInt64; var isLive: Bool; var repeatCount: Int
  init(id: String, entityId: String, name: String, kind: Kind, text: String, at: Double, priority: ActivityPriority? = nil, seq: UInt64 = 0, isLive: Bool = false, repeatCount: Int = 1) {
    (self.id, self.entityId, self.name, self.kind, self.text, self.at, self.priority, self.seq, self.isLive, self.repeatCount) = (id, entityId, name, kind, text, at.isFinite ? at : 0, priority ?? kind.defaultPriority, seq, isLive, max(1, repeatCount))
  }
}
struct ExtractedTitleActivity: Equatable, Sendable { let kind: AgentFeedItem.Kind; let priority: ActivityPriority; let summary: String; let unreadCount: Int?; let progressPct: Double?; let isLive: Bool }

private enum TitleSignalParser {
  private static let errKw = ["error", "failed", "failure", "crash", "crashed", "exception", "rate limit", "429", "fatal", "失败", "错误", "崩溃", "限流"]
  private static let progKw = ["downloading", "uploading", "exporting", "rendering", "installing", "updating", "syncing", "cloning", "copying", "moving", "extracting", "下载中", "上传中", "导出中", "渲染中", "安装中", "同步中"]
  private static let busyKw = ["building", "compiling", "running", "indexing", "testing", "analyzing", "thinking", "generating", "processing", "编译中", "构建中", "运行中", "生成中", "索引中", "处理中"]
  private static let doneKw = ["done", "completed", "succeeded", "finished", "passed", "已完成", "完成", "成功"]
  private static func isCJK(_ u: UnicodeScalar) -> Bool { (0x4E00...0x9FFF).contains(u.value) }
  private static func isWord(_ u: UnicodeScalar) -> Bool { CharacterSet.alphanumerics.contains(u) || isCJK(u) }
  private static func clip(_ s: String, _ n: Int = 34) -> String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.count <= n ? t : String(t.prefix(n - 1)) + "…" }
  private static func hasKw(_ lower: String, _ words: [String]) -> Bool {
    words.contains { w in
      if w.unicodeScalars.contains(where: isCJK) || w.contains(" ") { return lower.contains(w) }
      var st = lower.startIndex
      while let r = lower.range(of: w, range: st..<lower.endIndex) {
        let lOk = r.lowerBound == lower.startIndex || !(lower[lower.index(before: r.lowerBound)].unicodeScalars.last.map(isWord) ?? false)
        let rOk = r.upperBound == lower.endIndex || !(lower[r.upperBound].unicodeScalars.first.map(isWord) ?? false)
        if lOk && rOk { return true }; st = lower.index(after: r.lowerBound)
      }
      return false
    }
  }
  private static func parsePercent(_ text: String) -> Double? {
    let b = Array(text.utf8), n = b.count
    for i in 0..<n {
      if b[i] == 37, i > 0 {
        var j = i - 1, dots = 0; while j >= 0 && ((b[j] >= 48 && b[j] <= 57) || (b[j] == 46 && dots == 0)) { if b[j] == 46 { dots += 1 }; j -= 1 }
        if j < i - 1, let v = Double(String(decoding: b[(j + 1)..<i], as: UTF8.self)), v.isFinite, v >= 0, v <= 100 { return v }
      } else if (b[i] == 91 || b[i] == 40), i + 4 < n {
        let close: UInt8 = b[i] == 91 ? 93 : 41; var k = i + 1, sl = -1; while k < n && b[k] != close && k - i <= 14 { if b[k] == 47 { sl = k }; k += 1 }
        if k < n && b[k] == close && sl > i + 1 && sl + 1 < k, let num = Int(String(decoding: b[(i + 1)..<sl], as: UTF8.self)), let den = Int(String(decoding: b[(sl + 1)..<k], as: UTF8.self)), den > 0, num >= 0, num <= den { return (Double(num) / Double(den)) * 100 }
      }
    }
    return nil
  }
  private static func parseUnread(_ text: String) -> Int? {
    let lower = text.lowercased(), b = Array(text.utf8), n = b.count
    for i in 0..<n where b[i] == 40 || b[i] == 91 {
      let close: UInt8 = b[i] == 40 ? 41 : 93; var j = i + 1; while j < n && b[j] >= 48 && b[j] <= 57 { j += 1 }
      if j > i + 1 && j < n && b[j] == close, let v = Int(String(decoding: b[(i + 1)..<j], as: UTF8.self)), (1...999).contains(v) { return v }
    }
    for m in ["unread", "条未读", "条新消息"] { if let r = lower.range(of: m), let v = Int(String(lower[..<r.lowerBound].trimmingCharacters(in: .whitespaces).reversed().prefix(while: \.isNumber).reversed())), v > 0 { return min(9999, v) } }
    for dot in ["• ", "· "] { if let r = text.range(of: dot), let v = Int(String(text[r.upperBound...].prefix(while: \.isNumber))), (1...999).contains(v) { return v } }
    return nil
  }
  static func extract(prevTitle: String?, currTitle: String, badgeLabel: String?, progressPct: Double?, isBusy: Bool) -> ExtractedTitleActivity? {
    let curr = currTitle.trimmingCharacters(in: .whitespacesAndNewlines), lower = curr.lowercased(), prev = prevTitle?.trimmingCharacters(in: .whitespacesAndNewlines), badge = badgeLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !curr.isEmpty && hasKw(lower, errKw) { return .init(kind: .error, priority: .urgent, summary: clip(curr), unreadCount: nil, progressPct: nil, isLive: false) }
    let pct = progressPct.flatMap { ($0.isFinite && $0 >= 0 && $0 <= 100) ? $0 : nil } ?? parsePercent(curr), hasProg = !curr.isEmpty && hasKw(lower, progKw)
    if let p = pct, p < 100 || hasProg { return .init(kind: .progress, priority: .live, summary: curr.isEmpty ? "进度 \(Int(p.rounded()))%" : (hasProg || curr.contains("%") ? clip(curr) : "\(clip(curr, 24)) \(Int(p.rounded()))%"), unreadCount: nil, progressPct: p, isLive: true) }
    if hasProg { return .init(kind: .progress, priority: .live, summary: clip(curr), unreadCount: nil, progressPct: nil, isLive: true) }
    if isBusy || (!curr.isEmpty && hasKw(lower, busyKw)) { return .init(kind: .working, priority: .live, summary: curr.isEmpty ? "正在运行…" : clip(curr), unreadCount: nil, progressPct: nil, isLive: true) }
    if !badge.isEmpty { if let n = Int(String(badge.prefix(while: \.isNumber))), n > 0 { return .init(kind: .unread, priority: .high, summary: badge.hasSuffix("+") ? "\(badge) 未读" : "\(n) 条未读", unreadCount: min(9999, n), progressPct: nil, isLive: true) }; return .init(kind: .unread, priority: .high, summary: "有新通知", unreadCount: 1, progressPct: nil, isLive: true) }
    if let u = parseUnread(curr) { return .init(kind: .unread, priority: .high, summary: "\(u) 条未读", unreadCount: u, progressPct: nil, isLive: true) }
    if !curr.isEmpty && hasKw(lower, doneKw) && (prev == nil || prev != curr) { return .init(kind: .finished, priority: .normal, summary: clip(curr), unreadCount: nil, progressPct: nil, isLive: false) }
    if let prev, !prev.isEmpty, prev != curr { let pl = prev.lowercased(); if parsePercent(prev) != nil || hasKw(pl, progKw) || hasKw(pl, busyKw) { return .init(kind: .finished, priority: .normal, summary: "已完成", unreadCount: nil, progressPct: nil, isLive: false) } }
    return nil
  }
}
func extractTitleActivity(prevTitle: String?, currTitle: String, badgeLabel: String? = nil, progressPct: Double? = nil, isBusy: Bool = false) -> ExtractedTitleActivity? { TitleSignalParser.extract(prevTitle: prevTitle, currTitle: currTitle, badgeLabel: badgeLabel, progressPct: progressPct, isBusy: isBusy) }

struct AgentActivityFeed {
  private(set) var events: [AgentFeedItem] = []
  private var last: [String: AgentSignal] = [:], lastUniversal: [String: UniversalAppSignal] = [:], lastExtracted: [String: (AgentFeedItem.Kind, String)] = [:], hasBaseline = false, hasUniversalBaseline = false, nextSeq: UInt64 = 0
  static let eventTTL: Double = 15 * 60, maxEvents = 24, maxPerEntity = 3, thinkingWindow: Double = 120, coalesceCooldown: Double = 30
  static func extractTitleActivity(prevTitle: String?, currTitle: String, badgeLabel: String? = nil, progressPct: Double? = nil, isBusy: Bool = false) -> ExtractedTitleActivity? { TitleSignalParser.extract(prevTitle: prevTitle, currTitle: currTitle, badgeLabel: badgeLabel, progressPct: progressPct, isBusy: isBusy) }
  static func compareItems(_ a: AgentFeedItem, _ b: AgentFeedItem) -> Bool {
    if a.priority != b.priority { return a.priority > b.priority }; if a.isLive != b.isLive { return a.isLive && !b.isLive }
    if a.at != b.at { return a.at > b.at }; if a.seq != b.seq { return a.seq > b.seq }; return a.entityId != b.entityId ? a.entityId < b.entityId : a.id < b.id
  }
  private static func fairSelect(_ list: [AgentFeedItem], maxPerEntity: Int, limit: Int) -> [AgentFeedItem] {
    guard limit > 0 else { return [] }; var seenIds = Set<String>(), perEnt: [String: Int] = [:], capped: [AgentFeedItem] = []
    for it in list where seenIds.insert(it.id).inserted { let c = perEnt[it.entityId, default: 0]; if c < maxPerEntity { perEnt[it.entityId] = c + 1; capped.append(it) } }
    var out: [AgentFeedItem] = [], picked = Set<Int>(), seenEnt = Set<String>()
    for (i, it) in capped.enumerated() where out.count < limit { if seenEnt.insert(it.entityId).inserted { picked.insert(i); out.append(it) } }
    for (i, it) in capped.enumerated() where out.count < limit && !picked.contains(i) { out.append(it) }; return out
  }
  private static func diffTransitions(_ pS: Bool, _ cS: Bool, _ pT: String?, _ cR: String?, _ cT: String?, _ prev: String, _ pU: Int, _ cU: Int) -> [(AgentFeedItem.Kind, String)] {
    var out: [(AgentFeedItem.Kind, String)] = []; if !pS && cS { out.append((.started, "开始执行")) } else if pS && !cS { out.append((.finished, "已完成")) }
    if cR == "assistant", let tid = cT, tid != pT { out.append((.replied, prev.isEmpty ? "有新回复" : "回复：\(prev)")) }; if cU > pU { out.append((.message, "\(cU - pU) 条新消息")) }; return out
  }
  @discardableResult mutating func ingest(_ signals: [AgentSignal], now: Double) -> Bool {
    defer { last = Dictionary(signals.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }); hasBaseline = true }
    let safeNow = now.isFinite ? now : 0; events.removeAll { !$0.at.isFinite || (safeNow - $0.at) > Self.eventTTL }; guard hasBaseline else { return false }; var added: [AgentFeedItem] = []
    for s in signals { guard let p = last[s.id] else { continue }; for (k, txt) in Self.diffTransitions(p.isStreaming, s.isStreaming, p.lastTurnId, s.lastTurnRole, s.lastTurnId, s.lastAssistantPreview, p.unreadCount, s.unreadCount) { nextSeq &+= 1; added.append(AgentFeedItem(id: "\(s.id)-\(k.rawValue)-\(nextSeq)", entityId: s.id, name: s.name, kind: k, text: txt, at: safeNow, seq: nextSeq)) } }
    guard !added.isEmpty else { return false }; events = Self.fairSelect(added + events, maxPerEntity: Self.maxEvents, limit: Self.maxEvents); return true
  }
  func tickerItems(_ signals: [AgentSignal], now: Double, limit: Int = 8) -> [AgentFeedItem] {
    guard limit > 0 else { return [] }; var seen = Set<String>(), live: [AgentFeedItem] = [], workingIds = Set<String>()
    for s in signals where seen.insert(s.id).inserted {
      if s.isStreaming { workingIds.insert(s.id); live.append(.init(id: "\(s.id)-working", entityId: s.id, name: s.name, kind: .working, text: "正在执行…", at: 0, isLive: true)) }
      else if s.lastTurnRole == "user" && s.sessionUpdatedAt.isFinite && s.sessionUpdatedAt > 0 && now.isFinite && now >= s.sessionUpdatedAt && (now - s.sessionUpdatedAt) < Self.thinkingWindow { live.append(.init(id: "\(s.id)-thinking", entityId: s.id, name: s.name, kind: .thinking, text: "处理中…", at: 0, isLive: true)) }
      if s.unreadCount > 0 { live.append(.init(id: "\(s.id)-unread", entityId: s.id, name: s.name, kind: .unread, text: "\(s.unreadCount) 条未读", at: 0, isLive: true)) }
    }
    return Array((live + events.filter { !(workingIds.contains($0.entityId) && $0.kind == .started) }).prefix(limit))
  }
  @discardableResult mutating func ingestUniversal(_ signals: [UniversalAppSignal], now: Double) -> Bool {
    let safeNow = now.isFinite ? now : 0; events.removeAll { !$0.at.isFinite || (safeNow - $0.at) > Self.eventTTL }
    var seen = Set<String>(); let unique = signals.filter { seen.insert($0.entityId).inserted }
    defer {
      lastUniversal = Dictionary(unique.map { ($0.entityId, $0) }, uniquingKeysWith: { a, _ in a })
      if !lastExtracted.isEmpty { lastExtracted = lastExtracted.filter { seen.contains($0.key) } }
      hasUniversalBaseline = true
    }
    guard hasUniversalBaseline else { for s in unique { if let ex = TitleSignalParser.extract(prevTitle: nil, currTitle: s.windowTitle, badgeLabel: s.badgeLabel, progressPct: s.progressPct, isBusy: s.isBusy) { lastExtracted[s.entityId] = (ex.kind, ex.summary) } }; return false }
    var changed = false
    func record(_ s: UniversalAppSignal, _ k: AgentFeedItem.Kind, _ txt: String, _ p: ActivityPriority? = nil) {
      changed = true; nextSeq &+= 1
      if let i = events.firstIndex(where: { $0.entityId == s.entityId && $0.kind == k && abs(safeNow - $0.at) <= Self.coalesceCooldown }) { let old = events[i]; events[i] = AgentFeedItem(id: old.id, entityId: old.entityId, name: s.appName, kind: k, text: txt, at: safeNow, priority: p ?? k.defaultPriority, seq: nextSeq, isLive: false, repeatCount: old.repeatCount + 1) }
      else { events.insert(AgentFeedItem(id: "\(s.entityId)-\(k.rawValue)-\(nextSeq)", entityId: s.entityId, name: s.appName, kind: k, text: txt, at: safeNow, priority: p ?? k.defaultPriority, seq: nextSeq), at: 0) }
    }
    for s in unique {
      let prev = lastUniversal[s.entityId]
      if let p = prev { for (k, txt) in Self.diffTransitions(p.isStreaming, s.isStreaming, p.lastTurnId, s.lastTurnRole, s.lastTurnId, s.lastAssistantPreview, p.unreadCount, s.unreadCount) { record(s, k, txt) } }
      if let ex = TitleSignalParser.extract(prevTitle: prev?.windowTitle, currTitle: s.windowTitle, badgeLabel: s.badgeLabel, progressPct: s.progressPct, isBusy: s.isBusy) {
        if lastExtracted[s.entityId].map({ $0.0 != ex.kind || $0.1 != ex.summary }) ?? true { lastExtracted[s.entityId] = (ex.kind, ex.summary); if [.error, .finished, .progress, .unread].contains(ex.kind) { record(s, ex.kind, ex.summary, ex.priority) } }
      } else { lastExtracted.removeValue(forKey: s.entityId) }
      let hint = s.statusHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""; if !hint.isEmpty && hint != (prev?.statusHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") { record(s, .status, hint, .low) }
    }
    if changed { events.sort(by: Self.compareItems); events = Self.fairSelect(events, maxPerEntity: Self.maxPerEntity, limit: Self.maxEvents) }; return changed
  }
  func universalTickerItems(_ signals: [UniversalAppSignal], now: Double, limit: Int = 8) -> [AgentFeedItem] {
    guard limit > 0 else { return [] }; let safeNow = now.isFinite ? now : 0; var seenSig = Set<String>(), workingIds = Set<String>(), cands: [AgentFeedItem] = []
    func push(_ s: UniversalAppSignal, _ sfx: String, _ k: AgentFeedItem.Kind, _ txt: String, _ p: ActivityPriority, _ live: Bool = true) { cands.append(.init(id: "\(s.entityId)-\(sfx)", entityId: s.entityId, name: s.appName, kind: k, text: txt, at: safeNow, priority: p, isLive: live)) }
    for s in signals where seenSig.insert(s.entityId).inserted {
      let ex = TitleSignalParser.extract(prevTitle: nil, currTitle: s.windowTitle, badgeLabel: s.badgeLabel, progressPct: s.progressPct, isBusy: s.isBusy)
      if s.isStreaming { workingIds.insert(s.entityId); push(s, "working", .working, "正在执行…", .live) } else if s.lastTurnRole == "user" && s.sessionUpdatedAt.isFinite && s.sessionUpdatedAt > 0 && safeNow >= s.sessionUpdatedAt && (safeNow - s.sessionUpdatedAt) < Self.thinkingWindow { push(s, "thinking", .thinking, "处理中…", .live) }
      if let ex {
        switch ex.kind {
        case .error: push(s, "live-error", .error, ex.summary, .urgent)
        case .progress: workingIds.insert(s.entityId); push(s, "live-progress", .progress, ex.summary, .live)
        case .working where !s.isStreaming: workingIds.insert(s.entityId); push(s, "live-working", .working, ex.summary, .live)
        case .unread: let cnt = max(s.unreadCount, ex.unreadCount ?? 0); push(s, "unread", .unread, cnt > 0 ? "\(cnt) 条未读" : ex.summary, .high)
        default: break
        }
      } else if s.unreadCount > 0 { push(s, "unread", .unread, "\(s.unreadCount) 条未读", .high) }
      if let h = s.statusHint?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty { push(s, "status", .status, h, .low, false) }
    }
    cands.append(contentsOf: events.filter { !(workingIds.contains($0.entityId) && $0.kind == .started) }); return Self.fairSelect(cands.sorted(by: Self.compareItems), maxPerEntity: limit, limit: limit)
  }
}

struct MarqueeFrame: Equatable, Sendable { let shouldScroll: Bool; let cycleWidth, primaryOffset, primaryX, secondaryX: Double; let repeatCount: Int }
func computeMarqueeFrame(viewportWidth: Double, contentWidth: Double, gap: Double = 24, elapsed: Double, speed: Double = 28, alwaysMarquee: Bool = true) -> MarqueeFrame {
  let vw = (viewportWidth.isFinite && viewportWidth > 0) ? min(100_000, viewportWidth) : 140, cw = (contentWidth.isFinite && contentWidth > 0) ? min(1_000_000, contentWidth) : 0
  let g = (gap.isFinite && gap >= 0) ? min(10_000, gap) : 24, spd = (speed.isFinite && speed > 0) ? min(240, max(8, speed)) : 28, cycle = max(1.0, cw + g), shouldScroll = cw > 0 && (alwaysMarquee || cw > vw + 4)
  let rep = cw > 0 ? ((vw / cycle).isFinite ? min(64, max(2, Int(ceil(min(64.0, vw / cycle))) + 2)) : 2) : 1; var off = 0.0
  if shouldScroll, elapsed.isFinite, elapsed > 0 { let r = (elapsed.truncatingRemainder(dividingBy: cycle / spd) * spd).truncatingRemainder(dividingBy: cycle); if r.isFinite && r >= 0 && r < cycle { off = r } }
  return MarqueeFrame(shouldScroll: shouldScroll, cycleWidth: cycle, primaryOffset: off, primaryX: -off, secondaryX: cycle - off, repeatCount: rep)
}
func advanceMarqueePhase(phase: Double, dt: Double, cycle: Double, speed: Double) -> Double {
  guard cycle.isFinite, cycle >= 1 else { return 0 }; let sp = (phase.isFinite && phase >= 0) ? phase.truncatingRemainder(dividingBy: cycle) : 0, spd = (speed.isFinite && speed > 0) ? min(240, max(8, speed)) : 28
  guard dt.isFinite, dt > 0 else { return sp }; let next = (sp + min(3600, dt) * spd).truncatingRemainder(dividingBy: cycle); return (next.isFinite && next >= 0 && next < cycle) ? next : 0
}
func marqueeTrackX(tapX: Double, phase: Double, cycle: Double) -> Double {
  guard cycle.isFinite, cycle >= 1 else { return 0 }; let x = (tapX.isFinite && tapX > 0) ? tapX : 0, p = (phase.isFinite && phase >= 0) ? phase.truncatingRemainder(dividingBy: cycle) : 0
  let r = (x + p).truncatingRemainder(dividingBy: cycle); return (r.isFinite && r >= 0 && r < cycle) ? r : 0
}

struct SystemNotificationItem: Identifiable, Equatable, Sendable {
  let id, axIdentifier, appName: String; let bundleId, appPath: String?; let title, subtitle, body: String; var receivedAt: Double; var isRead: Bool; var repeatCount: Int
  var summaryText: String { let parts = [subtitle, body].filter { !$0.isEmpty }; return parts.isEmpty ? title : parts.joined(separator: " · ") }
}
struct NotificationInbox: Equatable, Sendable {
  static let maxItems = 64, maxUUIDHistory = 256, maxTitleLength = 160, maxBodyLength = 400, minDedupWindow: Double = 3.0, defaultDedupWindow: Double = 5.0
  private static let selfProbePrefixes = ["[macstage]", "[macstage-probe]", "__macstage_probe__", "macstage-probe", "macstage 探针", "stage 探针"], dismissTokens = ["关闭", "關閉", "清除", "close", "clear", "dismiss", "axcancel"], trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，:：-—·"))
  private(set) var items: [SystemNotificationItem] = []; private var seenUUIDOrder: [String] = [], seenUUIDSet: Set<String> = [], nextSeq: UInt64 = 0
  var unreadCount: Int { items.reduce(0) { $0 + ($1.isRead ? 0 : 1) } }; var seenUUIDCount: Int { seenUUIDSet.count }
  static func shouldPresentBanner(dndEnabled: Bool, hasBlockingModal: Bool) -> Bool { !dndEnabled && !hasBlockingModal }
  static func clipField(_ text: String, limit: Int) -> String { guard limit > 0 else { return "" }; let t = text.trimmingCharacters(in: .whitespacesAndNewlines); return t.count <= limit ? t : String(t.prefix(max(1, limit - 1))) + "…" }
  static func isDismissActionName(_ raw: String) -> Bool {
    var line = raw.trimmingCharacters(in: .whitespacesAndNewlines); if let nl = line.firstIndex(of: "\n") { line = String(line[..<nl]) }; if line.lowercased().hasPrefix("name:") { line = String(line.dropFirst(5)) }
    let norm = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return !norm.isEmpty && dismissTokens.contains { norm == $0 || norm.hasPrefix($0) || norm.contains($0) }
  }
  static func isSelfLoopNotification(bundleId: String?, appName: String, title: String = "", body: String = "") -> Bool {
    if let bid = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), bid == BundleID.macStage.lowercased() { return true }
    let app = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if app == "macstage" || app == BundleID.macStage.lowercased() || app.hasPrefix("macstage ") || app.hasPrefix("macstage·") || app.hasPrefix("macstage-") { return true }
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), b = body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return selfProbePrefixes.contains { t.hasPrefix($0) || b.hasPrefix($0) }
  }
  static func extractSourceAppName(description: String, title: String, body: String) -> String {
    let desc = description.trimmingCharacters(in: .whitespacesAndNewlines), t = title.trimmingCharacters(in: .whitespacesAndNewlines), b = body.trimmingCharacters(in: .whitespacesAndNewlines)
    func before(_ a: String) -> String? { guard !a.isEmpty, let r = desc.range(of: a), r.lowerBound > desc.startIndex else { return nil }; let p = desc[..<r.lowerBound].trimmingCharacters(in: trimChars); return p.isEmpty ? nil : p }
    if !desc.isEmpty {
      if let p = before(t) ?? before(b) ?? (b.count > 16 ? before(String(b.prefix(16))) : nil) { return clipField(p, limit: maxTitleLength) }
      if let sep = desc.range(of: ", ") ?? desc.range(of: "，") { let h = desc[..<sep.lowerBound].trimmingCharacters(in: trimChars); if !h.isEmpty && h != b { return clipField(h, limit: maxTitleLength) } }
      if b.isEmpty && t.isEmpty { return clipField(desc, limit: maxTitleLength) }
    }
    return !t.isEmpty ? clipField(t, limit: maxTitleLength) : "系统通知"
  }
  private mutating func rememberUUID(_ axId: String) { guard !axId.isEmpty, seenUUIDSet.insert(axId).inserted else { return }; seenUUIDOrder.append(axId); while seenUUIDOrder.count > Self.maxUUIDHistory { seenUUIDSet.remove(seenUUIDOrder.removeFirst()) } }
  mutating func seedBaseline(axIdentifiers: [String]) { for raw in axIdentifiers { let k = raw.trimmingCharacters(in: .whitespacesAndNewlines); if !k.isEmpty { rememberUUID(k) } } }
  @discardableResult mutating func ingest(axIdentifier: String = "", appName: String, bundleId: String? = nil, appPath: String? = nil, title: String, subtitle: String = "", body: String, now: Double, dedupWindow: Double = NotificationInbox.defaultDedupWindow) -> SystemNotificationItem? {
    guard !Self.isSelfLoopNotification(bundleId: bundleId, appName: appName, title: title, body: body) else { return nil }
    let cTitle = Self.clipField(title, limit: Self.maxTitleLength), cSub = Self.clipField(subtitle, limit: Self.maxTitleLength), cBody = Self.clipField(body, limit: Self.maxBodyLength)
    guard !cTitle.isEmpty || !cSub.isEmpty || !cBody.isEmpty else { return nil }
    let axId = axIdentifier.trimmingCharacters(in: .whitespacesAndNewlines); if !axId.isEmpty && seenUUIDSet.contains(axId) { return nil }
    let cApp = Self.clipField(appName.isEmpty ? "系统通知" : appName, limit: Self.maxTitleLength), safeNow = (now.isFinite && now >= 0) ? now : 0, effWin = dedupWindow.isFinite ? max(Self.minDedupWindow, dedupWindow) : Self.defaultDedupWindow
    rememberUUID(axId); let cleanBid = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines), normBid = (cleanBid?.isEmpty == false) ? cleanBid!.lowercased() : nil, normApp = cApp.lowercased()
    if let idx = items.firstIndex(where: { let eb = $0.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines); let ek = (eb?.isEmpty == false) ? eb!.lowercased() : $0.appName.lowercased(); return ek == (normBid ?? normApp) && $0.title == cTitle && $0.subtitle == cSub && $0.body == cBody && abs(safeNow - $0.receivedAt) <= effWin }) {
      var m = items.remove(at: idx); m.repeatCount = min(9999, m.repeatCount + 1); m.receivedAt = max(m.receivedAt, safeNow); items.insert(m, at: 0); return nil
    }
    nextSeq &+= 1; let baseId = axId.isEmpty ? "notif-\(nextSeq)" : "notif-\(axId)", itemId = items.contains(where: { $0.id == baseId }) ? "\(baseId)-\(nextSeq)" : baseId
    let item = SystemNotificationItem(id: itemId, axIdentifier: axId, appName: cApp, bundleId: bundleId, appPath: appPath, title: cTitle, subtitle: cSub, body: cBody, receivedAt: safeNow, isRead: false, repeatCount: 1)
    items.insert(item, at: 0); if items.count > Self.maxItems { items.removeLast(items.count - Self.maxItems) }; return item
  }
  mutating func markRead(_ id: String) { if let i = items.firstIndex(where: { $0.id == id }) { items[i].isRead = true } }
  mutating func markAllRead() { for i in items.indices { items[i].isRead = true } }
  mutating func dismiss(_ id: String) { items.removeAll { $0.id == id } }
  mutating func clearAll(resetHistory: Bool = false) { items.removeAll(); if resetHistory { seenUUIDOrder.removeAll(); seenUUIDSet.removeAll() } }
  func marqueeItems(now: Double, ttl: Double = 120.0, limit: Int = 4) -> [AgentFeedItem] {
    guard limit > 0 else { return [] }; let safeNow = (now.isFinite && now >= 0) ? now : 0, effTTL = (ttl.isFinite && ttl > 0) ? min(120.0, ttl) : 120.0; var out: [AgentFeedItem] = []
    for it in items where !it.isRead && it.receivedAt.isFinite && safeNow >= it.receivedAt && (safeNow - it.receivedAt) <= effTTL {
      let msg = it.title.isEmpty ? it.body : (it.body.isEmpty || it.title == it.appName ? (it.body.isEmpty ? it.title : it.body) : "\(it.title)：\(it.body)")
      out.append(AgentFeedItem(id: "notif-marquee-\(it.id)", entityId: "notif:\(it.id)", name: it.appName, kind: .message, text: Self.clipField(msg, limit: 42), at: it.receivedAt, priority: .high, isLive: false, repeatCount: it.repeatCount))
      if out.count >= limit { break }
    }
    return out
  }
}
