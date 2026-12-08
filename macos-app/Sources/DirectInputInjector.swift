import ApplicationServices
import Cocoa
import Foundation

enum SendKeyStyle: String, Codable, CaseIterable {
  case enter, cmdEnter, pasteOnly
  var shortLabel: String { switch self { case .enter: "⏎ 发送"; case .cmdEnter: "⌘⏎ 发送"; case .pasteOnly: "仅填入" } }
  var next: SendKeyStyle { switch self { case .enter: .cmdEnter; case .cmdEnter: .pasteOnly; case .pasteOnly: .enter } }
}

@MainActor
enum DirectInputInjector {
  private static var isInjecting = false
  private static var transactionWaiters: [CheckedContinuation<Void, Never>] = []

  private static func withSerialTransaction<T>(_ body: () async -> T) async -> T {
    if isInjecting { await withCheckedContinuation { transactionWaiters.append($0) } }
    isInjecting = true
    defer { if transactionWaiters.isEmpty { isInjecting = false } else { transactionWaiters.removeFirst().resume() } }
    return await body()
  }

  /// BUG-024: Skip restoring pasteboard if external changeCount advanced.
  nonisolated static func shouldRestorePasteboard(currentChangeCount: Int, expectedChangeCount: Int, snapshotIsEmpty: Bool) -> Bool {
    !snapshotIsEmpty && currentChangeCount == expectedChangeCount
  }

  private nonisolated static func capturePasteboardSnapshotOffMain(expectedChangeCount: Int, maxTotalBytes: Int = 32 * 1024 * 1024) -> [[(String, Data)]] {
    let pb = NSPasteboard.general
    guard pb.changeCount == expectedChangeCount, let items = pb.pasteboardItems else { return [] }
    var total = 0, snapshot: [[(String, Data)]] = []
    for item in items {
      var pairs: [(String, Data)] = []
      for type in item.types {
        if let data = item.data(forType: type) {
          total += data.count
          if total > maxTotalBytes { return [] }
          pairs.append((type.rawValue, data))
        }
      }
      if !pairs.isEmpty { snapshot.append(pairs) }
    }
    return snapshot
  }

  private static func schedulePasteboardRestore(snapshot: [[(String, Data)]], expectedChangeCount: Int, shelf: ClipboardShelfService?) {
    guard !snapshot.isEmpty else { return }
    Task { @MainActor in
      try? await Task.sleep(nanoseconds: 450_000_000)
      let pb = NSPasteboard.general
      guard shouldRestorePasteboard(currentChangeCount: pb.changeCount, expectedChangeCount: expectedChangeCount, snapshotIsEmpty: snapshot.isEmpty) else { return }
      pb.clearContents()
      let items: [NSPasteboardItem] = snapshot.map { pairs in
        let item = NSPasteboardItem()
        for (raw, d) in pairs { item.setData(d, forType: NSPasteboard.PasteboardType(raw)) }
        return item
      }
      if !items.isEmpty { pb.writeObjects(items); shelf?.markInternalClipboardWrite() }
    }
  }

  static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
    prompt ? AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) : AXIsProcessTrusted()
  }
  static func openAccessibilitySettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
  }
  static func resetAndPromptAccessibility() {
    Task.detached(priority: .utility) {
      let proc = Process(); proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil"); proc.arguments = ["reset", "Accessibility", BundleID.macStage]
      try? proc.run(); proc.waitUntilExit()
      await MainActor.run { _ = isAccessibilityTrusted(prompt: true); openAccessibilitySettings() }
    }
  }
  static func injectAndSend(text: String, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true) async -> (ok: Bool, needsAuth: Bool) {
    await performSend(bundleId: bundleId, keyStyle: keyStyle, shelf: shelf, windowTitle: windowTitle, windowBounds: windowBounds, returnFocusToMacStage: returnFocusToMacStage, elevateMacStage: elevateMacStage) { $0.setString(text, forType: .string) }
  }
  static func sendImage(_ image: NSImage, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true) async -> (ok: Bool, needsAuth: Bool) {
    await performSend(bundleId: bundleId, keyStyle: keyStyle, shelf: shelf, windowTitle: windowTitle, windowBounds: windowBounds, returnFocusToMacStage: returnFocusToMacStage, elevateMacStage: elevateMacStage) { $0.writeObjects([image]) }
  }
  static func sendFileURL(_ fileURL: URL, bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService? = nil, windowTitle: String? = nil, windowBounds: WindowBounds? = nil, returnFocusToMacStage: Bool = true, elevateMacStage: Bool = true) async -> (ok: Bool, needsAuth: Bool) {
    await performSend(bundleId: bundleId, keyStyle: keyStyle, shelf: shelf, windowTitle: windowTitle, windowBounds: windowBounds, returnFocusToMacStage: returnFocusToMacStage, elevateMacStage: elevateMacStage) { $0.writeObjects([fileURL as NSURL]) }
  }

  private static func performSend(
    bundleId: String, keyStyle: SendKeyStyle, shelf: ClipboardShelfService?,
    windowTitle: String?, windowBounds: WindowBounds?, returnFocusToMacStage: Bool, elevateMacStage: Bool,
    writePayload: (NSPasteboard) -> Void
  ) async -> (ok: Bool, needsAuth: Bool) {
    await withSerialTransaction {
      let pb = NSPasteboard.general, preChange = pb.changeCount
      let snapshot = await Task.detached(priority: .userInitiated) { Self.capturePasteboardSnapshotOffMain(expectedChangeCount: preChange) }.value
      pb.clearContents(); writePayload(pb)
      let expectedChange = pb.changeCount; shelf?.markInternalClipboardWrite()
      let res = await pasteAndOptionallySend(bundleId: bundleId, keyStyle: keyStyle, windowTitle: windowTitle, windowBounds: windowBounds, returnFocusToMacStage: returnFocusToMacStage, elevateMacStage: elevateMacStage)
      schedulePasteboardRestore(snapshot: snapshot, expectedChangeCount: expectedChange, shelf: shelf)
      return res
    }
  }

  private static func pasteAndOptionallySend(bundleId: String, keyStyle: SendKeyStyle, windowTitle: String?, windowBounds: WindowBounds?, returnFocusToMacStage: Bool, elevateMacStage: Bool) async -> (ok: Bool, needsAuth: Bool) {
    guard isAccessibilityTrusted(prompt: false) else { _ = isAccessibilityTrusted(prompt: true); openAccessibilitySettings(); return (false, true) }
    guard let targetApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
      if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) { _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
      return (false, false)
    }
    var elevated: [(NSWindow, NSWindow.Level)] = []
    for win in NSApp.windows where elevateMacStage && win.isVisible && !(win is NSPanel) && !win.styleMask.contains(.fullScreen) {
      elevated.append((win, win.level)); win.level = .floating
    }
    defer { for (win, prev) in elevated { win.level = prev } }
    for win in NSApp.windows where win is NSPanel && win.isKeyWindow { win.makeFirstResponder(nil); win.resignKey() }

    let pid = targetApp.processIdentifier, boundsRect = windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
    let preFocused = await Task.detached(priority: .userInitiated) { Self.focusWindowComposer(pid: pid, windowTitle: windowTitle, boundsHint: boundsRect, raise: true) }.value
    await activateTargetAppReliably(targetApp, pid: pid)
    try? await Task.sleep(nanoseconds: 90_000_000)
    await Task.detached(priority: .userInitiated) { Self.verifyOrRefocusComposer(pid: pid, windowTitle: windowTitle, boundsHint: boundsRect, preFocused: preFocused) }.value

    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return (false, false) }
    postKey(virtualKey: 0x09, flags: .maskCommand)
    if keyStyle != .pasteOnly {
      try? await Task.sleep(nanoseconds: 75_000_000)
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return (false, false) }
      postKey(virtualKey: 0x24, flags: keyStyle == .cmdEnter ? .maskCommand : [])
    }
    try? await Task.sleep(nanoseconds: 90_000_000)
    if returnFocusToMacStage { NSApp.activate(ignoringOtherApps: true) }
    return (true, false)
  }

  private static func activateTargetAppReliably(_ targetApp: NSRunningApplication, pid: pid_t) async {
    let appEl = AXUIElementCreateApplication(pid)
    AXWindowGateway.setBool(appEl, attribute: kAXFrontmostAttribute as CFString, value: true)
    if targetApp.isActive { return }
    if let url = targetApp.bundleURL {
      let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true; cfg.addsToRecentItems = false
      _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    } else { targetApp.activate() }
    AXWindowGateway.setBool(appEl, attribute: kAXFrontmostAttribute as CFString, value: true)
    for _ in 0..<7 where !targetApp.isActive { try? await Task.sleep(nanoseconds: 45_000_000) }
  }

  @discardableResult
  private nonisolated static func focusWindowComposer(pid: pid_t, windowTitle: String?, boundsHint: CGRect?, raise: Bool) -> Bool {
    let appEl = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(appEl, seconds: 0.6)
    let allowChromium = AXWindowGateway.supportsChromiumAXFlags(pid: pid)
    if raise && allowChromium { AXWindowGateway.setBool(appEl, attribute: "AXManualAccessibility" as CFString, value: true) }
    guard let win = AXWindowGateway.findWindow(pid: pid, windowTitle: windowTitle, boundsHint: boundsHint) else { return false }
    AXWindowGateway.applyTimeout(win, seconds: 0.6)
    if raise {
      AXWindowGateway.setBool(win, attribute: kAXMainAttribute as CFString, value: true)
      AXWindowGateway.setBool(win, attribute: kAXFocusedAttribute as CFString, value: true)
      _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    }
    let frame = AXWindowGateway.readFrame(of: win)
    if focusBestInputField(in: win, windowBounds: frame) { return true }
    return allowChromium && AXWindowGateway.withEnhancedUIEnabled(pid: pid) { focusBestInputField(in: win, windowBounds: frame) }
  }

  private nonisolated static func verifyOrRefocusComposer(pid: pid_t, windowTitle: String?, boundsHint: CGRect?, preFocused: Bool) {
    let appEl = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(appEl, seconds: 0.6)
    var ref: CFTypeRef?
    if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &ref) == .success, let el = AXWindowGateway.asAXElement(ref) {
      let role = AXWindowGateway.string(of: el, attribute: kAXRoleAttribute as CFString) ?? ""
      if role == (kAXTextAreaRole as String) || role == (kAXTextFieldRole as String) || AXWindowGateway.bool(of: el, attribute: "AXEditable" as CFString) == true { return }
    }
    if !preFocused { _ = focusWindowComposer(pid: pid, windowTitle: windowTitle, boundsHint: boundsHint, raise: false) }
  }

  /// PERF-009: Early-exit DFS on bottom-half AXTextArea (score > 110).
  @discardableResult
  private nonisolated static func focusBestInputField(in root: AXUIElement, windowBounds: CGRect?) -> Bool {
    let winRect = windowBounds ?? CGRect(x: 0, y: 0, width: 1000, height: 700)
    var best: (el: AXUIElement, score: Double)?, visited = 0, candidates = 0, done = false
    func walk(_ el: AXUIElement, depth: Int) {
      if done || depth > 42 || visited > 3500 || candidates >= 24 { return }
      visited += 1
      let role = AXWindowGateway.string(of: el, attribute: kAXRoleAttribute as CFString) ?? "", isArea = role == (kAXTextAreaRole as String)
      if (isArea || role == (kAXTextFieldRole as String) || AXWindowGateway.bool(of: el, attribute: "AXEditable" as CFString) == true),
         let f = AXWindowGateway.readFrame(of: el), f.width >= 110, f.height >= 16 {
        let score = ((f.midY - winRect.minY) / max(1.0, winRect.height)) * 100.0 + Double(min(f.width, 600)) * 0.08 + (isArea ? 15.0 : 0.0)
        candidates += 1
        if best == nil || score > best!.score { best = (el, score) }
        if isArea && score > 110.0 { done = true; return }
      }
      var ref: CFTypeRef?
      guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] else { return }
      for k in kids { walk(k, depth: depth + 1); if done { return } }
    }
    walk(root, depth: 0)
    guard let best else { return false }
    AXWindowGateway.setBool(best.el, attribute: kAXFocusedAttribute as CFString, value: true)
    return true
  }

  private static func postKey(virtualKey: CGKeyCode, flags: CGEventFlags) {
    guard let src = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: true),
          let up = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: false) else { return }
    down.flags = flags; up.flags = flags; down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
  }
}
