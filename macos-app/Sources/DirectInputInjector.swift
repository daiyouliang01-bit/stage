import ApplicationServices
import Cocoa
enum SendKeyStyle: String, Codable, CaseIterable {
  case enter, cmdEnter, pasteOnly
  var shortLabel: String { self == .enter ? "⏎ 发送" : (self == .cmdEnter ? "⌘⏎ 发送" : "仅填入") }
  var next: SendKeyStyle { self == .enter ? .cmdEnter : (self == .cmdEnter ? .pasteOnly : .enter) }
}
@MainActor
enum DirectInputInjector {
  private static var isInjecting = false, waiters: [CheckedContinuation<Void, Never>] = []
  private static var pendingRestoreSnapshot: [[(String, Data)]] = [], pendingRestoreExpectedChangeCount: Int? = nil, pendingRestoreTask: Task<Void, Never>? = nil
  private static let maxPasteboardSnapshotBytes = 16 * 1024 * 1024
  private static func withSerial<T>(_ body: () async -> T) async -> T {
    if isInjecting { await withCheckedContinuation { waiters.append($0) } }
    isInjecting = true; defer { if waiters.isEmpty { isInjecting = false } else { waiters.removeFirst().resume() } }
    return await body()
  }
  nonisolated static func shouldRestorePasteboard(currentChangeCount: Int, expectedChangeCount: Int, snapshotIsEmpty: Bool) -> Bool { !snapshotIsEmpty && currentChangeCount == expectedChangeCount }
  static func isAccessibilityTrusted(prompt: Bool = false) -> Bool { prompt ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) : AXIsProcessTrusted() }
  static func openAccessibilitySettings() { if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(u) } }
  static func resetAndPromptAccessibility() {
    Task.detached(priority: .utility) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil"); p.arguments = ["reset", "Accessibility", BundleID.macStage]; try? p.run(); p.waitUntilExit(); await MainActor.run { _ = isAccessibilityTrusted(prompt: true); openAccessibilitySettings() } }
  }
  nonisolated static func resolveTargetPid(bundleId: String, pid: Int? = nil, windowId: Int? = nil, runningByPid: (pid_t) -> Bool, pidForBundle: (String) -> pid_t?, pidForWindow: (Int) -> pid_t?) -> pid_t? {
    if let pid, pid > 0, runningByPid(pid_t(pid)) { return pid_t(pid) }
    let t = bundleId.trimmingCharacters(in: .whitespacesAndNewlines), l = t.lowercased()
    if l.hasPrefix("unknown."), let p = pid_t(t.dropFirst(8)), p > 0, runningByPid(p) { return p }
    if let wid = windowId, wid > 0, let p = pidForWindow(wid), p > 0, runningByPid(p) { return p }
    if !t.isEmpty && !l.hasPrefix("unknown."), let p = pidForBundle(t), p > 0, runningByPid(p) { return p }; return nil
  }
  static func injectAndSend(text: String, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true, pid: Int? = nil, windowId: Int? = nil) async -> (ok: Bool, needsAuth: Bool) { await send(bundleId, keyStyle, shelf, windowTitle, windowBounds, returnFocusToMacStage, elevateMacStage, pid, windowId) { $0.setString(text, forType: .string) } }
  static func sendImage(_ image: NSImage, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true, pid: Int? = nil, windowId: Int? = nil) async -> (ok: Bool, needsAuth: Bool) { await send(bundleId, keyStyle, shelf, windowTitle, windowBounds, returnFocusToMacStage, elevateMacStage, pid, windowId) { $0.writeObjects([image]) } }
  static func sendFileURL(_ fileURL: URL, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true, pid: Int? = nil, windowId: Int? = nil) async -> (ok: Bool, needsAuth: Bool) { await send(bundleId, keyStyle, shelf, windowTitle, windowBounds, returnFocusToMacStage, elevateMacStage, pid, windowId) { $0.writeObjects([fileURL as NSURL]) } }
  private static func send(_ bundleId: String, _ keyStyle: SendKeyStyle, _ shelf: ClipboardShelfService?, _ title: String?, _ bounds: WindowBounds?, _ returnFocus: Bool, _ elevate: Bool, _ explicitPid: Int?, _ windowId: Int?, write: (NSPasteboard) -> Void) async -> (ok: Bool, needsAuth: Bool) {
    await withSerial {
      guard isAccessibilityTrusted(prompt: false) else { _ = isAccessibilityTrusted(prompt: true); openAccessibilitySettings(); return (false, true) }
      let resolved = Self.resolveTargetPid(bundleId: bundleId, pid: explicitPid, windowId: windowId, runningByPid: { NSRunningApplication(processIdentifier: $0) != nil }, pidForBundle: { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.processIdentifier }, pidForWindow: { wid in CGWindowSnapshot.captureOnScreen(layerZeroOnly: false).first { $0.wid == CGWindowID(wid) && $0.pid > 0 }?.pid })
      guard let pid = resolved, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
        if !bundleId.isEmpty && !bundleId.lowercased().hasPrefix("unknown."), let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) { _ = try? await NSWorkspace.shared.openApplication(at: u, configuration: .init()) }
        return (false, false)
      }
      guard !AXWindowGateway.isPidCircuitOpen(pid) else { return (false, false) }

      // Snapshot user pasteboard strictly on @MainActor & preserve earliest real user clipboard across back-to-back sends.
      let pb = NSPasteboard.general
      let snap: [[(String, Data)]]
      if !pendingRestoreSnapshot.isEmpty, let expected = pendingRestoreExpectedChangeCount, pb.changeCount == expected {
        snap = pendingRestoreSnapshot
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil
      } else {
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil
        pendingRestoreSnapshot = []
        pendingRestoreExpectedChangeCount = nil
        let pre = pb.changeCount
        let captured = Self.snapshotPasteboardOnMain(pb, expected: pre)
        snap = pb.changeCount == pre ? captured : Self.snapshotPasteboardOnMain(pb, expected: pb.changeCount)
      }
      pb.clearContents(); write(pb); let exp = pb.changeCount; shelf?.markInternalClipboardWrite()
      if !snap.isEmpty {
        pendingRestoreSnapshot = snap
        pendingRestoreExpectedChangeCount = exp
      }
      defer {
        if !snap.isEmpty {
          pendingRestoreTask?.cancel()
          pendingRestoreTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled else { return }
            let restoreSnap = pendingRestoreSnapshot
            let expectedCC = pendingRestoreExpectedChangeCount ?? exp
            pendingRestoreTask = nil
            pendingRestoreSnapshot = []
            pendingRestoreExpectedChangeCount = nil
            guard shouldRestorePasteboard(currentChangeCount: pb.changeCount, expectedChangeCount: expectedCC, snapshotIsEmpty: restoreSnap.isEmpty) else { return }
            pb.clearContents()
            let its = restoreSnap.map { ps -> NSPasteboardItem in let it = NSPasteboardItem(); ps.forEach { it.setData($0.1, forType: .init($0.0)) }; return it }
            if !its.isEmpty { pb.writeObjects(its); shelf?.markInternalClipboardWrite() }
          }
        }
      }

      let elevated = NSApp.windows.filter { elevate && $0.isVisible && !($0 is NSPanel) && !$0.styleMask.contains(.fullScreen) }.map { ($0, $0.level) }
      elevated.forEach { $0.0.level = .floating }
      defer { elevated.forEach { if $0.0.level == .floating { $0.0.level = $0.1 } } }
      NSApp.windows.filter { $0 is NSPanel && $0.isKeyWindow }.forEach { $0.makeFirstResponder(nil); $0.resignKey() }
      let rect = bounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
      let preFocused = await Task.detached(priority: .userInitiated) { Self.focusComposer(pid: pid, title: title, bounds: rect, wid: windowId, raise: true) }.value
      guard !app.isTerminated else { return (false, false) }
      await activateApp(app, pid: pid); try? await Task.sleep(nanoseconds: 90_000_000)
      guard !app.isTerminated else { return (false, false) }
      await Task.detached(priority: .userInitiated) { if !Self.hasEditableFocus(pid: pid) && !preFocused { _ = Self.focusComposer(pid: pid, title: title, bounds: rect, wid: windowId, raise: false) } }.value
      let isFront: () -> Bool = {
        guard !app.isTerminated else { return false }
        let f = NSWorkspace.shared.frontmostApplication, frontPid = f?.processIdentifier
        return frontPid == pid || (frontPid == -1 && !bundleId.isEmpty && f?.bundleIdentifier == bundleId)
      }
      guard isFront() else { return (false, false) }
      postKey(0x09, flags: .maskCommand)
      if keyStyle != .pasteOnly { try? await Task.sleep(nanoseconds: 75_000_000); guard isFront() else { return (false, false) }; postKey(0x24, flags: keyStyle == .cmdEnter ? .maskCommand : []) }
      try? await Task.sleep(nanoseconds: 90_000_000); if returnFocus { NSApp.activate(ignoringOtherApps: true) }
      return (true, false)
    }
  }
  private static func snapshotPasteboardOnMain(_ pb: NSPasteboard, expected: Int) -> [[(String, Data)]] {
    guard pb.changeCount == expected, let items = pb.pasteboardItems, items.count <= 32 else { return [] }
    var total = 0, out: [[(String, Data)]] = []
    for it in items {
      var pairs: [(String, Data)] = []
      for t in it.types.prefix(16) {
        guard pb.changeCount == expected else { return [] }
        guard let d = it.data(forType: t) else { continue }
        total += d.count
        if total > maxPasteboardSnapshotBytes { return [] }
        pairs.append((t.rawValue, d))
      }
      if !pairs.isEmpty { out.append(pairs) }
    }
    return out
  }
  private nonisolated static func axApp(_ pid: pid_t, _ sec: Float = 0.5) -> AXUIElement { let el = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(el, seconds: sec); return el }
  private static func activateApp(_ app: NSRunningApplication, pid: pid_t) async {
    let setFront: @Sendable () -> Void = { AXWindowGateway.setBool(Self.axApp(pid, 0.45), attribute: kAXFrontmostAttribute as CFString, value: true) }
    await Task.detached(priority: .userInitiated, operation: setFront).value; if app.isActive { return }
    let sameBundleCount = app.bundleIdentifier.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0).count } ?? 1
    if sameBundleCount <= 1, let u = app.bundleURL {
      let c = NSWorkspace.OpenConfiguration(); c.activates = true; c.addsToRecentItems = false
      _ = try? await NSWorkspace.shared.openApplication(at: u, configuration: c)
    } else {
      _ = app.activate()
    }
    await Task.detached(priority: .userInitiated, operation: setFront).value
    for _ in 0..<7 where !app.isActive && !app.isTerminated { try? await Task.sleep(nanoseconds: 45_000_000) }
  }
  private nonisolated static func hasEditableFocus(pid: pid_t) -> Bool {
    guard pid > 0, !AXWindowGateway.isPidCircuitOpen(pid) else { return false }
    var ref: CFTypeRef?; guard AXUIElementCopyAttributeValue(axApp(pid, 0.35), kAXFocusedUIElementAttribute as CFString, &ref) == .success, let el = AXWindowGateway.asAXElement(ref) else { return false }
    AXWindowGateway.applyTimeout(el, seconds: 0.3)
    let r = AXWindowGateway.string(of: el, attribute: kAXRoleAttribute as CFString) ?? ""; return r == (kAXTextAreaRole as String) || r == (kAXTextFieldRole as String) || AXWindowGateway.bool(of: el, attribute: "AXEditable" as CFString) == true
  }
  @discardableResult
  private nonisolated static func focusComposer(pid: pid_t, title: String?, bounds: CGRect?, wid: Int?, raise: Bool) -> Bool {
    guard pid > 0, !AXWindowGateway.isPidCircuitOpen(pid) else { return false }
    let appEl = axApp(pid), chrom = AXWindowGateway.supportsChromiumAXFlags(pid: pid)
    if raise && chrom { AXWindowGateway.setBool(appEl, attribute: "AXManualAccessibility" as CFString, value: true) }
    guard let win = AXWindowGateway.findWindow(pid: pid, windowTitle: title, boundsHint: bounds, windowId: wid) else { return false }
    AXWindowGateway.applyTimeout(win, seconds: 0.5)
    if raise { _ = AXWindowGateway.performRaise(of: win, makeMain: true, focus: true) }
    let frame = AXWindowGateway.readFrame(of: win)
    return focusBestInput(in: win, bounds: frame) || (chrom && !AXWindowGateway.isPidCircuitOpen(pid) && AXWindowGateway.withEnhancedUIEnabled(pid: pid) { focusBestInput(in: win, bounds: frame) })
  }
  @discardableResult
  private nonisolated static func focusBestInput(in root: AXUIElement, bounds: CGRect?) -> Bool {
    let rect = bounds ?? CGRect(x: 0, y: 0, width: 1000, height: 700); var best: (el: AXUIElement, score: Double)?, cands = 0
    AXWindowGateway.walkTree(of: root, maxNodes: 1500, maxDepth: 32, budgetSeconds: 0.45) { el, role, _ in
      guard cands < 24 else { return false }; let isArea = role == (kAXTextAreaRole as String)
      if (isArea || role == (kAXTextFieldRole as String) || AXWindowGateway.bool(of: el, attribute: "AXEditable" as CFString) == true), let f = AXWindowGateway.readFrame(of: el), f.width >= 110, f.height >= 16 {
        let yRatio = Double(f.midY - rect.minY) / Double(max(1.0, rect.height))
        let s = yRatio * 100.0 + Double(min(f.width, 600.0)) * 0.08 + (isArea ? 15.0 : 0.0)
        cands += 1; if best == nil || s > best!.score { best = (el, s) }; if isArea && s > 110 { return false }
      }
      return true
    }
    guard let best else { return false }; AXWindowGateway.applyTimeout(best.el, seconds: 0.35); AXWindowGateway.setBool(best.el, attribute: kAXFocusedAttribute as CFString, value: true); return true
  }
  private static func postKey(_ key: CGKeyCode, flags: CGEventFlags) {
    guard let src = CGEventSource(stateID: .hidSystemState), let dn = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true), let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false) else { return }
    dn.flags = flags; up.flags = flags; dn.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
  }
}
