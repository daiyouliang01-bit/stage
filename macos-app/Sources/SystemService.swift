import Cocoa
import os
struct AgentConfigPatternDTO: Codable { let id, name, modeLabel: String; let bundleMatch: [String]; let cliCommand, defaultCwd: String? }
struct CustomAgentConfigDTO: Codable { let id, name, bundleId: String; let appPath, modeLabel, cwd, cliCommand: String? }
struct AgentsConfigFileDTO: Codable { var patterns: [AgentConfigPatternDTO]; var customAgents: [CustomAgentConfigDTO] }
final class SystemService {
  private struct TokenizedApp { let bLow, nLow, compact: String; let bToks, nToks: Set<String>; let nList: [String] }
  private struct IndexedApp { let app: InstalledApp; let tok: TokenizedApp }
  private struct CompiledConfig { let patterns: [(pat: AgentConfigPatternDTO, compiled: [(raw: String, tokens: [String])])]; let customs: [(custom: CustomAgentConfigDTO, nameLower: String)] }
  private let excludedBundleIds: Set<String> = [BundleID.macStage], imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"], agentsConfigPath: String, fallbackProjectRoot = AppPaths.projectRoot, cacheLock = NSLock()
  private var installedCache: [IndexedApp]?, cliBinsCache: (at: Date, bins: Set<String>)?, agentsConfigCache: (mtime: Date?, compiled: CompiledConfig)?, downloadsCache: (mtime: Date?, at: Date, limit: Int, files: [DownloadFile])?
  init(agentsConfigPath: String) { self.agentsConfigPath = agentsConfigPath }
  private static func isExcludedBundle(_ bid: String, extra: Set<String> = [BundleID.macStage]) -> Bool { extra.contains(bid) || isTransientSystemOverlayBundleId(bid) }
  private static func tokenize(_ bid: String, _ name: String) -> TokenizedApp { let b = bid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), nl = splitIdentifierTokens(name); return TokenizedApp(bLow: b, nLow: n, compact: String(n.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }), bToks: Set(splitIdentifierTokens(bid)), nToks: Set(nl), nList: nl) }
  private static func parseWindowSnapshot(_ s: CGWindowSnapshot, pid: Int, minW: Double, minH: Double, trim: Bool = false, bundleId: String = "", isOnscreen: Bool, hasMainSibling: Bool = false) -> AppWindowInfo? {
    let x = Double(s.bounds.origin.x), y = Double(s.bounds.origin.y), ww = Double(s.bounds.size.width), hh = Double(s.bounds.size.height)
    guard x.isFinite, y.isFinite, ww.isFinite, hh.isFinite, ww >= minW, hh >= minH else { return nil }
    let trimmed = s.title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard preAXClassify(layer: s.layer, alpha: s.alpha, sharingState: s.sharingState, bounds: s.bounds, title: s.title, ownerName: s.ownerName, bundleId: bundleId, isOwnApp: false, isRegularApp: true, isOnscreen: isOnscreen, hasMainSibling: hasMainSibling) == .needsAXOrMain, !(hasMainSibling && trimmed.isEmpty) else { return nil }
    return AppWindowInfo(windowId: Int(s.wid), title: trim ? trimmed : s.title, bounds: WindowBounds(x: x, y: y, width: ww, height: hh), pid: pid)
  }
  private static func extractWindowSnapshots(pid: Int32, on: [Int32: [CGWindowSnapshot]], off: [Int32: [CGWindowSnapshot]], minW: Double, minH: Double, bundleId: String = "") -> [AppWindowInfo] {
    let onRaw = on[pid] ?? [], hasTitledMain = onRaw.contains { s in parseWindowSnapshot(s, pid: Int(pid), minW: minW, minH: minH, trim: true, bundleId: bundleId, isOnscreen: true, hasMainSibling: false).map { !$0.title.isEmpty && !isMediaPreviewTitle($0.title, bundleId: bundleId, ownerName: s.ownerName) } ?? false }
    var items = onRaw.compactMap { parseWindowSnapshot($0, pid: Int(pid), minW: minW, minH: minH, bundleId: bundleId, isOnscreen: true, hasMainSibling: hasTitledMain) }
    if items.isEmpty, let best = (off[pid] ?? []).compactMap({ parseWindowSnapshot($0, pid: Int(pid), minW: minW, minH: minH, trim: true, bundleId: bundleId, isOnscreen: false, hasMainSibling: false) }).max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }) { items.append(best) }
    return items
  }
  private static func extractWindows(pid: Int32, on: [Int32: [[String: Any]]], off: [Int32: [[String: Any]]], minW: Double, minH: Double, bundleId: String = "") -> [AppWindowInfo] {
    let onRaw = on[pid] ?? [], hasTitledMain = onRaw.contains { w in parseCGWindowInfo(w, pid: Int(pid), minW: minW, minH: minH, trim: true, bundleId: bundleId, isOnscreen: true, hasMainSibling: false).map { !$0.title.isEmpty && !isMediaPreviewTitle($0.title, bundleId: bundleId, ownerName: (w[kCGWindowOwnerName as String] as? String) ?? "") } ?? false }
    var items = onRaw.compactMap { parseCGWindowInfo($0, pid: Int(pid), minW: minW, minH: minH, bundleId: bundleId, isOnscreen: true, hasMainSibling: hasTitledMain) }
    if items.isEmpty, let best = (off[pid] ?? []).compactMap({ parseCGWindowInfo($0, pid: Int(pid), minW: minW, minH: minH, trim: true, bundleId: bundleId, isOnscreen: false, hasMainSibling: false) }).max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) }) { items.append(best) }; return items
  }
  private static func makeApp(pid: Int32, name: String, bid: String, path: String, active: Bool, items: [AppWindowInfo], proc: String?) -> RunningApp { let p = items.first; return RunningApp(pid: Int(pid), name: name, bundleId: bid, appPath: path, isActive: active, windowCount: items.count, primaryWindowId: p?.windowId, windowTitle: p?.title ?? "", bounds: p?.bounds, windows: items, processName: proc) }
  func listRunningApps() -> [RunningApp] {
    var on: [Int32: [CGWindowSnapshot]] = [:], off: [Int32: [CGWindowSnapshot]] = [:], raw: [RunningApp] = [], seen = Set<Int32>(), ghost: [String: NSRunningApplication] = [:]
    for s in CGWindowSnapshot.captureAll(layerZeroOnly: true) where s.pid > 0 {
      if s.isOnscreen { on[s.pid, default: []].append(s) } else { off[s.pid, default: []].append(s) }
    }
    let minW = Double(StageLayout.minManageableWindowWidth), minH = Double(StageLayout.minManageableWindowHeight)
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
      let pid = app.processIdentifier, proc = app.executableURL?.lastPathComponent, name = app.localizedName ?? proc ?? "Unknown"
      if pid <= 0 { if let n = app.localizedName, !n.isEmpty { ghost[n] = app }; if let p = proc, !p.isEmpty { ghost[p] = app }; if let bid = app.bundleIdentifier, !bid.isEmpty, !Self.isExcludedBundle(bid, extra: excludedBundleIds) { raw.append(Self.makeApp(pid: pid, name: name, bid: bid, path: app.bundleURL?.path ?? "", active: app.isActive, items: [], proc: proc)) }; continue }
      let bid = app.bundleIdentifier ?? "unknown.\(pid)"; seen.insert(pid); guard !Self.isExcludedBundle(bid, extra: excludedBundleIds) else { continue }
      raw.append(Self.makeApp(pid: pid, name: name, bid: bid, path: app.bundleURL?.path ?? "", active: app.isActive, items: Self.extractWindowSnapshots(pid: pid, on: on, off: off, minW: minW, minH: minH, bundleId: bid), proc: proc))
    }
    raw += Set(on.keys).union(off.keys).subtracting(seen).filter { $0 > 0 }.sorted().compactMap { pid in
      let owner = (on[pid]?.first ?? off[pid]?.first)?.ownerName ?? ""
      guard let a = NSRunningApplication(processIdentifier: pid) ?? (!owner.isEmpty ? ghost[owner] : nil), a.activationPolicy == .regular else { return nil }
      let proc = a.executableURL?.lastPathComponent, bid = a.bundleIdentifier ?? "unknown.\(pid)"
      guard !Self.isExcludedBundle(bid, extra: excludedBundleIds) else { return nil }
      let items = Self.extractWindowSnapshots(pid: pid, on: on, off: off, minW: minW, minH: minH, bundleId: bid); guard !items.isEmpty else { return nil }
      return Self.makeApp(pid: pid, name: a.localizedName ?? (!owner.isEmpty ? owner : (proc ?? "Unknown")), bid: bid, path: a.bundleURL?.path ?? "", active: a.isActive, items: items, proc: proc)
    }
    return Self.mergeRunningAppInstances(raw)
  }
  static func recoverOrphanedWindowApps(seenPids: Set<Int32>, onScreen: [Int32: [[String: Any]]], offScreen: [Int32: [[String: Any]]], minW: Double = Double(StageLayout.minManageableWindowWidth), minH: Double = Double(StageLayout.minManageableWindowHeight), excludedBundleIds: Set<String> = [BundleID.macStage], lookupRegularApp: (Int32, String) -> (bundleId: String, name: String, appPath: String, processName: String?, isActive: Bool)?) -> [RunningApp] {
    Set(onScreen.keys).union(offScreen.keys).subtracting(seenPids).filter { $0 > 0 }.sorted().compactMap { pid in
      let owner = (((onScreen[pid]?.first ?? offScreen[pid]?.first)?[kCGWindowOwnerName as String]) as? String) ?? ""
      guard let info = lookupRegularApp(pid, owner), !isExcludedBundle(info.bundleId, extra: excludedBundleIds) else { return nil }
      let items = extractWindows(pid: pid, on: onScreen, off: offScreen, minW: minW, minH: minH, bundleId: info.bundleId); guard !items.isEmpty else { return nil }
      return makeApp(pid: pid, name: info.name, bid: info.bundleId, path: info.appPath, active: info.isActive, items: items, proc: info.processName)
    }
  }
  static func mergeRunningAppInstances(_ raw: [RunningApp]) -> [RunningApp] {
    EntityMerger.groupRunningApps(raw, excludingOverlays: false).sorted { a, b in a.isActive != b.isActive ? a.isActive : ((a.windowCount > 0) != (b.windowCount > 0) ? a.windowCount > 0 : (a.name != b.name ? a.name < b.name : (a.bundleId != b.bundleId ? a.bundleId < b.bundleId : a.pid < b.pid))) }
  }
  static func parseCGWindowInfo(_ w: [String: Any], pid: Int? = nil, minW: Double = Double(StageLayout.minManageableWindowWidth), minH: Double = Double(StageLayout.minManageableWindowHeight), trim: Bool = false, bundleId: String = "", isOnscreen: Bool? = nil, hasMainSibling: Bool = false) -> AppWindowInfo? {
    let alpha = (w[kCGWindowAlpha as String] as? Double) ?? (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0, layer = (w[kCGWindowLayer as String] as? Int) ?? (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
    let sharing = (w[kCGWindowSharingState as String] as? Int) ?? (w[kCGWindowSharingState as String] as? NSNumber)?.intValue ?? 1, onscreen = isOnscreen ?? (w[kCGWindowIsOnscreen as String] as? Bool) ?? (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? true
    guard let wid = (w[kCGWindowNumber as String] as? UInt32) ?? (w[kCGWindowNumber as String] as? Int).flatMap({ $0 > 0 ? UInt32($0) : nil }), let b = w[kCGWindowBounds as String] as? [String: Any] else { return nil }
    let d: (String) -> Double = { (b[$0] as? Double) ?? (b[$0] as? NSNumber)?.doubleValue ?? 0 }, (x, y, ww, hh) = (d("X"), d("Y"), d("Width"), d("Height"))
    guard x.isFinite, y.isFinite, ww.isFinite, hh.isFinite, ww >= minW, hh >= minH else { return nil }
    let raw = (w[kCGWindowName as String] as? String) ?? "", owner = (w[kCGWindowOwnerName as String] as? String) ?? "", trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard preAXClassify(layer: layer, alpha: alpha, sharingState: sharing, bounds: CGRect(x: x, y: y, width: ww, height: hh), title: raw, ownerName: owner, bundleId: bundleId, isOwnApp: false, isRegularApp: true, isOnscreen: onscreen, hasMainSibling: hasMainSibling) == .needsAXOrMain, !(hasMainSibling && trimmed.isEmpty) else { return nil }
    return AppWindowInfo(windowId: Int(wid), title: trim ? trimmed : raw, bounds: WindowBounds(x: x, y: y, width: ww, height: hh), pid: pid)
  }
  static func discoverAppBundles(in roots: [String], excludedBundleIds: Set<String> = [BundleID.macStage]) -> [InstalledApp] {
    let fm = FileManager.default, exLow = Set(excludedBundleIds.map { $0.lowercased() }); var items: [InstalledApp] = [], seen = Set<String>()
    func scan(_ dir: String, _ depth: Int) {
      for e in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !e.hasPrefix(".") {
        let full = (dir as NSString).appendingPathComponent(e)
        if e.hasSuffix(".app") { guard seen.insert(full).inserted else { continue }; let b = Bundle(path: full), bid = b?.bundleIdentifier ?? e; if !exLow.contains(bid.lowercased()) { items.append(InstalledApp(name: (b?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? (b?.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? (e as NSString).deletingPathExtension, bundleId: bid, appPath: full)) } }
        else if depth == 0 { var d: ObjCBool = false; if fm.fileExists(atPath: full, isDirectory: &d), d.boolValue { scan(full, 1) } }
      }
    }
    roots.forEach { scan($0, 0) }; return items.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
  }
  private func indexedInstalledApps(forceRefresh: Bool = false) -> [IndexedApp] { if !forceRefresh, let c = cacheLock.withLock({ installedCache }) { return c }; let idx = Self.discoverAppBundles(in: ["/Applications", "/System/Applications", "/System/Applications/Utilities", "\(FileManager.default.homeDirectoryForCurrentUser.path)/Applications"], excludedBundleIds: excludedBundleIds).map { IndexedApp(app: $0, tok: Self.tokenize($0.bundleId, $0.name)) }; cacheLock.withLock { installedCache = idx }; return idx }
  func listInstalledApps(forceRefresh: Bool = false) -> [InstalledApp] { indexedInstalledApps(forceRefresh: forceRefresh).map(\.app) }
  func registerCustomAgent(name: String, bundleId: String, appPath: String, cliCommand: String, modeLabel: String, cwd: String) {
    guard var cfg = FileManager.default.contents(atPath: agentsConfigPath).flatMap({ try? JSONDecoder().decode(AgentsConfigFileDTO.self, from: $0) }) ?? (FileManager.default.fileExists(atPath: agentsConfigPath) ? nil : AgentsConfigFileDTO(patterns: [], customAgents: [])) else { return }
    let slug = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-"), id = "custom-\(slug.isEmpty ? "agent" : slug)-\(Int(Date().timeIntervalSince1970) % 10000)", t: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    let (bid, ap, ml, cw, cc) = (t(bundleId), t(appPath), t(modeLabel), t(cwd), t(cliCommand))
    cfg.customAgents.append(CustomAgentConfigDTO(id: id, name: t(name), bundleId: bid.isEmpty ? "local.custom.\(id)" : bid, appPath: ap.isEmpty ? nil : ap, modeLabel: ml.isEmpty ? "自定义 Agent" : ml, cwd: cw.isEmpty ? fallbackProjectRoot : cw, cliCommand: cc.isEmpty ? nil : cc))
    if let d = try? JSONEncoder().encode(cfg) { try? d.write(to: URL(fileURLWithPath: agentsConfigPath), options: .atomic); cacheLock.withLock { agentsConfigCache = nil } }
  }
  static func splitIdentifierTokens(_ text: String) -> [String] {
    var toks: [String] = [], word = "", sub = "", prevLo = false, prevUp = false; let sc = Array(text.unicodeScalars)
    func flush() { let w = word.lowercased(); if !w.isEmpty { toks.append(w) }; if !sub.isEmpty && sub.lowercased() != w { toks.append(sub.lowercased()) }; (word, sub, prevLo, prevUp) = ("", "", false, false) }
    for i in sc.indices {
      let s = sc[i]; guard CharacterSet.letters.contains(s) || CharacterSet.decimalDigits.contains(s) else { flush(); continue }
      let up = CharacterSet.uppercaseLetters.contains(s), lo = CharacterSet.lowercaseLetters.contains(s), nextLo = (i + 1 < sc.count) && CharacterSet.lowercaseLetters.contains(sc[i + 1])
      if up && (prevLo || (prevUp && nextLo)), !sub.isEmpty { toks.append(sub.lowercased()); sub = "" }; word.unicodeScalars.append(s); sub.unicodeScalars.append(s); (prevLo, prevUp) = (lo, up)
    }
    flush(); return toks
  }
  private static func matchesCompiled(_ tok: TokenizedApp, _ patterns: [(raw: String, tokens: [String])]) -> Bool {
    guard !tok.bLow.isEmpty || !tok.nLow.isEmpty else { return false }
    for pat in patterns where !pat.raw.isEmpty {
      let p = pat.raw; if tok.bLow == p || tok.nLow == p { return true }
      if p.contains(".") { if tok.bLow == p || tok.bLow.hasPrefix(p + ".") { return true }; continue }
      if p.contains(" ") { let pt = pat.tokens; if !pt.isEmpty && tok.nList.count >= pt.count && (0...(tok.nList.count - pt.count)).contains(where: { Array(tok.nList[$0..<($0 + pt.count)]) == pt }) { return true }; continue }
      if tok.bToks.contains(p) || tok.nToks.contains(p) || (!tok.compact.isEmpty && tok.compact == p) { return true }
    }; return false
  }
  static func matchesAgentPattern(bundleId: String, appName: String, patterns: [String]) -> Bool { matchesCompiled(tokenize(bundleId, appName), patterns.map { let p = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return (p, p.contains(" ") ? splitIdentifierTokens(p) : []) }) }
  func discoverAllAgents(runningApps: [RunningApp]) -> [DiscoveredAgent] {
    let cfg = cachedCompiledConfig(), installed = indexedInstalledApps(), runTok = runningApps.map { (app: $0, tok: Self.tokenize($0.bundleId, $0.name)) }
    let cliBins = cachedCliBinaries(extraTargets: cfg.patterns.compactMap { $0.pat.cliCommand } + cfg.customs.compactMap { $0.custom.cliCommand }); var out: [DiscoveredAgent] = [], seen = Set<String>()
    for (pat, compiled) in cfg.patterns {
      let id = "agent-\(pat.id)"; guard !seen.contains(id) else { continue }
      let rHit = runTok.first { Self.matchesCompiled($0.tok, compiled) }?.app, iHit = installed.first { Self.matchesCompiled($0.tok, compiled) }?.app
      let cliHit = pat.cliCommand.flatMap { cliBins.contains($0) ? $0 : nil } ?? compiled.first { !$0.raw.contains(".") && cliBins.contains($0.raw) }?.raw
      guard rHit != nil || iHit != nil || cliHit != nil else { continue }; seen.insert(id)
      out.append(DiscoveredAgent(id: id, name: rHit?.name ?? iHit?.name ?? pat.name, bundleId: rHit?.bundleId ?? iHit?.bundleId ?? "local.cli.\(pat.id)", appPath: rHit?.appPath ?? iHit?.appPath, modeLabel: pat.modeLabel, cwd: pat.defaultCwd ?? fallbackProjectRoot, cliCommand: cliHit ?? pat.cliCommand, source: (rHit != nil || iHit != nil) ? "builtin-app" : "cli-dir", running: rHit != nil))
    }
    for (c, nameLower) in cfg.customs where seen.insert(c.id).inserted {
      let r = runningApps.first { $0.bundleId.lowercased() == c.bundleId.lowercased() || $0.name.lowercased() == nameLower }
      out.append(DiscoveredAgent(id: c.id, name: c.name, bundleId: r?.bundleId ?? c.bundleId, appPath: r?.appPath ?? c.appPath, modeLabel: c.modeLabel ?? "自定义 Agent", cwd: c.cwd ?? fallbackProjectRoot, cliCommand: c.cliCommand, source: "custom", running: r != nil))
    }; return out
  }
  private func cachedCompiledConfig() -> CompiledConfig {
    let mtime = (try? FileManager.default.attributesOfItem(atPath: agentsConfigPath)[.modificationDate]) as? Date
    if let c = cacheLock.withLock({ agentsConfigCache }), c.mtime == mtime { return c.compiled }
    let raw = FileManager.default.contents(atPath: agentsConfigPath).flatMap { try? JSONDecoder().decode(AgentsConfigFileDTO.self, from: $0) } ?? AgentsConfigFileDTO(patterns: [], customAgents: [])
    let compiled = CompiledConfig(patterns: raw.patterns.map { p in (p, p.bundleMatch.map { let s = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return (s, s.contains(" ") ? Self.splitIdentifierTokens(s) : []) }) }, customs: raw.customAgents.map { ($0, $0.name.lowercased()) })
    cacheLock.withLock { agentsConfigCache = (mtime, compiled) }; return compiled
  }
  private func cachedCliBinaries(extraTargets: [String] = []) -> Set<String> {
    if let c = cacheLock.withLock({ cliBinsCache }), Date().timeIntervalSince(c.at) < 300 { return c.bins }
    let targets = Set(["omp", "claude", "codex", "opencode", "zcode", "aider", "gemini", "goose", "ollama", "kimi"] + extraTargets.filter { !$0.isEmpty }.map { ($0 as NSString).lastPathComponent })
    let dirs = Set(["\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] + (ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init).filter { !$0.isEmpty } ?? []))
    let found = Set(dirs.flatMap { ((try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []).filter { targets.contains($0) } }); cacheLock.withLock { cliBinsCache = (Date(), found) }; return found
  }
  nonisolated static func isPathContainedInDirectory(_ candidatePath: String, rootPath: String) -> Bool { guard !candidatePath.isEmpty, !rootPath.isEmpty else { return false }; let r = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath().standardizedFileURL.path, c = URL(fileURLWithPath: candidatePath).resolvingSymlinksInPath().standardizedFileURL.path; return c == r || c.hasPrefix(r == "/" ? "/" : r + "/") }
  func listDownloads(limit: Int = 16) -> [DownloadFile] {
    let dirURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true), root = dirURL.path, mtime = (try? FileManager.default.attributesOfItem(atPath: root)[.modificationDate]) as? Date
    if let c = cacheLock.withLock({ downloadsCache }), c.mtime == mtime, c.limit == limit, Date().timeIntervalSince(c.at) < 30 { return c.files }
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
    let ranked = ((try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []).compactMap { u -> (URL, Double, Int)? in guard Self.isPathContainedInDirectory(u.path, rootPath: root), let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }; return (u, (v.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0, v.fileSize ?? 0) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.lastPathComponent < $1.0.lastPathComponent }
    let capped = ranked.prefix(max(0, limit)).map { it -> DownloadFile in let ext = it.0.pathExtension.lowercased(); return DownloadFile(id: Data(it.0.path.utf8).base64EncodedString(), name: it.0.lastPathComponent, path: it.0.path, sizeBytes: it.2, modifiedMs: it.1, ext: ext.isEmpty ? "file" : ".\(ext)", isImage: imageExts.contains(ext), previewUrl: nil) }
    cacheLock.withLock { downloadsCache = (mtime, Date(), limit, capped) }; return capped
  }
  func getFinderSelectionPaths() -> [String] { var err: NSDictionary?; guard let r = NSAppleScript(source: "tell application \"Finder\"\nset o to {}\nrepeat with f in selection\nset end of o to POSIX path of (f as alias)\nend repeat\nreturn o\nend tell")?.executeAndReturnError(&err), err == nil, r.numberOfItems > 0 else { return [] }; return (1...r.numberOfItems).compactMap { r.atIndex($0)?.stringValue }.filter { !$0.isEmpty } }
  func copyFileToPasteboard(filePath: String, targetBundleId: String?, autoActivate: Bool) -> Bool { let u = URL(fileURLWithPath: filePath); guard FileManager.default.fileExists(atPath: u.path) else { return false }; NSPasteboard.general.clearContents(); let ok = NSPasteboard.general.writeObjects([u as NSURL]); if autoActivate, let b = targetBundleId, !b.isEmpty { activateApp(bundleId: b) }; return ok }
  func activateApp(bundleId: String, pid: Int? = nil) {
    if let pid, pid > 0, let r = NSRunningApplication(processIdentifier: pid_t(pid)) { r.activate(options: []); return }
    if bundleId.lowercased().hasPrefix("unknown."), let p = pid_t(bundleId.dropFirst(8)), p > 0, let r = NSRunningApplication(processIdentifier: p) { r.activate(options: []); return }
    guard !bundleId.isEmpty else { return }; if let r = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId }) { r.activate(options: []); return }
    if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) { NSWorkspace.shared.openApplication(at: u, configuration: .init()) }
  }
}
@MainActor final class AgentRunner: ObservableObject {
  @Published var runningEntityIds: Set<String> = []
  final class RollingOutputBuffer: @unchecked Sendable {
    let maxBytes: Int; private var bytes = Data(), lastEmit = Date.distantPast; var isFinished = false; init(maxBytes: Int = 1_048_576) { self.maxBytes = max(1, maxBytes) }
    func append(_ str: String, throttleSeconds: TimeInterval = 0.14) -> String? {
      let u = Data(str.utf8); if u.count >= maxBytes { bytes = Data(u.suffix(maxBytes)) } else if !u.isEmpty { if bytes.count + u.count > maxBytes { bytes.removeFirst(bytes.count + u.count - maxBytes) }; bytes.append(u) }
      guard !isFinished, Date().timeIntervalSince(lastEmit) > throttleSeconds else { return nil }; lastEmit = Date(); return snapshot()
    }
    func snapshot() -> String { String(decoding: bytes, as: UTF8.self) }
  }
  private struct ActiveProcess { let runId: UUID; let process: Process; let cancelled = OSAllocatedUnfairLock<Bool>(initialState: false); var timeoutTask: Task<Void, Never>? }
  private var activeRuns: [String: ActiveProcess] = [:], fallbackRoot = AppPaths.projectRoot
  func resolveCliSpec(bundleId: String, cliCommand: String?, prompt: String, cwd: String) -> (bin: String, args: [String])? {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot, cmd = (cliCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), h = FileManager.default.homeDirectoryForCurrentUser.path
    let bin: (String) -> String = { n in (n.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: n)) ? n : (["\(h)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].map { "\($0)/\(n)" }.first(where: FileManager.default.isExecutableFile) ?? n) }
    if bundleId == BundleID.ompCLI || cmd == "omp" { return (bin("omp"), ["-p", "--cwd", safeCwd, prompt]) }; if bundleId == BundleID.claude || cmd == "claude" { return (bin("claude"), ["-p", prompt]) }
    return (bundleId == BundleID.codexCLI || cmd == "codex") ? (bin("codex"), ["exec", prompt]) : (cmd.isEmpty ? nil : (bin(cmd), [prompt]))
  }
  private nonisolated static func closePipes(_ o: Pipe, _ e: Pipe) { [o.fileHandleForReading, e.fileHandleForReading].forEach { $0.readabilityHandler = nil }; [o.fileHandleForReading, o.fileHandleForWriting, e.fileHandleForReading, e.fileHandleForWriting].forEach { try? $0.close() } }
  func cancel(entityId: String) { guard let r = activeRuns[entityId] else { return }; r.cancelled.withLock { $0 = true }; r.timeoutTask?.cancel(); if r.process.isRunning { r.process.terminate() } }
  func runPrompt(entityId: String, bundleId: String, cliCommand: String?, prompt: String, cwd: String, onChunk: @escaping (String) -> Void, onDone: @escaping (String, Bool, Bool) -> Void) -> Bool {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot; guard let spec = resolveCliSpec(bundleId: bundleId, cliCommand: cliCommand, prompt: prompt, cwd: safeCwd) else { return false }
    if activeRuns[entityId] != nil { cancel(entityId: entityId) }
    let runId = UUID(), proc = Process(), outPipe = Pipe(), errPipe = Pipe(); var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"; env["NO_COLOR"] = "1"; env["TERM"] = "dumb"
    proc.executableURL = URL(fileURLWithPath: spec.bin); proc.arguments = spec.args; proc.currentDirectoryURL = URL(fileURLWithPath: safeCwd); proc.environment = env; proc.standardOutput = outPipe; proc.standardError = errPipe
    var active = ActiveProcess(runId: runId, process: proc, timeoutTask: nil); let cancelled = active.cancelled
    active.timeoutTask = Task { [weak self] in try? await Task.sleep(nanoseconds: 180_000_000_000); if !Task.isCancelled, let self, self.activeRuns[entityId]?.runId == runId { self.cancel(entityId: entityId) } }
    activeRuns[entityId] = active; runningEntityIds = Set(activeRuns.keys); let ioQ = DispatchQueue(label: "macstage.agentrunner.io.\(runId.uuidString)"), box = RollingOutputBuffer()
    let ingest: (Data) -> Void = { d in guard !d.isEmpty, let s = box.append(Self.stripANSI(String(decoding: d, as: UTF8.self))) else { return }; Task { @MainActor in onChunk(s.trimmingCharacters(in: .newlines)) } }
    [outPipe.fileHandleForReading, errPipe.fileHandleForReading].forEach { $0.readabilityHandler = { h in let d = h.availableData; if d.isEmpty { h.readabilityHandler = nil; try? h.close(); return }; ioQ.async { ingest(d) } } }
    proc.terminationHandler = { [weak self] fin in
      [outPipe.fileHandleForReading, errPipe.fileHandleForReading].forEach { $0.readabilityHandler = nil }
      ioQ.async {
        [outPipe, errPipe].forEach { if let r = try? $0.fileHandleForReading.readToEnd(), !r.isEmpty { ingest(r) } }
        Self.closePipes(outPipe, errPipe); box.isFinished = true; let txt = box.snapshot().trimmingCharacters(in: .whitespacesAndNewlines), wasCan = cancelled.withLock { $0 }, st = fin.terminationStatus
        Task { @MainActor [weak self] in
          if let self, let cur = self.activeRuns[entityId], cur.runId == runId { cur.timeoutTask?.cancel(); self.activeRuns.removeValue(forKey: entityId); self.runningEntityIds = Set(self.activeRuns.keys) }
          onDone(wasCan ? (txt.isEmpty ? "[已中断本次执行]" : "\(txt)\n\n[已中断本次执行]") : (st == 0 ? (txt.isEmpty ? "（已完成执行，无文本输出）" : txt) : (txt.isEmpty ? "命令退出码 \(st)" : txt)), !wasCan && st == 0, wasCan)
        }
      }
    }
    do { try proc.run(); try? outPipe.fileHandleForWriting.close(); try? errPipe.fileHandleForWriting.close(); return true } catch { Self.closePipes(outPipe, errPipe); active.timeoutTask?.cancel(); if activeRuns[entityId]?.runId == runId { activeRuns.removeValue(forKey: entityId); runningEntityIds = Set(activeRuns.keys) }; return false }
  }
  nonisolated static func stripANSI(_ s: String) -> String {
    let u = Array(s.utf8); var out: [UInt8] = []; out.reserveCapacity(u.count); var i = 0, n = u.count
    while i < n {
      let b = u[i]; if b == 0x0D { i += 1; continue }
      if b == 0x1B {
        if i + 1 < n, u[i + 1] == 0x5B { i += 2; while i < n && !(0x40...0x7E).contains(u[i]) { i += 1 }; i += (i < n ? 1 : 0); continue }
        if i + 1 < n, u[i + 1] == 0x5D { i += 2; while i < n { if u[i] == 0x07 { i += 1; break }; if u[i] == 0x1B && i + 1 < n && u[i + 1] == 0x5C { i += 2; break }; i += 1 }; continue }
        i += (i + 1 < n && (0x40...0x5F).contains(u[i + 1])) ? 2 : 1; continue
      }
      out.append(b); i += 1
    }; return String(decoding: out, as: UTF8.self)
  }
}
