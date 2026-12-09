import Foundation
import os
import SQLite3

private let SQLITE_TRANSIENT_VALUE = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class StorageService: @unchecked Sendable {
  private static let log = Logger(subsystem: "local.macstage.desktop", category: "storage")
  let appSupportDir: URL
  let dbPath, agentsConfigPath: String
  private let queue = DispatchQueue(label: "macstage.sqlite.serial")
  private var db: OpaquePointer?
  private var stmtCache: [String: OpaquePointer] = [:]
  private let decoder = JSONDecoder()

  static func clampInt32(_ value: Int) -> Int32 { Int32(max(Int(Int32.min), min(Int(Int32.max), value))) }
  static func safeInt32(_ value: Int) -> Int32 { clampInt32(value) }
  static func clampInt64(_ value: Double) -> Int64 {
    !value.isFinite ? 0 : (value >= Double(Int64.max) ? Int64.max : (value <= Double(Int64.min) ? Int64.min : Int64(value)))
  }
  static func safeInt64(_ value: Double) -> Int64 { clampInt64(value) }

  convenience init(directory: URL? = nil) {
    let fm = FileManager.default
    let dir = directory ?? ((fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")).appendingPathComponent("MacStage", isDirectory: true))
    self.init(dir: dir, dbPath: dir.appendingPathComponent("macstage.db").path,
              agentsPath: dir.appendingPathComponent("agents.json").path, migrate: directory == nil)
  }

  convenience init(dbPath: String, agentsConfigPath: String? = nil) {
    let dir = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
    self.init(dir: dir, dbPath: dbPath, agentsPath: agentsConfigPath ?? dir.appendingPathComponent("agents.json").path, migrate: false)
  }

  private init(dir: URL, dbPath: String, agentsPath: String, migrate: Bool) {
    self.appSupportDir = dir; self.dbPath = dbPath; self.agentsConfigPath = agentsPath
    // BUG-067-init: perform directory creation, legacy migration & SQLite open off @MainActor on serial FIFO queue.
    queue.async { [weak self] in
      guard let self else { return }
      let fm = FileManager.default
      try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
      if migrate { self.migrateLegacy(fm: fm) }
      self.openAndMigrateDB()
    }
  }

  deinit { finalizeStatements(); if let db { sqlite3_close_v2(db); self.db = nil } }
  func flush() { queue.sync {} }

  func close() {
    queue.sync {
      finalizeStatements()
      guard let db else { return }
      if sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) != SQLITE_OK { Self.log.warning("wal checkpoint failed") }
      sqlite3_close_v2(db); self.db = nil
    }
  }

  private func migrateLegacy(fm: FileManager) {
    let root = AppPaths.projectRoot, legacyDB = "\(root)/data/macstage.db", legacyAgents = "\(root)/config/agents.json"
    if !fm.fileExists(atPath: dbPath), fm.fileExists(atPath: legacyDB) {
      try? fm.copyItem(atPath: legacyDB, toPath: dbPath)
      for s in ["-wal", "-shm"] where fm.fileExists(atPath: legacyDB + s) && !fm.fileExists(atPath: dbPath + s) { try? fm.copyItem(atPath: legacyDB + s, toPath: dbPath + s) }
    }
    if !fm.fileExists(atPath: agentsConfigPath) {
      if fm.fileExists(atPath: legacyAgents) { try? fm.copyItem(atPath: legacyAgents, toPath: agentsConfigPath) }
      else { try? Self.defaultAgentsJSON.write(toFile: agentsConfigPath, atomically: true, encoding: .utf8) }
    }
  }

  private func finalizeStatements() { for s in stmtCache.values { sqlite3_finalize(s) }; stmtCache.removeAll() }

  private func openAndMigrateDB() {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let handle else { return }
    db = handle
    let sql = """
      PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=3000;
      CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, entity_id TEXT NOT NULL, sub_id TEXT NOT NULL DEFAULT '',
        role TEXT NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL, time_label TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'final', progress INTEGER, attachments_json TEXT, created_at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS idx_messages_entity ON messages(entity_id, sub_id, created_at);
      CREATE INDEX IF NOT EXISTS idx_messages_created ON messages(created_at);
      CREATE TABLE IF NOT EXISTS todos (id TEXT PRIMARY KEY, title TEXT NOT NULL, project_dir TEXT NOT NULL,
        assignee_id TEXT NOT NULL, assignee_name TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, updated_at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS idx_todos_updated ON todos(updated_at);
      CREATE TABLE IF NOT EXISTS kv_store (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, updated_at INTEGER NOT NULL);
    """
    if sqlite3_exec(handle, sql, nil, nil, nil) != SQLITE_OK { Self.log.error("schema migration failed") }
  }

  private func prepared(_ sql: String) -> OpaquePointer? {
    if let stmt = stmtCache[sql] { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt); return stmt }
    guard let db else { return nil }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
    stmtCache[sql] = stmt
    return stmt
  }

  private func runStmt(_ sql: String, _ bind: (OpaquePointer) -> Void) {
    guard let s = prepared(sql) else { return }; defer { sqlite3_reset(s) }
    bind(s); let rc = sqlite3_step(s); if rc != SQLITE_DONE { Self.log.error("sqlite3_step code \(rc)") }
  }
  private func queryRows<T>(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }, _ map: (OpaquePointer) -> T) -> [T] {
    guard let s = prepared(sql) else { return [] }; defer { sqlite3_reset(s) }
    bind(s); var out: [T] = []; while sqlite3_step(s) == SQLITE_ROW { out.append(map(s)) }; return out
  }

  func loadMessages(limit: Int = 2000, perEntityLimit: Int = 200) -> [StoredMessage] {
    guard limit > 0, perEntityLimit > 0 else { return [] }
    return queue.sync {
      let sql = """
        SELECT id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at
        FROM (SELECT id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at, rowid AS _rid,
          ROW_NUMBER() OVER (PARTITION BY entity_id, sub_id ORDER BY created_at DESC, rowid DESC) AS rn FROM messages)
        WHERE rn <= ? ORDER BY created_at DESC, _rid DESC LIMIT ?;
      """
      var items = queryRows(sql, bind: { sqlite3_bind_int($0, 1, Self.clampInt32(perEntityLimit)); sqlite3_bind_int($0, 2, Self.clampInt32(limit)) }) { s in
        let prog = sqlite3_column_type(s, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int(s, 8))
        let att = colOptText(s, 9).flatMap { $0.data(using: .utf8) }.flatMap { try? decoder.decode([String].self, from: $0) }
        return StoredMessage(id: colText(s, 0), entityId: colText(s, 1), subId: colText(s, 2), role: colText(s, 3), author: colText(s, 4),
                             text: colText(s, 5), timeLabel: colText(s, 6), status: colText(s, 7), progress: prog,
                             attachments: att, createdAt: Double(sqlite3_column_int64(s, 10)))
      }
      items.reverse()
      return items
    }
  }

  func insertMessage(_ msg: StoredMessage) {
    queue.async { [weak self] in
      self?.runStmt("INSERT OR REPLACE INTO messages (id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);") { s in
        self?.bindText(s, 1, msg.id); self?.bindText(s, 2, msg.entityId); self?.bindText(s, 3, msg.subId)
        self?.bindText(s, 4, msg.role); self?.bindText(s, 5, msg.author); self?.bindText(s, 6, msg.text)
        self?.bindText(s, 7, msg.timeLabel); self?.bindText(s, 8, msg.status)
        if let p = msg.progress { sqlite3_bind_int(s, 9, Self.clampInt32(p)) } else { sqlite3_bind_null(s, 9) }
        if let att = msg.attachments, let d = try? JSONEncoder().encode(att), let str = String(data: d, encoding: .utf8) { self?.bindText(s, 10, str) }
        else { sqlite3_bind_null(s, 10) }
        sqlite3_bind_int64(s, 11, Self.clampInt64(msg.createdAt))
      }
    }
  }

  func updateMessage(id: String, text: String, status: String, progress: Int?) {
    queue.async { [weak self] in
      self?.runStmt("UPDATE messages SET text = ?, status = ?, progress = ? WHERE id = ?;") { s in
        self?.bindText(s, 1, text); self?.bindText(s, 2, status)
        if let p = progress { sqlite3_bind_int(s, 3, Self.clampInt32(p)) } else { sqlite3_bind_null(s, 3) }
        self?.bindText(s, 4, id)
      }
    }
  }

  func loadTodos() -> [TodoTask] { queue.sync { loadTodosSync() } }
  private func loadTodosSync() -> [TodoTask] {
    queryRows("SELECT id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at FROM todos ORDER BY updated_at DESC;") {
      TodoTask(id: colText($0, 0), title: colText($0, 1), projectDir: colText($0, 2), assigneeId: colText($0, 3),
               assigneeName: colText($0, 4), status: colText($0, 5), createdAt: colText($0, 6), updatedAt: Double(sqlite3_column_int64($0, 7)))
    }
  }
  func upsertTodo(_ t: TodoTask) -> [TodoTask] {
    queue.sync {
      runStmt("INSERT OR REPLACE INTO todos (id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);") {
        bindText($0, 1, t.id); bindText($0, 2, t.title); bindText($0, 3, t.projectDir); bindText($0, 4, t.assigneeId)
        bindText($0, 5, t.assigneeName); bindText($0, 6, t.status); bindText($0, 7, t.createdAt); sqlite3_bind_int64($0, 8, Self.clampInt64(t.updatedAt))
      }
      return loadTodosSync()
    }
  }
  func toggleTodo(id: String) -> [TodoTask] {
    queue.sync {
      runStmt("UPDATE todos SET status = CASE WHEN status = 'done' THEN 'queued' ELSE 'done' END, updated_at = ? WHERE id = ?;") {
        sqlite3_bind_int64($0, 1, Self.clampInt64(Date().timeIntervalSince1970 * 1000)); bindText($0, 2, id)
      }
      return loadTodosSync()
    }
  }
  func deleteTodo(id: String) -> [TodoTask] {
    queue.sync { runStmt("DELETE FROM todos WHERE id = ?;") { bindText($0, 1, id) }; return loadTodosSync() }
  }
  static let capabilityStoreKey = "window_capabilities_v3"

  func loadAllRawSettings() -> [String: Data] {
    queue.sync { Dictionary(queryRows("SELECT key, value_json FROM kv_store;") { (colText($0, 0), Data(colText($0, 1).utf8)) }, uniquingKeysWith: { _, b in b }) }
  }
  func loadAllSettings() -> [String: AnyCodableValue] {
    let dec = JSONDecoder(); return loadAllRawSettings().compactMapValues { try? dec.decode(AnyCodableValue.self, from: $0) }
  }

  func loadRawJSON(key: String) -> Data? {
    queue.sync {
      queryRows("SELECT value_json FROM kv_store WHERE key = ? LIMIT 1;", bind: { bindText($0, 1, key) }) {
        Data(colText($0, 0).utf8)
      }.first
    }
  }

  func saveRawJSON(key: String, data: Data) {
    guard let raw = String(data: data, encoding: .utf8) else { return }
    let nowMs = Self.clampInt64(Date().timeIntervalSince1970 * 1000)
    queue.async { [weak self] in
      self?.runStmt("INSERT OR REPLACE INTO kv_store (key, value_json, updated_at) VALUES (?, ?, ?);") {
        self?.bindText($0, 1, key); self?.bindText($0, 2, raw); sqlite3_bind_int64($0, 3, nowMs)
      }
    }
  }

  func deleteSetting(key: String) {
    queue.async { [weak self] in
      self?.runStmt("DELETE FROM kv_store WHERE key = ?;") { self?.bindText($0, 1, key) }
    }
  }

  func loadCapabilityStore() -> Data? { loadRawJSON(key: Self.capabilityStoreKey) }
  func saveCapabilityStore(_ data: Data) { saveRawJSON(key: Self.capabilityStoreKey, data: data) }

  func saveSetting<T: Encodable>(key: String, value: T) {
    guard let data = try? JSONEncoder().encode(value) else { return }
    saveRawJSON(key: key, data: data)
  }

  func loadStartupSnapshot(messageLimit: Int = 2000, perEntityLimit: Int = 200) -> (messages: [StoredMessage], todos: [TodoTask], rawSettings: [String: Data]) {
    (loadMessages(limit: messageLimit, perEntityLimit: perEntityLimit), loadTodos(), loadAllRawSettings())
  }

  private func bindText(_ s: OpaquePointer, _ i: Int32, _ v: String) { sqlite3_bind_text(s, i, v, -1, SQLITE_TRANSIENT_VALUE) }
  private func colText(_ s: OpaquePointer, _ i: Int32) -> String { colOptText(s, i) ?? "" }
  private func colOptText(_ s: OpaquePointer, _ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }

  private static let defaultAgentsJSON = """
  {"patterns":[{"id":"claude","name":"Claude","bundleMatch":["com.anthropic.claudefordesktop","claude"],"modeLabel":"Desktop & Code","cliCommand":"claude"},{"id":"codex","name":"Codex","bundleMatch":["local.cli.codex","codex"],"modeLabel":"CLI / Workspace","cliCommand":"codex"},{"id":"antigravity","name":"Antigravity","bundleMatch":["com.google.antigravity","antigravity"],"modeLabel":"Workspace Agent"},{"id":"cursor","name":"Cursor","bundleMatch":["com.todesktop.230313mzl4w4u92","cursor"],"modeLabel":"AI IDE"},{"id":"windsurf","name":"Windsurf","bundleMatch":["com.exafunction.windsurf","windsurf"],"modeLabel":"AI IDE"},{"id":"vscode","name":"VS Code","bundleMatch":["com.microsoft.vscode","com.microsoft.vscodeinsiders","visual studio code"],"modeLabel":"Code Editor"},{"id":"zed","name":"Zed","bundleMatch":["dev.zed.zed","zed"],"modeLabel":"Code Editor"},{"id":"aider","name":"Aider","bundleMatch":["local.cli.aider","aider"],"modeLabel":"CLI Coding","cliCommand":"aider"},{"id":"opencode","name":"OpenCode","bundleMatch":["local.cli.opencode","opencode"],"modeLabel":"AI Coding","cliCommand":"opencode"},{"id":"gemini-cli","name":"Gemini CLI","bundleMatch":["local.cli.gemini","gemini-cli"],"modeLabel":"CLI Agent","cliCommand":"gemini"},{"id":"kimi","name":"Kimi","bundleMatch":["com.moonshot.kimi","kimi"],"modeLabel":"AI Assistant"},{"id":"deepseek","name":"DeepSeek","bundleMatch":["com.deepseek.chat","deepseek"],"modeLabel":"AI Assistant"},{"id":"ollama","name":"Ollama","bundleMatch":["com.electron.ollama","ollama"],"modeLabel":"Local LLM","cliCommand":"ollama"},{"id":"lmstudio","name":"LM Studio","bundleMatch":["ai.elementlabs.lmstudio","lmstudio","lm studio"],"modeLabel":"Local LLM"},{"id":"chatgpt","name":"ChatGPT","bundleMatch":["com.openai.chat","chatgpt"],"modeLabel":"Desktop Assistant"},{"id":"trae","name":"Trae","bundleMatch":["com.trae.app","trae"],"modeLabel":"AI IDE"},{"id":"zcode","name":"ZCode","bundleMatch":["local.cli.zcode","zcode"],"modeLabel":"AI Coding","cliCommand":"zcode"},{"id":"omp","name":"OMP","bundleMatch":["local.cli.omp","omp"],"modeLabel":"CLI RPC","cliCommand":"omp"},{"id":"doubao","name":"Doubao","bundleMatch":["com.bytedance.doubao","doubao"],"modeLabel":"Desktop Assistant"},{"id":"workbuddy","name":"WorkBuddy","bundleMatch":["workbuddy"],"modeLabel":"AI Companion"}],"customAgents":[]}
  """
}
