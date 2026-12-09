import Foundation

/// Pure O(N + M) merger combining discovered Agents and running desktop Apps into unique StageEntities.
enum EntityMerger {
  struct Input {
    var agents: [DiscoveredAgent]; var runningApps: [RunningApp]; var messages: [StoredMessage]
    var runningAgentIds: Set<String>; var windowAliases: [String: String]
    var lastActiveAtById: [String: Double]; var projectRoot: String; var now: Double
  }

  struct Output { var entities: [StageEntity]; var lastActiveAtById: [String: Double] }

  static func merge(_ input: Input) -> Output {
    var result: [StageEntity] = [], seenBundles = Set<String>(), emittedIds = Set<String>(), lastActive = input.lastActiveAtById
    let nowSec = input.now

    var msgByEntity: [String: (lastText: String, hasStreaming: Bool)] = [:]
    msgByEntity.reserveCapacity(min(input.messages.count, 64))
    for m in input.messages {
      msgByEntity[m.entityId] = (m.text, (msgByEntity[m.entityId]?.hasStreaming ?? false) || m.status == "streaming")
    }

    func dedupWindows(_ raw: [AppWindowInfo]?) -> [AppWindowInfo] {
      guard let raw, !raw.isEmpty else { return [] }
      var seen = Set<Int>(minimumCapacity: raw.count)
      return raw.filter { seen.insert($0.windowId).inserted }
    }

    var mergedRunning: [RunningApp] = [], groupIndexByKey: [String: Int] = [:]
    for (idx, app) in input.runningApps.enumerated() {
      if asciiEquals(app.bundleId, BundleID.macStage) { continue }
      let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let key = (low.isEmpty || low.hasPrefix("unknown.")) ? (app.pid > 0 ? "pid:\(app.pid)" : "anon:\(idx)") : "bid:\(low)"
      let stamped = (app.windows ?? []).map { AppWindowInfo(windowId: $0.windowId, title: $0.title, bounds: $0.bounds, pid: $0.pid ?? app.pid) }
      let norm = RunningApp(pid: app.pid, name: app.name, bundleId: app.bundleId, appPath: app.appPath, isActive: app.isActive, windowCount: stamped.isEmpty ? app.windowCount : stamped.count, primaryWindowId: app.primaryWindowId ?? stamped.first?.windowId, windowTitle: app.windowTitle, bounds: app.bounds ?? stamped.first?.bounds, windows: stamped.isEmpty ? app.windows : stamped, processName: app.processName, dockBadgeLabel: app.dockBadgeLabel)
      if let gi = groupIndexByKey[key] {
        let ex = mergedRunning[gi], primary = ((norm.pid > 0 && ex.pid <= 0) || (!(ex.pid > 0 && norm.pid <= 0) && ((norm.isActive && !ex.isActive) || (ex.primaryWindowId == nil && norm.primaryWindowId != nil)))) ? norm : ex
        let combined = dedupWindows(ex.isActive ? (ex.windows ?? []) + (norm.windows ?? []) : (norm.isActive ? (norm.windows ?? []) + (ex.windows ?? []) : (ex.windows ?? []) + (norm.windows ?? [])))
        let pWin = combined.first
        mergedRunning[gi] = RunningApp(pid: primary.pid, name: primary.name, bundleId: primary.bundleId, appPath: primary.appPath.isEmpty ? ex.appPath : primary.appPath, isActive: ex.isActive || norm.isActive, windowCount: combined.isEmpty ? max(ex.windowCount, norm.windowCount) : combined.count, primaryWindowId: pWin?.windowId ?? primary.primaryWindowId, windowTitle: primary.windowTitle.isEmpty ? (pWin?.title ?? ex.windowTitle) : primary.windowTitle, bounds: pWin?.bounds ?? primary.bounds, windows: combined.isEmpty ? primary.windows : combined, processName: primary.processName ?? ex.processName, dockBadgeLabel: primary.dockBadgeLabel ?? ex.dockBadgeLabel)
      } else { groupIndexByKey[key] = mergedRunning.count; mergedRunning.append(norm) }
    }
    var runningByBundle: [String: RunningApp] = [:]
    for app in mergedRunning {
      let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if !low.isEmpty && !low.hasPrefix("unknown.") && runningByBundle[low] == nil { runningByBundle[low] = app }
    }

    func emitGroup(
      baseId: String, pid: Int, name: String, kind: StageEntity.Kind, bundleId: String, appPath: String?,
      cliCommand: String?, cwd: String?, modeLabel: String, windows: [AppWindowInfo],
      fbWinId: Int?, fbTitle: String, fbBounds: WindowBounds?, fbCount: Int,
      isActive: Bool, isRunning: Bool, isStreaming: Bool, fbSummary: String,
      processName: String?, dockBadgeLabel: String?
    ) {
      if windows.count >= 2 {
        let frontId = windows.first?.windowId
        for (idx, w) in windows.sorted(by: { $0.windowId < $1.windowId }).enumerated() {
          let isFront = (w.windowId == frontId), eid = idx == 0 ? baseId : "\(baseId)#win-\(w.windowId)"
          guard emittedIds.insert(eid).inserted else { continue }
          if isActive && isFront { lastActive[eid] = nowSec }
          let badge = windowBadge(title: w.title, fallbackIndex: idx, alias: input.windowAliases[eid], totalWindows: windows.count, appName: name)
          let title = w.title.isEmpty ? (kind == .agent ? modeLabel : name) : w.title
          let summary = kind == .agent ? (w.title.isEmpty ? fbSummary : String(w.title.prefix(46))) : String(title.prefix(46))
          result.append(StageEntity(
            id: eid, baseId: baseId, pid: w.pid ?? pid, name: name, kind: kind, bundleId: bundleId, appPath: appPath,
            cliCommand: cliCommand, cwd: cwd, modeLabel: kind == .agent ? modeLabel : (badge ?? "多窗口"),
            windowId: w.windowId, windowTitle: title, windowBounds: w.bounds, windowBadge: badge, windowCount: windows.count,
            isActive: isActive && isFront, lastActiveAt: lastActive[eid] ?? 0, isRunning: true,
            isStreaming: isStreaming && isFront, unreadCount: 0, summary: summary, activeSubId: "",
            processName: processName, dockBadgeLabel: dockBadgeLabel
          ))
        }
      } else {
        guard emittedIds.insert(baseId).inserted else { return }
        if isActive { lastActive[baseId] = nowSec }
        let singleWin = windows.first
        result.append(StageEntity(
          id: baseId, baseId: baseId, pid: singleWin?.pid ?? pid, name: name, kind: kind, bundleId: bundleId, appPath: appPath,
          cliCommand: cliCommand, cwd: cwd, modeLabel: modeLabel,
          windowId: singleWin?.windowId ?? fbWinId, windowTitle: singleWin?.title ?? fbTitle,
          windowBounds: singleWin?.bounds ?? fbBounds, windowBadge: input.windowAliases[baseId],
          windowCount: windows.isEmpty ? fbCount : windows.count, isActive: isActive, lastActiveAt: lastActive[baseId] ?? 0,
          isRunning: isRunning, isStreaming: isStreaming, unreadCount: 0, summary: String(fbSummary.prefix(46)), activeSubId: "",
          processName: processName, dockBadgeLabel: dockBadgeLabel
        ))
      }
    }

    for a in input.agents {
      if asciiEquals(a.bundleId, BundleID.macStage) { continue }
      let lowBid = a.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !emittedIds.contains(a.id), (lowBid.isEmpty || seenBundles.insert(lowBid).inserted) else { continue }
      let run = lowBid.isEmpty ? nil : runningByBundle[lowBid], msg = msgByEntity[a.id]
      let stream = input.runningAgentIds.contains(a.id) || (msg?.hasStreaming ?? false)
      let trimmedMsg = msg?.lastText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let summary = !trimmedMsg.isEmpty ? trimmedMsg : (!(run?.windowTitle.isEmpty ?? true) ? run!.windowTitle : "\(a.modeLabel) · 待命中")
      emitGroup(baseId: a.id, pid: run?.pid ?? 0, name: a.name, kind: .agent, bundleId: a.bundleId,
                appPath: run?.appPath ?? a.appPath, cliCommand: a.cliCommand, cwd: a.cwd ?? input.projectRoot,
                modeLabel: a.modeLabel, windows: dedupWindows(run?.windows), fbWinId: run?.primaryWindowId,
                fbTitle: run?.windowTitle ?? a.modeLabel, fbBounds: run?.bounds, fbCount: run?.windowCount ?? 0,
                isActive: run?.isActive ?? false, isRunning: a.running || run != nil || stream, isStreaming: stream, fbSummary: summary,
                processName: run?.processName, dockBadgeLabel: run?.dockBadgeLabel)
    }

    for (idx, app) in mergedRunning.enumerated() {
      let lowBid = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let isEmptyOrSynth = lowBid.isEmpty || lowBid.hasPrefix("unknown.")
      guard isEmptyOrSynth || seenBundles.insert(lowBid).inserted else { continue }
      var baseId = entityId(forAppBundleId: app.bundleId, name: app.name, pid: isEmptyOrSynth ? app.pid : nil)
      if emittedIds.contains(baseId) { baseId += "-\(TranscriptIncrementalHelper.stableHashHex("\(app.bundleId)|\(app.name)|\(app.pid)|\(idx)").prefix(6))" }
      let summary = !app.windowTitle.isEmpty ? app.windowTitle : (msgByEntity[baseId]?.lastText ?? "\(app.windowCount) 个活动窗口")
      emitGroup(baseId: baseId, pid: app.pid, name: app.name, kind: .desktopApp, bundleId: app.bundleId, appPath: app.appPath,
                cliCommand: nil, cwd: nil, modeLabel: "桌面应用", windows: dedupWindows(app.windows), fbWinId: app.primaryWindowId,
                fbTitle: app.windowTitle.isEmpty ? app.name : app.windowTitle, fbBounds: app.bounds, fbCount: app.windowCount,
                isActive: app.isActive, isRunning: true, isStreaming: false, fbSummary: summary,
                processName: app.processName, dockBadgeLabel: app.dockBadgeLabel)
    }
    return Output(entities: result, lastActiveAtById: lastActive)
  }

  private static func asciiEquals(_ a: String, _ b: String) -> Bool {
    guard a.utf8.count == b.utf8.count else { return false }
    for (x, y) in zip(a.utf8, b.utf8) where ((x >= 65 && x <= 90) ? x + 32 : x) != ((y >= 65 && y <= 90) ? y + 32 : y) { return false }
    return true
  }

  static func entityId(forAppBundleId bundleId: String, name: String, pid: Int? = nil) -> String {
    if bundleId == BundleID.wechat || asciiEquals(bundleId, BundleID.wechat) { return EntityID.wechat }
    if bundleId == BundleID.chrome || asciiEquals(bundleId, BundleID.chrome) { return EntityID.chrome }
    let trimmedBid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedBid.isEmpty {
      let tn = name.trimmingCharacters(in: .whitespacesAndNewlines)
      if pid == nil && (tn == "微信" || asciiEquals(tn, "wechat")) { return EntityID.wechat }
      if let pid, pid > 0 { return "app-pid-\(pid)-\(TranscriptIncrementalHelper.stableHashHex("name:\(tn)|pid:\(pid)").prefix(6))" }
      return "app-\(TranscriptIncrementalHelper.stableHashHex("name:\(tn)").prefix(8))"
    }
    var bytes: [UInt8] = [], prevDash = true, cleanRDNS = true, prevDot = true
    bytes.reserveCapacity(bundleId.utf8.count)
    for b in bundleId.utf8 {
      if (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) {
        bytes.append((b >= 65 && b <= 90) ? b + 32 : b); prevDash = false; prevDot = false
      } else {
        if b != 46 || prevDot { cleanRDNS = false }; prevDot = (b == 46)
        if !prevDash { bytes.append(45); prevDash = true }
      }
    }
    if prevDot { cleanRDNS = false }; if bytes.last == 45 { bytes.removeLast() }
    let slug = String(decoding: bytes, as: UTF8.self)
    if cleanRDNS && !slug.isEmpty { return "app-\(slug)" }
    let suffix = String(TranscriptIncrementalHelper.stableHashHex(bundleId.lowercased()).prefix(8))
    return slug.isEmpty ? "app-\(suffix)" : "app-\(slug)-\(suffix)"
  }

  private static let genericWindowSuffixes: Set<String> = [
    "google chrome", "safari", "firefox", "arc", "brave", "microsoft edge", "visual studio code",
    "code", "cursor", "windsurf", "onlyoffice", "intellij idea", "pycharm", "webstorm", "xcode", "zed", "slack", "discord",
  ]

  static func windowBadge(title: String, fallbackIndex: Int, alias: String?, totalWindows: Int, appName: String? = nil) -> String? {
    if let custom = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty { return custom }
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.isEmpty { return totalWindows > 1 ? "窗 \(fallbackIndex + 1)" : nil }
    let sep = clean.contains(" - ") ? " - " : (clean.contains(" — ") ? " — " : nil)
    if let sep {
      let parts = clean.components(separatedBy: sep).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
      let appLow = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
      if parts.count >= 2, let last = parts.last {
        let lastLow = last.lowercased()
        let isAppSuffix = genericWindowSuffixes.contains(lastLow) || (!appLow.isEmpty && lastLow == appLow)
        if !isAppSuffix && last.count <= 14 { return last }
      }
      if let first = parts.first { return String(first.prefix(10)) }
    }
    return String(clean.prefix(9))
  }
}
