import Cocoa

enum RecoveryProperties {
  private static func original(_ id: String, _ wid: Int, _ x: Double = 15) -> BorrowJournalEntry {
    BorrowJournalEntry(entityId: id, pid: 82, bundleId: "example.editor", windowTitle: "Doc",
      x: x, y: 10, width: 730, height: 480, windowId: wid, processLaunchEpoch: 100)
  }

  private static func fileCases(_ id: String, _ title: String, _ body: (Int, URL) throws -> String?) {
    PBT.forAll(id, title, iterations: 40, adversarialSeeds: Array(0..<8),
               generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      let dir = StageTestPaths.root.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: dir) }
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try body(n, dir.appendingPathComponent("current.json"))
      } catch { return "unexpected journal error \(error)" }
    }
  }

  @MainActor static func run() {
    fileCases("PROP-DISK-01", "The first frame survives cancellation, disk refusal and process restart") { n, url in
      let first = original("a", n+1, Double(n)-300), moved = original("a", n+1, 3000)
      let b = original("b", n+2)
      let disk = WindowRecoveryJournal(path: url.path)
      let broken = WindowRecoveryJournal(path: url.path) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
      if (try? broken.prepare([first,b], current: { true })) != nil ||
          (try? disk.prepare([first,b], current: { false })) != nil { return "movement authorized without a save" }
      guard try disk.snapshot().isEmpty else { return "cancelled entries on disk" }
      _ = try disk.prepare([first,b], current: { true })
      let restart = WindowRecoveryJournal(path: url.path)
      guard try restart.prepare([moved], current: { true })["a"] == first,
            !broken.acknowledge(first, restored: true, current: { true }),
            !restart.acknowledge(moved, restored: true, current: { true }),
            !restart.acknowledge(first, restored: false, current: { true }),
            !restart.acknowledge(first, restored: true, current: { false }),
            try disk.snapshot() == ["a":first,"b":b] else { return "lost original or stale receipt" }
      let one = n % 2 == 0 ? b : first, other = n % 2 == 0 ? first : b
      guard restart.acknowledge(one, restored: true, current: { true }),
            !disk.acknowledge(one, restored: true, current: { true }),
            try disk.snapshot() == [other.entityId:other],
            disk.acknowledge(other, restored: true, current: { true }),
            !FileManager.default.fileExists(atPath: url.path) else { return "partial or repeated return" }
      return nil
    }
    fileCases("PROP-DISK-02", "Invalid or conflicting native ownership aborts a whole batch without changing bytes") { n, url in
      let a = original("a", n+1), disk = WindowRecoveryJournal(path: url.path)
      _ = try disk.prepare([a], current: { true })
      let before = try Data(contentsOf: url)
      var invalid = original("b", n+2)
      switch n % 8 {
      case 0: invalid.windowId = nil
      case 1: invalid.windowId = Int.max
      case 2: invalid.windowId = a.windowId
      case 3: invalid = original("a", n+2)
      case 4: invalid = a; invalid.processLaunchEpoch = 102
      case 5: invalid = original("b", n+2, .nan)
      case 6: invalid.processLaunchEpoch = -1
      default: invalid.windowId = 0
      }
      if (try? disk.prepare([original("c", n+3),invalid], current: { true })) != nil {
        return "invalid second entry allowed first move"
      }
      return try Data(contentsOf: url) == before ? nil : "partial batch on disk"
    }
    fileCases("PROP-DISK-03", "Legacy imports preserve every source until the validated union is saved") { n, url in
      let a = original("a", n+1), b = original("b", n+2)
      let legacy = url.appendingPathExtension("old"), prev = url.appendingPathExtension("recovering")
      let disk = WindowRecoveryJournal(path: url.path)
      _ = try disk.prepare([a], current: { true })
      let before = try Data(contentsOf: url)
      try JSONEncoder().encode(b).write(to: legacy)
      let conflict = try JSONEncoder().encode(n % 2 == 0 ? original("a", n+3) : original("other", n+1))
      let bytes = n % 3 == 0 ? Data([0x7b]) : conflict
      try bytes.write(to: prev)
      let sources = [legacy.path, prev.path]
      guard (try? disk.importPending(from: sources)) == nil, try Data(contentsOf: prev) == bytes,
            try Data(contentsOf: url) == before, try JSONDecoder().decode(BorrowJournalEntry.self, from: Data(contentsOf: legacy)) == b
      else { return "invalid import damaged sources" }
      try JSONEncoder().encode(["a":a]).write(to: prev)
      let broken = WindowRecoveryJournal(path: url.path) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
      guard (try? broken.importPending(from: sources)) == nil, sources.allSatisfy(FileManager.default.fileExists(atPath:)),
            try disk.importPending(from: sources) == ["a":a,"b":b],
            !sources.contains(where: FileManager.default.fileExists(atPath:)) else { return "migration lost pending return" }
      return nil
    }
    let store = MissionStore()
    defer { store.storage.close() }
    store.viewMode = .stage
    PBT.forAll("PROP-IDENTITY-06", "Visual equality cannot freeze live geometry or authorize another window",
      iterations: 40, adversarialSeeds: [0,1,2,3], generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      func sample(_ wid: Int, _ x: Int) -> RunningApp {
        let rect = WindowBounds(x: Double(x), y: 12, width: 760, height: 510)
        let win = AppWindowInfo(windowId: wid, title: "Doc", bounds: rect, pid: 42)
        return RunningApp(pid: 42, name: "Editor", bundleId: "example.editor", appPath: "", isActive: false,
          windowCount: 1, primaryWindowId: wid, windowTitle: "Doc", bounds: rect, windows: [win])
      }
      let wid = 1 + n
      store.runningApps = [sample(wid, 0)]
      store.recomputeEntities()
      guard let card = store.entities.first else { return "no candidate" }
      store.runningApps = [sample(wid, n+1)]
      store.recomputeEntities()
      guard store.latestWindow(for: card)?.windowBounds?.x == Double(n+1),
            store.ribbonWindowedEntities().first?.windowBounds?.x == Double(n+1)
      else { return "card geometry used after a position-only change" }
      store.runningApps = [sample(wid+1, n+2)]
      store.recomputeEntities()
      return store.latestWindow(for: card) == nil ? nil : "old card matched a replacement"
    }
    PBT.forAll("PROP-RETURN-04", "Quit refusal, manual returns and stale undock callbacks are isolated by window",
               adversarialSeeds: Array(0..<8), generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      var state = BorrowJournalStateMachine(), returned = ManualReturns()
      let a = original("a", n+1)
      _ = state.recordBorrow(a)
      returned.mark(a)
      guard state.requestUndock() == [a], !state.acknowledgeRestore(a, succeeded: false, current: true),
            state.activeJournals[a.entityId] == a,
            state.mayReleaseAfterQuit(entityId: "a", pid: 82 + (n & 1), terminated: n & 2 == 0) == (n % 4 == 0),
            returned.contains("a", pid: 82, window: n+1), !returned.contains("a", pid: 82, window: n+2)
      else { return "an unconfirmed quit or automatic redraw consumed an original" }
      if n & 4 == 0 { returned.select("a") } else { returned.forget(pid:82) }
      return returned.contains("a", pid: 82, window: n+1) ? "reselection refused" : nil
    }
    PBT.forAll("PROP-RETURN-05", "Full-screen skips and off-target readback cannot acknowledge geometry",
               adversarialSeeds: [0,2,3,6,7], generate: { $0.nextInt(in: 0...1000) }, shrink: PBTShrink.int) { n in
      let rect = CGRect(x: -800, y: 10, width: 700, height: 500)
      var actual = rect
      actual.origin.x += CGFloat(n % 5); actual.size.width += CGFloat(n % 10)
      guard !WindowTilingEngine.restoreWritesSucceeded(position: .success, size: .success, skippedFullScreen: true),
            WindowTilingEngine.matchesRestoredFrame(actual, expected: rect) == (n % 5 <= 2 && n % 10 <= 6)
      else { return "unverified geometry accepted" }
      return nil
    }
    PBT.forAll("PROP-DISPLAY-01", "A transient size limit on a screen crossing must not become a permanent app limit",
               adversarialSeeds: [0, 1, 2, 3, 126, 127], generate: { $0.nextInt(in: 0...1500) }, shrink: PBTShrink.int) { n in
      let dx = CGFloat(n - 750)
      let screens = [CGRect(x: dx, y: 30, width: 1440, height: 810), CGRect(x: dx+1440, y: 0, width: 1920, height: 1080)]
      let before = CGRect(x: dx+40, y: 537, width: 390, height: 258)
      let target = CGRect(x: dx+1472, y: 54, width: 925, height: 972)
      let same = n & 1 == 1
      let actual = CGSize(width: 925, height: n & 2 == 0 ? 846 : 972)
      var caps = WindowCapabilities()
      let deferred = WindowTilingEngine.deferDisplayConstraint(from: same ? target : before,
        to: target, actual: actual, screens: screens, capabilities: caps)
      guard deferred == (n % 4 == 0) else { return "learned an old monitor constraint or skipped a stable observation" }
      if !deferred { _ = caps.observeActualFrame(requested: target, actual: CGRect(origin: target.origin, size: actual), hint: .unknown) }
      return deferred && caps.fit(in: target) != target ? "retry no longer targets the whole slot" : nil
    }
    PBT.forAll("PROP-NOTICE-01", "Native dismissal requires an accepted and visible live replacement",
               adversarialSeeds: Array(0..<128), generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      let allowed = MissionStore.mayDismissNativeBanner(accepted: n & 1 == 0, visible: n & 2 == 0,
        enabled: n & 4 == 0, sleeping: n & 8 != 0, blocked: n & 16 != 0, dnd: n & 32 != 0, shuttingDown: n & 64 != 0)
      return allowed == (n % 128 == 0) ? nil : "suppressed a notification without a replacement"
    }
    PBT.forAll("PROP-STREAM-01", "Callbacks from stopped and replaced streams never reach the current sink",
               adversarialSeeds: Array(0..<8), generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      let old = NSObject(), fresh = NSObject()
      let event = n & 1 == 0 ? fresh : old
      let result = StreamCallback.belongsToCurrentStream(event, n & 2 == 0 ? fresh : nil, accepting: n & 4 == 0)
      return result == (n % 8 == 0) ? nil : "callback after stop or replacement"
    }
  }
}
