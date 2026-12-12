import CoreGraphics
import Foundation

/// Pure O(N + M) merger combining discovered Agents and running desktop Apps into unique StageEntities.
enum EntityMerger {
  /// One observation of process groups. The group name can survive after its
  /// original window closes, but the bare name must not transfer to a sibling.
  struct WindowOwners: Equatable {
    private struct Group: Equatable {
      let base: String
      let primary: Int?
    }
    private var groups: [String: [Int: Group]] = [:]

    init(_ previous: [StageEntity] = []) {
      for e in previous where e.pid > 0 {
        guard let wid = e.windowId, wid > 0 else { continue }
        let suffix = "#pid-\(e.pid)"
        let root = e.baseId.hasSuffix(suffix) ? String(e.baseId.dropLast(suffix.count)) : e.baseId
        if groups[root]?[e.pid] == nil || e.id == e.baseId {
          groups[root, default: [:]][e.pid] = Group(base: e.baseId, primary: e.id == e.baseId ? wid : nil)
        }
      }
    }

    /// A missing poll is not a termination event. Retain just group identities,
    /// never window titles or frames. Bound inactive history independently of live groups.
    mutating func observe(_ previous: [StageEntity]) {
      let current = WindowOwners(previous)
      var retained = 0
      for (root, rows) in groups {
        for pid in rows.keys where current.groups[root]?[pid] == nil {
          retained += 1
          if retained > 512 { groups[root]?[pid] = nil }
        }
        if groups[root]?.isEmpty == true { groups[root] = nil }
      }
      for (root, rows) in current.groups {
        groups[root, default: [:]].merge(rows) { old, _ in old }
      }
    }
    mutating func forget(pid: Int) {
      for root in Array(groups.keys) where groups[root]?[pid] != nil {
        groups[root]?[pid] = nil
        if groups[root]?.isEmpty == true { groups[root] = nil }
      }
    }

    struct Assignment {
      let base: String
      let primary: Int?
      func id(for window: Int) -> String {
        primary == window ? base : "\(base)#win-\(window)"
      }
    }
    func assign(root: String, pid: Int, firstWindow: Int, firstProcess: Bool) -> Assignment {
      if let previous = groups[root]?[pid] {
        return Assignment(base: previous.base, primary: previous.primary)
      }
      // Do not hand a surviving group’s ID to a newly observed lower PID.
      let continuing = groups[root]?.isEmpty == false
      let base = firstProcess && !continuing ? root : "\(root)#pid-\(pid)"
      return Assignment(base: base, primary: firstWindow)
    }
  }

  /// One card per live process, including groups whose original leader closed.
  static func runningRepresentatives(_ entities: [StageEntity]) -> [StageEntity] {
    var index: [String: Int] = [:], result: [StageEntity] = []
    for e in entities where e.isRunning || e.windowCount > 0 {
      if let i = index[e.baseId] {
        if e.id == e.baseId { result[i] = e }
      } else {
        index[e.baseId] = result.count
        result.append(e)
      }
    }
    return result
  }

  struct Input {
    var agents: [DiscoveredAgent]; var runningApps: [RunningApp]; var messages: [StoredMessage]
    var runningAgentIds: Set<String>; var windowAliases: [String: String]; var lastActiveAtById: [String: Double]; var projectRoot: String; var now: Double
    var windowOwners: WindowOwners = .init()
  }
  struct Output: Equatable { var entities: [StageEntity]; var lastActiveAtById: [String: Double] }

  /// Structural fingerprint to skip rebuilding entities on a cache hit (`BUG-126`, `BUG-128`).
  struct InputFingerprint: Equatable, Hashable, Sendable {
    let agentCount: Int
    let runningAppCount: Int
    let activePid: Int
    let messageCount: Int
    let runningAgentCount: Int
    let aliasCount: Int
    let hash1: UInt64
    let hash2: UInt64
  }

  /// Explicit caller-owned memo for incremental merging without global mutable state.
  struct MergeCache: Equatable {
    fileprivate(set) var fingerprint: InputFingerprint? = nil
    fileprivate var owners = WindowOwners()
    fileprivate(set) var output: Output? = nil
    fileprivate(set) var activeIndices: [Int] = []
    fileprivate(set) var cacheHits: Int = 0
    fileprivate(set) var cacheMisses: Int = 0

    mutating func reset() {
      owners = WindowOwners()
      fingerprint = nil
      output = nil
      activeIndices = []
    }
  }

  private struct DualHasher {
    var h1: UInt64 = 14_695_981_039_346_656_037
    var h2: UInt64 = 0x9e37_79b9_7f4a_7c15
    mutating func mix(_ v: UInt64) {
      h1 = (h1 ^ v) &* 1_099_511_628_211
      var z = (h2 ^ v) &+ 0x9e37_79b9_7f4a_7c15
      z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
      z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
      h2 = z ^ (z >> 31)
    }
    mutating func mix(_ v: Int) { mix(UInt64(bitPattern: Int64(v))) }
    mutating func mix(_ v: Bool) { mix(v ? UInt64(1) : UInt64(0)) }
    mutating func mix(_ s: String) {
      mix(UInt64(s.utf8.count))
      for b in s.utf8 { mix(UInt64(b)) }
    }
    mutating func mix(_ s: String?) {
      if let s { mix(UInt64(1)); mix(s) } else { mix(UInt64(0)) }
    }
    mutating func mix(_ v: Int?) {
      if let v { mix(UInt64(1)); mix(v) } else { mix(UInt64(0)) }
    }
    mutating func mix(_ b: WindowBounds?) {
      guard let b else { mix(UInt64(0)); return }
      mix(UInt64(1)); mix(b.x.bitPattern); mix(b.y.bitPattern); mix(b.width.bitPattern); mix(b.height.bitPattern)
    }
    static func pairHash(_ a: String, _ b: String?) -> (UInt64, UInt64) {
      var d = DualHasher(); d.mix(a); d.mix(b); return (d.h1, d.h2)
    }
  }

  private static func agentPreview(_ text: String) -> String {
    String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(46))
  }

  static func computeInputFingerprint(_ input: Input) -> InputFingerprint {
    var h = DualHasher()
    h.mix(input.projectRoot)
    h.mix(input.agents.count)
    for a in input.agents {
      h.mix(a.id); h.mix(a.name); h.mix(a.bundleId); h.mix(a.appPath)
      h.mix(a.modeLabel); h.mix(a.cwd); h.mix(a.cliCommand); h.mix(a.source); h.mix(a.running)
    }
    var activePid = 0
    h.mix(input.runningApps.count)
    for app in input.runningApps {
      if app.isActive && activePid == 0 { activePid = app.pid }
      h.mix(app.pid); h.mix(app.name); h.mix(app.bundleId); h.mix(app.appPath)
      h.mix(app.isActive); h.mix(app.windowCount); h.mix(app.primaryWindowId)
      h.mix(app.windowTitle); h.mix(app.bounds); h.mix(app.processName); h.mix(app.dockBadgeLabel)
      if let wins = app.windows {
        h.mix(wins.count)
        for w in wins {
          h.mix(w.windowId); h.mix(w.title); h.mix(w.bounds); h.mix(w.pid)
        }
      } else {
        h.mix(-1)
      }
    }
    // One scan of the messages, retaining one summary per entity matching merge()'s exact message consumption (latest head + any streaming per entityId).
    var msgStateByEntity: [String: (lastIdx: Int, hasStreaming: Bool)] = [:]
    msgStateByEntity.reserveCapacity(min(input.messages.count, 32))
    for (idx, m) in input.messages.enumerated() {
      let prevStreaming = msgStateByEntity[m.entityId]?.hasStreaming ?? false
      msgStateByEntity[m.entityId] = (idx, prevStreaming || m.status == "streaming")
    }
    var msgXor: UInt64 = 0, msgSum: UInt64 = 0
    for (eid, st) in msgStateByEntity {
      let txt = input.messages[st.lastIdx].text
      var d = DualHasher()
      d.mix(eid); d.mix(st.hasStreaming)
      d.mix(String(txt.prefix(46)))
      d.mix(agentPreview(txt))
      msgXor ^= d.h1; msgSum &+= d.h2
    }
    h.mix(msgStateByEntity.count); h.mix(msgXor); h.mix(msgSum)
    var runXor: UInt64 = 0, runSum: UInt64 = 0
    for id in input.runningAgentIds {
      let p = DualHasher.pairHash(id, nil)
      runXor ^= p.0; runSum &+= p.1
    }
    h.mix(input.runningAgentIds.count); h.mix(runXor); h.mix(runSum)
    var aliasXor: UInt64 = 0, aliasSum: UInt64 = 0
    for (k, v) in input.windowAliases {
      let p = DualHasher.pairHash(k, v)
      aliasXor ^= p.0; aliasSum &+= p.1
    }
    h.mix(input.windowAliases.count); h.mix(aliasXor); h.mix(aliasSum)
    return InputFingerprint(
      agentCount: input.agents.count,
      runningAppCount: input.runningApps.count,
      activePid: activePid,
      messageCount: input.messages.count,
      runningAgentCount: input.runningAgentIds.count,
      aliasCount: input.windowAliases.count,
      hash1: h.h1,
      hash2: h.h2
    )
  }

  /// Reuse the cached result when inputs & prior `lastActiveAtById` are unchanged.
  static func mergeIncremental(_ input: Input, cache: inout MergeCache) -> (output: Output, cacheHit: Bool) {
    let fp = computeInputFingerprint(input)
    if cache.fingerprint == fp, cache.owners == input.windowOwners, var cached = cache.output, cached.lastActiveAtById == input.lastActiveAtById {
      for idx in cache.activeIndices where idx < cached.entities.count {
        let eid = cached.entities[idx].id
        cached.entities[idx].lastActiveAt = input.now
        cached.lastActiveAtById[eid] = input.now
      }
      cache.output = cached
      cache.cacheHits &+= 1
      return (cached, true)
    }
    let fresh = merge(input)
    cache.owners = input.windowOwners
    cache.fingerprint = fp
    cache.output = fresh
    cache.activeIndices = fresh.entities.indices.filter { fresh.entities[$0].isActive }
    cache.cacheMisses &+= 1
    return (fresh, false)
  }

  static func dedupWindows(_ raw: [AppWindowInfo]?) -> [AppWindowInfo] {
    guard let raw, !raw.isEmpty else { return [] }; var seen = Set<Int>(minimumCapacity: raw.count); return raw.filter { seen.insert($0.windowId).inserted }
  }

  /// Shared canonical `RunningApp` grouping by bundleId/PID (`INV-042a`), used by both `SystemService` and `EntityMerger`.
  static func groupRunningApps(_ raw: [RunningApp], excludingOverlays: Bool = false) -> [RunningApp] {
    let score: (RunningApp) -> Int = { ($0.pid > 0 ? 8 : 0) + ($0.isActive ? 4 : 0) + ($0.primaryWindowId != nil ? 2 : 0) + ($0.windowCount > 0 ? 1 : 0) }
    var out: [RunningApp] = [], groupIdx: [String: Int] = [:]
    for (idx, app) in raw.enumerated() {
      if excludingOverlays && (asciiEquals(app.bundleId, BundleID.macStage) || isTransientSystemOverlayBundleId(app.bundleId)) { continue }
      let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), key = (low.isEmpty || low.hasPrefix("unknown.")) ? (app.pid > 0 ? "pid:\(app.pid)" : "anon:\(idx)") : "bid:\(low)"
      let stamped = (app.windows ?? []).map { AppWindowInfo(windowId: $0.windowId, title: $0.title, bounds: $0.bounds, pid: $0.pid ?? app.pid) }
      let norm = RunningApp(pid: app.pid, name: app.name, bundleId: app.bundleId, appPath: app.appPath, isActive: app.isActive, windowCount: stamped.isEmpty ? app.windowCount : stamped.count, primaryWindowId: app.primaryWindowId ?? stamped.first?.windowId, windowTitle: app.windowTitle, bounds: app.bounds ?? stamped.first?.bounds, windows: stamped.isEmpty ? app.windows : stamped, processName: app.processName, dockBadgeLabel: app.dockBadgeLabel)
      if let gi = groupIdx[key] {
        let ex = out[gi], (pri, sec) = score(norm) > score(ex) ? (norm, ex) : (ex, norm)
        let combined = dedupWindows((!ex.isActive && norm.isActive) ? ((norm.windows ?? []) + (ex.windows ?? [])) : ((ex.windows ?? []) + (norm.windows ?? []))), pWin = combined.first
        out[gi] = RunningApp(pid: pri.pid, name: pri.name, bundleId: pri.bundleId, appPath: pri.appPath.isEmpty ? sec.appPath : pri.appPath, isActive: ex.isActive || norm.isActive, windowCount: combined.isEmpty ? max(pri.windowCount, sec.windowCount) : combined.count, primaryWindowId: pWin?.windowId ?? pri.primaryWindowId, windowTitle: pri.windowTitle.isEmpty ? (pWin?.title ?? sec.windowTitle) : pri.windowTitle, bounds: pWin?.bounds ?? pri.bounds, windows: combined.isEmpty ? pri.windows : combined, processName: pri.processName ?? sec.processName, dockBadgeLabel: pri.dockBadgeLabel ?? sec.dockBadgeLabel)
      } else { groupIdx[key] = out.count; out.append(norm) }
    }
    return out
  }

  private static func filterManageableWindows(_ wins: [AppWindowInfo], bundleId: String, appName: String) -> [AppWindowInfo] {
    guard wins.count >= 2 else { return wins }
    let kept = wins.filter { w in preAXClassify(layer: 0, alpha: 1, bounds: CGRect(x: w.bounds.x, y: w.bounds.y, width: w.bounds.width, height: w.bounds.height), title: w.title, ownerName: appName, bundleId: bundleId, isOnscreen: true, hasMainSibling: true) == .needsAXOrMain }
    return kept.isEmpty ? wins : kept
  }

  static func merge(_ input: Input) -> Output {
    var result: [StageEntity] = [], seenBundles = Set<String>(), emittedIds = Set<String>(), lastActive = input.lastActiveAtById, msgByEntity: [String: (String, Bool)] = [:]
    let nowSec = input.now; msgByEntity.reserveCapacity(min(input.messages.count, 64))
    for m in input.messages { msgByEntity[m.entityId] = (m.text, (msgByEntity[m.entityId]?.1 ?? false) || m.status == "streaming") }
    let mergedRunning = groupRunningApps(input.runningApps, excludingOverlays: true); var runningByBundle: [String: RunningApp] = [:]
    for app in mergedRunning { let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); if !low.isEmpty && !low.hasPrefix("unknown.") && runningByBundle[low] == nil { runningByBundle[low] = app } }

    func emitGroup(_ baseId: String, _ pid: Int, _ name: String, _ kind: StageEntity.Kind, _ bid: String, _ path: String?, _ cli: String?, _ cwd: String?, _ mode: String, _ rawWins: [AppWindowInfo], _ fbWid: Int?, _ fbTitle: String, _ fbB: WindowBounds?, _ fbCnt: Int, _ isActive: Bool, _ isRun: Bool, _ isStrm: Bool, _ fbSum: String, _ proc: String?, _ dockB: String?) {
      let wins = filterManageableWindows(rawWins, bundleId: bid, appName: name)
      var byPid: [Int: [AppWindowInfo]] = [:]
      for w in wins { byPid[w.pid ?? pid, default: []].append(w) }
      let livePids = Set(byPid.keys)
      if wins.count < 2 {
        let sw = wins.first, owner = sw?.pid ?? pid, window = sw?.windowId ?? fbWid
        let group: String, eid: String
        if let wid = window, wid > 0, owner > 0 {
          let binding = input.windowOwners.assign(root: baseId, pid: owner, firstWindow: wid,
            firstProcess: true)
          group = binding.base
          eid = binding.id(for: wid)
        } else {
          group = baseId
          eid = baseId
        }
        guard emittedIds.insert(eid).inserted else { return }
        if isActive { lastActive[eid] = nowSec }
        result.append(StageEntity(id: eid, baseId: group, pid: owner, name: name, kind: kind,
          bundleId: bid, appPath: path, cliCommand: cli, cwd: cwd, modeLabel: mode, windowId: window,
          windowTitle: sw?.title ?? fbTitle, windowBounds: sw?.bounds ?? fbB, windowBadge: input.windowAliases[eid],
          windowCount: wins.isEmpty ? fbCnt : wins.count, isActive: isActive, lastActiveAt: lastActive[eid] ?? 0,
          isRunning: isRun, isStreaming: isStrm, unreadCount: 0, summary: String(fbSum.prefix(46)),
          activeSubId: "", processName: proc, dockBadgeLabel: dockB))
        return
      }
      let frontId = wins.first?.windowId
      let orderedPids = livePids.sorted { ($0 > 0) != ($1 > 0) ? ($0 > 0) : ($0 < $1) }
      let multipleProcesses = orderedPids.count > 1
      for (pIdx, p) in orderedPids.enumerated() {
        let pidWins = (byPid[p] ?? []).sorted { $0.windowId < $1.windowId }
        guard let first = pidWins.first else { continue }
        let binding = input.windowOwners.assign(root: baseId, pid: p, firstWindow: first.windowId,
          firstProcess: pIdx == 0)
        for (i,w) in pidWins.enumerated() {
          let eid = binding.id(for: w.windowId)
          guard emittedIds.insert(eid).inserted else { continue }
          let isFront = w.windowId == frontId
          let active = isActive && isFront && (!multipleProcesses || p == pid)
          if active { lastActive[eid] = nowSec }
          let badge = windowBadge(title: w.title, fallbackIndex: i, alias: input.windowAliases[eid],
            totalWindows: max(pidWins.count, orderedPids.count), appName: name)
          let title = w.title.isEmpty ? (kind == .agent ? mode : name) : w.title
          let label = kind == .agent ? mode : (badge ?? (multipleProcesses ? "多实例" : "多窗口"))
          let summary = kind == .agent && w.title.isEmpty ? fbSum : String(title.prefix(46))
          result.append(StageEntity(id: eid, baseId: binding.base, pid: p, name: name, kind: kind,
            bundleId: bid, appPath: path, cliCommand: cli, cwd: cwd, modeLabel: label, windowId: w.windowId,
            windowTitle: title, windowBounds: w.bounds, windowBadge: badge, windowCount: pidWins.count,
            isActive: active, lastActiveAt: lastActive[eid] ?? 0, isRunning: true,
            isStreaming: isStrm && (multipleProcesses ? active : isFront), unreadCount: 0, summary: summary,
            activeSubId: "", processName: proc, dockBadgeLabel: dockB))
        }
      }
    }

    for a in input.agents where !asciiEquals(a.bundleId, BundleID.macStage) && !isTransientSystemOverlayBundleId(a.bundleId) {
      let low = a.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); guard !emittedIds.contains(a.id), (low.isEmpty || seenBundles.insert(low).inserted) else { continue }
      let run = low.isEmpty ? nil : runningByBundle[low], msg = msgByEntity[a.id], strm = input.runningAgentIds.contains(a.id) || (msg?.1 ?? false), tm = agentPreview(msg?.0 ?? "")
      let sum = !tm.isEmpty ? tm : (!(run?.windowTitle.isEmpty ?? true) ? run!.windowTitle : "\(a.modeLabel) · 待命中")
      emitGroup(a.id, run?.pid ?? 0, a.name, .agent, a.bundleId, run?.appPath ?? a.appPath, a.cliCommand, a.cwd ?? input.projectRoot, a.modeLabel, dedupWindows(run?.windows), run?.primaryWindowId, run?.windowTitle ?? a.modeLabel, run?.bounds, run?.windowCount ?? 0, run?.isActive ?? false, a.running || run != nil || strm, strm, sum, run?.processName, run?.dockBadgeLabel)
    }
    for (idx, app) in mergedRunning.enumerated() {
      let low = app.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), synth = low.isEmpty || low.hasPrefix("unknown."); guard synth || seenBundles.insert(low).inserted else { continue }
      var baseId = entityId(forAppBundleId: app.bundleId, name: app.name, pid: synth ? app.pid : nil)
      if emittedIds.contains(baseId) { baseId += "-\(TranscriptIncrementalHelper.stableHashHex("\(app.bundleId)|\(app.name)|\(app.pid)|\(idx)").prefix(6))" }
      emitGroup(baseId, app.pid, app.name, .desktopApp, app.bundleId, app.appPath, nil, nil, "桌面应用", dedupWindows(app.windows), app.primaryWindowId, app.windowTitle.isEmpty ? app.name : app.windowTitle, app.bounds, app.windowCount, app.isActive, true, false, !app.windowTitle.isEmpty ? app.windowTitle : (msgByEntity[baseId]?.0 ?? "\(app.windowCount) 个活动窗口"), app.processName, app.dockBadgeLabel)
    }
    return Output(entities: result, lastActiveAtById: lastActive)
  }

  private static func asciiEquals(_ a: String, _ b: String) -> Bool { guard a.utf8.count == b.utf8.count else { return false }; for (x, y) in zip(a.utf8, b.utf8) { if ((x >= 65 && x <= 90) ? x + 32 : x) != ((y >= 65 && y <= 90) ? y + 32 : y) { return false } }; return true }
  static func entityId(forAppBundleId bundleId: String, name: String, pid: Int? = nil) -> String {
    if bundleId == BundleID.wechat || asciiEquals(bundleId, BundleID.wechat) { return EntityID.wechat }; if bundleId == BundleID.chrome || asciiEquals(bundleId, BundleID.chrome) { return EntityID.chrome }
    let tb = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    if tb.isEmpty {
      let tn = name.trimmingCharacters(in: .whitespacesAndNewlines); if pid == nil && (tn == "微信" || asciiEquals(tn, "wechat")) { return EntityID.wechat }
      return (pid.map { $0 > 0 } == true) ? "app-pid-\(pid!)-\(TranscriptIncrementalHelper.stableHashHex("name:\(tn)|pid:\(pid!)").prefix(6))" : "app-\(TranscriptIncrementalHelper.stableHashHex("name:\(tn)").prefix(8))"
    }
    var bytes: [UInt8] = [], prevDash = true, cleanRDNS = true, prevDot = true; bytes.reserveCapacity(bundleId.utf8.count)
    for b in bundleId.utf8 {
      if (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) { bytes.append((b >= 65 && b <= 90) ? b + 32 : b); prevDash = false; prevDot = false }
      else { if b != 46 || prevDot { cleanRDNS = false }; prevDot = (b == 46); if !prevDash { bytes.append(45); prevDash = true } }
    }
    if prevDot { cleanRDNS = false }; if bytes.last == 45 { bytes.removeLast() }; let slug = String(decoding: bytes, as: UTF8.self)
    if cleanRDNS && !slug.isEmpty { return "app-\(slug)" }
    let suf = String(TranscriptIncrementalHelper.stableHashHex(bundleId.lowercased()).prefix(8)); return slug.isEmpty ? "app-\(suf)" : "app-\(slug)-\(suf)"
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
