import ApplicationServices
import Cocoa
import Darwin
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
  private var loopTask: Task<Void, Never>?, immediateTask: Task<Void, Never>?
  private var isStarted = false, isRefreshing = false, pendingRefresh = false, pendingForceRescan = false, isSystemSuspended = false
  private let parserEngine = TranscriptParserEngine()
  nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
  private nonisolated static let sharedLatestPaths = OSAllocatedUnfairLock<[AgentTranscriptKind: String]>(initialState: [:])

  deinit {
    workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
  }

  nonisolated static func cachedLatestPath(for kind: AgentTranscriptKind) -> String? { sharedLatestPaths.withLock { $0[kind] } }
  nonisolated static func publishLatestPath(_ path: String?, for kind: AgentTranscriptKind) { sharedLatestPaths.withLock { $0[kind] = path } }
  nonisolated static func loadSessionFile(url: URL, kind: AgentTranscriptKind, previous: ParsedTranscriptSession? = nil, forceSeekFailureForTesting: Bool = false) -> ParsedTranscriptSession? { TranscriptParserCore.loadOrUpdate(url: url, kind: kind, previous: previous, forceSeekFailure: forceSeekFailureForTesting) }

  func start() {
    isStarted = true
    if workspaceObservers.isEmpty {
      let ws = NSWorkspace.shared.notificationCenter
      let suspendNames: [NSNotification.Name] = [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
      let resumeNames: [NSNotification.Name] = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]
      workspaceObservers = suspendNames.map { n in
        ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.isSystemSuspended = true }
        }
      } + resumeNames.map { n in
        ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.isSystemSuspended = false
            if self.isStarted && !self.targetEntities.isEmpty {
              self.immediateTask?.cancel()
              self.immediateTask = Task { [weak self] in await self?.refreshNow(forceCatalogRescan: true) }
            }
          }
        }
      }
    }
    syncLoop()
  }

  func stop() {
    isStarted = false; loopTask?.cancel(); loopTask = nil; immediateTask?.cancel(); immediateTask = nil
    workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; workspaceObservers.removeAll()
  }

  func refreshImmediate() {
    guard isStarted, !isSystemSuspended else { return }
    immediateTask?.cancel()
    immediateTask = Task { [weak self] in await self?.refreshNow(forceCatalogRescan: true) }
  }
  func snapshot(for entityId: String) -> EntitySessionSnapshot? { snapshotsByEntityId[entityId] }
  func supportsStructuredTranscript(for entity: StageEntity) -> Bool { AppProfile.transcriptKind(bundleId: entity.bundleId, baseId: entity.baseId, name: entity.name) != nil }
  func selectSession(for entityId: String, sessionId: String) {
    selectedSessionIds[entityId] = sessionId
    guard isStarted else { return }
    immediateTask?.cancel()
    immediateTask = Task { [weak self] in await self?.refreshNow(forceCatalogRescan: false) }
  }

  private func syncLoop() {
    guard isStarted && !targetEntities.isEmpty else { loopTask?.cancel(); loopTask = nil; return }
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self, !self.isSystemSuspended { await self.refreshNow(forceCatalogRescan: false) }
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_800_000_000))
      }
    }
  }

  func updateTargets(entities: [StageEntity], cliMessages: [StoredMessage]) {
    let rel = entities.filter { supportsStructuredTranscript(for: $0) }, changed = rel.map(\.id) != targetEntities.map(\.id)
    let liveIds = Set(rel.map(\.id))
    if !selectedSessionIds.isEmpty { selectedSessionIds = selectedSessionIds.filter { liveIds.contains($0.key) } }
    targetEntities = rel; extraCliMsgs = Dictionary(grouping: cliMessages, by: \.entityId); syncLoop()
    if changed && isStarted && !isSystemSuspended {
      immediateTask?.cancel()
      immediateTask = Task { [weak self] in await self?.refreshNow(forceCatalogRescan: true) }
    }
  }

  private func refreshNow(forceCatalogRescan: Bool) async {
    guard !isSystemSuspended else { return }
    if isRefreshing { pendingRefresh = true; if forceCatalogRescan { pendingForceRescan = true }; return }
    isRefreshing = true; defer { isRefreshing = false }; var curForce = forceCatalogRescan
    while !Task.isCancelled && !isSystemSuspended {
      pendingRefresh = false; pendingForceRescan = false
      guard !targetEntities.isEmpty else { if !snapshotsByEntityId.isEmpty { snapshotsByEntityId = [:] }; break }
      let res = await parserEngine.collectSnapshots(entities: targetEntities, selectedSessionIds: selectedSessionIds, extraCliMsgs: extraCliMsgs, forceRescan: curForce, frontmostBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
      guard isStarted else { break }
      if res != snapshotsByEntityId { snapshotsByEntityId = res }
      if !pendingRefresh || Task.isCancelled { break }
      curForce = pendingForceRescan
    }
  }
}

private actor TranscriptParserEngine {
  private var catalogLastScanAt: [AgentTranscriptKind: TimeInterval] = [:], catalogPathsByKind: [AgentTranscriptKind: [URL]] = [:], parsedCache: [String: ParsedTranscriptSession] = [:]
  private var lastClaudeHint: String?, lastClaudeHintAt: TimeInterval = -1000, lastFrontWasClaude = false
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser
  private static let axQueue = DispatchQueue(label: "macstage.transcript.ax", qos: .utility)

  func collectSnapshots(entities: [StageEntity], selectedSessionIds: [String: String], extraCliMsgs: [String: [StoredMessage]], forceRescan: Bool, frontmostBundleId: String?) async -> [String: EntitySessionSnapshot] {
    var needed = Set<AgentTranscriptKind>(), kindById: [String: AgentTranscriptKind] = [:], sessionsByKind: [AgentTranscriptKind: [ParsedTranscriptSession]] = [:]
    for e in entities { if let k = AppProfile.transcriptKind(bundleId: e.bundleId, baseId: e.baseId, name: e.name) { needed.insert(k); kindById[e.id] = k } }
    for kind in needed {
      let urls = discoverCandidateFiles(for: kind, forceRescan: forceRescan); SessionTranscriptService.publishLatestPath(urls.first?.path, for: kind)
      var list: [ParsedTranscriptSession] = []
      for u in urls.prefix(8) {
        if let p = loadOrReuse(url: u, kind: kind), !p.turns.isEmpty || list.isEmpty { list.append(p) }
      }
      sessionsByKind[kind] = list.sorted { a, b in (kind == .antigravity && (a.turns.count >= 2) != (b.turns.count >= 2)) ? a.turns.count >= 2 : a.mtime > b.mtime }
    }
    var claudeHint: String?
    if entities.contains(where: { kindById[$0.id] == .claude }) {
      let isFront = frontmostBundleId == BundleID.claude
      let nowUp = ProcessInfo.processInfo.systemUptime
      if isFront && (nowUp - lastClaudeHintAt) >= (lastFrontWasClaude ? 15.0 : 3.0) {
        lastClaudeHintAt = nowUp
        if let h = await readFrontClaudeWebTitleHintOffCooperativePool() { lastClaudeHint = h }
      }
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
    let nowUp = ProcessInfo.processInfo.systemUptime
    if let last = catalogLastScanAt[kind], (nowUp - last) < (forceRescan ? 2.5 : 14.0), let c = catalogPathsByKind[kind], !c.isEmpty {
      return c.map { ($0, TranscriptParserCore.fileStat(path: $0.path)?.mtime ?? .distantPast) }.sorted { $0.1 > $1.1 }.map(\.0)
    }
    let fm = FileManager.default; var found: [(url: URL, mtime: Date)] = []
    if kind == .antigravity {
      let base = homeDir.appendingPathComponent(".gemini/antigravity/brain").path
      var rich: [(URL, Date)] = [], small: [(URL, Date)] = []
      let dirs = ((try? fm.contentsOfDirectory(atPath: base)) ?? []).filter { !$0.hasPrefix(".") }
      // Bound directory stat count on long-lived machines: prioritize most recently modified brain folders first if huge.
      let candidates: [String]
      if dirs.count > 400 {
        candidates = dirs.prefix(1200).compactMap { n -> (String, Date)? in
          guard let mt = TranscriptParserCore.dirMtime(path: "\(base)/\(n)") else { return nil }
          return (n, mt)
        }.sorted { $0.1 > $1.1 }.prefix(200).map(\.0)
      } else {
        candidates = dirs
      }
      for n in candidates {
        let tx = "\(base)/\(n)/.system_generated/logs/transcript.jsonl"
        guard let st = TranscriptParserCore.fileStat(path: tx), st.size > 400 else { continue }
        if st.size >= 32_768 { rich.append((URL(fileURLWithPath: tx), st.mtime)) } else { small.append((URL(fileURLWithPath: tx), st.mtime)) }
      }
      found = Array(rich.sorted { $0.1 > $1.1 }.prefix(12)) + Array(small.sorted { $0.1 > $1.1 }.prefix(max(0, 12 - rich.count)))
    } else {
      let root = homeDir.appendingPathComponent(kind == .claude ? ".claude/projects" : ".omp/agent/sessions"), minSz: UInt64 = kind == .claude ? 400 : 300
      let dirs = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
        .prefix(500)
        .map { ($0, TranscriptParserCore.dirMtime(path: $0.path) ?? .distantPast) }
        .sorted { $0.1 > $1.1 }.prefix(24)
      for (dir, _) in dirs {
        let entries = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".jsonl") && !$0.hasPrefix(".") && !(kind == .omp && $0.hasPrefix(".__")) }
        for n in entries.prefix(300) {
          let p = dir.path + "/" + n
          if let st = TranscriptParserCore.fileStat(path: p), st.size > minSz { found.append((URL(fileURLWithPath: p), st.mtime)) }
        }
      }
    }
    let top = Array(found.sorted { $0.mtime > $1.mtime }.prefix(16).map(\.url))
    catalogLastScanAt[kind] = ProcessInfo.processInfo.systemUptime; catalogPathsByKind[kind] = top
    return top
  }

  private func loadOrReuse(url: URL, kind: AgentTranscriptKind) -> ParsedTranscriptSession? {
    guard let p = TranscriptParserCore.loadOrUpdate(url: url, kind: kind, previous: parsedCache[url.path]) else { return nil }
    parsedCache[url.path] = p
    if parsedCache.count > 48 {
      let live = Set(catalogPathsByKind.values.flatMap { $0.map(\.path) }); parsedCache = parsedCache.filter { live.contains($0.key) }
      if parsedCache.count > 48 { let keep = Set(parsedCache.values.sorted { $0.mtime > $1.mtime }.prefix(48).map(\.filePath)); parsedCache = parsedCache.filter { keep.contains($0.key) } }
    }
    return p
  }

  private func readFrontClaudeWebTitleHintOffCooperativePool() async -> String? {
    await withCheckedContinuation { cont in
      Self.axQueue.async {
        cont.resume(returning: Self.readFrontClaudeWebTitleHintSync())
      }
    }
  }

  private nonisolated static func readFrontClaudeWebTitleHintSync() -> String? {
    guard AXIsProcessTrusted(), let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.claude).first,
          let win = AXWindowGateway.findWindow(pid: app.processIdentifier, windowTitle: nil) else { return nil }
    let deadline = ProcessInfo.processInfo.systemUptime + 0.4
    var raw: String?
    AXWindowGateway.walkTree(of: win, maxNodes: 100, maxDepth: 5) { el, role, _ in
      guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
      AXWindowGateway.applyTimeout(el, seconds: 0.2)
      if role == "AXWebArea", let t = AXWindowGateway.title(of: el)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { raw = t; return false }
      return true
    }
    guard var out = raw else { return nil }
    if let r = out.range(of: " - Claude", options: .backwards) { out = String(out[..<r.lowerBound]) }
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

private enum TranscriptParserCore {
  private static let dateLock = NSLock(), shortDateFmt: DateFormatter = { let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"; return df }(), htmlTagRe = try? NSRegularExpression(pattern: "<[^>]+>")

  static func dirMtime(path: String) -> Date? {
    var st = stat(); guard stat(path, &st) == 0 else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9)
  }

  static func fileStat(path: String) -> (size: UInt64, mtime: Date, inode: UInt64)? {
    var st = stat(); guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    return (UInt64(max(0, st.st_size)), Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9), UInt64(st.st_ino))
  }

  private static func preadRange(fd: Int32, offset: UInt64, maxCount: Int) -> Data? {
    guard maxCount > 0 else { return Data() }
    var buf = Data(count: maxCount)
    var total = 0
    while total < maxCount {
      let n = buf.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.pread(fd, base.advanced(by: total), maxCount - total, off_t(offset) + off_t(total))
      }
      if n > 0 { total += n } else if n == 0 { break } else if errno == EINTR { continue } else { return nil }
    }
    if total < maxCount { buf.removeSubrange(total..<maxCount) }
    return buf
  }

  static func loadOrUpdate(url: URL, kind: AgentTranscriptKind, previous: ParsedTranscriptSession?, forceSeekFailure: Bool = false) -> ParsedTranscriptSession? {
    guard let st = fileStat(path: url.path) else { return nil }
    if let prev = previous, prev.inode == st.inode, prev.fileSize == st.size, prev.mtime == st.mtime, prev.lastOffset == st.size { return prev }
    return autoreleasepool { readIncrementalJSONL(url: url, kind: kind, st: st, previous: previous, forceSeekFailure: forceSeekFailure) }
  }

  private static func readIncrementalJSONL(url: URL, kind: AgentTranscriptKind, st: (size: UInt64, mtime: Date, inode: UInt64), previous: ParsedTranscriptSession?, forceSeekFailure: Bool) -> ParsedTranscriptSession? {
    let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var fst = stat()
    guard fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG else { return nil }
    let liveSize = UInt64(max(0, fst.st_size))
    let liveInode = UInt64(fst.st_ino)
    let liveMtime = Date(timeIntervalSince1970: TimeInterval(fst.st_mtimespec.tv_sec) + TimeInterval(fst.st_mtimespec.tv_nsec) / 1e9)
    let liveSt = (size: liveSize, mtime: liveMtime, inode: liveInode)

    if let prev = previous, prev.inode == liveInode, liveSize > prev.lastOffset, (liveSize - prev.lastOffset) <= 1_200_000, !forceSeekFailure {
      let want = Int(min(liveSize - prev.lastOffset, 1_200_000))
      if let delta = preadRange(fd: fd, offset: prev.lastOffset, maxCount: want) {
        let sp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: prev.partialTail, incoming: delta, dropFirstPartialLine: false, discardingOversizedLine: prev.discardingOversizedLine)
        var state = prev.state
        if !sp.lines.isEmpty { consumeLines(sp.lines, kind: kind, state: &state) }
        let newOffset = prev.lastOffset + UInt64(delta.count)
        let recordedSt = (size: newOffset, mtime: liveMtime, inode: liveInode)
        return finalize(kind: kind, url: url, st: recordedSt, lastOffset: newOffset, partialTail: sp.remainingPartial, discardingOversizedLine: sp.discardingOversizedLine, state: state)
      }
    }

    let headB: UInt64 = 16_384, tailB: UInt64 = 1_200_000
    var headL: [String] = [], tailL: [String] = [], partial = Data(), disc = false, endOff: UInt64 = 0
    if liveSize <= headB + tailB {
      guard let d = preadRange(fd: fd, offset: 0, maxCount: max(1, Int(min(liveSize + 65_536, headB + tailB + 65_536)))) else { return nil }
      let sp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: d, dropFirstPartialLine: false, discardingOversizedLine: false)
      headL = Array(sp.lines.prefix(24)); tailL = sp.lines; partial = sp.remainingPartial; disc = sp.discardingOversizedLine; endOff = UInt64(d.count)
    } else {
      guard let hd = preadRange(fd: fd, offset: 0, maxCount: Int(headB)) else { return nil }
      let hSp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: hd, dropFirstPartialLine: false, discardingOversizedLine: false)
      headL = hSp.lines
      let off = liveSize > tailB ? (liveSize - tailB) : 0
      let wantTail = max(1, Int(min(tailB + 65_536, liveSize > off ? (liveSize - off + 4096) : tailB)))
      if let td = preadRange(fd: fd, offset: off, maxCount: wantTail) {
        let tSp = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: td, dropFirstPartialLine: off > 0, discardingOversizedLine: false)
        tailL = tSp.lines; partial = tSp.remainingPartial; disc = tSp.discardingOversizedLine; endOff = off + UInt64(td.count)
      } else {
        tailL = hSp.lines; partial = hSp.remainingPartial; disc = hSp.discardingOversizedLine; endOff = UInt64(hd.count)
      }
    }
    var state = initState(kind: kind, url: url, headLines: headL)
    consumeLines(tailL, kind: kind, state: &state)
    let recordedSt = (size: min(liveSt.size, endOff), mtime: liveSt.mtime, inode: liveSt.inode)
    return finalize(kind: kind, url: url, st: recordedSt, lastOffset: endOff, partialTail: partial, discardingOversizedLine: disc, state: state)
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
    for line in lines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: kind, isHead: false) {
      autoreleasepool {
        if let o = decodeDict(line) { consumeObj(o, kind: kind, defSlug: defSlug, state: &state) }
      }
    }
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
  private static func stripTags(_ s: String, _ tags: [String]) -> String {
    var o = s
    for t in tags {
      var iterations = 0
      while iterations < 64, let r1 = o.range(of: "<\(t)>"), let r2 = o.range(of: "</\(t)>", range: r1.upperBound..<o.endIndex) {
        o.removeSubrange(r1.lowerBound..<r2.upperBound)
        iterations += 1
      }
    }
    return o
  }
  private static func cleanAGUser(_ raw: String) -> String {
    var t: String
    if let r1 = raw.range(of: "<USER_REQUEST>"), let r2 = raw.range(of: "</USER_REQUEST>", range: r1.upperBound..<raw.endIndex) {
      let sub = raw[r1.upperBound..<r2.lowerBound]
      t = sub.count > 16_000 ? String(sub.prefix(16_000)) : String(sub)
    } else {
      let pre = raw.count > 24_000 ? String(raw.prefix(24_000)) : raw
      t = stripTags(pre, ["CONTEXT_SUMMARY", "SYSTEM_MESSAGE", "ADDITIONAL_METADATA"])
    }
    if t.count > 16_000 { t = String(t.prefix(16_000)) }
    if let re = htmlTagRe { t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ") }
    t = t.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.hasPrefix("Error: A response attempt was blocked") ? "" : t
  }
  private static func cleanClaude(_ raw: String, _ isUser: Bool) -> String {
    let pre = raw.count > 24_000 ? String(raw.prefix(24_000)) : raw
    let t = stripTags(pre, ["system-reminder", "local-command-caveat", "local-command-stdout", "command-name", "command-message", "command-args"]).trimmingCharacters(in: .whitespacesAndNewlines)
    return (isUser && (t.hasPrefix("[Request interrupted") || t.hasPrefix("This session is being continued"))) ? "" : t
  }
  private static func clampText(_ s: String) -> String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.count <= 2400 ? t : String(t.prefix(2400)) + "\n…[已节选前 2400 字，完整内容见原会话]" }
  private static func isoHHMM(_ iso: String?) -> String { guard let iso, iso.count >= 16, let i = iso.firstIndex(of: "T") else { return "" }; let a = iso.index(after: i); return String(iso[a..<(iso.index(a, offsetBy: 5, limitedBy: iso.endIndex) ?? iso.endIndex)]) }
  private static func shortModel(_ raw: String) -> String { let c = raw.replacingOccurrences(of: "models/", with: ""); return c.count > 24 ? String(c.prefix(24)) : c }
  private static func prettySlug(_ slug: String) -> String { let cur = NSUserName(), p = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).split(separator: "-").map(String.init).filter { $0 != "Users" && $0 != cur && $0 != "Documents" }; return (p.last?.isEmpty == false) ? p.suffix(2).joined(separator: "/") : (slug.isEmpty ? "会话" : String(slug.prefix(22))) }
}
private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
