import ApplicationServices
import Cocoa
import SwiftUI

struct RawSystemNotification: Equatable, Sendable { let axIdentifier, appName, title, subtitle, body: String; let isBanner: Bool }
private struct UncheckedAXBox: @unchecked Sendable { let elem: AXUIElement }

final class SystemNotificationMonitor: @unchecked Sendable {
  static let ncBundleId = "com.apple.notificationcenterui", axTimeoutSeconds: Float = 0.2, coalesceDelaySeconds: TimeInterval = 0.08
  private let lock = NSLock(), workQueue = DispatchQueue(label: "macstage.notif.ax", qos: .utility)
  private var isEnabled = false, isScreenAsleep = false, isRunning = false, autoDismissBanner = true, attachedPid: pid_t = 0, generation: UInt64 = 0
  private var observer: AXObserver?, runLoop: CFRunLoop?, runLoopSource: CFRunLoopSource?, coalesceWork: DispatchWorkItem?
  private var wsObservers: [NSObjectProtocol] = [], dismissedOrder: [String] = [], dismissedSet: Set<String> = []
  private var onBaseline: (@Sendable ([String]) -> Void)?, onDeliver: (@MainActor @Sendable ([RawSystemNotification]) -> Int?)?

  static func findDismissAction(in actionNames: [String]) -> String? { actionNames.first(where: NotificationInbox.isDismissActionName) }
  @discardableResult static func performDismissOnce(actionNames: [String], execute: (String) -> AXError) -> Bool { guard let act = findDismissAction(in: actionNames) else { return false }; return execute(act) == .success }
  private static func dismissNativeBannerOnce(_ elem: AXUIElement) {
    AXWindowGateway.applyTimeout(elem, seconds: axTimeoutSeconds); var ref: CFArray?
    guard AXUIElementCopyActionNames(elem, &ref) == .success, let names = ref as? [String] else { return }
    _ = performDismissOnce(actionNames: names) { AXUIElementPerformAction(elem, $0 as CFString) }
  }
  private static let axCallback: AXObserverCallback = { _, _, _, refcon in
    guard let refcon else { return }; Unmanaged<SystemNotificationMonitor>.fromOpaque(refcon).takeUnretainedValue().scheduleCoalescedScan()
  }
  private func isGenerationCurrent(_ gen: UInt64) -> Bool {
    lock.withLock { isEnabled && !isScreenAsleep && isRunning && generation == gen }
  }
  func configure(enabled: Bool, autoDismissBanner: Bool, isScreenAsleep: Bool, onBaseline: @escaping @Sendable ([String]) -> Void, onDeliver: @escaping @MainActor @Sendable ([RawSystemNotification]) -> Int?) {
    lock.withLock {
      self.isEnabled = enabled; self.isScreenAsleep = isScreenAsleep
      self.autoDismissBanner = autoDismissBanner; self.onBaseline = onBaseline; self.onDeliver = onDeliver
    }
    guard enabled && !isScreenAsleep && AXIsProcessTrusted() else { stop(); return }
    installWorkspaceObserversIfNeeded(); attachToNotificationCenterIfNeeded()
  }
  func stop() {
    let (obs, rl, src, ws, work) = lock.withLock { () -> (AXObserver?, CFRunLoop?, CFRunLoopSource?, [NSObjectProtocol], DispatchWorkItem?) in
      generation &+= 1; isEnabled = false; isRunning = false; attachedPid = 0
      let r = (observer, runLoop, runLoopSource, wsObservers, coalesceWork)
      (observer, runLoop, runLoopSource, coalesceWork) = (nil, nil, nil, nil); wsObservers.removeAll(); return r
    }
    work?.cancel(); ws.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    if let rl {
      CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
        if let src { CFRunLoopRemoveSource(rl, src, .defaultMode) }
        CFRunLoopStop(rl)
      }
      CFRunLoopWakeUp(rl)
    }
    _ = obs
  }
  func requestSnapshotCalibration() {
    guard AXIsProcessTrusted() else { return }
    let (active, pid) = lock.withLock { (isEnabled && !isScreenAsleep, isRunning ? attachedPid : 0) }
    guard active else { return }
    if pid > 0 { workQueue.async { [weak self] in self?.scanNotificationCenter(pid: pid, isBaseline: false) } } else { attachToNotificationCenterIfNeeded() }
  }
  private func installWorkspaceObserversIfNeeded() {
    guard lock.withLock({ wsObservers.isEmpty }) else { return }; let ws = NSWorkspace.shared.notificationCenter
    let obs = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map { n in
      ws.addObserver(forName: n, object: nil, queue: nil) { [weak self] note in
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.bundleIdentifier?.caseInsensitiveCompare(Self.ncBundleId) == .orderedSame else { return }
        self?.workQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
          guard let self, self.lock.withLock({ self.isEnabled && !self.isScreenAsleep }) else { return }
          self.attachToNotificationCenterIfNeeded()
        }
      }
    }
    lock.withLock { if wsObservers.isEmpty { wsObservers = obs } else { obs.forEach { ws.removeObserver($0) } } }
  }
  private func attachToNotificationCenterIfNeeded() {
    guard AXIsProcessTrusted(), lock.withLock({ isEnabled && !isScreenAsleep }) else { return }
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: Self.ncBundleId).first?.processIdentifier, pid > 0 else { return }
    let (startGen, oldRL, oldSrc) = lock.withLock { () -> (UInt64?, CFRunLoop?, CFRunLoopSource?) in
      guard isEnabled && !isScreenAsleep else { return (nil, nil, nil) }
      if isRunning && attachedPid == pid { return (nil, nil, nil) }
      generation &+= 1; let g = generation, prevRL = runLoop, prevSrc = runLoopSource; (observer, runLoop, runLoopSource) = (nil, nil, nil); isRunning = true; attachedPid = pid; return (g, prevRL, prevSrc)
    }
    if let oldRL {
      CFRunLoopPerformBlock(oldRL, CFRunLoopMode.defaultMode.rawValue) {
        if let oldSrc { CFRunLoopRemoveSource(oldRL, oldSrc, .defaultMode) }
        CFRunLoopStop(oldRL)
      }
      CFRunLoopWakeUp(oldRL)
    }
    guard let gen = startGen else { return }
    let t = Thread { [weak self] in self?.runObserverLoop(pid: pid, gen: gen) }
    t.name = "macstage.notif.ax.runloop"; t.qualityOfService = .utility; t.start()
  }
  private func runObserverLoop(pid: pid_t, gen: UInt64) {
    var obs: AXObserver?; guard AXObserverCreate(pid, Self.axCallback, &obs) == .success, let obs else { lock.withLock { if generation == gen { isRunning = false; attachedPid = 0 } }; return }
    let appEl = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(appEl, seconds: Self.axTimeoutSeconds)
    let notes = [kAXLayoutChangedNotification, kAXWindowCreatedNotification, kAXCreatedNotification].map { $0 as CFString }, ctx = Unmanaged.passUnretained(self).toOpaque()
    for n in notes { _ = AXObserverAddNotification(obs, appEl, n, ctx) }; let src = AXObserverGetRunLoopSource(obs), rl = CFRunLoopGetCurrent()
    guard lock.withLock({ guard isEnabled && !isScreenAsleep && generation == gen else { return false }; observer = obs; runLoop = rl; runLoopSource = src; return true }) else {
      for n in notes { _ = AXObserverRemoveNotification(obs, appEl, n) }
      CFRunLoopSourceInvalidate(src)
      return
    }
    CFRunLoopAddSource(rl, src, .defaultMode)
    workQueue.async { [weak self] in self?.scanNotificationCenter(pid: pid, isBaseline: true) }
    // Bounded RunLoop slices eliminate CFRunLoopStop TOCTOU permanent thread leaks while sleeping idly in kernel mach_msg.
    while isGenerationCurrent(gen) {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 2.0, false) }
    }
    for n in notes { _ = AXObserverRemoveNotification(obs, appEl, n) }
    CFRunLoopRemoveSource(rl, src, .defaultMode)
    CFRunLoopSourceInvalidate(src)
    lock.withLock { if generation == gen { isRunning = false; attachedPid = 0; (observer, runLoop, runLoopSource) = (nil, nil, nil) } }
  }
  private func scheduleCoalescedScan() {
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      let pid = self.lock.withLock { (self.isEnabled && !self.isScreenAsleep && self.isRunning) ? self.attachedPid : 0 }
      if pid > 0 { self.scanNotificationCenter(pid: pid, isBaseline: false) }
    }
    lock.withLock { coalesceWork?.cancel(); coalesceWork = item }; workQueue.asyncAfter(deadline: .now() + Self.coalesceDelaySeconds, execute: item)
  }
  private static func copyBatch(_ el: AXUIElement, _ attrs: [CFString]) -> [CFString: AnyObject] {
    var out: CFArray?; guard AXUIElementCopyMultipleAttributeValues(el, attrs as CFArray, [], &out) == .success, let arr = out as? [AnyObject], arr.count == attrs.count else { return [:] }
    return Dictionary(uniqueKeysWithValues: zip(attrs, arr))
  }
  private static func strVal(_ m: [CFString: AnyObject], _ k: CFString) -> String { (m[k].flatMap { CFGetTypeID($0) == CFStringGetTypeID() ? ($0 as? String) : nil }) ?? "" }
  private static func childElems(_ m: [CFString: AnyObject]) -> [AXUIElement] { (m[kAXChildrenAttribute as CFString] as? [AnyObject])?.compactMap { AXWindowGateway.asAXElement($0) } ?? [] }
  private static func extractFields(from banner: AXUIElement) -> (title: String, subtitle: String, body: String) {
    let attrs: [CFString] = [kAXRoleAttribute as CFString, kAXIdentifierAttribute as CFString, kAXValueAttribute as CFString, kAXChildrenAttribute as CFString]
    var title = "", sub = "", body = "", stack: [(AXUIElement, Int)] = [(banner, 0)], seen = 0
    while let (el, d) = stack.popLast(), seen < 28 {
      seen += 1; AXWindowGateway.applyTimeout(el, seconds: axTimeoutSeconds); let m = copyBatch(el, attrs)
      if strVal(m, kAXRoleAttribute as CFString) == "AXStaticText" {
        let id = strVal(m, kAXIdentifierAttribute as CFString), val = strVal(m, kAXValueAttribute as CFString).trimmingCharacters(in: .whitespacesAndNewlines)
        if !val.isEmpty { if id == "title" && title.isEmpty { title = val } else if id == "subtitle" && sub.isEmpty { sub = val } else if (id == "body" || id.isEmpty) && body.isEmpty { body = val } }
      }
      if d < 4 { for c in childElems(m).reversed() { stack.append((c, d + 1)) } }
    }
    return (title, sub, body)
  }
  private func rememberDismissed(_ key: String) -> Bool {
    lock.withLock { guard dismissedSet.insert(key).inserted else { return false }; dismissedOrder.append(key); while dismissedOrder.count > NotificationInbox.maxUUIDHistory { dismissedSet.remove(dismissedOrder.removeFirst()) }; return true }
  }
  private func scanNotificationCenter(pid: pid_t, isBaseline: Bool) {
    let gen = lock.withLock { generation }
    guard AXIsProcessTrusted(), isGenerationCurrent(gen), lock.withLock({ attachedPid == pid }) else { return }
    let appEl = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(appEl, seconds: Self.axTimeoutSeconds)
    var winRef: CFTypeRef?; guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winRef) == .success, let wins = winRef as? [AXUIElement], !wins.isEmpty else { return }
    let attrs: [CFString] = [kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString, kAXIdentifierAttribute as CFString, kAXDescriptionAttribute as CFString, kAXChildrenAttribute as CFString]
    var found: [(RawSystemNotification, AXUIElement)] = []
    for w in wins {
      var stack: [(AXUIElement, Int)] = [(w, 0)], visited = 0
      while let (el, d) = stack.popLast(), visited < 160 {
        visited += 1; AXWindowGateway.applyTimeout(el, seconds: Self.axTimeoutSeconds); let m = Self.copyBatch(el, attrs)
        if Self.strVal(m, kAXRoleAttribute as CFString) == "AXMenuBar" { continue }
        let sub = Self.strVal(m, kAXSubroleAttribute as CFString)
        if sub == "AXNotificationCenterBanner" || sub == "AXNotificationCenterAlert" {
          let axId = Self.strVal(m, kAXIdentifierAttribute as CFString), desc = Self.strVal(m, kAXDescriptionAttribute as CFString), f = Self.extractFields(from: el)
          found.append((RawSystemNotification(axIdentifier: axId, appName: NotificationInbox.extractSourceAppName(description: desc, title: f.title, body: f.body), title: f.title, subtitle: f.subtitle, body: f.body, isBanner: sub == "AXNotificationCenterBanner"), el)); continue
        }
        if d < 10 { for c in Self.childElems(m).reversed() { stack.append((c, d + 1)) } }
      }
    }
    let (baseCb, deliverCb) = lock.withLock { (onBaseline, onDeliver) }
    guard isGenerationCurrent(gen) else { return }
    if isBaseline {
      let ids = found.map(\.0.axIdentifier).filter { !$0.isEmpty }
      ids.forEach { _ = rememberDismissed($0) }
      baseCb?(ids)
      return
    }
    guard !found.isEmpty, let deliverCb else { return }
    let batch = found.map(\.0)
    let handles = found.map { UncheckedAXBox(elem: $0.1) }
    Task { @MainActor [weak self] in
      guard let self, self.isGenerationCurrent(gen),
            let index = deliverCb(batch), batch.indices.contains(index) else { return }
      let raw = batch[index]
      guard raw.isBanner, !raw.axIdentifier.isEmpty else { return }
      let box = handles[index]
      self.workQueue.async { [weak self] in
        guard let self, self.isGenerationCurrent(gen), self.lock.withLock({ self.autoDismissBanner }),
              AXWindowGateway.string(of: box.elem, attribute: kAXIdentifierAttribute as CFString) == raw.axIdentifier,
              self.isGenerationCurrent(gen), self.rememberDismissed(raw.axIdentifier) else { return }
        Self.dismissNativeBannerOnce(box.elem)
      }
    }
  }
}

private final class NonActivatingBannerPanel: NSPanel { override var canBecomeKey: Bool { false }; override var canBecomeMain: Bool { false } }
@MainActor final class NotificationBannerPanelController {
  private var panel: NonActivatingBannerPanel?, hosting: NSHostingView<AnyView>?
  var isVisible: Bool { panel?.isVisible == true }
  func sync(store: MissionStore) {
    guard !store.isScreenAsleep, store.notificationTakeoverEnabled, store.viewMode == .stage, let item = store.activeNotificationBanner, NotificationInbox.shouldPresentBanner(dndEnabled: store.notificationDndEnabled, hasBlockingModal: store.hasBlockingModal) else { hide(); return }
    let root = AnyView(NotificationBannerCardView(item: item, palette: StagePalette(theme: store.theme), onTap: { [weak store] in store?.focusNotificationSource(item) }, onDismiss: { [weak store] in store?.dismissActiveNotificationBanner() }, onHoverChanged: { [weak store] in store?.setNotificationBannerHovered($0) }).preferredColorScheme(store.theme == .dusk ? .dark : .light))
    let p = panel ?? { let w = NonActivatingBannerPanel(contentRect: NSRect(x: 0, y: 0, width: 344, height: 86), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false); w.level = .floating; w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false; w.hidesOnDeactivate = false; w.isReleasedWhenClosed = false; w.ignoresMouseEvents = false; w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; panel = w; return w }()
    if let h = hosting { h.rootView = root } else { let h = NSHostingView(rootView: root); hosting = h; p.contentView = h }
    hosting?.layoutSubtreeIfNeeded(); let h = max(72, min(124, ceil(hosting?.fittingSize.height ?? 86))), matchId = store.activeStageDisplayID ?? store.preferredStageDisplayMatch()?.id
    let scr = NSScreen.screens.first(where: { (($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value) == matchId }) ?? NSScreen.main ?? NSScreen.screens.first
    let vis = scr?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900), topBarMinY = vis.maxY - StageLayout.singleRowTopBarHeight
    p.setFrame(NSRect(x: vis.maxX - 344 - 12, y: topBarMinY - 8 - h, width: 344, height: h), display: true); p.orderFrontRegardless()
  }
  func hide() { panel?.orderOut(nil); hosting?.rootView = AnyView(EmptyView()) }
  func close() { panel?.orderOut(nil); panel?.contentView = nil; hosting = nil; panel = nil }
}

private final class DockBadgeCache: @unchecked Sendable {
  private let lock = NSLock(), queue = DispatchQueue(label: "macstage.dock.badges", qos: .utility)
  private var badges: [String: String] = [:], lastAt: TimeInterval = 0, inFlight = false
  func badge(for e: StageEntity) -> String? { lock.withLock { badges[e.name.lowercased()] ?? e.processName.flatMap { badges[$0.lowercased()] } } }
  func refreshIfNeeded(minInterval: TimeInterval = 3) {
    guard AXIsProcessTrusted() else { return }; let now = ProcessInfo.processInfo.systemUptime
    guard lock.withLock({ guard !inFlight, now - lastAt >= minInterval else { return false }; inFlight = true; lastAt = now; return true }) else { return }
    queue.async { [self] in let next = Self.readDockBadges(); lock.withLock { badges = next; inFlight = false } }
  }
  private static func readDockBadges() -> [String: String] {
    guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else { return [:] }
    let appEl = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(appEl, seconds: 0.35); var out: [String: String] = [:]
    AXWindowGateway.walkTree(of: appEl, maxNodes: 180, maxDepth: 2) { item, _, d in
      if d == 2, let t = AXWindowGateway.title(of: item)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, let l = AXWindowGateway.string(of: item, attribute: "AXStatusLabel" as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty { out[t.lowercased()] = l }
      return true
    }
    return out
  }
}

extension MissionStore {
  private nonisolated static let dockBadgeCache = DockBadgeCache()
  func universalAppSignals() -> [UniversalAppSignal] {
    let statusAccs = directQuotaAccounts.filter { $0.statusText?.isEmpty == false }; var matched = Set<String>()
    var signals: [UniversalAppSignal] = EntityMerger.runningRepresentatives(entities).map { e in
      let snap = transcriptService.snapshot(for: e.id), last = snap?.turns.last { $0.role != .status }
      let updated = snap.flatMap { s in s.availableSessions.first { $0.id == s.activeSessionId }?.updatedAt.timeIntervalSince1970 } ?? 0
      let hit = statusAccs.isEmpty ? nil : QuotaMatcher.bestEntityQuota(QuotaEntityQuery(bundleId: e.bundleId, processName: e.processName, appName: e.name, windowTitle: e.windowTitle, boundProvider: quotaProviderBindings[e.baseId]), in: statusAccs)
      if let hit { matched.insert(hit.provider.lowercased()) }
      return UniversalAppSignal(entityId: e.id, appName: e.windowBadge ?? e.name, windowTitle: e.windowTitle, badgeLabel: e.dockBadgeLabel ?? Self.dockBadgeCache.badge(for: e), isBusy: e.isStreaming, isStreaming: e.isStreaming, unreadCount: e.unreadCount, lastTurnId: last?.id, lastTurnRole: last.map { $0.role == .assistant ? "assistant" : "user" }, lastAssistantPreview: Self.tickerPreview(snap?.turns.last { $0.role == .assistant }?.text ?? ""), sessionUpdatedAt: updated, statusHint: hit?.statusText)
    }
    for acc in statusAccs where acc.isActiveAccount && matched.insert(acc.provider.lowercased()).inserted { if let st = acc.statusText, !st.isEmpty { signals.append(UniversalAppSignal(entityId: "quota-standalone:\(acc.provider)", appName: QuotaMatcher.providerDisplayName(for: acc), statusHint: st)) } }
    return signals
  }
  static func tickerPreview(_ text: String) -> String { String((text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty && !$0.hasPrefix("```") } ?? "").drop { "#>*-` ".contains($0) }.prefix(36)) }
  func refreshAgentTicker() {
    guard showActivityMarquee else { return }
    if !isScreenAsleep && !StageActivity.isIdle { Self.dockBadgeCache.refreshIfNeeded(minInterval: 3) }
    let signals = universalAppSignals(), now = Date().timeIntervalSince1970; agentFeed.ingestUniversal(signals, now: now); var items = agentFeed.universalTickerItems(signals, now: now)
    if notificationMergeToMarquee { let nItems = notificationInbox.marqueeItems(now: now, ttl: 120.0, limit: 4); if !nItems.isEmpty { var seen = Set<String>(); items = Array((nItems + items).filter { seen.insert($0.id).inserted }.sorted(by: AgentActivityFeed.compareItems).prefix(8)) } }
    if items != agentTickerItems { agentTickerItems = items }
  }
  func applyPersistedNotificationSettings(_ raw: [String: Data]) {
    let dec = JSONDecoder(); func b(_ k: String) -> Bool? { raw[k].flatMap { try? dec.decode(Bool.self, from: $0) } }
    if let v = b("notif_takeover_enabled") { notificationTakeoverEnabled = v }; if let v = b("notif_auto_dismiss_banner") { notificationAutoDismissNativeBanner = v }
    if let v = b("notif_dnd_enabled") { notificationDndEnabled = v }; if let v = b("notif_merge_marquee") { notificationMergeToMarquee = v }
  }
  func setNotificationTakeoverEnabled(_ enabled: Bool) { guard notificationTakeoverEnabled != enabled else { return }; notificationTakeoverEnabled = enabled; storage.saveSetting(key: "notif_takeover_enabled", value: enabled); syncNotificationMonitorState() }
  func setNotificationAutoDismissNativeBanner(_ enabled: Bool) { guard notificationAutoDismissNativeBanner != enabled else { return }; notificationAutoDismissNativeBanner = enabled; storage.saveSetting(key: "notif_auto_dismiss_banner", value: enabled); syncNotificationMonitorState() }
  func setNotificationDndEnabled(_ enabled: Bool) { guard notificationDndEnabled != enabled else { return }; notificationDndEnabled = enabled; storage.saveSetting(key: "notif_dnd_enabled", value: enabled); if enabled { dismissActiveNotificationBanner() } }
  func setNotificationMergeToMarquee(_ enabled: Bool) { guard notificationMergeToMarquee != enabled else { return }; notificationMergeToMarquee = enabled; storage.saveSetting(key: "notif_merge_marquee", value: enabled); refreshAgentTicker() }
  func startNotificationTakeoverIfNeeded() {
    installSystemSleepObservers()
    syncNotificationMonitorState()
  }
  nonisolated static func mayDismissNativeBanner(accepted: Bool, visible: Bool, enabled: Bool,
      sleeping: Bool, blocked: Bool, dnd: Bool, shuttingDown: Bool) -> Bool {
    accepted && visible && enabled && !sleeping && !blocked && !dnd && !shuttingDown
  }
  func syncNotificationMonitorState() {
    if isScreenAsleep || !notificationTakeoverEnabled { dismissActiveNotificationBanner() }
    #if !MACSTAGE_TESTING
    notificationMonitor.configure(enabled: !hasShutDown && notificationTakeoverEnabled, autoDismissBanner: notificationAutoDismissNativeBanner, isScreenAsleep: isScreenAsleep,
      onBaseline: { [weak self] ids in Task { @MainActor [weak self] in
        guard let self, !self.hasShutDown else { return }
        self.notificationInbox.seedBaseline(axIdentifiers: ids)
      } },
      onDeliver: { [weak self] batch in
        guard let self, !self.hasShutDown, !self.isScreenAsleep, self.notificationTakeoverEnabled else { return nil }
        let now = Date().timeIntervalSince1970
        let inserted = batch.map { self.receiveSystemNotification($0, now: now) }
        guard let shown = self.activeNotificationBanner,
              let index = inserted.firstIndex(where: { $0?.id == shown.id }),
              Self.mayDismissNativeBanner(accepted: batch[index].isBanner,
                visible: self.viewMode == .stage && self.notificationBannerPanel.isVisible,
                enabled: self.notificationAutoDismissNativeBanner, sleeping: self.isScreenAsleep,
                blocked: self.hasBlockingModal, dnd: self.notificationDndEnabled, shuttingDown: self.hasShutDown)
        else { return nil }
        return index
      })
    #endif
  }
  func stopNotificationTakeoverAndPurge() {
    notificationSleepObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; notificationSleepObservers.removeAll()
    notificationBannerDismissTask?.cancel(); notificationBannerDismissTask = nil; notificationMonitor.stop(); notificationBannerPanel.close()
    notificationInbox.clearAll(resetHistory: true)
    if !notificationItems.isEmpty { notificationItems = [] }
    if activeNotificationBanner != nil { activeNotificationBanner = nil }
    isNotificationBannerHovered = false
  }
  private func resolveNotificationApp(appName: String) -> (bundleId: String?, appPath: String?) {
    let q = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); guard !q.isEmpty else { return (nil, nil) }
    if let e = entities.first(where: { $0.name.lowercased() == q || $0.processName?.lowercased() == q }) { return (e.bundleId.isEmpty ? nil : e.bundleId, e.appPath) }
    if let r = runningApps.first(where: { $0.name.lowercased() == q || $0.processName?.lowercased() == q }) { return (r.bundleId.isEmpty ? nil : r.bundleId, r.appPath.isEmpty ? nil : r.appPath) }
    if let i = installedApps.first(where: { $0.name.lowercased() == q }) { return (i.bundleId.isEmpty ? nil : i.bundleId, i.appPath) }
    if let a = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == q }) { return (a.bundleIdentifier, a.bundleURL?.path) }
    return (nil, nil)
  }
  @discardableResult func receiveSystemNotification(_ raw: RawSystemNotification, now: Double = Date().timeIntervalSince1970) -> SystemNotificationItem? {
    let res = resolveNotificationApp(appName: raw.appName)
    let inserted = notificationInbox.ingest(axIdentifier: raw.axIdentifier, appName: raw.appName, bundleId: res.bundleId, appPath: res.appPath, title: raw.title, subtitle: raw.subtitle, body: raw.body, now: now)
    if notificationItems != notificationInbox.items { notificationItems = notificationInbox.items }
    if let item = inserted {
      if NotificationInbox.shouldPresentBanner(dndEnabled: notificationDndEnabled, hasBlockingModal: hasBlockingModal) { presentNotificationBanner(item) }
      if notificationMergeToMarquee && showActivityMarquee { refreshAgentTicker() }
    }
    return inserted
  }
  func presentNotificationBanner(_ item: SystemNotificationItem) { isNotificationBannerHovered = false; activeNotificationBanner = item; scheduleNotificationBannerDismiss() }
  func dismissActiveNotificationBanner() { notificationBannerDismissTask?.cancel(); notificationBannerDismissTask = nil; isNotificationBannerHovered = false; if activeNotificationBanner != nil { activeNotificationBanner = nil } else { notificationBannerPanel.hide() } }
  func setNotificationBannerHovered(_ hovered: Bool) { isNotificationBannerHovered = hovered; if hovered { notificationBannerDismissTask?.cancel(); notificationBannerDismissTask = nil } else if activeNotificationBanner != nil { scheduleNotificationBannerDismiss() } }
  func syncNotificationBannerPanel() { notificationBannerPanel.sync(store: self) }
  private func scheduleNotificationBannerDismiss() { notificationBannerDismissTask?.cancel(); notificationBannerDismissTask = Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 4_500_000_000); guard !Task.isCancelled, let self, !self.hasShutDown, !self.isNotificationBannerHovered else { return }; self.dismissActiveNotificationBanner() } }
  func markNotificationRead(_ id: String) { notificationInbox.markRead(id); if notificationItems != notificationInbox.items { notificationItems = notificationInbox.items }; if notificationMergeToMarquee { refreshAgentTicker() } }
  func markAllNotificationsRead() { notificationInbox.markAllRead(); if notificationItems != notificationInbox.items { notificationItems = notificationInbox.items }; if notificationMergeToMarquee { refreshAgentTicker() } }
  func dismissNotification(_ id: String) { notificationInbox.dismiss(id); if notificationItems != notificationInbox.items { notificationItems = notificationInbox.items }; if activeNotificationBanner?.id == id { dismissActiveNotificationBanner() }; if notificationMergeToMarquee { refreshAgentTicker() } }
  func clearAllNotifications() { notificationInbox.clearAll(); if !notificationItems.isEmpty { notificationItems = [] }; dismissActiveNotificationBanner(); if notificationMergeToMarquee { refreshAgentTicker() } }
  func focusNotificationSource(_ item: SystemNotificationItem) {
    markNotificationRead(item.id); if notificationsPopoverOpen { notificationsPopoverOpen = false }; dismissActiveNotificationBanner()
    let bid = item.bundleId?.lowercased() ?? "", name = item.appName.lowercased()
    let match = entities.first(where: { (!bid.isEmpty && $0.bundleId.lowercased() == bid && $0.windowCount > 0) || (item.appPath != nil && $0.appPath == item.appPath && $0.windowCount > 0) }) ?? entities.first(where: { (!name.isEmpty && ($0.name.lowercased() == name || $0.processName?.lowercased() == name) && $0.windowCount > 0) }) ?? entities.first(where: { (!bid.isEmpty && $0.bundleId.lowercased() == bid) || (!name.isEmpty && $0.name.lowercased() == name) })
    if let e = match { if viewMode == .stage { focusRibbonEntity(e.id) } else if e.windowCount > 0 && e.pid > 0 { openSpatialPeek(e.id) } else { selectEntity(e.id); if !e.bundleId.isEmpty || e.pid > 0 { systemService.activateApp(bundleId: e.bundleId, pid: e.pid > 0 ? e.pid : nil) } }; return }
    if !bid.isEmpty, let r = NSRunningApplication.runningApplications(withBundleIdentifier: item.bundleId ?? "").first { r.activate(options: []); return }
    if let p = item.appPath ?? item.bundleId.flatMap({ AppBundleLocator.appPath(bundleId: $0) }), !p.isEmpty { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: p), configuration: .init()); return }
    if !name.isEmpty, let r = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == name }) { r.activate(options: []) }
  }
}

private struct TickerItemRange: Equatable { let entityId: String; let minX, maxX: CGFloat }
private struct TickerItemRangesKey: PreferenceKey { static var defaultValue: [TickerItemRange] = []; static func reduce(value: inout [TickerItemRange], nextValue: () -> [TickerItemRange]) { value.append(contentsOf: nextValue()) } }
struct AgentTickerView: View {
  @EnvironmentObject var store: MissionStore; var fixedWidth: CGFloat = 480, height: CGFloat = 28, fontSize: CGFloat = 14
  var body: some View {
    AgentTickerContentView(liveFeed: store.liveFeed, theme: store.theme, isSpatialMode: store.viewMode == .spatial, fixedWidth: fixedWidth, height: height, fontSize: fontSize) { eid in
      if eid.hasPrefix("notif:") { if let it = store.notificationItems.first(where: { $0.id == String(eid.dropFirst(6)) }) { store.focusNotificationSource(it) } }
      else if eid.hasPrefix("quota-standalone:") { store.openCustomQuotasDirectory() } else if store.viewMode == .spatial { store.openSpatialPeek(eid) } else { store.focusRibbonEntity(eid) }
    }
  }
}
private struct AgentTickerContentView: View {
  @ObservedObject var liveFeed: LiveFeedState; let theme: ThemeTone; let isSpatialMode: Bool; let fixedWidth, height, fontSize: CGFloat; let onSelectEntity: (String) -> Void
  @State private var itemRanges: [TickerItemRange] = []; @State private var measuredSignature = ""; @State private var isHovered = false
  private static func rangesDifferMaterially(_ lhs: [TickerItemRange], _ rhs: [TickerItemRange], tolerance: CGFloat = 0.5) -> Bool {
    guard lhs.count == rhs.count else { return true }
    for (a, b) in zip(lhs, rhs) {
      if a.entityId != b.entityId || abs(a.minX - b.minX) > tolerance || abs(a.maxX - b.maxX) > tolerance { return true }
    }
    return false
  }
  var body: some View {
    let p = StagePalette(theme: theme), items = liveFeed.agentTickerItems, fb = liveFeed.latestTickerText
    let sig = "\(Int(fontSize))|" + (items.isEmpty ? "empty|\(fb)" : items.map { "\($0.id):\($0.text):\($0.repeatCount)" }.joined(separator: "|"))
    let needsMeasure = !items.isEmpty && measuredSignature != sig
    HorizontalMarqueeView(width: max(48, fixedWidth), height: height, gap: 64, speed: 28, signature: sig, isSpatialMode: isSpatialMode, alwaysMarquee: true, pauseOnHover: false, onTapTrackX: { x in if let eid = itemRanges.first(where: { x >= $0.minX - 6 && x <= $0.maxX + 6 })?.entityId ?? items.first?.entityId { onSelectEntity(eid) } }) { isPrimary in
      let measureThisCopy = isPrimary && needsMeasure
      HStack(spacing: 26) {
        if items.isEmpty { Text(fb).font(.system(size: fontSize)).foregroundColor(p.textSecondary).lineLimit(1) } else {
          ForEach(Array(items.enumerated()), id: \.element.id) { idx, it in
            if idx > 0 { Text("·").font(.system(size: fontSize, weight: .bold)).foregroundColor(p.textMuted.opacity(0.65)).padding(.horizontal, -12) }
            let tint = it.kind == .error ? p.dangerRed : StageAppColors.color(entityId: it.entityId, name: it.name, isDark: p.isDark)
            HStack(spacing: 5) {
              RoundedRectangle(cornerRadius: 1.5).fill(tint).frame(width: 2.5, height: max(10, fontSize - 2))
              Circle().fill(tint).frame(width: 6, height: 6).overlay { if it.kind == .unread || it.kind == .message { Circle().stroke(p.urgentAmber, lineWidth: 1.2).padding(-1.5) } else if it.kind == .error { Circle().stroke(p.dangerRed.opacity(0.6), lineWidth: 1.4).padding(-1.5) } }
              Text(it.name).font(.system(size: fontSize, weight: .semibold)).foregroundColor(tint).lineLimit(1)
              Text(it.repeatCount > 1 ? "\(it.text) ×\(it.repeatCount)" : it.text).font(.system(size: fontSize)).foregroundColor(tint.opacity(p.isDark ? 0.84 : 0.88)).lineLimit(1)
            }.background { if measureThisCopy { GeometryReader { g in let f = g.frame(in: .named("agentTickerTrack")); Color.clear.preference(key: TickerItemRangesKey.self, value: [TickerItemRange(entityId: it.entityId, minX: f.minX, maxX: f.maxX)]) } } }
          }
        }
      }.coordinateSpace(name: "agentTickerTrack")
    }.opacity(isHovered ? 1 : 0.94).onHover { isHovered = $0 }
      .onPreferenceChange(TickerItemRangesKey.self) { next in
        guard !next.isEmpty else { return }
        if Self.rangesDifferMaterially(itemRanges, next, tolerance: 0.5) { itemRanges = next }
        if measuredSignature != sig { measuredSignature = sig }
      }
      .onChange(of: sig) { _, _ in
        if items.isEmpty {
          if !itemRanges.isEmpty { itemRanges = [] }
          if measuredSignature != sig { measuredSignature = sig }
        }
      }
      .help(items.isEmpty ? fb : items.map { "\($0.name)：\($0.text)" }.joined(separator: "\n") + "\n（点击可聚焦对应应用）")
  }
}
enum StageAppColors {
  private typealias RGB = (Double, Double, Double)
  private static let keywords: [([String], RGB, RGB)] = [(["antigravity", "gemini"], (0.42, 0.72, 1), (0.14, 0.44, 0.88)), (["claude"], (1, 0.56, 0.36), (0.82, 0.34, 0.14)), (["codex", "chatgpt", "openai"], (0.25, 0.86, 0.64), (0.06, 0.58, 0.40)), (["wechat", "微信"], (0.24, 0.84, 0.42), (0.07, 0.58, 0.24)), (["cursor"], (0.68, 0.56, 1), (0.42, 0.28, 0.82)), (["windsurf"], (0.28, 0.86, 0.92), (0.06, 0.54, 0.64)), (["trae"], (0.40, 0.92, 0.68), (0.08, 0.60, 0.38)), (["qoder", "qwen"], (0.96, 0.48, 0.76), (0.76, 0.18, 0.52)), (["deepseek"], (0.46, 0.64, 1), (0.18, 0.38, 0.86)), (["kimi"], (0.58, 0.62, 1), (0.30, 0.34, 0.82)), (["terminal", "终端"], (0.96, 0.76, 0.30), (0.70, 0.48, 0.05))]
  private static let fallbacks: [(RGB, RGB)] = [((0.42, 0.76, 0.98), (0.12, 0.46, 0.80)), ((0.98, 0.62, 0.42), (0.78, 0.34, 0.14)), ((0.46, 0.88, 0.64), (0.10, 0.56, 0.32)), ((0.84, 0.58, 0.98), (0.52, 0.24, 0.76)), ((0.98, 0.78, 0.36), (0.70, 0.46, 0.04)), ((0.36, 0.88, 0.84), (0.06, 0.52, 0.56)), ((0.96, 0.52, 0.68), (0.76, 0.18, 0.42)), ((0.64, 0.82, 0.38), (0.32, 0.52, 0.10))]
  private static func rgb(_ c: RGB) -> Color { Color(red: c.0, green: c.1, blue: c.2) }
  static func colorIndex(for key: String, bucketCount: Int) -> Int { guard bucketCount > 0 else { return 0 }; return Int(key.unicodeScalars.reduce(UInt64(5381)) { (($0 &<< 5) &+ $0) &+ UInt64($1.value) } % UInt64(bucketCount)) }
  static func color(entityId: String, name: String, isDark: Bool) -> Color {
    let hay = (entityId + " " + name).lowercased(); if let hit = keywords.first(where: { $0.0.contains(where: hay.contains) }) { return rgb(isDark ? hit.1 : hit.2) }
    let p = fallbacks[colorIndex(for: entityId.isEmpty ? name : entityId, bucketCount: fallbacks.count)]; return rgb(isDark ? p.0 : p.1)
  }
  static func quotaColor(_ l: QuotaHealthLevel, isDark: Bool) -> Color { l == .expired ? (isDark ? Color.white.opacity(0.45) : Color.black.opacity(0.42)) : rgb(l == .high ? (isDark ? (0.24, 0.88, 0.54) : (0.06, 0.58, 0.28)) : (l == .medium ? (isDark ? (0.36, 0.76, 1) : (0.10, 0.46, 0.84)) : (l == .low ? (isDark ? (0.98, 0.74, 0.26) : (0.74, 0.46, 0.04)) : (isDark ? (1, 0.42, 0.42) : (0.82, 0.16, 0.18))))) }
  static func speedColor(_ l: TokenSpeedLevel, isLive: Bool, isDark: Bool) -> Color { let c = rgb(l == .fast ? (isDark ? (0.24, 0.90, 0.58) : (0.06, 0.60, 0.32)) : (l == .normal ? (isDark ? (0.34, 0.80, 1) : (0.08, 0.48, 0.82)) : (l == .slow ? (isDark ? (0.98, 0.74, 0.26) : (0.74, 0.46, 0.04)) : (isDark ? (1, 0.44, 0.44) : (0.82, 0.16, 0.18))))); return isLive ? c : c.opacity(0.72) }
}
