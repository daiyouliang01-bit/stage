import Foundation
import SQLite3

enum DataIntegrityProperties {
  private static func message(_ text: String) -> StoredMessage {
    StoredMessage(id: "m", entityId: "a", subId: "s", role: "user", author: "A", text: text,
                  timeLabel: "", status: "done", progress: nil, attachments: nil, createdAt: 1700000000000)
  }

  static func run() {
    PBT.forAll("PROP-DATA-01", "A continuation after a blank-padded title must match a fresh merge",
               adversarialSeeds: [0, 44], generate: { $0.nextInt(in: 0...100) },
               shrink: PBTShrink.int) { n in
      let agent = DiscoveredAgent(id: "a", name: "A", bundleId: "example.agent", appPath: nil,
        modeLabel: "CLI", cwd: nil, cliCommand: nil, source: "test", running: true)
      let prefix = String(repeating: "文", count: n % 45 + 1)
      let padded = prefix + String(repeating: " ", count: 46 + n - prefix.count)
      var input = EntityMerger.Input(agents: [agent], runningApps: [], messages: [message(padded)],
        runningAgentIds: [], windowAliases: [:], lastActiveAtById: [:], projectRoot: "/", now: 0)
      var cache = EntityMerger.MergeCache()
      _ = EntityMerger.mergeIncremental(input, cache: &cache)
      input.messages[0].text += "完"
      let incremental = EntityMerger.mergeIncremental(input, cache: &cache).output
      return incremental == EntityMerger.merge(input) ? nil : "visible agent summary diverged from full merge"
    }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let db = StorageService(directory: dir)
    defer { db.close(); try? FileManager.default.removeItem(at: dir) }
    PBT.forAll("PROP-DATA-02", "Insertion and update preserve embedded NUL and UTF-8 suffixes",
               adversarialSeeds: [0, 1], generate: { $0.nextInt(in: 0...256) },
               shrink: PBTShrink.int) { n in
      let body = String(repeating: "🚀", count: n) + "\0尾" + String(n)
      db.insertMessage(message(body))
      guard db.loadMessages().last?.text == body else { return "insert truncated at NUL" }
      db.updateMessage(id: "m", text: body + "\0!", status: "done", progress: nil)
      return db.loadMessages().last?.text == body + "\0!" ? nil : "update truncated at NUL"
    }
    PBT.forAll("PROP-DATA-03", "Raw JSON deduplication preserves byte-distinct Unicode sequences",
               adversarialSeeds: [0], generate: { $0.nextInt(in: 0...128) },
               shrink: PBTShrink.int) { n in
      let prefix = String(repeating: "a", count: n)
      let first = Data("\"\(prefix)é\"".utf8)
      let last = Data("\"\(prefix)e\u{301}\"".utf8)
      db.saveRawJSON(key: "k", data: first)
      guard db.loadRawJSON(key: "k") == first else { return "first value not stored" }
      db.saveRawJSON(key: "k", data: last)
      return db.loadRawJSON(key: "k") == last ? nil : "byte-distinct update dropped"
    }
    PBT.forAll("PROP-DATA-04", "A failed quarantine or inaccessible database leaves the original path untouched",
               iterations: 8, adversarialSeeds: [0, 1], generate: { $0.nextInt(in: 0...128) },
               shrink: PBTShrink.int) { n in
      let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? fm.removeItem(at: dir) }
      // The live name fits NAME_MAX, the quarantine suffix does not. A directory yields CANTOPEN.
      let inaccessible = n % 2 == 1
      let path = dir.appendingPathComponent(inaccessible ? "occupied.db" : String(repeating: "x", count: 240))
      let original = inaccessible ? path.appendingPathComponent("marker") : path
      let bytes = Data("not a database: \(n)".utf8)
      do {
        try fm.createDirectory(at: inaccessible ? path : dir, withIntermediateDirectories: true)
        try bytes.write(to: original)
        let storage = StorageService(dbPath: path.path)
        defer { storage.close() }
        storage.saveRawJSON(key: "key", data: Data("123".utf8))
        storage.flush()
        guard (try? Data(contentsOf: original)) == bytes else { return "original changed or moved, case \(n)" }
        guard storage.isDegradedInMemoryMode() else { return "fallback was reported as durable" }
        guard storage.loadRawJSON(key: "key") == Data("123".utf8) else { return "temporary storage unusable" }
        return nil
      } catch { return "fixture setup failed: \(error)" }
    }
    PBT.forAll("PROP-DATA-05", "SQLite errors release each statement before recovery; failed reads and writes never publish partial results",
               iterations: 16, adversarialSeeds: Array(0...7) + [8, 12], generate: { $0.nextInt(in: 0...127) },
               shrink: PBTShrink.int, property: checkSQLiteRecovery)
    PBT.forAll("PROP-DATA-06", "A collision on any quarantine move preserves all original SQLite bytes and the existing backup",
               iterations: 12, adversarialSeeds: Array(0...3), generate: { $0.nextInt(in: 0...255) },
               shrink: PBTShrink.int) { n in
      let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? fm.removeItem(at: dir) }
      let path = dir.appendingPathComponent("source").path, backup = dir.appendingPathComponent("backup").path
      let suffixes = ["-wal", "-shm", "-journal", ""]
      let blocked = suffixes[n % suffixes.count], marker = Data([0, 1, 0, 2])
      do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for suffix in suffixes { try Data("\(suffix)\(n)".utf8).write(to: URL(fileURLWithPath: path + suffix)) }
        try marker.write(to: URL(fileURLWithPath: backup + blocked))
        do {
          try StorageService.quarantineFiles(at: path, to: backup)
          return "collision reported as success"
        } catch {}
        for suffix in suffixes {
          guard try Data(contentsOf: URL(fileURLWithPath: path + suffix)) == Data("\(suffix)\(n)".utf8) else { return "changed \(suffix)" }
          let dst = try? Data(contentsOf: URL(fileURLWithPath: backup + suffix))
          if dst != (suffix == blocked ? marker : nil) { return "rollback damaged \(suffix) backup" }
        }
        return nil
      } catch { return "fixture or rollback failed: \(error)" }
    }
    PBT.forAll("PROP-DATA-07", "An inconclusive quick_check never quarantines a healthy database or persists fallback writes",
               iterations: 6, adversarialSeeds: Array(0...3), generate: { $0.nextInt(in: 0...127) },
               shrink: PBTShrink.int) { n in
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: dir) }
      let path = dir.appendingPathComponent("original.db").path, original = Data("\(n)".utf8)
      let initial = StorageService(dbPath: path)
      initial.saveRawJSON(key: "saved", data: original)
      initial.close()
      let before = try? Data(contentsOf: URL(fileURLWithPath: path))
      var calls = StorageService.SQLiteCalls()
      var injected = false
      calls.step = { stmt in
        if !injected, String(cString: sqlite3_sql(stmt)).hasPrefix("PRAGMA quick_check") {
          injected = true
          return [SQLITE_BUSY, SQLITE_IOERR, SQLITE_CANTOPEN, SQLITE_LOCKED][n % 4]
        }
        return sqlite3_step(stmt)
      }
      let temporary = StorageService(dbPath: path, calls: calls)
      temporary.saveRawJSON(key: "saved", data: Data("false".utf8))
      let degraded = temporary.isDegradedInMemoryMode()
      temporary.close()
      guard injected, degraded, before != nil, before == (try? Data(contentsOf: URL(fileURLWithPath: path))) else { return "inconclusive check replaced the original" }
      let restored = StorageService(dbPath: path)
      defer { restored.close() }
      return restored.loadRawJSON(key: "saved") == original ? nil : "fallback leaked into the on-disk database"
    }
  }

  private static func checkSQLiteRecovery(_ n: Int) -> String? {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("db").path
    let op = n % 4, corrupt = n % 8 < 4
    let target = ["INSERT OR REPLACE INTO kv_store", "SELECT key, value_json", "DELETE FROM messages WHERE", "SELECT value_json"][op]
    let error = corrupt ? [SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_CORRUPT | (1 << 8)][n % 3] : SQLITE_IOERR
    let reuse = op == 0 && n % 16 >= 8
    var calls = StorageService.SQLiteCalls()
    var tracked: OpaquePointer?, trace: [String] = [], injected = false
    var live = Set<OpaquePointer>()
    // Suppress calls on stale pointers so a regression produces a trace, not undefined behaviour.
    func record(_ event: String, _ stmt: OpaquePointer) -> Bool {
      guard live.contains(stmt) else { trace.append("stale \(event)"); return false }
      if stmt == tracked { trace.append(event) }
      return true
    }
    calls.prepare = { db, sql, stmt in
      let selected = !injected && sql.hasPrefix(target)
      if selected {
        trace.append("prepare")
        if op == 3 { injected = true; return error }
      }
      let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
      if let stmt {
        live.insert(stmt)
        if selected { tracked = stmt }
      }
      return rc
    }
    calls.step = { stmt in
      guard record("step", stmt) else { return SQLITE_MISUSE }
      if stmt == tracked, !injected, trace.filter({ $0 == "step" }).count == ((op == 1 || reuse) ? 2 : 1) {
        injected = true
        return error
      }
      return sqlite3_step(stmt)
    }
    calls.reset = { record("reset", $0) ? sqlite3_reset($0) : SQLITE_MISUSE }
    calls.clear = { record("clear", $0) ? sqlite3_clear_bindings($0) : SQLITE_MISUSE }
    calls.finalize = { stmt in
      guard record("finalize", stmt) else { return }
      live.remove(stmt)
      if stmt == tracked { tracked = nil }
      sqlite3_finalize(stmt)
    }
    let storage = StorageService(dbPath: path, calls: calls)
    defer { storage.close() }
    let payload = Data("\(n)".utf8)
    storage.flush()
    if op == 0 {
      if reuse { storage.saveRawJSON(key: "other", data: payload) }
      storage.saveRawJSON(key: "a", data: payload)
      guard storage.loadRawJSON(key: "a") == nil else { return "failed write reported success" }
    } else if op == 1 {
      storage.saveRawJSON(key: "a", data: payload)
      storage.saveRawJSON(key: "b", data: payload)
      guard storage.loadAllRawSettings().isEmpty else { return "partial row set published" }
    } else if op == 3 {
      guard storage.loadRawJSON(key: "a") == nil else { return "failed prepare returned a row" }
    }
    var expected = ["prepare"]
    if reuse { expected += ["step", "reset", "clear"] }
    if op == 1 { expected.append("step") }
    if op != 3 {
      expected += ["step", "reset", "clear"]
      if corrupt { expected.append("finalize") }
    }
    guard injected, trace == expected else { return "unexpected SQLite lifetime: \(trace)" }
    guard !storage.isDegradedInMemoryMode() else { return "unexpected fallback" }
    let backups = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasPrefix("db.corrupt-") } ?? []
    guard backups.isEmpty == !corrupt else { return "incorrect quarantine decision: \(backups)" }
    storage.saveRawJSON(key: "a", data: payload)
    storage.close()
    guard live.isEmpty, !trace.contains(where: { $0.hasPrefix("stale") }) else { return "leak or stale use: \(trace)" }
    let reopened = StorageService(dbPath: path)
    defer { reopened.close() }
    return reopened.loadRawJSON(key: "a") == payload ? nil : "retry was lost after close and reopen"
  }
}
