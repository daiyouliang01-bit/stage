import Cocoa
import CoreGraphics
import Foundation
import os

struct AgentConfigPatternDTO: Codable { let id, name, modeLabel: String; let bundleMatch: [String]; let cliCommand, defaultCwd: String? }
struct CustomAgentConfigDTO: Codable { let id, name, bundleId: String; let appPath, modeLabel, cwd, cliCommand: String? }
struct AgentsConfigFileDTO: Codable { var patterns: [AgentConfigPatternDTO]; var customAgents: [CustomAgentConfigDTO] }

final class SystemService {
  private struct IndexedApp { let app: InstalledApp; let bundleLower, nameLower: String }
  private struct CompiledConfig {
    let patterns: [(pat: AgentConfigPatternDTO, matchLower: [String])]
    let customs: [(custom: CustomAgentConfigDTO, nameLower: String)]
  }

  private let excludedBundleIds: Set<String> = [BundleID.macStage]
  private let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
  private let agentsConfigPath: String, fallbackProjectRoot = AppPaths.projectRoot, cacheLock = NSLock()
  private var installedCache: [IndexedApp]?, cliBinsCache: (at: Date, bins: Set<String>)?
  private var agentsConfigCache: (mtime: Date?, compiled: CompiledConfig)?
  private var downloadsCache: (mtime: Date?, at: Date, limit: Int, files: [DownloadFile])?

  init(agentsConfigPath: String) { self.agentsConfigPath = agentsConfigPath }

  func listRunningApps() -> [RunningApp] {
    let allWins = (CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    var onScreen: [Int32: [[String: Any]]] = [:], offScreen: [Int32: [[String: Any]]] = [:]
    for win in allWins where ((win[kCGWindowLayer as String] as? Int) ?? 0) == 0 {
      guard let pid = win[kCGWindowOwnerPID as String] as? Int32, pid > 0 else { continue }
      let on = (win[kCGWindowIsOnscreen as String] as? Bool) ?? ((win[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false)
      if on { onScreen[pid, default: []].append(win) } else { offScreen[pid, default: []].append(win) }
    }
    let minW = Double(StageLayout.minManageableWindowWidth), minH = Double(StageLayout.minManageableWindowHeight)
    var raw: [RunningApp] = [], seenPids = Set<Int32>(), ghostByName: [String: NSRunningApplication] = [:]
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
      let pid = app.processIdentifier, procName = app.executableURL?.lastPathComponent
      if pid <= 0 {
        if let n = app.localizedName, !n.isEmpty { ghostByName[n] = app }
        if let p = procName, !p.isEmpty { ghostByName[p] = app }
        if let bid = app.bundleIdentifier, !bid.isEmpty, !excludedBundleIds.contains(bid) {
          raw.append(RunningApp(pid: Int(pid), name: app.localizedName ?? procName ?? "Unknown", bundleId: bid, appPath: app.bundleURL?.path ?? "", isActive: app.isActive, windowCount: 0, primaryWindowId: nil, windowTitle: "", bounds: nil, windows: [], processName: procName))
        }
        continue
      }
      let bid = app.bundleIdentifier ?? "unknown.\(pid)"
      seenPids.insert(pid)
      if excludedBundleIds.contains(bid) { continue }
      var items = (onScreen[pid] ?? []).compactMap { Self.parseCGWindowInfo($0, pid: Int(pid), minW: minW, minH: minH) }
      if items.isEmpty, let best = (offScreen[pid] ?? []).compactMap({ Self.parseCGWindowInfo($0, pid: Int(pid), minW: minW, minH: minH, trim: true) }).max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }) { items.append(best) }
      let p = items.first
      raw.append(RunningApp(pid: Int(pid), name: app.localizedName ?? procName ?? "Unknown", bundleId: bid, appPath: app.bundleURL?.path ?? "", isActive: app.isActive, windowCount: items.count, primaryWindowId: p?.windowId, windowTitle: p?.title ?? "", bounds: p?.bounds, windows: items, processName: procName))
    }
    raw.append(contentsOf: Self.recoverOrphanedWindowApps(seenPids: seenPids, onScreen: onScreen, offScreen: offScreen, minW: minW, minH: minH, excludedBundleIds: excludedBundleIds) { pid, ownerName in
      let nsApp = NSRunningApplication(processIdentifier: pid) ?? (!ownerName.isEmpty ? ghostByName[ownerName] : nil)
      guard let nsApp, nsApp.activationPolicy == .regular else { return nil }
      let proc = nsApp.executableURL?.lastPathComponent, bid = nsApp.bundleIdentifier ?? "unknown.\(pid)"
      return (bid, nsApp.localizedName ?? (!ownerName.isEmpty ? ownerName : (proc ?? "Unknown")), nsApp.bundleURL?.path ?? "", proc, nsApp.isActive)
    })
    return Self.mergeRunningAppInstances(raw)
  }

  /// macOS 27 fix: recover regular apps whose `NSRunningApplication.processIdentifier == -1` from real CGWindow owner PIDs.
  static func recoverOrphanedWindowApps(
    seenPids: Set<Int32>, onScreen: [Int32: [[String: Any]]], offScreen: [Int32: [[String: Any]]],
    minW: Double = Double(StageLayout.minManageableWindowWidth), minH: Double = Double(StageLayout.minManageableWindowHeight),
    excludedBundleIds: Set<String> = [BundleID.macStage],
    lookupRegularApp: (Int32, String) -> (bundleId: String, name: String, appPath: String, processName: String?, isActive: Bool)?
  ) -> [RunningApp] {
    let candidatePids = Set(onScreen.keys).union(offScreen.keys).subtracting(seenPids).filter { $0 > 0 }.sorted()
    var recovered: [RunningApp] = []
    for pid in candidatePids {
      let onWins = onScreen[pid] ?? [], offWins = offScreen[pid] ?? []
      var items = onWins.compactMap { parseCGWindowInfo($0, pid: Int(pid), minW: minW, minH: minH) }
      if items.isEmpty, let best = offWins.compactMap({ parseCGWindowInfo($0, pid: Int(pid), minW: minW, minH: minH, trim: true) }).max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }) { items.append(best) }
      guard !items.isEmpty else { continue }
      let ownerName = ((onWins.first ?? offWins.first)?[kCGWindowOwnerName as String] as? String) ?? ""
      guard let info = lookupRegularApp(pid, ownerName), !excludedBundleIds.contains(info.bundleId) else { continue }
      let p = items.first
      recovered.append(RunningApp(pid: Int(pid), name: info.name, bundleId: info.bundleId, appPath: info.appPath, isActive: info.isActive, windowCount: items.count, primaryWindowId: p?.windowId, windowTitle: p?.title ?? "", bounds: p?.bounds, windows: items, processName: info.processName))
    }
    return recovered
  }

  static func mergeRunningAppInstances(_ raw: [RunningApp]) -> [RunningApp] {
    let score: (RunningApp) -> Int = { ($0.pid > 0 ? 8 : 0) + ($0.isActive ? 4 : 0) + ($0.primaryWindowId != nil ? 2 : 0) + ($0.windowCount > 0 ? 1 : 0) }
    var deduped: [String: RunningApp] = [:]
    for (idx, dto) in raw.enumerated() {
      let low = dto.bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let key = (low.isEmpty || low.hasPrefix("unknown.")) ? (dto.pid > 0 ? "pid:\(dto.pid)" : "anon:\(idx)") : "bid:\(low)"
      let stamped = (dto.windows ?? []).map { AppWindowInfo(windowId: $0.windowId, title: $0.title, bounds: $0.bounds, pid: $0.pid ?? dto.pid) }
      if let ex = deduped[key] {
        let primary = score(dto) > score(ex) ? dto : ex, secondary = score(dto) > score(ex) ? ex : dto
        var seen = Set<Int>()
        let merged = ((primary.windows ?? []).map { AppWindowInfo(windowId: $0.windowId, title: $0.title, bounds: $0.bounds, pid: $0.pid ?? primary.pid) }
          + (secondary.windows ?? []).map { AppWindowInfo(windowId: $0.windowId, title: $0.title, bounds: $0.bounds, pid: $0.pid ?? secondary.pid) }).filter { seen.insert($0.windowId).inserted }
        let p = merged.first
        deduped[key] = RunningApp(pid: primary.pid, name: primary.name, bundleId: primary.bundleId, appPath: primary.appPath.isEmpty ? secondary.appPath : primary.appPath, isActive: ex.isActive || dto.isActive, windowCount: merged.isEmpty ? max(ex.windowCount, dto.windowCount) : merged.count, primaryWindowId: p?.windowId ?? primary.primaryWindowId, windowTitle: primary.windowTitle.isEmpty ? (p?.title ?? secondary.windowTitle) : primary.windowTitle, bounds: p?.bounds ?? primary.bounds, windows: merged, processName: primary.processName ?? secondary.processName, dockBadgeLabel: primary.dockBadgeLabel ?? secondary.dockBadgeLabel)
      } else {
        deduped[key] = RunningApp(pid: dto.pid, name: dto.name, bundleId: dto.bundleId, appPath: dto.appPath, isActive: dto.isActive, windowCount: stamped.isEmpty ? dto.windowCount : stamped.count, primaryWindowId: dto.primaryWindowId ?? stamped.first?.windowId, windowTitle: dto.windowTitle, bounds: dto.bounds ?? stamped.first?.bounds, windows: stamped, processName: dto.processName, dockBadgeLabel: dto.dockBadgeLabel)
      }
    }
    return deduped.values.sorted { a, b in
      if a.isActive != b.isActive { return a.isActive }; if (a.windowCount > 0) != (b.windowCount > 0) { return a.windowCount > 0 }
      return a.name != b.name ? a.name < b.name : (a.bundleId != b.bundleId ? a.bundleId < b.bundleId : a.pid < b.pid)
    }
  }

  static func parseCGWindowInfo(_ w: [String: Any], pid: Int? = nil, minW: Double = Double(StageLayout.minManageableWindowWidth), minH: Double = Double(StageLayout.minManageableWindowHeight), trim: Bool = false) -> AppWindowInfo? {
    if let alpha = (w[kCGWindowAlpha as String] as? Double) ?? (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { return nil }
    guard let wid = (w[kCGWindowNumber as String] as? UInt32) ?? (w[kCGWindowNumber as String] as? Int).flatMap({ $0 > 0 ? UInt32($0) : nil }), let b = w[kCGWindowBounds as String] as? [String: Any] else { return nil }
    let dbl: (String) -> Double = { (b[$0] as? Double) ?? (b[$0] as? NSNumber)?.doubleValue ?? 0 }
    let x = dbl("X"), y = dbl("Y"), width = dbl("Width"), height = dbl("Height")
    guard x.isFinite, y.isFinite, width.isFinite, height.isFinite, width >= minW, height >= minH else { return nil }
    let raw = (w[kCGWindowName as String] as? String) ?? ""
    return AppWindowInfo(windowId: Int(wid), title: trim ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw, bounds: WindowBounds(x: x, y: y, width: width, height: height), pid: pid)
  }

  static func discoverAppBundles(in roots: [String], excludedBundleIds: Set<String> = [BundleID.macStage]) -> [InstalledApp] {
    let fm = FileManager.default, exLow = Set(excludedBundleIds.map { $0.lowercased() }); var items: [InstalledApp] = [], seen = Set<String>()
    func scanDir(_ dir: String, depth: Int) {
      for entry in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !entry.hasPrefix(".") {
        let full = (dir as NSString).appendingPathComponent(entry)
        if entry.hasSuffix(".app") {
          guard seen.insert(full).inserted else { continue }
          let b = Bundle(path: full), bid = b?.bundleIdentifier ?? entry; if exLow.contains(bid.lowercased()) { continue }
          let name = (b?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? (b?.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? (entry as NSString).deletingPathExtension
          items.append(InstalledApp(name: name, bundleId: bid, appPath: full))
        } else if depth == 0 { var isDir: ObjCBool = false; if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue { scanDir(full, depth: 1) } }
      }
    }
    for root in roots { scanDir(root, depth: 0) }
    items.sort { $0.name.localizedCompare($1.name) == .orderedAscending }; return items
  }

  private func indexedInstalledApps(forceRefresh: Bool = false) -> [IndexedApp] {
    if !forceRefresh, let cached = cacheLock.withLock({ installedCache }) { return cached }
    let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
    let items = Self.discoverAppBundles(in: ["/Applications", "/System/Applications", "/System/Applications/Utilities", homeApps], excludedBundleIds: excludedBundleIds)
    let indexed = items.map { IndexedApp(app: $0, bundleLower: $0.bundleId.lowercased(), nameLower: $0.name.lowercased()) }
    cacheLock.withLock { installedCache = indexed }
    return indexed
  }

  func listInstalledApps(forceRefresh: Bool = false) -> [InstalledApp] { indexedInstalledApps(forceRefresh: forceRefresh).map(\.app) }

  private func loadAgentsConfig() -> AgentsConfigFileDTO? {
    guard let data = FileManager.default.contents(atPath: agentsConfigPath) else {
      return FileManager.default.fileExists(atPath: agentsConfigPath) ? nil : AgentsConfigFileDTO(patterns: [], customAgents: [])
    }
    return try? JSONDecoder().decode(AgentsConfigFileDTO.self, from: data)
  }

  func registerCustomAgent(name: String, bundleId: String, appPath: String, cliCommand: String, modeLabel: String, cwd: String) {
    guard var cfg = loadAgentsConfig() else { return }
    var slug = "", prevDash = true
    for u in name.lowercased().unicodeScalars {
      if (u.value >= 97 && u.value <= 122) || (u.value >= 48 && u.value <= 57) { slug.unicodeScalars.append(u); prevDash = false }
      else if !prevDash { slug.append("-"); prevDash = true }
    }
    if slug.hasSuffix("-") { slug.removeLast() }
    let finalId = "custom-\(slug.isEmpty ? "agent" : slug)-\(Int(Date().timeIntervalSince1970) % 10000)"
    let trim: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    let bid = trim(bundleId), ap = trim(appPath), ml = trim(modeLabel), cw = trim(cwd), cc = trim(cliCommand)
    cfg.customAgents.append(CustomAgentConfigDTO(id: finalId, name: trim(name), bundleId: bid.isEmpty ? "local.custom.\(finalId)" : bid,
                                                 appPath: ap.isEmpty ? nil : ap, modeLabel: ml.isEmpty ? "自定义 Agent" : ml,
                                                 cwd: cw.isEmpty ? fallbackProjectRoot : cw, cliCommand: cc.isEmpty ? nil : cc))
    if let data = try? JSONEncoder().encode(cfg) {
      try? data.write(to: URL(fileURLWithPath: agentsConfigPath), options: .atomic)
      cacheLock.withLock { agentsConfigCache = nil }
    }
  }

  static func splitIdentifierTokens(_ text: String) -> [String] {
    var tokens: [String] = [], word = "", sub = "", prevLower = false, prevUpper = false
    func flushWord() {
      let w = word.lowercased(); if !w.isEmpty { tokens.append(w) }
      if !sub.isEmpty && sub.lowercased() != w { tokens.append(sub.lowercased()) }
      word.removeAll(keepingCapacity: true); sub.removeAll(keepingCapacity: true); prevLower = false; prevUpper = false
    }
    let scalars = Array(text.unicodeScalars)
    for i in scalars.indices {
      let s = scalars[i]
      guard CharacterSet.letters.contains(s) || CharacterSet.decimalDigits.contains(s) else { flushWord(); continue }
      let isUp = CharacterSet.uppercaseLetters.contains(s), isLo = CharacterSet.lowercaseLetters.contains(s)
      let nextLo = (i + 1 < scalars.count) && CharacterSet.lowercaseLetters.contains(scalars[i + 1])
      if isUp && (prevLower || (prevUpper && nextLo)), !sub.isEmpty { tokens.append(sub.lowercased()); sub.removeAll(keepingCapacity: true) }
      word.unicodeScalars.append(s); sub.unicodeScalars.append(s); prevLower = isLo; prevUpper = isUp
    }
    flushWord(); return tokens
  }

  static func matchesAgentPattern(bundleId: String, appName: String, patterns: [String]) -> Bool {
    let bLow = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), nLow = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !bLow.isEmpty || !nLow.isEmpty else { return false }
    let bToks = Set(splitIdentifierTokens(bundleId)), nList = splitIdentifierTokens(appName), nToks = Set(nList)
    let compactName = String(nLow.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    for raw in patterns {
      let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); guard !p.isEmpty else { continue }
      if bLow == p || nLow == p { return true }
      if p.contains(".") { if bLow == p || bLow.hasPrefix(p + ".") { return true }; continue }
      if p.contains(" ") {
        let pToks = splitIdentifierTokens(p)
        if !pToks.isEmpty && nList.count >= pToks.count && (0...(nList.count - pToks.count)).contains(where: { Array(nList[$0..<($0 + pToks.count)]) == pToks }) { return true }
        continue
      }
      if bToks.contains(p) || nToks.contains(p) || (!compactName.isEmpty && compactName == p) { return true }
    }
    return false
  }

  /// Pre-lowercased boundary-safe agent discovery (`PERF-005` + `BUG-055`).
  func discoverAllAgents(runningApps: [RunningApp]) -> [DiscoveredAgent] {
    let cfg = cachedCompiledConfig(), installed = indexedInstalledApps()
    let extraCli = cfg.patterns.compactMap { $0.pat.cliCommand } + cfg.customs.compactMap { $0.custom.cliCommand }
    let cliBins = cachedCliBinaries(extraTargets: extraCli)
    var discovered: [DiscoveredAgent] = [], seen = Set<String>()
    for (pat, matchLower) in cfg.patterns {
      let id = "agent-\(pat.id)"; guard !seen.contains(id) else { continue }
      let rHit = runningApps.first { Self.matchesAgentPattern(bundleId: $0.bundleId, appName: $0.name, patterns: matchLower) }
      let iHit = installed.first { Self.matchesAgentPattern(bundleId: $0.app.bundleId, appName: $0.app.name, patterns: matchLower) }?.app
      let cliHit = pat.cliCommand.flatMap { cliBins.contains($0) ? $0 : nil } ?? matchLower.first { !$0.contains(".") && cliBins.contains($0) }
      guard rHit != nil || iHit != nil || cliHit != nil else { continue }
      seen.insert(id)
      discovered.append(DiscoveredAgent(id: id, name: rHit?.name ?? iHit?.name ?? pat.name, bundleId: rHit?.bundleId ?? iHit?.bundleId ?? "local.cli.\(pat.id)",
                                        appPath: rHit?.appPath ?? iHit?.appPath, modeLabel: pat.modeLabel, cwd: pat.defaultCwd ?? fallbackProjectRoot,
                                        cliCommand: cliHit ?? pat.cliCommand, source: (rHit != nil || iHit != nil) ? "builtin-app" : "cli-dir", running: rHit != nil))
    }
    for (c, nameLower) in cfg.customs where seen.insert(c.id).inserted {
      let rHit = runningApps.first { $0.bundleId.lowercased() == c.bundleId.lowercased() || $0.name.lowercased() == nameLower }
      discovered.append(DiscoveredAgent(id: c.id, name: c.name, bundleId: rHit?.bundleId ?? c.bundleId, appPath: rHit?.appPath ?? c.appPath,
                                        modeLabel: c.modeLabel ?? "自定义 Agent", cwd: c.cwd ?? fallbackProjectRoot, cliCommand: c.cliCommand, source: "custom", running: rHit != nil))
    }
    return discovered
  }

  private func cachedCompiledConfig() -> CompiledConfig {
    let mtime = (try? FileManager.default.attributesOfItem(atPath: agentsConfigPath)[.modificationDate]) as? Date
    if let c = cacheLock.withLock({ agentsConfigCache }), c.mtime == mtime { return c.compiled }
    let raw = loadAgentsConfig() ?? AgentsConfigFileDTO(patterns: [], customAgents: [])
    let compiled = CompiledConfig(patterns: raw.patterns.map { ($0, $0.bundleMatch.map { $0.lowercased() }) }, customs: raw.customAgents.map { ($0, $0.name.lowercased()) })
    cacheLock.withLock { agentsConfigCache = (mtime, compiled) }
    return compiled
  }

  private func cachedCliBinaries(extraTargets: [String] = []) -> Set<String> {
    if let c = cacheLock.withLock({ cliBinsCache }), Date().timeIntervalSince(c.at) < 300 { return c.bins }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    var targets: Set<String> = ["omp", "claude", "codex", "opencode", "zcode", "aider", "gemini", "goose", "ollama", "kimi"]
    for t in extraTargets where !t.isEmpty { targets.insert((t as NSString).lastPathComponent) }
    var dirs = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
      for p in pathEnv.split(separator: ":").map(String.init) where !p.isEmpty && !dirs.contains(p) { dirs.append(p) }
    }
    var found = Set<String>()
    for d in dirs {
      for f in (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? [] where targets.contains(f) { found.insert(f) }
    }
    cacheLock.withLock { cliBinsCache = (Date(), found) }
    return found
  }

  func listDownloads(limit: Int = 16) -> [DownloadFile] {
    let dirURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    let mtime = (try? FileManager.default.attributesOfItem(atPath: dirURL.path)[.modificationDate]) as? Date
    if let c = cacheLock.withLock({ downloadsCache }), c.mtime == mtime, c.limit == limit, Date().timeIntervalSince(c.at) < 30 { return c.files }
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    let urls = (try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
    let files = urls.compactMap { u -> DownloadFile? in
      guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
      let ext = u.pathExtension.lowercased()
      return DownloadFile(id: Data(u.path.utf8).base64EncodedString(), name: u.lastPathComponent, path: u.path, sizeBytes: v.fileSize ?? 0,
                          modifiedMs: (v.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0,
                          ext: ext.isEmpty ? "file" : ".\(ext)", isImage: imageExts.contains(ext), previewUrl: nil)
    }.sorted { $0.modifiedMs != $1.modifiedMs ? $0.modifiedMs > $1.modifiedMs : $0.name < $1.name }
    let capped = Array(files.prefix(max(0, limit)))
    cacheLock.withLock { downloadsCache = (mtime, Date(), limit, capped) }
    return capped
  }

  func getFinderSelectionPaths() -> [String] {
    let src = "tell application \"Finder\"\nset outList to {}\nrepeat with f in selection\nset end of outList to POSIX path of (f as alias)\nend repeat\nreturn outList\nend tell"
    var err: NSDictionary?, paths: [String] = []
    if let res = NSAppleScript(source: src)?.executeAndReturnError(&err), err == nil, res.numberOfItems > 0 {
      for i in 1...res.numberOfItems { if let p = res.atIndex(i)?.stringValue, !p.isEmpty { paths.append(p) } }
    }
    return paths
  }

  func copyFileToPasteboard(filePath: String, targetBundleId: String?, autoActivate: Bool) -> Bool {
    let url = URL(fileURLWithPath: filePath); guard FileManager.default.fileExists(atPath: url.path) else { return false }
    NSPasteboard.general.clearContents()
    let ok = NSPasteboard.general.writeObjects([url as NSURL])
    if autoActivate, let bid = targetBundleId, !bid.isEmpty { activateApp(bundleId: bid) }
    return ok
  }

  func activateApp(bundleId: String, pid: Int? = nil) {
    if let pid, pid > 0, let run = NSRunningApplication(processIdentifier: pid_t(pid)) { run.activate(options: []); return }
    if bundleId.lowercased().hasPrefix("unknown."), let parsed = pid_t(bundleId.dropFirst(8)), parsed > 0,
       let run = NSRunningApplication(processIdentifier: parsed) { run.activate(options: []); return }
    guard !bundleId.isEmpty else { return }
    if let run = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId }) { run.activate(options: []); return }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) { NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) }
  }
}

@MainActor
final class AgentRunner: ObservableObject {
  @Published var runningEntityIds: Set<String> = []

  /// Bounded rolling UTF-8 output buffer (1MB cap, `BUG-036`).
  final class RollingOutputBuffer: @unchecked Sendable {
    let maxBytes: Int; private var bytes = Data(); private var lastEmit = Date.distantPast; var isFinished = false
    init(maxBytes: Int = 1_048_576) { self.maxBytes = max(1, maxBytes) }
    func append(_ str: String, throttleSeconds: TimeInterval = 0.14) -> String? {
      let utf8 = Data(str.utf8)
      if utf8.count >= maxBytes { bytes = Data(utf8.suffix(maxBytes)) }
      else if !utf8.isEmpty {
        if bytes.count + utf8.count > maxBytes { bytes.removeFirst(bytes.count + utf8.count - maxBytes) }
        bytes.append(utf8)
      }
      guard !isFinished, Date().timeIntervalSince(lastEmit) > throttleSeconds else { return nil }
      lastEmit = Date(); return String(decoding: bytes, as: UTF8.self)
    }
    func snapshot() -> String { String(decoding: bytes, as: UTF8.self) }
  }

  private struct ActiveProcess {
    let runId: UUID; let process: Process; let cancelled = OSAllocatedUnfairLock<Bool>(initialState: false); var timeoutTask: Task<Void, Never>?
  }

  private var activeRuns: [String: ActiveProcess] = [:], fallbackRoot = AppPaths.projectRoot

  func resolveCliSpec(bundleId: String, cliCommand: String?, prompt: String, cwd: String) -> (bin: String, args: [String])? {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot
    let cmd = (cliCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if bundleId == BundleID.ompCLI || cmd == "omp" { return (resolveBinaryPath("omp"), ["-p", "--cwd", safeCwd, prompt]) }
    if bundleId == BundleID.claude || cmd == "claude" { return (resolveBinaryPath("claude"), ["-p", prompt]) }
    if bundleId == BundleID.codexCLI || cmd == "codex" { return (resolveBinaryPath("codex"), ["exec", prompt]) }
    return cmd.isEmpty ? nil : (resolveBinaryPath(cmd), [prompt])
  }

  private func resolveBinaryPath(_ name: String) -> String {
    if name.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: name) { return name }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    for p in ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] where FileManager.default.isExecutableFile(atPath: "\(p)/\(name)") { return "\(p)/\(name)" }
    return name
  }

  private nonisolated static func closePipes(_ out: Pipe, _ err: Pipe) {
    out.fileHandleForReading.readabilityHandler = nil; err.fileHandleForReading.readabilityHandler = nil
    for fh in [out.fileHandleForReading, out.fileHandleForWriting, err.fileHandleForReading, err.fileHandleForWriting] { try? fh.close() }
  }

  func runPrompt(entityId: String, bundleId: String, cliCommand: String?, prompt: String, cwd: String,
                 onChunk: @escaping (String) -> Void, onDone: @escaping (String, Bool, Bool) -> Void) -> Bool {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot
    guard let spec = resolveCliSpec(bundleId: bundleId, cliCommand: cliCommand, prompt: prompt, cwd: safeCwd) else { return false }
    if activeRuns[entityId] != nil { cancel(entityId: entityId) }

    let runId = UUID(), proc = Process(), outPipe = Pipe(), errPipe = Pipe()
    proc.executableURL = URL(fileURLWithPath: spec.bin); proc.arguments = spec.args; proc.currentDirectoryURL = URL(fileURLWithPath: safeCwd)
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
    env["NO_COLOR"] = "1"; env["TERM"] = "dumb"
    proc.environment = env; proc.standardOutput = outPipe; proc.standardError = errPipe

    var active = ActiveProcess(runId: runId, process: proc, timeoutTask: nil)
    let cancelled = active.cancelled
    active.timeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 180_000_000_000)
      if !Task.isCancelled, let self, self.activeRuns[entityId]?.runId == runId { self.cancel(entityId: entityId) }
    }
    activeRuns[entityId] = active; runningEntityIds = Set(activeRuns.keys)

    let ioQueue = DispatchQueue(label: "macstage.agentrunner.io.\(runId.uuidString)"), box = RollingOutputBuffer()
    let ingest: (Data) -> Void = { data in
      guard !data.isEmpty, let emitted = box.append(Self.stripANSI(String(decoding: data, as: UTF8.self))) else { return }
      Task { @MainActor in onChunk(emitted.trimmingCharacters(in: .newlines)) }
    }
    for fh in [outPipe.fileHandleForReading, errPipe.fileHandleForReading] {
      fh.readabilityHandler = { h in
        let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil; try? h.close(); return }; ioQueue.async { ingest(d) }
      }
    }
    proc.terminationHandler = { [weak self] finished in
      outPipe.fileHandleForReading.readabilityHandler = nil; errPipe.fileHandleForReading.readabilityHandler = nil
      ioQueue.async {
        if let r = try? outPipe.fileHandleForReading.readToEnd(), !r.isEmpty { ingest(r) }
        if let r = try? errPipe.fileHandleForReading.readToEnd(), !r.isEmpty { ingest(r) }
        Self.closePipes(outPipe, errPipe); box.isFinished = true
        let trimmed = box.snapshot().trimmingCharacters(in: .whitespacesAndNewlines), wasCancelled = cancelled.withLock { $0 }, status = finished.terminationStatus
        Task { @MainActor [weak self] in
          if let self, let cur = self.activeRuns[entityId], cur.runId == runId {
            cur.timeoutTask?.cancel(); self.activeRuns.removeValue(forKey: entityId); self.runningEntityIds = Set(self.activeRuns.keys)
          }
          if wasCancelled { onDone(trimmed.isEmpty ? "[已中断本次执行]" : "\(trimmed)\n\n[已中断本次执行]", false, true) }
          else if status == 0 { onDone(trimmed.isEmpty ? "（已完成执行，无文本输出）" : trimmed, true, false) }
          else { onDone(trimmed.isEmpty ? "命令退出码 \(status)" : trimmed, false, false) }
        }
      }
    }
    do {
      try proc.run(); try? outPipe.fileHandleForWriting.close(); try? errPipe.fileHandleForWriting.close(); return true
    } catch {
      Self.closePipes(outPipe, errPipe); active.timeoutTask?.cancel()
      if activeRuns[entityId]?.runId == runId { activeRuns.removeValue(forKey: entityId); runningEntityIds = Set(activeRuns.keys) }
      return false
    }
  }

  func cancel(entityId: String) {
    guard let run = activeRuns[entityId] else { return }
    run.cancelled.withLock { $0 = true }; run.timeoutTask?.cancel()
    if run.process.isRunning { run.process.terminate() }
  }

  /// Zero-regex O(N) byte-level ANSI CSI/OSC escape and CR stripper (`PERF-016`).
  nonisolated static func stripANSI(_ s: String) -> String {
    let u = Array(s.utf8); var out: [UInt8] = []; out.reserveCapacity(u.count); var i = 0; let n = u.count
    while i < n {
      let b = u[i]
      if b == 0x0D { i += 1; continue }
      if b == 0x1B {
        if i + 1 < n {
          let nx = u[i + 1]
          if nx == 0x5B { i += 2; while i < n && !(u[i] >= 0x40 && u[i] <= 0x7E) { i += 1 }; if i < n { i += 1 }; continue }
          if nx == 0x5D {
            i += 2
            while i < n { if u[i] == 0x07 { i += 1; break }; if u[i] == 0x1B && i + 1 < n && u[i + 1] == 0x5C { i += 2; break }; i += 1 }
            continue
          }
          if nx >= 0x40 && nx <= 0x5F { i += 2; continue }
        }
        i += 1; continue
      }
      out.append(b); i += 1
    }
    return String(decoding: out, as: UTF8.self)
  }
}
