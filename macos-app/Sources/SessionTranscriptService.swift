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
    guard !isRefreshing else { return }
    let entitiesCopy = targetEntities
    guard !entitiesCopy.isEmpty else { return }

    isRefreshing = true
    defer { isRefreshing = false }

    let selectedCopy = selectedSessionIds
    let cliCopy = extraCliMessagesByEntityId
    let engine = parserEngine

    let result = await engine.collectSnapshots(
      entities: entitiesCopy,
      selectedSessionIds: selectedCopy,
      extraCliMessagesByEntityId: cliCopy,
      forceCatalogRescan: forceCatalogRescan
    )

    if result != snapshotsByEntityId {
      snapshotsByEntityId = result
    }
  }
}

private actor TranscriptParserEngine {
  private var catalogLastScanAt: [SessionProviderKind: Date] = [:]
  private var catalogPathsByKind: [SessionProviderKind: [URL]] = [:]
  private var parsedCacheByPath: [String: CachedParsedSession] = [:]
  /// Claude 网页标题的 AX 遍历较重，只在 Claude 处于前台时重新读，否则沿用上次结果
  private var lastClaudeHint: String?

  private let homeDir = FileManager.default.homeDirectoryForCurrentUser

  func collectSnapshots(
    entities: [StageEntity],
    selectedSessionIds: [String: String],
    extraCliMessagesByEntityId: [String: [StoredMessage]],
    forceCatalogRescan: Bool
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
      if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == BundleID.claude || lastClaudeHint == nil {
        lastClaudeHint = readFrontClaudeWebTitleHint() ?? lastClaudeHint
      }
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
        includingPropertiesForKeys: [.contentModificationDateKey],
        options: [.skipsHiddenFiles]
      ) {
        let sortedProj = projDirs.sorted { a, b in
          let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          return da > db
        }
        for pdir in sortedProj.prefix(24) {
          if let files = try? fm.contentsOfDirectory(
            at: pdir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
          ) {
            for f in files where f.pathExtension == "jsonl" {
              if let rv = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                 let sz = rv.fileSize, sz > 400,
                 let mt = rv.contentModificationDate {
                found.append((f, mt))
              }
            }
          }
        }
      }

    case .omp:
      let sessionsDir = homeDir.appendingPathComponent(".omp/agent/sessions")
      if let sDirs = try? fm.contentsOfDirectory(
        at: sessionsDir,
        includingPropertiesForKeys: [.contentModificationDateKey],
        options: [.skipsHiddenFiles]
      ) {
        let sortedDirs = sDirs.sorted { a, b in
          let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          return da > db
        }
        for sdir in sortedDirs.prefix(24) {
          if let files = try? fm.contentsOfDirectory(
            at: sdir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
          ) {
            for f in files where f.pathExtension == "jsonl" && !f.lastPathComponent.hasPrefix(".__") {
              if let rv = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                 let sz = rv.fileSize, sz > 300,
                 let mt = rv.contentModificationDate {
                found.append((f, mt))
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

  private func sortByMtime(urls: [URL]) -> [URL] {
    urls.sorted { a, b in
      let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      return da > db
    }
  }

  private func loadOrReuseSession(url: URL, kind: SessionProviderKind) -> CachedParsedSession? {
    guard let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
          let szInt = rv.fileSize,
          let mt = rv.contentModificationDate else {
      return nil
    }
    let sz = UInt64(max(0, szInt))
    let path = url.path

    if let cached = parsedCacheByPath[path], cached.fileSize == sz, cached.mtime == mt {
      return cached
    }

    let (headLines, tailLines) = readHeadAndTailLines(url: url, fileSize: sz, headBytes: 16_384, tailBytes: 1_200_000)
    let parsed: CachedParsedSession
    switch kind {
    case .antigravity:
      parsed = parseAntigravitySession(url: url, size: sz, mtime: mt, headLines: headLines, tailLines: tailLines)
    case .claude:
      parsed = parseClaudeSession(url: url, size: sz, mtime: mt, headLines: headLines, tailLines: tailLines)
    case .omp:
      parsed = parseOmpSession(url: url, size: sz, mtime: mt, headLines: headLines, tailLines: tailLines)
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

  private func readHeadAndTailLines(
    url: URL,
    fileSize: UInt64,
    headBytes: UInt64,
    tailBytes: UInt64
  ) -> ([String], [String]) {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return ([], []) }
    defer { try? fh.close() }

    if fileSize <= headBytes + tailBytes {
      let data = (try? fh.readToEnd()) ?? Data()
      let str = String(decoding: data, as: UTF8.self)
      let lines = str.components(separatedBy: .newlines).filter { !$0.isEmpty }
      return (Array(lines.prefix(24)), lines)
    }

    let headData = (try? fh.read(upToCount: Int(headBytes))) ?? Data()
    let headStr = String(decoding: headData, as: UTF8.self)
    var headLines = headStr.components(separatedBy: .newlines)
    if headLines.count > 1 { headLines.removeLast() }

    let offset = fileSize > tailBytes ? (fileSize - tailBytes) : 0
    try? fh.seek(toOffset: offset)
    let tailData = (try? fh.readToEnd()) ?? Data()
    let tailStr = String(decoding: tailData, as: UTF8.self)
    var tailLines = tailStr.components(separatedBy: .newlines)
    if offset > 0 && !tailLines.isEmpty {
      // Drop potentially truncated partial first line (or invalid UTF-8 replacement prefix)
      tailLines.removeFirst()
    }
    return (headLines.filter { !$0.isEmpty }, tailLines.filter { !$0.isEmpty })
  }

  // MARK: - Antigravity Parser

  private func parseAntigravitySession(
    url: URL,
    size: UInt64,
    mtime: Date,
    headLines: [String],
    tailLines: [String]
  ) -> CachedParsedSession {
    let convId = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
    var sessionTitle = "会话 \(String(convId.prefix(8)))"

    for line in headLines {
      guard let obj = decodeDict(line) else { continue }
      let source = obj["source"] as? String ?? ""
      if source == "USER_EXPLICIT", let raw = obj["content"] as? String {
        let clean = cleanAntigravityUserText(raw)
        if !clean.isEmpty {
          sessionTitle = String(clean.prefix(26))
          break
        }
      }
    }

    var turns: [SessionTurn] = []
    var pendingToolCount = 0
    var hasFinalReplyForTurn = false
    var lastTurnTS = ""
    var lastTurnModel: String? = nil

    func flushPendingTurnIfNeeded(isActiveEnd: Bool) {
      guard pendingToolCount > 0, !hasFinalReplyForTurn else { return }
      appendTurn(
        SessionTurn(
          id: "ag-sum-\(turns.count)-\(pendingToolCount)",
          role: .status,
          author: "Antigravity",
          text: isActiveEnd ? "执行中 · 已调用工具 ×\(pendingToolCount)" : "已执行工具 ×\(pendingToolCount)",
          timestampLabel: lastTurnTS,
          toolCount: pendingToolCount,
          modelLabel: lastTurnModel
        ),
        into: &turns
      )
      pendingToolCount = 0
    }

    for (idx, line) in tailLines.enumerated() {
      guard let obj = decodeDict(line) else { continue }
      let source = obj["source"] as? String ?? ""
      let type = obj["type"] as? String ?? ""
      let created = formatISOHHMM(obj["created_at"] as? String)
      let stepIdx = obj["step_index"] as? Int ?? idx

      if source == "USER_EXPLICIT" && type == "USER_INPUT" {
        let raw = obj["content"] as? String ?? ""
        let clean = cleanAntigravityUserText(raw)
        if !clean.isEmpty {
          flushPendingTurnIfNeeded(isActiveEnd: false)
          pendingToolCount = 0
          hasFinalReplyForTurn = false
          lastTurnTS = created
          lastTurnModel = nil
          appendTurn(
            SessionTurn(
              id: "ag-\(stepIdx)-\(idx)",
              role: .user,
              author: "我",
              text: clampTurnText(clean),
              timestampLabel: created,
              toolCount: 0,
              modelLabel: nil
            ),
            into: &turns
          )
        }
      } else if source == "MODEL" && type == "PLANNER_RESPONSE" {
        // Strictly ignore GENERIC raw tool outputs; fold tool-calling intermediate thoughts into final conclusion badge
        let content = (obj["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let toolCount = (obj["tool_calls"] as? [[String: Any]])?.count ?? 0
        let model = (obj["model"] as? String).map { shortModelName($0) }
        if !created.isEmpty { lastTurnTS = created }
        if let model { lastTurnModel = model }

        if toolCount > 0 {
          pendingToolCount += toolCount
        } else if !content.isEmpty {
          appendTurn(
            SessionTurn(
              id: "ag-\(stepIdx)-\(idx)",
              role: .assistant,
              author: "Antigravity",
              text: clampTurnText(content),
              timestampLabel: created,
              toolCount: pendingToolCount,
              modelLabel: model
            ),
            into: &turns
          )
          pendingToolCount = 0
          hasFinalReplyForTurn = true
        }
      }
    }
    flushPendingTurnIfNeeded(isActiveEnd: true)

    let desc = SessionDescriptor(
      id: convId,
      title: sessionTitle,
      subtitle: "\(turns.count) 条 · \(formatShortDate(mtime))",
      filePath: url.path,
      updatedAt: mtime
    )
    return CachedParsedSession(filePath: url.path, fileSize: size, mtime: mtime, descriptor: desc, turns: turns)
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
    txt = txt.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    txt = txt.trimmingCharacters(in: .whitespacesAndNewlines)
    if txt.hasPrefix("Error: A response attempt was blocked") {
      return ""
    }
    return txt
  }

  // MARK: - Claude Parser

  private func parseClaudeSession(
    url: URL,
    size: UInt64,
    mtime: Date,
    headLines: [String],
    tailLines: [String]
  ) -> CachedParsedSession {
    let sessionId = url.deletingPathExtension().lastPathComponent
    let projectSlug = url.deletingLastPathComponent().lastPathComponent
    var sessionTitle = prettyProjectSlug(projectSlug)

    for line in headLines {
      guard let obj = decodeDict(line) else { continue }
      if let custom = obj["customTitle"] as? String, !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        sessionTitle = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        break
      }
    }

    var turns: [SessionTurn] = []
    var pendingToolCount = 0
    var hasFinalReplyForTurn = false
    var lastTurnTS = ""
    var lastTurnModel: String? = nil

    func flushClaudePendingTurn(isActiveEnd: Bool) {
      guard pendingToolCount > 0, !hasFinalReplyForTurn else { return }
      appendTurn(
        SessionTurn(
          id: "cl-sum-\(turns.count)-\(pendingToolCount)",
          role: .status,
          author: "Claude",
          text: isActiveEnd ? "执行中 · 已调用工具 ×\(pendingToolCount)" : "已执行工具 ×\(pendingToolCount)",
          timestampLabel: lastTurnTS,
          toolCount: pendingToolCount,
          modelLabel: lastTurnModel
        ),
        into: &turns
      )
      pendingToolCount = 0
    }

    for (idx, line) in tailLines.enumerated() {
      guard let obj = decodeDict(line) else { continue }
      if (obj["isSidechain"] as? Bool) == true { continue }
      let topType = obj["type"] as? String ?? ""
      guard topType == "user" || topType == "assistant" else { continue }
      guard let msg = obj["message"] as? [String: Any] else { continue }

      let ts = formatISOHHMM(obj["timestamp"] as? String)
      let model = (msg["model"] as? String).map { shortModelName($0) }
      let (text, toolUseCount) = extractClaudeMessageContent(msg["content"], isUser: topType == "user")

      if topType == "user" {
        if !text.isEmpty {
          flushClaudePendingTurn(isActiveEnd: false)
          pendingToolCount = 0
          hasFinalReplyForTurn = false
          lastTurnTS = ts
          lastTurnModel = nil
          if sessionTitle == prettyProjectSlug(projectSlug) {
            sessionTitle = String(text.prefix(24))
          }
          appendTurn(
            SessionTurn(
              id: "cl-\(idx)",
              role: .user,
              author: "我",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: 0,
              modelLabel: nil
            ),
            into: &turns
          )
        }
      } else {
        if !ts.isEmpty { lastTurnTS = ts }
        if let model { lastTurnModel = model }
        if toolUseCount > 0 {
          // Fold intermediate reasoning + tool calls into count badge
          pendingToolCount += toolUseCount
        } else if !text.isEmpty {
          appendTurn(
            SessionTurn(
              id: "cl-\(idx)",
              role: .assistant,
              author: "Claude",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: pendingToolCount,
              modelLabel: model
            ),
            into: &turns
          )
          pendingToolCount = 0
          hasFinalReplyForTurn = true
        }
      }
    }
    flushClaudePendingTurn(isActiveEnd: true)

    // Check customTitle in tail as well
    for line in tailLines.reversed().prefix(20) {
      if let obj = decodeDict(line),
         let custom = obj["customTitle"] as? String,
         !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        sessionTitle = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        break
      }
    }

    let desc = SessionDescriptor(
      id: sessionId,
      title: sessionTitle,
      subtitle: "\(prettyProjectSlug(projectSlug)) · \(formatShortDate(mtime))",
      filePath: url.path,
      updatedAt: mtime
    )
    return CachedParsedSession(filePath: url.path, fileSize: size, mtime: mtime, descriptor: desc, turns: turns)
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

  private func parseOmpSession(
    url: URL,
    size: UInt64,
    mtime: Date,
    headLines: [String],
    tailLines: [String]
  ) -> CachedParsedSession {
    let sid = url.deletingPathExtension().lastPathComponent
    let folderSlug = url.deletingLastPathComponent().lastPathComponent
    var sessionTitle = prettyProjectSlug(folderSlug)

    for line in headLines {
      if let obj = decodeDict(line),
         (obj["type"] as? String) == "title",
         let t = obj["title"] as? String,
         !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        sessionTitle = t.trimmingCharacters(in: .whitespacesAndNewlines)
        break
      }
    }

    var turns: [SessionTurn] = []
    var pendingOmpTools = 0
    for (idx, line) in tailLines.enumerated() {
      guard let obj = decodeDict(line),
            (obj["type"] as? String) == "message",
            let msg = obj["message"] as? [String: Any] else { continue }
      let role = msg["role"] as? String ?? ""
      guard role == "user" || role == "assistant" else { continue }
      let ts = formatISOHHMM(obj["timestamp"] as? String)
      let model = (msg["model"] as? String).map { shortModelName($0) }
      let (text, tools) = extractClaudeMessageContent(msg["content"], isUser: role == "user")
      if role == "user" {
        if text.contains("## How I work") || text.contains("SOUL.md") {
          continue
        }
        if !text.isEmpty {
          pendingOmpTools = 0
          appendTurn(
            SessionTurn(
              id: "omp-\(idx)",
              role: .user,
              author: "我",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: 0,
              modelLabel: nil
            ),
            into: &turns
          )
        }
      } else {
        if tools > 0 {
          pendingOmpTools += tools
        } else if !text.isEmpty {
          appendTurn(
            SessionTurn(
              id: "omp-\(idx)",
              role: .assistant,
              author: "OMP",
              text: clampTurnText(text),
              timestampLabel: ts,
              toolCount: pendingOmpTools,
              modelLabel: model
            ),
            into: &turns
          )
          pendingOmpTools = 0
        }
      }
    }

    let desc = SessionDescriptor(
      id: sid,
      title: sessionTitle,
      subtitle: "\(prettyProjectSlug(folderSlug)) · \(formatShortDate(mtime))",
      filePath: url.path,
      updatedAt: mtime
    )
    return CachedParsedSession(filePath: url.path, fileSize: size, mtime: mtime, descriptor: desc, turns: turns)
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
    turns.append(turn)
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
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let wins = winsRef as? [AXUIElement] else {
      return nil
    }
    let realWin = wins.first { w in
      var szRef: CFTypeRef?
      guard AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &szRef) == .success, let av = szRef else { return false }
      var sz = CGSize.zero
      return AXValueGetValue(av as! AXValue, .cgSize, &sz) && sz.width >= 260 && sz.height >= 180
    }
    guard let win = realWin else { return nil }

    func findWebAreaTitle(_ el: AXUIElement, depth: Int) -> String? {
      if depth > 6 { return nil }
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
        for k in kids.prefix(12) {
          if let found = findWebAreaTitle(k, depth: depth + 1) {
            return found
          }
        }
      }
      return nil
    }

    guard var rawTitle = findWebAreaTitle(win, depth: 0) else { return nil }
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
    let df = DateFormatter()
    df.dateFormat = "MM-dd HH:mm"
    return df.string(from: date)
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
