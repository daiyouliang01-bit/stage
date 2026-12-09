import Cocoa

struct AXWindowHandleCache<Handle> {
  private struct Entry { let pid: pid_t; let handle: Handle; let storedAt: Double; var lastUsed: Double }
  let capacity: Int, ttlSeconds: Double; private var entries: [CGWindowID: Entry] = [:]; var count: Int { entries.count }
  init(capacity: Int = 256, ttlSeconds: Double = 120.0) { self.capacity = max(1, capacity); self.ttlSeconds = max(1.0, ttlSeconds) }
  mutating func get(wid: CGWindowID, expectedPid: pid_t, now: Double) -> Handle? {
    guard var e = entries[wid] else { return nil }; if e.pid != expectedPid || (now - e.storedAt) > ttlSeconds || (now - e.storedAt) < 0 { entries.removeValue(forKey: wid); return nil }
    e.lastUsed = now; entries[wid] = e; return e.handle
  }
  mutating func put(wid: CGWindowID, pid: pid_t, handle: Handle, now: Double) {
    guard wid != 0, pid > 0 else { return }; entries[wid] = Entry(pid: pid, handle: handle, storedAt: now, lastUsed: now)
    while entries.count > capacity, let k = entries.min(by: { $0.value.lastUsed != $1.value.lastUsed ? $0.value.lastUsed < $1.value.lastUsed : $0.key < $1.key })?.key { entries.removeValue(forKey: k) }
  }
  mutating func remove(wid: CGWindowID) { entries.removeValue(forKey: wid) }
  mutating func invalidate(pid: pid_t) { entries = entries.filter { $0.value.pid != pid } }
  mutating func clear() { entries.removeAll() }
}

enum AXWindowGateway {
  enum FrameWriteOrder: Equatable, Sendable { case sizeFirst, positionFirst }
  struct FrameApplyResult { var sizeBefore: CGSize?, actualPos: CGPoint?, actualSize: CGSize?; var sizeSettable: Bool, positionSettable = true, posErr: AXError, sizeErr: AXError, skippedSettled = false, skippedFullScreen = false }
  struct WindowAXMetadata: Equatable, Sendable {
    var windowId: CGWindowID?, role: String, subrole: String, title: String = "", frame: CGRect? = nil
    var isModal: Bool, isSheet: Bool, isDialogOrFloating: Bool, hasParentWindow: Bool, isMainCandidate: Bool
    var hasCloseButton = false, hasZoomButton = false, hasMinimizeButton = false, hasFullScreenButton = false, isMinimized = false, isFullScreen = false, sizeSettable: Bool, positionSettable: Bool, isUtilityPalette = false
  }
  private struct AXAttrBag {
    let elem: AXUIElement, map: [CFString: AnyObject]?
    func raw(_ k: CFString) -> AnyObject? { map != nil ? map![k] : axAttr(elem, k) }
    func str(_ k: CFString) -> String? { raw(k).flatMap { CFGetTypeID($0) == CFStringGetTypeID() ? ($0 as? String) : nil } }
    func bool(_ k: CFString) -> Bool? { raw(k).flatMap { (CFGetTypeID($0) == CFBooleanGetTypeID() || CFGetTypeID($0) == CFNumberGetTypeID()) ? ($0 as? NSNumber)?.boolValue : nil } }
    func val<T>(_ k: CFString, _ t: AXValueType, _ z: T) -> T? { unpackAXValue(raw(k), t, z) }
  }
  private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
  private static let axGetWindowFn: AXGetWindowFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: AXGetWindowFn.self) }, cacheLock = NSLock()
  private static var handleCache = AXWindowHandleCache<AXUIElement>(), settableCache = AXWindowHandleCache<(size: Bool, pos: Bool)>(capacity: 256, ttlSeconds: 30.0)
  private static var classCache = AXWindowHandleCache<WindowClass>(capacity: 256, ttlSeconds: 30.0), bundleElectronCache: [String: Bool] = [:], pidEnhancedUICache: [pid_t: Bool] = [:]
  private static let inspectAttrKeys: [CFString] = [kAXRoleAttribute, kAXSubroleAttribute, kAXModalAttribute, kAXMainAttribute, kAXTitleAttribute, kAXSizeAttribute, kAXPositionAttribute, kAXParentAttribute, kAXCloseButtonAttribute, kAXZoomButtonAttribute, kAXMinimizeButtonAttribute, "AXFullScreenButton", kAXMinimizedAttribute, "AXFullScreen"].map { $0 as CFString }
  private static let chromiumBrowserBundleIds: Set<String> = ["com.google.chrome", "com.brave.browser", "com.microsoft.edgemac", "company.thebrowser.browser", "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.vscodium", "com.openai.atlas"]
  private static let electronFrameworkNames = ["Electron Framework.framework", "Chromium Embedded Framework.framework", "nwjs Framework.framework", "CEF.framework"]
  static let fastSkipPositionTolerance: CGFloat = 1.5; static var hasPrivateWindowIDSymbol: Bool { axGetWindowFn != nil }

  static func windowID(of win: AXUIElement) -> CGWindowID? { guard let fn = axGetWindowFn else { return nil }; var wid: CGWindowID = 0; return (fn(win, &wid) == .success && wid != 0) ? wid : nil }
  static func cachedWindowClass(wid: CGWindowID, pid: pid_t, now: Double = CFAbsoluteTimeGetCurrent()) -> WindowClass? { cacheLock.withLock { classCache.get(wid: wid, expectedPid: pid, now: now) } }
  static func cacheWindowClass(_ cls: WindowClass, wid: CGWindowID, pid: pid_t, now: Double = CFAbsoluteTimeGetCurrent()) { cacheLock.withLock { classCache.put(wid: wid, pid: pid, handle: cls, now: now) } }
  static func invalidateCache(forPid pid: pid_t) { cacheLock.withLock { handleCache.invalidate(pid: pid); settableCache.invalidate(pid: pid); classCache.invalidate(pid: pid); pidEnhancedUICache.removeValue(forKey: pid) }; invalidateSnapshotCache() }
  static func clearWindowCache() { cacheLock.withLock { handleCache.clear(); settableCache.clear(); classCache.clear(); pidEnhancedUICache.removeAll(); bundleElectronCache.removeAll() }; invalidateSnapshotCache() }
  static func invalidateSnapshotCache() { CGWindowSnapshot.invalidateCache() }
  static func applyTimeout(_ elem: AXUIElement, seconds: Float = 0.6) { _ = AXUIElementSetMessagingTimeout(elem, seconds) }
  static func asAXElement(_ ref: CFTypeRef?) -> AXUIElement? { guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }; return unsafeBitCast(ref, to: AXUIElement.self) }
  static func frameWriteOrder(shrinking: Bool, crossDisplay: Bool) -> FrameWriteOrder { _ = crossDisplay; return shrinking ? .sizeFirst : .positionFirst }
  static func displayID(containing point: CGPoint) -> UInt32? { var did: CGDirectDisplayID = 0, n: UInt32 = 0; return (CGGetDisplaysWithPoint(point, 1, &did, &n) == .success && n > 0) ? did : nil }
  private static func sizeTol(_ t: CGFloat) -> CGFloat { max(3, t > 6 ? t : t * 0.5) }
  private static func rectDist(_ a: CGRect, _ b: CGRect) -> CGFloat { abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) }

  private static func axAttr<T>(_ elem: AXUIElement, _ attr: CFString) -> T? { var val: CFTypeRef?; return AXUIElementCopyAttributeValue(elem, attr, &val) == .success ? (val as? T) : nil }
  private static func batchAttrs(_ elem: AXUIElement, _ attrs: [CFString]) -> AXAttrBag {
    var out: CFArray?; guard AXUIElementCopyMultipleAttributeValues(elem, attrs as CFArray, [], &out) == .success, let arr = out as? [AnyObject], arr.count == attrs.count else { return AXAttrBag(elem: elem, map: nil) }
    return AXAttrBag(elem: elem, map: Dictionary(uniqueKeysWithValues: zip(attrs, arr)))
  }
  private static func unpackAXValue<T>(_ ref: AnyObject?, _ type: AXValueType, _ initial: T) -> T? {
    guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }; let ax = unsafeBitCast(ref, to: AXValue.self); guard AXValueGetType(ax) == type else { return nil }
    var out = initial; return withUnsafeMutableBytes(of: &out) { AXValueGetValue(ax, type, $0.baseAddress!) } ? out : nil
  }
  private static func isSettable(_ el: AXUIElement, _ attr: CFString) -> Bool { var ok: DarwinBoolean = false; return AXUIElementIsAttributeSettable(el, attr, &ok) == .success && ok.boolValue }
  private static func setAXValue<T>(_ win: AXUIElement, _ attr: CFString, _ type: AXValueType, _ value: T) -> AXError { var v = value; return withUnsafeBytes(of: &v) { AXValueCreate(type, $0.baseAddress!) }.map { AXUIElementSetAttributeValue(win, attr, $0) } ?? .failure }
  static func title(of win: AXUIElement) -> String? { string(of: win, attribute: kAXTitleAttribute as CFString) }
  static func string(of elem: AXUIElement, attribute: CFString) -> String? { axAttr(elem, attribute) }
  static func bool(of elem: AXUIElement, attribute: CFString) -> Bool? { (axAttr(elem, attribute) as NSNumber?)?.boolValue }
  static func position(of win: AXUIElement) -> CGPoint? { unpackAXValue(axAttr(win, kAXPositionAttribute as CFString), .cgPoint, .zero) }
  static func size(of win: AXUIElement) -> CGSize? { unpackAXValue(axAttr(win, kAXSizeAttribute as CFString), .cgSize, .zero) }
  static func isMinimized(of win: AXUIElement) -> Bool { bool(of: win, attribute: kAXMinimizedAttribute as CFString) == true }
  static func isNativeFullScreen(of win: AXUIElement) -> Bool { bool(of: win, attribute: "AXFullScreen" as CFString) == true }
  static func isSizeSettable(of win: AXUIElement) -> Bool { isSettable(win, kAXSizeAttribute as CFString) }
  static func isPositionSettable(of win: AXUIElement) -> Bool { isSettable(win, kAXPositionAttribute as CFString) }
  @discardableResult static func setPosition(of win: AXUIElement, to pt: CGPoint) -> AXError { let err = setAXValue(win, kAXPositionAttribute as CFString, .cgPoint, pt); invalidateSnapshotCache(); return err }
  @discardableResult static func setSize(of win: AXUIElement, to size: CGSize) -> AXError { let err = setAXValue(win, kAXSizeAttribute as CFString, .cgSize, size); invalidateSnapshotCache(); return err }
  @discardableResult static func performRaise(of win: AXUIElement, makeMain: Bool = false, focus: Bool = false) -> AXError {
    if makeMain { setBool(win, attribute: kAXMainAttribute as CFString, value: true) }
    if focus { setBool(win, attribute: kAXFocusedAttribute as CFString, value: true) }
    let err = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    invalidateSnapshotCache()
    return err
  }
  static func setBool(_ elem: AXUIElement, attribute: CFString, value: Bool) { _ = AXUIElementSetAttributeValue(elem, attribute, value ? kCFBooleanTrue : kCFBooleanFalse) }
  static func readFrame(of element: AXUIElement) -> CGRect? { let b = batchAttrs(element, [kAXPositionAttribute as CFString, kAXSizeAttribute as CFString]); return b.val(kAXPositionAttribute as CFString, .cgPoint, CGPoint.zero).flatMap { p in b.val(kAXSizeAttribute as CFString, .cgSize, CGSize.zero).map { CGRect(origin: p, size: $0) } } }

  /// Single-call 14-attribute AX inspection with cached settable probe & `AXWindow` role guard.
  static func batchInspect(_ win: AXUIElement, pid: pid_t = 0, includeSettable: Bool = true) -> WindowAXMetadata {
    applyTimeout(win, seconds: 0.4); let b = batchAttrs(win, inspectAttrKeys)
    let role = b.str(kAXRoleAttribute as CFString) ?? "", sub = b.str(kAXSubroleAttribute as CFString) ?? "", isModal = b.bool(kAXModalAttribute as CFString) == true, isMain = b.bool(kAXMainAttribute as CFString) == true
    let title = b.str(kAXTitleAttribute as CFString) ?? "", sz = b.val(kAXSizeAttribute as CFString, .cgSize, CGSize.zero), pos = b.val(kAXPositionAttribute as CFString, .cgPoint, CGPoint.zero)
    let frame = (pos != nil && sz != nil) ? CGRect(origin: pos!, size: sz!) : nil, effSz = sz ?? CGSize(width: 240, height: 240)
    let hasParent = (sub != "AXStandardWindow") && (asAXElement(b.raw(kAXParentAttribute as CFString)).flatMap { string(of: $0, attribute: kAXRoleAttribute as CFString) } == (kAXWindowRole as String))
    let isSheet = (sub == "AXSheet" || role == "AXSheet"), pal = isUtilityPalette(subrole: sub, role: role, isModal: isModal, isMain: isMain, hasTitle: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, size: effSz)
    let isDlg = !pal && (isModal || ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow"].contains(sub) || role == "AXPopover")
    var rPid = pid; if rPid <= 0 { _ = AXUIElementGetPid(win, &rPid) }; let probed = includeSettable ? probeSettable(of: win, pid: rPid) : (true, true, windowID(of: win))
    let isMainCand = !isSheet && !isDlg && !pal && (sub == "AXStandardWindow" || (role == (kAXWindowRole as String) && sub.isEmpty))
    return WindowAXMetadata(windowId: probed.2, role: role, subrole: sub, title: title, frame: frame, isModal: isModal, isSheet: isSheet, isDialogOrFloating: isDlg, hasParentWindow: hasParent, isMainCandidate: isMainCand, hasCloseButton: asAXElement(b.raw(kAXCloseButtonAttribute as CFString)) != nil, hasZoomButton: asAXElement(b.raw(kAXZoomButtonAttribute as CFString)) != nil, hasMinimizeButton: asAXElement(b.raw(kAXMinimizeButtonAttribute as CFString)) != nil, hasFullScreenButton: asAXElement(b.raw("AXFullScreenButton" as CFString)) != nil, isMinimized: b.bool(kAXMinimizedAttribute as CFString) == true, isFullScreen: b.bool("AXFullScreen" as CFString) == true, sizeSettable: probed.0, positionSettable: probed.1, isUtilityPalette: pal)
  }
  static func inspectWindow(_ win: AXUIElement) -> WindowAXMetadata { batchInspect(win) }

  static func findWindow(pid: pid_t, windowTitle: String? = nil, boundsHint: CGRect? = nil, windowId: Int? = nil, excluding: [AXUIElement] = []) -> AXUIElement? {
    let isExcluded: (AXUIElement) -> Bool = { el in excluding.contains { CFEqual($0, el) } }, now = CFAbsoluteTimeGetCurrent()
    if let wid = windowId, wid > 0, let c = cacheLock.withLock({ handleCache.get(wid: CGWindowID(wid), expectedPid: pid, now: now) }), !isExcluded(c) {
      applyTimeout(c, seconds: 0.5); if position(of: c) != nil, (windowID(of: c) ?? CGWindowID(wid)) == CGWindowID(wid) { return c }
      cacheLock.withLock { handleCache.remove(wid: CGWindowID(wid)); settableCache.remove(wid: CGWindowID(wid)); classCache.remove(wid: CGWindowID(wid)) }
    }
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.6); guard let wins: [AXUIElement] = axAttr(app, kAXWindowsAttribute as CFString), !wins.isEmpty else { return nil }
    var pairs: [(AXUIElement, CGWindowID?)] = wins.map { win in applyTimeout(win, seconds: 0.5); let w = windowID(of: win); if let w { cacheLock.withLock { handleCache.put(wid: w, pid: pid, handle: win, now: now) } }; return (win, w) }
    if let tw = windowId, tw > 0, let idx = pairs.firstIndex(where: { $0.1 == CGWindowID(tw) }), idx > 0 { pairs.insert(pairs.remove(at: idx), at: 0) }
    var exactPal: AXUIElement?, buckets = [[(win: AXUIElement, subrole: String, title: String, frame: CGRect)]](repeating: [], count: 4)
    for (win, wid) in pairs where !isExcluded(win) {
      let m = batchInspect(win, pid: pid, includeSettable: false); guard m.subrole != "AXDesktop", m.role.isEmpty || m.role == (kAXWindowRole as String), let frame = m.frame else { continue }
      if let tw = windowId, tw > 0, wid == CGWindowID(tw) { if !m.isUtilityPalette { return win }; exactPal = win; continue }
      let entry = (win, m.subrole, m.title, frame)
      if StageLayout.isManageableWindowSize(width: frame.width, height: frame.height), !(m.title == "Window" && hasSharingIndicatorChild(win)) {
        buckets[(m.isUtilityPalette || m.isDialogOrFloating || m.isSheet) ? 2 : (m.subrole == "AXStandardWindow" ? 0 : 1)].append(entry)
      } else if boundsHint != nil { buckets[3].append(entry) }
    }
    if let exact = exactPal, buckets[0].isEmpty && buckets[1].isEmpty { return exact }
    guard let pool = buckets.first(where: { !$0.isEmpty }) else { return nil }
    if let raw = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty, case let hits = pool.filter({ $0.title == raw }), !hits.isEmpty {
      return (hits.count > 1 ? boundsHint.flatMap { bh in hits.min { rectDist($0.frame, bh) < rectDist($1.frame, bh) } } : hits.first)?.win ?? hits[0].win
    }
    return boundsHint.flatMap { bh in pool.min { rectDist($0.frame, bh) < rectDist($1.frame, bh) }?.win } ?? (pool.first { $0.subrole == "AXStandardWindow" } ?? pool.first)?.win
  }

  private static func probeEnhancedUISettable(pid: pid_t, app: AXUIElement) -> Bool {
    if let c = cacheLock.withLock({ pidEnhancedUICache[pid] }) { return c }
    let ok = isSettable(app, "AXEnhancedUserInterface" as CFString); cacheLock.withLock { if pidEnhancedUICache.count >= 256 { pidEnhancedUICache.removeAll() }; pidEnhancedUICache[pid] = ok }; return ok
  }
  static func prewarmWindowHandle(pid: pid_t, windowId: Int? = nil, windowTitle: String? = nil, boundsHint: CGRect? = nil) {
    guard pid > 0 else { return }; _ = supportsChromiumAXFlags(pid: pid); let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.35); _ = probeEnhancedUISettable(pid: pid, app: app)
    if let win = findWindow(pid: pid, windowTitle: windowTitle, boundsHint: boundsHint, windowId: windowId) { applyTimeout(win, seconds: 0.35); _ = probeSettable(of: win, pid: pid) }
  }
  static func findMenuItem(root: AXUIElement, maxDepth: Int = 8, predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    guard maxDepth >= 0, let kids: [AXUIElement] = axAttr(root, kAXChildrenAttribute as CFString) else { return nil }
    for c in kids { if predicate(c) { return c }; if let h = findMenuItem(root: c, maxDepth: maxDepth - 1, predicate: predicate) { return h } }; return nil
  }
  private static func hasSharingIndicatorChild(_ win: AXUIElement) -> Bool { (axAttr(win, kAXChildrenAttribute as CFString) as [AXUIElement]?).map { $0.count <= 2 && $0.contains { title(of: $0) == "WindowSharingSessionButton" } } ?? false }
  static func windowsDiagnostic(pid: pid_t) -> String { var v: CFTypeRef?; let a = AXUIElementCreateApplication(pid); applyTimeout(a, seconds: 0.6); return "ax=\(AXUIElementCopyAttributeValue(a, kAXWindowsAttribute as CFString, &v).rawValue) n=\((v as? [AXUIElement])?.count ?? -1)" }
  static func isElectronOrCEFBundle(at bundlePath: String) -> Bool {
    guard !bundlePath.isEmpty else { return false }; if let cached = cacheLock.withLock({ bundleElectronCache[bundlePath] }) { return cached }
    let fwDir = (bundlePath as NSString).appendingPathComponent("Contents/Frameworks"), fm = FileManager.default
    var detected = electronFrameworkNames.contains { fm.fileExists(atPath: (fwDir as NSString).appendingPathComponent($0)) } || fm.fileExists(atPath: (bundlePath as NSString).appendingPathComponent("Contents/Resources/app.asar"))
    if !detected, let entries = try? fm.contentsOfDirectory(atPath: fwDir) { detected = entries.contains { let l = $0.lowercased(); return l.hasSuffix("helper (renderer).app") || l.hasSuffix("helper (gpu).app") } }
    cacheLock.withLock { if bundleElectronCache.count >= 256 { bundleElectronCache.removeAll() }; bundleElectronCache[bundlePath] = detected }; return detected
  }
  static func supportsChromiumAXFlags(pid: pid_t, bundleId: String? = nil) -> Bool {
    let run = NSRunningApplication(processIdentifier: pid), lower = ((bundleId?.isEmpty == false ? bundleId : run?.bundleIdentifier) ?? "").lowercased()
    guard !lower.contains("wechat"), !lower.contains("tencent") else { return false }
    return (!lower.isEmpty && (chromiumBrowserBundleIds.contains(lower) || lower.contains("chromium") || lower.contains("electron"))) || (run?.bundleURL.map { isElectronOrCEFBundle(at: $0.path) } ?? false)
  }
  @discardableResult static func withEnhancedUIDisabled<T>(pid: pid_t, _ body: () -> T) -> T { withEnhancedUIState(pid: pid, desired: false, body) }
  @discardableResult static func withEnhancedUIEnabled<T>(pid: pid_t, bundleId: String? = nil, _ body: () -> T) -> T { supportsChromiumAXFlags(pid: pid, bundleId: bundleId) ? withEnhancedUIState(pid: pid, desired: true, body) : body() }
  private static func withEnhancedUIState<T>(pid: pid_t, desired: Bool, _ body: () -> T) -> T {
    let attr = "AXEnhancedUserInterface" as CFString; if !desired, cacheLock.withLock({ pidEnhancedUICache[pid] }) == false { return body() }
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.5); if !probeEnhancedUISettable(pid: pid, app: app) && !desired { return body() }
    let was = bool(of: app, attribute: attr) == true; if was != desired { setBool(app, attribute: attr, value: desired) }; defer { if was != desired { setBool(app, attribute: attr, value: was) } }; return body()
  }

  static func isWithinFastSkipTolerance(knownPos: CGPoint?, knownSize: CGSize?, targetPos: CGPoint, targetSize: CGSize, toleranceW: CGFloat, toleranceH: CGFloat) -> Bool {
    guard let p = knownPos, let s = knownSize, p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite, targetPos.x.isFinite, targetPos.y.isFinite, targetSize.width.isFinite, targetSize.height.isFinite else { return false }
    let cw = (toleranceW.isFinite && toleranceW >= 1) ? min(64, toleranceW) : WindowCapabilities.defaultSettleTolerance, ch = (toleranceH.isFinite && toleranceH >= 1) ? min(64, toleranceH) : WindowCapabilities.defaultSettleTolerance
    return hypot(p.x - targetPos.x, p.y - targetPos.y) <= Self.fastSkipPositionTolerance && abs(s.width - targetSize.width) <= sizeTol(cw) && abs(s.height - targetSize.height) <= sizeTol(ch)
  }
  private static func probeSettable(of win: AXUIElement, pid: pid_t) -> (size: Bool, pos: Bool, wid: CGWindowID?) {
    let wid = windowID(of: win), now = CFAbsoluteTimeGetCurrent()
    if let wid, pid > 0, let c = cacheLock.withLock({ settableCache.get(wid: wid, expectedPid: pid, now: now) }) { return (c.size, c.pos, wid) }
    let res = (isSizeSettable(of: win), isPositionSettable(of: win)); if let wid, pid > 0 { cacheLock.withLock { settableCache.put(wid: wid, pid: pid, handle: res, now: now) } }; return (res.0, res.1, wid)
  }
  static func applyFrame(of win: AXUIElement, pid: pid_t, position targetPos: CGPoint, size targetSize: CGSize, knownPos: CGPoint? = nil, knownSize: CGSize? = nil, retryDelayMicros: useconds_t = 14_000, timeoutSeconds: Float = 0.6, toleranceW: CGFloat = 6, toleranceH: CGFloat = 6, readBackAfterWrite: Bool = true) -> FrameApplyResult {
    if isWithinFastSkipTolerance(knownPos: knownPos, knownSize: knownSize, targetPos: targetPos, targetSize: targetSize, toleranceW: toleranceW, toleranceH: toleranceH) { return FrameApplyResult(sizeBefore: knownSize, actualPos: knownPos, actualSize: knownSize, sizeSettable: true, posErr: .success, sizeErr: .success, skippedSettled: true) }
    applyTimeout(win, seconds: timeoutSeconds)
    if isNativeFullScreen(of: win) { let cur = (knownPos != nil && knownSize != nil) ? CGRect(origin: knownPos!, size: knownSize!) : readFrame(of: win); return FrameApplyResult(sizeBefore: cur?.size, actualPos: cur?.origin, actualSize: cur?.size, sizeSettable: false, positionSettable: false, posErr: .cannotComplete, sizeErr: .cannotComplete, skippedFullScreen: true) }
    return withEnhancedUIDisabled(pid: pid) {
      let fb = (knownPos == nil || knownSize == nil) ? readFrame(of: win) : nil, curPos = knownPos ?? fb?.origin, curSize = knownSize ?? fb?.size
      let probed = probeSettable(of: win, pid: pid), settable = probed.size, posSettable = probed.pos, posTol = min(2.0, max(Self.fastSkipPositionTolerance, min(toleranceW, toleranceH)))
      let needPos = posSettable && (curPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > Self.fastSkipPositionTolerance } ?? true)
      let needSize = settable && (curSize.map { abs($0.width - targetSize.width) > sizeTol(toleranceW) || abs($0.height - targetSize.height) > sizeTol(toleranceH) } ?? true)
      if !needPos && !needSize { return FrameApplyResult(sizeBefore: curSize, actualPos: curPos, actualSize: curSize, sizeSettable: settable, positionSettable: posSettable, posErr: .success, sizeErr: .success, skippedSettled: true) }
      let shrinking = curSize.map { targetSize.width < $0.width - 4 || targetSize.height < $0.height - 4 } ?? false
      let crossDisplay = curPos.flatMap { p in curSize.map { s in (CGPoint(x: p.x + s.width * 0.5, y: p.y + s.height * 0.5), CGPoint(x: targetPos.x + targetSize.width * 0.5, y: targetPos.y + targetSize.height * 0.5)) } }.map { StageLayout.isCrossDisplayMove(fromDisplayID: displayID(containing: $0.0), toDisplayID: displayID(containing: $0.1), fromCenter: $0.0, toCenter: $0.1) } ?? false
      let order = frameWriteOrder(shrinking: shrinking, crossDisplay: crossDisplay); var posErr: AXError = .success, sizeErr: AXError = .success
      func write(pos: Bool, sz: Bool) {
        if order == .sizeFirst { if sz { sizeErr = setSize(of: win, to: targetSize) }; if pos { posErr = setPosition(of: win, to: targetPos) } } else { if pos { posErr = setPosition(of: win, to: targetPos) }; if sz { sizeErr = setSize(of: win, to: targetSize) } }
        if (posErr == .attributeUnsupported || sizeErr == .attributeUnsupported), let wid = probed.wid { cacheLock.withLock { settableCache.remove(wid: wid) } }
      }
      write(pos: needPos, sz: needSize); if !readBackAfterWrite { return FrameApplyResult(sizeBefore: curSize, actualPos: needPos ? targetPos : curPos, actualSize: needSize ? targetSize : curSize, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr) }
      let isPosOff: (CGPoint?) -> Bool = { p in posSettable && (p.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > posTol } ?? false) }
      let isSizeOff: (CGSize?) -> Bool = { s in settable && (s.map { abs($0.width - targetSize.width) > toleranceW || abs($0.height - targetSize.height) > toleranceH } ?? false) }
      var after = readFrame(of: win)
      if (isPosOff(after?.origin) || isSizeOff(after?.size)) && retryDelayMicros > 0 {
        let s1 = min(useconds_t(2_000), retryDelayMicros); usleep(s1); after = readFrame(of: win)
        let pOff = isPosOff(after?.origin), sOff = isSizeOff(after?.size)
        if pOff || sOff {
          write(pos: true, sz: sOff); after = readFrame(of: win); let s2 = retryDelayMicros > s1 ? min(useconds_t(4_000), retryDelayMicros - s1) : 0
          if s2 > 0 && (isPosOff(after?.origin) || isSizeOff(after?.size)) { usleep(s2); after = readFrame(of: win); if isPosOff(after?.origin) && !isSizeOff(after?.size) { posErr = setPosition(of: win, to: targetPos); after = readFrame(of: win) } }
        }
      }
      return FrameApplyResult(sizeBefore: curSize, actualPos: after?.origin, actualSize: after?.size, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr)
    }
  }
  static func walkTree(of root: AXUIElement, maxNodes: Int = 250, maxDepth: Int = 14, visit: (_ element: AXUIElement, _ role: String?, _ depth: Int) -> Bool) {
    var visited = 0, stack: [(AXUIElement, Int)] = [(root, 0)]
    while let (elem, depth) = stack.popLast(), visited < maxNodes {
      visited += 1; if !visit(elem, axAttr(elem, kAXRoleAttribute as CFString), depth) { return }
      if depth < maxDepth, let raw: [AnyObject] = axAttr(elem, kAXChildrenAttribute as CFString) { for item in raw.reversed() { if let child = asAXElement(item) { stack.append((child, depth + 1)) } } }
    }
  }
}

struct CGWindowSnapshot: Sendable {
  let wid: CGWindowID, pid: pid_t, layer: Int, bounds: CGRect, ownerName: String, title: String, alpha: Double, isOnscreen: Bool, sharingState: Int

  private static let snapshotLock = NSLock()
  private static var onScreenPolicy = SnapshotCachePolicy(ttlSeconds: SnapshotCachePolicy.defaultTTLSeconds)
  private static var allWindowsPolicy = SnapshotCachePolicy(ttlSeconds: SnapshotCachePolicy.defaultTTLSeconds)
  private static var cachedOnScreen: [CGWindowSnapshot] = []
  private static var cachedAll: [CGWindowSnapshot] = []

  static func invalidateCache() {
    snapshotLock.withLock {
      onScreenPolicy.invalidate()
      allWindowsPolicy.invalidate()
      cachedOnScreen = []
      cachedAll = []
    }
  }

  static func snapshotCacheStats() -> (onScreenHits: Int, onScreenMisses: Int, allHits: Int, allMisses: Int) {
    snapshotLock.withLock { (onScreenPolicy.hitCount, onScreenPolicy.missCount, allWindowsPolicy.hitCount, allWindowsPolicy.missCount) }
  }

  private static func parseWindowList(_ list: [[String: Any]], defaultOnscreen: Bool) -> [CGWindowSnapshot] {
    list.compactMap { i in
      let layer = (i[kCGWindowLayer as String] as? Int) ?? (i[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
      guard let wid = (i[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
            let pid = (i[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            let b = i[kCGWindowBounds as String] as? NSDictionary,
            let r = CGRect(dictionaryRepresentation: b) else { return nil }
      let alpha = (i[kCGWindowAlpha as String] as? Double) ?? (i[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
      let onscreen = (i[kCGWindowIsOnscreen as String] as? Bool) ?? (i[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? defaultOnscreen
      let sharing = (i[kCGWindowSharingState as String] as? Int) ?? (i[kCGWindowSharingState as String] as? NSNumber)?.intValue ?? 1
      return CGWindowSnapshot(wid: wid, pid: pid, layer: layer, bounds: r, ownerName: (i[kCGWindowOwnerName as String] as? String) ?? "", title: (i[kCGWindowName as String] as? String) ?? "", alpha: alpha, isOnscreen: onscreen, sharingState: sharing)
    }
  }

  static func captureOnScreen(layerZeroOnly: Bool = true, forceRefresh: Bool = false) -> [CGWindowSnapshot] {
    let now = CFAbsoluteTimeGetCurrent()
    let cachedResult: (hit: [CGWindowSnapshot]?, gen: UInt64) = snapshotLock.withLock {
      if !forceRefresh, onScreenPolicy.shouldReuse(now: now) { return (cachedOnScreen, onScreenPolicy.generation) }
      return (nil, onScreenPolicy.generation)
    }
    if let hit = cachedResult.hit { return layerZeroOnly ? hit.filter { $0.layer == 0 } : hit }
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    let parsed = parseWindowList(list, defaultOnscreen: true)
    let capturedAt = CFAbsoluteTimeGetCurrent()
    snapshotLock.withLock {
      if onScreenPolicy.generation == cachedResult.gen {
        cachedOnScreen = parsed
        onScreenPolicy.recordCapture(now: capturedAt)
      }
    }
    return layerZeroOnly ? parsed.filter { $0.layer == 0 } : parsed
  }

  static func captureAll(layerZeroOnly: Bool = false, forceRefresh: Bool = false) -> [CGWindowSnapshot] {
    let now = CFAbsoluteTimeGetCurrent()
    let state: (hit: [CGWindowSnapshot]?, allGen: UInt64, onGen: UInt64) = snapshotLock.withLock {
      if !forceRefresh, allWindowsPolicy.shouldReuse(now: now) { return (cachedAll, allWindowsPolicy.generation, onScreenPolicy.generation) }
      return (nil, allWindowsPolicy.generation, onScreenPolicy.generation)
    }
    if let hit = state.hit { return layerZeroOnly ? hit.filter { $0.layer == 0 } : hit }
    guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    let parsed = parseWindowList(list, defaultOnscreen: false)
    let capturedAt = CFAbsoluteTimeGetCurrent()
    let onscreen = parsed.filter(\.isOnscreen)
    snapshotLock.withLock {
      if allWindowsPolicy.generation == state.allGen {
        cachedAll = parsed
        allWindowsPolicy.recordCapture(now: capturedAt)
      }
      if onScreenPolicy.generation == state.onGen {
        cachedOnScreen = onscreen
        onScreenPolicy.recordCapture(now: capturedAt)
      }
    }
    return layerZeroOnly ? parsed.filter { $0.layer == 0 } : parsed
  }
}

/// Lightweight event-driven `AXObserver(kAXWindowCreatedNotification)` for the single active frontmost
/// regular PID while Stage is active (`BUG-121` / Iter 13). Zero polling, zero idle wakeups, 0.2s AX timeout,
/// and immediate teardown on app switch, screen sleep, or Stage exit.
@MainActor
final class FrontmostAXWindowCreatedWatcher {
  static let axTimeoutSeconds: Float = 0.2

  nonisolated(unsafe) private var observer: AXObserver?
  nonisolated(unsafe) private var observedElement: AXUIElement?
  private var observedPid: pid_t = 0
  private var isAttached = false
  private var coalescer = ActivationCoalescer<pid_t>(windowSeconds: 0.032)
  private var deferredFlushWork: DispatchWorkItem?
  private var pendingWindowId: CGWindowID?
  private var onWindowCreated: ((pid_t, CGWindowID?) -> Void)?

  var currentObservedPid: pid_t { observedPid }
  var isRunning: Bool { isAttached && observer != nil && observedPid > 0 }

  deinit {
    if let obs = observer {
      if let elem = observedElement {
        _ = AXObserverRemoveNotification(obs, elem, kAXWindowCreatedNotification as CFString)
      }
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
    }
  }

  func attach(pid: pid_t, onWindowCreated: @escaping (pid_t, CGWindowID?) -> Void) {
    self.onWindowCreated = onWindowCreated
    guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else {
      detach()
      return
    }
    if isAttached && observedPid == pid && observer != nil { return }
    detach()
    var obs: AXObserver?
    let err = AXObserverCreate(pid, Self.axCallback, &obs)
    guard err == .success, let createdObserver = obs else { return }
    let appElem = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(appElem, seconds: Self.axTimeoutSeconds)
    let refcon = Unmanaged.passUnretained(self).toOpaque()
    let addErr = AXObserverAddNotification(createdObserver, appElem, kAXWindowCreatedNotification as CFString, refcon)
    guard addErr == .success || addErr == .notificationAlreadyRegistered else { return }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(createdObserver), .commonModes)
    observer = createdObserver
    observedElement = appElem
    observedPid = pid
    isAttached = true
  }

  func detach() {
    deferredFlushWork?.cancel()
    deferredFlushWork = nil
    pendingWindowId = nil
    coalescer.reset()
    if let obs = observer {
      if let elem = observedElement {
        _ = AXObserverRemoveNotification(obs, elem, kAXWindowCreatedNotification as CFString)
      }
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
    }
    observer = nil
    observedElement = nil
    observedPid = 0
    isAttached = false
    onWindowCreated = nil
  }

  private func handleNotification(elementPid: pid_t, windowId: CGWindowID?) {
    guard isAttached else { return }
    let pid = elementPid > 0 ? elementPid : observedPid
    guard pid > 0, pid == observedPid else { return }
    AXWindowGateway.invalidateSnapshotCache()
    let now = CFAbsoluteTimeGetCurrent()
    switch coalescer.submit(pid, now: now) {
    case .executeNow(let firedPid):
      deferredFlushWork?.cancel()
      deferredFlushWork = nil
      pendingWindowId = nil
      onWindowCreated?(firedPid, windowId)
    case .deferUntil(let deadline):
      if let wid = windowId, wid > 0 { pendingWindowId = wid }
      guard deferredFlushWork == nil else { return }
      let delay = max(0.001, deadline - now)
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.isAttached else { return }
        self.deferredFlushWork = nil
        let wid = self.pendingWindowId
        self.pendingWindowId = nil
        if let firedPid = self.coalescer.flushIfDue(now: CFAbsoluteTimeGetCurrent()), firedPid == self.observedPid {
          AXWindowGateway.invalidateSnapshotCache()
          self.onWindowCreated?(firedPid, wid)
        }
      }
      deferredFlushWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  }

  private static let axCallback: AXObserverCallback = { _, element, _, refcon in
    guard let refcon else { return }
    let watcher = Unmanaged<FrontmostAXWindowCreatedWatcher>.fromOpaque(refcon).takeUnretainedValue()
    AXWindowGateway.applyTimeout(element, seconds: FrontmostAXWindowCreatedWatcher.axTimeoutSeconds)
    let wid = AXWindowGateway.windowID(of: element)
    var elemPid: pid_t = 0
    _ = AXUIElementGetPid(element, &elemPid)
    MainActor.assumeIsolated {
      watcher.handleNotification(elementPid: elemPid, windowId: wid)
    }
  }
}
