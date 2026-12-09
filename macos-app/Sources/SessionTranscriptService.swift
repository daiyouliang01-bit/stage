import ApplicationServices
import Cocoa
import Foundation
import os

struct SessionTurn: Identifiable, Equatable { enum Role: String, Equatable { case user, assistant, status }; let id: String; let role: Role; let author, text, timestampLabel: String; let toolCount: Int; let modelLabel: String? }
struct SessionDescriptor: Identifiable, Equatable { let id, title, subtitle, filePath: String; let updatedAt: Date }
struct EntitySessionSnapshot: Equatable {
  let entityId, activeSessionId: String; let availableSessions: [SessionDescriptor]; let turns: [SessionTurn]; let updatedAt: Date
  static func == (l: Self, r: Self) -> Bool { l.entityId == r.entityId && l.activeSessionId == r.activeSessionId && l.availableSessions == r.availableSessions && l.turns == r.turns }
}
struct TranscriptParseState: Equatable { var sessionTitle: String; let projectSlug: String; var baseTurns: [SessionTurn] = [], seenTurnIds: Set<String> = [], pendingToolCount = 0, hasFinalReplyForTurn = false, lastTurnTS = ""; var lastTurnModel: String? = nil }
struct ParsedTranscriptSession: Equatable { let filePath: String; let fileSize, inode, lastOffset: UInt64; let mtime: Date; let partialTail: Data; let discardingOversizedLine: Bool; let state: TranscriptParseState; let descriptor: SessionDescriptor; let turns: [SessionTurn] }

@MainActor
final class SessionTranscriptService: ObservableObject {
  @Published var snapshotsByEntityId: [String: EntitySessionSnapshot] = [:]
  private var targetEntities: [StageEntity] = [], selectedSessionIds: [String: String] = [:], extraCliMsgs: [String: [StoredMessage]] = [:]
  private var loopTask: Task<Void, Never>?, isStarted = false, isRefreshing = false, pendingRefresh = false, pendingForceRescan = false
  private let parserEngine = TranscriptParserEngine()
  private nonisolated static let sharedLatestPaths = OSAllocatedUnfairLock<[AgentTranscriptKind: String]>(initialState: [:])

  nonisolated static func cachedLatestPath(for kind: AgentTranscriptKind) -> String? { sharedLatestPaths.withLock { $0[kind] } }
  nonisolated static func publishLatestPath(_ path: String?, for kind: AgentTranscriptKind) { sharedLatestPaths.withLock { $0[kind] = path } }
  nonisolated static func loadSessionFile(url: URL, kind: AgentTranscriptKind, previous: ParsedTranscriptSession? = nil, forceSeekFailureForTesting: Bool = false) -> ParsedTranscriptSession? { TranscriptParserCore.loadOrUpdate(url: url, kind: kind, previous: previous, forceSeekFailure: forceSeekFailureForTesting) }
  func start() { isStarted = true; syncLoop() }
  func stop() { isStarted = false; loopTask?.cancel(); loopTask = nil }
  func refreshImmediate() { Task { await refreshNow(forceCatalogRescan: true) } }
  func snapshot(for entityId: String) -> EntitySessionSnapshot? { snapshotsByEntityId[entityId] }
  func supportsStructuredTranscript(for entity: StageEntity) -> Bool { AppProfile.transcriptKind(bundleId: entity.bundleId, baseId: entity.baseId, name: entity.name) != nil }
  func selectSession(for entityId: String, sessionId: String) { selectedSessionIds[entityId] = sessionId; Task { await refreshNow(forceCatalogRescan: false) } }
  private func syncLoop() { guard isStarted && !targetEntities.isEmpty else { loopTask?.cancel(); loopTask = nil; return }; guard loopTask == nil else { return }; loopTask = Task { [weak self] in while !Task.isCancelled { if let self { await self.refreshNow(forceCatalogRescan: false) }; try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_800_000_000)) } } }
  func updateTargets(entities: [StageEntity], cliMessages: [StoredMessage]) {
    let rel = entities.filter { supportsStructuredTranscript(for: $0) }, changed = rel.map(\.id) != targetEntities.map(\.id)
    targetEntities = rel; extraCliMsgs = Dictionary(grouping: cliMessages, by: \.entityId); syncLoop(); if changed { Task { await refreshNow(forceCatalogRescan: true) } }
  }
  private func refreshNow(forceCatalogRescan: Bool) async {
    if isRefreshing { pendingRefresh = true; if forceCatalogRescan { pendingForceRescan = true }; return }
    isRefreshing = true; defer { isRefreshing = false }; var curForce = forceCatalogRescan
    while !Task.isCancelled {
      pendingRefresh = false; pendingForceRescan = false
      guard !targetEntities.isEmpty else { if !snapshotsByEntityId.isEmpty { snapshotsByEntityId = [:] }; break }
      let res = await parserEngine.collectSnapshots(entities: targetEntities, selectedSessionIds: selectedSessionIds, extraCliMsgs: extraCliMsgs, forceRescan: curForce, frontmostBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
      if res != snapshotsByEntityId { snapshotsByEntityId = res }; if !pendingRefresh || Task.isCancelled { break }; curForce = pendingForceRescan
    }
  }
}

private actor TranscriptParserEngine {
  private var catalogLastScanAt: [AgentTranscriptKind: Date] = [:], catalogPathsByKind: [AgentTranscriptKind: [URL]] = [:], parsedCache: [String: ParsedTranscriptSession] = [:]
  private var lastClaudeHint: String?, lastClaudeHintAt: Date = .distantPast, lastFrontWasClaude = false
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser

  func collectSnapshots(entities: [StageEntity], selectedSessionIds: [String: String], extraCliMsgs: [String: [StoredMessage]], forceRescan: Bool, frontmostBundleId: String?) -> [String: EntitySessionSnapshot] {
    var needed = Set<AgentTranscriptKind>(), kindById: [String: AgentTranscriptKind] = [:], sessionsByKind: [AgentTranscriptKind: [ParsedTranscriptSession]] = [:]
    for e in entities { if let k = AppProfile.transcriptKind(bundleId: e.bundleId, baseId: e.baseId, name: e.name) { needed.insert(k); kindById[e.id] = k } }
    for kind in needed {
      let urls = discoverCandidateFiles(for: kind, forceRescan: forceRescan); SessionTranscriptService.publishLatestPath(urls.first?.path, for: kind)
      var list: [ParsedTranscriptSession] = []; for u in urls.prefix(8) { if let p = loadOrReuse(url: u, kind: kind), !p.turns.isEmpty || list.isEmpty { list.append(p) } }
      sessionsByKind[kind] = list.sorted { a, b in (kind == .antigravity && (a.turns.count >= 2) != (b.turns.count >= 2)) ? a.turns.count >= 2 : a.mtime > b.mtime }
    }
    var claudeHint: String?
    if entities.contains(where: { kindById[$0.id] == .claude }) {
      let isFront = frontmostBundleId == BundleID.claude
      if isFront && Date().timeIntervalSince(lastClaudeHintAt) >= (lastFrontWasClaude ? 15 : 3) { lastClaudeHintAt = Date(); if let h = readFrontClaudeWebTitleHint() { lastClaudeHint = h } }
      lastFrontWasClaude = isFront; claudeHint = lastClaudeHint
    }
    var out: [String: EntitySessionSnapshot] = [:]
    for e in entities {
      guard let kind = kindById[e.id] else { continue }
      let sessions = sessionsByKind[kind] ?? [], chosen = pickSession(for: e, kind: kind, sessions: sessions, preferredId: selectedSessionIds[e.id], claudeHint: claudeHint)
      var turns = chosen?.turns ?? []
      if kind == .omp, let cli = extraCliMsgs[e.id], !cli.isEmpty { turns += cli.suffix(24).map { SessionTurn(id: "cli-\($0.id)", role: ($0.role == "user" || $0.role == "me") ? .user : .assistant, author: $0.author, text: $0.text, timestampLabel: $0.timeLabel, toolCount: 0, modelLabel: "OMP CLI") } }
      out[e.id] = EntitySessionSnapshot(entityId: e.id, activeSessionId: chosen?.descriptor.id ?? "", availableSessions: sessions.map(\.descriptor), turns: Array(turns.suffix(80)), updatedAt: chosen?.mtime ?? .distantPast)
    }
    return out
  }
  private func pickSession(for e: StageEntity, kind: AgentTranscriptKind, sessions: [ParsedTranscriptSession], preferredId: String?, claudeHint: String?) -> ParsedTranscriptSession? {
    if let pid = preferredId, let m = sessions.first(where: { $0.descriptor.id == pid }) { return m }
    if kind == .claude, let h = claudeHint?.lowercased(), !h.isEmpty, let m = sessions.first(where: { let t = $0.descriptor.title.lowercased(); return !t.isEmpty && (h.contains(t) || t.contains(h.prefix(12))) }) { return m }
    let clean = e.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return (!clean.isEmpty ? sessions.first { let t = $0.descriptor.title.lowercased(), s = $0.descriptor.subtitle.lowercased(); return (!t.isEmpty && clean.contains(t.prefix(8))) || (!s.isEmpty && clean.contains(s)) } : nil) ?? sessions.first
  }
  private func discoverCandidateFiles(for kind: AgentTranscriptKind, forceRescan: Bool) -> [URL] {
    let now = Date()
    if let last = catalogLastScanAt[kind], now.timeIntervalSince(last) < (forceRescan ? 2.5 : 14), let c = catalogPathsByKind[kind], !c.isEmpty { return c.map { ($0, TranscriptParserCore.fileStat(path: $0.path)?.mtime ?? .distantPast) }.sorted { $0.1 > $1.1 }.map(\.0) }
    let fm = FileManager.default; var found: [(url: URL, mtime: Date)] = []
    if kind == .antigravity {
      let base = homeDir.appendingPathComponent(".gemini/antigravity/brain").path; var rich: [(URL, Date)] = [], small: [(URL, Date)] = []
      for n in (try? fm.contentsOfDirectory(atPath: base)) ?? [] where !n.hasPrefix(".") {
        let tx = "\(base)/\(n)/.system_generated/logs/transcript.jsonl"; guard let st = TranscriptParserCore.fileStat(path: tx), st.size > 400 else { continue }
        if st.size >= 32_768 { rich.append((URL(fileURLWithPath: tx), st.mtime)) } else { small.append((URL(fileURLWithPath: tx), st.mtime)) }
      }
      found = Array(rich.sorted { $0.1 > $1.1 }.prefix(12)) + Array(small.sorted { $0.1 > $1.1 }.prefix(max(0, 12 - rich.count)))
    } else {
      let root = homeDir.appendingPathComponent(kind == .claude ? ".claude/projects" : ".omp/agent/sessions"), minSz: UInt64 = kind == .claude ? 400 : 300
      let dirs = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []).map { ($0, TranscriptParserCore.fileStat(path: $0.path)?.mtime ?? .distantPast) }.sorted { $0.1 > $1.1 }.prefix(24)
      for (dir, _) in dirs { for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where n.hasSuffix(".jsonl") && !n.hasPrefix(".") && !(kind == .omp && n.hasPrefix(".__")) { let p = dir.path + "/" + n; if let st = TranscriptParserCore.fileStat(path: p), st.size > minSz { found.append((URL(fileURLWithPath: p), st.mtime)) } } }
    }
    let top = Array(found.sorted { $0.mtime > $1.mtime }.prefix(16).map(\.url)); catalogLastScanAt[kind] = now; catalogPathsByKind[kind] = top; return top
  }
  private func loadOrReuse(url: URL, kind: AgentTranscriptKind) -> ParsedTranscriptSession? {
    guard let p = TranscriptParserCore.loadOrUpdate(url: url, kind: kind, previous: parsedCache[url.path]) else { return nil }; parsedCache[url.path] = p
    if parsedCache.count > 48 {
      let live = Set(catalogPathsByKind.values.flatMap { $0.map(\.path) }); parsedCache = parsedCache.filter { live.contains($0.key) }
      if parsedCache.count > 48 { let keep = Set(parsedCache.values.sorted { $0.mtime > $1.mtime }.prefix(48).map(\.filePath)); parsedCache = parsedCache.filter { keep.contains($0.key) } }
    }
    return p
  }
  private func readFrontClaudeWebTitleHint() -> String? {
    guard AXIsProcessTrusted(), let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.claude).first, let win = AXWindowGateway.findWindow(pid: app.processIdentifier, windowTitle: nil) else { return nil }
    var raw: String?; AXWindowGateway.walkTree(of: win, maxNodes: 120, maxDepth: 5) { el, role, _ in if role == "AXWebArea", let t = AXWindowGateway.title(of: el)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { raw = t; return false }; return true }
    guard var out = raw else { return nil }; if let r = out.range(of: " - Claude", options: .backwards) { out = String(out[..<r.lowerBound]) }; return out.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

private enum TranscriptParserCore {
  private static let dateLock = NSLock(), shortDateFmt: DateFormatter = { let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"; return df }(), htmlTagRe = try? NSRegularExpression(pattern: "<[^>]+>")

  static func fileStat(path: String) -> (size: UInt64, mtime: Date, inode: UInt64)? {
    var st = stat(); guard stat(path, &st) == 0 else { return nil }
    return (UInt64(max(0, st.st_size)), Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9), UInt64(st.st_ino))
  }
  static func loadOrUpdate(url: URL, kind: AgentTranscriptKind, previous: ParsedTranscriptSession?, forceSeekFailure: Bool = false) -> ParsedTranscriptSession? {
    guard let st = fileStat(path: url.path) else { return nil }
    if let prev = previous, prev.inode == st.inode, prev.fileSize == st.size, prev.mtime == st.mtime { return prev }
    return readIncrementalJSONL(url: url, kind: kind, st: st, previous: previous, forceSeekFailure: forceSeekFailure)
  }
  private static func readIncrementalJSONL(url: URL, kind: AgentTranscriptKind, st: (size: UInt64, mtime: Date, inode: UInt64), previous: ParsedTranscriptSession?, forceSeekFailure: Bool) -> ParsedTranscriptSession {
    if let prev = previous, prev.inode == st.inode, st.size > prev.lastOffset, (st.size - prev.lastOffset) <= 1_200_000, !forceSeekFailure, let fh = try? FileHandle(forReadingFrom: url) {
      defer { try? fh.close() }
      if let delta = (try? { try fh.seek(toOffset: prev.lastOffset); return try fh.read(upToCount: Int(st.size - prev.lastOffset)) ?? Data() }()) {
        let sp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: prev.partialTail, incoming: delta, dropFirstPartialLine: false, discardingOversizedLine: prev.discardingOversizedLine)
        var state = prev.state; if !sp.lines.isEmpty { consumeLines(sp.lines, kind: kind, state: &state) }
        return finalize(kind: kind, url: url, st: st, lastOffset: prev.lastOffset + UInt64(delta.count), partialTail: sp.remainingPartial, discardingOversizedLine: sp.discardingOversizedLine, state: state)
      }
    }
    let headB: UInt64 = 16_384, tailB: UInt64 = 1_200_000; var headL: [String] = [], tailL: [String] = [], partial = Data(), disc = false, endOff: UInt64 = 0
    if let fh = try? FileHandle(forReadingFrom: url) {
      defer { try? fh.close() }
      if st.size <= headB + tailB {
        let d = (try? fh.read(upToCount: max(1, Int(min(st.size + 65_536, headB + tailB + 65_536))))) ?? Data()
        let sp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: d, dropFirstPartialLine: false, discardingOversizedLine: false)
        headL = Array(sp.lines.prefix(24)); tailL = sp.lines; partial = sp.remainingPartial; disc = sp.discardingOversizedLine; endOff = UInt64(d.count)
      } else {
        let hd = (try? fh.read(upToCount: Int(headB))) ?? Data(), hSp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: hd, dropFirstPartialLine: false, discardingOversizedLine: false)
        headL = hSp.lines; let off = st.size > tailB ? (st.size - tailB) : 0
        if let td = (try? { try fh.seek(toOffset: off); return try fh.read(upToCount: max(1, Int(min(tailB + 65_536, st.size > off ? (st.size - off + 4096) : tailB)))) ?? Data() }()) {
          let tSp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: td, dropFirstPartialLine: off > 0, discardingOversizedLine: false)
          tailL = tSp.lines; partial = tSp.remainingPartial; disc = tSp.discardingOversizedLine; endOff = off + UInt64(td.count)
        } else { tailL = hSp.lines; partial = hSp.remainingPartial; disc = hSp.discardingOversizedLine; endOff = UInt64(hd.count) }
      }
    }
    var state = initState(kind: kind, url: url, headLines: headL); consumeLines(tailL, kind: kind, state: &state)
    return finalize(kind: kind, url: url, st: st, lastOffset: endOff, partialTail: partial, discardingOversizedLine: disc, state: state)
  }
  private static func initState(kind: AgentTranscriptKind, url: URL, headLines: [String]) -> TranscriptParseState {
    let slug = kind == .antigravity ? "" : url.deletingLastPathComponent().lastPathComponent
    var title = kind == .antigravity ? "会话 \(String(url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent.prefix(8)))" : prettySlug(slug)
    for line in headLines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: kind, isHead: true) {
      guard let o = decodeDict(line) else { continue }
      let hit: String? = kind == .antigravity ? ((o["source"] as? String) == "USER_EXPLICIT" ? (o["content"] as? String).map(cleanAGUser).flatMap { $0.isEmpty ? nil : String($0.prefix(26)) } : nil) : (kind == .claude ? (o["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : ((o["type"] as? String) == "title" ? (o["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil))
      if let hit { title = hit; break }
    }
    return TranscriptParseState(sessionTitle: title, projectSlug: slug)
  }
  private static func consumeLines(_ lines: [String], kind: AgentTranscriptKind, state: inout TranscriptParseState) {
    let defSlug = kind == .claude ? prettySlug(state.projectSlug) : ""
    for line in lines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: kind, isHead: false) { if let o = decodeDict(line) { consumeObj(o, kind: kind, defSlug: defSlug, state: &state) } }
    if state.baseTurns.count > 160 { state.baseTurns = Array(state.baseTurns.suffix(160)); state.seenTurnIds = Set(state.baseTurns.map(\.id)) }
  }
  private static func consumeObj(_ o: [String: Any], kind: AgentTranscriptKind, defSlug: String, state: inout TranscriptParseState) {
    if kind == .antigravity {
      let src = o["source"] as? String ?? "", typ = o["type"] as? String ?? "", rawTS = o["created_at"] as? String ?? "", ts = isoHHMM(rawTS), step = o["step_index"] as? Int
      let agId: (String, String) -> String = { k, txt in let sig = TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(txt.prefix(96))"); return step.map { "ag-\(k)-\($0)-\(sig)" } ?? (((o["id"] as? String) ?? (o["uuid"] as? String))?.nilIfEmpty.map { "ag-\(k)-\($0)" } ?? "ag-\(k)-\(sig)") }
      if src == "USER_EXPLICIT" && typ == "USER_INPUT" { let c = cleanAGUser(o["content"] as? String ?? ""); if !c.isEmpty { recUser("ag", "Antigravity", true, agId("u", c), c, ts, &state) } }
      else if src == "MODEL" && typ == "PLANNER_RESPONSE" { let c = (o["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines); recAsst("Antigravity", agId("a", c), c, (o["tool_calls"] as? [[String: Any]])?.count ?? 0, ts, (o["model"] as? String).map(shortModel), true, &state) }
      return
    }
    if kind == .claude { if let c = (o["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { state.sessionTitle = c }; if (o["isSidechain"] as? Bool) == true { return } } else if (o["type"] as? String) != "message" { return }
    guard let msg = o["message"] as? [String: Any] else { return }
    let role = kind == .claude ? (o["type"] as? String ?? "") : (msg["role"] as? String ?? ""); guard role == "user" || role == "assistant" else { return }
    let rawTS = o["timestamp"] as? String ?? "", ts = isoHHMM(rawTS), model = (msg["model"] as? String).map(shortModel), (txt, tools) = extractClaude(msg["content"], isUser: role == "user")
    let uid = kind == .claude ? ((o["uuid"] as? String) ?? (msg["id"] as? String)) : ((o["id"] as? String) ?? (o["uuid"] as? String)), pfx = kind == .claude ? "cl" : "omp", author = kind == .claude ? "Claude" : "OMP"
    let id = uid.map { "\(pfx)-\(role)-\($0)" } ?? "\(pfx)-\(role)-\(TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(txt.prefix(96))"))"
    if role == "user" {
      guard !txt.isEmpty, !(kind == .omp && (txt.contains("## How I work") || txt.contains("SOUL.md"))) else { return }
      if kind == .claude && state.sessionTitle == defSlug { state.sessionTitle = String(txt.prefix(24)) }; recUser(pfx, author, kind == .claude, id, txt, ts, &state)
    } else { recAsst(author, id, txt, tools, ts, model, kind == .claude, &state) }
  }
  private static func recUser(_ pfx: String, _ auth: String, _ flush: Bool, _ id: String, _ txt: String, _ ts: String, _ s: inout TranscriptParseState) {
    if flush && s.pendingToolCount > 0 && !s.hasFinalReplyForTurn { appendTurn(SessionTurn(id: "\(pfx)-sum-\(s.baseTurns.last?.id ?? "start")", role: .status, author: auth, text: "已执行工具 ×\(s.pendingToolCount)", timestampLabel: s.lastTurnTS, toolCount: s.pendingToolCount, modelLabel: s.lastTurnModel), &s.baseTurns, &s.seenTurnIds) }
    s.pendingToolCount = 0; s.hasFinalReplyForTurn = false; if flush { s.lastTurnTS = ts; s.lastTurnModel = nil }
    appendTurn(SessionTurn(id: id, role: .user, author: "我", text: clampText(txt), timestampLabel: ts, toolCount: 0, modelLabel: nil), &s.baseTurns, &s.seenTurnIds)
  }
  private static func recAsst(_ auth: String, _ id: String, _ txt: String, _ tools: Int, _ ts: String, _ model: String?, _ track: Bool, _ s: inout TranscriptParseState) {
    if track { if !ts.isEmpty { s.lastTurnTS = ts }; if let model { s.lastTurnModel = model } }; if tools > 0 { s.pendingToolCount += tools; return }; guard !txt.isEmpty else { return }
    appendTurn(SessionTurn(id: id, role: .assistant, author: auth, text: clampText(txt), timestampLabel: ts, toolCount: s.pendingToolCount, modelLabel: model), &s.baseTurns, &s.seenTurnIds)
    s.pendingToolCount = 0; s.hasFinalReplyForTurn = true
  }
  private static func finalize(kind: AgentTranscriptKind, url: URL, st: (size: UInt64, mtime: Date, inode: UInt64), lastOffset: UInt64, partialTail: Data, discardingOversizedLine: Bool, state: TranscriptParseState) -> ParsedTranscriptSession {
    var disp = state
    if !partialTail.isEmpty && !discardingOversizedLine, let line = String(data: partialTail, encoding: .utf8), TranscriptIncrementalHelper.shouldDecodeLine(line, kind: kind, isHead: false), let o = decodeDict(line) { consumeObj(o, kind: kind, defSlug: kind == .claude ? prettySlug(disp.projectSlug) : "", state: &disp) }
    var turns = disp.baseTurns, seen = disp.seenTurnIds
    if kind != .omp && disp.pendingToolCount > 0 && !disp.hasFinalReplyForTurn { appendTurn(SessionTurn(id: "\(kind == .antigravity ? "ag" : "cl")-sum-active-\(turns.last?.id ?? "start")-\(disp.pendingToolCount)", role: .status, author: kind == .antigravity ? "Antigravity" : "Claude", text: "执行中 · 已调用工具 ×\(disp.pendingToolCount)", timestampLabel: disp.lastTurnTS, toolCount: disp.pendingToolCount, modelLabel: disp.lastTurnModel), &turns, &seen) }
    let dStr = dateLock.withLock { shortDateFmt.string(from: st.mtime) }, sid = kind == .antigravity ? url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent : url.deletingPathExtension().lastPathComponent
    return ParsedTranscriptSession(filePath: url.path, fileSize: st.size, inode: st.inode, lastOffset: lastOffset, mtime: st.mtime, partialTail: partialTail, discardingOversizedLine: discardingOversizedLine, state: state, descriptor: SessionDescriptor(id: sid, title: state.sessionTitle, subtitle: kind == .antigravity ? "\(turns.count) 条 · \(dStr)" : "\(prettySlug(state.projectSlug)) · \(dStr)", filePath: url.path, updatedAt: st.mtime), turns: turns)
  }
  private static func appendTurn(_ turn: SessionTurn, _ turns: inout [SessionTurn], _ seen: inout Set<String>) {
    if turn.role == .status, let last = turns.last, last.role == .status { turns[turns.count - 1] = SessionTurn(id: last.id, role: .status, author: last.author, text: "调用工具 ×\(last.toolCount + turn.toolCount)", timestampLabel: turn.timestampLabel.isEmpty ? last.timestampLabel : turn.timestampLabel, toolCount: last.toolCount + turn.toolCount, modelLabel: turn.modelLabel ?? last.modelLabel); return }
    var c = turn; if c.role != .status && seen.contains(c.id) { var n = 2; while seen.contains("\(turn.id)-d\(n)") { n += 1 }; c = SessionTurn(id: "\(turn.id)-d\(n)", role: turn.role, author: turn.author, text: turn.text, timestampLabel: turn.timestampLabel, toolCount: turn.toolCount, modelLabel: turn.modelLabel) }
    seen.insert(c.id); turns.append(c)
  }
  private static func decodeDict(_ s: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] }
  private static func extractClaude(_ raw: Any?, isUser: Bool) -> (String, Int) {
    if let s = raw as? String { return (cleanClaude(s, isUser), 0) }; guard let bs = raw as? [[String: Any]] else { return ("", 0) }
    var txts: [String] = [], tools = 0; for b in bs { let t = b["type"] as? String ?? ""; if t == "text", let s = b["text"] as? String { let c = cleanClaude(s, isUser); if !c.isEmpty { txts.append(c) } } else if t == "tool_use" || t == "toolCall" { tools += 1 } }; return (txts.joined(separator: "\n"), tools)
  }
  private static func stripTags(_ s: String, _ tags: [String]) -> String { var o = s; for t in tags { while let r1 = o.range(of: "<\(t)>"), let r2 = o.range(of: "</\(t)>", range: r1.upperBound..<o.endIndex) { o.removeSubrange(r1.lowerBound..<r2.upperBound) } }; return o }
  private static func cleanAGUser(_ raw: String) -> String {
    var t = raw
    if let r1 = t.range(of: "<USER_REQUEST>"), let r2 = t.range(of: "</USER_REQUEST>", range: r1.upperBound..<t.endIndex) { t = String(t[r1.upperBound..<r2.lowerBound]) } else { t = stripTags(t, ["CONTEXT_SUMMARY", "SYSTEM_MESSAGE", "ADDITIONAL_METADATA"]) }
    if let re = htmlTagRe { t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ") }
    t = t.trimmingCharacters(in: .whitespacesAndNewlines); return t.hasPrefix("Error: A response attempt was blocked") ? "" : t
  }
  private static func cleanClaude(_ raw: String, _ isUser: Bool) -> String { let t = stripTags(raw, ["system-reminder", "local-command-caveat", "local-command-stdout", "command-name", "command-message", "command-args"]).trimmingCharacters(in: .whitespacesAndNewlines); return (isUser && (t.hasPrefix("[Request interrupted") || t.hasPrefix("This session is being continued"))) ? "" : t }
  private static func clampText(_ s: String) -> String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.count <= 2400 ? t : String(t.prefix(2400)) + "\n…[已节选前 2400 字，完整内容见原会话]" }
  private static func isoHHMM(_ iso: String?) -> String { guard let iso, iso.count >= 16, let i = iso.firstIndex(of: "T") else { return "" }; let a = iso.index(after: i); return String(iso[a..<(iso.index(a, offsetBy: 5, limitedBy: iso.endIndex) ?? iso.endIndex)]) }
  private static func shortModel(_ raw: String) -> String { let c = raw.replacingOccurrences(of: "models/", with: ""); return c.count > 24 ? String(c.prefix(24)) : c }
  private static func prettySlug(_ slug: String) -> String { let cur = NSUserName(), p = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).split(separator: "-").map(String.init).filter { $0 != "Users" && $0 != cur && $0 != "Documents" }; return (p.last?.isEmpty == false) ? p.suffix(2).joined(separator: "/") : (slug.isEmpty ? "会话" : String(slug.prefix(22))) }
}
private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
