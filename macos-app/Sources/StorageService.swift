import Foundation
import os
import SQLite3

private let SQLITE_TRANSIENT_VALUE = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class StorageService: @unchecked Sendable {
  private static let log = Logger(subsystem: "local.macstage.desktop", category: "storage"), encoder = JSONEncoder(), decoder = JSONDecoder()
  static let capabilityStoreKey = "window_capabilities_v3"
  let appSupportDir: URL; let dbPath, agentsConfigPath: String
  private let queue = DispatchQueue(label: "macstage.sqlite.serial"), todoLock = NSLock()
  private var db: OpaquePointer?, stmtCache: [String: OpaquePointer] = [:], cachedTodos: [TodoTask]?
  private enum SqlVal { case text(String), optText(String?), int(Int), optInt(Int?), int64(Double) }

  static func clampInt32(_ value: Int) -> Int32 { Int32(max(Int(Int32.min), min(Int(Int32.max), value))) }
  static func clampInt64(_ value: Double) -> Int64 { !value.isFinite ? 0 : (value >= Double(Int64.max) ? Int64.max : (value <= Double(Int64.min) ? Int64.min : Int64(value))) }

  convenience init(directory: URL? = nil) {
    let fm = FileManager.default, dir = directory ?? ((fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")).appendingPathComponent("MacStage", isDirectory: true))
    self.init(dir: dir, dbPath: dir.appendingPathComponent("macstage.db").path, agentsPath: dir.appendingPathComponent("agents.json").path, migrate: directory == nil)
  }
  convenience init(dbPath: String, agentsConfigPath: String? = nil) {
    let dir = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
    self.init(dir: dir, dbPath: dbPath, agentsPath: agentsConfigPath ?? dir.appendingPathComponent("agents.json").path, migrate: false)
  }
  private init(dir: URL, dbPath: String, agentsPath: String, migrate: Bool) {
    self.appSupportDir = dir; self.dbPath = dbPath; self.agentsConfigPath = agentsPath
    queue.async { [weak self] in guard let self else { return }; let fm = FileManager.default; try? fm.createDirectory(at: dir, withIntermediateDirectories: true); if migrate { self.migrateLegacy(fm: fm) }; self.openAndMigrateDB() }
  }
  deinit { finalizeStatements(); if let db { sqlite3_close_v2(db); self.db = nil } }
  func flush() { queue.sync {} }
  func close() { queue.sync { finalizeStatements(); guard let db else { return }; if sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) != SQLITE_OK { Self.log.warning("wal checkpoint failed") }; sqlite3_close_v2(db); self.db = nil } }
  private func finalizeStatements() { stmtCache.values.forEach { sqlite3_finalize($0) }; stmtCache.removeAll() }

  private func migrateLegacy(fm: FileManager) {
    let root = AppPaths.projectRoot, legacyDB = "\(root)/data/macstage.db", legacyAgents = "\(root)/config/agents.json"
    if !fm.fileExists(atPath: dbPath), fm.fileExists(atPath: legacyDB) {
      try? fm.copyItem(atPath: legacyDB, toPath: dbPath)
      for s in ["-wal", "-shm"] where fm.fileExists(atPath: legacyDB + s) && !fm.fileExists(atPath: dbPath + s) { try? fm.copyItem(atPath: legacyDB + s, toPath: dbPath + s) }
    }
    if !fm.fileExists(atPath: agentsConfigPath) { if fm.fileExists(atPath: legacyAgents) { try? fm.copyItem(atPath: legacyAgents, toPath: agentsConfigPath) } else { try? Self.defaultAgentsJSON.write(toFile: agentsConfigPath, atomically: true, encoding: .utf8) } }
  }

  private func openAndMigrateDB() {
    var handle: OpaquePointer?; guard sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let handle else { return }
    db = handle
    let sql = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=3000; CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, entity_id TEXT NOT NULL, sub_id TEXT NOT NULL DEFAULT '', role TEXT NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL, time_label TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', progress INTEGER, attachments_json TEXT, created_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS idx_messages_entity ON messages(entity_id, sub_id, created_at); CREATE INDEX IF NOT EXISTS idx_messages_created ON messages(created_at); CREATE TABLE IF NOT EXISTS todos (id TEXT PRIMARY KEY, title TEXT NOT NULL, project_dir TEXT NOT NULL, assignee_id TEXT NOT NULL, assignee_name TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, updated_at INTEGER NOT NULL); CREATE INDEX IF NOT EXISTS idx_todos_updated ON todos(updated_at); CREATE TABLE IF NOT EXISTS kv_store (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, updated_at INTEGER NOT NULL);"
    if sqlite3_exec(handle, sql, nil, nil, nil) != SQLITE_OK { Self.log.error("schema migration failed") }
    let initial = loadTodosSync(); todoLock.withLock { if cachedTodos == nil { cachedTodos = initial } }
  }

  @discardableResult private func withStatement<T>(sql: String, bind values: [SqlVal] = [], step: (OpaquePointer) -> T) -> T? {
    let stmt: OpaquePointer
    if let c = stmtCache[sql] { sqlite3_reset(c); sqlite3_clear_bindings(c); stmt = c }
    else { guard let db else { return nil }; var s: OpaquePointer?; guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { return nil }; stmtCache[sql] = s; stmt = s }
    defer { sqlite3_reset(stmt) }
    for (idx, val) in values.enumerated() {
      let i = Int32(idx + 1)
      switch val {
      case .text(let s): sqlite3_bind_text(stmt, i, s, -1, SQLITE_TRANSIENT_VALUE)
      case .optText(let s): if let s { sqlite3_bind_text(stmt, i, s, -1, SQLITE_TRANSIENT_VALUE) } else { sqlite3_bind_null(stmt, i) }
      case .int(let n): sqlite3_bind_int(stmt, i, Self.clampInt32(n))
      case .optInt(let n): if let n { sqlite3_bind_int(stmt, i, Self.clampInt32(n)) } else { sqlite3_bind_null(stmt, i) }
      case .int64(let d): sqlite3_bind_int64(stmt, i, Self.clampInt64(d))
      }
    }
    return step(stmt)
  }
  private func exec(_ sql: String, _ vals: [SqlVal] = []) { withStatement(sql: sql, bind: vals) { let rc = sqlite3_step($0); if rc != SQLITE_DONE { Self.log.error("sqlite3_step code \(rc)") } } }
  private func query<T>(_ sql: String, _ vals: [SqlVal] = [], _ map: (OpaquePointer) -> T) -> [T] { withStatement(sql: sql, bind: vals) { s in var out: [T] = []; while sqlite3_step(s) == SQLITE_ROW { out.append(map(s)) }; return out } ?? [] }

  func loadMessages(limit: Int = 2000, perEntityLimit: Int = 200) -> [StoredMessage] {
    guard limit > 0, perEntityLimit > 0 else { return [] }
    return queue.sync {
      var items = query("SELECT id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at FROM (SELECT id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at, rowid AS _rid, ROW_NUMBER() OVER (PARTITION BY entity_id, sub_id ORDER BY created_at DESC, rowid DESC) AS rn FROM messages) WHERE rn <= ? ORDER BY created_at DESC, _rid DESC LIMIT ?;", [.int(perEntityLimit), .int(limit)]) { s in
        let prog = sqlite3_column_type(s, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int(s, 8)), att = colOptText(s, 9).flatMap { $0.data(using: .utf8) }.flatMap { try? Self.decoder.decode([String].self, from: $0) }
        return StoredMessage(id: colText(s, 0), entityId: colText(s, 1), subId: colText(s, 2), role: colText(s, 3), author: colText(s, 4), text: colText(s, 5), timeLabel: colText(s, 6), status: colText(s, 7), progress: prog, attachments: att, createdAt: Double(sqlite3_column_int64(s, 10)))
      }
      items.reverse(); return items
    }
  }
  func insertMessage(_ m: StoredMessage) {
    let attJSON = m.attachments.flatMap { try? Self.encoder.encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
    queue.async { [weak self] in self?.exec("INSERT OR REPLACE INTO messages (id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);", [.text(m.id), .text(m.entityId), .text(m.subId), .text(m.role), .text(m.author), .text(m.text), .text(m.timeLabel), .text(m.status), .optInt(m.progress), .optText(attJSON), .int64(m.createdAt)]) }
  }
  func updateMessage(id: String, text: String, status: String, progress: Int?) { queue.async { [weak self] in self?.exec("UPDATE messages SET text = ?, status = ?, progress = ? WHERE id = ?;", [.text(text), .text(status), .optInt(progress), .text(id)]) } }

  func loadTodos() -> [TodoTask] { queue.sync { let rows = loadTodosSync(); todoLock.withLock { cachedTodos = rows }; return rows } }
  private func loadTodosSync() -> [TodoTask] { query("SELECT id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at FROM todos ORDER BY updated_at DESC;") { TodoTask(id: colText($0, 0), title: colText($0, 1), projectDir: colText($0, 2), assigneeId: colText($0, 3), assigneeName: colText($0, 4), status: colText($0, 5), createdAt: colText($0, 6), updatedAt: Double(sqlite3_column_int64($0, 7))) } }
  private func mutateTodos(_ edit: (inout [TodoTask]) -> Void) -> [TodoTask] { todoLock.withLock { var l = cachedTodos ?? []; edit(&l); l.sort { $0.updatedAt > $1.updatedAt }; cachedTodos = l; return l } }
  func upsertTodo(_ t: TodoTask) -> [TodoTask] {
    let next = mutateTodos { $0.removeAll { $0.id == t.id }; $0.append(t) }
    queue.async { [weak self] in self?.exec("INSERT OR REPLACE INTO todos (id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);", [.text(t.id), .text(t.title), .text(t.projectDir), .text(t.assigneeId), .text(t.assigneeName), .text(t.status), .text(t.createdAt), .int64(t.updatedAt)]) }
    return next
  }
  func toggleTodo(id: String) -> [TodoTask] {
    let nowMs = Double(Self.clampInt64(Date().timeIntervalSince1970 * 1000))
    let next = mutateTodos { l in if let i = l.firstIndex(where: { $0.id == id }) { let o = l[i]; l[i] = TodoTask(id: o.id, title: o.title, projectDir: o.projectDir, assigneeId: o.assigneeId, assigneeName: o.assigneeName, status: o.status == "done" ? "queued" : "done", createdAt: o.createdAt, updatedAt: nowMs) } }
    queue.async { [weak self] in self?.exec("UPDATE todos SET status = CASE WHEN status = 'done' THEN 'queued' ELSE 'done' END, updated_at = ? WHERE id = ?;", [.int64(nowMs), .text(id)]) }
    return next
  }
  func deleteTodo(id: String) -> [TodoTask] { let next = mutateTodos { $0.removeAll { $0.id == id } }; queue.async { [weak self] in self?.exec("DELETE FROM todos WHERE id = ?;", [.text(id)]) }; return next }

  func loadAllRawSettings() -> [String: Data] { queue.sync { Dictionary(query("SELECT key, value_json FROM kv_store;") { (colText($0, 0), Data(colText($0, 1).utf8)) }, uniquingKeysWith: { _, b in b }) } }
  func loadRawJSON(key: String) -> Data? { queue.sync { query("SELECT value_json FROM kv_store WHERE key = ? LIMIT 1;", [.text(key)]) { Data(colText($0, 0).utf8) }.first } }
  func saveRawJSON(key: String, data: Data) { guard let raw = String(data: data, encoding: .utf8) else { return }; let nowMs = Date().timeIntervalSince1970 * 1000; queue.async { [weak self] in self?.exec("INSERT OR REPLACE INTO kv_store (key, value_json, updated_at) VALUES (?, ?, ?);", [.text(key), .text(raw), .int64(nowMs)]) } }
  func deleteSetting(key: String) { queue.async { [weak self] in self?.exec("DELETE FROM kv_store WHERE key = ?;", [.text(key)]) } }
  func loadCapabilityStore() -> Data? { loadRawJSON(key: Self.capabilityStoreKey) }
  func saveCapabilityStore(_ data: Data) { saveRawJSON(key: Self.capabilityStoreKey, data: data) }
  func saveSetting<T: Encodable>(key: String, value: T) { guard let data = try? Self.encoder.encode(value) else { return }; saveRawJSON(key: key, data: data) }
  func loadStartupSnapshot(messageLimit: Int = 2000, perEntityLimit: Int = 200) -> (messages: [StoredMessage], todos: [TodoTask], rawSettings: [String: Data]) { (loadMessages(limit: messageLimit, perEntityLimit: perEntityLimit), loadTodos(), loadAllRawSettings()) }
  private func colText(_ s: OpaquePointer, _ i: Int32) -> String { colOptText(s, i) ?? "" }
  private func colOptText(_ s: OpaquePointer, _ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }

  private static let defaultAgentsJSON = """
  {"patterns":[{"id":"claude","name":"Claude","bundleMatch":["com.anthropic.claudefordesktop","claude"],"modeLabel":"Desktop & Code","cliCommand":"claude"},{"id":"codex","name":"Codex","bundleMatch":["local.cli.codex","codex"],"modeLabel":"CLI / Workspace","cliCommand":"codex"},{"id":"antigravity","name":"Antigravity","bundleMatch":["com.google.antigravity","antigravity"],"modeLabel":"Workspace Agent"},{"id":"cursor","name":"Cursor","bundleMatch":["com.todesktop.230313mzl4w4u92","cursor"],"modeLabel":"AI IDE"},{"id":"windsurf","name":"Windsurf","bundleMatch":["com.exafunction.windsurf","windsurf"],"modeLabel":"AI IDE"},{"id":"vscode","name":"VS Code","bundleMatch":["com.microsoft.vscode","com.microsoft.vscodeinsiders","visual studio code"],"modeLabel":"Code Editor"},{"id":"zed","name":"Zed","bundleMatch":["dev.zed.zed","zed"],"modeLabel":"Code Editor"},{"id":"aider","name":"Aider","bundleMatch":["local.cli.aider","aider"],"modeLabel":"CLI Coding","cliCommand":"aider"},{"id":"opencode","name":"OpenCode","bundleMatch":["local.cli.opencode","opencode"],"modeLabel":"AI Coding","cliCommand":"opencode"},{"id":"gemini-cli","name":"Gemini CLI","bundleMatch":["local.cli.gemini","gemini-cli"],"modeLabel":"CLI Agent","cliCommand":"gemini"},{"id":"kimi","name":"Kimi","bundleMatch":["com.moonshot.kimi","kimi"],"modeLabel":"AI Assistant"},{"id":"deepseek","name":"DeepSeek","bundleMatch":["com.deepseek.chat","deepseek"],"modeLabel":"AI Assistant"},{"id":"ollama","name":"Ollama","bundleMatch":["com.electron.ollama","ollama"],"modeLabel":"Local LLM","cliCommand":"ollama"},{"id":"lmstudio","name":"LM Studio","bundleMatch":["ai.elementlabs.lmstudio","lmstudio","lm studio"],"modeLabel":"Local LLM"},{"id":"chatgpt","name":"ChatGPT","bundleMatch":["com.openai.chat","chatgpt"],"modeLabel":"Desktop Assistant"},{"id":"trae","name":"Trae","bundleMatch":["com.trae.app","trae"],"modeLabel":"AI IDE"},{"id":"zcode","name":"ZCode","bundleMatch":["local.cli.zcode","zcode"],"modeLabel":"AI Coding","cliCommand":"zcode"},{"id":"omp","name":"OMP","bundleMatch":["local.cli.omp","omp"],"modeLabel":"CLI RPC","cliCommand":"omp"},{"id":"doubao","name":"Doubao","bundleMatch":["com.bytedance.doubao","doubao"],"modeLabel":"Desktop Assistant"},{"id":"workbuddy","name":"WorkBuddy","bundleMatch":["workbuddy"],"modeLabel":"AI Companion"}],"customAgents":[]}
  """
}
