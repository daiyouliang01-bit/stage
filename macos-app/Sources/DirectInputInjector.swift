import ApplicationServices
import Cocoa
import Foundation

enum SendKeyStyle: String, Codable, CaseIterable {
  case enter
  case cmdEnter
  case pasteOnly

  var shortLabel: String {
    switch self {
    case .enter: return "⏎ 发送"
    case .cmdEnter: return "⌘⏎ 发送"
    case .pasteOnly: return "仅填入"
    }
  }

  var next: SendKeyStyle {
    switch self {
    case .enter: return .cmdEnter
    case .cmdEnter: return .pasteOnly
    case .pasteOnly: return .enter
    }
  }
}

@MainActor
enum DirectInputInjector {
  private static var isInjecting = false
  private static var transactionWaiters: [CheckedContinuation<Void, Never>] = []

  private static func withSerialTransaction<T>(_ body: () async -> T) async -> T {
    if isInjecting {
      await withCheckedContinuation { cont in
        transactionWaiters.append(cont)
      }
    }
    isInjecting = true
    defer {
      if transactionWaiters.isEmpty {
        isInjecting = false
      } else {
        let next = transactionWaiters.removeFirst()
        next.resume()
      }
    }
    return await body()
  }

  private static func capturePasteboardSnapshot(maxTotalBytes: Int = 32 * 1024 * 1024) -> [[(NSPasteboard.PasteboardType, Data)]] {
    let pb = NSPasteboard.general
    guard let items = pb.pasteboardItems else { return [] }
    var total = 0
    var snapshot: [[(NSPasteboard.PasteboardType, Data)]] = []
    for item in items {
      var pairs: [(NSPasteboard.PasteboardType, Data)] = []
      for type in item.types {
        if let data = item.data(forType: type) {
          total += data.count
          if total > maxTotalBytes { return [] }
          pairs.append((type, data))
        }
      }
      if !pairs.isEmpty { snapshot.append(pairs) }
    }
    return snapshot
  }

  private static func schedulePasteboardRestore(
    snapshot: [[(NSPasteboard.PasteboardType, Data)]],
    expectedChangeCount: Int,
    shelf: ClipboardShelfService?
  ) {
    guard !snapshot.isEmpty else { return }
    Task { @MainActor in
      // 异步等待目标 App 完成 ⌘V 读取后再恢复完整剪贴板（不阻塞发送调用返回）
      try? await Task.sleep(nanoseconds: 450_000_000)
      let pb = NSPasteboard.general
      guard pb.changeCount == expectedChangeCount else { return }
      pb.clearContents()
      let restoredItems: [NSPasteboardItem] = snapshot.map { pairs in
        let item = NSPasteboardItem()
        for (t, d) in pairs { item.setData(d, forType: t) }
        return item
      }
      if !restoredItems.isEmpty {
        pb.writeObjects(restoredItems)
        shelf?.markInternalClipboardWrite()
      }
    }
  }
  static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
    if prompt {
      let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
      return AXIsProcessTrustedWithOptions(opts)
    }
    return AXIsProcessTrusted()
  }

  static func openAccessibilitySettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
      NSWorkspace.shared.open(url)
    }
  }

  static func resetAndPromptAccessibility() {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
    proc.arguments = ["reset", "Accessibility", BundleID.macStage]
    try? proc.run()
    proc.waitUntilExit()
    _ = isAccessibilityTrusted(prompt: true)
    openAccessibilitySettings()
  }

  static func injectAndSend(
    text: String,
    bundleId: String,
    keyStyle: SendKeyStyle,
    shelf: ClipboardShelfService? = nil,
    windowTitle: String? = nil,
    windowBounds: WindowBounds? = nil,
    returnFocusToMacStage: Bool = true,
    elevateMacStage: Bool = true
  ) async -> (ok: Bool, needsAuth: Bool) {
    await withSerialTransaction {
      let pb = NSPasteboard.general
      let snapshot = capturePasteboardSnapshot()
      pb.clearContents()
      pb.setString(text, forType: .string)
      let expectedChange = pb.changeCount
      shelf?.markInternalClipboardWrite()

      let res = await pasteAndOptionallySend(
        bundleId: bundleId,
        keyStyle: keyStyle,
        windowTitle: windowTitle,
        windowBounds: windowBounds,
        returnFocusToMacStage: returnFocusToMacStage,
        elevateMacStage: elevateMacStage
      )
      schedulePasteboardRestore(snapshot: snapshot, expectedChangeCount: expectedChange, shelf: shelf)
      return res
    }
  }

  static func sendImage(
    _ image: NSImage,
    bundleId: String,
    keyStyle: SendKeyStyle,
    shelf: ClipboardShelfService? = nil,
    windowTitle: String? = nil,
    windowBounds: WindowBounds? = nil,
    returnFocusToMacStage: Bool = true,
    elevateMacStage: Bool = true
  ) async -> (ok: Bool, needsAuth: Bool) {
    await withSerialTransaction {
      let pb = NSPasteboard.general
      let snapshot = capturePasteboardSnapshot()
      pb.clearContents()
      pb.writeObjects([image])
      let expectedChange = pb.changeCount
      shelf?.markInternalClipboardWrite()

      let res = await pasteAndOptionallySend(
        bundleId: bundleId,
        keyStyle: keyStyle,
        windowTitle: windowTitle,
        windowBounds: windowBounds,
        returnFocusToMacStage: returnFocusToMacStage,
        elevateMacStage: elevateMacStage
      )
      schedulePasteboardRestore(snapshot: snapshot, expectedChangeCount: expectedChange, shelf: shelf)
      return res
    }
  }

  static func sendFileURL(
    _ fileURL: URL,
    bundleId: String,
    keyStyle: SendKeyStyle,
    shelf: ClipboardShelfService? = nil,
    windowTitle: String? = nil,
    windowBounds: WindowBounds? = nil,
    returnFocusToMacStage: Bool = true,
    elevateMacStage: Bool = true
  ) async -> (ok: Bool, needsAuth: Bool) {
    await withSerialTransaction {
      let pb = NSPasteboard.general
      let snapshot = capturePasteboardSnapshot()
      pb.clearContents()
      pb.writeObjects([fileURL as NSURL])
      let expectedChange = pb.changeCount
      shelf?.markInternalClipboardWrite()

      let res = await pasteAndOptionallySend(
        bundleId: bundleId,
        keyStyle: keyStyle,
        windowTitle: windowTitle,
        windowBounds: windowBounds,
        returnFocusToMacStage: returnFocusToMacStage,
        elevateMacStage: elevateMacStage
      )
      schedulePasteboardRestore(snapshot: snapshot, expectedChangeCount: expectedChange, shelf: shelf)
      return res
    }
  }

  private static func pasteAndOptionallySend(
    bundleId: String,
    keyStyle: SendKeyStyle,
    windowTitle: String?,
    windowBounds: WindowBounds?,
    returnFocusToMacStage: Bool,
    elevateMacStage: Bool = true
  ) async -> (ok: Bool, needsAuth: Bool) {
    guard isAccessibilityTrusted(prompt: false) else {
      _ = isAccessibilityTrusted(prompt: true)
      openAccessibilitySettings()
      return (false, true)
    }

    guard let targetApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
      if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
        _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: .init())
      }
      return (false, false)
    }

    // Zero-popup curtain guard: unconditionally hold MacStage at .floating while focusing target's chat box behind the scenes
    // （聚焦/连排中不提升：那时 MacStage 的普通窗口是背景窗，提到最上层会盖住目标真窗口）
    var elevatedWindows: [(NSWindow, NSWindow.Level)] = []
    for win in NSApp.windows where elevateMacStage && win.isVisible && !(win is NSPanel) && !win.styleMask.contains(.fullScreen) {
      elevatedWindows.append((win, win.level))
      win.level = .floating
    }
    defer {
      for (win, prevLevel) in elevatedWindows {
        win.level = prevLevel
      }
    }

    // 先释放 MacStage 浮动面板可能持有的 key 焦点，防止 cghidEventTap 把 ⌘V 打回顶栏输入框自己身上
    for win in NSApp.windows where win is NSPanel && win.isKeyWindow {
      win.makeFirstResponder(nil)
      win.resignKey()
    }

    // 后台执行 AX 输入框定位，避免阻塞 @MainActor 主线程
    let pid = targetApp.processIdentifier
    await Task.detached(priority: .userInitiated) {
      Self.focusChatInputInWindow(pid: pid, windowTitle: windowTitle, windowBounds: windowBounds)
    }.value

    await activateTargetAppReliably(targetApp, pid: pid)
    try? await Task.sleep(nanoseconds: 90_000_000)

    await Task.detached(priority: .userInitiated) {
      Self.focusChatInputIfNotAlreadyFocused(pid: pid, windowTitle: windowTitle, windowBounds: windowBounds)
    }.value

    // 二次校验目标 App 仍在最前台，防止用户投递瞬间切走窗口导致内容误发到错误窗口
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
      return (false, false)
    }

    postKey(virtualKey: 0x09, flags: .maskCommand)

    if keyStyle != .pasteOnly {
      try? await Task.sleep(nanoseconds: 75_000_000)
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
        return (false, false)
      }
      let flags: CGEventFlags = (keyStyle == .cmdEnter) ? .maskCommand : []
      postKey(virtualKey: 0x24, flags: flags)
    }

    try? await Task.sleep(nanoseconds: 90_000_000)
    if returnFocusToMacStage {
      NSApp.activate(ignoringOtherApps: true)
    }
    return (true, false)
  }

  /// macOS 14+/26 上 NSRunningApplication.activate(options: []) 在非前台进程调用时常静默失败：
  /// 结合 AXFrontmost 与 openApplication(activates: true) 可靠切到目标应用。
  private static func activateTargetAppReliably(_ targetApp: NSRunningApplication, pid: pid_t) async {
    let appEl = AXUIElementCreateApplication(pid)
    _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    if targetApp.isActive { return }

    if let appURL = targetApp.bundleURL {
      let cfg = NSWorkspace.OpenConfiguration()
      cfg.activates = true
      cfg.addsToRecentItems = false
      _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg)
    } else {
      targetApp.activate()
    }
    _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    for _ in 0..<7 where !targetApp.isActive {
      try? await Task.sleep(nanoseconds: 45_000_000)
    }
  }

  private nonisolated static func focusChatInputInWindow(
    pid: pid_t,
    windowTitle: String?,
    windowBounds: WindowBounds?
  ) {
    let appEl = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(appEl, seconds: 0.6)
    let allowChromiumAX = AXWindowGateway.supportsChromiumAXFlags(pid: pid)
    if allowChromiumAX {
      _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    guard let targetWin = locateTargetAXWindow(appEl: appEl, titleHint: windowTitle, boundsHint: windowBounds) else {
      return
    }
    AXWindowGateway.applyTimeout(targetWin, seconds: 0.6)
    _ = AXUIElementSetAttributeValue(targetWin, kAXMainAttribute as CFString, kCFBooleanTrue)
    _ = AXUIElementSetAttributeValue(targetWin, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    _ = AXUIElementPerformAction(targetWin, kAXRaiseAction as CFString)

    // 先不改 AXEnhancedUserInterface 尝试定位；仅对 Chromium/Electron 在找不到时临时开启并立刻还原，
    // 绝不对微信（Qt6）等自绘/原生 App 开启 AXEnhancedUserInterface（会永久激活 Qt6 QAccessible）。
    if !focusBestInputField(in: targetWin, windowBounds: readFrame(of: targetWin)), allowChromiumAX {
      AXWindowGateway.withEnhancedUIEnabled(pid: pid) {
        _ = focusBestInputField(in: targetWin, windowBounds: readFrame(of: targetWin))
      }
    }
  }

  private nonisolated static func focusChatInputIfNotAlreadyFocused(
    pid: pid_t,
    windowTitle: String?,
    windowBounds: WindowBounds?
  ) {
    let appEl = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(appEl, seconds: 0.6)
    var focusedRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
       let focused = focusedRef,
       CFGetTypeID(focused) == AXUIElementGetTypeID() {
      let focusedEl = unsafeBitCast(focused, to: AXUIElement.self)
      let role = readString(focusedEl, attribute: kAXRoleAttribute as CFString)
      if role == (kAXTextAreaRole as String) || role == (kAXTextFieldRole as String) {
        return
      }
    }
    if let targetWin = locateTargetAXWindow(appEl: appEl, titleHint: windowTitle, boundsHint: windowBounds) {
      AXWindowGateway.applyTimeout(targetWin, seconds: 0.6)
      if !focusBestInputField(in: targetWin, windowBounds: readFrame(of: targetWin)),
         AXWindowGateway.supportsChromiumAXFlags(pid: pid) {
        AXWindowGateway.withEnhancedUIEnabled(pid: pid) {
          _ = focusBestInputField(in: targetWin, windowBounds: readFrame(of: targetWin))
        }
      }
    }
  }

  private nonisolated static func locateTargetAXWindow(
    appEl: AXUIElement,
    titleHint: String?,
    boundsHint: WindowBounds?
  ) -> AXUIElement? {
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let allWins = winsRef as? [AXUIElement], !allWins.isEmpty else {
      return nil
    }
    let realWins = allWins.filter { win in
      guard let f = readFrame(of: win), f.width >= 220, f.height >= 150 else { return false }
      let t = readString(win, attribute: kAXTitleAttribute as CFString)
      if t == "Window" {
        var chRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &chRef) == .success,
           let kids = chRef as? [AXUIElement], kids.count <= 2,
           kids.contains(where: { readString($0, attribute: kAXTitleAttribute as CFString) == "WindowSharingSessionButton" }) {
          return false
        }
      }
      return true
    }
    let wins = realWins.isEmpty ? allWins : realWins
    if let title = titleHint?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
      if let exact = wins.first(where: { readString($0, attribute: kAXTitleAttribute as CFString) == title }) {
        return exact
      }
    }
    if let bh = boundsHint {
      return wins.min { a, b in
        let fa = readFrame(of: a) ?? .zero
        let fb = readFrame(of: b) ?? .zero
        let da = abs(fa.minX - bh.x) + abs(fa.minY - bh.y) + abs(fa.width - bh.width)
        let db = abs(fb.minX - bh.x) + abs(fb.minY - bh.y) + abs(fb.width - bh.width)
        return da < db
      }
    }
    return wins.first
  }

  @discardableResult
  private nonisolated static func focusBestInputField(in root: AXUIElement, windowBounds: CGRect?) -> Bool {
    var candidates: [(el: AXUIElement, score: Double)] = []
    let winRect = windowBounds ?? CGRect(x: 0, y: 0, width: 1000, height: 700)
    var visited = 0

    // Electron 应用的聊天框常在 DOM 第 30–38 层（实测 Antigravity d=34、Claude d=37），放宽到 42 层并用节点计数封顶
    func walk(_ el: AXUIElement, depth: Int) {
      if depth > 42 || visited > 3500 || candidates.count >= 24 { return }
      visited += 1
      let role = readString(el, attribute: kAXRoleAttribute as CFString)
      var edRef: CFTypeRef?
      let isEditable = (AXUIElementCopyAttributeValue(el, "AXEditable" as CFString, &edRef) == .success)
        && ((edRef as? NSNumber)?.boolValue == true)
      if role == (kAXTextAreaRole as String) || role == (kAXTextFieldRole as String) || isEditable {
        if let f = readFrame(of: el), f.width >= 110, f.height >= 16 {
          // Prefer lower-half wide composer boxes (typical of WeChat / Claude / Antigravity)
          let relY = (f.midY - winRect.minY) / max(1.0, winRect.height)
          let score = relY * 100.0 + Double(min(f.width, 600)) * 0.08 + (role == (kAXTextAreaRole as String) ? 15.0 : 0.0)
          candidates.append((el, score))
        }
      }
      var kidsRef: CFTypeRef?
      guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef) == .success,
            let kids = kidsRef as? [AXUIElement] else { return }
      for k in kids {
        walk(k, depth: depth + 1)
      }
    }

    walk(root, depth: 0)
    if let best = candidates.max(by: { $0.score < $1.score }) {
      _ = AXUIElementSetAttributeValue(best.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      return true
    }
    return false
  }

  private nonisolated static func readString(_ el: AXUIElement, attribute: CFString) -> String {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attribute, &val) == .success, let str = val as? String else {
      return ""
    }
    return str
  }

  private nonisolated static func readFrame(of el: AXUIElement) -> CGRect? {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
          AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
          let pv = posRef, let sv = sizeRef,
          CFGetTypeID(pv) == AXValueGetTypeID(),
          CFGetTypeID(sv) == AXValueGetTypeID() else {
      return nil
    }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(unsafeBitCast(pv, to: AXValue.self), .cgPoint, &pt),
          AXValueGetValue(unsafeBitCast(sv, to: AXValue.self), .cgSize, &sz) else {
      return nil
    }
    return CGRect(origin: pt, size: sz)
  }

  private static func postKey(virtualKey: CGKeyCode, flags: CGEventFlags) {
    guard let src = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: true),
          let up = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: false) else {
      return
    }
    down.flags = flags
    up.flags = flags
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
  }
}
