import Foundation
import os
import SQLite3

private let SQLITE_TRANSIENT_VALUE = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class StorageService: @unchecked Sendable {
  private static let log = Logger(subsystem: "local.macstage.desktop", category: "storage")
  static let capabilityStoreKey = "window_capabilities_v3"
  static let maxMessageTextBytes = 262_144
  static let maxKVValueBytes = 4 * 1024 * 1024
  static let maxStoredMessagesGlobal = 4000
  static let maxStoredMessagesPerEntity = 200
  static let maxCorruptBackups = 3
  private static let checkpointWriteThreshold = 150
  private static let pruneInsertThreshold = 200
  private static let obsoleteMigrationKeys: [String] = [
    "dock_position", "dock_shortcuts_v2_migrated", "spatial_v2_roi_migrated", "spatial_v3_layout_reset",
    "spatial_v4_tombstone_migration", "spatial_v6_live_all_apps_stage", "spatial_v7_native_full_session_stage",
  ]

  let appSupportDir: URL; let dbPath, agentsConfigPath: String
  private let queue = DispatchQueue(label: "macstage.sqlite.serial")
  private var db: OpaquePointer?, stmtCache: [String: OpaquePointer] = [:], cachedTodos: [TodoTask]?
  private var lastWrittenKV: [String: String] = [:], isClosed = false, _isDegradedInMemory = false
  private var writesSinceCheckpoint = 0, insertsSincePrune = 0, lastIOErrorLogAt: TimeInterval = 0, recoveringCorruption = false
  private enum SqlVal { case text(String), optText(String?), int(Int), optInt(Int?), int64(Double) }

  static func clampInt32(_ value: Int) -> Int32 { Int32(max(Int(Int32.min), min(Int(Int32.max), value))) }
  static func clampInt64(_ value: Double) -> Int64 { !value.isFinite ? 0 : (value >= Double(Int64.max) ? Int64.max : (value <= Double(Int64.min) ? Int64.min : Int64(value))) }
  static func capMessageText(_ text: String, maxBytes: Int = maxMessageTextBytes) -> String {
    guard maxBytes > 0, text.utf8.count > maxBytes else { return text }
    let utf8 = text.utf8
    var start = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
    while start < utf8.endIndex, (utf8[start] & 0xC0) == 0x80 { start = utf8.index(after: start) }
    return String(decoding: utf8[start..<utf8.endIndex], as: UTF8.self)
  }
  private static func isCorruptCode(_ rc: Int32) -> Bool { rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB }
  private static func isIOOrFullCode(_ rc: Int32) -> Bool { rc == SQLITE_FULL || rc == SQLITE_IOERR || rc == SQLITE_READONLY || rc == SQLITE_CANTOPEN }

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
    queue.async { [weak self] in
      guard let self, !self.isClosed else { return }
      let fm = FileManager.default
      try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
      if migrate { self.migrateLegacy(fm: fm) }
      self.openAndMigrateDB(allowRecovery: true)
    }
  }
  deinit {
    finalizeStatements()
    if let db { sqlite3_close_v2(db); self.db = nil }
  }

  func flush() { queue.sync {} }
  func isDegradedInMemoryMode() -> Bool { queue.sync { _isDegradedInMemory } }
  func close() {
    queue.sync {
      guard !isClosed else { return }
      isClosed = true
      finalizeStatements()
      guard let db else { return }
      if !_isDegradedInMemory {
        var logFrames: Int32 = 0, ckptFrames: Int32 = 0
        if sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &ckptFrames) != SQLITE_OK {
          Self.log.warning("wal checkpoint truncate on close failed")
        }
      }
      sqlite3_close_v2(db)
      self.db = nil
      lastWrittenKV.removeAll()
    }
  }
  private func finalizeStatements() { stmtCache.values.forEach { sqlite3_finalize($0) }; stmtCache.removeAll() }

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

  private static let schemaSQL = """
    CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, entity_id TEXT NOT NULL, sub_id TEXT NOT NULL DEFAULT '', role TEXT NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL, time_label TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', progress INTEGER, attachments_json TEXT, created_at INTEGER NOT NULL);
    CREATE INDEX IF NOT EXISTS idx_messages_entity ON messages(entity_id, sub_id, created_at);
    CREATE INDEX IF NOT EXISTS idx_messages_created ON messages(created_at);
    CREATE TABLE IF NOT EXISTS todos (id TEXT PRIMARY KEY, title TEXT NOT NULL, project_dir TEXT NOT NULL, assignee_id TEXT NOT NULL, assignee_name TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, updated_at INTEGER NOT NULL);
    CREATE INDEX IF NOT EXISTS idx_todos_updated ON todos(updated_at);
    CREATE TABLE IF NOT EXISTS kv_store (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, updated_at INTEGER NOT NULL);
    """

  private func execRaw(_ handle: OpaquePointer, _ sql: String) -> Int32 {
    var errMsg: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
    if rc != SQLITE_OK {
      let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(handle))
      Self.log.error("sqlite3_exec failed rc=\(rc): \(msg, privacy: .public)")
    }
    if let errMsg { sqlite3_free(errMsg) }
    return rc
  }

  private func runQuickCheck(_ handle: OpaquePointer) -> (ok: Bool, rc: Int32, detail: String) {
    var stmt: OpaquePointer?
    let prepRc = sqlite3_prepare_v2(handle, "PRAGMA quick_check(1);", -1, &stmt, nil)
    guard prepRc == SQLITE_OK, let stmt else { return (false, prepRc, "prepare_failed") }
    defer { sqlite3_finalize(stmt) }
    let stepRc = sqlite3_step(stmt)
    guard stepRc == SQLITE_ROW else { return (false, stepRc, "step_failed") }
    let res = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
    return (res.lowercased() == "ok", SQLITE_OK, res)
  }

  private func openAndMigrateDB(allowRecovery: Bool) {
    guard !isClosed else { return }
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    var handle: OpaquePointer?
    let openRc = sqlite3_open_v2(dbPath, &handle, flags, nil)
    guard openRc == SQLITE_OK, let handle else {
      if let handle { sqlite3_close_v2(handle) }
      Self.log.error("sqlite3_open_v2 failed rc=\(openRc)")
      if allowRecovery && (Self.isCorruptCode(openRc) || FileManager.default.fileExists(atPath: dbPath)) {
        quarantineCorruptDBAndReopen(reason: "open_rc_\(openRc)")
      } else {
        openInMemoryFallback()
      }
      return
    }
    _ = execRaw(handle, "PRAGMA busy_timeout=5000;")
    let qc = runQuickCheck(handle)
    if !qc.ok {
      Self.log.error("sqlite quick_check failed rc=\(qc.rc) detail=\(qc.detail, privacy: .public)")
      sqlite3_close_v2(handle)
      if allowRecovery { quarantineCorruptDBAndReopen(reason: "quick_check_\(qc.detail)") }
      else { openInMemoryFallback() }
      return
    }
    let pragmas = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=5000; PRAGMA journal_size_limit=1048576; PRAGMA wal_autocheckpoint=200; PRAGMA auto_vacuum=INCREMENTAL; PRAGMA temp_store=MEMORY;"
    let pragmaRc = execRaw(handle, pragmas)
    let schemaRc = (pragmaRc == SQLITE_OK || !Self.isCorruptCode(pragmaRc)) ? execRaw(handle, Self.schemaSQL) : pragmaRc
    if schemaRc != SQLITE_OK {
      sqlite3_close_v2(handle)
      if allowRecovery && (Self.isCorruptCode(schemaRc) || Self.isCorruptCode(pragmaRc) || schemaRc == SQLITE_CANTOPEN) {
        quarantineCorruptDBAndReopen(reason: "schema_rc_\(schemaRc)")
      } else {
        openInMemoryFallback()
      }
      return
    }
    db = handle
    _isDegradedInMemory = false
    runStartupHygiene()
  }

  private func runStartupHygiene() {
    guard let db else { return }
    _ = execRaw(db, "UPDATE messages SET status = 'error', progress = 100 WHERE status = 'streaming';")
    _ = execRaw(db, "UPDATE kv_store SET updated_at = updated_at * 1000 WHERE updated_at > 0 AND updated_at < 100000000000;")
    let keyList = Self.obsoleteMigrationKeys.map { "'\($0)'" }.joined(separator: ",")
    _ = execRaw(db, "DELETE FROM kv_store WHERE key IN (\(keyList));")
    pruneMessagesIfNeeded(force: true)
    checkpointWALIfNeeded(forceTruncate: false)
    cachedTodos = loadTodosSync()
  }

  private func quarantineCorruptDBAndReopen(reason: String) {
    guard !isClosed, !recoveringCorruption else { openInMemoryFallback(); return }
    recoveringCorruption = true
    defer { recoveringCorruption = false }
    finalizeStatements()
    if let cur = db { sqlite3_close_v2(cur); db = nil }
    lastWrittenKV.removeAll(); cachedTodos = nil; writesSinceCheckpoint = 0; insertsSincePrune = 0
    let fm = FileManager.default
    let stamp = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6))"
    let backupBase = "\(dbPath).corrupt-\(stamp)"
    for suffix in ["", "-wal", "-shm"] {
      let src = dbPath + suffix
      guard fm.fileExists(atPath: src) else { continue }
      let dst = backupBase + suffix
      if (try? fm.moveItem(atPath: src, toPath: dst)) == nil {
        try? fm.removeItem(atPath: src)
      }
    }
    pruneOldCorruptBackups(fm: fm)
    Self.log.error("quarantined corrupt sqlite db (\(reason, privacy: .public)) -> \(backupBase, privacy: .public)")
    openAndMigrateDB(allowRecovery: false)
  }

  private func pruneOldCorruptBackups(fm: FileManager) {
    let dir = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
    let prefix = URL(fileURLWithPath: dbPath).lastPathComponent + ".corrupt-"
    guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
    let bases = Set(names.compactMap { n -> String? in
      guard n.hasPrefix(prefix) else { return nil }
      if n.hasSuffix("-wal") { return String(n.dropLast(4)) }
      if n.hasSuffix("-shm") { return String(n.dropLast(4)) }
      return n
    }).sorted(by: >)
    for oldBase in bases.dropFirst(Self.maxCorruptBackups) {
      for suffix in ["", "-wal", "-shm"] {
        try? fm.removeItem(atPath: dir.appendingPathComponent(oldBase + suffix).path)
      }
    }
  }

  private func openInMemoryFallback() {
    guard !isClosed else { return }
    finalizeStatements()
    if let cur = db { sqlite3_close_v2(cur); db = nil }
    lastWrittenKV.removeAll(); cachedTodos = nil
    var handle: OpaquePointer?
    guard sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let handle else {
      if let handle { sqlite3_close_v2(handle) }
      return
    }
    _ = execRaw(handle, Self.schemaSQL)
    db = handle
    _isDegradedInMemory = true
    cachedTodos = []
    Self.log.error("storage degraded to in-memory SQLite fallback")
  }

  private func handleRuntimeSQLiteError(_ rc: Int32, context: String) {
    if Self.isCorruptCode(rc), !_isDegradedInMemory {
      Self.log.error("runtime sqlite corruption rc=\(rc) in \(context, privacy: .public), rebuilding")
      quarantineCorruptDBAndReopen(reason: "runtime_\(context)_rc_\(rc)")
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    if !Self.isIOOrFullCode(rc) || now - lastIOErrorLogAt >= 15 {
      lastIOErrorLogAt = now
      let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? ""
      Self.log.error("sqlite error rc=\(rc) in \(context, privacy: .public): \(msg, privacy: .public)")
    }
  }

  private func checkpointWALIfNeeded(forceTruncate: Bool) {
    guard !isClosed, !_isDegradedInMemory, let db else { return }
    var logFrames: Int32 = 0, ckptFrames: Int32 = 0
    let mode = forceTruncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE
    let rc = sqlite3_wal_checkpoint_v2(db, nil, mode, &logFrames, &ckptFrames)
    if rc == SQLITE_OK, !forceTruncate, logFrames > 256 {
      _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &ckptFrames)
    } else if Self.isCorruptCode(rc) {
      handleRuntimeSQLiteError(rc, context: "checkpoint")
    }
  }

  private func recordWriteAndMaintain() {
    writesSinceCheckpoint &+= 1
    if writesSinceCheckpoint >= Self.checkpointWriteThreshold {
      writesSinceCheckpoint = 0
      checkpointWALIfNeeded(forceTruncate: false)
    }
  }

  private func pruneMessagesIfNeeded(force: Bool) {
    guard !isClosed, let db else { return }
    guard force || insertsSincePrune >= Self.pruneInsertThreshold else { return }
    insertsSincePrune = 0
    let sql = "DELETE FROM messages WHERE rowid IN (SELECT _rid FROM (SELECT rowid AS _rid, ROW_NUMBER() OVER (PARTITION BY entity_id, sub_id ORDER BY created_at DESC, rowid DESC) AS rn_ent, ROW_NUMBER() OVER (ORDER BY created_at DESC, rowid DESC) AS rn_all FROM messages) WHERE rn_ent > ? OR rn_all > ?);"
    _ = withStatement(sql: sql, bind: [.int(Self.maxStoredMessagesPerEntity), .int(Self.maxStoredMessagesGlobal)]) { stmt in
      let rc = sqlite3_step(stmt)
      if rc != SQLITE_DONE { handleRuntimeSQLiteError(rc, context: "prune_messages") }
    }
    if sqlite3_changes(db) > 0 {
      _ = execRaw(db, "PRAGMA incremental_vacuum(64);")
    }
  }

  @discardableResult private func withStatement<T>(sql: String, bind values: [SqlVal] = [], step: (OpaquePointer) -> T) -> T? {
    guard !isClosed, let db else { return nil }
    let stmt: OpaquePointer
    if let c = stmtCache[sql] {
      sqlite3_reset(c); sqlite3_clear_bindings(c); stmt = c
    } else {
      var s: OpaquePointer?
      let rc = sqlite3_prepare_v2(db, sql, -1, &s, nil)
      guard rc == SQLITE_OK, let s else {
        handleRuntimeSQLiteError(rc, context: "prepare")
        return nil
      }
      stmtCache[sql] = s; stmt = s
    }
    defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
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

  @discardableResult private func exec(_ sql: String, _ vals: [SqlVal] = []) -> Bool {
    let ok = withStatement(sql: sql, bind: vals) { stmt -> Bool in
      let rc = sqlite3_step(stmt)
      if rc != SQLITE_DONE { handleRuntimeSQLiteError(rc, context: "exec"); return false }
      return true
    } ?? false
    if ok { recordWriteAndMaintain() }
    return ok
  }

  private func query<T>(_ sql: String, _ vals: [SqlVal] = [], _ map: (OpaquePointer) -> T) -> [T] {
    withStatement(sql: sql, bind: vals) { s in
      var out: [T] = []
      while true {
        let rc = sqlite3_step(s)
        if rc == SQLITE_ROW { out.append(map(s)) }
        else { if rc != SQLITE_DONE { handleRuntimeSQLiteError(rc, context: "query") }; break }
      }
      return out
    } ?? []
  }

  func loadMessages(limit: Int = 2000, perEntityLimit: Int = 200) -> [StoredMessage] {
    guard limit > 0, perEntityLimit > 0 else { return [] }
    return queue.sync {
      guard !isClosed else { return [] }
      let decoder = JSONDecoder()
      var items = query("SELECT id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at FROM (SELECT id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at, rowid AS _rid, ROW_NUMBER() OVER (PARTITION BY entity_id, sub_id ORDER BY created_at DESC, rowid DESC) AS rn FROM messages) WHERE rn <= ? ORDER BY created_at DESC, _rid DESC LIMIT ?;", [.int(perEntityLimit), .int(limit)]) { s in
        let prog = sqlite3_column_type(s, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int(s, 8))
        let att = colOptText(s, 9).flatMap { $0.data(using: .utf8) }.flatMap { try? decoder.decode([String].self, from: $0) }
        return StoredMessage(id: colText(s, 0), entityId: colText(s, 1), subId: colText(s, 2), role: colText(s, 3), author: colText(s, 4), text: colText(s, 5), timeLabel: colText(s, 6), status: colText(s, 7), progress: prog, attachments: att, createdAt: Double(sqlite3_column_int64(s, 10)))
      }
      items.reverse(); return items
    }
  }

  func insertMessage(_ m: StoredMessage) {
    let encoder = JSONEncoder()
    let attJSON = m.attachments.flatMap { try? encoder.encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
    let safeText = Self.capMessageText(m.text)
    queue.async { [weak self] in
      guard let self, !self.isClosed else { return }
      if self.exec("INSERT OR REPLACE INTO messages (id, entity_id, sub_id, role, author, text, time_label, status, progress, attachments_json, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);", [.text(m.id), .text(m.entityId), .text(m.subId), .text(m.role), .text(m.author), .text(safeText), .text(m.timeLabel), .text(m.status), .optInt(m.progress), .optText(attJSON), .int64(m.createdAt)]) {
        self.insertsSincePrune &+= 1
        self.pruneMessagesIfNeeded(force: false)
      }
    }
  }

  func updateMessage(id: String, text: String, status: String, progress: Int?) {
    let safeText = Self.capMessageText(text)
    queue.async { [weak self] in
      guard let self, !self.isClosed else { return }
      self.exec("UPDATE messages SET text = ?, status = ?, progress = ? WHERE id = ?;", [.text(safeText), .text(status), .optInt(progress), .text(id)])
    }
  }

  func loadTodos() -> [TodoTask] {
    queue.sync {
      guard !isClosed else { return cachedTodos ?? [] }
      let rows = loadTodosSync(); cachedTodos = rows; return rows
    }
  }
  private func loadTodosSync() -> [TodoTask] {
    query("SELECT id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at FROM todos ORDER BY updated_at DESC;") {
      TodoTask(id: colText($0, 0), title: colText($0, 1), projectDir: colText($0, 2), assigneeId: colText($0, 3), assigneeName: colText($0, 4), status: colText($0, 5), createdAt: colText($0, 6), updatedAt: Double(sqlite3_column_int64($0, 7)))
    }
  }
  private func ensureTodosLoadedOnQueue() -> [TodoTask] {
    if let existing = cachedTodos { return existing }
    let rows = loadTodosSync(); cachedTodos = rows; return rows
  }
  func upsertTodo(_ t: TodoTask) -> [TodoTask] {
    queue.sync {
      var list = ensureTodosLoadedOnQueue()
      guard !isClosed else { return list }
      if exec("INSERT OR REPLACE INTO todos (id, title, project_dir, assignee_id, assignee_name, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);", [.text(t.id), .text(t.title), .text(t.projectDir), .text(t.assigneeId), .text(t.assigneeName), .text(t.status), .text(t.createdAt), .int64(t.updatedAt)]) {
        list.removeAll { $0.id == t.id }; list.append(t); list.sort { $0.updatedAt > $1.updatedAt }; cachedTodos = list
      }
      return list
    }
  }
  func toggleTodo(id: String) -> [TodoTask] {
    let nowMs = Double(Self.clampInt64(Date().timeIntervalSince1970 * 1000))
    return queue.sync {
      var list = ensureTodosLoadedOnQueue()
      guard !isClosed else { return list }
      if exec("UPDATE todos SET status = CASE WHEN status = 'done' THEN 'queued' ELSE 'done' END, updated_at = ? WHERE id = ?;", [.int64(nowMs), .text(id)]) {
        if let i = list.firstIndex(where: { $0.id == id }) {
          let o = list[i]
          list[i] = TodoTask(id: o.id, title: o.title, projectDir: o.projectDir, assigneeId: o.assigneeId, assigneeName: o.assigneeName, status: o.status == "done" ? "queued" : "done", createdAt: o.createdAt, updatedAt: nowMs)
          list.sort { $0.updatedAt > $1.updatedAt }; cachedTodos = list
        } else {
          list = loadTodosSync(); cachedTodos = list
        }
      }
      return list
    }
  }
  func deleteTodo(id: String) -> [TodoTask] {
    queue.sync {
      var list = ensureTodosLoadedOnQueue()
      guard !isClosed else { return list }
      if exec("DELETE FROM todos WHERE id = ?;", [.text(id)]) {
        list.removeAll { $0.id == id }; cachedTodos = list
      }
      return list
    }
  }

  func loadAllRawSettings() -> [String: Data] {
    queue.sync {
      guard !isClosed else { return [:] }
      return Dictionary(query("SELECT key, value_json FROM kv_store;") {
        let k = colText($0, 0), v = colText($0, 1)
        lastWrittenKV[k] = v
        return (k, Data(v.utf8))
      }, uniquingKeysWith: { _, b in b })
    }
  }
  func loadRawJSON(key: String) -> Data? {
    queue.sync {
      guard !isClosed else { return nil }
      return query("SELECT value_json FROM kv_store WHERE key = ? LIMIT 1;", [.text(key)]) { Data(colText($0, 0).utf8) }.first
    }
  }
  func saveRawJSON(key: String, data: Data) {
    guard data.count <= Self.maxKVValueBytes else {
      Self.log.error("refusing oversized kv_store payload key=\(key, privacy: .public) bytes=\(data.count)")
      return
    }
    guard let raw = String(data: data, encoding: .utf8) else { return }
    let nowMs = Double(Self.clampInt64(Date().timeIntervalSince1970 * 1000))
    queue.async { [weak self] in
      guard let self, !self.isClosed else { return }
      if self.lastWrittenKV[key] == raw { return }
      if self.exec("INSERT OR REPLACE INTO kv_store (key, value_json, updated_at) VALUES (?, ?, ?);", [.text(key), .text(raw), .int64(nowMs)]) {
        self.lastWrittenKV[key] = raw
      }
    }
  }
  func deleteSetting(key: String) {
    queue.async { [weak self] in
      guard let self, !self.isClosed else { return }
      self.lastWrittenKV.removeValue(forKey: key)
      self.exec("DELETE FROM kv_store WHERE key = ?;", [.text(key)])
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
  private func colText(_ s: OpaquePointer, _ i: Int32) -> String { colOptText(s, i) ?? "" }
  private func colOptText(_ s: OpaquePointer, _ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }

  private static let defaultAgentsJSON = """
  {"patterns":[{"id":"claude","name":"Claude","bundleMatch":["com.anthropic.claudefordesktop","claude"],"modeLabel":"Desktop & Code","cliCommand":"claude"},{"id":"codex","name":"Codex","bundleMatch":["local.cli.codex","codex"],"modeLabel":"CLI / Workspace","cliCommand":"codex"},{"id":"antigravity","name":"Antigravity","bundleMatch":["com.google.antigravity","antigravity"],"modeLabel":"Workspace Agent"},{"id":"cursor","name":"Cursor","bundleMatch":["com.todesktop.230313mzl4w4u92","cursor"],"modeLabel":"AI IDE"},{"id":"windsurf","name":"Windsurf","bundleMatch":["com.exafunction.windsurf","windsurf"],"modeLabel":"AI IDE"},{"id":"vscode","name":"VS Code","bundleMatch":["com.microsoft.vscode","com.microsoft.vscodeinsiders","visual studio code"],"modeLabel":"Code Editor"},{"id":"zed","name":"Zed","bundleMatch":["dev.zed.zed","zed"],"modeLabel":"Code Editor"},{"id":"aider","name":"Aider","bundleMatch":["local.cli.aider","aider"],"modeLabel":"CLI Coding","cliCommand":"aider"},{"id":"opencode","name":"OpenCode","bundleMatch":["local.cli.opencode","opencode"],"modeLabel":"AI Coding","cliCommand":"opencode"},{"id":"gemini-cli","name":"Gemini CLI","bundleMatch":["local.cli.gemini","gemini-cli"],"modeLabel":"CLI Agent","cliCommand":"gemini"},{"id":"kimi","name":"Kimi","bundleMatch":["com.moonshot.kimi","kimi"],"modeLabel":"AI Assistant"},{"id":"deepseek","name":"DeepSeek","bundleMatch":["com.deepseek.chat","deepseek"],"modeLabel":"AI Assistant"},{"id":"ollama","name":"Ollama","bundleMatch":["com.electron.ollama","ollama"],"modeLabel":"Local LLM","cliCommand":"ollama"},{"id":"lmstudio","name":"LM Studio","bundleMatch":["ai.elementlabs.lmstudio","lmstudio","lm studio"],"modeLabel":"Local LLM"},{"id":"chatgpt","name":"ChatGPT","bundleMatch":["com.openai.chat","chatgpt"],"modeLabel":"Desktop Assistant"},{"id":"trae","name":"Trae","bundleMatch":["com.trae.app","trae"],"modeLabel":"AI IDE"},{"id":"zcode","name":"ZCode","bundleMatch":["local.cli.zcode","zcode"],"modeLabel":"AI Coding","cliCommand":"zcode"},{"id":"omp","name":"OMP","bundleMatch":["local.cli.omp","omp"],"modeLabel":"CLI RPC","cliCommand":"omp"},{"id":"doubao","name":"Doubao","bundleMatch":["com.bytedance.doubao","doubao"],"modeLabel":"Desktop Assistant"},{"id":"workbuddy","name":"WorkBuddy","bundleMatch":["workbuddy"],"modeLabel":"AI Companion"}],"customAgents":[]}
  """
}
