import ApplicationServices
import Cocoa
import Darwin

/// Bounded TTL + PID-validated LRU cache for `[CGWindowID: Handle]` (`BUG-052`).
struct AXWindowHandleCache<Handle> {
  private struct Entry { let pid: pid_t; let handle: Handle; let storedAt: Double; var lastUsed: Double }
  let capacity: Int, ttlSeconds: Double
  private var entries: [CGWindowID: Entry] = [:]
  init(capacity: Int = 256, ttlSeconds: Double = 120.0) { self.capacity = max(1, capacity); self.ttlSeconds = max(1.0, ttlSeconds) }
  var count: Int { entries.count }
  mutating func get(wid: CGWindowID, expectedPid: pid_t, now: Double) -> Handle? {
    guard var e = entries[wid] else { return nil }
    if e.pid != expectedPid || (now - e.storedAt) > ttlSeconds || (now - e.storedAt) < 0 { entries.removeValue(forKey: wid); return nil }
    e.lastUsed = now; entries[wid] = e; return e.handle
  }
  mutating func put(wid: CGWindowID, pid: pid_t, handle: Handle, now: Double) {
    guard wid != 0, pid > 0 else { return }
    entries[wid] = Entry(pid: pid, handle: handle, storedAt: now, lastUsed: now)
    while entries.count > capacity {
      guard let oldest = entries.min(by: { $0.value.lastUsed != $1.value.lastUsed ? $0.value.lastUsed < $1.value.lastUsed : $0.key < $1.key })?.key else { break }
      entries.removeValue(forKey: oldest)
    }
  }
  mutating func remove(wid: CGWindowID) { entries.removeValue(forKey: wid) }
  mutating func invalidate(pid: pid_t) { entries = entries.filter { $0.value.pid != pid } }
  mutating func clear() { entries.removeAll() }
}

/// 全项目唯一一份 AX 窗口读写封装（Quartz 坐标，见 docs/decisions/0005）。
enum AXWindowGateway {
  enum FrameWriteOrder: Equatable, Sendable { case sizeFirst, positionFirst }
  struct FrameApplyResult {
    let sizeBefore: CGSize?; let actualPos: CGPoint?; let actualSize: CGSize?
    let sizeSettable: Bool; let positionSettable: Bool; let posErr: AXError; let sizeErr: AXError
    let skippedSettled: Bool; let skippedFullScreen: Bool
    init(
      sizeBefore: CGSize?, actualPos: CGPoint?, actualSize: CGSize?,
      sizeSettable: Bool, positionSettable: Bool = true, posErr: AXError, sizeErr: AXError,
      skippedSettled: Bool = false, skippedFullScreen: Bool = false
    ) {
      self.sizeBefore = sizeBefore; self.actualPos = actualPos; self.actualSize = actualSize
      self.sizeSettable = sizeSettable; self.positionSettable = positionSettable; self.posErr = posErr; self.sizeErr = sizeErr
      self.skippedSettled = skippedSettled; self.skippedFullScreen = skippedFullScreen
    }
  }
  struct WindowAXMetadata: Equatable, Sendable {
    let windowId: CGWindowID?; let role, subrole: String
    let isModal, isSheet, isDialogOrFloating, hasParentWindow, isMainCandidate, sizeSettable, positionSettable: Bool
    let isUtilityPalette: Bool
    init(
      windowId: CGWindowID?, role: String, subrole: String,
      isModal: Bool, isSheet: Bool, isDialogOrFloating: Bool, hasParentWindow: Bool,
      isMainCandidate: Bool, sizeSettable: Bool, positionSettable: Bool, isUtilityPalette: Bool = false
    ) {
      self.windowId = windowId; self.role = role; self.subrole = subrole
      self.isModal = isModal; self.isSheet = isSheet; self.isDialogOrFloating = isDialogOrFloating
      self.hasParentWindow = hasParentWindow; self.isMainCandidate = isMainCandidate
      self.sizeSettable = sizeSettable; self.positionSettable = positionSettable; self.isUtilityPalette = isUtilityPalette
    }
  }

  private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
  private static let axGetWindowFn: AXGetWindowFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: AXGetWindowFn.self) }
  private static let cacheLock = NSLock()
  private static var handleCache = AXWindowHandleCache<AXUIElement>()
  private static var settableCache = AXWindowHandleCache<(size: Bool, pos: Bool)>(capacity: 256, ttlSeconds: 30.0)
  private static var bundleElectronCache: [String: Bool] = [:], pidEnhancedUICache: [pid_t: Bool] = [:]
  private static let chromiumBrowserBundleIds: Set<String> = [
    "com.google.chrome", "com.brave.browser", "com.microsoft.edgemac", "company.thebrowser.browser",
    "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.vscodium", "com.openai.atlas",
  ]
  private static let electronFrameworkNames = ["Electron Framework.framework", "Chromium Embedded Framework.framework", "nwjs Framework.framework", "CEF.framework"]

  static var hasPrivateWindowIDSymbol: Bool { axGetWindowFn != nil }
  static func windowID(of win: AXUIElement) -> CGWindowID? { guard let fn = axGetWindowFn else { return nil }; var wid: CGWindowID = 0; return (fn(win, &wid) == .success && wid != 0) ? wid : nil }
  static func invalidateCache(forPid pid: pid_t) {
    cacheLock.withLock { handleCache.invalidate(pid: pid); settableCache.invalidate(pid: pid); pidEnhancedUICache.removeValue(forKey: pid) }
  }
  static func clearWindowCache() {
    cacheLock.withLock { handleCache.clear(); settableCache.clear(); pidEnhancedUICache.removeAll(); bundleElectronCache.removeAll() }
  }
  static func applyTimeout(_ elem: AXUIElement, seconds: Float = 0.6) { _ = AXUIElementSetMessagingTimeout(elem, seconds) }
  static func asAXElement(_ ref: CFTypeRef?) -> AXUIElement? { guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }; return unsafeBitCast(ref, to: AXUIElement.self) }
  static func readFrame(of element: AXUIElement) -> CGRect? { guard let pos = position(of: element), let sz = size(of: element) else { return nil }; return CGRect(origin: pos, size: sz) }
  static func frameWriteOrder(shrinking: Bool, crossDisplay: Bool) -> FrameWriteOrder { _ = crossDisplay; return shrinking ? .sizeFirst : .positionFirst }
  static func displayID(containing point: CGPoint) -> UInt32? { var did: CGDirectDisplayID = 0, count: UInt32 = 0; return (CGGetDisplaysWithPoint(point, 1, &did, &count) == .success && count > 0) ? did : nil }

  // MARK: - Window State Probes (`BUG-087` / `INV-048`)

  static func isMinimized(of win: AXUIElement) -> Bool { bool(of: win, attribute: kAXMinimizedAttribute as CFString) == true }
  static func isNativeFullScreen(of win: AXUIElement) -> Bool { bool(of: win, attribute: "AXFullScreen" as CFString) == true }

  static func readWindowState(of win: AXUIElement) -> (isMinimized: Bool, isFullScreen: Bool, isMain: Bool, subrole: String?) {
    applyTimeout(win, seconds: 0.4)
    return (
      isMinimized: isMinimized(of: win),
      isFullScreen: isNativeFullScreen(of: win),
      isMain: bool(of: win, attribute: kAXMainAttribute as CFString) == true,
      subrole: string(of: win, attribute: kAXSubroleAttribute as CFString)
    )
  }

  // MARK: - Window Discovery & Palette Disambiguation (`BUG-089`)

  static func findWindow(pid: pid_t, windowTitle: String? = nil, boundsHint: CGRect? = nil, windowId: Int? = nil, excluding: [AXUIElement] = []) -> AXUIElement? {
    let isExcluded: (AXUIElement) -> Bool = { el in excluding.contains { CFEqual($0, el) } }, now = CFAbsoluteTimeGetCurrent()
    if let wid = windowId, wid > 0 {
      let cgWid = CGWindowID(wid)
      if let cached = cacheLock.withLock({ handleCache.get(wid: cgWid, expectedPid: pid, now: now) }), !isExcluded(cached) {
        applyTimeout(cached, seconds: 0.5)
        if position(of: cached) != nil, (windowID(of: cached) ?? cgWid) == cgWid { return cached }
        cacheLock.withLock { handleCache.remove(wid: cgWid); settableCache.remove(wid: cgWid) }
      }
    }
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.6); var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &val) == .success, let wins = val as? [AXUIElement], !wins.isEmpty else { return nil }
    typealias Cand = (win: AXUIElement, subrole: String, frame: CGRect, isPalette: Bool)
    var exactByWid: (win: AXUIElement, isPalette: Bool)?
    var standardDocs: [Cand] = [], otherDocs: [Cand] = [], utilityCands: [Cand] = [], fallback: [Cand] = []
    for win in wins {
      applyTimeout(win, seconds: 0.5); let wid = windowID(of: win)
      if let wid { cacheLock.withLock { handleCache.put(wid: wid, pid: pid, handle: win, now: now) } }
      guard !isExcluded(win) else { continue }
      let subrole = string(of: win, attribute: kAXSubroleAttribute as CFString) ?? ""
      if subrole == "AXDesktop" { continue }
      let role = string(of: win, attribute: kAXRoleAttribute as CFString) ?? ""
      guard let sz = size(of: win) else { continue }
      let winTitle = title(of: win) ?? ""
      let isModal = bool(of: win, attribute: kAXModalAttribute as CFString) == true
      let isMain = bool(of: win, attribute: kAXMainAttribute as CFString) == true
      let palette = isUtilityPalette(subrole: subrole, role: role, isModal: isModal, isMain: isMain, hasTitle: !winTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, size: sz)
      if let targetWid = windowId, targetWid > 0, wid == CGWindowID(targetWid) { exactByWid = (win, palette) }
      let entry: Cand = (win, subrole, CGRect(origin: (boundsHint != nil || exactByWid == nil) ? (position(of: win) ?? .zero) : .zero, size: sz), palette)
      if StageLayout.isManageableWindowSize(width: sz.width, height: sz.height), !(winTitle == "Window" && hasSharingIndicatorChild(win)) {
        if palette { utilityCands.append(entry) }
        else if subrole == "AXStandardWindow" { standardDocs.append(entry) }
        else if subrole != "AXDialog" && subrole != "AXSystemDialog" && subrole != "AXSheet" { otherDocs.append(entry) }
        else { utilityCands.append(entry) }
      } else if boundsHint != nil {
        fallback.append(entry)
      }
    }
    let primaryPool = !standardDocs.isEmpty ? standardDocs : otherDocs
    if let exact = exactByWid, (!exact.isPalette || primaryPool.isEmpty) { return exact.win }
    let pool = !primaryPool.isEmpty ? primaryPool : (!utilityCands.isEmpty ? utilityCands : fallback)
    guard !pool.isEmpty else { return nil }
    if let raw = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
      let hits = pool.filter { title(of: $0.win) == raw }
      if hits.count == 1 { return hits[0].win }
      if hits.count > 1, let bh = boundsHint { return hits.min { rectDist($0.frame, bh) < rectDist($1.frame, bh) }?.win }
      if let first = hits.first { return first.win }
    }
    if let bh = boundsHint { return pool.min { rectDist($0.frame, bh) < rectDist($1.frame, bh) }?.win }
    return (pool.first { $0.subrole == "AXStandardWindow" } ?? pool.first)?.win
  }
  private static func rectDist(_ a: CGRect, _ b: CGRect) -> CGFloat { abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) }

  static func inspectWindow(_ win: AXUIElement) -> WindowAXMetadata {
    applyTimeout(win, seconds: 0.4)
    let wid = windowID(of: win), role = string(of: win, attribute: kAXRoleAttribute as CFString) ?? "", subrole = string(of: win, attribute: kAXSubroleAttribute as CFString) ?? ""
    let isModal = bool(of: win, attribute: kAXModalAttribute as CFString) == true, isSheet = (subrole == "AXSheet" || role == "AXSheet")
    let isMain = bool(of: win, attribute: kAXMainAttribute as CFString) == true
    let hasTitle = !(title(of: win)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    let sz = size(of: win) ?? CGSize(width: 240, height: 240)
    let palette = isUtilityPalette(subrole: subrole, role: role, isModal: isModal, isMain: isMain, hasTitle: hasTitle, size: sz)
    let isDlg = !palette && (isModal || subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow" || role == "AXPopover")
    var parentRef: CFTypeRef?
    let hasParent = (AXUIElementCopyAttributeValue(win, kAXParentAttribute as CFString, &parentRef) == .success) && (asAXElement(parentRef).flatMap { string(of: $0, attribute: kAXRoleAttribute as CFString) } == (kAXWindowRole as String))
    return WindowAXMetadata(
      windowId: wid, role: role, subrole: subrole, isModal: isModal, isSheet: isSheet,
      isDialogOrFloating: isDlg, hasParentWindow: hasParent,
      isMainCandidate: !isSheet && !isDlg && !palette && (subrole == "AXStandardWindow" || (role == (kAXWindowRole as String) && subrole.isEmpty)),
      sizeSettable: isSizeSettable(of: win), positionSettable: isPositionSettable(of: win),
      isUtilityPalette: palette
    )
  }

  /// Background predictive pre-warming (`BUG-091`): populates `AXWindowHandleCache`, settable probes,
  /// `pidEnhancedUICache`, and Electron framework cache off `@MainActor`.
  static func prewarmWindowHandle(pid: pid_t, windowId: Int? = nil, windowTitle: String? = nil, boundsHint: CGRect? = nil) {
    guard pid > 0 else { return }
    _ = supportsChromiumAXFlags(pid: pid)
    if cacheLock.withLock({ pidEnhancedUICache[pid] }) == nil {
      let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.35)
      var settable: DarwinBoolean = false
      let canSet = (AXUIElementIsAttributeSettable(app, "AXEnhancedUserInterface" as CFString, &settable) == .success && settable.boolValue)
      cacheLock.withLock { if pidEnhancedUICache.count >= 256 { pidEnhancedUICache.removeAll() }; pidEnhancedUICache[pid] = canSet }
    }
    guard let win = findWindow(pid: pid, windowTitle: windowTitle, boundsHint: boundsHint, windowId: windowId) else { return }
    applyTimeout(win, seconds: 0.35)
    if let wid = windowID(of: win) {
      let szOk = isSizeSettable(of: win), posOk = isPositionSettable(of: win), now = CFAbsoluteTimeGetCurrent()
      cacheLock.withLock { settableCache.put(wid: wid, pid: pid, handle: (szOk, posOk), now: now) }
    }
  }

  static func prewarmWindow(pid: pid_t, windowId: Int? = nil, windowTitle: String? = nil, boundsHint: CGRect? = nil) {
    prewarmWindowHandle(pid: pid, windowId: windowId, windowTitle: windowTitle, boundsHint: boundsHint)
  }

  static func findMenuItem(root: AXUIElement, maxDepth: Int = 8, predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    func walk(_ el: AXUIElement, depth: Int) -> AXUIElement? {
      guard depth <= maxDepth else { return nil }; var ref: CFTypeRef?
      guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] else { return nil }
      for child in kids { if predicate(child) { return child }; if let hit = walk(child, depth: depth + 1) { return hit } }
      return nil
    }
    return walk(root, depth: 0)
  }
  private static func hasSharingIndicatorChild(_ win: AXUIElement) -> Bool {
    var ref: CFTypeRef?; guard AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement], kids.count <= 2 else { return false }
    return kids.contains { title(of: $0) == "WindowSharingSessionButton" }
  }
  static func windowsDiagnostic(pid: pid_t) -> String {
    var val: CFTypeRef?; let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.6)
    let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &val)
    return "ax=\(err.rawValue) n=\((val as? [AXUIElement])?.count ?? -1)"
  }
  static func title(of win: AXUIElement) -> String? { string(of: win, attribute: kAXTitleAttribute as CFString) }
  static func string(of elem: AXUIElement, attribute: CFString) -> String? { var val: CFTypeRef?; return AXUIElementCopyAttributeValue(elem, attribute, &val) == .success ? (val as? String) : nil }
  static func isSizeSettable(of win: AXUIElement) -> Bool { var ok: DarwinBoolean = false; return AXUIElementIsAttributeSettable(win, kAXSizeAttribute as CFString, &ok) == .success && ok.boolValue }
  static func isPositionSettable(of win: AXUIElement) -> Bool { var ok: DarwinBoolean = false; return AXUIElementIsAttributeSettable(win, kAXPositionAttribute as CFString, &ok) == .success && ok.boolValue }

  static func isElectronOrCEFBundle(at bundlePath: String) -> Bool {
    guard !bundlePath.isEmpty else { return false }
    if let cached = cacheLock.withLock({ bundleElectronCache[bundlePath] }) { return cached }
    let fwDir = (bundlePath as NSString).appendingPathComponent("Contents/Frameworks"), fm = FileManager.default
    let resDir = (bundlePath as NSString).appendingPathComponent("Contents/Resources")
    var detected = electronFrameworkNames.contains { fm.fileExists(atPath: (fwDir as NSString).appendingPathComponent($0)) }
    if !detected {
      // BUG-101: Universally detect rebranded Electron/Chromium apps (e.g. QQNT, Feishu, DingTalk) via helper bundles or app.asar.
      if fm.fileExists(atPath: (resDir as NSString).appendingPathComponent("app.asar")) {
        detected = true
      } else if let entries = try? fm.contentsOfDirectory(atPath: fwDir) {
        detected = entries.contains { name in
          let low = name.lowercased()
          return low.hasSuffix("helper (renderer).app") || low.hasSuffix("helper (gpu).app")
        }
      }
    }
    cacheLock.withLock { if bundleElectronCache.count >= 256 { bundleElectronCache.removeAll() }; bundleElectronCache[bundlePath] = detected }
    return detected
  }
  static func supportsChromiumAXFlags(pid: pid_t, bundleId: String? = nil) -> Bool {
    let run = NSRunningApplication(processIdentifier: pid), lower = ((bundleId?.isEmpty == false ? bundleId : run?.bundleIdentifier) ?? "").lowercased()
    if lower.contains("wechat") || lower.contains("tencent") { return false }
    if !lower.isEmpty && (chromiumBrowserBundleIds.contains(lower) || lower.contains("chromium") || lower.contains("electron")) { return true }
    return run?.bundleURL.map { isElectronOrCEFBundle(at: $0.path) } ?? false
  }
  @discardableResult static func withEnhancedUIDisabled<T>(pid: pid_t, _ body: () -> T) -> T { withEnhancedUIState(pid: pid, desired: false, body) }
  @discardableResult static func withEnhancedUIEnabled<T>(pid: pid_t, bundleId: String? = nil, _ body: () -> T) -> T { supportsChromiumAXFlags(pid: pid, bundleId: bundleId) ? withEnhancedUIState(pid: pid, desired: true, body) : body() }

  private static func withEnhancedUIState<T>(pid: pid_t, desired: Bool, _ body: () -> T) -> T {
    let attr = "AXEnhancedUserInterface" as CFString
    if !desired, let supported = cacheLock.withLock({ pidEnhancedUICache[pid] }), !supported { return body() }
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.5)
    if cacheLock.withLock({ pidEnhancedUICache[pid] }) == nil {
      var settable: DarwinBoolean = false
      let canSet = (AXUIElementIsAttributeSettable(app, attr, &settable) == .success && settable.boolValue)
      cacheLock.withLock { if pidEnhancedUICache.count >= 256 { pidEnhancedUICache.removeAll() }; pidEnhancedUICache[pid] = canSet }
      if !canSet && !desired { return body() }
    }
    let was = bool(of: app, attribute: attr) == true
    if was != desired { setBool(app, attribute: attr, value: desired) }
    defer { if was != desired { setBool(app, attribute: attr, value: was) } }
    return body()
  }

  /// Tight position skip threshold (`BUG-099a`): absorbs 1pt WindowServer rounding (`<= 1.41pt`)
  /// while guaranteeing a `3pt` old-layout shift (which would collapse a `6pt` gutter to `3pt`) is NEVER skipped.
  static let fastSkipPositionTolerance: CGFloat = 1.5

  /// Pure 0ms/0-IPC fast-settled skip predicate checked BEFORE issuing `AXEnhancedUserInterface` or any AX IPC (`BUG-086`, `BUG-099a`).
  static func isWithinFastSkipTolerance(
    knownPos: CGPoint?, knownSize: CGSize?, targetPos: CGPoint, targetSize: CGSize,
    toleranceW: CGFloat, toleranceH: CGFloat
  ) -> Bool {
    guard let p = knownPos, let s = knownSize,
          p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite,
          targetPos.x.isFinite, targetPos.y.isFinite, targetSize.width.isFinite, targetSize.height.isFinite else {
      return false
    }
    let cleanW = (toleranceW.isFinite && toleranceW >= 1) ? min(64, toleranceW) : WindowCapabilities.defaultSettleTolerance
    let cleanH = (toleranceH.isFinite && toleranceH >= 1) ? min(64, toleranceH) : WindowCapabilities.defaultSettleTolerance
    let posTol = Self.fastSkipPositionTolerance
    let szTolW = max(3, cleanW > 6 ? cleanW : cleanW * 0.5)
    let szTolH = max(3, cleanH > 6 ? cleanH : cleanH * 0.5)
    return hypot(p.x - targetPos.x, p.y - targetPos.y) <= posTol
      && abs(s.width - targetSize.width) <= szTolW
      && abs(s.height - targetSize.height) <= szTolH
  }

  private static func probeSettable(of win: AXUIElement, pid: pid_t) -> (size: Bool, pos: Bool, wid: CGWindowID?) {
    let wid = windowID(of: win), now = CFAbsoluteTimeGetCurrent()
    if let wid, let cached = cacheLock.withLock({ settableCache.get(wid: wid, expectedPid: pid, now: now) }) {
      return (cached.size, cached.pos, wid)
    }
    let szOk = isSizeSettable(of: win), posOk = isPositionSettable(of: win)
    if let wid { cacheLock.withLock { settableCache.put(wid: wid, pid: pid, handle: (szOk, posOk), now: now) } }
    return (szOk, posOk, wid)
  }

  static func applyFrame(
    of win: AXUIElement, pid: pid_t, position targetPos: CGPoint, size targetSize: CGSize,
    knownPos: CGPoint? = nil, knownSize: CGSize? = nil, retryDelayMicros: useconds_t = 14_000, timeoutSeconds: Float = 0.6,
    toleranceW: CGFloat = 6, toleranceH: CGFloat = 6, readBackAfterWrite: Bool = true
  ) -> FrameApplyResult {
    // 0ms / 0-IPC fast settled skip BEFORE AXEnhancedUserInterface or any AX IPC (`BUG-086`).
    if isWithinFastSkipTolerance(knownPos: knownPos, knownSize: knownSize, targetPos: targetPos, targetSize: targetSize, toleranceW: toleranceW, toleranceH: toleranceH) {
      return FrameApplyResult(
        sizeBefore: knownSize, actualPos: knownPos, actualSize: knownSize,
        sizeSettable: true, positionSettable: true, posErr: .success, sizeErr: .success,
        skippedSettled: true
      )
    }
    applyTimeout(win, seconds: timeoutSeconds)
    // Native macOS fullscreen guard (`BUG-087`): never fight macOS native Spaces or poison capabilities.
    if isNativeFullScreen(of: win) {
      let curPos = knownPos ?? position(of: win), curSize = knownSize ?? size(of: win)
      return FrameApplyResult(
        sizeBefore: curSize, actualPos: curPos, actualSize: curSize,
        sizeSettable: false, positionSettable: false, posErr: .cannotComplete, sizeErr: .cannotComplete,
        skippedFullScreen: true
      )
    }
    return withEnhancedUIDisabled(pid: pid) {
      let curPos = knownPos ?? position(of: win), curSize = knownSize ?? size(of: win)
      let probed = probeSettable(of: win, pid: pid)
      let settable = probed.size, posSettable = probed.pos, posTol = min(2.0, max(Self.fastSkipPositionTolerance, min(toleranceW, toleranceH)))
      let szTolW = max(3, toleranceW > 6 ? toleranceW : toleranceW * 0.5)
      let szTolH = max(3, toleranceH > 6 ? toleranceH : toleranceH * 0.5)
      let needPos = posSettable && (curPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > Self.fastSkipPositionTolerance } ?? true)
      let needSize = settable && (curSize.map { abs($0.width - targetSize.width) > szTolW || abs($0.height - targetSize.height) > szTolH } ?? true)
      if !needPos && !needSize {
        return FrameApplyResult(sizeBefore: curSize, actualPos: curPos, actualSize: curSize, sizeSettable: settable, positionSettable: posSettable, posErr: .success, sizeErr: .success, skippedSettled: true)
      }
      let shrinking = curSize.map { targetSize.width < $0.width - 4 || targetSize.height < $0.height - 4 } ?? false
      let crossDisplay: Bool = {
        guard let p = curPos, let s = curSize else { return false }
        let c = CGPoint(x: p.x + s.width * 0.5, y: p.y + s.height * 0.5), d = CGPoint(x: targetPos.x + targetSize.width * 0.5, y: targetPos.y + targetSize.height * 0.5)
        return StageLayout.isCrossDisplayMove(fromDisplayID: displayID(containing: c), toDisplayID: displayID(containing: d), fromCenter: c, toCenter: d)
      }()
      let order = frameWriteOrder(shrinking: shrinking, crossDisplay: crossDisplay)
      var posErr: AXError = .success, sizeErr: AXError = .success
      func write(pos: Bool, sz: Bool) {
        if order == .sizeFirst { if sz { sizeErr = setSize(of: win, to: targetSize) }; if pos { posErr = setPosition(of: win, to: targetPos) } }
        else { if pos { posErr = setPosition(of: win, to: targetPos) }; if sz { sizeErr = setSize(of: win, to: targetSize) } }
        if (posErr == .attributeUnsupported || sizeErr == .attributeUnsupported), let wid = probed.wid {
          cacheLock.withLock { settableCache.remove(wid: wid) }
        }
      }
      write(pos: needPos, sz: needSize)
      if !readBackAfterWrite {
        return FrameApplyResult(sizeBefore: curSize, actualPos: needPos ? targetPos : curPos, actualSize: needSize ? targetSize : curSize, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr)
      }
      var afterPos = position(of: win), afterSize = size(of: win)
      let isPosOff: (CGPoint?) -> Bool = { p in posSettable && (p.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > posTol } ?? false) }
      let isSizeOff: (CGSize?) -> Bool = { s in settable && (s.map { abs($0.width - targetSize.width) > toleranceW || abs($0.height - targetSize.height) > toleranceH } ?? false) }
      var posOff = isPosOff(afterPos), sizeOff = isSizeOff(afterSize)
      // Adaptive fast-path convergence (`BUG-086`): 0ms sleep when first write already landed;
      // otherwise 4ms quick settle check -> corrective write -> optional <=10ms confirmation.
      if (posOff || sizeOff) && retryDelayMicros > 0 {
        let step1 = min(useconds_t(4_000), retryDelayMicros)
        usleep(step1)
        afterPos = position(of: win); afterSize = size(of: win)
        posOff = isPosOff(afterPos); sizeOff = isSizeOff(afterSize)
        if posOff || sizeOff {
          write(pos: posOff || sizeOff, sz: sizeOff)
          afterPos = position(of: win); afterSize = size(of: win)
          posOff = isPosOff(afterPos); sizeOff = isSizeOff(afterSize)
          if (posOff || sizeOff) && retryDelayMicros > step1 {
            let step2 = min(useconds_t(10_000), retryDelayMicros - step1)
            if step2 > 0 {
              usleep(step2)
              afterPos = position(of: win); afterSize = size(of: win)
              if isPosOff(afterPos) && !isSizeOff(afterSize) {
                posErr = setPosition(of: win, to: targetPos)
                afterPos = position(of: win)
              }
            }
          }
        }
      }
      return FrameApplyResult(sizeBefore: curSize, actualPos: afterPos, actualSize: afterSize, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr)
    }
  }

  static func position(of win: AXUIElement) -> CGPoint? { var pt = CGPoint.zero; return readAXValue(of: win, attr: kAXPositionAttribute as CFString, type: .cgPoint, into: &pt) ? pt : nil }
  static func size(of win: AXUIElement) -> CGSize? { var sz = CGSize.zero; return readAXValue(of: win, attr: kAXSizeAttribute as CFString, type: .cgSize, into: &sz) ? sz : nil }
  private static func readAXValue<T>(of win: AXUIElement, attr: CFString, type: AXValueType, into out: inout T) -> Bool {
    var val: CFTypeRef?; guard AXUIElementCopyAttributeValue(win, attr, &val) == .success, let axVal = val, CFGetTypeID(axVal) == AXValueGetTypeID() else { return false }
    return withUnsafeMutableBytes(of: &out) { AXValueGetValue(unsafeBitCast(axVal, to: AXValue.self), type, $0.baseAddress!) }
  }
  static func bool(of elem: AXUIElement, attribute: CFString) -> Bool? { var val: CFTypeRef?; return AXUIElementCopyAttributeValue(elem, attribute, &val) == .success ? (val as? NSNumber)?.boolValue : nil }
  @discardableResult static func setPosition(of win: AXUIElement, to pt: CGPoint) -> AXError { var v = pt; return AXValueCreate(.cgPoint, &v).map { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, $0) } ?? .failure }
  @discardableResult static func setSize(of win: AXUIElement, to size: CGSize) -> AXError { var v = size; return AXValueCreate(.cgSize, &v).map { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, $0) } ?? .failure }
  static func setBool(_ elem: AXUIElement, attribute: CFString, value: Bool) { _ = AXUIElementSetAttributeValue(elem, attribute, value ? kCFBooleanTrue : kCFBooleanFalse) }
}
