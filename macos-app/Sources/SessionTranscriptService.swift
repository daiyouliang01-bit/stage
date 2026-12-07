import ApplicationServices
import Cocoa
import Foundation

struct SessionTurn: Identifiable, Equatable {
  enum Role: String, Equatable {
    case user
    case assistant
    case status
  }

  let id: String
  let role: Role
  let author: String
  let text: String
  let timestampLabel: String
  let toolCount: Int
  let modelLabel: String?
}

struct SessionDescriptor: Identifiable, Equatable {
  let id: String
  let title: String
  let subtitle: String
  let filePath: String
  let updatedAt: Date
}

struct EntitySessionSnapshot: Equatable {
  let entityId: String
  let activeSessionId: String
  let availableSessions: [SessionDescriptor]
  let turns: [SessionTurn]
  let updatedAt: Date

  static func == (lhs: EntitySessionSnapshot, rhs: EntitySessionSnapshot) -> Bool {
    lhs.entityId == rhs.entityId
      && lhs.activeSessionId == rhs.activeSessionId
      && lhs.availableSessions == rhs.availableSessions
      && lhs.turns == rhs.turns
  }
}

/// 会话来源种类统一由 AppProfile 判定。
private typealias SessionProviderKind = AgentTranscriptKind

private struct CachedParsedSession {
  let filePath: String
  let fileSize: UInt64
  let mtime: Date
  let inode: UInt64
  let lastOffset: UInt64
  let partialTail: Data
  let sessionTitle: String
  let projectSlug: String
  let baseTurns: [SessionTurn]
  let pendingToolCount: Int
  let hasFinalReplyForTurn: Bool
  let lastTurnTS: String
  let lastTurnModel: String?
  let descriptor: SessionDescriptor
  let turns: [SessionTurn]
}

@MainActor
final class SessionTranscriptService: ObservableObject {
  @Published var snapshotsByEntityId: [String: EntitySessionSnapshot] = [:]

  private var targetEntities: [StageEntity] = []
  private var selectedSessionIds: [String: String] = [:]
  private var extraCliMessagesByEntityId: [String: [StoredMessage]] = [:]
  private var loopTask: Task<Void, Never>?
  private var isRefreshing = false
  private var pendingRefresh = false
  private var pendingForceRescan = false

  // Worker-side cache protected on background actor/queue via actor isolation
  private let parserEngine = TranscriptParserEngine()

  func start() {
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self {
          await self.refreshNow(forceCatalogRescan: false)
        }
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_800_000_000))
      }
    }
  }

  func stop() {
    loopTask?.cancel()
    loopTask = nil
  }

  func updateTargets(entities: [StageEntity], cliMessages: [StoredMessage]) {
    let relevant = entities.filter { Self.providerKind(for: $0) != nil }
    var groupedCli: [String: [StoredMessage]] = [:]
    for m in cliMessages {
      groupedCli[m.entityId, default: []].append(m)
    }

    let idsChanged = relevant.map(\.id) != targetEntities.map(\.id)
    targetEntities = relevant
    extraCliMessagesByEntityId = groupedCli

    if idsChanged {
      Task {
        await refreshNow(forceCatalogRescan: true)
      }
    }
  }

  func selectSession(for entityId: String, sessionId: String) {
    selectedSessionIds[entityId] = sessionId
    Task {
      await refreshNow(forceCatalogRescan: false)
    }
  }

  func refreshImmediate() {
    Task {
      await refreshNow(forceCatalogRescan: true)
    }
  }

  func snapshot(for entityId: String) -> EntitySessionSnapshot? {
    snapshotsByEntityId[entityId]
  }

  func supportsStructuredTranscript(for entity: StageEntity) -> Bool {
    Self.providerKind(for: entity) != nil
  }

  private static func providerKind(for entity: StageEntity) -> SessionProviderKind? {
    AppProfile.transcriptKind(bundleId: entity.bundleId, baseId: entity.baseId, name: entity.name)
  }

  private func refreshNow(forceCatalogRescan: Bool) async {
    if isRefreshing {
      pendingRefresh = true
      if forceCatalogRescan { pendingForceRescan = true }
      return
    }

    isRefreshing = true
    defer { isRefreshing = false }

    var currentForce = forceCatalogRescan
    while !Task.isCancelled {
      pendingRefresh = false
      pendingForceRescan = false

      let entitiesCopy = targetEntities
      guard !entitiesCopy.isEmpty else {
        if !snapshotsByEntityId.isEmpty {
          snapshotsByEntityId = [:]
        }
        break
      }

      let selectedCopy = selectedSessionIds
      let cliCopy = extraCliMessagesByEntityId
      let frontmostBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
      let engine = parserEngine

      let result = await engine.collectSnapshots(
        entities: entitiesCopy,
        selectedSessionIds: selectedCopy,
        extraCliMessagesByEntityId: cliCopy,
        forceCatalogRescan: currentForce,
        frontmostBundleId: frontmostBundleId
      )

      if result != snapshotsByEntityId {
        snapshotsByEntityId = result
      }

      if !pendingRefresh || Task.isCancelled {
        break
      }
      currentForce = pendingForceRescan
    }
  }
}

private actor TranscriptParserEngine {
  private var catalogLastScanAt: [SessionProviderKind: Date] = [:]
  private var catalogPathsByKind: [SessionProviderKind: [URL]] = [:]
  private var parsedCacheByPath: [String: CachedParsedSession] = [:]
  /// Claude 网页标题的 AX 遍历较重，只在 Claude 处于前台且冷却期到期时重新读，否则沿用上次结果
  private var lastClaudeHint: String?
  private var lastClaudeHintProbeAt: Date = .distantPast
  private var lastFrontmostWasClaude = false
  private let shortDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "MM-dd HH:mm"
    return df
  }()
  private static let htmlTagRegex = try? NSRegularExpression(pattern: "<[^>]+>")

  private let homeDir = FileManager.default.homeDirectoryForCurrentUser

  func collectSnapshots(
    entities: [StageEntity],
    selectedSessionIds: [String: String],
    extraCliMessagesByEntityId: [String: [StoredMessage]],
    forceCatalogRescan: Bool,
    frontmostBundleId: String?
  ) -> [String: EntitySessionSnapshot] {
    var neededKinds = Set<SessionProviderKind>()
    var kindByEntityId: [String: SessionProviderKind] = [:]
    for ent in entities {
      if let k = AppProfile.transcriptKind(bundleId: ent.bundleId, baseId: ent.baseId, name: ent.name) {
        neededKinds.insert(k)
        kindByEntityId[ent.id] = k
      }
    }

    var sessionsByKind: [SessionProviderKind: [CachedParsedSession]] = [:]
    for kind in neededKinds {
      let urls = discoverCandidateFiles(for: kind, forceRescan: forceCatalogRescan)
      var parsedList: [CachedParsedSession] = []
      for url in urls.prefix(8) {
        if let parsed = loadOrReuseSession(url: url, kind: kind) {
          if !parsed.turns.isEmpty || parsedList.isEmpty {
            parsedList.append(parsed)
          }
        }
      }
      parsedList.sort { a, b in
        if kind == .antigravity {
          let aRich = a.turns.count >= 2
          let bRich = b.turns.count >= 2
          if aRich != bRich { return aRich }
        }
        return a.mtime > b.mtime
      }
      sessionsByKind[kind] = parsedList
    }

    var snapshots: [String: EntitySessionSnapshot] = [:]
    var claudeHint: String? = nil
    if entities.contains(where: { kindByEntityId[$0.id] == .claude }) {
      let isClaudeFront = (frontmostBundleId == BundleID.claude)
      if isClaudeFront {
        let now = Date()
        let cooldown: TimeInterval = lastFrontmostWasClaude ? 15.0 : 3.0
        if now.timeIntervalSince(lastClaudeHintProbeAt) >= cooldown {
          lastClaudeHintProbeAt = now
          if let hint = readFrontClaudeWebTitleHint() {
            lastClaudeHint = hint
          }
        }
      }
      lastFrontmostWasClaude = isClaudeFront
      claudeHint = lastClaudeHint
    }

    for ent in entities {
      guard let kind = kindByEntityId[ent.id] else { continue }
      let sessions = sessionsByKind[kind] ?? []
      let descriptors = sessions.map(\.descriptor)

      let preferredId = selectedSessionIds[ent.id]
      let chosen: CachedParsedSession? = {
        if let pid = preferredId, let match = sessions.first(where: { $0.descriptor.id == pid }) {
          return match
        }
        if kind == .claude, let hint = claudeHint, !hint.isEmpty {
          let lowerHint = hint.lowercased()
          if let exactTitleMatch = sessions.first(where: {
            let t = $0.descriptor.title.lowercased()
            return !t.isEmpty && (lowerHint.contains(t) || t.contains(lowerHint.prefix(12)))
          }) {
            return exactTitleMatch
          }
        }
        // For multi-window entities, try matching window title fragment if unique
        let cleanTitle = ent.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !cleanTitle.isEmpty {
          if let titleMatch = sessions.first(where: {
            let t = $0.descriptor.title.lowercased()
            let sub = $0.descriptor.subtitle.lowercased()
            return (!t.isEmpty && cleanTitle.contains(t.prefix(8))) || (!sub.isEmpty && cleanTitle.contains(sub))
          }) {
            return titleMatch
          }
        }
        return sessions.first
      }()

      var turns = chosen?.turns ?? []
      if kind == .omp, let cliMsgs = extraCliMessagesByEntityId[ent.id], !cliMsgs.isEmpty {
        let converted = cliMsgs.suffix(24).map { m in
          SessionTurn(
            id: "cli-\(m.id)",
            role: (m.role == "user" || m.role == "me") ? .user : .assistant,
            author: m.author,
            text: m.text,
            timestampLabel: m.timeLabel,
            toolCount: 0,
            modelLabel: "OMP CLI"
          )
        }
        turns.append(contentsOf: converted)
      }

      snapshots[ent.id] = EntitySessionSnapshot(
        entityId: ent.id,
        activeSessionId: chosen?.descriptor.id ?? "",
        availableSessions: descriptors,
        turns: Array(turns.suffix(80)),
        updatedAt: chosen?.mtime ?? .distantPast
      )
    }

    return snapshots
  }

  private func discoverCandidateFiles(for kind: SessionProviderKind, forceRescan: Bool) -> [URL] {
    let now = Date()
    let staleInterval: TimeInterval = forceRescan ? 2.5 : 14.0
    if let last = catalogLastScanAt[kind],
       now.timeIntervalSince(last) < staleInterval,
       let cached = catalogPathsByKind[kind], !cached.isEmpty {
      // Fast-path: re-stat cached URLs so mtime order remains accurate
      return sortByMtime(urls: cached)
    }

    let fm = FileManager.default
    var found: [(url: URL, mtime: Date)] = []

    switch kind {
    case .antigravity:
      let brainDir = homeDir.appendingPathComponent(".gemini/antigravity/brain")
      if let dirNames = try? fm.contentsOfDirectory(atPath: brainDir.path) {
        var richSessions: [(url: URL, mtime: Date)] = []
        var smallSessions: [(url: URL, mtime: Date)] = []
        let basePath = brainDir.path
        for name in dirNames where !name.hasPrefix(".") {
          let txPath = "\(basePath)/\(name)/.system_generated/logs/transcript.jsonl"
          var st = stat()
          guard stat(txPath, &st) == 0, st.st_size > 400 else { continue }
          let mt = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
          let url = URL(fileURLWithPath: txPath)
          if st.st_size >= 32_768 {
            richSessions.append((url, mt))
          } else {
            smallSessions.append((url, mt))
          }
        }
        richSessions.sort { $0.mtime > $1.mtime }
        smallSessions.sort { $0.mtime > $1.mtime }
        found = Array(richSessions.prefix(12))
        if found.count < 12 {
          found.append(contentsOf: smallSessions.prefix(12 - found.count))
        }
      }

    case .claude:
      let projectsDir = homeDir.appendingPathComponent(".claude/projects")
      if let projDirs = try? fm.contentsOfDirectory(
        at: projectsDir,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
      ) {
        let sortedProj = projDirs
          .map { ($0, fileStat(path: $0.path)?.mtime ?? .distantPast) }
          .sorted { $0.1 > $1.1 }
          .map(\.0)
        for pdir in sortedProj.prefix(24) {
          if let names = try? fm.contentsOfDirectory(atPath: pdir.path) {
            for name in names where name.hasSuffix(".jsonl") && !name.hasPrefix(".") {
              let fullPath = pdir.path + "/" + name
              if let st = fileStat(path: fullPath), st.size > 400 {
                found.append((URL(fileURLWithPath: fullPath), st.mtime))
              }
            }
          }
        }
      }

    case .omp:
      let sessionsDir = homeDir.appendingPathComponent(".omp/agent/sessions")
      if let sDirs = try? fm.contentsOfDirectory(
        at: sessionsDir,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
      ) {
        let sortedDirs = sDirs
          .map { ($0, fileStat(path: $0.path)?.mtime ?? .distantPast) }
          .sorted { $0.1 > $1.1 }
          .map(\.0)
        for sdir in sortedDirs.prefix(24) {
          if let names = try? fm.contentsOfDirectory(atPath: sdir.path) {
            for name in names where name.hasSuffix(".jsonl") && !name.hasPrefix(".__") && !name.hasPrefix(".") {
              let fullPath = sdir.path + "/" + name
              if let st = fileStat(path: fullPath), st.size > 300 {
                found.append((URL(fileURLWithPath: fullPath), st.mtime))
              }
            }
          }
        }
      }
    }

    found.sort { $0.mtime > $1.mtime }
    let topUrls = Array(found.prefix(16).map(\.url))
    catalogLastScanAt[kind] = now
    catalogPathsByKind[kind] = topUrls
    return topUrls
  }

  private func fileStat(path: String) -> (size: UInt64, mtime: Date, inode: UInt64)? {
    var st = stat()
    guard stat(path, &st) == 0 else { return nil }
    let sec = TimeInterval(st.st_mtimespec.tv_sec)
    let nsec = TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
    return (UInt64(max(0, st.st_size)), Date(timeIntervalSince1970: sec + nsec), UInt64(st.st_ino))
  }

  private func sortByMtime(urls: [URL]) -> [URL] {
    urls
      .map { ($0, fileStat(path: $0.path)?.mtime ?? .distantPast) }
      .sorted { $0.1 > $1.1 }
      .map(\.0)
  }

  private func loadOrReuseSession(url: URL, kind: SessionProviderKind) -> CachedParsedSession? {
    let path = url.path
    guard let st = fileStat(path: path) else {
      return nil
    }
    let sz = st.size
    let mt = st.mtime
    let ino = st.inode

    if let cached = parsedCacheByPath[path],
       cached.inode == ino,
       cached.fileSize == sz,
       cached.mtime == mt {
      return cached
    }

    let parsed: CachedParsedSession
    if let cached = parsedCacheByPath[path],
       cached.inode == ino,
       sz > cached.lastOffset,
       (sz - cached.lastOffset) <= 1_200_000,
       let fh = try? FileHandle(forReadingFrom: url) {
      defer { try? fh.close() }
      let deltaBytes = Int(sz - cached.lastOffset)
      try? fh.seek(toOffset: cached.lastOffset)
      let deltaData = (try? fh.read(upToCount: deltaBytes)) ?? Data()
      let actualEndOffset = cached.lastOffset + UInt64(deltaData.count)
      let (newLines, nextPartial) = TranscriptIncrementalHelper.splitCompleteJSONLLines(
        previousPartial: cached.partialTail,
        incoming: deltaData
      )
      parsed = applyIncrementalUpdate(
        kind: kind,
        url: url,
        size: sz,
        mtime: mt,
        inode: ino,
        lastOffset: actualEndOffset,
        partialTail: nextPartial,
        previous: cached,
        newLines: newLines
      )
    } else {
      let chunk = readHeadAndTailLines(url: url, fileSize: sz, headBytes: 16_384, tailBytes: 1_200_000)
      parsed = parseFullSession(
        kind: kind,
        url: url,
        size: sz,
        mtime: mt,
        inode: ino,
        lastOffset: chunk.endOffset,
        partialTail: chunk.partialTail,
        headLines: chunk.headLines,
        tailLines: chunk.tailLines
      )
    }

    parsedCacheByPath[path] = parsed
    pruneParsedCacheIfNeeded()
    return parsed
  }

  /// 解析缓存上限：先丢弃已不在候选目录里的会话文件，仍超限则按修改时间淘汰最旧的
  private static let parsedCacheLimit = 48

  private func pruneParsedCacheIfNeeded() {
    guard parsedCacheByPath.count > Self.parsedCacheLimit else { return }
    let live = Set(catalogPathsByKind.values.flatMap { $0.map(\.path) })
    parsedCacheByPath = parsedCacheByPath.filter { live.contains($0.key) }
    if parsedCacheByPath.count > Self.parsedCacheLimit {
      let keep = parsedCacheByPath.values
        .sorted { $0.mtime > $1.mtime }
        .prefix(Self.parsedCacheLimit)
        .map(\.filePath)
      let keepSet = Set(keep)
      parsedCacheByPath = parsedCacheByPath.filter { keepSet.contains($0.key) }
    }
  }

  private struct HeadTailChunk {
    let headLines: [String]
    let tailLines: [String]
    let partialTail: Data
    let endOffset: UInt64
  }

  private struct SessionMutableState {
    var sessionTitle: String
    let projectSlug: String
    var baseTurns: [SessionTurn]
    var pendingToolCount: Int
    var hasFinalReplyForTurn: Bool
    var lastTurnTS: String
    var lastTurnModel: String?
  }

  private func readHeadAndTailLines(
    url: URL,
    fileSize: UInt64,
    headBytes: UInt64,
    tailBytes: UInt64
  ) -> HeadTailChunk {
    guard let fh = try? FileHandle(forReadingFrom: url) else {
      return HeadTailChunk(headLines: [], tailLines: [], partialTail: Data(), endOffset: 0)
    }
    defer { try? fh.close() }

    if fileSize <= headBytes + tailBytes {
      let maxCount = max(1, Int(min(fileSize + 65_536, headBytes + tailBytes + 65_536)))
      let data = (try? fh.read(upToCount: maxCount)) ?? Data()
      let split = TranscriptIncrementalHelper.splitCompleteJSONLLines(
        previousPartial: Data(),
        incoming: data,
        dropFirstPartialLine: false
      )
      return HeadTailChunk(
        headLines: Array(split.lines.prefix(24)),
        tailLines: split.lines,
        partialTail: split.remainingPartial,
        endOffset: UInt64(data.count)
      )
    }

    let headData = (try? fh.read(upToCount: Int(headBytes))) ?? Data()
    let headSplit = TranscriptIncrementalHelper.splitCompleteJSONLLines(
      previousPartial: Data(),
      incoming: headData,
      dropFirstPartialLine: false
    )

    let offset = fileSize > tailBytes ? (fileSize - tailBytes) : 0
    try? fh.seek(toOffset: offset)
    let readCap = Int(min(tailBytes + 65_536, fileSize > offset ? (fileSize - offset + 4096) : tailBytes))
    let tailData = (try? fh.read(upToCount: max(1, readCap))) ?? Data()
    let tailSplit = TranscriptIncrementalHelper.splitCompleteJSONLLines(
      previousPartial: Data(),
      incoming: tailData,
      dropFirstPartialLine: offset > 0
    )
    return HeadTailChunk(
      headLines: headSplit.lines,
      tailLines: tailSplit.lines,
      partialTail: tailSplit.remainingPartial,
      endOffset: offset + UInt64(tailData.count)
    )
  }

  private func parseFullSession(
    kind: SessionProviderKind,
    url: URL,
    size: UInt64,
    mtime: Date,
    inode: UInt64,
    lastOffset: UInt64,
    partialTail: Data,
    headLines: [String],
    tailLines: [String]
  ) -> CachedParsedSession {
    var state: SessionMutableState
    switch kind {
    case .antigravity:
      let convId = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
      var title = "会话 \(String(convId.prefix(8)))"
      for line in headLines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: .antigravity, isHead: true) {
        guard let obj = decodeDict(line) else { continue }
        if (obj["source"] as? String) == "USER_EXPLICIT", let raw = obj["content"] as? String {
          let clean = cleanAntigravityUserText(raw)
          if !clean.isEmpty {
            title = String(clean.prefix(26))
            break
          }
        }
      }
      state = SessionMutableState(
        sessionTitle: title,
        projectSlug: "",
        baseTurns: [],
        pendingToolCount: 0,
        hasFinalReplyForTurn: false,
        lastTurnTS: "",
        lastTurnModel: nil
      )

    case .claude:
      let projectSlug = url.deletingLastPathComponent().lastPathComponent
      var title = prettyProjectSlug(projectSlug)
      for line in headLines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: .claude, isHead: true) {
        guard let obj = decodeDict(line) else { continue }
        if let custom = obj["customTitle"] as? String, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          title = custom.trimmingCharacters(in: .whitespacesAndNewlines)
          break
        }
      }
      state = SessionMutableState(
        sessionTitle: title,
        projectSlug: projectSlug,
        baseTurns: [],
        pendingToolCount: 0,
        hasFinalReplyForTurn: false,
        lastTurnTS: "",
        lastTurnModel: nil
      )

    case .omp:
      let folderSlug = url.deletingLastPathComponent().lastPathComponent
      var title = prettyProjectSlug(folderSlug)
      for line in headLines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: .omp, isHead: true) {
        if let obj = decodeDict(line),
           (obj["type"] as? String) == "title",
           let t = obj["title"] as? String,
           !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          title = t.trimmingCharacters(in: .whitespacesAndNewlines)
          break
        }
      }
      state = SessionMutableState(
        sessionTitle: title,
        projectSlug: folderSlug,
        baseTurns: [],
        pendingToolCount: 0,
        hasFinalReplyForTurn: false,
        lastTurnTS: "",
        lastTurnModel: nil
      )
    }

    consumeLines(tailLines, kind: kind, state: &state)
    return finalizeSession(
      kind: kind,
      url: url,
      size: size,
      mtime: mtime,
      inode: inode,
      lastOffset: lastOffset,
      partialTail: partialTail,
      state: state
    )
  }

  private func applyIncrementalUpdate(
    kind: SessionProviderKind,
    url: URL,
    size: UInt64,
    mtime: Date,
    inode: UInt64,
    lastOffset: UInt64,
    partialTail: Data,
    previous: CachedParsedSession,
    newLines: [String]
  ) -> CachedParsedSession {
    var state = SessionMutableState(
      sessionTitle: previous.sessionTitle,
      projectSlug: previous.projectSlug,
      baseTurns: previous.baseTurns,
      pendingToolCount: previous.pendingToolCount,
      hasFinalReplyForTurn: previous.hasFinalReplyForTurn,
      lastTurnTS: previous.lastTurnTS,
      lastTurnModel: previous.lastTurnModel
    )
    if !newLines.isEmpty {
      consumeLines(newLines, kind: kind, state: &state)
    }
    return finalizeSession(
      kind: kind,
      url: url,
      size: size,
      mtime: mtime,
      inode: inode,
      lastOffset: lastOffset,
      partialTail: partialTail,
      state: state
    )
  }

  private func consumeLines(_ lines: [String], kind: SessionProviderKind, state: inout SessionMutableState) {
    switch kind {
    case .antigravity:
      consumeAntigravityLines(lines, state: &state)
    case .claude:
      consumeClaudeLines(lines, state: &state)
    case .omp:
      consumeOmpLines(lines, state: &state)
    }
    if state.baseTurns.count > 160 {
      state.baseTurns = Array(state.baseTurns.suffix(160))
    }
  }

  private func finalizeSession(
    kind: SessionProviderKind,
    url: URL,
    size: UInt64,
    mtime: Date,
    inode: UInt64,
    lastOffset: UInt64,
    partialTail: Data,
    state: SessionMutableState
  ) -> CachedParsedSession {
    var displayState = state
    // 若最后一行尚未写完 `\n` 但已是合法完整 JSON，临时叠加到展示视图中而不污染持久 baseTurns
    if !partialTail.isEmpty,
       let maybeLine = String(data: partialTail, encoding: .utf8),
       TranscriptIncrementalHelper.shouldDecodeLine(maybeLine, kind: kind, isHead: false),
       decodeDict(maybeLine) != nil {
      consumeLines([maybeLine], kind: kind, state: &displayState)
    }

    var displayTurns = displayState.baseTurns
    if kind != .omp && displayState.pendingToolCount > 0 && !displayState.hasFinalReplyForTurn {
      let anchor = displayTurns.last?.id ?? "start"
      let prefix = (kind == .antigravity) ? "ag" : "cl"
      let author = (kind == .antigravity) ? "Antigravity" : "Claude"
      appendTurn(
        SessionTurn(
          id: "\(prefix)-sum-active-\(anchor)-\(displayState.pendingToolCount)",
          role: .status,
          author: author,
          text: "执行中 · 已调用工具 ×\(displayState.pendingToolCount)",
          timestampLabel: displayState.lastTurnTS,
          toolCount: displayState.pendingToolCount,
          modelLabel: displayState.lastTurnModel
        ),
        into: &displayTurns
      )
    }

    let desc: SessionDescriptor
    switch kind {
    case .antigravity:
      let convId = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
      desc = SessionDescriptor(
        id: convId,
        title: state.sessionTitle,
        subtitle: "\(displayTurns.count) 条 · \(formatShortDate(mtime))",
        filePath: url.path,
        updatedAt: mtime
      )
    case .claude:
      let sessionId = url.deletingPathExtension().lastPathComponent
      desc = SessionDescriptor(
        id: sessionId,
        title: state.sessionTitle,
        subtitle: "\(prettyProjectSlug(state.projectSlug)) · \(formatShortDate(mtime))",
        filePath: url.path,
        updatedAt: mtime
      )
    case .omp:
      let sid = url.deletingPathExtension().lastPathComponent
      desc = SessionDescriptor(
        id: sid,
        title: state.sessionTitle,
        subtitle: "\(prettyProjectSlug(state.projectSlug)) · \(formatShortDate(mtime))",
        filePath: url.path,
        updatedAt: mtime
      )
    }

    return CachedParsedSession(
      filePath: url.path,
      fileSize: size,
      mtime: mtime,
      inode: inode,
      lastOffset: lastOffset,
      partialTail: partialTail,
      sessionTitle: state.sessionTitle,
      projectSlug: state.projectSlug,
      baseTurns: state.baseTurns,
      pendingToolCount: state.pendingToolCount,
      hasFinalReplyForTurn: state.hasFinalReplyForTurn,
      lastTurnTS: state.lastTurnTS,
      lastTurnModel: state.lastTurnModel,
      descriptor: desc,
      turns: displayTurns
    )
  }

  private func flushCompletedPendingStatus(prefix: String, author: String, state: inout SessionMutableState) {
    guard state.pendingToolCount > 0, !state.hasFinalReplyForTurn else { return }
    let anchor = state.baseTurns.last?.id ?? "start"
    appendTurn(
      SessionTurn(
        id: "\(prefix)-sum-\(anchor)",
        role: .status,
        author: author,
        text: "已执行工具 ×\(state.pendingToolCount)",
        timestampLabel: state.lastTurnTS,
        toolCount: state.pendingToolCount,
        modelLabel: state.lastTurnModel
      ),
      into: &state.baseTurns
    )
    state.pendingToolCount = 0
  }

  // MARK: - Antigravity Parser

  private func consumeAntigravityLines(_ lines: [String], state: inout SessionMutableState) {
    for line in lines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: .antigravity, isHead: false) {
      guard let obj = decodeDict(line) else { continue }
      let source = obj["source"] as? String ?? ""
      let type = obj["type"] as? String ?? ""
      let rawCreated = obj["created_at"] as? String ?? ""
      let created = formatISOHHMM(rawCreated)
      let stepIdx = obj["step_index"] as? Int

      if source == "USER_EXPLICIT" && type == "USER_INPUT" {
        let raw = obj["content"] as? String ?? ""
        let clean = cleanAntigravityUserText(raw)
        if !clean.isEmpty {
          flushCompletedPendingStatus(prefix: "ag", author: "Antigravity", state: &state)
          state.pendingToolCount = 0
          state.hasFinalReplyForTurn = false
          state.lastTurnTS = created
          state.lastTurnModel = nil
          let sig = TranscriptIncrementalHelper.stableHashHex("\(rawCreated)|\(clean.prefix(96))")
          let turnId = antigravityTurnId(roleKey: "u", stepIdx: stepIdx, obj: obj, sig: sig)
          appendTurn(
            SessionTurn(
              id: turnId,
              role: .user,
              author: "我",
              text: clampTurnText(clean),
              timestampLabel: created,
              toolCount: 0,
              modelLabel: nil
            ),
            into: &state.baseTurns
          )
        }
      } else if source == "MODEL" && type == "PLANNER_RESPONSE" {
        // Strictly ignore GENERIC raw tool outputs; fold tool-calling intermediate thoughts into final conclusion badge
        let content = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let toolCount = (obj["tool_calls"] as? [[String: Any]])?.count ?? 0
        let model = (obj["model"] as? String).map { shortModelName($0) }
        if !created.isEmpty { state.lastTurnTS = created }
        if let model { state.lastTurnModel = model }

        if toolCount > 0 {
          state.pendingToolCount += toolCount
        } else if !content.isEmpty {
          let sig = TranscriptIncrementalHelper.stableHashHex("\(rawCreated)|\(content.prefix(96))")
          let turnId = antigravityTurnId(roleKey: "a", stepIdx: stepIdx, obj: obj, sig: sig)
          appendTurn(
            SessionTurn(
              id: turnId,
              role: .assistant,
              author: "Antigravity",
              text: clampTurnText(content),
              timestampLabel: created,
              toolCount: state.pendingToolCount,
              modelLabel: model
            ),
            into: &state.baseTurns
          )
          state.pendingToolCount = 0
          state.hasFinalReplyForTurn = true
        }
      }
    }
  }

  private func antigravityTurnId(roleKey: String, stepIdx: Int?, obj: [String: Any], sig: String) -> String {
    if let stepIdx {
      return "ag-\(roleKey)-\(stepIdx)-\(sig)"
    }
    if let idStr = obj["id"] as? String, !idStr.isEmpty {
      return "ag-\(roleKey)-\(idStr)"
    }
    if let uuidStr = obj["uuid"] as? String, !uuidStr.isEmpty {
      return "ag-\(roleKey)-\(uuidStr)"
    }
    return "ag-\(roleKey)-\(sig)"
  }

  private func cleanAntigravityUserText(_ raw: String) -> String {
    var txt = raw
    if let r1 = txt.range(of: "<USER_REQUEST>"), let r2 = txt.range(of: "</USER_REQUEST>", range: r1.upperBound..<txt.endIndex) {
      txt = String(txt[r1.upperBound..<r2.lowerBound])
    } else {
      txt = stripTagBlock(txt, openTag: "<CONTEXT_SUMMARY>", closeTag: "</CONTEXT_SUMMARY>")
      txt = stripTagBlock(txt, openTag: "<SYSTEM_MESSAGE>", closeTag: "</SYSTEM_MESSAGE>")
      txt = stripTagBlock(txt, openTag: "<ADDITIONAL_METADATA>", closeTag: "</ADDITIONAL_METADATA>")
    }
    if let re = Self.htmlTagRegex {
      txt = re.stringByReplacingMatches(in: txt, range: NSRange(txt.startIndex..., in: txt), withTemplate: " ")
    }
    txt = txt.trimmingCharacters(in: .whitespacesAndNewlines)
    if txt.hasPrefix("Error: A response attempt was blocked") {
      return ""
    }
    return txt
  }

  // MARK: - Claude Parser

  private func consumeClaudeLines(_ lines: [String], state: inout SessionMutableState) {
    let defaultSlugTitle = prettyProjectSlug(state.projectSlug)
    for line in lines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: .claude, isHead: false) {
      guard let obj = decodeDict(line) else { continue }
      if let custom = obj["customTitle"] as? String {
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
          state.sessionTitle = trimmed
        }
      }
      if (obj["isSidechain"] as? Bool) == true { continue }
      let topType = obj["type"] as? String ?? ""
      guard topType == "user" || topType == "assistant" else { continue }
      guard let msg = obj["message"] as? [String: Any] else { continue }

      let rawTS = obj["timestamp"] as? String ?? ""
      let ts = formatISOHHMM(rawTS)
      let model = (msg["model"] as? String).map { shortModelName($0) }
      let (text, toolUseCount) = extractClaudeMessageContent(msg["content"], isUser: topType == "user")
      let uid = (obj["uuid"] as? String) ?? (msg["id"] as? String)

      if topType == "user" {
        if !text.isEmpty {
          flushCompletedPendingStatus(prefix: "cl", author: "Claude", state: &state)
          state.pendingToolCount = 0
          state.hasFinalReplyForTurn = false
          state.lastTurnTS = ts
          state.lastTurnModel = nil
          if state.sessionTitle == defaultSlugTitle {
            state.sessionTitle = String(text.prefix(24))
          }
          let turnId = uid.map { "cl-user-\($0)" }
            ?? "cl-user-\(TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(text.prefix(96))"))"
          appendTurn(
            SessionTurn(
              id: turnId,
              role: .user,
              author: "我",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: 0,
              modelLabel: nil
            ),
            into: &state.baseTurns
          )
        }
      } else {
        if !ts.isEmpty { state.lastTurnTS = ts }
        if let model { state.lastTurnModel = model }
        if toolUseCount > 0 {
          // Fold intermediate reasoning + tool calls into count badge
          state.pendingToolCount += toolUseCount
        } else if !text.isEmpty {
          let turnId = uid.map { "cl-assistant-\($0)" }
            ?? "cl-assistant-\(TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(text.prefix(96))"))"
          appendTurn(
            SessionTurn(
              id: turnId,
              role: .assistant,
              author: "Claude",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: state.pendingToolCount,
              modelLabel: model
            ),
            into: &state.baseTurns
          )
          state.pendingToolCount = 0
          state.hasFinalReplyForTurn = true
        }
      }
    }
  }

  private func extractClaudeMessageContent(_ raw: Any?, isUser: Bool) -> (String, Int) {
    if let str = raw as? String {
      return (cleanClaudeText(str, isUser: isUser), 0)
    }
    guard let blocks = raw as? [[String: Any]] else { return ("", 0) }
    var texts: [String] = []
    var toolUses = 0
    for blk in blocks {
      let bType = blk["type"] as? String ?? ""
      if bType == "text", let t = blk["text"] as? String {
        let clean = cleanClaudeText(t, isUser: isUser)
        if !clean.isEmpty {
          texts.append(clean)
        }
      } else if bType == "tool_use" || bType == "toolCall" {
        toolUses += 1
      }
    }
    return (texts.joined(separator: "\n"), toolUses)
  }

  private func cleanClaudeText(_ raw: String, isUser: Bool) -> String {
    var txt = raw
    txt = stripTagBlock(txt, openTag: "<system-reminder>", closeTag: "</system-reminder>")
    txt = stripTagBlock(txt, openTag: "<local-command-caveat>", closeTag: "</local-command-caveat>")
    txt = stripTagBlock(txt, openTag: "<local-command-stdout>", closeTag: "</local-command-stdout>")
    txt = stripTagBlock(txt, openTag: "<command-name>", closeTag: "</command-name>")
    txt = stripTagBlock(txt, openTag: "<command-message>", closeTag: "</command-message>")
    txt = stripTagBlock(txt, openTag: "<command-args>", closeTag: "</command-args>")
    txt = txt.trimmingCharacters(in: .whitespacesAndNewlines)
    if isUser && (txt.hasPrefix("[Request interrupted") || txt.hasPrefix("This session is being continued")) {
      return ""
    }
    return txt
  }

  // MARK: - OMP Parser

  private func consumeOmpLines(_ lines: [String], state: inout SessionMutableState) {
    for line in lines where TranscriptIncrementalHelper.shouldDecodeLine(line, kind: .omp, isHead: false) {
      guard let obj = decodeDict(line),
            (obj["type"] as? String) == "message",
            let msg = obj["message"] as? [String: Any] else { continue }
      let role = msg["role"] as? String ?? ""
      guard role == "user" || role == "assistant" else { continue }
      let rawTS = obj["timestamp"] as? String ?? ""
      let ts = formatISOHHMM(rawTS)
      let model = (msg["model"] as? String).map { shortModelName($0) }
      let (text, tools) = extractClaudeMessageContent(msg["content"], isUser: role == "user")
      let uid = (obj["id"] as? String) ?? (obj["uuid"] as? String)

      if role == "user" {
        if text.contains("## How I work") || text.contains("SOUL.md") {
          continue
        }
        if !text.isEmpty {
          state.pendingToolCount = 0
          state.hasFinalReplyForTurn = false
          let turnId = uid.map { "omp-user-\($0)" }
            ?? "omp-user-\(TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(text.prefix(96))"))"
          appendTurn(
            SessionTurn(
              id: turnId,
              role: .user,
              author: "我",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: 0,
              modelLabel: nil
            ),
            into: &state.baseTurns
          )
        }
      } else {
        if tools > 0 {
          state.pendingToolCount += tools
        } else if !text.isEmpty {
          let turnId = uid.map { "omp-assistant-\($0)" }
            ?? "omp-assistant-\(TranscriptIncrementalHelper.stableHashHex("\(rawTS)|\(text.prefix(96))"))"
          appendTurn(
            SessionTurn(
              id: turnId,
              role: .assistant,
              author: "OMP",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: state.pendingToolCount,
              modelLabel: model
            ),
            into: &state.baseTurns
          )
          state.pendingToolCount = 0
          state.hasFinalReplyForTurn = true
        }
      }
    }
  }

  // MARK: - Helpers

  private func appendTurn(_ turn: SessionTurn, into turns: inout [SessionTurn]) {
    if turn.role == .status, let last = turns.last, last.role == .status {
      let merged = SessionTurn(
        id: last.id,
        role: .status,
        author: last.author,
        text: "调用工具 ×\(last.toolCount + turn.toolCount)",
        timestampLabel: turn.timestampLabel.isEmpty ? last.timestampLabel : turn.timestampLabel,
        toolCount: last.toolCount + turn.toolCount,
        modelLabel: turn.modelLabel ?? last.modelLabel
      )
      turns[turns.count - 1] = merged
      return
    }
    var candidate = turn
    if candidate.role != .status && turns.contains(where: { $0.id == candidate.id }) {
      var suffix = 2
      while turns.contains(where: { $0.id == "\(turn.id)-d\(suffix)" }) {
        suffix += 1
      }
      candidate = SessionTurn(
        id: "\(turn.id)-d\(suffix)",
        role: turn.role,
        author: turn.author,
        text: turn.text,
        timestampLabel: turn.timestampLabel,
        toolCount: turn.toolCount,
        modelLabel: turn.modelLabel
      )
    }
    turns.append(candidate)
  }

  private func decodeDict(_ line: String) -> [String: Any]? {
    guard let data = line.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    return obj
  }

  private func stripTagBlock(_ input: String, openTag: String, closeTag: String) -> String {
    var result = input
    while let r1 = result.range(of: openTag),
          let r2 = result.range(of: closeTag, range: r1.upperBound..<result.endIndex) {
      result.removeSubrange(r1.lowerBound..<r2.upperBound)
    }
    return result
  }

  private func readFrontClaudeWebTitleHint() -> String? {
    guard AXIsProcessTrusted(),
          let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.claude).first else {
      return nil
    }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    AXWindowGateway.applyTimeout(appEl, seconds: 0.3)
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let wins = winsRef as? [AXUIElement] else {
      return nil
    }
    let realWin = wins.first { w in
      AXWindowGateway.applyTimeout(w, seconds: 0.3)
      var szRef: CFTypeRef?
      guard AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &szRef) == .success,
            let av = szRef,
            CFGetTypeID(av) == AXValueGetTypeID() else { return false }
      var sz = CGSize.zero
      return AXValueGetValue(av as! AXValue, .cgSize, &sz) && sz.width >= 260 && sz.height >= 180
    }
    guard let win = realWin else { return nil }

    func findWebAreaTitle(_ el: AXUIElement, depth: Int, visited: inout Int) -> String? {
      visited += 1
      if depth > 5 || visited > 120 { return nil }
      var rRef: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &rRef) == .success,
         let role = rRef as? String, role == "AXWebArea" {
        var tRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &tRef) == .success,
           let title = tRef as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          return title
        }
      }
      var chRef: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &chRef) == .success,
         let kids = chRef as? [AXUIElement] {
        for k in kids.prefix(8) {
          if let found = findWebAreaTitle(k, depth: depth + 1, visited: &visited) {
            return found
          }
        }
      }
      return nil
    }

    var visited = 0
    guard var rawTitle = findWebAreaTitle(win, depth: 0, visited: &visited) else { return nil }
    if let r = rawTitle.range(of: " - Claude", options: .backwards) {
      rawTitle = String(rawTitle[..<r.lowerBound])
    }
    return rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func clampTurnText(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.count <= 2400 { return trimmed }
    return String(trimmed.prefix(2400)) + "\n…[已节选前 2400 字，完整内容见原会话]"
  }

  private func formatISOHHMM(_ iso: String?) -> String {
    guard let iso, iso.count >= 16 else { return "" }
    if let tIdx = iso.firstIndex(of: "T") {
      let afterT = iso.index(after: tIdx)
      let endIdx = iso.index(afterT, offsetBy: 5, limitedBy: iso.endIndex) ?? iso.endIndex
      return String(iso[afterT..<endIdx])
    }
    return ""
  }

  private func formatShortDate(_ date: Date) -> String {
    shortDateFormatter.string(from: date)
  }

  private func shortModelName(_ raw: String) -> String {
    let clean = raw.replacingOccurrences(of: "models/", with: "")
    return clean.count > 24 ? String(clean.prefix(24)) : clean
  }

  private func prettyProjectSlug(_ slug: String) -> String {
    let trimmed = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let comps = trimmed.split(separator: "-").map(String.init)
    let curUser = NSUserName()
    let meaningful = comps.filter { $0 != "Users" && $0 != curUser && $0 != "Documents" }
    if let last = meaningful.last, !last.isEmpty {
      return meaningful.suffix(2).joined(separator: "/")
    }
    return slug.isEmpty ? "会话" : String(slug.prefix(22))
  }
}
