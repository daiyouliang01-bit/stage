#if MACSTAGE_TESTING
import Cocoa
import SwiftUI

/// Opt-in desktop exercise. Only the child process launched here can supply a
/// window ID, and the engine independently verifies its PID and AX window ID.
@MainActor enum NativeWindowChecks {
  // AppKit may relax minSize while crossing displays. Keep the test app's
  // deliberate refusal deterministic even when the destination is smaller.
  private final class FixtureWindow: NSWindow {
    var refuseResize = false
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
      if refuseResize && frameRect.size != frame.size { return }
      super.setFrame(frameRect, display: flag)
    }
    override func setFrame(_ frameRect: NSRect, display flag: Bool, animate animateFlag: Bool) {
      if refuseResize && frameRect.size != frame.size { return }
      super.setFrame(frameRect, display: flag, animate: animateFlag)
    }
  }
  private struct Window: Codable {
    let id: Int
    let frame: CGRect
  }
  private enum Failure: Error { case failed(String) }
  private static let title = "Stage · 测试文档"
  private static let bundle = "local.macstage.WindowFixture"

  static func fixture() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let screen = NSScreen.screens.first else { exit(2) }
    let work = screen.visibleFrame
    let windows = (0..<2).map { index in
      let window = FixtureWindow(contentRect: NSRect(x: work.minX + 40 + CGFloat(index) * 84,
          y: work.minY + 45 + CGFloat(index) * 76, width: 390, height: 226),
          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.title = title
      window.contentView = NSHostingView(rootView: VStack(spacing: 16) {
        Text(index == 0 ? "A" : "B").font(.system(size: 42, weight: .bold))
        Text("Stage 本机双窗验证").font(.headline)
        Text("仅移动测试窗口，验证后自动关闭").foregroundStyle(.secondary)
      }.frame(maxWidth: .infinity, maxHeight: .infinity))
      window.orderFrontRegardless()
      return window
    }
    // EOF closes both windows even if the test runner exits early.
    let initialB = windows[1].frame
    let input = FileHandle.standardInput
    input.readabilityHandler = { handle in
      let data = handle.availableData
      DispatchQueue.main.async {
        guard !data.isEmpty else { exit(0) }
        switch data.first {
        case 1:
          windows[1].refuseResize = true
          windows[1].minSize = windows[1].frame.size
        case 2:
          windows[1].refuseResize = false
          windows[1].minSize = NSSize(width: 100, height: 100)
        case 3: windows[0].close()
        case 4: windows[1].miniaturize(nil)
        case 5: windows[1].close()
        case 6: windows[1].setFrame(initialB, display:true)
        default: break
        }
        let rows = windows.filter { $0.isVisible && !$0.isMiniaturized }.map { Window(id: $0.windowNumber, frame: $0.frame) }
        guard let value = try? JSONEncoder().encode(rows) else { exit(3) }
        FileHandle.standardOutput.write(value)
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { exit(4) }
    app.run()
  }

  private static func waitUntil(_ label: String, _ condition: () -> Bool) async throws {
    for _ in 0..<180 {
      if condition() { return }
      try await Task.sleep(nanoseconds: 25_000_000)
    }
    throw Failure.failed(label)
  }

  private static func verify() async throws {
    guard AXIsProcessTrusted() else { throw Failure.failed("Accessibility unavailable, no settings changed") }
    let child = Process(), input = Pipe(), output = Pipe()
    child.executableURL = Bundle.main.executableURL!.deletingLastPathComponent()
      .appendingPathComponent("StageFixture.app/Contents/MacOS/StageFixture")
    child.arguments = ["--window-fixture"]
    child.standardInput = input
    child.standardOutput = output
    try child.run()
    defer {
      try? input.fileHandleForWriting.close()
      if child.isRunning { child.terminate() }
    }
    let pid = Int(child.processIdentifier)
    func read(_ command: UInt8 = 0) async throws -> [Window] {
      try input.fileHandleForWriting.write(contentsOf: Data([command]))
      let data = await Task.detached { output.fileHandleForReading.availableData }.value
      return try JSONDecoder().decode([Window].self, from: data)
    }
    let before = try await read()
    guard before.count == 2, before[0].id > 0, before[1].id > 0, before[0].id != before[1].id,
          let app = NSRunningApplication(processIdentifier: child.processIdentifier), app.bundleIdentifier == bundle,
          let monitor = NSScreen.screens.last else { throw Failure.failed("fixture identity") }
    func merge(_ rows: [Window], _ owners: EntityMerger.WindowOwners) -> [StageEntity] {
      let wins = rows.map { row in
        AppWindowInfo(windowId: row.id, title: title,
          bounds: WindowBounds(x: row.frame.minX, y: row.frame.minY, width: row.frame.width, height: row.frame.height), pid: pid)
      }
      let fixture = RunningApp(pid: pid, name: "StageFixture", bundleId: bundle, appPath: "", isActive: false,
        windowCount: wins.count, primaryWindowId: wins.first?.windowId, windowTitle: title,
        bounds: wins.first?.bounds, windows: wins)
      return EntityMerger.merge(.init(agents: [], runningApps: [fixture], messages: [], runningAgentIds: [],
        windowAliases: [:], lastActiveAtById: [:], projectRoot: "/", now: 42, windowOwners: owners)).entities
    }
    let entities = merge(before, .init())
    guard entities.count == 2, let a = entities.first(where: { $0.windowId == before[0].id }),
          let b = entities.first(where: { $0.windowId == before[1].id }) else { throw Failure.failed("merge") }
    var history = EntityMerger.WindowOwners(entities)
    let slot = monitor.visibleFrame.insetBy(dx: 32, dy: 54)
    let rects = StageLayout.ribbonColumns(in: slot, count: 2)
    guard rects.count == 2, rects[1].width > before[1].frame.width + 30 else { throw Failure.failed("insufficient space") }
    let journal = WindowRecoveryJournal(path: AppPaths.recoveryJournalPath)
    let engine = WindowTilingEngine()
    engine.isPerimeterModeActive = true
    engine.onRecoveryProblem = { print("engine:", $0) }
    var finished = false
    engine.tileRealWindows(slots: [(a, rects[0]), (b, rects[1])], activeEntityId: b.id, activateTargetApp: false) { ids, _ in
      print("AX applied", ids.count, "of 2")
      finished = true
    }
    try await waitUntil("tiling deadline") { finished }
    try await Task.sleep(nanoseconds: 350_000_000)
    let tiled = try await read()
    print("displays", NSScreen.screens.count, "original", before.map(\.frame), "target", rects, "observed", tiled.map(\.frame))
    let pending = try journal.snapshot()
    guard pending.count == 2, tiled.count == 2, !tiled[0].frame.intersects(tiled[1].frame),
          zip(tiled, rects).allSatisfy({ WindowTilingEngine.matchesRestoredFrame($0.frame, expected: $1) })
    else { throw Failure.failed("two-column layout or write-ahead journal") }
    // Test a real tear-off, a passive redraw (as after activating from Dock),
    // and explicit Stage re-entry. Never move any process except our fixture.
    let screen = NSScreen.screens.first!
    let other = screen.visibleFrame
    let area = CGRect(x:other.minX, y:screen.frame.height-other.maxY, width:other.width, height:other.height)
    var released: Bool?
    guard engine.detachWindow(b, to:area, completed:{ released = $0 }) else { throw Failure.failed("release not queued") }
    try await waitUntil("release B") { released != nil }
    let detached = try await read()
    guard released == true, engine.wasReturned(b), !engine.wasReturned(a), detached.count == 2,
          engine.tiledWindowIds == [before[0].id],
          WindowTilingEngine.matchesRestoredFrame(detached[1].frame, expected:before[1].frame),
          try journal.snapshot() == [a.id:pending[a.id]!] else { throw Failure.failed("lost a sibling or wrong release geometry") }
    finished = false
    engine.tileRealWindows(slots:[(a,rects[0]),(b,rects[1])], activeEntityId:b.id, activateTargetApp:false) { _,_ in finished = true }
    try await waitUntil("passive redraw") { finished }
    let redraw = try await read()
    guard redraw.count == 2, redraw[1].frame == detached[1].frame,
          engine.tiledWindowIds == [before[0].id] else { throw Failure.failed("passive redraw reclaimed B") }
    print("PASS released B to", detached[1].frame, "sibling unchanged, passive redraw excluded B")

    // No active journal now. Releasing an untiled icon must still work.
    let external = monitor.visibleFrame
    let externalArea = CGRect(x:external.minX, y:screen.frame.height-external.maxY, width:external.width, height:external.height)
    let bKey = StageWindowKey(pid:pid,window:before[1].id)
    engine.allowReborrow(b.id,key:bKey)
    released = nil
    guard engine.detachWindow(b, to:externalArea, completed:{ released = $0 }) else { throw Failure.failed("untiled release not queued") }
    try await waitUntil("untiled release") { released != nil }
    let moved = try await read()
    guard released == true, moved.count == 2, external.contains(moved[1].frame), engine.wasReturned(b),
          try journal.snapshot() == [a.id:pending[a.id]!] else { throw Failure.failed("untiled icon release") }
    print("PASS moved previously untiled B to", moved[1].frame)
    engine.allowReborrow(b.id,key:bKey)
    released = nil
    guard engine.detachWindow(b, to:area, completed:{ released = $0 }) else { throw Failure.failed("release to original screen") }
    try await waitUntil("return before reselect") { released != nil }
    guard released == true else { throw Failure.failed("release retry") }
    let reentry = try await read()
    guard reentry.count == 2, other.contains(reentry[1].frame) else { throw Failure.failed("wrong screen after second release") }
    // Restore the exact fixture origin before exercising the old recovery assertions.
    _ = try await read(6)
    engine.allowReborrow(b.id,key:bKey)
    finished = false
    engine.tileRealWindows(slots:[(a,rects[0]),(b,rects[1])], activeEntityId:b.id, activateTargetApp:false) { _,_ in finished = true }
    try await waitUntil("reselect B") { finished }
    try await Task.sleep(nanoseconds: 450_000_000)
    let selected = try await read()
    guard selected.count == 2, !engine.wasReturned(b), try journal.snapshot() == pending,
          WindowTilingEngine.matchesRestoredFrame(selected[1].frame, expected:rects[1]) else { throw Failure.failed("reselect B after release") }
    print("PASS explicit Stage selection rejoined B")
    // No yield between the two requests. A late detach must never win.
    released = nil
    guard engine.detachWindow(b, to:nil, completed:{ released = $0 }) else { throw Failure.failed("queued release") }
    engine.allowReborrow(b.id,key:bKey)
    finished = false
    engine.tileRealWindows(slots:[(a,rects[0]),(b,rects[1])], activeEntityId:b.id, activateTargetApp:false) { _,_ in finished = true }
    try await waitUntil("immediate reselect B") { finished }
    try await Task.sleep(nanoseconds: 450_000_000)
    let rapid = try await read()
    guard released == nil, rapid.count == 2, !engine.wasReturned(b), try journal.snapshot() == pending,
          WindowTilingEngine.matchesRestoredFrame(rapid[1].frame, expected:rects[1]) else { throw Failure.failed("late release won") }
    print("PASS immediate reselect superseded pending release")
    _ = try await read(4)
    try await Task.sleep(nanoseconds: 650_000_000)
    guard try await read().map(\.id) == [before[0].id] else { throw Failure.failed("fixture did not minimize B") }
    engine.checkBorrowedWindows(visible: [before[0].id])
    try await waitUntil("minimize without a layout request") { engine.wasReturned(b) && !engine.wasReturned(a) }
    finished = false
    engine.tileRealWindows(slots: [(a, rects[0]), (b, rects[1])], activeEntityId: a.id, activateTargetApp: false) { _, _ in finished = true }
    try await waitUntil("passive retile") { finished }
    try await Task.sleep(nanoseconds: 450_000_000)
    guard try await read().map(\.id) == [before[0].id], try journal.snapshot() == pending else {
      throw Failure.failed("passive retile reopened minimized B or lost its original")
    }
    guard engine.wasReturned(b), !engine.wasReturned(a), engine.tiledWindowIds == [before[0].id] else { throw Failure.failed("B still occupies a column") }
    print("PASS minimized B stayed minimized through passive retile")
    engine.allowReborrow(b.id)
    finished = false
    engine.tileRealWindows(slots: [(a, rects[0]), (b, rects[1])], activeEntityId: b.id, activateTargetApp: false) { _, _ in finished = true }
    try await waitUntil("explicit reselect") { finished }
    try await Task.sleep(nanoseconds: 550_000_000)
    guard try await read().count == 2, try journal.snapshot() == pending else { throw Failure.failed("explicit reselect missed B") }
    print("PASS reselected B without replacing the original")
    _ = try await read(1)
    var refused = false
    guard engine.returnSingleWindow(entityId: b.id, onFailure: { refused = true }) else { throw Failure.failed("B unavailable") }
    try await waitUntil("return callback") { refused || engine.activeJournalCount < 2 }
    let blocked = try await read()
    guard blocked.count == 2, blocked[1].frame.size != before[1].frame.size else {
      throw Failure.failed("fixture allowed resize despite requested refusal")
    }
    guard refused, try journal.snapshot() == pending else { throw Failure.failed("refusal lost original") }
    print("PASS refused resize retained both originals")
    _ = try await read(2)
    guard engine.returnSingleWindow(entityId: a.id) else { throw Failure.failed("A unavailable") }
    try await waitUntil("A return") { engine.activeJournalCount == 1 }
    let partial = try await read()
    guard partial.count == 2, WindowTilingEngine.matchesRestoredFrame(partial[0].frame, expected: before[0].frame),
          try journal.snapshot() == [b.id: pending[b.id]!] else { throw Failure.failed("partial return") }
    let alone = try await read(3)
    history.observe([])
    guard alone.count == 1, merge(alone, history).first?.id == b.id,
          engine.returnSingleWindow(entityId: b.id) else { throw Failure.failed("B identity after closing A") }
    try await waitUntil("B retry") { engine.activeJournalCount == 0 }
    let final = try await read()
    guard final.count == 1, final[0].id == before[1].id,
          WindowTilingEngine.matchesRestoredFrame(final[0].frame, expected: before[1].frame),
          try journal.snapshot().isEmpty, !engine.returnSingleWindow(entityId: b.id)
    else { throw Failure.failed("B recovery or duplicate return") }
    print("PASS A restored and closed, B identity stable, retry verified", final[0].frame, "pending 0")
    engine.allowReborrow(b.id)
    finished = false
    engine.tileRealWindows(slots: [(b, slot)], activeEntityId: b.id, activateTargetApp: false) { _, _ in finished = true }
    try await waitUntil("single window") { finished }
    try await Task.sleep(nanoseconds: 1_000_000_000)
    let single = try await read()
    print("single", single.map(\.frame), "goal", slot, "count", engine.activeJournalCount, engine.lastTileTimingReport)
    guard single.count == 1, WindowTilingEngine.matchesRestoredFrame(single[0].frame, expected: slot), engine.activeJournalCount == 1 else { throw Failure.failed("single-column fit") }
    var lost = Set<String>()
    engine.onStageWindowsChanged = { lost.formUnion($0) }
    _ = try await read(5)
    try await waitUntil("closed B journal") {
      engine.checkBorrowedWindows(visible: [])
      return engine.activeJournalCount == 0 && (try? journal.snapshot().isEmpty) == true
    }
    guard lost == [b.id], engine.tiledWindowIds.isEmpty, child.isRunning else { throw Failure.failed("window closure without app exit") }
    print("PASS single-column fit and close while process remains running")
  }

  static func run() async -> Bool {
    do { try await verify(); return true }
    catch { print("FAIL native windows", error); return false }
  }
}
#endif
