import Foundation
import os
import SQLite3

private let SQLITE_TRANSIENT_VALUE = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class StorageService {
  private static let log = Logger(subsystem: "local.macstage.desktop", category: "storage")
  let appSupportDir: URL
  let dbPath: String
  let agentsConfigPath: String

  private let queue = DispatchQueue(label: "macstage.sqlite.serial")
  private var db: OpaquePointer?

  init() {
    let fm = FileManager.default
    let baseSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    let dir = baseSupport.appendingPathComponent("MacStage", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    self.appSupportDir = dir
    self.dbPath = dir.appendingPathComponent("macstage.db").path
    self.agentsConfigPath = dir.appendingPathComponent("agents.json").path

    let legacyRoot = AppPaths.projectRoot
    let legacyDB = "\(legacyRoot)/data/macstage.db"
    if !fm.fileExists(atPath: dbPath), fm.fileExists(atPath: legacyDB) {
      try? fm.copyItem(atPath: legacyDB, toPath: dbPath)
      for suffix in ["-wal", "-shm"] {
        let src = legacyDB + suffix
        let dst = dbPath + suffix
        if fm.fileExists(atPath: src), !fm.fileExists(atPath: dst) {
          try? fm.copyItem(atPath: src, toPath: dst)
        }
      }
    }
    let legacyAgents = "\(legacyRoot)/config/agents.json"
    if !fm.fileExists(atPath: agentsConfigPath) {
      if fm.fileExists(atPath: legacyAgents) {
        try? fm.copyItem(atPath: legacyAgents, toPath: agentsConfigPath)
      } else {
        try? Self.defaultAgentsJSON.write(toFile: agentsConfigPath, atomically: true, encoding: .utf8)
      }
    }

    queue.sync {
      openAndMigrateDB()
    }
  }

  deinit {
    if let db {
      sqlite3_close_v2(db)
      self.db = nil
    }
  }

  func close() {
    queue.sync {
      if let db {
        let cpRc = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        if cpRc != SQLITE_OK {
          Self.log.warning("wal checkpoint exited with code \(cpRc)")
        }
        sqlite3_close_v2(db)
        self.db = nil
      }
    }
  }

  private func openAndMigrateDB() {
    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
    let openRc = sqlite3_open_v2(dbPath, &handle, flags, nil)
    guard openRc == SQLITE_OK, let handle else {
      Self.log.error("sqlite3_open_v2 failed with code \(openRc)")
      return
    }
    db = handle
    exec("PRAGMA journal_mode = WAL;")
    exec("PRAGMA synchronous = NORMAL;")
    exec("PRAGMA busy_timeout = 3000;")
    exec("""
      CREATE TABLE IF NOT EXISTS messages (
        id TEXT PRIMARY KEY,
        entity_id TEXT NOT NULL,
        sub_id TEXT NOT NULL DEFAULT '',
        role TEXT NOT NULL,
        author TEXT NOT NULL,
        text TEXT NOT NULL,
        time_label TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'final',
        progress INTEGER,
        attachments_json TEXT,
        created_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_messages_entity ON messages(entity_id, sub_id, created_at);
      CREATE INDEX IF NOT EXISTS idx_messages_created ON messages(created_at);

      CREATE TABLE IF NOT EXISTS todos (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        project_dir TEXT NOT NULL,
        assignee_id TEXT NOT NULL,
        assignee_name TEXT NOT NULL,
        status TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_todos_updated ON todos(updated_at);

      CREATE TABLE IF NOT EXISTS kv_store (
        key TEXT PRIMARY KEY,
        value_json TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      );
    """)
  }

  private func exec(_ sql: String) {
    guard let db else { return }
    let rc = sqlite3_exec(db, sql, nil, nil, nil)
    if rc != SQLITE_OK {
      Self.log.error("sqlite3_exec failed with code \(rc)")
    }
  }

  // MARK: - Messages
  func loadMessages() -> [StoredMessage] {
    queue.sync {
      guard let db else { return [] }
      var stmt: OpaquePointer?
      let sql = "SELECT id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at FROM messages ORDER BY created_at ASC;"
      let prepRc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
      guard prepRc == SQLITE_OK else {
        Self.log.error("loadMessages prepare failed code \(prepRc)")
        return []
      }
      defer { sqlite3_finalize(stmt) }
      let decoder = JSONDecoder()
      var items: [StoredMessage] = []
      while sqlite3_step(stmt) == SQLITE_ROW {
        let id = colText(stmt, 0)
        let entityId = colText(stmt, 1)
        let subId = colText(stmt, 2)
        let role = colText(stmt, 3)
        let author = colText(stmt, 4)
        let text = colText(stmt, 5)
        let timeLabel = colText(stmt, 6)
        let status = colText(stmt, 7)
        let progress: Int? = sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 8))
        var attachments: [String]? = nil
        if let rawAtt = colOptText(stmt, 9), let data = rawAtt.data(using: .utf8),
           let decoded = try? decoder.decode([String].self, from: data) {
          attachments = decoded
        }
        let createdAt = Double(sqlite3_column_int64(stmt, 10))
        items.append(StoredMessage(
          id: id, entityId: entityId, subId: subId, role: role, author: author,
          text: text, timeLabel: timeLabel, status: status, progress: progress,
          attachments: attachments, createdAt: createdAt
        ))
      }
      return items
    }
  }

  func insertMessage(_ msg: StoredMessage) {
    queue.async { [weak self] in
      self?.insertMessageSync(msg)
    }
  }

  private func insertMessageSync(_ msg: StoredMessage) {
    guard let db else { return }
    var stmt: OpaquePointer?
    let sql = "INSERT OR REPLACE INTO messages (id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, msg.id)
    bindText(stmt, 2, msg.entityId)
    bindText(stmt, 3, msg.subId)
    bindText(stmt, 4, msg.role)
    bindText(stmt, 5, msg.author)
    bindText(stmt, 6, msg.text)
    bindText(stmt, 7, msg.timeLabel)
    bindText(stmt, 8, msg.status)
    if let p = msg.progress {
      sqlite3_bind_int(stmt, 9, Int32(p))
    } else {
      sqlite3_bind_null(stmt, 9)
    }
    if let att = msg.attachments, let data = try? JSONEncoder().encode(att),
       let jsonStr = String(data: data, encoding: .utf8) {
      bindText(stmt, 10, jsonStr)
    } else {
      sqlite3_bind_null(stmt, 10)
    }
    sqlite3_bind_int64(stmt, 11, Int64(msg.createdAt))
    let rc = sqlite3_step(stmt)
    if rc != SQLITE_DONE {
      Self.log.error("insertMessageSync step failed code \(rc)")
    }
  }

  func updateMessage(id: String, text: String, status: String, progress: Int?) {
    queue.async { [weak self] in
      guard let db = self?.db else { return }
      var stmt: OpaquePointer?
      let sql = "UPDATE messages SET text = ?, status = ?, progress = ? WHERE id = ?;"
      let prepRc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
      guard prepRc == SQLITE_OK else {
        Self.log.error("updateMessage prepare failed code \(prepRc)")
        return
      }
      defer { sqlite3_finalize(stmt) }
      self?.bindText(stmt, 1, text)
      self?.bindText(stmt, 2, status)
      if let p = progress {
        sqlite3_bind_int(stmt, 3, Int32(p))
      } else {
        sqlite3_bind_null(stmt, 3)
      }
      self?.bindText(stmt, 4, id)
      let rc = sqlite3_step(stmt)
      if rc != SQLITE_DONE {
        Self.log.error("updateMessage step failed code \(rc)")
      }
    }
  }

  // MARK: - Todos
  func loadTodos() -> [TodoTask] {
    queue.sync {
      loadTodosSync()
    }
  }

  private func loadTodosSync() -> [TodoTask] {
    guard let db else { return [] }
    var stmt: OpaquePointer?
    let sql = "SELECT id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at FROM todos ORDER BY updated_at DESC;"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
    defer { sqlite3_finalize(stmt) }
    var list: [TodoTask] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
      list.append(TodoTask(
        id: colText(stmt, 0),
        title: colText(stmt, 1),
        projectDir: colText(stmt, 2),
        assigneeId: colText(stmt, 3),
        assigneeName: colText(stmt, 4),
        status: colText(stmt, 5),
        createdAt: colText(stmt, 6),
        updatedAt: Double(sqlite3_column_int64(stmt, 7))
      ))
    }
    return list
  }

  func upsertTodo(_ todo: TodoTask) -> [TodoTask] {
    queue.sync {
      upsertTodoSync(todo)
      return loadTodosSync()
    }
  }

  private func upsertTodoSync(_ todo: TodoTask) {
    guard let db else { return }
    var stmt: OpaquePointer?
    let sql = "INSERT OR REPLACE INTO todos (id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
    defer { sqlite3_finalize(stmt) }
    bindText(stmt, 1, todo.id)
    bindText(stmt, 2, todo.title)
    bindText(stmt, 3, todo.projectDir)
    bindText(stmt, 4, todo.assigneeId)
    bindText(stmt, 5, todo.assigneeName)
    bindText(stmt, 6, todo.status)
    bindText(stmt, 7, todo.createdAt)
    sqlite3_bind_int64(stmt, 8, Int64(todo.updatedAt))
    sqlite3_step(stmt)
  }

  func toggleTodo(id: String) -> [TodoTask] {
    queue.sync {
      guard let db else { return [] }
      let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
      var stmt: OpaquePointer?
      let sql = "UPDATE todos SET status = CASE WHEN status = 'done' THEN 'queued' ELSE 'done' END, updated_at = ? WHERE id = ?;"
      if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
        sqlite3_bind_int64(stmt, 1, nowMs)
        bindText(stmt, 2, id)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
      }
      return loadTodosSync()
    }
  }

  func deleteTodo(id: String) -> [TodoTask] {
    queue.sync {
      guard let db else { return [] }
      var stmt: OpaquePointer?
      if sqlite3_prepare_v2(db, "DELETE FROM todos WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
        bindText(stmt, 1, id)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
      }
      return loadTodosSync()
    }
  }

  // MARK: - Settings KV
  func loadAllSettings() -> [String: AnyCodableValue] {
    queue.sync {
      guard let db else { return [:] }
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, "SELECT key, value_json FROM kv_store;", -1, &stmt, nil) == SQLITE_OK else {
        return [:]
      }
      defer { sqlite3_finalize(stmt) }
      var dict: [String: AnyCodableValue] = [:]
      let decoder = JSONDecoder()
      while sqlite3_step(stmt) == SQLITE_ROW {
        let k = colText(stmt, 0)
        let raw = colText(stmt, 1)
        if let d = raw.data(using: .utf8),
           let val = try? decoder.decode(AnyCodableValue.self, from: d) {
          dict[k] = val
        }
      }
      return dict
    }
  }

  func saveSetting<T: Encodable>(key: String, value: T) {
    let encoder = JSONEncoder()
    guard let data = try? encoder.encode(value),
          let raw = String(data: data, encoding: .utf8) else {
      return
    }
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    queue.async { [weak self] in
      guard let self, let db = self.db else { return }
      var stmt: OpaquePointer?
      let sql = "INSERT OR REPLACE INTO kv_store (key, value_json, updated_at) VALUES (?, ?, ?);"
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
      defer { sqlite3_finalize(stmt) }
      self.bindText(stmt, 1, key)
      self.bindText(stmt, 2, raw)
      sqlite3_bind_int64(stmt, 3, nowMs)
      let rc = sqlite3_step(stmt)
      if rc != SQLITE_DONE {
        Self.log.error("saveSetting step failed key=\(key, privacy: .public) code \(rc)")
      }
    }
  }

  private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String) {
    sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT_VALUE)
  }

  private func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
    guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
    return String(cString: cstr)
  }

  private func colOptText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
    guard let cstr = sqlite3_column_text(stmt, idx) else { return nil }
    return String(cString: cstr)
  }

  private static let defaultAgentsJSON = """
  {
    "patterns": [
      {"id": "antigravity", "name": "Antigravity", "bundleMatch": ["com.google.antigravity", "antigravity"], "modeLabel": "Workspace Agent"},
      {"id": "claude", "name": "Claude", "bundleMatch": ["com.anthropic.claudefordesktop", "claude"], "modeLabel": "Desktop & Code"},
      {"id": "omp", "name": "OMP", "bundleMatch": ["local.cli.omp", "omp"], "modeLabel": "CLI RPC", "cliCommand": "omp"},
      {"id": "codex", "name": "Codex", "bundleMatch": ["local.cli.codex", "codex"], "modeLabel": "CLI / Workspace", "cliCommand": "codex"},
      {"id": "trae", "name": "Trae CN", "bundleMatch": ["trae"], "modeLabel": "AI IDE"},
      {"id": "opencode", "name": "OpenCode", "bundleMatch": ["opencode"], "modeLabel": "AI Coding"},
      {"id": "zcode", "name": "ZCode", "bundleMatch": ["zcode"], "modeLabel": "AI Coding"},
      {"id": "cursor", "name": "Cursor", "bundleMatch": ["cursor"], "modeLabel": "AI IDE"},
      {"id": "chatgpt", "name": "ChatGPT", "bundleMatch": ["com.openai.chat", "chatgpt"], "modeLabel": "Desktop Assistant"},
      {"id": "doubao", "name": "Doubao", "bundleMatch": ["doubao"], "modeLabel": "Desktop Assistant"},
      {"id": "workbuddy", "name": "WorkBuddy", "bundleMatch": ["workbuddy"], "modeLabel": "AI Companion"},
      {"id": "deepseek", "name": "DeepSeek Harness", "bundleMatch": ["deepseek"], "modeLabel": "AI Assistant"}
    ],
    "customAgents": []
  }
  """
}
