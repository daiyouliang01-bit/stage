import ApplicationServices
import Cocoa
import Foundation
import os

struct SessionTurn: Identifiable, Equatable {
  enum Role: String, Equatable { case user, assistant, status }
  let id: String
  let role: Role
  let author, text, timestampLabel: String
  let toolCount: Int
  let modelLabel: String?
}

struct SessionDescriptor: Identifiable, Equatable {
  let id, title, subtitle, filePath: String
  let updatedAt: Date
}

struct EntitySessionSnapshot: Equatable {
  let entityId, activeSessionId: String
  let availableSessions: [SessionDescriptor]
  let turns: [SessionTurn]
  let updatedAt: Date

  static func == (lhs: EntitySessionSnapshot, rhs: EntitySessionSnapshot) -> Bool {
    lhs.entityId == rhs.entityId && lhs.activeSessionId == rhs.activeSessionId
      && lhs.availableSessions == rhs.availableSessions && lhs.turns == rhs.turns
  }
}

struct TranscriptParseState: Equatable {
  var sessionTitle: String
  let projectSlug: String
  var baseTurns: [SessionTurn] = [], seenTurnIds: Set<String> = []
  var pendingToolCount = 0, hasFinalReplyForTurn = false
  var lastTurnTS = "", lastTurnModel: String? = nil
}

struct ParsedTranscriptSession: Equatable {
  let filePath: String
  let fileSize, inode, lastOffset: UInt64
  let mtime: Date
  let partialTail: Data
  let discardingOversizedLine: Bool
  let state: TranscriptParseState
  let descriptor: SessionDescriptor
  let turns: [SessionTurn]
}

@MainActor
final class SessionTranscriptService: ObservableObject {
  @Published var snapshotsByEntityId: [String: EntitySessionSnapshot] = [:]

  private var targetEntities: [StageEntity] = [], selectedSessionIds: [String: String] = [:]
  private var extraCliMessagesByEntityId: [String: [StoredMessage]] = [:]
  private var loopTask: Task<Void, Never>?
  private var isRefreshing = false, pendingRefresh = false, pendingForceRescan = false
  private let parserEngine = TranscriptParserEngine()
  private nonisolated static let sharedLatestPaths = OSAllocatedUnfairLock<[AgentTranscriptKind: String]>(initialState: [:])

  nonisolated static func cachedLatestPath(for kind: AgentTranscriptKind) -> String? { sharedLatestPaths.withLock { $0[kind] } }
  nonisolated static func publishLatestPath(_ path: String?, for kind: AgentTranscriptKind) { sharedLatestPaths.withLock { $0[kind] = path } }

  /// Standalone incremental JSONL loader (`BUG-026`: full re-parse fallback on seek fail / shrink / inode change).
  nonisolated static func loadSessionFile(
    url: URL, kind: AgentTranscriptKind, previous: ParsedTranscriptSession? = nil, forceSeekFailureForTesting: Bool = false
  ) -> ParsedTranscriptSession? {
    TranscriptParserCore.loadOrUpdate(url: url, kind: kind, previous: previous, forceSeekFailure: forceSeekFailureForTesting)
  }

  func start() {
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self { await self.refreshNow(forceCatalogRescan: false) }
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_800_000_000))
      }
    }
  }

  func stop() { loopTask?.cancel(); loopTask = nil }

  func updateTargets(entities: [StageEntity], cliMessages: [StoredMessage]) {
    let relevant = entities.filter { Self.providerKind(for: $0) != nil }
    let idsChanged = relevant.map(\.id) != targetEntities.map(\.id)
    targetEntities = relevant
    extraCliMessagesByEntityId = Dictionary(grouping: cliMessages, by: \.entityId)
    if idsChanged { Task { await refreshNow(forceCatalogRescan: true) } }
  }

  func selectSession(for entityId: String, sessionId: String) {
    selectedSessionIds[entityId] = sessionId
    Task { await refreshNow(forceCatalogRescan: false) }
  }

  func refreshImmediate() { Task { await refreshNow(forceCatalogRescan: true) } }
  func snapshot(for entityId: String) -> EntitySessionSnapshot? { snapshotsByEntityId[entityId] }
  func supportsStructuredTranscript(for entity: StageEntity) -> Bool { Self.providerKind(for: entity) != nil }
  private static func providerKind(for e: StageEntity) -> AgentTranscriptKind? { AppProfile.transcriptKind(bundleId: e.bundleId, baseId: e.baseId, name: e.name) }

  private func refreshNow(forceCatalogRescan: Bool) async {
    if isRefreshing { pendingRefresh = true; if forceCatalogRescan { pendingForceRescan = true }; return }
    isRefreshing = true; defer { isRefreshing = false }
    var currentForce = forceCatalogRescan
    while !Task.isCancelled {
      pendingRefresh = false; pendingForceRescan = false
      guard !targetEntities.isEmpty else { if !snapshotsByEntityId.isEmpty { snapshotsByEntityId = [:] }; break }
      let result = await parserEngine.collectSnapshots(
        entities: targetEntities, selectedSessionIds: selectedSessionIds, extraCliMessagesByEntityId: extraCliMessagesByEntityId,
        forceCatalogRescan: currentForce, frontmostBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
      )
      if result != snapshotsByEntityId { snapshotsByEntityId = result }
      if !pendingRefresh || Task.isCancelled { break }
      currentForce = pendingForceRescan
    }
  }
}

private actor TranscriptParserEngine {
  private var catalogLastScanAt: [AgentTranscriptKind: Date] = [:]
  private var catalogPathsByKind: [AgentTranscriptKind: [URL]] = [:]
  private var parsedCacheByPath: [String: ParsedTranscriptSession] = [:]
  private var lastClaudeHint: String?, lastClaudeHintProbeAt: Date = .distantPast, lastFrontmostWasClaude = false
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser

  func collectSnapshots(
    entities: [StageEntity], selectedSessionIds: [String: String], extraCliMessagesByEntityId: [String: [StoredMessage]],
    forceCatalogRescan: Bool, frontmostBundleId: String?
  ) -> [String: EntitySessionSnapshot] {
    var neededKinds = Set<AgentTranscriptKind>(), kindById: [String: AgentTranscriptKind] = [:]
    for ent in entities {
      if let k = AppProfile.transcriptKind(bundleId: ent.bundleId, baseId: ent.baseId, name: ent.name) {
        neededKinds.insert(k); kindById[ent.id] = k
      }
    }
    var sessionsByKind: [AgentTranscriptKind: [ParsedTranscriptSession]] = [:]
    for kind in neededKinds {
      let urls = discoverCandidateFiles(for: kind, forceRescan: forceCatalogRescan)
      SessionTranscriptService.publishLatestPath(urls.first?.path, for: kind)
      var list: [ParsedTranscriptSession] = []
      for url in urls.prefix(8) {
        if let p = loadOrReuseSession(url: url, kind: kind), !p.turns.isEmpty || list.isEmpty { list.append(p) }
      }
      list.sort { a, b in (kind == .antigravity && (a.turns.count >= 2) != (b.turns.count >= 2)) ? a.turns.count >= 2 : a.mtime > b.mtime }
      sessionsByKind[kind] = list
    }

    var claudeHint: String?
    if entities.contains(where: { kindById[$0.id] == .claude }) {
      let isFront = (frontmostBundleId == BundleID.claude)
      if isFront && Date().timeIntervalSince(lastClaudeHintProbeAt) >= (lastFrontmostWasClaude ? 15.0 : 3.0) {
        lastClaudeHintProbeAt = Date()
        if let hint = readFrontClaudeWebTitleHint() { lastClaudeHint = hint }
      }
      lastFrontmostWasClaude = isFront; claudeHint = lastClaudeHint
    }

    var snapshots: [String: EntitySessionSnapshot] = [:]
    for ent in entities {
      guard let kind = kindById[ent.id] else { continue }
      let sessions = sessionsByKind[kind] ?? []
      let chosen = pickSession(for: ent, kind: kind, sessions: sessions, preferredId: selectedSessionIds[ent.id], claudeHint: claudeHint)
      var turns = chosen?.turns ?? []
      if kind == .omp, let cliMsgs = extraCliMessagesByEntityId[ent.id], !cliMsgs.isEmpty {
        turns.append(contentsOf: cliMsgs.suffix(24).map {
          SessionTurn(id: "cli-\($0.id)", role: ($0.role == "user" || $0.role == "me") ? .user : .assistant,
                      author: $0.author, text: $0.text, timestampLabel: $0.timeLabel, toolCount: 0, modelLabel: "OMP CLI")
        })
      }
      snapshots[ent.id] = EntitySessionSnapshot(entityId: ent.id, activeSessionId: chosen?.descriptor.id ?? "",
                                                availableSessions: sessions.map(\.descriptor), turns: Array(turns.suffix(80)),
                                                updatedAt: chosen?.mtime ?? .distantPast)
    }
    return snapshots
  }

  private func pickSession(for ent: StageEntity, kind: AgentTranscriptKind, sessions: [ParsedTranscriptSession], preferredId: String?, claudeHint: String?) -> ParsedTranscriptSession? {
    if let pid = preferredId, let m = sessions.first(where: { $0.descriptor.id == pid }) { return m }
    if kind == .claude, let hint = claudeHint, !hint.isEmpty {
      let lh = hint.lowercased()
      if let m = sessions.first(where: { let t = $0.descriptor.title.lowercased(); return !t.isEmpty && (lh.contains(t) || t.contains(lh.prefix(12))) }) { return m }
    }
    let clean = ent.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !clean.isEmpty, let m = sessions.first(where: {
      let t = $0.descriptor.title.lowercased(), sub = $0.descriptor.subtitle.lowercased()
      return (!t.isEmpty && clean.contains(t.prefix(8))) || (!sub.isEmpty && clean.contains(sub))
    }) { return m }
    return sessions.first
  }

  private func discoverCandidateFiles(for kind: AgentTranscriptKind, forceRescan: Bool) -> [URL] {
    let now = Date()
    if let last = catalogLastScanAt[kind], now.timeIntervalSince(last) < (forceRescan ? 2.5 : 14.0),
       let cached = catalogPathsByKind[kind], !cached.isEmpty {
      return cached.map { ($0, TranscriptParserCore.fileStat(path: $0.path)?.mtime ?? .distantPast) }.sorted { $0.1 > $1.1 }.map(\.0)
    }
    let fm = FileManager.default
    var found: [(url: URL, mtime: Date)] = []
    if kind == .antigravity {
      let base = homeDir.appendingPathComponent(".gemini/antigravity/brain").path
      var rich: [(URL, Date)] = [], small: [(URL, Date)] = []
      for name in (try? fm.contentsOfDirectory(atPath: base)) ?? [] where !name.hasPrefix(".") {
        let tx = "\(base)/\(name)/.system_generated/logs/transcript.jsonl"
        guard let st = TranscriptParserCore.fileStat(path: tx), st.size > 400 else { continue }
        if st.size >= 32_768 { rich.append((URL(fileURLWithPath: tx), st.mtime)) } else { small.append((URL(fileURLWithPath: tx), st.mtime)) }
      }
      rich.sort { $0.1 > $1.1 }; small.sort { $0.1 > $1.1 }
      found = Array(rich.prefix(12)) + Array(small.prefix(max(0, 12 - rich.count)))
    } else {
      let root = homeDir.appendingPathComponent(kind == .claude ? ".claude/projects" : ".omp/agent/sessions")
      let minSize: UInt64 = (kind == .claude) ? 400 : 300
      let dirs = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
        .map { ($0, TranscriptParserCore.fileStat(path: $0.path)?.mtime ?? .distantPast) }.sorted { $0.1 > $1.1 }.prefix(24)
      for (dir, _) in dirs {
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            where name.hasSuffix(".jsonl") && !name.hasPrefix(".") && !(kind == .omp && name.hasPrefix(".__")) {
          let full = dir.path + "/" + name
          if let st = TranscriptParserCore.fileStat(path: full), st.size > minSize { found.append((URL(fileURLWithPath: full), st.mtime)) }
        }
      }
    }
    found.sort { $0.mtime > $1.mtime }
    let top = Array(found.prefix(16).map(\.url))
    catalogLastScanAt[kind] = now; catalogPathsByKind[kind] = top
    return top
  }

  private func loadOrReuseSession(url: URL, kind: AgentTranscriptKind) -> ParsedTranscriptSession? {
    guard let parsed = TranscriptParserCore.loadOrUpdate(url: url, kind: kind, previous: parsedCacheByPath[url.path]) else { return nil }
    parsedCacheByPath[url.path] = parsed
    if parsedCacheByPath.count > 48 {
      let live = Set(catalogPathsByKind.values.flatMap { $0.map(\.path) })
      parsedCacheByPath = parsedCacheByPath.filter { live.contains($0.key) }
      if parsedCacheByPath.count > 48 {
        let keep = Set(parsedCacheByPath.values.sorted { $0.mtime > $1.mtime }.prefix(48).map(\.filePath))
        parsedCacheByPath = parsedCacheByPath.filter { keep.contains($0.key) }
      }
    }
    return parsed
  }

  private func readFrontClaudeWebTitleHint() -> String? {
    guard AXIsProcessTrusted(), let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.claude).first,
          let win = AXWindowGateway.findWindow(pid: app.processIdentifier, windowTitle: nil) else { return nil }
    var visited = 0
    func walk(_ el: AXUIElement, _ depth: Int) -> String? {
      visited += 1; if depth > 5 || visited > 120 { return nil }
      if AXWindowGateway.string(of: el, attribute: kAXRoleAttribute as CFString) == "AXWebArea",
         let t = AXWindowGateway.title(of: el)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
      var ref: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] {
        for k in kids.prefix(8) { if let hit = walk(k, depth + 1) { return hit } }
      }
      return nil
    }
    guard var raw = walk(win, 0) else { return nil }
    if let r = raw.range(of: " - Claude", options: .backwards) { raw = String(raw[..<r.lowerBound]) }
    return raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

private enum TranscriptParserCore {
  private static let dateLock = NSLock()
  private static let shortDateFormatter: DateFormatter = { let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"; return df }()
  private static let htmlTagRegex = try? NSRegularExpression(pattern: "<[^>]+>")

  static func fileStat(path: String) -> (size: UInt64, mtime: Date, inode: UInt64)? {
    var st = stat(); guard stat(path, &st) == 0 else { return nil }
    let t = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    return (UInt64(max(0, st.st_size)), Date(timeIntervalSince1970: t), UInt64(st.st_ino))
  }

  static func loadOrUpdate(url: URL, kind: AgentTranscriptKind, previous: ParsedTranscriptSession?, forceSeekFailure: Bool = false) -> ParsedTranscriptSession? {
    guard let st = fileStat(path: url.path) else { return nil }
    if let prev = previous, prev.inode == st.inode, prev.fileSize == st.size, prev.mtime == st.mtime { return prev }

    // BUG-026: explicit seek error check; fall back to full re-parse on seek fail / shrink / inode change
    if let prev = previous, prev.inode == st.inode, st.size > prev.lastOffset, (st.size - prev.lastOffset) <= 1_200_000,
       !forceSeekFailure, let delta = readExactDelta(url: url, fromOffset: prev.lastOffset, maxBytes: Int(st.size - prev.lastOffset)) {
      let sp = TranscriptIncrementalHelper.splitCompleteJSONLLines(
        previousPartial: prev.partialTail, incoming: delta, dropFirstPartialLine: false, discardingOversizedLine: prev.discardingOversizedLine
      )
      var state = prev.state
      if !sp.lines.isEmpty { consumeLines(sp.lines, kind: kind, state: &state) }
      return finalize(kind: kind, url: url, st: st, lastOffset: prev.lastOffset + UInt64(delta.count),
                      partialTail: sp.remainingPartial, discardingOversizedLine: sp.discardingOversizedLine, state: state)
    }

    let chunk = readHeadAndTail(url: url, fileSize: st.size, headBytes: 16_384, tailBytes: 1_200_000)
    var state = initState(kind: kind, url: url, headLines: chunk.headLines)
    consumeLines(chunk.tailLines, kind: kind, state: &state)
    return finalize(kind: kind, url: url, st: st, lastOffset: chunk.endOffset,
                    partialTail: chunk.partialTail, discardingOversizedLine: chunk.discardingOversizedLine, state: state)
  }

  private static func readExactDelta(url: URL, fromOffset: UInt64, maxBytes: Int) -> Data? {
    guard maxBytes > 0, let fh = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? fh.close() }
    do { try fh.seek(toOffset: fromOffset); return try fh.read(upToCount: maxBytes) ?? Data() } catch { return nil }
  }

  private static func readHeadAndTail(url: URL, fileSize: UInt64, headBytes: UInt64, tailBytes: UInt64) -> (headLines: [String], tailLines: [String], partialTail: Data, discardingOversizedLine: Bool, endOffset: UInt64) {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return ([], [], Data(), false, 0) }
    defer { try? fh.close() }
    if fileSize <= headBytes + tailBytes {
      let data = (try? fh.read(upToCount: max(1, Int(min(fileSize + 65_536, headBytes + tailBytes + 65_536))))) ?? Data()
      let sp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: data, dropFirstPartialLine: false, discardingOversizedLine: false)
      return (Array(sp.lines.prefix(24)), sp.lines, sp.remainingPartial, sp.discardingOversizedLine, UInt64(data.count))
    }
    let headData = (try? fh.read(upToCount: Int(headBytes))) ?? Data()
    let headSp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: headData, dropFirstPartialLine: false, discardingOversizedLine: false)
    let offset = fileSize > tailBytes ? (fileSize - tailBytes) : 0
    do {
      try fh.seek(toOffset: offset)
      let tailData = try fh.read(upToCount: max(1, Int(min(tailBytes + 65_536, fileSize > offset ? (fileSize - offset + 4096) : tailBytes)))) ?? Data()
      let tailSp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: tailData, dropFirstPartialLine: offset > 0, discardingOversizedLine: false)
      return (headSp.lines, tailSp.lines, tailSp.remainingPartial, tailSp.discardingOversizedLine, offset + UInt64(tailData.count))
    } catch {
      return (headSp.lines, headSp.lines, headSp.remainingPartial, headSp.discardingOversizedLine, UInt64(headData.count))
    }
  }

  private static func initState(kind: AgentTranscriptKind, url: URL, headLines: [String]) -> TranscriptParseState {
    let slug = (kind == .antigravity) ? "" : url.deletingLastPathComponent().lastPathComponent
    let convId = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
    var title = (kind == .antigravity) ? "会话 \(String(convId.prefix(8)))" : prettyProjectSlug(slug)
    for line in headLines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: kind, isHead: true) {
      guard let obj = decodeDict(line) else { continue }
      let found: String? = switch kind {
      case .antigravity: ((obj["source"] as? String) == "USER_EXPLICIT" ? (obj["content"] as? String).map(cleanAntigravityUserText).flatMap { $0.isEmpty ? nil : String($0.prefix(26)) } : nil)
      case .claude: (obj["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
      case .omp: ((obj["type"] as? String) == "title" ? (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil)
      }
      if let found { title = found; break }
    }
    return TranscriptParseState(sessionTitle: title, projectSlug: slug)
  }

  private static func consumeLines(_ lines: [String], kind: AgentTranscriptKind, state: inout TranscriptParseState) {
    let defaultSlug = kind == .claude ? prettyProjectSlug(state.projectSlug) : ""
    for line in lines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: kind, isHead: false) {
      if let obj = decodeDict(line) { consumeObject(obj, kind: kind, defaultSlugTitle: defaultSlug, state: &state) }
    }
    if state.baseTurns.count > 160 {
      state.baseTurns = Array(state.baseTurns.suffix(160))
      state.seenTurnIds = Set(state.baseTurns.map(\.id))
    }
  }

  private static func consumeObject(_ obj: [String: Any], kind: AgentTranscriptKind, defaultSlugTitle: String, state: inout TranscriptParseState) {
    if kind == .antigravity {
      let src = obj["source"] as? String ?? "", type = obj["type"] as? String ?? ""
      let rawTS = obj["created_at"] as? String ?? "", ts = formatISOHHMM(rawTS), step = obj["step_index"] as? Int
      func agId(_ k: String, _ txt: String) -> String {
        let sig = TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(txt.prefix(96))")
        if let step { return "ag-\(k)-\(step)-\(sig)" }
        if let s = ((obj["id"] as? String) ?? (obj["uuid"] as? String))?.nilIfEmpty { return "ag-\(k)-\(s)" }
        return "ag-\(k)-\(sig)"
      }
      if src == "USER_EXPLICIT" && type == "USER_INPUT" {
        let clean = cleanAntigravityUserText(obj["content"] as? String ?? ""); guard !clean.isEmpty else { return }
        recordUser(prefix: "ag", author: "Antigravity", flush: true, id: agId("u", clean), text: clean, ts: ts, state: &state)
      } else if src == "MODEL" && type == "PLANNER_RESPONSE" {
        let content = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        recordAssistant(author: "Antigravity", id: agId("a", content), text: content, tools: (obj["tool_calls"] as? [[String: Any]])?.count ?? 0,
                        ts: ts, model: (obj["model"] as? String).map(shortModelName), trackMeta: true, state: &state)
      }
      return
    }
    if kind == .claude {
      if let c = (obj["customTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { state.sessionTitle = c }
      if (obj["isSidechain"] as? Bool) == true { return }
    } else if (obj["type"] as? String) != "message" { return }

    guard let msg = obj["message"] as? [String: Any] else { return }
    let roleStr = (kind == .claude) ? (obj["type"] as? String ?? "") : (msg["role"] as? String ?? "")
    guard roleStr == "user" || roleStr == "assistant" else { return }
    let rawTS = obj["timestamp"] as? String ?? "", ts = formatISOHHMM(rawTS), model = (msg["model"] as? String).map(shortModelName)
    let (text, tools) = extractClaudeContent(msg["content"], isUser: roleStr == "user")
    let uid = (kind == .claude) ? ((obj["uuid"] as? String) ?? (msg["id"] as? String)) : ((obj["id"] as? String) ?? (obj["uuid"] as? String))
    let pfx = (kind == .claude) ? "cl" : "omp", author = (kind == .claude) ? "Claude" : "OMP"
    let id = uid.map { "\(pfx)-\(roleStr)-\($0)" } ?? "\(pfx)-\(roleStr)-\(TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(text.prefix(96))"))"
    if roleStr == "user" {
      guard !text.isEmpty, !(kind == .omp && (text.contains("## How I work") || text.contains("SOUL.md"))) else { return }
      if kind == .claude && state.sessionTitle == defaultSlugTitle { state.sessionTitle = String(text.prefix(24)) }
      recordUser(prefix: pfx, author: author, flush: kind == .claude, id: id, text: text, ts: ts, state: &state)
    } else {
      recordAssistant(author: author, id: id, text: text, tools: tools, ts: ts, model: model, trackMeta: kind == .claude, state: &state)
    }
  }

  private static func recordUser(prefix: String, author: String, flush: Bool, id: String, text: String, ts: String, state: inout TranscriptParseState) {
    if flush && state.pendingToolCount > 0 && !state.hasFinalReplyForTurn {
      appendTurn(SessionTurn(id: "\(prefix)-sum-\(state.baseTurns.last?.id ?? "start")", role: .status, author: author,
                             text: "已执行工具 ×\(state.pendingToolCount)", timestampLabel: state.lastTurnTS,
                             toolCount: state.pendingToolCount, modelLabel: state.lastTurnModel), into: &state.baseTurns, seen: &state.seenTurnIds)
    }
    state.pendingToolCount = 0; state.hasFinalReplyForTurn = false
    if flush { state.lastTurnTS = ts; state.lastTurnModel = nil }
    appendTurn(SessionTurn(id: id, role: .user, author: "我", text: clampTurnText(text), timestampLabel: ts, toolCount: 0, modelLabel: nil),
               into: &state.baseTurns, seen: &state.seenTurnIds)
  }

  private static func recordAssistant(author: String, id: String, text: String, tools: Int, ts: String, model: String?, trackMeta: Bool, state: inout TranscriptParseState) {
    if trackMeta { if !ts.isEmpty { state.lastTurnTS = ts }; if let model { state.lastTurnModel = model } }
    if tools > 0 { state.pendingToolCount += tools; return }
    guard !text.isEmpty else { return }
    appendTurn(SessionTurn(id: id, role: .assistant, author: author, text: clampTurnText(text), timestampLabel: ts, toolCount: state.pendingToolCount, modelLabel: model),
               into: &state.baseTurns, seen: &state.seenTurnIds)
    state.pendingToolCount = 0; state.hasFinalReplyForTurn = true
  }

  private static func finalize(kind: AgentTranscriptKind, url: URL, st: (size: UInt64, mtime: Date, inode: UInt64), lastOffset: UInt64,
                               partialTail: Data, discardingOversizedLine: Bool, state: TranscriptParseState) -> ParsedTranscriptSession {
    var display = state
    if !partialTail.isEmpty && !discardingOversizedLine, let line = String(data: partialTail, encoding: .utf8),
       TranscriptIncrementalHelper.shouldDecodeLine(line, kind: kind, isHead: false), let obj = decodeDict(line) {
      consumeObject(obj, kind: kind, defaultSlugTitle: kind == .claude ? prettyProjectSlug(display.projectSlug) : "", state: &display)
    }
    var turns = display.baseTurns, seen = display.seenTurnIds
    if kind != .omp && display.pendingToolCount > 0 && !display.hasFinalReplyForTurn {
      appendTurn(SessionTurn(id: "\(kind == .antigravity ? "ag" : "cl")-sum-active-\(turns.last?.id ?? "start")-\(display.pendingToolCount)",
                             role: .status, author: kind == .antigravity ? "Antigravity" : "Claude",
                             text: "执行中 · 已调用工具 ×\(display.pendingToolCount)", timestampLabel: display.lastTurnTS,
                             toolCount: display.pendingToolCount, modelLabel: display.lastTurnModel), into: &turns, seen: &seen)
    }
    let dateStr = dateLock.withLock { shortDateFormatter.string(from: st.mtime) }
    let sid = (kind == .antigravity) ? url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent : url.deletingPathExtension().lastPathComponent
    let sub = (kind == .antigravity) ? "\(turns.count) 条 · \(dateStr)" : "\(prettyProjectSlug(state.projectSlug)) · \(dateStr)"
    return ParsedTranscriptSession(filePath: url.path, fileSize: st.size, inode: st.inode, lastOffset: lastOffset, mtime: st.mtime,
                                   partialTail: partialTail, discardingOversizedLine: discardingOversizedLine, state: state,
                                   descriptor: SessionDescriptor(id: sid, title: state.sessionTitle, subtitle: sub, filePath: url.path, updatedAt: st.mtime), turns: turns)
  }

  private static func appendTurn(_ turn: SessionTurn, into turns: inout [SessionTurn], seen: inout Set<String>) {
    if turn.role == .status, let last = turns.last, last.role == .status {
      turns[turns.count - 1] = SessionTurn(id: last.id, role: .status, author: last.author, text: "调用工具 ×\(last.toolCount + turn.toolCount)",
                                           timestampLabel: turn.timestampLabel.isEmpty ? last.timestampLabel : turn.timestampLabel,
                                           toolCount: last.toolCount + turn.toolCount, modelLabel: turn.modelLabel ?? last.modelLabel)
      return
    }
    var cand = turn
    if cand.role != .status && seen.contains(cand.id) {
      var n = 2; while seen.contains("\(turn.id)-d\(n)") { n += 1 }
      cand = SessionTurn(id: "\(turn.id)-d\(n)", role: turn.role, author: turn.author, text: turn.text, timestampLabel: turn.timestampLabel, toolCount: turn.toolCount, modelLabel: turn.modelLabel)
    }
    seen.insert(cand.id); turns.append(cand)
  }

  private static func decodeDict(_ line: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] }

  private static func extractClaudeContent(_ raw: Any?, isUser: Bool) -> (String, Int) {
    if let s = raw as? String { return (cleanClaudeText(s, isUser: isUser), 0) }
    guard let blocks = raw as? [[String: Any]] else { return ("", 0) }
    var texts: [String] = [], tools = 0
    for b in blocks {
      let t = b["type"] as? String ?? ""
      if t == "text", let s = b["text"] as? String { let c = cleanClaudeText(s, isUser: isUser); if !c.isEmpty { texts.append(c) } }
      else if t == "tool_use" || t == "toolCall" { tools += 1 }
    }
    return (texts.joined(separator: "\n"), tools)
  }

  private static func stripTags(_ input: String, _ tags: [String]) -> String {
    var out = input
    for tag in tags {
      let open = "<\(tag)>", close = "</\(tag)>"
      while let r1 = out.range(of: open), let r2 = out.range(of: close, range: r1.upperBound..<out.endIndex) { out.removeSubrange(r1.lowerBound..<r2.upperBound) }
    }
    return out
  }

  private static func cleanAntigravityUserText(_ raw: String) -> String {
    var txt = raw
    if let r1 = txt.range(of: "<USER_REQUEST>"), let r2 = txt.range(of: "</USER_REQUEST>", range: r1.upperBound..<txt.endIndex) {
      txt = String(txt[r1.upperBound..<r2.lowerBound])
    } else { txt = stripTags(txt, ["CONTEXT_SUMMARY", "SYSTEM_MESSAGE", "ADDITIONAL_METADATA"]) }
    if let re = htmlTagRegex { txt = re.stringByReplacingMatches(in: txt, range: NSRange(txt.startIndex..., in: txt), withTemplate: " ") }
    txt = txt.trimmingCharacters(in: .whitespacesAndNewlines)
    return txt.hasPrefix("Error: A response attempt was blocked") ? "" : txt
  }

  private static func cleanClaudeText(_ raw: String, isUser: Bool) -> String {
    let txt = stripTags(raw, ["system-reminder", "local-command-caveat", "local-command-stdout", "command-name", "command-message", "command-args"]).trimmingCharacters(in: .whitespacesAndNewlines)
    return (isUser && (txt.hasPrefix("[Request interrupted") || txt.hasPrefix("This session is being continued"))) ? "" : txt
  }

  private static func clampTurnText(_ text: String) -> String {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.count <= 2400 ? t : String(t.prefix(2400)) + "\n…[已节选前 2400 字，完整内容见原会话]"
  }

  private static func formatISOHHMM(_ iso: String?) -> String {
    guard let iso, iso.count >= 16, let i = iso.firstIndex(of: "T") else { return "" }
    let a = iso.index(after: i)
    return String(iso[a..<(iso.index(a, offsetBy: 5, limitedBy: iso.endIndex) ?? iso.endIndex)])
  }

  private static func shortModelName(_ raw: String) -> String {
    let c = raw.replacingOccurrences(of: "models/", with: ""); return c.count > 24 ? String(c.prefix(24)) : c
  }

  private static func prettyProjectSlug(_ slug: String) -> String {
    let cur = NSUserName()
    let parts = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).split(separator: "-").map(String.init).filter { $0 != "Users" && $0 != cur && $0 != "Documents" }
    return (parts.last?.isEmpty == false) ? parts.suffix(2).joined(separator: "/") : (slug.isEmpty ? "会话" : String(slug.prefix(22)))
  }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
