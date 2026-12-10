@preconcurrency import ApplicationServices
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
  private struct EnhancedUICacheEntry { let value: Bool; let launchEpoch: Double?; let storedAt: Double }
  private struct EnhancedUIRefState { var depth: Int; var original: Bool }
  private struct PidCircuitState { var consecutiveTimeouts: Int; var blockedUntil: Double }
  private static let axGetWindowFn: AXGetWindowFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow").map { unsafeBitCast($0, to: AXGetWindowFn.self) }, cacheLock = NSLock()
  private static let systemTimeoutInitOnce: Void = { _ = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), StageTiming.axSystemDefaultTimeoutSeconds) }()
  private static var handleCache = AXWindowHandleCache<AXUIElement>(), settableCache = AXWindowHandleCache<(size: Bool, pos: Bool)>(capacity: 256, ttlSeconds: 30.0)
  private static var classCache = AXWindowHandleCache<WindowClass>(capacity: 256, ttlSeconds: 30.0), bundleElectronCache: [String: Bool] = [:]
  private static var pidEnhancedUICache: [pid_t: EnhancedUICacheEntry] = [:], enhancedUILocks: [pid_t: NSRecursiveLock] = [:], enhancedUIRefs: [pid_t: EnhancedUIRefState] = [:]
  private static var pidCircuitBreakers: [pid_t: PidCircuitState] = [:]
  private static let inspectAttrKeys: [CFString] = [kAXRoleAttribute, kAXSubroleAttribute, kAXModalAttribute, kAXMainAttribute, kAXTitleAttribute, kAXSizeAttribute, kAXPositionAttribute, kAXParentAttribute, kAXCloseButtonAttribute, kAXZoomButtonAttribute, kAXMinimizeButtonAttribute, "AXFullScreenButton", kAXMinimizedAttribute, "AXFullScreen"].map { $0 as CFString }
  private static let chromiumBrowserBundleIds: Set<String> = ["com.google.chrome", "com.brave.browser", "com.microsoft.edgemac", "company.thebrowser.browser", "com.vivaldi.vivaldi", "com.operasoftware.opera", "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.vscodium", "com.openai.atlas"]
  private static let electronFrameworkNames = ["Electron Framework.framework", "Chromium Embedded Framework.framework", "nwjs Framework.framework", "CEF.framework"]
  static let fastSkipPositionTolerance: CGFloat = 1.5; static var hasPrivateWindowIDSymbol: Bool { axGetWindowFn != nil }

  private static func ensureSystemTimeoutInstalled() { _ = systemTimeoutInitOnce }
  private static func monotonicNow() -> Double { ProcessInfo.processInfo.systemUptime }
  static func isPidCircuitOpen(_ pid: pid_t, now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
    guard pid > 0 else { return false }
    return cacheLock.withLock {
      guard let st = pidCircuitBreakers[pid] else { return false }
      if now >= st.blockedUntil {
        if st.blockedUntil > 0 { pidCircuitBreakers[pid] = PidCircuitState(consecutiveTimeouts: max(0, StageTiming.axUnresponsiveFailureThreshold - 1), blockedUntil: 0) }
        return false
      }
      return true
    }
  }
  static func recordAXOutcome(pid: pid_t, error: AXError, elapsedSeconds: Double = 0, timeoutSeconds: Float = StageTiming.axSystemDefaultTimeoutSeconds, now: Double = ProcessInfo.processInfo.systemUptime) {
    guard pid > 0 else { return }
    if error == .success {
      _ = cacheLock.withLock { pidCircuitBreakers.removeValue(forKey: pid) }
      return
    }
    // macOS AX reports messaging timeout as `.cannotComplete` (-25204) after ~timeoutSeconds elapsed.
    let isTimeout = (error == .cannotComplete && elapsedSeconds >= Double(max(0.1, timeoutSeconds)) * 0.75)
    guard isTimeout else { return }
    cacheLock.withLock {
      if pidCircuitBreakers.count >= 256 { pidCircuitBreakers = pidCircuitBreakers.filter { $0.value.blockedUntil > now } }
      var st = pidCircuitBreakers[pid] ?? PidCircuitState(consecutiveTimeouts: 0, blockedUntil: 0)
      st.consecutiveTimeouts &+= 1
      if st.consecutiveTimeouts >= StageTiming.axUnresponsiveFailureThreshold {
        let shift = min(3, st.consecutiveTimeouts - StageTiming.axUnresponsiveFailureThreshold)
        let backoff = min(StageTiming.axUnresponsiveMaxBackoffSeconds, StageTiming.axUnresponsiveBaseBackoffSeconds * Double(1 << shift))
        st.blockedUntil = now + backoff
      }
      pidCircuitBreakers[pid] = st
    }
  }
  private static func pidOf(_ elem: AXUIElement) -> pid_t { var p: pid_t = 0; _ = AXUIElementGetPid(elem, &p); return p }
  private static func isFatalAXError(_ err: AXError) -> Bool {
    err == .invalidUIElement || err == .apiDisabled || err == .cannotComplete
  }

  static func windowID(of win: AXUIElement) -> CGWindowID? { ensureSystemTimeoutInstalled(); guard let fn = axGetWindowFn else { return nil }; var wid: CGWindowID = 0; return (fn(win, &wid) == .success && wid != 0) ? wid : nil }
  static func cachedWindowClass(wid: CGWindowID, pid: pid_t, now: Double = ProcessInfo.processInfo.systemUptime) -> WindowClass? { cacheLock.withLock { classCache.get(wid: wid, expectedPid: pid, now: now) } }
  static func cacheWindowClass(_ cls: WindowClass, wid: CGWindowID, pid: pid_t, now: Double = ProcessInfo.processInfo.systemUptime) { cacheLock.withLock { classCache.put(wid: wid, pid: pid, handle: cls, now: now) } }
  static func invalidateCache(forPid pid: pid_t) {
    cacheLock.withLock {
      handleCache.invalidate(pid: pid); settableCache.invalidate(pid: pid); classCache.invalidate(pid: pid)
      pidEnhancedUICache.removeValue(forKey: pid); pidCircuitBreakers.removeValue(forKey: pid)
      if enhancedUIRefs[pid] == nil { enhancedUILocks.removeValue(forKey: pid) }
    }
    invalidateSnapshotCache()
  }
  static func invalidateCache(forWindowId wid: CGWindowID) {
    guard wid != 0 else { return }
    cacheLock.withLock { handleCache.remove(wid: wid); settableCache.remove(wid: wid); classCache.remove(wid: wid) }
  }
  static func clearWindowCache() {
    cacheLock.withLock {
      handleCache.clear(); settableCache.clear(); classCache.clear()
      pidEnhancedUICache.removeAll(); bundleElectronCache.removeAll(); pidCircuitBreakers.removeAll()
      enhancedUILocks = enhancedUILocks.filter { enhancedUIRefs[$0.key] != nil }
    }
    invalidateSnapshotCache()
  }
  static func invalidateSnapshotCache() { CGWindowSnapshot.invalidateCache() }
  static func applyTimeout(_ elem: AXUIElement, seconds: Float = 0.6) { ensureSystemTimeoutInstalled(); _ = AXUIElementSetMessagingTimeout(elem, seconds) }
  static func asAXElement(_ ref: CFTypeRef?) -> AXUIElement? { guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }; return unsafeBitCast(ref, to: AXUIElement.self) }
  static func frameWriteOrder(shrinking: Bool, crossDisplay: Bool) -> FrameWriteOrder { _ = crossDisplay; return shrinking ? .sizeFirst : .positionFirst }
  static func displayID(containing point: CGPoint) -> UInt32? { var did: CGDirectDisplayID = 0, n: UInt32 = 0; return (CGGetDisplaysWithPoint(point, 1, &did, &n) == .success && n > 0) ? did : nil }
  private static func sizeTol(_ t: CGFloat) -> CGFloat { max(3, t > 6 ? t : t * 0.5) }
  private static func rectDist(_ a: CGRect, _ b: CGRect) -> CGFloat { abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) }

  private static func axAttrWithError<T>(_ elem: AXUIElement, _ attr: CFString, timeoutHint: Float = StageTiming.axSystemDefaultTimeoutSeconds) -> (value: T?, error: AXError, timedOut: Bool) {
    ensureSystemTimeoutInstalled()
    let t0 = monotonicNow()
    var val: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(elem, attr, &val)
    let elapsed = monotonicNow() - t0
    let timedOut = (err == .cannotComplete && elapsed >= Double(max(0.1, timeoutHint)) * 0.75)
    if timedOut { recordAXOutcome(pid: pidOf(elem), error: err, elapsedSeconds: elapsed, timeoutSeconds: timeoutHint) }
    else if err == .success { recordAXOutcome(pid: pidOf(elem), error: .success) }
    return (err == .success ? (val as? T) : nil, err, timedOut)
  }
  private static func axAttr<T>(_ elem: AXUIElement, _ attr: CFString) -> T? { axAttrWithError(elem, attr).value }
  private static func batchAttrs(_ elem: AXUIElement, _ attrs: [CFString], timeoutHint: Float = 0.4) -> AXAttrBag {
    ensureSystemTimeoutInstalled()
    let t0 = monotonicNow()
    var out: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(elem, attrs as CFArray, [], &out)
    let elapsed = monotonicNow() - t0
    if err == .cannotComplete { recordAXOutcome(pid: pidOf(elem), error: err, elapsedSeconds: elapsed, timeoutSeconds: timeoutHint) }
    else if err == .success { recordAXOutcome(pid: pidOf(elem), error: .success) }
    guard err == .success, let arr = out as? [AnyObject], arr.count == attrs.count else { return AXAttrBag(elem: elem, map: nil) }
    return AXAttrBag(elem: elem, map: Dictionary(uniqueKeysWithValues: zip(attrs, arr)))
  }
  private static func unpackAXValue<T>(_ ref: AnyObject?, _ type: AXValueType, _ initial: T) -> T? {
    guard let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }; let ax = unsafeBitCast(ref, to: AXValue.self); guard AXValueGetType(ax) == type else { return nil }
    var out = initial; return withUnsafeMutableBytes(of: &out) { AXValueGetValue(ax, type, $0.baseAddress!) } ? out : nil
  }
  private static func isSettable(_ el: AXUIElement, _ attr: CFString) -> Bool {
    ensureSystemTimeoutInstalled(); let t0 = monotonicNow(); var ok: DarwinBoolean = false
    let err = AXUIElementIsAttributeSettable(el, attr, &ok)
    if err == .cannotComplete { recordAXOutcome(pid: pidOf(el), error: err, elapsedSeconds: monotonicNow() - t0) }
    return err == .success && ok.boolValue
  }
  private static func setAXValue<T>(_ win: AXUIElement, _ attr: CFString, _ type: AXValueType, _ value: T) -> AXError {
    ensureSystemTimeoutInstalled(); let t0 = monotonicNow(); var v = value
    let err = withUnsafeBytes(of: &v) { AXValueCreate(type, $0.baseAddress!) }.map { AXUIElementSetAttributeValue(win, attr, $0) } ?? .failure
    recordAXOutcome(pid: pidOf(win), error: err, elapsedSeconds: monotonicNow() - t0)
    return err
  }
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
    applyTimeout(win, seconds: 0.4)
    if makeMain { setBool(win, attribute: kAXMainAttribute as CFString, value: true) }
    if focus { setBool(win, attribute: kAXFocusedAttribute as CFString, value: true) }
    let t0 = monotonicNow()
    let err = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    recordAXOutcome(pid: pidOf(win), error: err, elapsedSeconds: monotonicNow() - t0, timeoutSeconds: 0.4)
    invalidateSnapshotCache()
    return err
  }
  static func setBool(_ elem: AXUIElement, attribute: CFString, value: Bool) { ensureSystemTimeoutInstalled(); let t0 = monotonicNow(); let err = AXUIElementSetAttributeValue(elem, attribute, value ? kCFBooleanTrue : kCFBooleanFalse); recordAXOutcome(pid: pidOf(elem), error: err, elapsedSeconds: monotonicNow() - t0) }
  static func readFrame(of element: AXUIElement) -> CGRect? { let b = batchAttrs(element, [kAXPositionAttribute as CFString, kAXSizeAttribute as CFString]); return b.val(kAXPositionAttribute as CFString, .cgPoint, CGPoint.zero).flatMap { p in b.val(kAXSizeAttribute as CFString, .cgSize, CGSize.zero).map { CGRect(origin: p, size: $0) } } }

  /// Single-call 14-attribute AX inspection with cached settable probe & `AXWindow` role guard.
  static func batchInspect(_ win: AXUIElement, pid: pid_t = 0, includeSettable: Bool = true, knownWindowId: CGWindowID? = nil) -> WindowAXMetadata {
    applyTimeout(win, seconds: 0.4); let b = batchAttrs(win, inspectAttrKeys)
    let role = b.str(kAXRoleAttribute as CFString) ?? "", sub = b.str(kAXSubroleAttribute as CFString) ?? "", isModal = b.bool(kAXModalAttribute as CFString) == true, isMain = b.bool(kAXMainAttribute as CFString) == true
    let title = b.str(kAXTitleAttribute as CFString) ?? "", sz = b.val(kAXSizeAttribute as CFString, .cgSize, CGSize.zero), pos = b.val(kAXPositionAttribute as CFString, .cgPoint, CGPoint.zero)
    let frame = (pos != nil && sz != nil) ? CGRect(origin: pos!, size: sz!) : nil, effSz = sz ?? CGSize(width: 240, height: 240)
    let hasParent = (sub != "AXStandardWindow") && (asAXElement(b.raw(kAXParentAttribute as CFString)).flatMap { pEl -> String? in applyTimeout(pEl, seconds: 0.25); return string(of: pEl, attribute: kAXRoleAttribute as CFString) } == (kAXWindowRole as String))
    let isSheet = (sub == "AXSheet" || role == "AXSheet"), pal = isUtilityPalette(subrole: sub, role: role, isModal: isModal, isMain: isMain, hasTitle: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, size: effSz)
    let isDlg = !pal && (isModal || ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow"].contains(sub) || role == "AXPopover")
    var rPid = pid; if rPid <= 0 { _ = AXUIElementGetPid(win, &rPid) }; let probed = includeSettable ? probeSettable(of: win, pid: rPid, knownWindowId: knownWindowId) : (true, true, knownWindowId ?? windowID(of: win))
    let isMainCand = !isSheet && !isDlg && !pal && (sub == "AXStandardWindow" || (role == (kAXWindowRole as String) && sub.isEmpty))
    return WindowAXMetadata(windowId: probed.2, role: role, subrole: sub, title: title, frame: frame, isModal: isModal, isSheet: isSheet, isDialogOrFloating: isDlg, hasParentWindow: hasParent, isMainCandidate: isMainCand, hasCloseButton: asAXElement(b.raw(kAXCloseButtonAttribute as CFString)) != nil, hasZoomButton: asAXElement(b.raw(kAXZoomButtonAttribute as CFString)) != nil, hasMinimizeButton: asAXElement(b.raw(kAXMinimizeButtonAttribute as CFString)) != nil, hasFullScreenButton: asAXElement(b.raw("AXFullScreenButton" as CFString)) != nil, isMinimized: b.bool(kAXMinimizedAttribute as CFString) == true, isFullScreen: b.bool("AXFullScreen" as CFString) == true, sizeSettable: probed.0, positionSettable: probed.1, isUtilityPalette: pal)
  }
  static func inspectWindow(_ win: AXUIElement) -> WindowAXMetadata { batchInspect(win) }

  static func findWindow(pid: pid_t, windowTitle: String? = nil, boundsHint: CGRect? = nil, windowId: Int? = nil, excluding: [AXUIElement] = []) -> AXUIElement? {
    guard pid > 0, !isPidCircuitOpen(pid) else { return nil }
    let isExcluded: (AXUIElement) -> Bool = { el in excluding.contains { CFEqual($0, el) } }, now = monotonicNow()
    if let wid = windowId, wid > 0, let c = cacheLock.withLock({ handleCache.get(wid: CGWindowID(wid), expectedPid: pid, now: now) }), !isExcluded(c) {
      applyTimeout(c, seconds: 0.45); if position(of: c) != nil, (windowID(of: c) ?? CGWindowID(wid)) == CGWindowID(wid) { return c }
      invalidateCache(forWindowId: CGWindowID(wid))
      if isPidCircuitOpen(pid) { return nil }
    }
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.55); guard let wins: [AXUIElement] = axAttr(app, kAXWindowsAttribute as CFString), !wins.isEmpty else { return nil }
    var pairs: [(AXUIElement, CGWindowID?)] = wins.prefix(48).map { win in applyTimeout(win, seconds: 0.4); let w = windowID(of: win); if let w { cacheLock.withLock { handleCache.put(wid: w, pid: pid, handle: win, now: now) } }; return (win, w) }
    if let tw = windowId, tw > 0, let idx = pairs.firstIndex(where: { $0.1 == CGWindowID(tw) }), idx > 0 { pairs.insert(pairs.remove(at: idx), at: 0) }
    var exactPal: AXUIElement?, buckets = [[(win: AXUIElement, subrole: String, title: String, frame: CGRect)]](repeating: [], count: 4)
    let deadline = monotonicNow() + 1.2
    for (win, wid) in pairs where !isExcluded(win) {
      if monotonicNow() >= deadline || isPidCircuitOpen(pid) { break }
      let m = batchInspect(win, pid: pid, includeSettable: false, knownWindowId: wid); guard m.subrole != "AXDesktop", m.role.isEmpty || m.role == (kAXWindowRole as String), let frame = m.frame else { continue }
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
    let now = monotonicNow(), launch = NSRunningApplication(processIdentifier: pid)?.launchDate?.timeIntervalSince1970
    if let c = cacheLock.withLock({ pidEnhancedUICache[pid] }), now >= c.storedAt, (now - c.storedAt) <= 120.0,
       (c.launchEpoch == nil || launch == nil || abs(c.launchEpoch! - launch!) <= 2.5) { return c.value }
    let ok = isSettable(app, "AXEnhancedUserInterface" as CFString)
    cacheLock.withLock {
      if pidEnhancedUICache.count >= 256 { pidEnhancedUICache = pidEnhancedUICache.filter { now >= $0.value.storedAt && (now - $0.value.storedAt) <= 120.0 } }
      if pidEnhancedUICache.count >= 256 { pidEnhancedUICache.removeAll() }
      pidEnhancedUICache[pid] = EnhancedUICacheEntry(value: ok, launchEpoch: launch, storedAt: now)
    }
    return ok
  }
  static func prewarmWindowHandle(pid: pid_t, windowId: Int? = nil, windowTitle: String? = nil, boundsHint: CGRect? = nil) {
    guard pid > 0, !isPidCircuitOpen(pid) else { return }; _ = supportsChromiumAXFlags(pid: pid); let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.35); _ = probeEnhancedUISettable(pid: pid, app: app)
    if !isPidCircuitOpen(pid), let win = findWindow(pid: pid, windowTitle: windowTitle, boundsHint: boundsHint, windowId: windowId) { applyTimeout(win, seconds: 0.35); _ = probeSettable(of: win, pid: pid) }
  }
  static func findMenuItem(root: AXUIElement, maxDepth: Int = 8, predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    let rootPid = pidOf(root)
    if rootPid > 0, isPidCircuitOpen(rootPid) { return nil }
    let deadline = monotonicNow() + StageTiming.axMenuSearchBudgetSeconds
    let maxNodes = 400
    var visited = 0, consecutiveTimeouts = 0
    var stack: [(AXUIElement, Int)] = [(root, max(0, maxDepth))]
    while let (node, depth) = stack.popLast(), visited < maxNodes {
      if monotonicNow() >= deadline || (rootPid > 0 && isPidCircuitOpen(rootPid)) { return nil }
      applyTimeout(node, seconds: 0.25)
      guard depth >= 0 else { continue }
      let (kids, _, timedOut): ([AXUIElement]?, AXError, Bool) = axAttrWithError(node, kAXChildrenAttribute as CFString, timeoutHint: 0.25)
      if timedOut {
        consecutiveTimeouts += 1
        if consecutiveTimeouts >= 2 { return nil }
        continue
      }
      consecutiveTimeouts = 0
      guard let kids else { continue }
      for c in kids {
        visited += 1
        if visited > maxNodes || monotonicNow() >= deadline { return nil }
        applyTimeout(c, seconds: 0.25)
        if predicate(c) { return c }
      }
      if depth > 0 {
        for c in kids.reversed() { stack.append((c, depth - 1)) }
      }
    }
    return nil
  }
  private static func hasSharingIndicatorChild(_ win: AXUIElement) -> Bool {
    (axAttr(win, kAXChildrenAttribute as CFString) as [AXUIElement]?).map { kids in
      kids.count <= 2 && kids.contains { applyTimeout($0, seconds: 0.2); return title(of: $0) == "WindowSharingSessionButton" }
    } ?? false
  }
  static func windowsDiagnostic(pid: pid_t) -> String { var v: CFTypeRef?; let a = AXUIElementCreateApplication(pid); applyTimeout(a, seconds: 0.5); return "ax=\(AXUIElementCopyAttributeValue(a, kAXWindowsAttribute as CFString, &v).rawValue) n=\((v as? [AXUIElement])?.count ?? -1)" }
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
  private static func pidLock(for pid: pid_t) -> NSRecursiveLock {
    cacheLock.withLock {
      if let l = enhancedUILocks[pid] { return l }
      if enhancedUILocks.count >= 256 { enhancedUILocks = enhancedUILocks.filter { enhancedUIRefs[$0.key] != nil } }
      let l = NSRecursiveLock(); enhancedUILocks[pid] = l; return l
    }
  }
  private static func withEnhancedUIState<T>(pid: pid_t, desired: Bool, _ body: () -> T) -> T {
    guard pid > 0, !isPidCircuitOpen(pid) else { return body() }
    let attr = "AXEnhancedUserInterface" as CFString
    let lock = pidLock(for: pid)
    lock.lock()
    defer { lock.unlock() }
    let app = AXUIElementCreateApplication(pid); applyTimeout(app, seconds: 0.45)
    if !probeEnhancedUISettable(pid: pid, app: app) && !desired { return body() }
    let existing = cacheLock.withLock { enhancedUIRefs[pid] }
    let prevVal: Bool
    if let ex = existing {
      prevVal = bool(of: app, attribute: attr) == true
      cacheLock.withLock { enhancedUIRefs[pid] = EnhancedUIRefState(depth: ex.depth + 1, original: ex.original) }
    } else {
      let was = bool(of: app, attribute: attr) == true
      prevVal = was
      cacheLock.withLock { enhancedUIRefs[pid] = EnhancedUIRefState(depth: 1, original: was) }
    }
    if prevVal != desired { setBool(app, attribute: attr, value: desired) }
    defer {
      let restoreTo: Bool? = cacheLock.withLock {
        guard var st = enhancedUIRefs[pid] else { return nil }
        st.depth -= 1
        if st.depth <= 0 {
          enhancedUIRefs.removeValue(forKey: pid)
          return st.original
        }
        enhancedUIRefs[pid] = st
        return nil
      }
      if let target = restoreTo {
        if target != desired && !isPidCircuitOpen(pid) { setBool(app, attribute: attr, value: target) }
      } else if prevVal != desired && !isPidCircuitOpen(pid) {
        setBool(app, attribute: attr, value: prevVal)
      }
    }
    return body()
  }

  static func isWithinFastSkipTolerance(knownPos: CGPoint?, knownSize: CGSize?, targetPos: CGPoint, targetSize: CGSize, toleranceW: CGFloat, toleranceH: CGFloat) -> Bool {
    guard let p = knownPos, let s = knownSize, p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite, targetPos.x.isFinite, targetPos.y.isFinite, targetSize.width.isFinite, targetSize.height.isFinite else { return false }
    let cw = (toleranceW.isFinite && toleranceW >= 1) ? min(64, toleranceW) : WindowCapabilities.defaultSettleTolerance, ch = (toleranceH.isFinite && toleranceH >= 1) ? min(64, toleranceH) : WindowCapabilities.defaultSettleTolerance
    return hypot(p.x - targetPos.x, p.y - targetPos.y) <= Self.fastSkipPositionTolerance && abs(s.width - targetSize.width) <= sizeTol(cw) && abs(s.height - targetSize.height) <= sizeTol(ch)
  }
  private static func probeSettable(of win: AXUIElement, pid: pid_t, knownWindowId: CGWindowID? = nil) -> (size: Bool, pos: Bool, wid: CGWindowID?) {
    let wid = knownWindowId ?? windowID(of: win), now = monotonicNow()
    if let wid, pid > 0, let c = cacheLock.withLock({ settableCache.get(wid: wid, expectedPid: pid, now: now) }) { return (c.size, c.pos, wid) }
    let res = (isSizeSettable(of: win), isPositionSettable(of: win)); if let wid, pid > 0 { cacheLock.withLock { settableCache.put(wid: wid, pid: pid, handle: res, now: now) } }; return (res.0, res.1, wid)
  }
  static func applyFrame(of win: AXUIElement, pid: pid_t, position targetPos: CGPoint, size targetSize: CGSize, knownPos: CGPoint? = nil, knownSize: CGSize? = nil, retryDelayMicros: useconds_t = 14_000, timeoutSeconds: Float = 0.6, toleranceW: CGFloat = 6, toleranceH: CGFloat = 6, readBackAfterWrite: Bool = true) -> FrameApplyResult {
    guard targetPos.x.isFinite, targetPos.y.isFinite, targetSize.width.isFinite, targetSize.height.isFinite, targetSize.width > 0, targetSize.height > 0 else {
      return FrameApplyResult(sizeBefore: knownSize, actualPos: knownPos, actualSize: knownSize, sizeSettable: false, positionSettable: false, posErr: .illegalArgument, sizeErr: .illegalArgument)
    }
    if isWithinFastSkipTolerance(knownPos: knownPos, knownSize: knownSize, targetPos: targetPos, targetSize: targetSize, toleranceW: toleranceW, toleranceH: toleranceH) { return FrameApplyResult(sizeBefore: knownSize, actualPos: knownPos, actualSize: knownSize, sizeSettable: true, posErr: .success, sizeErr: .success, skippedSettled: true) }
    if pid > 0, isPidCircuitOpen(pid) {
      return FrameApplyResult(sizeBefore: knownSize, actualPos: knownPos, actualSize: knownSize, sizeSettable: true, positionSettable: true, posErr: .cannotComplete, sizeErr: .cannotComplete)
    }
    applyTimeout(win, seconds: timeoutSeconds)
    if isNativeFullScreen(of: win) { let cur = (knownPos != nil && knownSize != nil) ? CGRect(origin: knownPos!, size: knownSize!) : readFrame(of: win); return FrameApplyResult(sizeBefore: cur?.size, actualPos: cur?.origin, actualSize: cur?.size, sizeSettable: false, positionSettable: false, posErr: .cannotComplete, sizeErr: .cannotComplete, skippedFullScreen: true) }
    return withEnhancedUIDisabled(pid: pid) {
      let fb = (knownPos == nil || knownSize == nil) ? readFrame(of: win) : nil, curPos = knownPos ?? fb?.origin, curSize = knownSize ?? fb?.size
      let probed = probeSettable(of: win, pid: pid), settable = probed.size, posSettable = probed.pos, posTol = min(2.0, max(Self.fastSkipPositionTolerance, min(toleranceW, toleranceH)))
      let needPos = posSettable && (curPos.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > Self.fastSkipPositionTolerance } ?? true)
      let needSize = settable && (curSize.map { abs($0.width - targetSize.width) > sizeTol(toleranceW) || abs($0.height - targetSize.height) > sizeTol(toleranceH) } ?? true)
      if !needPos && !needSize { return FrameApplyResult(sizeBefore: curSize, actualPos: curPos, actualSize: curSize, sizeSettable: settable, positionSettable: posSettable, posErr: .success, sizeErr: .success, skippedSettled: true) }
      let shrinking = curSize.map { targetSize.width < $0.width - 4 || targetSize.height < $0.height - 4 } ?? false
      let order = frameWriteOrder(shrinking: shrinking, crossDisplay: false); var posErr: AXError = .success, sizeErr: AXError = .success
      func write(pos: Bool, sz: Bool) {
        let doPos = pos && posSettable, doSz = sz && settable
        if order == .sizeFirst { if doSz { sizeErr = setSize(of: win, to: targetSize) }; if doPos { posErr = setPosition(of: win, to: targetPos) } } else { if doPos { posErr = setPosition(of: win, to: targetPos) }; if doSz { sizeErr = setSize(of: win, to: targetSize) } }
        if (posErr == .attributeUnsupported || sizeErr == .attributeUnsupported), let wid = probed.wid { cacheLock.withLock { settableCache.remove(wid: wid) } }
        if (posErr == .invalidUIElement || sizeErr == .invalidUIElement), let wid = probed.wid { invalidateCache(forWindowId: wid) }
      }
      write(pos: needPos, sz: needSize)
      if isFatalAXError(posErr) || isFatalAXError(sizeErr) {
        return FrameApplyResult(sizeBefore: curSize, actualPos: curPos, actualSize: curSize, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr)
      }
      if !readBackAfterWrite { return FrameApplyResult(sizeBefore: curSize, actualPos: needPos ? targetPos : curPos, actualSize: needSize ? targetSize : curSize, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr) }
      let isPosOff: (CGPoint?) -> Bool = { p in posSettable && (p.map { hypot($0.x - targetPos.x, $0.y - targetPos.y) > posTol } ?? false) }
      let isSizeOff: (CGSize?) -> Bool = { s in settable && (s.map { abs($0.width - targetSize.width) > toleranceW || abs($0.height - targetSize.height) > toleranceH } ?? false) }
      var after = readFrame(of: win)
      if after != nil, (isPosOff(after?.origin) || isSizeOff(after?.size)) && retryDelayMicros > 0 && !isPidCircuitOpen(pid) {
        let s1 = min(useconds_t(2_000), retryDelayMicros); usleep(s1); after = readFrame(of: win)
        let pOff = isPosOff(after?.origin), sOff = isSizeOff(after?.size)
        if after != nil && (pOff || sOff) {
          write(pos: posSettable && (pOff || sOff), sz: sOff)
          if !isFatalAXError(posErr) && !isFatalAXError(sizeErr) {
            after = readFrame(of: win); let s2 = retryDelayMicros > s1 ? min(useconds_t(4_000), retryDelayMicros - s1) : 0
            if s2 > 0 && after != nil && (isPosOff(after?.origin) || isSizeOff(after?.size)) { usleep(s2); after = readFrame(of: win); if posSettable && isPosOff(after?.origin) && !isSizeOff(after?.size) { posErr = setPosition(of: win, to: targetPos); after = readFrame(of: win) } }
          }
        }
      }
      return FrameApplyResult(sizeBefore: curSize, actualPos: after?.origin, actualSize: after?.size, sizeSettable: settable, positionSettable: posSettable, posErr: posErr, sizeErr: sizeErr)
    }
  }
  static func walkTree(of root: AXUIElement, maxNodes: Int = 250, maxDepth: Int = 14, visit: (_ element: AXUIElement, _ role: String?, _ depth: Int) -> Bool) {
    walkTree(of: root, maxNodes: maxNodes, maxDepth: maxDepth, budgetSeconds: StageTiming.axWalkDefaultBudgetSeconds, visit: visit)
  }
  static func walkTree(of root: AXUIElement, maxNodes: Int = 250, maxDepth: Int = 14, budgetSeconds: TimeInterval, visit: (_ element: AXUIElement, _ role: String?, _ depth: Int) -> Bool) {
    let rootPid = pidOf(root)
    if rootPid > 0, isPidCircuitOpen(rootPid) { return }
    let deadline = monotonicNow() + max(0.05, budgetSeconds.isFinite ? budgetSeconds : StageTiming.axWalkDefaultBudgetSeconds)
    var visited = 0, consecutiveTimeouts = 0, stack: [(AXUIElement, Int)] = [(root, 0)]
    while let (elem, depth) = stack.popLast(), visited < maxNodes {
      if monotonicNow() >= deadline || (rootPid > 0 && isPidCircuitOpen(rootPid)) { return }
      applyTimeout(elem, seconds: StageTiming.axNodeTimeoutSeconds)
      visited += 1
      let (role, _, roleTimedOut): (String?, AXError, Bool) = axAttrWithError(elem, kAXRoleAttribute as CFString, timeoutHint: StageTiming.axNodeTimeoutSeconds)
      if roleTimedOut {
        consecutiveTimeouts += 1
        if consecutiveTimeouts >= 2 { return }
        continue
      }
      if !visit(elem, role, depth) { return }
      if depth < maxDepth {
        let (raw, _, childTimedOut): ([AnyObject]?, AXError, Bool) = axAttrWithError(elem, kAXChildrenAttribute as CFString, timeoutHint: StageTiming.axNodeTimeoutSeconds)
        if childTimedOut {
          consecutiveTimeouts += 1
          if consecutiveTimeouts >= 2 { return }
          continue
        }
        if let raw { for item in raw.reversed() { if let child = asAXElement(item) { stack.append((child, depth + 1)) } } }
      }
      consecutiveTimeouts = 0
    }
  }
}

struct CGWindowSnapshot: Sendable {
  let wid: CGWindowID, pid: pid_t, layer: Int, bounds: CGRect, ownerName: String, title: String, alpha: Double, isOnscreen: Bool, sharingState: Int

  private static let snapshotLock = NSLock(), onScreenFetchLock = NSLock(), allFetchLock = NSLock()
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
    let now = ProcessInfo.processInfo.systemUptime
    if !forceRefresh, let hit: [CGWindowSnapshot] = snapshotLock.withLock({ onScreenPolicy.shouldReuse(now: now) ? cachedOnScreen : nil }) {
      return layerZeroOnly ? hit.filter { $0.layer == 0 } : hit
    }
    return onScreenFetchLock.withLock {
      let checkNow = ProcessInfo.processInfo.systemUptime
      let cachedResult: (hit: [CGWindowSnapshot]?, gen: UInt64) = snapshotLock.withLock {
        if !forceRefresh, onScreenPolicy.isValid(now: checkNow) {
          _ = onScreenPolicy.shouldReuse(now: checkNow)
          return (cachedOnScreen, onScreenPolicy.generation)
        }
        return (nil, onScreenPolicy.generation)
      }
      if let hit = cachedResult.hit { return layerZeroOnly ? hit.filter { $0.layer == 0 } : hit }
      guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
      let parsed = parseWindowList(list, defaultOnscreen: true)
      let capturedAt = ProcessInfo.processInfo.systemUptime
      snapshotLock.withLock {
        if onScreenPolicy.generation == cachedResult.gen {
          cachedOnScreen = parsed
          onScreenPolicy.recordCapture(now: capturedAt)
        }
      }
      return layerZeroOnly ? parsed.filter { $0.layer == 0 } : parsed
    }
  }

  static func captureAll(layerZeroOnly: Bool = false, forceRefresh: Bool = false) -> [CGWindowSnapshot] {
    let now = ProcessInfo.processInfo.systemUptime
    if !forceRefresh, let hit: [CGWindowSnapshot] = snapshotLock.withLock({ allWindowsPolicy.shouldReuse(now: now) ? cachedAll : nil }) {
      return layerZeroOnly ? hit.filter { $0.layer == 0 } : hit
    }
    return allFetchLock.withLock {
      let checkNow = ProcessInfo.processInfo.systemUptime
      let state: (hit: [CGWindowSnapshot]?, allGen: UInt64, onGen: UInt64) = snapshotLock.withLock {
        if !forceRefresh, allWindowsPolicy.isValid(now: checkNow) {
          _ = allWindowsPolicy.shouldReuse(now: checkNow)
          return (cachedAll, allWindowsPolicy.generation, onScreenPolicy.generation)
        }
        return (nil, allWindowsPolicy.generation, onScreenPolicy.generation)
      }
      if let hit = state.hit { return layerZeroOnly ? hit.filter { $0.layer == 0 } : hit }
      guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
      let parsed = parseWindowList(list, defaultOnscreen: false)
      let capturedAt = ProcessInfo.processInfo.systemUptime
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
}

/// Lightweight event-driven `AXObserver(kAXWindowCreatedNotification)` for the single active frontmost
/// regular PID while Stage is active (`BUG-121` / Iter 13). Zero polling, zero idle wakeups, 0.2s AX timeout,
/// off-main AX IPC registration/teardown, and immediate teardown on app switch, screen sleep, or Stage exit.
@MainActor
final class FrontmostAXWindowCreatedWatcher {
  nonisolated static let axTimeoutSeconds: Float = 0.2
  nonisolated private static let observerQueue = DispatchQueue(label: "macstage.ax.observer", qos: .userInitiated)

  private final class CallbackBox: @unchecked Sendable {
    weak var watcher: FrontmostAXWindowCreatedWatcher?
    let expectedGen: UInt64
    init(watcher: FrontmostAXWindowCreatedWatcher, expectedGen: UInt64) {
      self.watcher = watcher
      self.expectedGen = expectedGen
    }
  }
  private struct UncheckedBox<T>: @unchecked Sendable { let value: T }

  nonisolated(unsafe) private var observer: AXObserver?
  nonisolated(unsafe) private var observedElement: AXUIElement?
  nonisolated(unsafe) private var activeCallbackBox: Unmanaged<CallbackBox>?
  private var observedPid: pid_t = 0
  private var isAttached = false
  private var isRegistering = false
  private var attachGeneration: UInt64 = 0
  private var coalescer = ActivationCoalescer<pid_t>(windowSeconds: 0.032)
  private var deferredFlushWork: DispatchWorkItem?
  private var pendingWindowId: CGWindowID?
  private var onWindowCreated: ((pid_t, CGWindowID?) -> Void)?

  var currentObservedPid: pid_t { observedPid }
  var isRunning: Bool { isAttached && observer != nil && observedPid > 0 }

  deinit {
    let obs = observer, elem = observedElement, box = activeCallbackBox
    observer = nil; observedElement = nil; activeCallbackBox = nil
    guard let obs else { box?.release(); return }
    let wrapped = UncheckedBox(value: (obs, elem, box))
    let removeFromRunLoop: @Sendable () -> Void = {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(wrapped.value.0), .commonModes)
      FrontmostAXWindowCreatedWatcher.observerQueue.async {
        if let el = wrapped.value.1 { _ = AXObserverRemoveNotification(wrapped.value.0, el, kAXWindowCreatedNotification as CFString) }
        wrapped.value.2?.release()
      }
    }
    if Thread.isMainThread { removeFromRunLoop() } else { DispatchQueue.main.async(execute: removeFromRunLoop) }
  }

  func attach(pid: pid_t, onWindowCreated: @escaping (pid_t, CGWindowID?) -> Void) {
    guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted(), !AXWindowGateway.isPidCircuitOpen(pid) else {
      detach()
      return
    }
    if observedPid == pid && (isAttached || isRegistering) {
      self.onWindowCreated = onWindowCreated
      return
    }
    detach()
    self.onWindowCreated = onWindowCreated
    self.observedPid = pid
    self.isRegistering = true
    attachGeneration &+= 1
    let gen = attachGeneration
    let boxWrap = UncheckedBox(value: Unmanaged.passRetained(CallbackBox(watcher: self, expectedGen: gen)))
    Self.observerQueue.async { [weak self] in
      var obs: AXObserver?
      let err = AXObserverCreate(pid, FrontmostAXWindowCreatedWatcher.axCallback, &obs)
      guard err == .success, let createdObserver = obs else {
        boxWrap.value.release()
        DispatchQueue.main.async {
          if let self, self.attachGeneration == gen { self.isRegistering = false; self.observedPid = 0 }
        }
        return
      }
      let appElem = AXUIElementCreateApplication(pid)
      AXWindowGateway.applyTimeout(appElem, seconds: FrontmostAXWindowCreatedWatcher.axTimeoutSeconds)
      let t0 = ProcessInfo.processInfo.systemUptime
      let addErr = AXObserverAddNotification(createdObserver, appElem, kAXWindowCreatedNotification as CFString, boxWrap.value.toOpaque())
      guard addErr == .success || addErr == .notificationAlreadyRegistered else {
        AXWindowGateway.recordAXOutcome(pid: pid, error: addErr, elapsedSeconds: ProcessInfo.processInfo.systemUptime - t0, timeoutSeconds: FrontmostAXWindowCreatedWatcher.axTimeoutSeconds)
        boxWrap.value.release()
        DispatchQueue.main.async {
          if let self, self.attachGeneration == gen { self.isRegistering = false; self.observedPid = 0 }
        }
        return
      }
      let createdWrap = UncheckedBox(value: (createdObserver, appElem, boxWrap.value))
      DispatchQueue.main.async {
        guard let self, self.attachGeneration == gen, self.observedPid == pid else {
          FrontmostAXWindowCreatedWatcher.observerQueue.async {
            _ = AXObserverRemoveNotification(createdWrap.value.0, createdWrap.value.1, kAXWindowCreatedNotification as CFString)
            createdWrap.value.2.release()
          }
          return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(createdWrap.value.0), .commonModes)
        self.observer = createdWrap.value.0
        self.observedElement = createdWrap.value.1
        self.activeCallbackBox = createdWrap.value.2
        self.isRegistering = false
        self.isAttached = true
      }
    }
  }

  func detach() {
    attachGeneration &+= 1
    deferredFlushWork?.cancel()
    deferredFlushWork = nil
    pendingWindowId = nil
    coalescer.reset()
    let obs = observer, elem = observedElement, box = activeCallbackBox
    observer = nil
    observedElement = nil
    activeCallbackBox = nil
    observedPid = 0
    isAttached = false
    isRegistering = false
    onWindowCreated = nil
    if let obs {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
      let wrapped = UncheckedBox(value: (obs, elem, box))
      Self.observerQueue.async {
        if let el = wrapped.value.1 { _ = AXObserverRemoveNotification(wrapped.value.0, el, kAXWindowCreatedNotification as CFString) }
        wrapped.value.2?.release()
      }
    } else {
      box?.release()
    }
  }

  private func scheduleDeferredFlush(after delay: TimeInterval) {
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.isAttached else { return }
      self.deferredFlushWork = nil
      let now = ProcessInfo.processInfo.systemUptime
      if let firedPid = self.coalescer.flushIfDue(now: now) {
        let wid = self.pendingWindowId
        self.pendingWindowId = nil
        if firedPid == self.observedPid {
          AXWindowGateway.invalidateSnapshotCache()
          self.onWindowCreated?(firedPid, wid)
        }
      } else if let rem = self.coalescer.remainingDelay(now: now) {
        if rem <= 0.002, let firedPid = self.coalescer.flushNow(now: now) {
          let wid = self.pendingWindowId
          self.pendingWindowId = nil
          if firedPid == self.observedPid {
            AXWindowGateway.invalidateSnapshotCache()
            self.onWindowCreated?(firedPid, wid)
          }
        } else {
          self.scheduleDeferredFlush(after: max(0.002, rem))
        }
      }
    }
    deferredFlushWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0.001, delay), execute: work)
  }

  private func handleNotification(elementPid: pid_t, windowId: CGWindowID?, expectedGen: UInt64) {
    guard isAttached, attachGeneration == expectedGen else { return }
    let pid = elementPid > 0 ? elementPid : observedPid
    guard pid > 0, pid == observedPid else { return }
    AXWindowGateway.invalidateSnapshotCache()
    let now = ProcessInfo.processInfo.systemUptime
    switch coalescer.submit(pid, now: now) {
    case .executeNow(let firedPid):
      deferredFlushWork?.cancel()
      deferredFlushWork = nil
      pendingWindowId = nil
      onWindowCreated?(firedPid, windowId)
    case .deferUntil(let deadline):
      if let wid = windowId, wid > 0 { pendingWindowId = wid }
      guard deferredFlushWork == nil else { return }
      scheduleDeferredFlush(after: max(0.001, deadline - now))
    }
  }

  nonisolated private static let axCallback: AXObserverCallback = { _, element, _, refcon in
    guard let refcon else { return }
    let box = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
    let gen = box.expectedGen
    var elemPid: pid_t = 0
    _ = AXUIElementGetPid(element, &elemPid)
    let elemWrap = UncheckedBox(value: element)
    // Offload `_AXUIElementGetWindow` IPC off the Main RunLoop so a hung target app never stalls UI.
    FrontmostAXWindowCreatedWatcher.observerQueue.async {
      AXWindowGateway.applyTimeout(elemWrap.value, seconds: FrontmostAXWindowCreatedWatcher.axTimeoutSeconds)
      let wid = AXWindowGateway.windowID(of: elemWrap.value)
      DispatchQueue.main.async {
        box.watcher?.handleNotification(elementPid: elemPid, windowId: wid, expectedGen: gen)
      }
    }
  }
}
