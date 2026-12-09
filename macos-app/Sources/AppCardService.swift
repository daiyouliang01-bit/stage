import ApplicationServices
import Cocoa
import os
struct AppFileEntry: Identifiable, Equatable { let id, name, path, sizeText, mtimeLabel: String; let isDirectory: Bool }
struct AppCardSnapshot: Equatable {
  enum CardFlavor: String, Equatable { case finder, terminal, systemSettings, notes, flclash, genericApp }
  let entityId, headerTitle, subtitle: String; let flavor: CardFlavor
  let items: [String]; let files: [AppFileEntry]; let monospacedBody: String?; let updatedAt: Date
  static func == (l: Self, r: Self) -> Bool { l.entityId == r.entityId && l.flavor == r.flavor && l.headerTitle == r.headerTitle && l.subtitle == r.subtitle && l.items == r.items && l.files == r.files && l.monospacedBody == r.monospacedBody }
}
@MainActor
final class AppCardService: ObservableObject {
  struct DirectoryEntryMeta: Equatable { let name, path: String; let isDirectory: Bool; let sizeBytes: Int64; let mtime: Date }
  @Published var snapshotsByEntityId: [String: AppCardSnapshot] = [:]
  @Published var finderFolderOverrideByEntityId: [String: String] = [:]
  var isScanningAllowed = true { didSet { syncLoop(); if isScanningAllowed && !oldValue && pendingRefresh { Task { await refreshNow() } } } }
  private var targetEntities: [StageEntity] = [], loopTask: Task<Void, Never>?, isStarted = false, isScanning = false, pendingRefresh = false
  private let projectRoot = AppPaths.projectRoot
  private nonisolated static let manualAXPids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])
  private nonisolated static let dirCache = OSAllocatedUnfairLock<[String: (mtime: Date, entries: [AppFileEntry])]>(initialState: [:])
  private nonisolated static let dirDateLock = NSLock(), dirDateFmt: DateFormatter = { let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"; return df }()
  private nonisolated static let termHints = ["com.apple.terminal", "iterm", "warp", "ghostty", "alacritty", "kitty", "wezterm"]
  private nonisolated static let chromeNoise: Set<String> = ["window", "windowsharingsessionbutton", "close", "close button", "minimize", "minimize button", "zoom", "zoom button", "full screen", "enter full screen", "exit full screen", "toolbar", "title bar", "scroll bar", "horizontal scroll bar", "vertical scroll bar", "关闭", "最小化", "缩放", "全屏幕", "进入全屏幕", "退出全屏幕", "工具栏", "标题栏", "滚动条"]
  func start() { isStarted = true; syncLoop() }
  func stop() { isStarted = false; loopTask?.cancel(); loopTask = nil }
  func snapshot(for entityId: String) -> AppCardSnapshot? { snapshotsByEntityId[entityId] }
  func setFinderDirectory(_ path: String, for entityId: String) { finderFolderOverrideByEntityId[entityId] = path; Task { await refreshNow() } }
  func updateTargets(entities: [StageEntity]) {
    let rel = entities.filter { $0.cardSource == .structuredAppCard }, chg = rel.map(\.id) != targetEntities.map(\.id)
    targetEntities = rel; syncLoop(); if chg && isScanningAllowed && !rel.isEmpty && NSApp.isActive { Task { await refreshNow() } }
  }
  private func syncLoop() {
    guard isStarted && isScanningAllowed && !targetEntities.isEmpty else { loopTask?.cancel(); loopTask = nil; return }; guard loopTask == nil else { return }
    loopTask = Task { [weak self] in while !Task.isCancelled { if let self, self.isScanningAllowed, !self.targetEntities.isEmpty, NSApp.isActive { await self.refreshNow() }; try? await Task.sleep(nanoseconds: 2_400_000_000) } }
  }
  private func refreshNow() async {
    guard isScanningAllowed else { return }; guard !isScanning else { pendingRefresh = true; return }; let ents = targetEntities; guard !ents.isEmpty else { return }
    let ov = finderFolderOverrideByEntityId, root = projectRoot; isScanning = true; pendingRefresh = false
    let res = await Task.detached(priority: .utility) { Self.collectAll(entities: ents, overrides: ov, projectRoot: root) }.value
    if res != snapshotsByEntityId { snapshotsByEntityId = res }; isScanning = false
    if pendingRefresh && isScanningAllowed && NSApp.isActive { pendingRefresh = false; await refreshNow() }
  }
  nonisolated static func sortDirectoryEntries(_ entries: [DirectoryEntryMeta]) -> [DirectoryEntryMeta] { entries.sorted { $0.mtime != $1.mtime ? $0.mtime > $1.mtime : ($0.isDirectory != $1.isDirectory ? $0.isDirectory : ($0.name != $1.name ? $0.name < $1.name : $0.path < $1.path)) } }
  nonisolated static func isAXChromeNoise(_ text: String) -> Bool { let n = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return n.isEmpty || chromeNoise.contains(n) }
  nonisolated static func resolveFinderDirectory(overridePath: String?, windowTitle: String, projectRoot: String) -> URL {
    let fm = FileManager.default; if let ov = overridePath, fm.fileExists(atPath: ov) { return URL(fileURLWithPath: ov) }
    let home = fm.homeDirectoryForCurrentUser, clean = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines), root = URL(fileURLWithPath: projectRoot)
    var known: [String: URL] = ["下载": home.appendingPathComponent("Downloads"), "Downloads": home.appendingPathComponent("Downloads"), "桌面": home.appendingPathComponent("Desktop"), "Desktop": home.appendingPathComponent("Desktop"), "文稿": home.appendingPathComponent("Documents"), "Documents": home.appendingPathComponent("Documents"), "应用程序": URL(fileURLWithPath: "/Applications"), "Applications": URL(fileURLWithPath: "/Applications")]
    if !root.lastPathComponent.isEmpty { known[root.lastPathComponent] = root }
    if let hit = known[clean], fm.fileExists(atPath: hit.path) { return hit }
    if !clean.isEmpty, let hit = [home.appendingPathComponent(clean), home.appendingPathComponent("Documents/\(clean)"), home.appendingPathComponent("Desktop/\(clean)"), root.deletingLastPathComponent().appendingPathComponent(clean)].first(where: { fm.fileExists(atPath: $0.path) }) { return hit }
    return home.appendingPathComponent("Downloads")
  }
  private nonisolated static func collectAll(entities: [StageEntity], overrides: [String: String], projectRoot: String) -> [String: AppCardSnapshot] {
    var out: [String: AppCardSnapshot] = [:]; let trusted = AXIsProcessTrusted(), now = Date(), home = FileManager.default.homeDirectoryForCurrentUser.path
    func snap(_ id: String, _ fl: AppCardSnapshot.CardFlavor, _ t: String, _ s: String, items: [String] = [], files: [AppFileEntry] = [], mono: String? = nil) -> AppCardSnapshot { AppCardSnapshot(entityId: id, headerTitle: t, subtitle: s, flavor: fl, items: items, files: files, monospacedBody: mono, updatedAt: now) }
    for e in entities {
      let bid = e.bundleId.lowercased()
      if bid == BundleID.flclash { out[e.id] = snap(e.id, .flclash, "FlClash 网络节点与分流", "本地原生控制"); continue }
      if bid == "com.apple.finder" {
        let axT = (trusted && e.pid > 0) ? AXWindowGateway.findWindow(pid: pid_t(e.pid), windowTitle: "", windowId: e.windowId).flatMap(AXWindowGateway.title(of:)) : nil
        let dir = resolveFinderDirectory(overridePath: overrides[e.id], windowTitle: axT ?? e.windowTitle, projectRoot: projectRoot)
        out[e.id] = snap(e.id, .finder, dir.lastPathComponent.isEmpty ? dir.path : dir.lastPathComponent, dir.path.replacingOccurrences(of: home, with: "~"), files: listDir(dir)); continue
      }
      if trusted && e.pid > 0, !manualAXPids.withLock({ $0.contains(pid_t(e.pid)) }), AXWindowGateway.supportsChromiumAXFlags(pid: pid_t(e.pid)) {
        let el = AXUIElementCreateApplication(pid_t(e.pid)); AXWindowGateway.applyTimeout(el, seconds: 0.4); _ = AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        manualAXPids.withLock { if $0.count > 128 { $0.removeAll(keepingCapacity: true) }; $0.insert(pid_t(e.pid)) }
      }
      let fl: AppCardSnapshot.CardFlavor = termHints.contains(where: bid.contains) ? .terminal : (bid.contains("systempreferences") ? .systemSettings : (bid.contains("notes") ? .notes : .genericApp))
      guard trusted, e.pid > 0, let win = AXWindowGateway.findWindow(pid: pid_t(e.pid), windowTitle: e.windowTitle, boundsHint: e.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }, windowId: e.windowId) else { out[e.id] = snap(e.id, fl, e.windowTitle.isEmpty ? e.name : e.windowTitle, "就绪 · 点击真窗操控"); continue }
      let t = AXWindowGateway.title(of: win) ?? e.windowTitle
      if fl == .terminal { out[e.id] = snap(e.id, .terminal, t.isEmpty ? e.name : t, "终端输出直读", mono: readTerminalTail(in: win)) }
      else { let m: (String, String, Int, Bool) = fl == .systemSettings ? ("系统设置", "当前面板与快捷项", 14, true) : (fl == .notes ? ("备忘录", "最近笔记条目", 14, false) : (e.name, e.modeLabel, 10, false)); out[e.id] = snap(e.id, fl, t.isEmpty ? m.0 : t, m.1, items: collectAXLines(in: win, maxItems: m.2, buttons: m.3)) }
    }
    return out
  }
  private nonisolated static func listDir(_ dirURL: URL) -> [AppFileEntry] {
    let fm = FileManager.default, mtime = ((try? fm.attributesOfItem(atPath: dirURL.path)[.modificationDate]) as? Date) ?? .distantPast
    if let c = dirCache.withLock({ $0[dirURL.path] }), c.mtime == mtime { return c.entries }
    let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]; guard let urls = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
    let sorted = sortDirectoryEntries(urls.map { u in let rv = try? u.resourceValues(forKeys: Set(keys)); return DirectoryEntryMeta(name: u.lastPathComponent, path: u.path, isDirectory: rv?.isDirectory ?? false, sizeBytes: Int64(rv?.fileSize ?? 0), mtime: rv?.contentModificationDate ?? .distantPast) })
    let out = dirDateLock.withLock { sorted.prefix(24).map { AppFileEntry(id: $0.path, name: $0.name, path: $0.path, sizeText: $0.isDirectory ? "文件夹" : formatByteSize($0.sizeBytes), mtimeLabel: $0.mtime > .distantPast ? dirDateFmt.string(from: $0.mtime) : "", isDirectory: $0.isDirectory) } }
    dirCache.withLock { if $0.count >= 32 { $0.removeAll(keepingCapacity: true) }; $0[dirURL.path] = (mtime, out) }; return out
  }
  private nonisolated static func readTerminalTail(in win: AXUIElement) -> String? {
    var found: String?
    AXWindowGateway.walkTree(of: win, maxNodes: 120, maxDepth: 6) { el, role, _ in
      guard role == (kAXTextAreaRole as String) else { return true }; var cntRef: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &cntRef) == .success, let n = (cntRef as? NSNumber)?.intValue, n > 0 { var r = CFRange(location: n - min(8192, n), length: min(8192, n)), sRef: CFTypeRef?; if let rv = AXValueCreate(.cfRange, &r), AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, rv, &sRef) == .success, let s = sRef as? String, !s.isEmpty { found = s; return false } }
      if let v = AXWindowGateway.string(of: el, attribute: kAXValueAttribute as CFString), !v.isEmpty { found = v.count > 8192 ? String(v.suffix(8192)) : v; return false }; return true
    }
    let tail = found?.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(28).joined(separator: "\n") ?? ""; return tail.isEmpty ? nil : tail
  }
  private nonisolated static func collectAXLines(in win: AXUIElement, maxItems: Int, buttons: Bool) -> [String] {
    var out: [String] = [], seen = Set<String>()
    AXWindowGateway.walkTree(of: win, maxNodes: 450, maxDepth: 12) { el, role, _ in
      if let r = role, r == (kAXStaticTextRole as String) || r == "AXHeading" || r == "AXLink" || r == "AXWebArea" || (buttons && r == (kAXButtonRole as String)), let raw = AXWindowGateway.string(of: el, attribute: kAXValueAttribute as CFString) ?? AXWindowGateway.string(of: el, attribute: kAXTitleAttribute as CFString) { let c = raw.trimmingCharacters(in: .whitespacesAndNewlines); if c.count >= 2 && c.count <= 140 && !isAXChromeNoise(c) && seen.insert(c).inserted { out.append(c) } }
      return out.count < maxItems
    }
    return out
  }
}
