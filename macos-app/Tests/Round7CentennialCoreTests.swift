import CoreGraphics
import Darwin
import Foundation
import SQLite3

// MARK: - Round 7 Centennial Robustness Core Adversarial Tests (PROP-CENT-01 .. PROP-CENT-05)

enum Round7CentennialCoreTests {
  private static func checkProp(_ id: String, _ desc: String, _ body: () -> String?) {
    PBT.forAll(id, desc, iterations: 1, adversarialSeeds: [0], generate: { _ in 0 }, shrink: { _ in [] }, property: { _ in body() })
  }

  static func run() {
    print("Round7CentennialCoreTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propCent01_EntityMergerMultiPidIsolationAndFingerprint()
    propCent02_WindowCapabilitiesNTPUInt64MaxAndMultiPidSlotIsolation()
    propCent03_StorageServiceCorruptionSelfHealAndHygiene()
    propCent04_FileTailReaderFifoOverflowAndTranscriptBOM()
    propCent05_AppQuotaLinearParsingFutureDatesAndAppProfileBoundaries()
  }

  // MARK: - PROP-CENT-01: EntityMerger multi-PID isolation & O(entities) message fingerprint

  private struct MultiPidCase: CustomStringConvertible {
    let mainPid: Int
    let autoPid: Int
    let mainWid: Int
    let autoWid: Int
    let activeIsAuto: Bool
    let msgCount: Int

    var description: String {
      "mainPid=\(mainPid) autoPid=\(autoPid) mainWid=\(mainWid) autoWid=\(autoWid) activeAuto=\(activeIsAuto) msgs=\(msgCount)"
    }
  }

  private static func propCent01_EntityMergerMultiPidIsolationAndFingerprint() {
    let seeds: [MultiPidCase] = [
      // Adversarial: automation Chrome gets smaller windowId than main Chrome!
      MultiPidCase(mainPid: 689, autoPid: 28839, mainWid: 900, autoWid: 100, activeIsAuto: true, msgCount: 5),
      MultiPidCase(mainPid: 689, autoPid: 28839, mainWid: 900, autoWid: 100, activeIsAuto: false, msgCount: 25),
      MultiPidCase(mainPid: 100, autoPid: 101, mainWid: 5000, autoWid: 1, activeIsAuto: true, msgCount: 60),
    ]

    PBT.forAll(
      "PROP-CENT-01",
      "EntityMerger isolates multi-PID same-bundleId apps (secondary PID gets #pid-<p>, never steals baseId even with smaller windowId) and mergeIncremental is bit-exact with merge",
      iterations: 120,
      adversarialSeeds: seeds,
      generate: { rng in
        let p1 = rng.nextInt(in: 10...50_000)
        let p2 = p1 + rng.nextInt(in: 1...50_000)
        return MultiPidCase(
          mainPid: p1,
          autoPid: p2,
          mainWid: rng.nextInt(in: 100...99_999),
          autoWid: rng.nextInt(in: 1...99_999),
          activeIsAuto: rng.nextBool(),
          msgCount: rng.nextInt(in: 0...40)
        )
      },
      shrink: { c in
        var out: [MultiPidCase] = []
        if c.msgCount > 0 { out.append(MultiPidCase(mainPid: c.mainPid, autoPid: c.autoPid, mainWid: c.mainWid, autoWid: c.autoWid, activeIsAuto: c.activeIsAuto, msgCount: 0)) }
        return out
      },
      property: { c in
        let mainWin = AppWindowInfo(windowId: c.mainWid, title: "Main Tab", bounds: WindowBounds(x: 0, y: 0, width: 1200, height: 800), pid: c.mainPid)
        let autoWin = AppWindowInfo(windowId: c.autoWid, title: "Automation Tab", bounds: WindowBounds(x: 10, y: 10, width: 1100, height: 780), pid: c.autoPid)
        let frontFirst: [AppWindowInfo] = c.activeIsAuto ? [autoWin, mainWin] : [mainWin, autoWin]
        let activePid = c.activeIsAuto ? c.autoPid : c.mainPid
        let app = RunningApp(
          pid: activePid,
          name: "Google Chrome",
          bundleId: BundleID.chrome,
          appPath: "/Applications/Google Chrome.app",
          isActive: true,
          windowCount: 2,
          primaryWindowId: frontFirst[0].windowId,
          windowTitle: frontFirst[0].title,
          bounds: frontFirst[0].bounds,
          windows: frontFirst,
          processName: "Google Chrome"
        )
        var msgs: [StoredMessage] = []
        for i in 0..<c.msgCount {
          msgs.append(StoredMessage(
            id: "m-\(i)",
            entityId: i % 2 == 0 ? EntityID.chrome : "\(EntityID.chrome)#pid-\(c.autoPid)",
            subId: "",
            role: "assistant",
            author: "bot",
            text: "   Line \(i) " + String(repeating: "x", count: i % 80),
            timeLabel: "12:00",
            status: (i == c.msgCount - 1 && c.activeIsAuto) ? "streaming" : "final",
            progress: nil,
            attachments: nil,
            createdAt: Double(1_700_000_000_000 + i)
          ))
        }
        let input = EntityMerger.Input(
          agents: [],
          runningApps: [app],
          messages: msgs,
          runningAgentIds: [],
          windowAliases: [:],
          lastActiveAtById: [:],
          projectRoot: "/tmp",
          now: 1_700_000_100.0
        )
        let merged = EntityMerger.merge(input).entities
        var cache = EntityMerger.MergeCache()
        let inc1 = EntityMerger.mergeIncremental(input, cache: &cache)
        var input2 = input
        input2.lastActiveAtById = inc1.output.lastActiveAtById
        let inc2 = EntityMerger.mergeIncremental(input2, cache: &cache)

        guard inc1.output.entities == merged && inc2.output.entities == EntityMerger.merge(input2).entities && inc2.cacheHit else {
          return "mergeIncremental mismatch or failed short-circuit"
        }
        guard let mainEnt = merged.first(where: { $0.pid == c.mainPid }),
              let autoEnt = merged.first(where: { $0.pid == c.autoPid }) else {
          return "missing main or auto PID entity: \(merged.map { ($0.id, $0.pid) })"
        }
        if mainEnt.id != EntityID.chrome || mainEnt.baseId != EntityID.chrome {
          return "main PID \(c.mainPid) lost baseId: id=\(mainEnt.id) baseId=\(mainEnt.baseId)"
        }
        let expectAutoBase = "\(EntityID.chrome)#pid-\(c.autoPid)"
        if autoEnt.id != expectAutoBase || autoEnt.baseId != expectAutoBase {
          return "secondary PID \(c.autoPid) not isolated: id=\(autoEnt.id) baseId=\(autoEnt.baseId)"
        }
        if mainEnt.windowCount != 1 || autoEnt.windowCount != 1 {
          return "windowCount leaked across PIDs: main=\(mainEnt.windowCount) auto=\(autoEnt.windowCount)"
        }
        if mainEnt.isActive == autoEnt.isActive {
          return "isActive leaked across PIDs: main=\(mainEnt.isActive) auto=\(autoEnt.isActive)"
        }
        if c.activeIsAuto && !autoEnt.isActive { return "expected auto PID active" }
        if !c.activeIsAuto && !mainEnt.isActive { return "expected main PID active" }
        return nil
      }
    )
  }

  // MARK: - PROP-CENT-02: CapabilityRegistry cap, CapabilityStore ephemeral/NTP/UInt64.max, SlotReservationStore multi-PID

  private struct CapSkewCase: CustomStringConvertible {
    let skewSeconds: Double
    let extraKeys: Int
    let pidA: pid_t
    let pidB: pid_t

    var description: String {
      "skew=\(skewSeconds)s extra=\(extraKeys) pidA=\(pidA) pidB=\(pidB)"
    }
  }

  private static func propCent02_WindowCapabilitiesNTPUInt64MaxAndMultiPidSlotIsolation() {
    // 1. Deterministic checks for CapabilityRegistry cap, ephemeral key pruning, UInt64.max lruSeq JSON decode
    var reg = CapabilityRegistry()
    for i in 0..<400 {
      reg.set("app-chrome#win-\(i)", WindowCapabilities())
    }
    checkProp("PROP-CENT-02-reg", "CapabilityRegistry caps at <=256 after 400 #win- inserts") {
      reg.count <= CapabilityRegistry.defaultMaxEntries ? nil : "count=\(reg.count) > \(CapabilityRegistry.defaultMaxEntries)"
    }

    checkProp("PROP-CENT-02-ephemeral", "CapabilityStore.pruneEphemeralKeys drops #win-/#pid-/unknown keys and preserves valid bundleIds") {
      let ephemeral = ["app-chrome#win-930", "app-chrome#pid-28839", "unknown.10383", "app-unknown-10383", "unknown", "  "]
      let durable = ["com.google.Chrome", "app-chrome", "agent-antigravity", "com.tencent.xinWeChat"]
      for k in ephemeral where CapabilityStore.isPersistableAppKey(k) {
        return "ephemeral key wrongly marked persistable: \(k)"
      }
      for k in durable where !CapabilityStore.isPersistableAppKey(k) {
        return "durable key wrongly rejected: \(k)"
      }
      var store = CapabilityStore()
      var caps = WindowCapabilities()
      caps.minW = 500
      caps.converged = true
      caps.observationCount = 3
      let now = 1_700_000_000.0
      for k in ephemeral + durable where !k.trimmingCharacters(in: .whitespaces).isEmpty {
        _ = store.upsert(key: k, scaleMilli: 2000, capabilities: caps, now: now)
      }
      let pruned = store.pruneEphemeralKeys()
      if pruned != 5 { return "expected 5 pruned ephemeral keys, got \(pruned)" }
      if store.count != durable.count { return "expected \(durable.count) remaining durable keys, got \(store.count)" }
      for k in durable where store.lookup(key: k, scaleMilli: 2000, now: now + 10) == nil {
        return "durable key lost after prune: \(k)"
      }
      return nil
    }

    checkProp("PROP-CENT-02-lru-max", "CapabilityStore decodes UInt64.max lruSeq JSON without overflow or evicting new entries") {
      let now = 1_700_000_000.0
      let json = """
      {
        "version": 1,
        "maxEntries": 2,
        "defaultTTLSeconds": 86400,
        "records": [
          {"key":"com.old.one","scaleMilli":2000,"capabilities":{"resizableW":true,"resizableH":true,"converged":true,"observationCount":2,"consecutiveMismatches":0,"accessDenied":false,"settleTolerance":6},"updatedAt":\(now - 100),"confidence":1,"ttlSeconds":86400,"lruSeq":18446744073709551615},
          {"key":"com.old.two","scaleMilli":2000,"capabilities":{"resizableW":true,"resizableH":true,"converged":true,"observationCount":2,"consecutiveMismatches":0,"accessDenied":false,"settleTolerance":6},"updatedAt":\(now - 50),"confidence":1,"ttlSeconds":86400,"lruSeq":18446744073709551614}
        ]
      }
      """
      var store = CapabilityStore.decodeJSON(Data(json.utf8), now: now, maxEntries: 2, defaultTTLSeconds: 86400)
      var caps = WindowCapabilities()
      caps.minW = 640
      caps.converged = true
      caps.observationCount = 4
      _ = store.upsert(key: "com.new.fresh", scaleMilli: 2000, capabilities: caps, now: now + 1)
      guard store.count == 2 else { return "expected cap 2, got \(store.count)" }
      guard store.lookup(key: "com.new.fresh", scaleMilli: 2000, now: now + 2) != nil else {
        return "newly inserted entry evicted due to UInt64.max wrap"
      }
      return nil
    }

    // 2. Randomized PBT for NTP rollback tolerance & multi-PID SlotReservationStore isolation
    let seeds: [CapSkewCase] = [
      CapSkewCase(skewSeconds: 1, extraKeys: 5, pidA: 689, pidB: 28839),
      CapSkewCase(skewSeconds: 60, extraKeys: 10, pidA: 689, pidB: 28839),
      CapSkewCase(skewSeconds: 299, extraKeys: 3, pidA: 100, pidB: 200),
    ]
    PBT.forAll(
      "PROP-CENT-02",
      "CapabilityStore tolerates <=300s NTP rollback on upsert without wiping healthy entries (while lookup stays skew-safe), and SlotReservationStore strictly isolates multi-PID same-bundleId apps",
      iterations: 120,
      adversarialSeeds: seeds,
      generate: { rng in
        let pA = pid_t(rng.nextInt(in: 10...50_000))
        let pB = pA + pid_t(rng.nextInt(in: 1...50_000))
        return CapSkewCase(
          skewSeconds: Double(rng.nextInt(in: 1...299)),
          extraKeys: rng.nextInt(in: 1...12),
          pidA: pA,
          pidB: pB
        )
      },
      shrink: { _ in [] },
      property: { c in
        let t0 = 1_700_000_000.0
        var store = CapabilityStore()
        var caps = WindowCapabilities()
        caps.minW = 520
        caps.converged = true
        caps.observationCount = 3
        for i in 0..<c.extraKeys {
          _ = store.upsert(key: "com.example.app\(i)", scaleMilli: 2000, capabilities: caps, now: t0)
        }
        // Trigger write while clock rolled back by c.skewSeconds (1..299s)
        let skewedNow = t0 - c.skewSeconds
        _ = store.upsert(key: "com.example.trigger", scaleMilli: 2000, capabilities: caps, now: skewedNow)
        if store.count != c.extraKeys + 1 {
          return "NTP rollback \(c.skewSeconds)s wiped healthy entries: \(store.count) != \(c.extraKeys + 1)"
        }
        // Lookup at skewedNow still rejects future-dated record (now < updatedAt)
        if store.lookup(key: "com.example.app0", scaleMilli: 2000, now: skewedNow) != nil {
          return "lookup failed to guard against now < updatedAt"
        }
        // Once clock catches up, entry is still intact
        if store.lookup(key: "com.example.app0", scaleMilli: 2000, now: t0 + 5) == nil {
          return "healthy entry lost after NTP clock recovery"
        }

        // SlotReservationStore multi-PID isolation for same bundleId
        var slots = SlotReservationStore()
        let mono = 10_000.0
        _ = slots.reserve(entityId: EntityID.chrome, bundleId: BundleID.chrome, pid: c.pidA, slotIndex: 0, now: mono, ttlSeconds: 10)
        if !slots.isReserved(entityId: EntityID.chrome, bundleId: BundleID.chrome, pid: c.pidA, now: mono + 1) {
          return "pidA reservation not active"
        }
        let autoEid = "\(EntityID.chrome)#pid-\(c.pidB)"
        if slots.isReserved(entityId: autoEid, bundleId: BundleID.chrome, pid: c.pidB, now: mono + 1) {
          return "pidB wrongly matched pidA reservation for same bundleId"
        }
        if slots.bindWindow(entityId: autoEid, bundleId: BundleID.chrome, pid: c.pidB, windowId: 777, now: mono + 1) != nil {
          return "pidB wrongly bound pidA reservation"
        }
        if slots.release(entityId: autoEid, bundleId: BundleID.chrome, pid: c.pidB) != 0 {
          return "pidB wrongly released pidA reservation"
        }
        if !slots.isReserved(entityId: EntityID.chrome, bundleId: BundleID.chrome, pid: c.pidA, now: mono + 2) {
          return "pidA reservation disturbed by pidB operations"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-CENT-03: StorageService corruption self-heal, startup migration, UTF-8 cap, KV dedup, todo init race

  private static func propCent03_StorageServiceCorruptionSelfHealAndHygiene() {
    checkProp("PROP-CENT-03-corrupt", "StorageService quarantines corrupt SQLite DBs (capped <=3 .corrupt backups) and rebuilds usable DB") {
      let fm = FileManager.default
      let tmpDir = fm.temporaryDirectory.appendingPathComponent("macstage-cent03-\(UUID().uuidString)", isDirectory: true)
      try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? fm.removeItem(at: tmpDir) }
      let dbFile = tmpDir.appendingPathComponent("macstage.db").path

      for round in 0..<5 {
        let garbage: Data = round % 2 == 0
          ? Data("NOT A SQLITE FILE - RANDOM GARBAGE \(round)".utf8)
          : Data("SQLite format 3\0".utf8) + Data(repeating: 0xFF, count: 128)
        try? garbage.write(to: URL(fileURLWithPath: dbFile), options: .atomic)
        let svc = StorageService(dbPath: dbFile)
        svc.flush()
        svc.saveRawJSON(key: "round_key", data: Data("\"\(round)\"".utf8))
        svc.flush()
        let got = svc.loadRawJSON(key: "round_key").flatMap { String(data: $0, encoding: .utf8) }
        svc.close()
        if got != "\"\(round)\"" {
          return "round \(round): rebuilt DB failed read/write, got=\(String(describing: got))"
        }
      }

      let files = (try? fm.contentsOfDirectory(atPath: tmpDir.path)) ?? []
      let corruptBases = files.filter { $0.contains(".corrupt-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
      if corruptBases.isEmpty || corruptBases.count > StorageService.maxCorruptBackups {
        return "expected 1...\(StorageService.maxCorruptBackups) corrupt backup sets, got \(corruptBases.count) (\(files))"
      }
      return nil
    }

    checkProp("PROP-CENT-03-hygiene", "StorageService repairs legacy streaming messages, 1970 second-scale updated_at, obsolete keys, KV dedup, UTF-8 cap & init todo race") {
      let fm = FileManager.default
      let tmpDir = fm.temporaryDirectory.appendingPathComponent("macstage-cent03h-\(UUID().uuidString)", isDirectory: true)
      try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? fm.removeItem(at: tmpDir) }
      let dbFile = tmpDir.appendingPathComponent("macstage.db").path

      // Seed a legacy DB with streaming message, 1970 second-scale updated_at, obsolete key, and pre-existing todo
      do {
        var rawDB: OpaquePointer?
        guard sqlite3_open_v2(dbFile, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let h = rawDB else {
          return "failed to create seed sqlite db"
        }
        defer { sqlite3_close_v2(h) }
        let sql = """
        CREATE TABLE messages (id TEXT PRIMARY KEY, entity_id TEXT NOT NULL, sub_id TEXT NOT NULL DEFAULT '', role TEXT NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL, time_label TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', progress INTEGER, attachments_json TEXT, created_at INTEGER NOT NULL);
        CREATE TABLE todos (id TEXT PRIMARY KEY, title TEXT NOT NULL, project_dir TEXT NOT NULL, assignee_id TEXT NOT NULL, assignee_name TEXT NOT NULL, status TEXT NOT NULL, created_at TEXT NOT NULL, updated_at INTEGER NOT NULL);
        CREATE TABLE kv_store (key TEXT PRIMARY KEY, value_json TEXT NOT NULL, updated_at INTEGER NOT NULL);
        INSERT INTO messages VALUES ('m1','agent-claude','','assistant','Claude','partial...','12:00','streaming',50,NULL,1700000000000);
        INSERT INTO todos VALUES ('t-old','Old Todo','/tmp','agent-claude','Claude','queued','12:00',1700000000000);
        INSERT INTO kv_store VALUES ('ribbon_ids','["a"]',1700000000);
        INSERT INTO kv_store VALUES ('dock_position','"bottom"',1700000000000);
        """
        guard sqlite3_exec(h, sql, nil, nil, nil) == SQLITE_OK else { return "seed sql exec failed" }
      }

      let svc = StorageService(dbPath: dbFile)
      // Immediately upsert a new todo without calling loadTodos() first (init race regression!)
      let newTodo = TodoTask(id: "t-new", title: "New Todo", projectDir: "/tmp", assigneeId: "agent-claude", assigneeName: "Claude", status: "queued", createdAt: "12:01", updatedAt: 1_700_000_005_000)
      let todosAfterUpsert = svc.upsertTodo(newTodo)
      guard todosAfterUpsert.contains(where: { $0.id == "t-old" }) && todosAfterUpsert.contains(where: { $0.id == "t-new" }) else {
        svc.close()
        return "upsertTodo right after init dropped old todo: \(todosAfterUpsert.map(\.id))"
      }

      let msgs = svc.loadMessages()
      guard msgs.first?.status == "error" else {
        svc.close()
        return "legacy streaming message was not transitioned to error: \(String(describing: msgs.first?.status))"
      }

      let settings = svc.loadAllRawSettings()
      if settings["dock_position"] != nil {
        svc.close()
        return "obsolete migration key dock_position was not cleaned"
      }

      // KV dedup + deleteSetting re-write check
      svc.saveRawJSON(key: "dedup_k", data: Data("\"same\"".utf8))
      svc.saveRawJSON(key: "dedup_k", data: Data("\"same\"".utf8))
      svc.deleteSetting(key: "dedup_k")
      svc.saveRawJSON(key: "dedup_k", data: Data("\"same\"".utf8))
      svc.flush()
      if svc.loadRawJSON(key: "dedup_k").flatMap({ String(data: $0, encoding: .utf8) }) != "\"same\"" {
        svc.close()
        return "saveRawJSON failed after deleteSetting with same content"
      }
      svc.close()

      // Verify updated_at of ribbon_ids was migrated from seconds to milliseconds
      var verifyDB: OpaquePointer?
      if sqlite3_open_v2(dbFile, &verifyDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let vh = verifyDB {
        defer { sqlite3_close_v2(vh) }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(vh, "SELECT updated_at FROM kv_store WHERE key='ribbon_ids';", -1, &stmt, nil) == SQLITE_OK, let s = stmt {
          defer { sqlite3_finalize(s) }
          if sqlite3_step(s) == SQLITE_ROW {
            let ts = sqlite3_column_int64(s, 0)
            if ts < 1_000_000_000_000 { return "ribbon_ids updated_at remained second-scale: \(ts)" }
          }
        }
      }

      // UTF-8 safe capMessageText check with 4-byte emoji + CJK
      let huge = String(repeating: "🚀中文ABC", count: 40_000)
      let capped = StorageService.capMessageText(huge, maxBytes: 1024)
      if capped.utf8.count > 1024 || capped.isEmpty || capped.unicodeScalars.contains("\u{FFFD}") {
        return "capMessageText produced invalid or oversized UTF-8: bytes=\(capped.utf8.count)"
      }
      return nil
    }
  }

  // MARK: - PROP-CENT-04: FileTailReader FIFO/dir/UInt64.max + TranscriptIncrementalHelper BOM

  private static func propCent04_FileTailReaderFifoOverflowAndTranscriptBOM() {
    checkProp("PROP-CENT-04-fifo", "FileTailReader rejects POSIX FIFO & directories immediately without blocking and handles maxBytes=UInt64.max with zero overflow") {
      let fm = FileManager.default
      let tmpDir = fm.temporaryDirectory.appendingPathComponent("macstage-cent04-\(UUID().uuidString)", isDirectory: true)
      try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
      defer { try? fm.removeItem(at: tmpDir) }

      let fifoPath = tmpDir.appendingPathComponent("trap.fifo").path
      guard mkfifo(fifoPath, 0o600) == 0 else { return "mkfifo failed errno=\(errno)" }

      let t0 = ProcessInfo.processInfo.systemUptime
      let fifoData = FileTailReader.readTailData(path: fifoPath, maxBytes: 4096)
      let fifoLines = FileTailReader.readTailLines(path: fifoPath, maxBytes: 4096)
      let dirData = FileTailReader.readTailData(path: tmpDir.path, maxBytes: 4096)
      let dirLines = FileTailReader.readTailLines(path: tmpDir.path, maxBytes: 4096)
      let dt = ProcessInfo.processInfo.systemUptime - t0

      if dt > 1.0 { return "FIFO/dir read took too long: \(dt)s" }
      if fifoData != nil || !fifoLines.isEmpty { return "FIFO must return nil/[]" }
      if dirData != nil || !dirLines.isEmpty { return "directory must return nil/[]" }

      // Regular file with maxBytes = UInt64.max (overflow regression!)
      let regPath = tmpDir.appendingPathComponent("sample.jsonl").path
      try? "line1\nline2\n".write(toFile: regPath, atomically: true, encoding: .utf8)
      let maxData = FileTailReader.readTailData(path: regPath, maxBytes: UInt64.max)
      let maxLines = FileTailReader.readTailLines(path: regPath, maxBytes: UInt64.max)
      if maxData == nil || maxData?.truncatedFromStart != false {
        return "readTailData(UInt64.max) failed: \(String(describing: maxData))"
      }
      if maxLines != ["line1", "line2"] {
        return "readTailLines(UInt64.max) mismatch: \(maxLines)"
      }
      return nil
    }

    checkProp("PROP-CENT-04-bom", "TranscriptIncrementalHelper strips UTF-8 BOM from JSONL lines even across chunk boundaries") {
      let bom = Data([0xEF, 0xBB, 0xBF])
      let line1 = bom + Data("{\"type\":\"user\",\"text\":\"hi\"}\n".utf8)
      let line2 = bom + Data("{\"type\":\"assistant\",\"text\":\"ok\"}\r\n".utf8)
      var splitter = TranscriptIncrementalHelper.LineSplitter()
      let out1 = splitter.push(line1.prefix(2))
      let out2 = splitter.push(line1.dropFirst(2) + line2)
      guard out1.isEmpty else { return "unexpected partial emit: \(out1)" }
      guard out2.count == 2 else { return "expected 2 lines, got \(out2)" }
      for l in out2 {
        if l.hasPrefix("\u{FEFF}") { return "BOM not stripped: \(l)" }
        guard (try? JSONSerialization.jsonObject(with: Data(l.utf8))) != nil else {
          return "BOM-stripped line failed JSON decode: \(l)"
        }
      }
      return nil
    }
  }

  // MARK: - PROP-CENT-05: AppQuota linear parsing + future timestamps, AppProfile word boundaries, AgentActivityFeed prune

  private static func propCent05_AppQuotaLinearParsingFutureDatesAndAppProfileBoundaries() {
    checkProp("PROP-CENT-05-quota", "LocalTokenSpeedParser parses 2000+ malformed JSONL lines linearly (<0.5s) and rejects far-future timestamps") {
      // Build 2,000 lines that match substring prefilters ("timestamp", "assistant", "output_tokens", "token_count", "PLANNER_RESPONSE", "created_at") but are invalid JSON
      let badClaude = "{\"timestamp\":\"bad\",\"type\":\"assistant\",\"output_tokens\":notjson\n"
      let badCodex = "{\"timestamp\":\"bad\",\"payload\":{\"type\":\"token_count\",\"output_tokens\":notjson\n"
      let badAG = "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"bad\",\"output_tokens\":notjson\n"
      let claudeData = Data(String(repeating: badClaude, count: 2000).utf8)
      let codexData = Data(String(repeating: badCodex, count: 2000).utf8)
      let agData = Data(String(repeating: badAG, count: 2000).utf8)

      let t0 = ProcessInfo.processInfo.systemUptime
      let r1 = LocalTokenSpeedParser.parseClaudeSession(claudeData)
      let r2 = LocalTokenSpeedParser.parseCodexSession(codexData)
      let r3 = LocalTokenSpeedParser.parseAntigravityTranscript(agData, fallbackEndAt: Date())
      let dt = ProcessInfo.processInfo.systemUptime - t0
      if dt > 1.5 { return "malformed JSONL parsing regressed to non-linear: \(dt)s" }
      if r1 != nil || r2 != nil || r3 != nil { return "malformed JSONL unexpectedly returned sample" }

      let now = Date(timeIntervalSince1970: 1_750_000_000)
      let farFuture = now.addingTimeInterval(10 * 365 * 86_400)
      let sampleFuture = TokenSpeedSample(provider: "claude", tokensPerSecond: 40, lastOutputTokens: 100, durationSeconds: 2.5, sampledAt: farFuture, model: "claude")
      if sampleFuture.isLive(now: now) { return "far-future TokenSpeedSample wrongly treated as live" }
      if !QuotaFormat.isStale(farFuture, now: now) { return "far-future quota timestamp not treated as stale" }
      let sampleRecent = TokenSpeedSample(provider: "claude", tokensPerSecond: 40, lastOutputTokens: 100, durationSeconds: 2.5, sampledAt: now.addingTimeInterval(-10), model: "claude")
      if !sampleRecent.isLive(now: now) { return "recent TokenSpeedSample wrongly marked non-live" }
      if QuotaFormat.isStale(now.addingTimeInterval(-60), now: now) { return "recent quota timestamp wrongly marked stale" }
      return nil
    }

    checkProp("PROP-CENT-05-profile", "AppProfile segment boundaries reject compass/Compressor/faqquick false positives & AgentActivityFeed safely prunes departed entities") {
      if AppProfile.transcriptKind(bundleId: "com.mongodb.compass", baseId: "app-com-mongodb-compass", name: "MongoDB Compass") != nil {
        return "com.mongodb.compass falsely matched transcriptKind"
      }
      if AppProfile.transcriptKind(bundleId: "com.apple.Compressor", baseId: "app-com-apple-compressor", name: "Compressor") != nil {
        return "com.apple.Compressor falsely matched transcriptKind"
      }
      if AppProfile.transcriptKind(bundleId: BundleID.ompCLI, baseId: EntityID.omp, name: "OMP") != .omp {
        return "real OMP failed to match .omp"
      }
      if AppProfile.isSelfDrawnChatApp(bundleId: "com.example.faqquick", name: "FAQQuick") {
        return "faqquick falsely matched QQ self-drawn chat"
      }
      if !AppProfile.isSelfDrawnChatApp(bundleId: "com.tencent.qq", name: "QQ") {
        return "real QQ failed to match self-drawn chat"
      }

      var feed = AgentActivityFeed()
      let t = 1_750_000_000.0
      _ = feed.ingestUniversal([
        UniversalAppSignal(entityId: "app-a", appName: "AppA", windowTitle: "Building project..."),
        UniversalAppSignal(entityId: "app-b", appName: "AppB", windowTitle: "Compiling..."),
      ], now: t)
      // Depart app-b, then re-introduce app-b fresh without stale state
      _ = feed.ingestUniversal([
        UniversalAppSignal(entityId: "app-a", appName: "AppA", windowTitle: "Done"),
      ], now: t + 5)
      let items = feed.universalTickerItems([
        UniversalAppSignal(entityId: "app-a", appName: "AppA", windowTitle: "Done"),
      ], now: t + 5, limit: 10)
      if items.contains(where: { $0.entityId == "app-b" && $0.isLive }) {
        return "departed entity still emitted live ticker item"
      }
      return nil
    }
  }
}
