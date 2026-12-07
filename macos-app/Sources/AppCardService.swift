import ApplicationServices
import Cocoa
import Foundation
import os

struct AppFileEntry: Identifiable, Equatable {
  let id: String
  let name: String
  let path: String
  let isDirectory: Bool
  let sizeText: String
  let mtimeLabel: String
}

struct AppCardSnapshot: Equatable {
  enum CardFlavor: String, Equatable {
    case finder
    case terminal
    case systemSettings
    case notes
    case flclash
    case genericApp
  }

  let entityId: String
  let flavor: CardFlavor
  let headerTitle: String
  let subtitle: String
  let items: [String]
  let files: [AppFileEntry]
  let monospacedBody: String?
  let updatedAt: Date

  static func == (lhs: AppCardSnapshot, rhs: AppCardSnapshot) -> Bool {
    lhs.entityId == rhs.entityId &&
      lhs.flavor == rhs.flavor &&
      lhs.headerTitle == rhs.headerTitle &&
      lhs.subtitle == rhs.subtitle &&
      lhs.items == rhs.items &&
      lhs.files == rhs.files &&
      lhs.monospacedBody == rhs.monospacedBody
  }
}

@MainActor
final class AppCardService: ObservableObject {
  @Published var snapshotsByEntityId: [String: AppCardSnapshot] = [:]
  @Published var finderFolderOverrideByEntityId: [String: String] = [:]

  var isScanningAllowed: Bool = true {
    didSet {
      if isScanningAllowed && !oldValue && pendingRefresh {
        Task { await refreshNow() }
      }
    }
  }

  private var targetEntities: [StageEntity] = []
  private var loopTask: Task<Void, Never>?
  private var isScanning = false
  private var pendingRefresh = false
  private let projectRoot = AppPaths.projectRoot

  private nonisolated static let manualAXAppliedPids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])
  private nonisolated static let dirCacheLock = OSAllocatedUnfairLock<[String: (mtime: Date, entries: [AppFileEntry])]>(initialState: [:])
  private nonisolated static let dirDateLock = NSLock()
  private nonisolated static let dirDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "MM-dd HH:mm"
    return df
  }()

  func start() {
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        // 同上：不在前台或处于统一舞台模式时不遍历 AX 树
        if let self, self.isScanningAllowed, !self.targetEntities.isEmpty, NSApp.isActive {
          await self.refreshNow()
        }
        try? await Task.sleep(nanoseconds: 2_400_000_000)
      }
    }
  }

  func stop() {
    loopTask?.cancel()
    loopTask = nil
  }

  func updateTargets(entities: [StageEntity]) {
    // 遵循 AppProfile 单一权威：除本地会话解析与自绘聊天 OCR 外，其余桌面应用与第三方 Agent 均走 AX 结构化直读
    let relevant = entities.filter { $0.cardSource == .structuredAppCard }
    let changed = relevant.map(\.id) != targetEntities.map(\.id)
    targetEntities = relevant
    if changed && isScanningAllowed && NSApp.isActive {
      Task { await refreshNow() }
    }
  }

  func setFinderDirectory(_ path: String, for entityId: String) {
    finderFolderOverrideByEntityId[entityId] = path
    Task { await refreshNow() }
  }

  func snapshot(for entityId: String) -> AppCardSnapshot? {
    snapshotsByEntityId[entityId]
  }

  private func refreshNow() async {
    guard isScanningAllowed else { return }
    guard !isScanning else {
      pendingRefresh = true
      return
    }
    let entitiesCopy = targetEntities
    guard !entitiesCopy.isEmpty else { return }
    let overridesCopy = finderFolderOverrideByEntityId
    let rootCopy = projectRoot

    isScanning = true
    pendingRefresh = false

    let collected = await Task.detached(priority: .utility) {
      Self.collectAll(entities: entitiesCopy, finderOverrides: overridesCopy, projectRoot: rootCopy)
    }.value

    if collected != snapshotsByEntityId {
      snapshotsByEntityId = collected
    }
    isScanning = false
    if pendingRefresh && isScanningAllowed && NSApp.isActive {
      pendingRefresh = false
      await refreshNow()
    }
  }

  private nonisolated static func collectAll(
    entities: [StageEntity],
    finderOverrides: [String: String],
    projectRoot: String
  ) -> [String: AppCardSnapshot] {
    var out: [String: AppCardSnapshot] = [:]
    let axTrusted = AXIsProcessTrusted()

    for ent in entities {
      let bid = ent.bundleId.lowercased()
      if bid == BundleID.flclash {
        out[ent.id] = AppCardSnapshot(
          entityId: ent.id,
          flavor: .flclash,
          headerTitle: "FlClash 网络节点与分流",
          subtitle: "本地原生控制",
          items: [],
          files: [],
          monospacedBody: nil,
          updatedAt: Date()
        )
        continue
      }

      if bid == "com.apple.finder" {
        let dirURL = resolveFinderDirectory(
          overridePath: finderOverrides[ent.id],
          windowTitle: realAXWindowTitle(pid: pid_t(ent.pid)) ?? ent.windowTitle,
          projectRoot: projectRoot
        )
        let files = listDirectoryEntries(at: dirURL)
        out[ent.id] = AppCardSnapshot(
          entityId: ent.id,
          flavor: .finder,
          headerTitle: dirURL.lastPathComponent.isEmpty ? dirURL.path : dirURL.lastPathComponent,
          subtitle: dirURL.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"),
          items: [],
          files: files,
          monospacedBody: nil,
          updatedAt: Date()
        )
        continue
      }

      guard axTrusted, ent.pid > 0, let realWin = findRealAXWindow(pid: pid_t(ent.pid), preferredTitle: ent.windowTitle) else {
        out[ent.id] = AppCardSnapshot(
          entityId: ent.id,
          flavor: bid.contains("systempreferences") ? .systemSettings : (bid.contains("terminal") ? .terminal : (bid.contains("notes") ? .notes : .genericApp)),
          headerTitle: ent.windowTitle.isEmpty ? ent.name : ent.windowTitle,
          subtitle: "就绪 · 点击真窗操控",
          items: [],
          files: [],
          monospacedBody: nil,
          updatedAt: Date()
        )
        continue
      }

      let realTitle = readAXString(realWin, attribute: kAXTitleAttribute as CFString) ?? ent.windowTitle

      if bid == "com.apple.terminal" || bid.contains("iterm") || bid.contains("warp") || bid.contains("ghostty") {
        let termText = readTerminalTail(in: realWin)
        out[ent.id] = AppCardSnapshot(
          entityId: ent.id,
          flavor: .terminal,
          headerTitle: realTitle.isEmpty ? ent.name : realTitle,
          subtitle: "终端输出直读",
          items: [],
          files: [],
          monospacedBody: termText,
          updatedAt: Date()
        )
        continue
      }

      if bid == "com.apple.systempreferences" {
        let items = collectAXSummaryLines(in: realWin, maxItems: 14, includeButtons: true)
        out[ent.id] = AppCardSnapshot(
          entityId: ent.id,
          flavor: .systemSettings,
          headerTitle: realTitle.isEmpty ? "系统设置" : realTitle,
          subtitle: "当前面板与快捷项",
          items: items,
          files: [],
          monospacedBody: nil,
          updatedAt: Date()
        )
        continue
      }

      if bid == "com.apple.notes" {
        let items = collectAXSummaryLines(in: realWin, maxItems: 14, includeButtons: false)
        out[ent.id] = AppCardSnapshot(
          entityId: ent.id,
          flavor: .notes,
          headerTitle: realTitle.isEmpty ? "备忘录" : realTitle,
          subtitle: "最近笔记条目",
          items: items,
          files: [],
          monospacedBody: nil,
          updatedAt: Date()
        )
        continue
      }

      let items = collectAXSummaryLines(in: realWin, maxItems: 10, includeButtons: false)
      out[ent.id] = AppCardSnapshot(
        entityId: ent.id,
        flavor: .genericApp,
        headerTitle: realTitle.isEmpty ? ent.name : realTitle,
        subtitle: ent.modeLabel,
        items: items,
        files: [],
        monospacedBody: nil,
        updatedAt: Date()
      )
    }

    return out
  }

  private nonisolated static func resolveFinderDirectory(
    overridePath: String?,
    windowTitle: String,
    projectRoot: String
  ) -> URL {
    let fm = FileManager.default
    if let ov = overridePath, fm.fileExists(atPath: ov) {
      return URL(fileURLWithPath: ov)
    }
    let home = fm.homeDirectoryForCurrentUser
    let cleanTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    let mappedKnown: [String: URL] = [
      "下载": home.appendingPathComponent("Downloads"),
      "Downloads": home.appendingPathComponent("Downloads"),
      "桌面": home.appendingPathComponent("Desktop"),
      "Desktop": home.appendingPathComponent("Desktop"),
      "文稿": home.appendingPathComponent("Documents"),
      "Documents": home.appendingPathComponent("Documents"),
      "应用程序": URL(fileURLWithPath: "/Applications"),
      "Applications": URL(fileURLWithPath: "/Applications"),
      "mac-mission-control": URL(fileURLWithPath: projectRoot),
    ]
    if let direct = mappedKnown[cleanTitle], fm.fileExists(atPath: direct.path) {
      return direct
    }
    if !cleanTitle.isEmpty {
      let candidates = [
        home.appendingPathComponent(cleanTitle),
        home.appendingPathComponent("Documents").appendingPathComponent(cleanTitle),
        home.appendingPathComponent("Desktop").appendingPathComponent(cleanTitle),
        home.appendingPathComponent(".gemini/antigravity/scratch").appendingPathComponent(cleanTitle),
      ]
      if let found = candidates.first(where: { fm.fileExists(atPath: $0.path) }) {
        return found
      }
    }
    return home.appendingPathComponent("Downloads")
  }

  private nonisolated static func listDirectoryEntries(at dirURL: URL) -> [AppFileEntry] {
    let fm = FileManager.default
    let dirMtime = ((try? fm.attributesOfItem(atPath: dirURL.path)[.modificationDate]) as? Date) ?? .distantPast
    if let cached = dirCacheLock.withLock({ $0[dirURL.path] }), cached.mtime == dirMtime {
      return cached.entries
    }
    guard let urls = try? fm.contentsOfDirectory(
      at: dirURL,
      includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) else {
      return []
    }

    let keyed: [(url: URL, isDir: Bool, size: Int, mtime: Date)] = urls.map { url in
      let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
      return (
        url: url,
        isDir: rv?.isDirectory ?? false,
        size: rv?.fileSize ?? 0,
        mtime: rv?.contentModificationDate ?? .distantPast
      )
    }
    let sorted = keyed.sorted { a, b in
      if a.mtime != b.mtime { return a.mtime > b.mtime }
      return a.isDir && !b.isDir
    }

    dirDateLock.lock()
    let formatted: [AppFileEntry] = sorted.prefix(24).map { item in
      let szTxt: String = item.isDir ? "文件夹" : formatFileSize(item.size)
      let mtTxt = item.mtime > .distantPast ? dirDateFormatter.string(from: item.mtime) : ""
      return AppFileEntry(
        id: item.url.path,
        name: item.url.lastPathComponent,
        path: item.url.path,
        isDirectory: item.isDir,
        sizeText: szTxt,
        mtimeLabel: mtTxt
      )
    }
    dirDateLock.unlock()

    dirCacheLock.withLock { cache in
      if cache.count >= 32 {
        cache.removeAll(keepingCapacity: true)
      }
      cache[dirURL.path] = (mtime: dirMtime, entries: formatted)
    }
    return formatted
  }

  private nonisolated static func formatFileSize(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    let kb = Double(bytes) / 1024.0
    if kb < 1024 { return String(format: "%.0f KB", kb) }
    let mb = kb / 1024.0
    if mb < 1024 { return String(format: "%.1f MB", mb) }
    return String(format: "%.2f GB", mb / 1024.0)
  }

  private nonisolated static func findRealAXWindow(pid: pid_t, preferredTitle: String) -> AXUIElement? {
    guard pid > 0 else { return nil }
    let appEl = AXUIElementCreateApplication(pid)
    AXWindowGateway.applyTimeout(appEl, seconds: 0.4)
    // 每个 Chromium/Electron PID 仅按需开启 1 次 AXManualAccessibility，避免每 2.4s 重复写入触发重排
    let alreadyApplied = manualAXAppliedPids.withLock { $0.contains(pid) }
    if !alreadyApplied && AXWindowGateway.supportsChromiumAXFlags(pid: pid) {
      _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
      manualAXAppliedPids.withLock { set in
        if set.count > 128 { set.removeAll(keepingCapacity: true) }
        set.insert(pid)
      }
    }
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let wins = winsRef as? [AXUIElement], !wins.isEmpty else {
      return nil
    }
    let realWins = wins.filter { w in
      guard let sz = readAXSize(w), sz.width >= 220, sz.height >= 150 else { return false }
      let t = readAXString(w, attribute: kAXTitleAttribute as CFString) ?? ""
      if t == "Window" && hasSharingIndicatorChild(w) { return false }
      return true
    }
    if !preferredTitle.isEmpty, let match = realWins.first(where: { readAXString($0, attribute: kAXTitleAttribute as CFString) == preferredTitle }) {
      return match
    }
    return realWins.first
  }

  private nonisolated static func realAXWindowTitle(pid: pid_t) -> String? {
    guard let w = findRealAXWindow(pid: pid, preferredTitle: "") else { return nil }
    return readAXString(w, attribute: kAXTitleAttribute as CFString)
  }

  private nonisolated static func hasSharingIndicatorChild(_ win: AXUIElement) -> Bool {
    var chRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(win, kAXChildrenAttribute as CFString, &chRef) == .success,
          let kids = chRef as? [AXUIElement], kids.count <= 2 else {
      return false
    }
    return kids.contains { readAXString($0, attribute: kAXTitleAttribute as CFString) == "WindowSharingSessionButton" }
  }

  private nonisolated static func readTerminalTail(in win: AXUIElement) -> String? {
    var foundText: String? = nil
    func walk(_ el: AXUIElement, _ depth: Int) {
      if depth > 6 || foundText != nil { return }
      if readAXString(el, attribute: kAXRoleAttribute as CFString) == (kAXTextAreaRole as String) {
        // 优先只拉取末尾 8192 字符，避免每 2.4s 跨进程拷贝数 MB 全量 Terminal scrollback
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let totalChars = (countRef as? NSNumber)?.intValue, totalChars > 0 {
          let take = min(8192, totalChars)
          var range = CFRange(location: totalChars - take, length: take)
          if let rangeVal = AXValueCreate(.cfRange, &range) {
            var sliceRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
              el,
              kAXStringForRangeParameterizedAttribute as CFString,
              rangeVal,
              &sliceRef
            ) == .success, let slice = sliceRef as? String, !slice.isEmpty {
              foundText = slice
              return
            }
          }
        }
        if let val = readAXString(el, attribute: kAXValueAttribute as CFString), !val.isEmpty {
          foundText = val.count > 8192 ? String(val.suffix(8192)) : val
          return
        }
      }
      var chRef: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &chRef) == .success,
         let kids = chRef as? [AXUIElement] {
        for k in kids.prefix(12) { walk(k, depth + 1) }
      }
    }
    walk(win, 0)
    guard let raw = foundText else { return nil }
    let lines = raw.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    let tail = lines.suffix(28).joined(separator: "\n")
    return tail.isEmpty ? nil : tail
  }

  private nonisolated static func collectAXSummaryLines(in win: AXUIElement, maxItems: Int, includeButtons: Bool) -> [String] {
    var results: [String] = []
    var seen = Set<String>()
    let noise: Set<String> = ["Window", "WindowSharingSessionButton", "关闭", "最小化", "缩放", "全屏幕"]
    var visited = 0

    func walk(_ el: AXUIElement, _ depth: Int) {
      if depth > 12 || visited > 450 || results.count >= maxItems { return }
      visited += 1
      let role = readAXString(el, attribute: kAXRoleAttribute as CFString) ?? ""
      let acceptable = (role == (kAXStaticTextRole as String))
        || (role == "AXHeading")
        || (role == "AXLink")
        || (role == "AXWebArea")
        || (includeButtons && role == (kAXButtonRole as String))

      if acceptable {
        let candidate = readAXString(el, attribute: kAXValueAttribute as CFString)
          ?? readAXString(el, attribute: kAXTitleAttribute as CFString)
        if let raw = candidate {
          let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
          if clean.count >= 2 && clean.count <= 140 && !noise.contains(clean) && !seen.contains(clean) {
            seen.insert(clean)
            results.append(clean)
          }
        }
      }
      var chRef: CFTypeRef?
      if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &chRef) == .success,
         let kids = chRef as? [AXUIElement] {
        for k in kids.prefix(24) { walk(k, depth + 1) }
      }
    }

    walk(win, 0)
    return results
  }

  private nonisolated static func readAXString(_ el: AXUIElement, attribute: CFString) -> String? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attribute, &val) == .success, let str = val as? String else {
      return nil
    }
    return str
  }

  private nonisolated static func readAXSize(_ el: AXUIElement) -> CGSize? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &val) == .success,
          let av = val,
          CFGetTypeID(av) == AXValueGetTypeID() else {
      return nil
    }
    var sz = CGSize.zero
    return AXValueGetValue(unsafeBitCast(av, to: AXValue.self), .cgSize, &sz) ? sz : nil
  }
}
