import Cocoa
import SwiftUI

@MainActor
enum DeliveryProperties {
  static func run() {
    PBT.forAll("PROP-DELIVERY-03", "The native window, PID and focused editor must still match on every key",
      adversarialSeeds: Array(0..<128), generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      let target = DeliveryFocus(pid: 712, window: 31)
      let accepted = target.matches(frontPid: n & 1 == 0 ? 712 : -1, sameBundle: n & 2 == 0,
        owner: n & 4 == 0 ? 712 : 713, focusedWindow: n & 8 == 0 ? 31 : 32,
        editorWindow: n & 16 == 0 ? 31 : nil, sameEditor: n & 32 == 0)
      guard accepted == (n % 64 < 3) else { return "wrong focus accepted or exact match refused" }
      for wid in [0, -1, Int.max] {
        if DeliveryFocus(pid: 712, window: wid).matches(frontPid: 712, sameBundle: true, owner: 712,
          focusedWindow: wid, editorWindow: wid, sameEditor: true) { return "unusable native window ID accepted" }
      }
      return nil
    }
    snapshot()
    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }
    PBT.forAll("PROP-DELIVERY-08", "Real named pasteboard restores empty or original contents unless a newer copy wins",
      iterations: 24, adversarialSeeds: Array(0..<8), generate: { $0.nextInt(in: 0...65535) }, shrink: PBTShrink.int) { n in
      let board = DirectInputInjector.Board(pb)
      pb.clearContents()
      let original = n & 1 == 0 ? nil : "原稿😀-\(n)"
      if let original, !pb.setString(original, forType: .string) { return "could not seed named pasteboard" }
      guard board.replace(.text("first"), shelf: nil) == nil, pb.string(forType: .string) == "first",
            board.lease.expected == pb.changeCount else { return "Mac pasteboard revision differed from expected" }
      if n & 2 != 0, board.replace(.text("second"), shelf: nil) != nil { return "second replacement failed" }
      if n & 4 != 0 {
        pb.clearContents()
        if !pb.setString("newer", forType: .string) { return "could not simulate a new copy" }
      }
      board.restore()
      let count = pb.changeCount
      board.restore()
      return pb.changeCount == count && pb.string(forType: .string) == (n & 4 != 0 ? "newer" : original)
        ? nil : "unexpected named pasteboard overwrite or lost contents"
    }
    clipboardTraces()
    coordinator()
    shelf()
  }

  private static func snapshot() {
    let limit = Data(count: 16 * 1024 * 1024)
    PBT.forAll("PROP-DELIVERY-04", "Capture is all-or-nothing at 32 items, 16 formats and 16 MiB",
      adversarialSeeds: Array(0..<12), generate: { $0.nextInt(in: 0...10000) }, shrink: PBTShrink.int) { n in
      let mode = n % 12
      let count = mode == 0 ? 0 : (mode == 1 ? 33 : (mode == 2 ? 32 : 1))
      let formats = mode == 3 ? 17 : (mode == 4 ? 16 : (mode == 5 ? 0 : 2))
      var changed = false
      let result = DeliverySnapshot.capture(mode == 6 ? nil : Array(0..<count), unchanged: { !changed },
        types: { _ in (0..<formats).map(String.init) }, read: { item, format -> Data? in
          if mode == 7, format == "1" { return nil }
          if mode == 8, format == "1" { changed = true }
          if mode == 9 || mode == 10 {
            if format == "0" { return limit }
            if mode == 9 { return Data() }
          }
          return Data([UInt8(item)])
        })
      if [1, 3, 5, 6, 7, 8, 10].contains(mode) { return result == nil ? nil : "incomplete snapshot admitted" }
      guard let result, result.count == count, result.allSatisfy({ $0.count == formats }) else { return "lost item or type" }
      if mode == 9 { return result.first?.first?.1 == limit ? nil : "rejected exact 16 MiB" }
      for (index, pairs) in result.enumerated() {
        for (format, pair) in pairs.enumerated() where pair.0 != String(format) || pair.1 != Data([UInt8(index)]) {
          return "format ordering or bytes changed"
        }
      }
      return nil
    }
  }

  private static func clipboardTraces() {
    PBT.forAll("PROP-DELIVERY-05", "Consecutive replacements restore only the last user copy and refuse unsafe snapshots",
      adversarialSeeds: [[0,0,1,2], [3,0,1], [4,1], [5,1], [6,1], [7,1], [8,1], [9,0,1]],
      generate: { $0.actionSequence(length: 1...50) { $0.nextInt(in: 0...9) } },
      shrink: { PBTShrink.array($0, itemShrink: PBTShrink.int) }) { actions in
      var lease = DeliveryClipboard<String>()
      var revision = 0, board = "", user = ""
      func copy() { revision += 1; user = "user-\(revision)"; board = user }
      func restore() -> Bool {
        if let saved = lease.release(current: revision) { board = saved; revision += 1 }
        return board == user
      }
      for step in actions {
        if step == 1 { if !restore() { return "restored an old or injected value" }; continue }
        if step == 2 { copy(); continue }
        if step == 9 { revision += 1; board = ""; user = ""; continue }
        if step == 3 || step == 4 { copy() }
        var clears = 0, writes = 0
        let result = lease.replace(current: { revision }, snapshot: { _ in
          if step == 4 { copy() }
          return step == 3 ? nil : board
        }, clear: {
          clears += 1; revision += 1; board = ""
          let ours = revision
          if step == 5 { copy() }
          return ours
        }, write: {
          writes += 1
          if step == 6 { return false }
          board = "payload-\(revision)"
          if step == 7 { copy() }
          return true
        })
        if step == 3 || step == 4 {
          if clears != 0 || writes != 0 || result != .unsafeClipboard { return "unsafe capture changed clipboard" }
        } else if [5,6,7].contains(step) {
          if result != .interrupted || (step == 5 && writes != 0) { return "unsafe write allowed dispatch" }
        } else if result != nil { return "safe copy failed" }
      }
      return restore() ? nil : "deferred restoration clobbered a newer user copy"
    }
  }

  private static func coordinator() {
    PBT.forAll("PROP-DELIVERY-06", "Cancelled attempts cannot complete a retry or lose edited drafts",
      adversarialSeeds: [0,1,2,3], generate: { $0.nextInt(in: 0...10000) }, shrink: PBTShrink.int) { n in
      let owner = DeliveryCoordinator()
      var entity = StageEntity(id: "a", baseId: "a", pid: 900, name: "", kind: .desktopApp, bundleId: "app",
        appPath: nil, cliCommand: nil, cwd: nil, modeLabel: "", windowId: n + 1, windowTitle: "",
        windowBounds: nil, windowBadge: nil, windowCount: 2, isActive: true, lastActiveAt: 0, isRunning: true,
        isStreaming: false, unreadCount: 0, summary: "", activeSubId: "")
      let target = DeliveryCoordinator.Target(entity)
      let draft = owner.draft(target), note = owner.draft(target, attachment: "image")
      draft.wrappedValue = "test"; note.wrappedValue = "caption"
      guard let old = owner.begin(target), owner.begin(target) == nil else { return "duplicate submission" }
      var cancellations = 0
      old.onCancel = { cancellations += 1 }
      draft.wrappedValue = "edited \(n)"
      owner.cancelAll(); owner.cancelAll()
      guard let retry = owner.begin(target), !owner.finish(old), owner.owns(retry), owner.finish(retry),
            !owner.finish(retry), cancellations == 1 else { return "stale callback consumed current attempt" }
      if n % 2 == 0 { entity.windowId = n + 2 } else { entity.activeSubId = "other" }
      if !owner.draft(.init(entity)).wrappedValue.isEmpty { return "cross-target draft leak" }
      return draft.wrappedValue == "edited \(n)" && note.wrappedValue == "caption" ? nil : "draft was lost"
    }
    PBT.forAll("PROP-DELIVERY-07", "Posted shortcuts, paste-only, authorization failure and partial delivery remain distinct",
      adversarialSeeds: Array(0..<8), generate: { $0.nextInt(in: 0...10000) }, shrink: PBTShrink.int) { n in
      let phases: [DeliveryPhase] = [.notStarted, .needsAuthorization, .unsafeClipboard, .interrupted, .pastePosted,
                                    .interruptedAfterPaste, .shortcutPosted, .noteInterrupted]
      let phase = phases[n % phases.count]
      let message = MissionStore.deliveryNotice(phase, target: "demo")
      guard phase.legacyResult.ok == [4,6].contains(n % 8), phase.legacyResult.needsAuth == (n % 8 == 1),
            !message.contains("已送达"), !message.contains("已复制"), phase.rawValue != "final" else {
        return "status implied receipt or masked an interrupted delivery"
      }
      if phase == .interruptedAfterPaste && !message.contains("未触发") { return "missing partial dispatch warning" }
      return nil
    }
  }

  private static func shelf() {
    PBT.forAll("PROP-SHELF-01", "Eviction, clear or stop invalidates only the corresponding capture tickets",
      adversarialSeeds: [0,1,2], generate: { $0.nextInt(in: 0...10000) }, shrink: PBTShrink.int) { n in
      var jobs = ShelfJobs()
      let old = jobs.begin("capture"), thumbnail = jobs.begin("pinned")
      if n % 3 == 0 { jobs.cancel("capture") }
      if n % 3 == 1 { jobs.cancelAll() }
      let retry = jobs.begin("capture")
      guard !jobs.finish("capture", old), jobs.finish("capture", retry), !jobs.finish("capture", retry),
            jobs.finish("pinned", thumbnail) == (n % 3 != 1) else { return "stale completion or lost active job" }
      return nil
    }
    #if MACSTAGE_TESTING
    let shelf = ClipboardShelfService()
    PBT.forAll("PROP-SHELF-02", "Pinning at capacity keeps the new pin and clearing history keeps all pins",
      adversarialSeeds: [0,23], generate: { $0.nextInt(in: 0...23) }, shrink: PBTShrink.int) { n in
      shelf.items = (0..<88).map { i in ShelfEntry(id: String(i), timestamp: "", kind: .text, title: "stub", subtitle: "", isPinned: i < 64) }
      let id = String(64 + n)
      shelf.togglePin(id)
      guard shelf.pinnedItems.count == 64, shelf.historyItems.count == 23, shelf.pinnedItems.first?.id == id else {
        return "new pin evicted itself or exceeded limits"
      }
      let pinned = shelf.pinnedItems
      shelf.clearHistory()
      return shelf.items == pinned ? nil : "history clear damaged pins"
    }
    #endif
  }
}
