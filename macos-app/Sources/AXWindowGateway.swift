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
    init(sizeBefore: CGSize?, actualPos: CGPoint?, actualSize: CGSize?, sizeSettable: Bool, positionSettable: Bool = true, posErr: AXError, sizeErr: AXError) {
      self.sizeBefore = sizeBefore; self.actualPos = actualPos; self.actualSize = actualSize
      self.sizeSettable = sizeSettable; self.positionSettable = positionSettable; self.posErr = posErr; self.sizeErr = sizeErr
    }
  }
  struct WindowAXMetadata: Equatable, Sendable {
    let windowId: CGWindowID?; let role, subrole: String
    let isModal, isSheet, isDialogOrFloating, hasParentWindow, isMainCandidate, sizeSettable, positionSettable: Bool
  }

  private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
  private static let axGetWindowFn: AXGetWindowFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: AXGetWindowFn.self) }
  private static let cacheLock = NSLock()
  private static var handleCache = AXWindowHandleCache<AXUIElement>(), bundleElectronCache: [String: Bool] = [:], pidEnhancedUICache: [pid_t: Bool] = [:]
  private static let chromiumBrowserBundleIds: Set<String> = [
    "com.google.chrome", "com.brave.browser", "com.microsoft.edgemac", "company.thebrowser.browser",
    "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.vscodium", "com.openai.atlas",
  ]
  private static let electronFrameworkNames = ["Electron Framework.framework", "Chromium Embedded Framework.framework", "nwjs Framework.framework", "CEF.framework"]

  static var hasPrivateWindowIDSymbol: Bool { axGetWindowFn != nil }
  static func windowID(of win: AXUIElement) -> CGWindowID? { guard let fn = axGetWindowFn else { return nil }; var wid: CGWindowID = 0; return (fn(win, &wid) == .success && wid != 0) ? wid : nil }
  static func invalidateCache(forPid pid: pid_t) { cacheLock.withLock { handleCache.invalidate(pid: pid); pidEnhancedUICache.removeValue(forKey: pid) } }
  static func clearWindowCache() { cacheLock.withLock { handleCache.clear(); pidEnhancedUICache.removeAll(); bundleElectronCache.removeAll() } }
  static func applyTimeout(_ elem: AXUIElement, seconds: Float = 0.6) { _ = AXUIElementSetMessagingTimeout(elem, seconds) }
  static func asAXElement(_ ref: CFTypeRef?) -> AXUIElement? { guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }; return unsafeBitCast(ref, to: AXUIElement.self) }
  static func readFrame(of element: AXUIElement) -> CGRect? { guard let pos = position(of: element), let sz = size(of: element) else { return nil }; return CGRect(origin: pos, size: sz) }
  static func frameWriteOrder(shrinking: Bool, crossDisplay: Bool) -> FrameWriteOrder { _ = crossDisplay; return shrinking ? .sizeFirst : .positionFirst }
  static func displayID(containing point: CGPoint) -> UInt32? { var did: CGDirectDisplayID = 0, count: UInt32 = 0; return (CGGetDisplaysWithPoint(point, 1, &did, &count) == .success && count > 0) ? did : nil }

  static func findWindow(pid: pid_t, windowTitle: String? = nil, boundsHint: CGRect? = nil, windowId: Int? = nil, excluding: [AXUIElement] = []) -> AXUIElement? {
    let isExcluded: (AXUIElement) -> Bool = { el in excluding.contains { CFEqual($0, el) } }, now = CFAbsoluteTimeGetCurrent()
    if let wid = windowId, wid > 0 {
      let cgWid = CGWindowID(wid)
      if let cached = cacheLock.withLock({ handleCache.get(wid: cgWid, expectedPid: pid, now: now) }), !isExcluded(cached) {
        applyTimeout(cached, seconds: 0.5)
        if position(of: cached) != nil, (windowID(of: cached) ?? cgWid) == cgWid { return cached }
        cacheLock.withLock { handleCache.remove(wid: cgWid) }
      }
    }
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.6); var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &val) == .success, let wins = val as? [AXUIElement], !wins.isEmpty else { return nil }
    var exactByWid: AXUIElement?, candidates: [(win: AXUIElement, subrole: String, frame: CGRect)] = [], fallback: [(win: AXUIElement, subrole: String, frame: CGRect)] = []
    for win in wins {
      applyTimeout(win, seconds: 0.5); let wid = windowID(of: win)
      if let wid { cacheLock.withLock { handleCache.put(wid: wid, pid: pid, handle: win, now: now) } }
      guard !isExcluded(win) else { continue }
      let subrole = string(of: win, attribute: kAXSubroleAttribute as CFString) ?? ""; if subrole == "AXDesktop" { continue }
      if let targetWid = windowId, targetWid > 0, wid == CGWindowID(targetWid) { exactByWid = win }
      guard let sz = size(of: win) else { continue }
      let entry = (win, subrole, CGRect(origin: (boundsHint != nil || exactByWid == nil) ? (position(of: win) ?? .zero) : .zero, size: sz))
      if StageLayout.isManageableWindowSize(width: sz.width, height: sz.height), !(title(of: win) == "Window" && hasSharingIndicatorChild(win)) { candidates.append(entry) }
      else if boundsHint != nil { fallback.append(entry) }
    }
    if let exactByWid { return exactByWid }
    let pool = !candidates.isEmpty ? candidates : fallback; guard !pool.isEmpty else { return nil }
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
    let isDlg = isModal || subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow" || role == "AXPopover"
    var parentRef: CFTypeRef?
    let hasParent = (AXUIElementCopyAttributeValue(win, kAXParentAttribute as CFString, &parentRef) == .success) && (asAXElement(parentRef).flatMap { string(of: $0, attribute: kAXRoleAttribute as CFString) } == (kAXWindowRole as String))
    return WindowAXMetadata(windowId: wid, role: role, subrole: subrole, isModal: isModal, isSheet: isSheet, isDialogOrFloating: isDlg, hasParentWindow: hasParent, isMainCandidate: !isSheet && !isDlg && (subrole == "AXStandardWindow" || (role == (kAXWindowRole as String) && subrole.isEmpty)), sizeSettable: isSizeSettable(of: win), positionSettable: isPositionSettable(of: win))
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
    let detected = electronFrameworkNames.contains { fm.fileExists(atPath: (fwDir as NSString).appendingPathComponent($0)) }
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

  static func applyFrame(
    of win: AXUIElement, pid: pid_t, position targetPos: CGPoint, size targetSize: CGSize,
    knownPos: CGPoint? = nil, knownSize: CGSize? = nil, retryDelayMicros: useconds_t = 35_000, timeoutSeconds: Float = 0.6,
    toleranceW: CGFloat = 6, toleranceH: CGFloat = 6, readBackAfterWrite: Bool = true
  ) -> FrameApplyResult {
    applyTimeout(win, seconds: timeoutSeconds)
    return withEnhancedUIDisabled(pid: pid) {
      let curPos = knownPos ?? position(of: win), curSize = knownSize ?? size(of: win)
      let settable = isSizeSettable(of: win), posSettable = isPositionSettable(of: win), posTol = max(3, min(toleranceW, toleranceH))
      let needPos = posSettable && (curPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > 3 } ?? true)
      let needSize = settable && (curSize.map { abs($0.width - targetSize.width) > max(3, toleranceW * 0.5) || abs($0.height - targetSize.height) > max(3, toleranceH * 0.5) } ?? true)
      if !needPos && !needSize { return FrameApplyResult(sizeBefore: curSize, actualPos: curPos, actualSize: curSize, sizeSettable: settable, positionSettable: posSettable, posErr: .success, sizeErr: .success) }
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
      }
      write(pos: needPos, sz: needSize)
      if !readBackAfterWrite {
        return FrameApplyResult(sizeBefore: curSize, actualPos: needPos ? targetPos : curPos, actualSize: needSize ? targetSize : curSize, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr)
      }
      var afterPos = position(of: win), afterSize = size(of: win)
      let posOff = posSettable && (afterPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > posTol } ?? false)
      let sizeOff = settable && (afterSize.map { abs($0.width - targetSize.width) > toleranceW || abs($0.height - targetSize.height) > toleranceH } ?? false)
      if (posOff || sizeOff) && retryDelayMicros > 0 { usleep(retryDelayMicros); write(pos: posOff || sizeOff, sz: sizeOff); afterPos = position(of: win); afterSize = size(of: win) }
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
