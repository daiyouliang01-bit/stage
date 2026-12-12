import Cocoa
import Darwin
import os

struct AgentConfigPatternDTO: Codable { let id, name, modeLabel: String; let bundleMatch: [String]; let cliCommand, defaultCwd: String? }
struct CustomAgentConfigDTO: Codable { let id, name, bundleId: String; let appPath, modeLabel, cwd, cliCommand: String? }
struct AgentsConfigFileDTO: Codable { var patterns: [AgentConfigPatternDTO]; var customAgents: [CustomAgentConfigDTO] }

private enum ProcessGroupSpawner {
  struct SpawnResult { let pid: pid_t; let outReadFD: Int32; let errReadFD: Int32 }

  static func spawn(executable: String, arguments: [String], cwd: String?, environment: [String: String]) -> SpawnResult? {
    var outFDs: [Int32] = [-1, -1]
    var errFDs: [Int32] = [-1, -1]
    guard Darwin.pipe(&outFDs) == 0 else { return nil }
    guard Darwin.pipe(&errFDs) == 0 else { close(outFDs[0]); close(outFDs[1]); return nil }
    let devNull = Darwin.open("/dev/null", O_RDONLY)
    guard devNull >= 0 else {
      close(outFDs[0]); close(outFDs[1]); close(errFDs[0]); close(errFDs[1]); return nil
    }
    defer { close(devNull) }

    func setNonBlockCloexec(_ fd: Int32) -> Bool {
      let fl = fcntl(fd, F_GETFL, 0)
      guard fl >= 0, fcntl(fd, F_SETFL, fl | O_NONBLOCK) == 0 else { return false }
      return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
    }
    guard setNonBlockCloexec(outFDs[0]), setNonBlockCloexec(errFDs[0]) else {
      close(outFDs[0]); close(outFDs[1]); close(errFDs[0]); close(errFDs[1]); return nil
    }

    var fa: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&fa) == 0 else {
      close(outFDs[0]); close(outFDs[1]); close(errFDs[0]); close(errFDs[1]); return nil
    }
    defer { posix_spawn_file_actions_destroy(&fa) }
    posix_spawn_file_actions_adddup2(&fa, devNull, STDIN_FILENO)
    posix_spawn_file_actions_adddup2(&fa, outFDs[1], STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&fa, errFDs[1], STDERR_FILENO)
    posix_spawn_file_actions_addclose(&fa, outFDs[0])
    posix_spawn_file_actions_addclose(&fa, outFDs[1])
    posix_spawn_file_actions_addclose(&fa, errFDs[0])
    posix_spawn_file_actions_addclose(&fa, errFDs[1])
    if let cwd, !cwd.isEmpty {
      // Xcode 16's SDK has only the _np spelling, even inside #available.
      #if compiler(>=6.2)
      if #available(macOS 26.0, *) {
        _ = posix_spawn_file_actions_addchdir(&fa, cwd)
      } else {
        _ = posix_spawn_file_actions_addchdir_np(&fa, cwd)
      }
      #else
      _ = posix_spawn_file_actions_addchdir_np(&fa, cwd)
      #endif
    }

    var attr: posix_spawnattr_t?
    guard posix_spawnattr_init(&attr) == 0 else {
      close(outFDs[0]); close(outFDs[1]); close(errFDs[0]); close(errFDs[1]); return nil
    }
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attr, 0)

    let argvStrings = [executable] + arguments
    let envStrings = environment.map { "\($0.key)=\($0.value)" }
    var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
    var cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
    defer {
      for p in cArgs { free(p) }
      for p in cEnv { free(p) }
    }

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, executable, &fa, &attr, &cArgs, &cEnv)
    close(outFDs[1]); close(errFDs[1])
    guard rc == 0, pid > 0 else {
      close(outFDs[0]); close(errFDs[0])
      return nil
    }
    return SpawnResult(pid: pid, outReadFD: outFDs[0], errReadFD: errFDs[0])
  }

  static func runSyncCapture(executable: String, arguments: [String], timeoutSeconds: TimeInterval, maxOutputBytes: Int = 65_536) -> String? {
    guard let spawned = spawn(executable: executable, arguments: arguments, cwd: nil, environment: ProcessInfo.processInfo.environment) else { return nil }
    let pid = spawned.pid
    let outFD = spawned.outReadFD
    let errFD = spawned.errReadFD
    defer { close(outFD); close(errFD) }

    var outData = Data()
    var outOpen = true, errOpen = true
    var buf = [UInt8](repeating: 0, count: 4096)
    let deadline = ProcessInfo.processInfo.systemUptime + max(0.2, timeoutSeconds)
    var timedOut = false

    while outOpen || errOpen {
      let remainingMs = Int32(max(0, min(500, Int((deadline - ProcessInfo.processInfo.systemUptime) * 1000))))
      if ProcessInfo.processInfo.systemUptime >= deadline { timedOut = true; break }
      var pfds: [pollfd] = []
      if outOpen { pfds.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)) }
      if errOpen { pfds.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)) }
      let pr = pfds.withUnsafeMutableBufferPointer { Darwin.poll($0.baseAddress, nfds_t($0.count), remainingMs) }
      if pr < 0 { if errno == EINTR { continue }; break }
      if pr == 0 {
        var st: Int32 = 0
        if waitpid(pid, &st, WNOHANG) == pid { break }
        continue
      }
      for pfd in pfds {
        if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) == 0 { continue }
        while true {
          let n = buf.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.read(pfd.fd, base, ptr.count)
          }
          if n > 0 {
            if pfd.fd == outFD, outData.count < maxOutputBytes {
              outData.append(contentsOf: buf[0..<min(n, maxOutputBytes - outData.count)])
            }
          } else if n == 0 {
            if pfd.fd == outFD { outOpen = false } else { errOpen = false }
            break
          } else if errno == EAGAIN || errno == EWOULDBLOCK {
            break
          } else if errno == EINTR {
            continue
          } else {
            if pfd.fd == outFD { outOpen = false } else { errOpen = false }
            break
          }
        }
      }
    }

    var status: Int32 = 0
    var reaped = waitpid(pid, &status, WNOHANG) == pid
    if !reaped {
      if timedOut {
        _ = kill(-pid, SIGTERM); _ = kill(pid, SIGTERM)
        let killDeadline = ProcessInfo.processInfo.systemUptime + 0.15
        while ProcessInfo.processInfo.systemUptime < killDeadline {
          if waitpid(pid, &status, WNOHANG) == pid { reaped = true; break }
          usleep(10_000)
        }
        if !reaped {
          _ = kill(-pid, SIGKILL); _ = kill(pid, SIGKILL)
          _ = waitpid(pid, &status, 0)
        }
        return nil
      } else {
        let waitDeadline = ProcessInfo.processInfo.systemUptime + 0.2
        while ProcessInfo.processInfo.systemUptime < waitDeadline {
          if waitpid(pid, &status, WNOHANG) == pid { reaped = true; break }
          usleep(10_000)
        }
        if !reaped {
          _ = kill(-pid, SIGTERM); _ = kill(pid, SIGTERM)
          usleep(50_000)
          if waitpid(pid, &status, WNOHANG) != pid {
            _ = kill(-pid, SIGKILL); _ = kill(pid, SIGKILL)
            _ = waitpid(pid, &status, 0)
          }
        }
      }
    }
    guard !timedOut else { return nil }
    let exitedOK = (status & 0x7F) == 0 && ((status >> 8) & 0xFF) == 0
    return exitedOK ? String(decoding: outData, as: UTF8.self) : nil
  }
}

final class SystemService: @unchecked Sendable {
  private struct TokenizedApp { let bLow, nLow, compact: String; let bToks, nToks: Set<String>; let nList: [String] }
  private struct IndexedApp { let app: InstalledApp; let tok: TokenizedApp }
  private struct CompiledConfig { let patterns: [(pat: AgentConfigPatternDTO, compiled: [(raw: String, tokens: [String])])]; let customs: [(custom: CustomAgentConfigDTO, nameLower: String)] }
  private let excludedBundleIds: Set<String> = [BundleID.macStage], imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"], agentsConfigPath: String, fallbackProjectRoot = AppPaths.projectRoot, cacheLock = NSLock()
  private var installedCache: (at: TimeInterval, items: [IndexedApp])?, cliBinsCache: (at: TimeInterval, extraKey: Set<String>, bins: Set<String>)?, agentsConfigCache: (mtime: Date?, compiled: CompiledConfig)?, downloadsCache: (mtime: Date?, at: TimeInterval, limit: Int, files: [DownloadFile])?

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
  func listRunningApps(stageWindows: [StageWindowKey: StageWindowStatus] = [:]) -> [RunningApp] {
    var on: [Int32: [CGWindowSnapshot]] = [:], off: [Int32: [CGWindowSnapshot]] = [:], raw: [RunningApp] = [], seen = Set<Int32>(), ghost: [String: NSRunningApplication] = [:]
    for s in CGWindowSnapshot.captureAll(layerZeroOnly: true) where s.pid > 0 {
      let status = stageWindows[StageWindowKey(pid: Int(s.pid), window: Int(s.wid))]
      // Keep a minimized document selectable even when its sibling is visible.
      // A retained, closed NSWindow must never become the offscreen fallback.
      if s.isOnscreen || status == .minimized { on[s.pid, default: []].append(s) }
      else if status != .closed { off[s.pid, default: []].append(s) }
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

  private static func readBundleInfoPlist(at appPath: String) -> [String: Any]? {
    let plistPath = (appPath as NSString).appendingPathComponent("Contents/Info.plist")
    let fd = Darwin.open(plistPath, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0, st.st_size <= 512 * 1024 else { return nil }
    let size = Int(st.st_size)
    var data = Data(count: size)
    var total = 0
    while total < size {
      let n = data.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.read(fd, base.advanced(by: total), size - total)
      }
      if n > 0 { total += n } else if n == 0 { break } else if errno == EINTR { continue } else { return nil }
    }
    if total < size { data.removeSubrange(total..<size) }
    return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
  }

  static func discoverAppBundles(in roots: [String], excludedBundleIds: Set<String> = [BundleID.macStage]) -> [InstalledApp] {
    let fm = FileManager.default, exLow = Set(excludedBundleIds.map { $0.lowercased() }); var items: [InstalledApp] = [], seen = Set<String>()
    func scan(_ dir: String, _ depth: Int) {
      for e in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !e.hasPrefix(".") {
        let full = (dir as NSString).appendingPathComponent(e)
        if e.hasSuffix(".app") {
          guard seen.insert(full).inserted else { continue }
          let info = readBundleInfoPlist(at: full)
          let bid = (info?["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? e
          if !exLow.contains(bid.lowercased()) {
            let displayName = (info?["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
              ?? (info?["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
              ?? (e as NSString).deletingPathExtension
            items.append(InstalledApp(name: displayName, bundleId: bid, appPath: full))
          }
        } else if depth == 0 {
          var d: ObjCBool = false
          if fm.fileExists(atPath: full, isDirectory: &d), d.boolValue { scan(full, 1) }
        }
      }
    }
    roots.forEach { scan($0, 0) }
    return items.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
  }

  private func indexedInstalledApps(forceRefresh: Bool = false) -> [IndexedApp] {
    let now = ProcessInfo.processInfo.systemUptime
    if !forceRefresh, let c = cacheLock.withLock({ installedCache }), (now - c.at) < 300.0 { return c.items }
    let idx = Self.discoverAppBundles(in: ["/Applications", "/System/Applications", "/System/Applications/Utilities", "\(FileManager.default.homeDirectoryForCurrentUser.path)/Applications"], excludedBundleIds: excludedBundleIds).map { IndexedApp(app: $0, tok: Self.tokenize($0.bundleId, $0.name)) }
    cacheLock.withLock { installedCache = (ProcessInfo.processInfo.systemUptime, idx) }
    return idx
  }
  func listInstalledApps(forceRefresh: Bool = false) -> [InstalledApp] { indexedInstalledApps(forceRefresh: forceRefresh).map(\.app) }

  func registerCustomAgent(name: String, bundleId: String, appPath: String, cliCommand: String, modeLabel: String, cwd: String) {
    cacheLock.withLock {
      let fm = FileManager.default
      var cfg: AgentsConfigFileDTO
      if let raw = fm.contents(atPath: agentsConfigPath) {
        if let decoded = try? JSONDecoder().decode(AgentsConfigFileDTO.self, from: raw) {
          cfg = decoded
        } else {
          let backup = "\(agentsConfigPath).corrupt-\(Int(Date().timeIntervalSince1970))"
          try? fm.moveItem(atPath: agentsConfigPath, toPath: backup)
          cfg = AgentsConfigFileDTO(patterns: [], customAgents: [])
        }
      } else {
        cfg = AgentsConfigFileDTO(patterns: [], customAgents: [])
      }
      let slug = name.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.joined(separator: "-")
      let shortUUID = UUID().uuidString.prefix(8).lowercased()
      let id = "custom-\(slug.isEmpty ? "agent" : slug)-\(shortUUID)"
      let t: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      let (bid, ap, ml, cw, cc) = (t(bundleId), t(appPath), t(modeLabel), t(cwd), t(cliCommand))
      cfg.customAgents.append(CustomAgentConfigDTO(id: id, name: t(name), bundleId: bid.isEmpty ? "local.custom.\(id)" : bid, appPath: ap.isEmpty ? nil : ap, modeLabel: ml.isEmpty ? "自定义 Agent" : ml, cwd: cw.isEmpty ? fallbackProjectRoot : cw, cliCommand: cc.isEmpty ? nil : cc))
      if let d = try? JSONEncoder().encode(cfg) {
        let dir = (agentsConfigPath as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? d.write(to: URL(fileURLWithPath: agentsConfigPath), options: .atomic)
        agentsConfigCache = nil
        cliBinsCache = nil
      }
    }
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
    let extraSet = Set(extraTargets.filter { !$0.isEmpty }.map { ($0 as NSString).lastPathComponent })
    let now = ProcessInfo.processInfo.systemUptime
    if let c = cacheLock.withLock({ cliBinsCache }), c.extraKey == extraSet, (now - c.at) < 300.0 { return c.bins }
    let fm = FileManager.default
    let targets = Set(["omp", "claude", "codex", "opencode", "zcode", "aider", "gemini", "goose", "ollama", "kimi"]).union(extraSet)
    let dirs = Set(["\(fm.homeDirectoryForCurrentUser.path)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] + (ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init).filter { !$0.isEmpty && !$0.hasPrefix("/Volumes/") } ?? []))
    var found = Set<String>()
    for dir in dirs {
      for target in targets where !found.contains(target) {
        let full = (dir as NSString).appendingPathComponent(target)
        if fm.isExecutableFile(atPath: full) { found.insert(target) }
      }
    }
    cacheLock.withLock { cliBinsCache = (ProcessInfo.processInfo.systemUptime, extraSet, found) }
    return found
  }

  nonisolated static func isPathContainedInDirectory(_ candidatePath: String, rootPath: String) -> Bool {
    guard !candidatePath.isEmpty, !rootPath.isEmpty else { return false }
    let r = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath().standardizedFileURL.path
    return isPathContainedInResolvedRoot(candidatePath, resolvedRoot: r)
  }
  private nonisolated static func isPathContainedInResolvedRoot(_ candidatePath: String, resolvedRoot r: String) -> Bool {
    guard !candidatePath.isEmpty, !r.isEmpty else { return false }
    let c = URL(fileURLWithPath: candidatePath).resolvingSymlinksInPath().standardizedFileURL.path
    return c == r || c.hasPrefix(r == "/" ? "/" : r + "/")
  }

  func listDownloads(limit: Int = 16) -> [DownloadFile] {
    let fm = FileManager.default
    let dirURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true), root = dirURL.path
    let mtime = (try? fm.attributesOfItem(atPath: root)[.modificationDate]) as? Date
    let now = ProcessInfo.processInfo.systemUptime
    if let c = cacheLock.withLock({ downloadsCache }), c.mtime == mtime, c.limit == limit, (now - c.at) < 30.0 { return c.files }
    let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.path
    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
    let allURLs = (try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
    let cappedURLs = allURLs.count > 2000 ? Array(allURLs.prefix(2000)) : allURLs
    let ranked = cappedURLs.compactMap { u -> (URL, Double, Int)? in
      guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
      if v.isSymbolicLink == true, !Self.isPathContainedInResolvedRoot(u.path, resolvedRoot: resolvedRoot) { return nil }
      return (u, (v.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0, v.fileSize ?? 0)
    }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.lastPathComponent < $1.0.lastPathComponent }
    let capped = ranked.prefix(max(0, limit)).map { it -> DownloadFile in let ext = it.0.pathExtension.lowercased(); return DownloadFile(id: Data(it.0.path.utf8).base64EncodedString(), name: it.0.lastPathComponent, path: it.0.path, sizeBytes: it.2, modifiedMs: it.1, ext: ext.isEmpty ? "file" : ".\(ext)", isImage: imageExts.contains(ext), previewUrl: nil) }
    cacheLock.withLock { downloadsCache = (mtime, ProcessInfo.processInfo.systemUptime, limit, capped) }
    return capped
  }

  func getFinderSelectionPaths() -> [String] {
    let script = """
    with timeout of 2 seconds
      tell application "Finder"
        set o to {}
        repeat with f in selection
          set end of o to POSIX path of (f as alias)
        end repeat
        set AppleScript's text item delimiters to (character id 30)
        return o as text
      end tell
    end timeout
    """
    guard let raw = ProcessGroupSpawner.runSyncCapture(executable: "/usr/bin/osascript", arguments: ["-e", script], timeoutSeconds: 2.5, maxOutputBytes: 65_536) else { return [] }
    let trimmed = raw.trimmingCharacters(in: CharacterSet.newlines)
    guard !trimmed.isEmpty else { return [] }
    return trimmed.split(separator: "\u{1E}", omittingEmptySubsequences: true).map(String.init).filter { !$0.isEmpty }
  }

  func copyFileToPasteboard(filePath: String, targetBundleId: String?, autoActivate: Bool) -> Bool {
    let runOnMain: () -> Bool = { [self] in
      let u = URL(fileURLWithPath: filePath)
      guard !u.path.hasPrefix("/Volumes/"), FileManager.default.fileExists(atPath: u.path) else { return false }
      NSPasteboard.general.clearContents()
      let ok = NSPasteboard.general.writeObjects([u as NSURL])
      if autoActivate, let b = targetBundleId, !b.isEmpty { self.activateApp(bundleId: b) }
      return ok
    }
    return Thread.isMainThread ? runOnMain() : DispatchQueue.main.sync(execute: runOnMain)
  }

  func activateApp(bundleId: String, pid: Int? = nil) {
    if let pid, pid > 0, let r = NSRunningApplication(processIdentifier: pid_t(pid)), !r.isTerminated {
      let bidMatches = bundleId.isEmpty || bundleId.lowercased().hasPrefix("unknown.") || (r.bundleIdentifier?.caseInsensitiveCompare(bundleId) == .orderedSame)
      if bidMatches { r.activate(options: []); return }
    }
    if bundleId.lowercased().hasPrefix("unknown."), let p = pid_t(bundleId.dropFirst(8)), p > 0, let r = NSRunningApplication(processIdentifier: p), !r.isTerminated {
      r.activate(options: []); return
    }
    guard !bundleId.isEmpty else { return }
    if let r = NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated && $0.bundleIdentifier == bundleId }) { r.activate(options: []); return }
    if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) { NSWorkspace.shared.openApplication(at: u, configuration: .init()) }
  }
}

@MainActor final class AgentRunner: ObservableObject {
  @Published var runningEntityIds: Set<String> = []

  final class RollingOutputBuffer: @unchecked Sendable {
    let maxBytes: Int; private var bytes = Data(), lastEmit = Date.distantPast; var isFinished = false
    init(maxBytes: Int = 1_048_576) { self.maxBytes = max(1, maxBytes) }
    func append(_ str: String, throttleSeconds: TimeInterval = 0.14) -> String? {
      let u = Data(str.utf8)
      if u.count >= maxBytes { bytes = Data(u.suffix(maxBytes)) }
      else if !u.isEmpty { if bytes.count + u.count > maxBytes { bytes.removeFirst(bytes.count + u.count - maxBytes) }; bytes.append(u) }
      guard !isFinished, Date().timeIntervalSince(lastEmit) > throttleSeconds else { return nil }
      lastEmit = Date(); return snapshot()
    }
    func snapshot() -> String { String(decoding: bytes, as: UTF8.self) }
  }

  private final class ActiveProcess {
    let runId: UUID, pid: pid_t, cancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
    var timeoutTask: Task<Void, Never>?, killTask: Task<Void, Never>?
    init(runId: UUID, pid: pid_t) { self.runId = runId; self.pid = pid }
  }

  private var activeRuns: [String: ActiveProcess] = [:], fallbackRoot = AppPaths.projectRoot

  func resolveCliSpec(bundleId: String, cliCommand: String?, prompt: String, cwd: String) -> (bin: String, args: [String])? {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot, cmd = (cliCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), h = FileManager.default.homeDirectoryForCurrentUser.path
    let bin: (String) -> String = { n in (n.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: n)) ? n : (["\(h)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].map { "\($0)/\(n)" }.first(where: FileManager.default.isExecutableFile) ?? n) }
    if bundleId == BundleID.ompCLI || cmd == "omp" { return (bin("omp"), ["-p", "--cwd", safeCwd, prompt]) }
    if bundleId == BundleID.claude || cmd == "claude" { return (bin("claude"), ["-p", prompt]) }
    return (bundleId == BundleID.codexCLI || cmd == "codex") ? (bin("codex"), ["exec", prompt]) : (cmd.isEmpty ? nil : (bin(cmd), [prompt]))
  }

  private func terminateProcessGroup(_ active: ActiveProcess) {
    active.cancelled.withLock { $0 = true }
    active.timeoutTask?.cancel(); active.timeoutTask = nil
    let pid = active.pid
    guard pid > 0 else { return }
    _ = kill(-pid, SIGTERM); _ = kill(pid, SIGTERM)
    active.killTask?.cancel()
    active.killTask = Task.detached(priority: .utility) {
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      guard !Task.isCancelled else { return }
      if kill(-pid, 0) == 0 || errno == EPERM { _ = kill(-pid, SIGKILL) }
      if kill(pid, 0) == 0 || errno == EPERM { _ = kill(pid, SIGKILL) }
    }
  }

  func cancel(entityId: String) {
    guard let r = activeRuns[entityId] else { return }
    terminateProcessGroup(r)
  }

  func cancelAll() {
    for eid in Array(activeRuns.keys) {
      if let r = activeRuns.removeValue(forKey: eid) { terminateProcessGroup(r) }
    }
    if !runningEntityIds.isEmpty { runningEntityIds.removeAll() }
  }

  func runPrompt(entityId: String, bundleId: String, cliCommand: String?, prompt: String, cwd: String, onChunk: @escaping (String) -> Void, onDone: @escaping (String, Bool, Bool) -> Void) -> Bool {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot
    guard let spec = resolveCliSpec(bundleId: bundleId, cliCommand: cliCommand, prompt: prompt, cwd: safeCwd) else { return false }
    if let prev = activeRuns.removeValue(forKey: entityId) { terminateProcessGroup(prev) }

    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
    env["NO_COLOR"] = "1"; env["TERM"] = "dumb"

    guard let spawned = ProcessGroupSpawner.spawn(executable: spec.bin, arguments: spec.args, cwd: safeCwd, environment: env) else {
      runningEntityIds = Set(activeRuns.keys)
      return false
    }

    let runId = UUID(), pid = spawned.pid
    let active = ActiveProcess(runId: runId, pid: pid)
    let cancelled = active.cancelled
    active.timeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 180_000_000_000)
      if !Task.isCancelled, let self, self.activeRuns[entityId]?.runId == runId { self.cancel(entityId: entityId) }
    }
    activeRuns[entityId] = active; runningEntityIds = Set(activeRuns.keys)

    Self.startProcessIOMonitor(
      spawned: spawned,
      runId: runId,
      cancelled: cancelled,
      onChunkText: { [weak self] cleaned in
        Task { @MainActor [weak self] in
          guard let self, self.activeRuns[entityId]?.runId == runId else { return }
          onChunk(cleaned)
        }
      },
      onFinished: { [weak self] txt, st, wasCan in
        Task { @MainActor [weak self] in
          active.timeoutTask?.cancel(); active.killTask?.cancel()
          guard let self else { return }
          let isCurrent = self.activeRuns[entityId]?.runId == runId
          if isCurrent {
            self.activeRuns.removeValue(forKey: entityId)
            self.runningEntityIds = Set(self.activeRuns.keys)
          }
          guard isCurrent else { return }
          onDone(wasCan ? (txt.isEmpty ? "[已中断本次执行]" : "\(txt)\n\n[已中断本次执行]") : (st == 0 ? (txt.isEmpty ? "（已完成执行，无文本输出）" : txt) : (txt.isEmpty ? "命令退出码 \(st)" : txt)), !wasCan && st == 0, wasCan)
        }
      }
    )
    return true
  }

  private nonisolated static func startProcessIOMonitor(
    spawned: ProcessGroupSpawner.SpawnResult,
    runId: UUID,
    cancelled: OSAllocatedUnfairLock<Bool>,
    onChunkText: @escaping @Sendable (String) -> Void,
    onFinished: @escaping @Sendable (String, Int32, Bool) -> Void
  ) {
    let pid = spawned.pid
    let ioQ = DispatchQueue(label: "macstage.agentrunner.io.\(runId.uuidString)", qos: .utility)
    let box = RollingOutputBuffer()
    var outOpen = true, errOpen = true, exited = false, exitCode: Int32 = -1, finalized = false
    var drainTimer: DispatchSourceTimer?

    let outSrc = DispatchSource.makeReadSource(fileDescriptor: spawned.outReadFD, queue: ioQ)
    let errSrc = DispatchSource.makeReadSource(fileDescriptor: spawned.errReadFD, queue: ioQ)
    let procSrc = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQ)

    let ingest: (Data) -> Void = { d in
      guard !d.isEmpty, let s = box.append(Self.stripANSI(String(decoding: d, as: UTF8.self))) else { return }
      onChunkText(s.trimmingCharacters(in: .newlines))
    }

    func finishIfNeeded() {
      guard !finalized else { return }
      finalized = true
      drainTimer?.cancel(); drainTimer = nil
      if !outSrc.isCancelled { outSrc.cancel() }
      if !errSrc.isCancelled { errSrc.cancel() }
      if !procSrc.isCancelled { procSrc.cancel() }
      box.isFinished = true
      let txt = box.snapshot().trimmingCharacters(in: .whitespacesAndNewlines)
      let wasCan = cancelled.withLock { $0 }
      let st = exitCode
      onFinished(txt, st, wasCan)
    }

    func scheduleDrainTimeoutIfExited() {
      guard exited, !finalized else { return }
      if !outOpen && !errOpen { finishIfNeeded(); return }
      guard drainTimer == nil else { return }
      let t = DispatchSource.makeTimerSource(queue: ioQ)
      t.schedule(deadline: .now() + .milliseconds(250))
      t.setEventHandler {
        // Grandchild process still holds pipe open after leader exited: sweep group and avoid deadlock.
        _ = kill(-pid, SIGTERM)
        ioQ.asyncAfter(deadline: .now() + .milliseconds(500)) {
          if kill(-pid, 0) == 0 || errno == EPERM { _ = kill(-pid, SIGKILL) }
        }
        finishIfNeeded()
      }
      drainTimer = t
      t.resume()
    }

    func makeReadHandler(fd: Int32, isOut: Bool, source: DispatchSourceRead) -> () -> Void {
      var readBuf = [UInt8](repeating: 0, count: 16_384)
      return {
        while true {
          let n = readBuf.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.read(fd, base, ptr.count)
          }
          if n > 0 {
            ingest(Data(readBuf[0..<n]))
          } else if n == 0 {
            if isOut { outOpen = false } else { errOpen = false }
            if !source.isCancelled { source.cancel() }
            scheduleDrainTimeoutIfExited()
            break
          } else if errno == EAGAIN || errno == EWOULDBLOCK {
            break
          } else if errno == EINTR {
            continue
          } else {
            if isOut { outOpen = false } else { errOpen = false }
            if !source.isCancelled { source.cancel() }
            scheduleDrainTimeoutIfExited()
            break
          }
        }
      }
    }

    outSrc.setEventHandler(handler: makeReadHandler(fd: spawned.outReadFD, isOut: true, source: outSrc))
    outSrc.setCancelHandler { close(spawned.outReadFD) }
    errSrc.setEventHandler(handler: makeReadHandler(fd: spawned.errReadFD, isOut: false, source: errSrc))
    errSrc.setCancelHandler { close(spawned.errReadFD) }

    func checkReap() {
      guard !exited else { return }
      var rawStatus: Int32 = 0
      let r = waitpid(pid, &rawStatus, WNOHANG)
      guard r == pid || (r < 0 && errno == ECHILD) else { return }
      exited = true
      if r == pid {
        let sig = rawStatus & 0x7F
        exitCode = (sig == 0) ? ((rawStatus >> 8) & 0xFF) : (128 + sig)
      }
      if !procSrc.isCancelled { procSrc.cancel() }
      scheduleDrainTimeoutIfExited()
    }

    procSrc.setEventHandler { checkReap() }
    outSrc.resume(); errSrc.resume(); procSrc.resume()
    ioQ.async { checkReap() }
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
    }
    return String(decoding: out, as: UTF8.self)
  }
}
