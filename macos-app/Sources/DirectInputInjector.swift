import ApplicationServices
import Cocoa
enum SendKeyStyle: String, Codable, CaseIterable {
  case enter, cmdEnter, pasteOnly
  var shortLabel: String { self == .enter ? "⏎ 发送" : (self == .cmdEnter ? "⌘⏎ 发送" : "仅填入") }
  var next: SendKeyStyle { self == .enter ? .cmdEnter : (self == .cmdEnter ? .pasteOnly : .enter) }
}
// A nil capture means some content would be lost. An empty array is a verified empty board.
struct DeliverySnapshot {
  static let maxBytes = 16 * 1024 * 1024

  static func capture<Item>(_ items: [Item]?, unchanged: () -> Bool,
                            types: (Item) -> [String], read: (Item, String) -> Data?) -> [[(String, Data)]]? {
    guard let items, items.count <= 32, unchanged() else { return nil }
    var remaining = maxBytes, result: [[(String, Data)]] = []
    for item in items {
      let formats = types(item)
      guard !formats.isEmpty, formats.count <= 16 else { return nil }
      var pairs: [(String, Data)] = []
      for format in formats {
        guard unchanged(), let data = read(item, format), data.count <= remaining else { return nil }
        remaining -= data.count
        pairs.append((format, data))
      }
      result.append(pairs)
    }
    return unchanged() ? result : nil
  }
}

struct DeliveryFocus {
  let pid: pid_t
  let window: Int

  func matches(frontPid: pid_t?, sameBundle: Bool, owner: pid_t?, focusedWindow: Int?,
               editorWindow: Int?, sameEditor: Bool) -> Bool {
    pid > 0 && window > 0 && CGWindowID(exactly: window) != nil &&
      (frontPid == pid || (frontPid == -1 && sameBundle)) &&
      owner == pid && focusedWindow == window && editorWindow == window && sameEditor
  }
}

// The change count returned by clearContents identifies our write, even if another app
// copies while writeObjects is in progress. Never adopt an observed later count as ours.
struct DeliveryClipboard<Snapshot> {
  private(set) var original: Snapshot?
  private(set) var expected: Int?

  mutating func replace(current: () -> Int, snapshot: (Int) -> Snapshot?, clear: () -> Int,
                        write: () -> Bool) -> DeliveryPhase? {
    let before = current()
    if expected != before { original = nil; expected = nil }
    guard let saved = original ?? snapshot(before), current() == before else { return .unsafeClipboard }
    original = saved
    let count = clear()
    expected = count
    guard current() == count, write(), current() == count else { return .interrupted }
    return nil
  }

  mutating func release(current: Int) -> Snapshot? {
    defer { expected = nil; original = nil }
    return current == expected ? original : nil
  }
}

@MainActor
enum DirectInputInjector {
  private static var isInjecting = false, waiters: [CheckedContinuation<Void, Never>] = []
  private static func withSerial<T>(_ body: () async -> T) async -> T {
    if isInjecting { await withCheckedContinuation { waiters.append($0) } }
    isInjecting = true; defer { if waiters.isEmpty { isInjecting = false } else { waiters.removeFirst().resume() } }
    return await body()
  }
  nonisolated static func shouldRestorePasteboard(currentChangeCount: Int, expectedChangeCount: Int, snapshotIsEmpty: Bool) -> Bool { !snapshotIsEmpty && currentChangeCount == expectedChangeCount }
  nonisolated static func mayPostKey(wrotePayload: Bool, expected: Int, observed: Int, front: Bool, cancelled: Bool) -> Bool {
    wrotePayload && expected == observed && front && !cancelled
  }

  static func isAccessibilityTrusted(prompt: Bool = false) -> Bool { prompt ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) : AXIsProcessTrusted() }
  static func openAccessibilitySettings() { if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(u) } }
  static func resetAndPromptAccessibility() {
    Task.detached(priority: .utility) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil"); p.arguments = ["reset", "Accessibility", BundleID.macStage]; try? p.run(); p.waitUntilExit(); await MainActor.run { _ = isAccessibilityTrusted(prompt: true); openAccessibilitySettings() } }
  }
  nonisolated static func resolveTargetPid(bundleId: String, pid: Int? = nil, windowId: Int? = nil, runningByPid: (pid_t) -> Bool, pidForBundle: (String) -> pid_t?, pidForWindow: (Int) -> pid_t?) -> pid_t? {
    if let pid, let p = pid_t(exactly: pid), p > 0, runningByPid(p) { return p }
    let t = bundleId.trimmingCharacters(in: .whitespacesAndNewlines), l = t.lowercased()
    if l.hasPrefix("unknown."), let p = pid_t(t.dropFirst(8)), p > 0, runningByPid(p) { return p }
    if let wid = windowId, wid > 0, let p = pidForWindow(wid), p > 0, runningByPid(p) { return p }
    if !t.isEmpty && !l.hasPrefix("unknown."), let p = pidForBundle(t), p > 0, runningByPid(p) { return p }; return nil
  }
  static func injectAndSend(text: String, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true, pid: Int? = nil, windowId: Int? = nil) async -> (ok: Bool, needsAuth: Bool) {
    await deliver(.text(text), bundleId: bundleId, keyStyle: keyStyle, shelf: shelf, title: windowTitle, bounds: windowBounds, returnFocus: returnFocusToMacStage, elevate: elevateMacStage, pid: pid, windowId: windowId).legacyResult
  }
  static func sendImage(_ image: NSImage, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true, pid: Int? = nil, windowId: Int? = nil) async -> (ok: Bool, needsAuth: Bool) {
    await deliver(.image(image), bundleId: bundleId, keyStyle: keyStyle, shelf: shelf, title: windowTitle, bounds: windowBounds, returnFocus: returnFocusToMacStage, elevate: elevateMacStage, pid: pid, windowId: windowId).legacyResult
  }
  static func sendFileURL(_ fileURL: URL, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true, pid: Int? = nil, windowId: Int? = nil) async -> (ok: Bool, needsAuth: Bool) {
    await deliver(.file(fileURL), bundleId: bundleId, keyStyle: keyStyle, shelf: shelf, title: windowTitle, bounds: windowBounds, returnFocus: returnFocusToMacStage, elevate: elevateMacStage, pid: pid, windowId: windowId).legacyResult
  }
  enum Payload {
    case text(String), image(NSImage), file(URL)
    func write(to pb: NSPasteboard) -> Bool {
      switch self {
      case let .text(text): return pb.writeObjects([text as NSString])
      case let .image(image): return pb.writeObjects([image])
      case let .file(url): return pb.writeObjects([url as NSURL])
      }
    }
  }

  @MainActor final class Board {
    private let pb: NSPasteboard
    init(_ pb: NSPasteboard) { self.pb = pb }
    var lease = DeliveryClipboard<[NSPasteboardItem]>()
    weak var shelf: ClipboardShelfService?
    var restoreTask: Task<Void, Never>?

    func replace(_ payload: Payload, shelf: ClipboardShelfService?) -> DeliveryPhase? {
      restoreTask?.cancel(); restoreTask = nil
      self.shelf = shelf
      let error = lease.replace(current: { pb.changeCount }, snapshot: { before in
        guard let data = DeliverySnapshot.capture(pb.pasteboardItems, unchanged: { pb.changeCount == before },
          types: { $0.types.map(\.rawValue) }, read: { $0.data(forType: .init($1)) }) else { return nil }
        var restored: [NSPasteboardItem] = []
        for pairs in data {
          let item = NSPasteboardItem()
          for (type, value) in pairs where !item.setData(value, forType: .init(type)) { return nil }
          restored.append(item)
        }
        return restored
      }, clear: { pb.clearContents() }, write: { payload.write(to: pb) })
      if let count = lease.expected { shelf?.markInternalClipboardWrite(expected: count) }
      return error
    }

    func scheduleRestore() {
      guard lease.expected != nil else { return }
      restoreTask?.cancel()
      restoreTask = Task { @MainActor [weak self] in
        try? await Task.sleep(nanoseconds: 450_000_000)
        guard !Task.isCancelled else { return }
        self?.restore()
      }
    }

    func restore() {
      restoreTask?.cancel(); restoreTask = nil
      guard let expected = lease.expected else { return }
      guard let items = lease.release(current: pb.changeCount), pb.changeCount == expected else { return }
      let count = pb.clearContents()
      guard pb.changeCount == count else { return }
      if !items.isEmpty && !pb.writeObjects(items) {
        NSLog("Stage: pasteboard restore failed")
      }
      shelf?.markInternalClipboardWrite(expected: count)
    }
  }
  private static let board = Board(.general)
  static func restorePendingClipboard() { board.restore() }

  static func deliver(_ payload: Payload, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService?,
                      title: String?, bounds: WindowBounds?, returnFocus: Bool, elevate: Bool,
                      pid explicitPid: Int?, windowId: Int?, note: String = "",
                      isCurrent: () -> Bool = { true },
                      progress: (DeliveryPhase) -> Void = { _ in }) async -> DeliveryPhase {
    await withSerial {
      guard !Task.isCancelled, isCurrent(), let windowId, windowId > 0, CGWindowID(exactly: windowId) != nil else { return .notStarted }
      guard isAccessibilityTrusted() else { return .needsAuthorization }
      let resolved = resolveTargetPid(bundleId: bundleId, pid: explicitPid, windowId: windowId,
        runningByPid: { NSRunningApplication(processIdentifier: $0) != nil },
        pidForBundle: { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.processIdentifier },
        pidForWindow: { wid in CGWindowSnapshot.captureOnScreen(layerZeroOnly: false).first { $0.wid == CGWindowID(wid) && $0.pid > 0 }?.pid })
      guard let pid = resolved, explicitPid == nil || explicitPid == Int(pid),
            let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
            bundleId.isEmpty || bundleId == "unknown.\(pid)" || app.bundleIdentifier == bundleId,
            !AXWindowGateway.isPidCircuitOpen(pid) else { return .notStarted }

      let target = DeliveryFocus(pid: pid, window: windowId)
      @MainActor func valid() -> Bool { !Task.isCancelled && !app.isTerminated && isAccessibilityTrusted() && isCurrent() }
      let elevated = NSApp.windows.filter { elevate && $0.isVisible && !($0 is NSPanel) && !$0.styleMask.contains(.fullScreen) }.map { ($0, $0.level) }
      elevated.forEach { $0.0.level = .floating }
      defer { elevated.forEach { if $0.0.level == .floating { $0.0.level = $0.1 } } }
      NSApp.windows.filter { $0 is NSPanel && $0.isKeyWindow }.forEach { $0.makeFirstResponder(nil); $0.resignKey() }
      let rect = bounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
      let initial = await background { focusComposer(pid: pid, title: title, bounds: rect, wid: windowId, raise: true) }
      guard valid() else { return .interrupted }
      if !app.isActive { _ = app.activate() }
      try? await Task.sleep(nanoseconds: 90_000_000)
      guard valid() else { return .interrupted }
      var selected = initial
      if selected == nil {
        selected = await background { focusComposer(pid: pid, title: title, bounds: rect, wid: windowId, raise: false) }
      }
      guard let editor = selected, valid() else { return .interrupted }
      @MainActor func verified() async -> Bool {
        guard valid() else { return false }
        let evidence = await background { focusedEditor(pid: pid, expected: editor) }
        let front = NSWorkspace.shared.frontmostApplication
        return valid() && target.matches(frontPid: front?.processIdentifier,
          sameBundle: !bundleId.isEmpty && front?.bundleIdentifier == bundleId, owner: evidence?.owner,
          focusedWindow: evidence?.window, editorWindow: evidence?.editorWindow, sameEditor: evidence?.same == true)
      }
      @MainActor func post(_ key: CGKeyCode, _ flags: CGEventFlags, expected: Int) async -> Bool {
        let front = await verified()
        guard mayPostKey(wrotePayload: true, expected: expected, observed: NSPasteboard.general.changeCount,
                         front: front, cancelled: Task.isCancelled) else { return false }
        return postKey(key, flags: flags, pid: pid)
      }

      guard await verified() else { return .interrupted }
      defer { board.scheduleRestore() }
      var phase = DeliveryPhase.notStarted
      for part in (note.isEmpty ? [payload] : [payload, .text(note)]) {
        if phase.dispatched {
          try? await Task.sleep(nanoseconds: 450_000_000)
          guard await verified(), board.lease.expected == NSPasteboard.general.changeCount else { return .noteInterrupted }
        }
        if let error = board.replace(part, shelf: shelf) { return phase.dispatched ? .noteInterrupted : error }
        guard let count = board.lease.expected, await post(0x09, .maskCommand, expected: count) else {
          return phase.dispatched ? .noteInterrupted : .interrupted
        }
        phase = keyStyle == .pasteOnly ? .pastePosted : .interruptedAfterPaste
        progress(phase)
        if keyStyle != .pasteOnly {
          try? await Task.sleep(nanoseconds: 75_000_000)
          guard await post(0x24, keyStyle == .cmdEnter ? .maskCommand : [], expected: count) else { return phase }
          phase = .shortcutPosted
          progress(phase)
        }
      }
      try? await Task.sleep(nanoseconds: 90_000_000)
      if returnFocus, await verified() { NSApp.activate(ignoringOtherApps: true) }
      return phase
    }
  }

  private static func background<T: Sendable>(_ run: @escaping @Sendable () -> T) async -> T {
    let task = Task.detached(priority: .userInitiated, operation: run)
    return await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
  }

  private nonisolated static func axApp(_ pid: pid_t, _ sec: Float = 0.5) -> AXUIElement { let el = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(el, seconds: sec); return el }
  private struct Editor: @unchecked Sendable { let element: AXUIElement }
  private struct Evidence: Sendable {
    let owner: pid_t
    let window, editorWindow: Int
    let same: Bool
  }
  private nonisolated static func owner(_ element: AXUIElement) -> pid_t? {
    var pid: pid_t = 0
    return AXUIElementGetPid(element, &pid) == .success ? pid : nil
  }

  private nonisolated static func focusedEditor(pid: pid_t, expected: Editor) -> Evidence? {
    guard !Task.isCancelled, !AXWindowGateway.isPidCircuitOpen(pid) else { return nil }
    func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
      var value: CFTypeRef?
      guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &value) == .success,
            let item = AXWindowGateway.asAXElement(value) else { return nil }
      AXWindowGateway.applyTimeout(item, seconds: 0.3)
      return item
    }
    let app = axApp(pid, 0.3)
    guard let focused = element(app, kAXFocusedUIElementAttribute), owner(focused) == pid,
          let editorWindow = element(focused, kAXWindowAttribute), owner(editorWindow) == pid,
          let editorWid = AXWindowGateway.windowID(of: editorWindow),
          let window = element(app, kAXFocusedWindowAttribute), let owner = owner(window),
          let wid = AXWindowGateway.windowID(of: window) else { return nil }
    return Evidence(owner: owner, window: Int(wid), editorWindow: Int(editorWid), same: CFEqual(focused, expected.element))
  }
  private nonisolated static func focusComposer(pid: pid_t, title: String?, bounds: CGRect?, wid: Int, raise: Bool) -> Editor? {
    guard !Task.isCancelled, pid > 0, !AXWindowGateway.isPidCircuitOpen(pid) else { return nil }
    let appEl = axApp(pid), chrom = AXWindowGateway.supportsChromiumAXFlags(pid: pid)
    if raise && chrom { AXWindowGateway.setBool(appEl, attribute: "AXManualAccessibility" as CFString, value: true) }
    guard let win = AXWindowGateway.findWindow(pid: pid, windowTitle: title, boundsHint: bounds, windowId: wid),
          owner(win) == pid, AXWindowGateway.windowID(of: win).map(Int.init) == wid, !Task.isCancelled else { return nil }
    AXWindowGateway.applyTimeout(win, seconds: 0.5)
    if raise { _ = AXWindowGateway.performRaise(of: win, makeMain: true, focus: true) }
    let frame = AXWindowGateway.readFrame(of: win)
    if let editor = focusBestInput(in: win, bounds: frame) { return editor }
    guard chrom, !Task.isCancelled, !AXWindowGateway.isPidCircuitOpen(pid) else { return nil }
    return AXWindowGateway.withEnhancedUIEnabled(pid: pid) { focusBestInput(in: win, bounds: frame) }
  }
  private nonisolated static func focusBestInput(in root: AXUIElement, bounds: CGRect?) -> Editor? {
    let rect = bounds ?? CGRect(x: 0, y: 0, width: 1000, height: 700); var best: (el: AXUIElement, score: Double)?, cands = 0
    AXWindowGateway.walkTree(of: root, maxNodes: 1500, maxDepth: 32, budgetSeconds: 0.45) { el, role, _ in
      guard !Task.isCancelled, cands < 24 else { return false }; let isArea = role == (kAXTextAreaRole as String)
      if (isArea || role == (kAXTextFieldRole as String) || AXWindowGateway.bool(of: el, attribute: "AXEditable" as CFString) == true), let f = AXWindowGateway.readFrame(of: el), f.width >= 110, f.height >= 16 {
        let yRatio = Double(f.midY - rect.minY) / Double(max(1.0, rect.height))
        let s = yRatio * 100.0 + Double(min(f.width, 600.0)) * 0.08 + (isArea ? 15.0 : 0.0)
        cands += 1; if best == nil || s > best!.score { best = (el, s) }; if isArea && s > 110 { return false }
      }
      return true
    }
    guard let best, !Task.isCancelled else { return nil }
    AXWindowGateway.applyTimeout(best.el, seconds: 0.35)
    AXWindowGateway.setBool(best.el, attribute: kAXFocusedAttribute as CFString, value: true)
    return Editor(element: best.el)
  }
  private static func postKey(_ key: CGKeyCode, flags: CGEventFlags, pid: pid_t) -> Bool {
    guard let src = CGEventSource(stateID: .hidSystemState), let dn = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true), let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false) else { return false }
    dn.flags = flags; up.flags = flags; dn.postToPid(pid); up.postToPid(pid)
    return true
  }
}
