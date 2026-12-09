import ApplicationServices
import Cocoa
import Foundation
import os

struct AppFileEntry: Identifiable, Equatable { let id, name, path, sizeText, mtimeLabel: String; let isDirectory: Bool }

struct AppCardSnapshot: Equatable {
  enum CardFlavor: String, Equatable { case finder, terminal, systemSettings, notes, flclash, genericApp }
  let entityId, headerTitle, subtitle: String; let flavor: CardFlavor
  let items: [String]; let files: [AppFileEntry]; let monospacedBody: String?; let updatedAt: Date

  static func == (lhs: AppCardSnapshot, rhs: AppCardSnapshot) -> Bool {
    lhs.entityId == rhs.entityId && lhs.flavor == rhs.flavor && lhs.headerTitle == rhs.headerTitle
      && lhs.subtitle == rhs.subtitle && lhs.items == rhs.items && lhs.files == rhs.files && lhs.monospacedBody == rhs.monospacedBody
  }
}

@MainActor
final class AppCardService: ObservableObject {
  struct DirectoryEntryMeta: Equatable { let name, path: String; let isDirectory: Bool; let sizeBytes: Int64; let mtime: Date }

  @Published var snapshotsByEntityId: [String: AppCardSnapshot] = [:]
  @Published var finderFolderOverrideByEntityId: [String: String] = [:]
  var isScanningAllowed: Bool = true { didSet { if isScanningAllowed && !oldValue && pendingRefresh { Task { await refreshNow() } } } }

  private var targetEntities: [StageEntity] = [], loopTask: Task<Void, Never>?, isScanning = false, pendingRefresh = false
  private let projectRoot = AppPaths.projectRoot
  private nonisolated static let manualAXAppliedPids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])
  private nonisolated static let dirCacheLock = OSAllocatedUnfairLock<[String: (mtime: Date, entries: [AppFileEntry])]>(initialState: [:])
  private nonisolated static let dirDateLock = NSLock()
  private nonisolated static let dirDateFormatter: DateFormatter = { let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"; return df }()

  func start() {
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self, self.isScanningAllowed, !self.targetEntities.isEmpty, NSApp.isActive { await self.refreshNow() }
        try? await Task.sleep(nanoseconds: 2_400_000_000)
      }
    }
  }

  func stop() { loopTask?.cancel(); loopTask = nil }

  func updateTargets(entities: [StageEntity]) {
    let relevant = entities.filter { $0.cardSource == .structuredAppCard }, changed = relevant.map(\.id) != targetEntities.map(\.id)
    targetEntities = relevant
    if changed && isScanningAllowed && NSApp.isActive { Task { await refreshNow() } }
  }

  func setFinderDirectory(_ path: String, for entityId: String) { finderFolderOverrideByEntityId[entityId] = path; Task { await refreshNow() } }
  func snapshot(for entityId: String) -> AppCardSnapshot? { snapshotsByEntityId[entityId] }

  private func refreshNow() async {
    guard isScanningAllowed else { return }
    guard !isScanning else { pendingRefresh = true; return }
    let entitiesCopy = targetEntities; guard !entitiesCopy.isEmpty else { return }
    let overridesCopy = finderFolderOverrideByEntityId, rootCopy = projectRoot
    isScanning = true; pendingRefresh = false
    let collected = await Task.detached(priority: .utility) { Self.collectAll(entities: entitiesCopy, finderOverrides: overridesCopy, projectRoot: rootCopy) }.value
    if collected != snapshotsByEntityId { snapshotsByEntityId = collected }
    isScanning = false
    if pendingRefresh && isScanningAllowed && NSApp.isActive { pendingRefresh = false; await refreshNow() }
  }

  /// Total-ordered directory sort: `(mtime desc, isDirectory desc, name asc, path asc)` (`BUG-037`).
  nonisolated static func sortDirectoryEntries(_ entries: [DirectoryEntryMeta]) -> [DirectoryEntryMeta] {
    entries.sorted { a, b in
      if a.mtime != b.mtime { return a.mtime > b.mtime }
      if a.isDirectory != b.isDirectory { return a.isDirectory }
      return a.name != b.name ? a.name < b.name : a.path < b.path
    }
  }

  private nonisolated static func collectAll(entities: [StageEntity], finderOverrides: [String: String], projectRoot: String) -> [String: AppCardSnapshot] {
    var out: [String: AppCardSnapshot] = [:]
    let axTrusted = AXIsProcessTrusted(), now = Date(), home = FileManager.default.homeDirectoryForCurrentUser.path
    func snap(_ eid: String, _ fl: AppCardSnapshot.CardFlavor, _ t: String, _ s: String, items: [String] = [], files: [AppFileEntry] = [], mono: String? = nil) -> AppCardSnapshot {
      AppCardSnapshot(entityId: eid, headerTitle: t, subtitle: s, flavor: fl, items: items, files: files, monospacedBody: mono, updatedAt: now)
    }
    for ent in entities {
      let bid = ent.bundleId.lowercased()
      if bid == BundleID.flclash { out[ent.id] = snap(ent.id, .flclash, "FlClash 网络节点与分流", "本地原生控制"); continue }
      if bid == "com.apple.finder" {
        let axTitle = (axTrusted && ent.pid > 0) ? AXWindowGateway.findWindow(pid: pid_t(ent.pid), windowTitle: "", windowId: ent.windowId).flatMap(AXWindowGateway.title(of:)) : nil
        let dir = resolveFinderDirectory(overridePath: finderOverrides[ent.id], windowTitle: axTitle ?? ent.windowTitle, projectRoot: projectRoot)
        out[ent.id] = snap(ent.id, .finder, dir.lastPathComponent.isEmpty ? dir.path : dir.lastPathComponent,
                           dir.path.replacingOccurrences(of: home, with: "~"), files: listDirectoryEntries(at: dir))
        continue
      }
      if axTrusted && ent.pid > 0 { ensureChromiumAXOnce(pid: pid_t(ent.pid)) }
      let boundsHint = ent.windowBounds.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
      guard axTrusted, ent.pid > 0, let win = AXWindowGateway.findWindow(pid: pid_t(ent.pid), windowTitle: ent.windowTitle, boundsHint: boundsHint, windowId: ent.windowId) else {
        let fl: AppCardSnapshot.CardFlavor = bid.contains("systempreferences") ? .systemSettings : (bid.contains("terminal") ? .terminal : (bid.contains("notes") ? .notes : .genericApp))
        out[ent.id] = snap(ent.id, fl, ent.windowTitle.isEmpty ? ent.name : ent.windowTitle, "就绪 · 点击真窗操控"); continue
      }
      let title = AXWindowGateway.title(of: win) ?? ent.windowTitle
      if bid == "com.apple.terminal" || bid.contains("iterm") || bid.contains("warp") || bid.contains("ghostty")
          || bid.contains("alacritty") || bid.contains("kitty") || bid.contains("wezterm") {
        out[ent.id] = snap(ent.id, .terminal, title.isEmpty ? ent.name : title, "终端输出直读", mono: readTerminalTail(in: win))
      } else if bid == "com.apple.systempreferences" {
        out[ent.id] = snap(ent.id, .systemSettings, title.isEmpty ? "系统设置" : title, "当前面板与快捷项", items: collectAXSummaryLines(in: win, maxItems: 14, includeButtons: true))
      } else if bid == "com.apple.notes" {
        out[ent.id] = snap(ent.id, .notes, title.isEmpty ? "备忘录" : title, "最近笔记条目", items: collectAXSummaryLines(in: win, maxItems: 14, includeButtons: false))
      } else {
        out[ent.id] = snap(ent.id, .genericApp, title.isEmpty ? ent.name : title, ent.modeLabel, items: collectAXSummaryLines(in: win, maxItems: 10, includeButtons: false))
      }
    }
    return out
  }

  private nonisolated static func ensureChromiumAXOnce(pid: pid_t) {
    guard !manualAXAppliedPids.withLock({ $0.contains(pid) }), AXWindowGateway.supportsChromiumAXFlags(pid: pid) else { return }
    let appEl = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(appEl, seconds: 0.4)
    _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    manualAXAppliedPids.withLock { if $0.count > 128 { $0.removeAll(keepingCapacity: true) }; $0.insert(pid) }
  }

  nonisolated static func resolveFinderDirectory(overridePath: String?, windowTitle: String, projectRoot: String) -> URL {
    let fm = FileManager.default
    if let ov = overridePath, fm.fileExists(atPath: ov) { return URL(fileURLWithPath: ov) }
    let home = fm.homeDirectoryForCurrentUser, clean = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines), rootURL = URL(fileURLWithPath: projectRoot)
    var known: [String: URL] = [
      "下载": home.appendingPathComponent("Downloads"), "Downloads": home.appendingPathComponent("Downloads"),
      "桌面": home.appendingPathComponent("Desktop"), "Desktop": home.appendingPathComponent("Desktop"),
      "文稿": home.appendingPathComponent("Documents"), "Documents": home.appendingPathComponent("Documents"),
      "应用程序": URL(fileURLWithPath: "/Applications"), "Applications": URL(fileURLWithPath: "/Applications"),
    ]
    if !rootURL.lastPathComponent.isEmpty { known[rootURL.lastPathComponent] = rootURL }
    if let direct = known[clean], fm.fileExists(atPath: direct.path) { return direct }
    if !clean.isEmpty {
      let cands = [home.appendingPathComponent(clean), home.appendingPathComponent("Documents/\(clean)"),
                   home.appendingPathComponent("Desktop/\(clean)"), rootURL.deletingLastPathComponent().appendingPathComponent(clean)]
      if let hit = cands.first(where: { fm.fileExists(atPath: $0.path) }) { return hit }
    }
    return home.appendingPathComponent("Downloads")
  }

  private nonisolated static func listDirectoryEntries(at dirURL: URL) -> [AppFileEntry] {
    let fm = FileManager.default, dirMtime = ((try? fm.attributesOfItem(atPath: dirURL.path)[.modificationDate]) as? Date) ?? .distantPast
    if let cached = dirCacheLock.withLock({ $0[dirURL.path] }), cached.mtime == dirMtime { return cached.entries }
    let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
    guard let urls = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
    let sorted = sortDirectoryEntries(urls.map { u in
      let rv = try? u.resourceValues(forKeys: Set(keys))
      return DirectoryEntryMeta(name: u.lastPathComponent, path: u.path, isDirectory: rv?.isDirectory ?? false, sizeBytes: Int64(rv?.fileSize ?? 0), mtime: rv?.contentModificationDate ?? .distantPast)
    })
    let formatted: [AppFileEntry] = dirDateLock.withLock {
      sorted.prefix(24).map {
        AppFileEntry(id: $0.path, name: $0.name, path: $0.path, sizeText: $0.isDirectory ? "文件夹" : formatByteSize($0.sizeBytes),
                     mtimeLabel: $0.mtime > .distantPast ? dirDateFormatter.string(from: $0.mtime) : "", isDirectory: $0.isDirectory)
      }
    }
    dirCacheLock.withLock { if $0.count >= 32 { $0.removeAll(keepingCapacity: true) }; $0[dirURL.path] = (dirMtime, formatted) }
    return formatted
  }

  private nonisolated static func readTerminalTail(in win: AXUIElement) -> String? {
    var found: String?
    func walk(_ el: AXUIElement, _ depth: Int) {
      if depth > 6 || found != nil { return }
      if AXWindowGateway.string(of: el, attribute: kAXRoleAttribute as CFString) == (kAXTextAreaRole as String) {
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success, let total = (countRef as? NSNumber)?.intValue, total > 0 {
          var r = CFRange(location: total - min(8192, total), length: min(8192, total)), sliceRef: CFTypeRef?
          if let rv = AXValueCreate(.cfRange, &r), AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, rv, &sliceRef) == .success,
             let s = sliceRef as? String, !s.isEmpty { found = s; return }
        }
        if let v = AXWindowGateway.string(of: el, attribute: kAXValueAttribute as CFString), !v.isEmpty { found = v.count > 8192 ? String(v.suffix(8192)) : v; return }
      }
      var ref: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] { for k in kids.prefix(12) { walk(k, depth + 1) } }
    }
    walk(win, 0)
    guard let raw = found else { return nil }
    let tail = raw.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(28).joined(separator: "\n")
    return tail.isEmpty ? nil : tail
  }

  /// Bilingual EN/CJK macOS Accessibility window-chrome noise filter (`BUG-073`).
  private nonisolated static let axChromeNoiseSet: Set<String> = [
    "window", "windowsharingsessionbutton", "close", "close button", "minimize", "minimize button",
    "zoom", "zoom button", "full screen", "enter full screen", "exit full screen",
    "toolbar", "title bar", "scroll bar", "horizontal scroll bar", "vertical scroll bar",
    "关闭", "最小化", "缩放", "全屏幕", "进入全屏幕", "退出全屏幕", "工具栏", "标题栏", "滚动条",
  ]

  nonisolated static func isAXChromeNoise(_ text: String) -> Bool {
    let norm = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return norm.isEmpty || axChromeNoiseSet.contains(norm)
  }

  private nonisolated static func collectAXSummaryLines(in win: AXUIElement, maxItems: Int, includeButtons: Bool) -> [String] {
    var results: [String] = [], seen = Set<String>(), visited = 0
    func walk(_ el: AXUIElement, _ depth: Int) {
      if depth > 12 || visited > 450 || results.count >= maxItems { return }
      visited += 1
      let role = AXWindowGateway.string(of: el, attribute: kAXRoleAttribute as CFString) ?? ""
      if role == (kAXStaticTextRole as String) || role == "AXHeading" || role == "AXLink" || role == "AXWebArea" || (includeButtons && role == (kAXButtonRole as String)) {
        if let raw = AXWindowGateway.string(of: el, attribute: kAXValueAttribute as CFString) ?? AXWindowGateway.string(of: el, attribute: kAXTitleAttribute as CFString) {
          let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
          if clean.count >= 2 && clean.count <= 140 && !isAXChromeNoise(clean) && seen.insert(clean).inserted { results.append(clean) }
        }
      }
      var ref: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] { for k in kids.prefix(24) { walk(k, depth + 1) } }
    }
    walk(win, 0); return results
  }
}
