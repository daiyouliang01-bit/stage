import Foundation

/// Pure O(N + M) merger combining discovered Agents and running desktop Apps into unique StageEntities.
enum EntityMerger {
  struct Input {
    var agents: [DiscoveredAgent]; var runningApps: [RunningApp]; var messages: [StoredMessage]
    var runningAgentIds: Set<String>; var windowAliases: [String: String]; var lastActiveAtById: [String: Double]; var projectRoot: String; var now: Double
  }
  struct Output { var entities: [StageEntity]; var lastActiveAtById: [String: Double] }

  static func merge(_ input: Input) -> Output {
    var result: [StageEntity] = [], seenBundles = Set<String>(), emittedIds = Set<String>(), lastActive = input.lastActiveAtById, msgByEntity: [String: (String, Bool)] = [:]
    let nowSec = input.now; msgByEntity.reserveCapacity(min(input.messages.count, 64))
    for m in input.messages { msgByEntity[m.entityId] = (m.text, (msgByEntity[m.entityId]?.1 ?? false) || m.status == "streaming") }

    func dedupWindows(_ raw: [AppWindowInfo]?) -> [AppWindowInfo] {
      guard let raw, !raw.isEmpty else { return [] }; var seen = Set<Int>(minimumCapacity: raw.count); return raw.filter { seen.insert($0.windowId).inserted }
    }

    var mergedRunning: [RunningApp] = [], groupIdx: [String: Int] = [:]
    for (idx, app) in input.runningApps.enumerated() where !asciiEquals(app.bundleId, BundleID.macStage) {
      let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), key = (low.isEmpty || low.hasPrefix("unknown.")) ? (app.pid > 0 ? "pid:\(app.pid)" : "anon:\(idx)") : "bid:\(low)"
      let stamped = (app.windows ?? []).map { AppWindowInfo(windowId: $0.windowId, title: $0.title, bounds: $0.bounds, pid: $0.pid ?? app.pid) }
      let norm = RunningApp(pid: app.pid, name: app.name, bundleId: app.bundleId, appPath: app.appPath, isActive: app.isActive, windowCount: stamped.isEmpty ? app.windowCount : stamped.count, primaryWindowId: app.primaryWindowId ?? stamped.first?.windowId, windowTitle: app.windowTitle, bounds: app.bounds ?? stamped.first?.bounds, windows: stamped.isEmpty ? app.windows : stamped, processName: app.processName, dockBadgeLabel: app.dockBadgeLabel)
      if let gi = groupIdx[key] {
        let ex = mergedRunning[gi]
        let pickNorm = (norm.pid > 0 && ex.pid <= 0) || (!(ex.pid > 0 && norm.pid <= 0) && ((norm.isActive && !ex.isActive) || (ex.primaryWindowId == nil && norm.primaryWindowId != nil)))
        let primary = pickNorm ? norm : ex
        let exWins = ex.windows ?? [], normWins = norm.windows ?? []
        let combined = dedupWindows((!ex.isActive && norm.isActive) ? (normWins + exWins) : (exWins + normWins))
        let pWin = combined.first
        mergedRunning[gi] = RunningApp(pid: primary.pid, name: primary.name, bundleId: primary.bundleId, appPath: primary.appPath.isEmpty ? ex.appPath : primary.appPath, isActive: ex.isActive || norm.isActive, windowCount: combined.isEmpty ? max(ex.windowCount, norm.windowCount) : combined.count, primaryWindowId: pWin?.windowId ?? primary.primaryWindowId, windowTitle: primary.windowTitle.isEmpty ? (pWin?.title ?? ex.windowTitle) : primary.windowTitle, bounds: pWin?.bounds ?? primary.bounds, windows: combined.isEmpty ? primary.windows : combined, processName: primary.processName ?? ex.processName, dockBadgeLabel: primary.dockBadgeLabel ?? ex.dockBadgeLabel)
      } else { groupIdx[key] = mergedRunning.count; mergedRunning.append(norm) }
    }
    var runningByBundle: [String: RunningApp] = [:]
    for app in mergedRunning { let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); if !low.isEmpty && !low.hasPrefix("unknown.") && runningByBundle[low] == nil { runningByBundle[low] = app } }

    func emitGroup(_ baseId: String, _ pid: Int, _ name: String, _ kind: StageEntity.Kind, _ bid: String, _ path: String?, _ cli: String?, _ cwd: String?, _ mode: String, _ wins: [AppWindowInfo], _ fbWid: Int?, _ fbTitle: String, _ fbB: WindowBounds?, _ fbCnt: Int, _ isActive: Bool, _ isRun: Bool, _ isStrm: Bool, _ fbSum: String, _ proc: String?, _ dockB: String?) {
      if wins.count >= 2 {
        let frontId = wins.first?.windowId
        for (i, w) in wins.sorted(by: { $0.windowId < $1.windowId }).enumerated() {
          let isFront = (w.windowId == frontId), eid = i == 0 ? baseId : "\(baseId)#win-\(w.windowId)"
          guard emittedIds.insert(eid).inserted else { continue }
          if isActive && isFront { lastActive[eid] = nowSec }
          let badge = windowBadge(title: w.title, fallbackIndex: i, alias: input.windowAliases[eid], totalWindows: wins.count, appName: name)
          let title = w.title.isEmpty ? (kind == .agent ? mode : name) : w.title
          result.append(StageEntity(id: eid, baseId: baseId, pid: w.pid ?? pid, name: name, kind: kind, bundleId: bid, appPath: path, cliCommand: cli, cwd: cwd, modeLabel: kind == .agent ? mode : (badge ?? "多窗口"), windowId: w.windowId, windowTitle: title, windowBounds: w.bounds, windowBadge: badge, windowCount: wins.count, isActive: isActive && isFront, lastActiveAt: lastActive[eid] ?? 0, isRunning: true, isStreaming: isStrm && isFront, unreadCount: 0, summary: kind == .agent ? (w.title.isEmpty ? fbSum : String(w.title.prefix(46))) : String(title.prefix(46)), activeSubId: "", processName: proc, dockBadgeLabel: dockB))
        }
      } else {
        guard emittedIds.insert(baseId).inserted else { return }
        if isActive { lastActive[baseId] = nowSec }; let sw = wins.first
        result.append(StageEntity(id: baseId, baseId: baseId, pid: sw?.pid ?? pid, name: name, kind: kind, bundleId: bid, appPath: path, cliCommand: cli, cwd: cwd, modeLabel: mode, windowId: sw?.windowId ?? fbWid, windowTitle: sw?.title ?? fbTitle, windowBounds: sw?.bounds ?? fbB, windowBadge: input.windowAliases[baseId], windowCount: wins.isEmpty ? fbCnt : wins.count, isActive: isActive, lastActiveAt: lastActive[baseId] ?? 0, isRunning: isRun, isStreaming: isStrm, unreadCount: 0, summary: String(fbSum.prefix(46)), activeSubId: "", processName: proc, dockBadgeLabel: dockB))
      }
    }

    for a in input.agents where !asciiEquals(a.bundleId, BundleID.macStage) {
      let low = a.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !emittedIds.contains(a.id), (low.isEmpty || seenBundles.insert(low).inserted) else { continue }
      let run = low.isEmpty ? nil : runningByBundle[low], msg = msgByEntity[a.id], strm = input.runningAgentIds.contains(a.id) || (msg?.1 ?? false)
      let tm = msg?.0.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let sum = !tm.isEmpty ? tm : (!(run?.windowTitle.isEmpty ?? true) ? run!.windowTitle : "\(a.modeLabel) · 待命中")
      emitGroup(a.id, run?.pid ?? 0, a.name, .agent, a.bundleId, run?.appPath ?? a.appPath, a.cliCommand, a.cwd ?? input.projectRoot, a.modeLabel, dedupWindows(run?.windows), run?.primaryWindowId, run?.windowTitle ?? a.modeLabel, run?.bounds, run?.windowCount ?? 0, run?.isActive ?? false, a.running || run != nil || strm, strm, sum, run?.processName, run?.dockBadgeLabel)
    }
    for (idx, app) in mergedRunning.enumerated() {
      let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), synth = low.isEmpty || low.hasPrefix("unknown.")
      guard synth || seenBundles.insert(low).inserted else { continue }
      var baseId = entityId(forAppBundleId: app.bundleId, name: app.name, pid: synth ? app.pid : nil)
      if emittedIds.contains(baseId) { baseId += "-\(TranscriptIncrementalHelper.stableHashHex("\(app.bundleId)|\(app.name)|\(app.pid)|\(idx)").prefix(6))" }
      emitGroup(baseId, app.pid, app.name, .desktopApp, app.bundleId, app.appPath, nil, nil, "桌面应用", dedupWindows(app.windows), app.primaryWindowId, app.windowTitle.isEmpty ? app.name : app.windowTitle, app.bounds, app.windowCount, app.isActive, true, false, !app.windowTitle.isEmpty ? app.windowTitle : (msgByEntity[baseId]?.0 ?? "\(app.windowCount) 个活动窗口"), app.processName, app.dockBadgeLabel)
    }
    return Output(entities: result, lastActiveAtById: lastActive)
  }

  private static func asciiEquals(_ a: String, _ b: String) -> Bool {
    guard a.utf8.count == b.utf8.count else { return false }
    for (x, y) in zip(a.utf8, b.utf8) {
      let lx = (x >= 65 && x <= 90) ? x + 32 : x
      let ly = (y >= 65 && y <= 90) ? y + 32 : y
      if lx != ly { return false }
    }
    return true
  }

  static func entityId(forAppBundleId bundleId: String, name: String, pid: Int? = nil) -> String {
    if bundleId == BundleID.wechat || asciiEquals(bundleId, BundleID.wechat) { return EntityID.wechat }
    if bundleId == BundleID.chrome || asciiEquals(bundleId, BundleID.chrome) { return EntityID.chrome }
    let tb = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    if tb.isEmpty {
      let tn = name.trimmingCharacters(in: .whitespacesAndNewlines)
      if pid == nil && (tn == "微信" || asciiEquals(tn, "wechat")) { return EntityID.wechat }
      return (pid.map { $0 > 0 } == true) ? "app-pid-\(pid!)-\(TranscriptIncrementalHelper.stableHashHex("name:\(tn)|pid:\(pid!)").prefix(6))" : "app-\(TranscriptIncrementalHelper.stableHashHex("name:\(tn)").prefix(8))"
    }
    var bytes: [UInt8] = [], prevDash = true, cleanRDNS = true, prevDot = true; bytes.reserveCapacity(bundleId.utf8.count)
    for b in bundleId.utf8 {
      if (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) { bytes.append((b >= 65 && b <= 90) ? b + 32 : b); prevDash = false; prevDot = false }
      else { if b != 46 || prevDot { cleanRDNS = false }; prevDot = (b == 46); if !prevDash { bytes.append(45); prevDash = true } }
    }
    if prevDot { cleanRDNS = false }; if bytes.last == 45 { bytes.removeLast() }
    let slug = String(decoding: bytes, as: UTF8.self)
    if cleanRDNS && !slug.isEmpty { return "app-\(slug)" }
    let suf = String(TranscriptIncrementalHelper.stableHashHex(bundleId.lowercased()).prefix(8))
    return slug.isEmpty ? "app-\(suf)" : "app-\(slug)-\(suf)"
  }

  private static let genericWindowSuffixes: Set<String> = ["google chrome", "safari", "firefox", "arc", "brave", "microsoft edge", "visual studio code", "code", "cursor", "windsurf", "onlyoffice", "intellij idea", "pycharm", "webstorm", "xcode", "zed", "slack", "discord"]

  static func windowBadge(title: String, fallbackIndex: Int, alias: String?, totalWindows: Int, appName: String? = nil) -> String? {
    if let custom = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty { return custom }
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines); if clean.isEmpty { return totalWindows > 1 ? "窗 \(fallbackIndex + 1)" : nil }
    if let sep = clean.contains(" - ") ? " - " : (clean.contains(" — ") ? " — " : nil) {
      let parts = clean.components(separatedBy: sep).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, appLow = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
      if parts.count >= 2, let last = parts.last, !genericWindowSuffixes.contains(last.lowercased()), (appLow.isEmpty || last.lowercased() != appLow), last.count <= 14 { return last }
      if let first = parts.first { return String(first.prefix(10)) }
    }
    return String(clean.prefix(9))
  }
}
