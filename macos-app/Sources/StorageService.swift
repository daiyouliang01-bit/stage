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
  private var lastWrittenKV: [Data: Data] = [:], isClosed = false, _isDegradedInMemory = false
  private var writesSinceCheckpoint = 0, insertsSincePrune = 0, lastIOErrorLogAt: TimeInterval = 0, recoveringCorruption = false
  private enum SqlVal { case text(String), optText(String?), int(Int), optInt(Int?), int64(Double) }
  struct SQLiteCalls {
    var prepare: (OpaquePointer, String, inout OpaquePointer?) -> Int32 = { sqlite3_prepare_v2($0, $1, -1, &$2, nil) }
    var step: (OpaquePointer) -> Int32 = { sqlite3_step($0) }
    var reset: (OpaquePointer) -> Int32 = { sqlite3_reset($0) }
    var clear: (OpaquePointer) -> Int32 = { sqlite3_clear_bindings($0) }
    var finalize: (OpaquePointer) -> Void = { sqlite3_finalize($0) }
  }
  private let calls: SQLiteCalls

  static func clampInt32(_ value: Int) -> Int32 { Int32(max(Int(Int32.min), min(Int(Int32.max), value))) }
  static func clampInt64(_ value: Double) -> Int64 { !value.isFinite ? 0 : (value >= Double(Int64.max) ? Int64.max : (value <= Double(Int64.min) ? Int64.min : Int64(value))) }
  static func capMessageText(_ text: String, maxBytes: Int = maxMessageTextBytes) -> String {
    guard maxBytes > 0, text.utf8.count > maxBytes else { return text }
    let utf8 = text.utf8
    var start = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
    while start < utf8.endIndex, (utf8[start] & 0xC0) == 0x80 { start = utf8.index(after: start) }
    return String(decoding: utf8[start..<utf8.endIndex], as: UTF8.self)
  }
  private static func isCorruptCode(_ rc: Int32) -> Bool { (rc & 0xff) == SQLITE_CORRUPT || (rc & 0xff) == SQLITE_NOTADB }
  private static func isIOOrFullCode(_ rc: Int32) -> Bool { rc == SQLITE_FULL || rc == SQLITE_IOERR || rc == SQLITE_READONLY || rc == SQLITE_CANTOPEN }

  convenience init(directory: URL? = nil) {
    let fm = FileManager.default, dir = directory ?? ((fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")).appendingPathComponent("MacStage", isDirectory: true))
    self.init(dir: dir, dbPath: dir.appendingPathComponent("macstage.db").path, agentsPath: dir.appendingPathComponent("agents.json").path, migrate: directory == nil)
  }
  convenience init(dbPath: String, agentsConfigPath: String? = nil, calls: SQLiteCalls = .init()) {
    let dir = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
    self.init(dir: dir, dbPath: dbPath, agentsPath: agentsConfigPath ?? dir.appendingPathComponent("agents.json").path, migrate: false, calls: calls)
  }
  private init(dir: URL, dbPath: String, agentsPath: String, migrate: Bool, calls: SQLiteCalls = .init()) {
    self.appSupportDir = dir; self.dbPath = dbPath; self.agentsConfigPath = agentsPath
    self.calls = calls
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
  private func finalizeStatements() { stmtCache.values.forEach(calls.finalize); stmtCache.removeAll() }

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
    let prepRc = calls.prepare(handle, "PRAGMA quick_check(1);", &stmt)
    guard prepRc == SQLITE_OK, let stmt else { return (false, prepRc, "prepare_failed") }
    defer { calls.finalize(stmt) }
    let stepRc = calls.step(stmt)
    guard stepRc == SQLITE_ROW else { return (false, stepRc, "step_failed") }
    guard let text = sqlite3_column_text(stmt, 0) else { return (false, sqlite3_errcode(handle), "missing_result") }
    let res = String(cString: text)
    if res.lowercased() == "ok" { return (true, SQLITE_OK, res) }
    return (false, res.isEmpty ? SQLITE_ERROR : SQLITE_CORRUPT, res)
  }

  private func openAndMigrateDB(allowRecovery: Bool) {
    guard !isClosed else { return }
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    var handle: OpaquePointer?
    let openRc = sqlite3_open_v2(dbPath, &handle, flags, nil)
    guard openRc == SQLITE_OK, let handle else {
      if let handle { sqlite3_close_v2(handle) }
      Self.log.error("sqlite3_open_v2 failed rc=\(openRc)")
      if allowRecovery && Self.isCorruptCode(openRc) {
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
      // A completed quick_check can report integrity failures as rows. BUSY and I/O errors are inconclusive.
      if allowRecovery && Self.isCorruptCode(qc.rc) { quarantineCorruptDBAndReopen(reason: "quick_check_\(qc.detail)") }
      else { openInMemoryFallback() }
      return
    }
    let pragmas = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA busy_timeout=5000; PRAGMA journal_size_limit=1048576; PRAGMA wal_autocheckpoint=200; PRAGMA auto_vacuum=INCREMENTAL; PRAGMA temp_store=MEMORY;"
    let pragmaRc = execRaw(handle, pragmas)
    let schemaRc = pragmaRc == SQLITE_OK ? execRaw(handle, Self.schemaSQL) : pragmaRc
    if schemaRc != SQLITE_OK {
      sqlite3_close_v2(handle)
      if allowRecovery && Self.isCorruptCode(schemaRc) {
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
    let keyList = Self.obsoleteMigrationKeys.map { "'\($0)'" }.joined(separator: ",")
    let rc = execRaw(db, """
      UPDATE messages SET status = 'error', progress = 100 WHERE status = 'streaming';
      UPDATE kv_store SET updated_at = updated_at * 1000 WHERE updated_at > 0 AND updated_at < 100000000000;
      DELETE FROM kv_store WHERE key IN (\(keyList));
      """)
    guard rc == SQLITE_OK else { handleRuntimeSQLiteError(rc, context: "startup"); return }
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
    do {
      try Self.quarantineFiles(at: dbPath, to: backupBase)
    } catch {
      Self.log.error("SQLite quarantine failed: \(error.localizedDescription, privacy: .public); refusing to replace original")
      openInMemoryFallback()
      return
    }
    pruneOldCorruptBackups(fm: fm, keeping: URL(fileURLWithPath: backupBase).lastPathComponent)
    Self.log.error("quarantined corrupt sqlite db (\(reason, privacy: .public)) -> \(backupBase, privacy: .public)")
    openAndMigrateDB(allowRecovery: false)
  }

  static func quarantineFiles(at path: String, to backup: String) throws {
    let fm = FileManager.default
    var moved: [String] = []
    do {
      // Move the required main file last. A failed sidecar move must never permit a fresh DB.
      for suffix in ["-wal", "-shm", "-journal", ""] {
        do {
          let attributes = try fm.attributesOfItem(atPath: path + suffix)
          guard attributes[.type] as? FileAttributeType == .typeRegular else { throw POSIXError(.EINVAL) }
        } catch CocoaError.fileReadNoSuchFile where !suffix.isEmpty { continue }
        try fm.moveItem(atPath: path + suffix, toPath: backup + suffix)
        moved.append(suffix)
      }
    } catch {
      for suffix in moved.reversed() {
        do { try fm.moveItem(atPath: backup + suffix, toPath: path + suffix) }
        catch { log.error("SQLite sidecar retained at \(backup + suffix, privacy: .public): \(error.localizedDescription, privacy: .public)") }
      }
      throw error
    }
  }

  private func pruneOldCorruptBackups(fm: FileManager, keeping latest: String) {
    let dir = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
    let prefix = URL(fileURLWithPath: dbPath).lastPathComponent + ".corrupt-"
    guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
    let bases = names.filter { name in
      guard name.hasPrefix(prefix), name != latest else { return false }
      let stamp = name.dropFirst(prefix.count).split(separator: "-")
      return stamp.count == 2 && Int(stamp[0]) != nil && stamp[1].count == 6 && stamp[1].allSatisfy(\.isHexDigit)
    }.sorted(by: >)
    for oldBase in bases.dropFirst(Self.maxCorruptBackups - 1) {
      for suffix in ["", "-wal", "-shm", "-journal"] {
        let path = dir.appendingPathComponent(oldBase + suffix).path
        guard (try? fm.attributesOfItem(atPath: path)[.type]) as? FileAttributeType == .typeRegular else { continue }
        try? fm.removeItem(atPath: path)
      }
    }
  }

  private func openInMemoryFallback() {
    guard !isClosed else { return }
    finalizeStatements()
    if let cur = db { sqlite3_close_v2(cur); db = nil }
    lastWrittenKV.removeAll(); cachedTodos = nil
    _isDegradedInMemory = true
    var handle: OpaquePointer?
    guard sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let handle else {
      if let handle { sqlite3_close_v2(handle) }
      Self.log.error("in-memory SQLite fallback could not be opened")
      return
    }
    guard execRaw(handle, Self.schemaSQL) == SQLITE_OK else { sqlite3_close_v2(handle); return }
    db = handle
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

  @discardableResult private func checkpointWALIfNeeded(forceTruncate: Bool) -> Bool {
    guard !isClosed, !_isDegradedInMemory, let db else { return true }
    var logFrames: Int32 = 0, ckptFrames: Int32 = 0
    let mode = forceTruncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE
    var rc = sqlite3_wal_checkpoint_v2(db, nil, mode, &logFrames, &ckptFrames)
    if rc == SQLITE_OK, !forceTruncate, logFrames > 256 {
      rc = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &ckptFrames)
    }
    if rc != SQLITE_OK { handleRuntimeSQLiteError(rc, context: "checkpoint") }
    return !Self.isCorruptCode(rc)
  }

  private func recordWriteAndMaintain() -> Bool {
    writesSinceCheckpoint &+= 1
    if writesSinceCheckpoint >= Self.checkpointWriteThreshold {
      writesSinceCheckpoint = 0
      return checkpointWALIfNeeded(forceTruncate: false)
    }
    return true
  }

  private func pruneMessagesIfNeeded(force: Bool) {
    guard !isClosed else { return }
    guard force || insertsSincePrune >= Self.pruneInsertThreshold else { return }
    insertsSincePrune = 0
    let sql = "DELETE FROM messages WHERE rowid IN (SELECT _rid FROM (SELECT rowid AS _rid, ROW_NUMBER() OVER (PARTITION BY entity_id, sub_id ORDER BY created_at DESC, rowid DESC) AS rn_ent, ROW_NUMBER() OVER (ORDER BY created_at DESC, rowid DESC) AS rn_all FROM messages) WHERE rn_ent > ? OR rn_all > ?);"
    guard runStatement(sql, [.int(Self.maxStoredMessagesPerEntity), .int(Self.maxStoredMessagesGlobal)], context: "prune_messages"),
          let db else { return }
    if sqlite3_changes(db) > 0 {
      let rc = execRaw(db, "PRAGMA incremental_vacuum(64);")
      if rc != SQLITE_OK { handleRuntimeSQLiteError(rc, context: "vacuum") }
    }
  }

  private func runStatement(_ sql: String, _ values: [SqlVal], context: String, row: (OpaquePointer) -> Void = { _ in }) -> Bool {
    guard !isClosed, let db else { return false }
    let stmt: OpaquePointer
    if let c = stmtCache[sql] {
      stmt = c
    } else {
      var s: OpaquePointer?
      let rc = calls.prepare(db, sql, &s)
      guard rc == SQLITE_OK, let s else {
        handleRuntimeSQLiteError(rc, context: "prepare")
        return false
      }
      stmtCache[sql] = s; stmt = s
    }
    // Error handling can finalize every cached statement and close db. Release this borrow first.
    let rc = bindAndStep(stmt, values, row: row)
    let reset = calls.reset(stmt)
    let clear = calls.clear(stmt)
    guard rc == SQLITE_DONE, reset == SQLITE_OK, clear == SQLITE_OK else {
      let failure = rc != SQLITE_DONE ? rc : (reset != SQLITE_OK ? reset : clear)
      handleRuntimeSQLiteError(failure, context: context)
      return false
    }
    return true
  }

  private func bindAndStep(_ stmt: OpaquePointer, _ values: [SqlVal], row: (OpaquePointer) -> Void) -> Int32 {
    func bindText(_ text: String, at index: Int32) -> Int32 {
      guard let count = Int32(exactly: text.utf8.count) else { return SQLITE_TOOBIG }
      return text.withCString { sqlite3_bind_text(stmt, index, $0, count, SQLITE_TRANSIENT_VALUE) }
    }
    for (idx, val) in values.enumerated() {
      let i = Int32(idx + 1)
      let rc: Int32
      switch val {
      case .text(let s), .optText(.some(let s)): rc = bindText(s, at: i)
      case .int(let n), .optInt(.some(let n)): rc = sqlite3_bind_int(stmt, i, Self.clampInt32(n))
      case .optText(nil), .optInt(nil): rc = sqlite3_bind_null(stmt, i)
      case .int64(let d): rc = sqlite3_bind_int64(stmt, i, Self.clampInt64(d))
      }
      guard rc == SQLITE_OK else { return rc }
    }
    while true {
      let rc = calls.step(stmt)
      guard rc == SQLITE_ROW else { return rc }
      row(stmt)
    }
  }

  @discardableResult private func exec(_ sql: String, _ vals: [SqlVal] = []) -> Bool {
    runStatement(sql, vals, context: "exec") && recordWriteAndMaintain()
  }

  private func query<T>(_ sql: String, _ vals: [SqlVal] = [], _ map: (OpaquePointer) -> T) -> [T] {
    var out: [T] = []
    let ok = runStatement(sql, vals, context: "query") { out.append(map($0)) }
    return ok ? out : []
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
      let rows = query("SELECT key, value_json FROM kv_store;") { (colText($0, 0), Data(colText($0, 1).utf8)) }
      for (key, value) in rows { lastWrittenKV[Data(key.utf8)] = value }
      return Dictionary(rows, uniquingKeysWith: { _, b in b })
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
      if self.lastWrittenKV[Data(key.utf8)] == data { return }
      if self.exec("INSERT OR REPLACE INTO kv_store (key, value_json, updated_at) VALUES (?, ?, ?);", [.text(key), .text(raw), .int64(nowMs)]) {
        self.lastWrittenKV[Data(key.utf8)] = data
      }
    }
  }
  func deleteSetting(key: String) {
    queue.async { [weak self] in
      guard let self, !self.isClosed else { return }
      self.lastWrittenKV.removeValue(forKey: Data(key.utf8))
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
  private func colOptText(_ s: OpaquePointer, _ i: Int32) -> String? {
    guard let bytes = sqlite3_column_text(s, i) else { return nil }
    let count = Int(sqlite3_column_bytes(s, i))
    return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
  }

  private static let defaultAgentsJSON = """
  {"patterns":[{"id":"claude","name":"Claude","bundleMatch":["com.anthropic.claudefordesktop","claude"],"modeLabel":"Desktop & Code","cliCommand":"claude"},{"id":"codex","name":"Codex","bundleMatch":["local.cli.codex","codex"],"modeLabel":"CLI / Workspace","cliCommand":"codex"},{"id":"antigravity","name":"Antigravity","bundleMatch":["com.google.antigravity","antigravity"],"modeLabel":"Workspace Agent"},{"id":"cursor","name":"Cursor","bundleMatch":["com.todesktop.230313mzl4w4u92","cursor"],"modeLabel":"AI IDE"},{"id":"windsurf","name":"Windsurf","bundleMatch":["com.exafunction.windsurf","windsurf"],"modeLabel":"AI IDE"},{"id":"vscode","name":"VS Code","bundleMatch":["com.microsoft.vscode","com.microsoft.vscodeinsiders","visual studio code"],"modeLabel":"Code Editor"},{"id":"zed","name":"Zed","bundleMatch":["dev.zed.zed","zed"],"modeLabel":"Code Editor"},{"id":"aider","name":"Aider","bundleMatch":["local.cli.aider","aider"],"modeLabel":"CLI Coding","cliCommand":"aider"},{"id":"opencode","name":"OpenCode","bundleMatch":["local.cli.opencode","opencode"],"modeLabel":"AI Coding","cliCommand":"opencode"},{"id":"gemini-cli","name":"Gemini CLI","bundleMatch":["local.cli.gemini","gemini-cli"],"modeLabel":"CLI Agent","cliCommand":"gemini"},{"id":"kimi","name":"Kimi","bundleMatch":["com.moonshot.kimi","kimi"],"modeLabel":"AI Assistant"},{"id":"deepseek","name":"DeepSeek","bundleMatch":["com.deepseek.chat","deepseek"],"modeLabel":"AI Assistant"},{"id":"ollama","name":"Ollama","bundleMatch":["com.electron.ollama","ollama"],"modeLabel":"Local LLM","cliCommand":"ollama"},{"id":"lmstudio","name":"LM Studio","bundleMatch":["ai.elementlabs.lmstudio","lmstudio","lm studio"],"modeLabel":"Local LLM"},{"id":"chatgpt","name":"ChatGPT","bundleMatch":["com.openai.chat","chatgpt"],"modeLabel":"Desktop Assistant"},{"id":"trae","name":"Trae","bundleMatch":["com.trae.app","trae"],"modeLabel":"AI IDE"},{"id":"zcode","name":"ZCode","bundleMatch":["local.cli.zcode","zcode"],"modeLabel":"AI Coding","cliCommand":"zcode"},{"id":"omp","name":"OMP","bundleMatch":["local.cli.omp","omp"],"modeLabel":"CLI RPC","cliCommand":"omp"},{"id":"doubao","name":"Doubao","bundleMatch":["com.bytedance.doubao","doubao"],"modeLabel":"Desktop Assistant"},{"id":"workbuddy","name":"WorkBuddy","bundleMatch":["workbuddy"],"modeLabel":"AI Companion"}],"customAgents":[]}
  """
}
