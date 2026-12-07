import Cocoa
import CoreGraphics
import Foundation

struct AgentConfigPatternDTO: Codable {
  let id: String
  let name: String
  let bundleMatch: [String]
  let cliCommand: String?
  let modeLabel: String
  let defaultCwd: String?
}

struct CustomAgentConfigDTO: Codable {
  let id: String
  let name: String
  let bundleId: String
  let appPath: String?
  let modeLabel: String?
  let cwd: String?
  let cliCommand: String?
}

struct AgentsConfigFileDTO: Codable {
  var patterns: [AgentConfigPatternDTO]
  var customAgents: [CustomAgentConfigDTO]
}

final class SystemService {
  private let excludedBundleIds: Set<String> = [BundleID.macStage]
  private let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
  private let agentsConfigPath: String
  private let fallbackProjectRoot = AppPaths.projectRoot

  private var installedCache: [InstalledApp]?

  // 监控循环每 1.5s 调一次，以下结果按修改时间 / TTL 缓存（可能被后台任务并发访问，用锁保护）
  private let cacheLock = NSLock()
  private var cliBinsCache: (at: Date, bins: Set<String>)?
  private var agentsConfigCache: (mtime: Date?, cfg: AgentsConfigFileDTO)?
  private var downloadsCache: (mtime: Date?, at: Date, limit: Int, files: [DownloadFile])?

  init(agentsConfigPath: String) {
    self.agentsConfigPath = agentsConfigPath
  }

  func listRunningApps() -> [RunningApp] {
    let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    let allWindowList = (CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []

    var onScreenByPid: [Int32: [[String: Any]]] = [:]
    var onScreenIds = Set<UInt32>()
    for win in onScreenList {
      let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
      if layer != 0 { continue }
      if let wid = win[kCGWindowNumber as String] as? UInt32 {
        onScreenIds.insert(wid)
      }
      if let pid = win[kCGWindowOwnerPID as String] as? Int32 {
        onScreenByPid[pid, default: []].append(win)
      }
    }

    var offScreenByPid: [Int32: [[String: Any]]] = [:]
    for win in allWindowList {
      let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
      if layer != 0 { continue }
      if let wid = win[kCGWindowNumber as String] as? UInt32, onScreenIds.contains(wid) {
        continue
      }
      if let pid = win[kCGWindowOwnerPID as String] as? Int32 {
        offScreenByPid[pid, default: []].append(win)
      }
    }

    let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    var dedupedByBundle: [String: RunningApp] = [:]

    for app in running {
      let pid = app.processIdentifier
      let name = app.localizedName ?? "Unknown"
      let bundleId = app.bundleIdentifier ?? "unknown.\(pid)"
      if excludedBundleIds.contains(bundleId) { continue }
      let appPath = app.bundleURL?.path ?? ""

      let onWins = onScreenByPid[pid] ?? []
      let offWins = offScreenByPid[pid] ?? []

      var primaryId: Int? = nil
      var primaryTitle = ""
      var primaryBounds: WindowBounds? = nil
      var windowItems: [AppWindowInfo] = []

      for w in onWins {
        guard let wid = w[kCGWindowNumber as String] as? UInt32,
              let bDict = w[kCGWindowBounds as String] as? [String: Any] else { continue }
        let width = (bDict["Width"] as? Double) ?? 0
        let height = (bDict["Height"] as? Double) ?? 0
        guard width >= Double(StageLayout.minManageableWindowWidth),
              height >= Double(StageLayout.minManageableWindowHeight) else { continue }
        let x = (bDict["X"] as? Double) ?? 0
        let y = (bDict["Y"] as? Double) ?? 0
        let title = (w[kCGWindowName as String] as? String) ?? ""
        let wb = WindowBounds(x: x, y: y, width: width, height: height)
        windowItems.append(AppWindowInfo(windowId: Int(wid), title: title, bounds: wb))
        if primaryId == nil {
          primaryId = Int(wid)
          primaryTitle = title
          primaryBounds = wb
        }
      }

      if windowItems.isEmpty {
        // Off-screen fallback: pick ONLY the largest main window (>=400x280) to avoid phantom duplicate entries (e.g. WeChat shadow helpers)
        var bestWin: (wid: Int, title: String, bounds: WindowBounds, area: Double)? = nil
        for w in offWins {
          guard let wid = w[kCGWindowNumber as String] as? UInt32,
                let bDict = w[kCGWindowBounds as String] as? [String: Any] else { continue }
          let width = (bDict["Width"] as? Double) ?? 0
          let height = (bDict["Height"] as? Double) ?? 0
          guard width >= 400 && height >= 280 else { continue }
          let title = ((w[kCGWindowName as String] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          let x = (bDict["X"] as? Double) ?? 0
          let y = (bDict["Y"] as? Double) ?? 0
          let area = width * height
          if bestWin == nil || area > bestWin!.area {
            bestWin = (Int(wid), title, WindowBounds(x: x, y: y, width: width, height: height), area)
          }
        }
        if let best = bestWin {
          windowItems.append(AppWindowInfo(windowId: best.wid, title: best.title, bounds: best.bounds))
          primaryId = best.wid
          primaryTitle = best.title
          primaryBounds = best.bounds
        }
      }

      let dto = RunningApp(
        pid: Int(pid),
        name: name,
        bundleId: bundleId,
        appPath: appPath,
        isActive: app.isActive,
        windowCount: windowItems.count,
        primaryWindowId: primaryId,
        windowTitle: primaryTitle,
        bounds: primaryBounds,
        windows: windowItems
      )

      if let existing = dedupedByBundle[bundleId] {
        let oldScore = (existing.isActive ? 4 : 0) + (existing.primaryWindowId != nil ? 2 : 0) + (existing.windowCount > 0 ? 1 : 0)
        let newScore = (dto.isActive ? 4 : 0) + (dto.primaryWindowId != nil ? 2 : 0) + (dto.windowCount > 0 ? 1 : 0)
        if newScore > oldScore {
          dedupedByBundle[bundleId] = dto
        }
      } else {
        dedupedByBundle[bundleId] = dto
      }
    }

    return dedupedByBundle.values.sorted { lhs, rhs in
      if lhs.isActive != rhs.isActive { return lhs.isActive }
      if (lhs.windowCount > 0) != (rhs.windowCount > 0) { return lhs.windowCount > 0 }
      return lhs.name < rhs.name
    }
  }

  func listInstalledApps(forceRefresh: Bool = false) -> [InstalledApp] {
    cacheLock.lock()
    if !forceRefresh, let cached = installedCache {
      cacheLock.unlock()
      return cached
    }
    cacheLock.unlock()
    let fm = FileManager.default
    let dirs = ["/Applications", "/System/Applications", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
    var items: [InstalledApp] = []
    var seenPaths = Set<String>()

    for dir in dirs {
      guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
      for entry in entries where entry.hasSuffix(".app") {
        let fullPath = (dir as NSString).appendingPathComponent(entry)
        if seenPaths.contains(fullPath) { continue }
        seenPaths.insert(fullPath)
        let bundle = Bundle(path: fullPath)
        let bundleId = bundle?.bundleIdentifier ?? entry
        if excludedBundleIds.contains(bundleId) { continue }
        let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
          ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
          ?? (entry as NSString).deletingPathExtension
        items.append(InstalledApp(name: displayName, bundleId: bundleId, appPath: fullPath))
      }
    }

    items.sort { $0.name.localizedCompare($1.name) == .orderedAscending }
    cacheLock.lock()
    installedCache = items
    cacheLock.unlock()
    return items
  }

  private func loadAgentsConfig() -> AgentsConfigFileDTO {
    guard let data = FileManager.default.contents(atPath: agentsConfigPath),
          let decoded = try? JSONDecoder().decode(AgentsConfigFileDTO.self, from: data) else {
      return AgentsConfigFileDTO(patterns: [], customAgents: [])
    }
    return decoded
  }

  func registerCustomAgent(
    name: String,
    bundleId: String,
    appPath: String,
    cliCommand: String,
    modeLabel: String,
    cwd: String
  ) {
    var cfg = loadAgentsConfig()
    let slug = name.lowercased()
      .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
      .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    let finalId = "custom-\(slug.isEmpty ? "agent" : slug)-\(Int(Date().timeIntervalSince1970) % 10000)"
    let bid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    let entry = CustomAgentConfigDTO(
      id: finalId,
      name: name.trimmingCharacters(in: .whitespacesAndNewlines),
      bundleId: bid.isEmpty ? "local.custom.\(finalId)" : bid,
      appPath: appPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : appPath.trimmingCharacters(in: .whitespacesAndNewlines),
      modeLabel: modeLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "自定义 Agent" : modeLabel,
      cwd: cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallbackProjectRoot : cwd,
      cliCommand: cliCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cliCommand.trimmingCharacters(in: .whitespacesAndNewlines)
    )
    cfg.customAgents.append(entry)
    if let data = try? JSONEncoder().encode(cfg),
       let text = String(data: data, encoding: .utf8) {
      try? text.write(toFile: agentsConfigPath, atomically: true, encoding: .utf8)
    }
  }

  func discoverAllAgents(runningApps: [RunningApp]) -> [DiscoveredAgent] {
    let cfg = cachedAgentsConfig()
    let installed = listInstalledApps()
    let cliBins = cachedCliBinaries()

    var discovered: [DiscoveredAgent] = []
    var seen = Set<String>()

    for pat in cfg.patterns {
      let id = "agent-\(pat.id)"
      if seen.contains(id) { continue }

      let runMatch = runningApps.first { a in
        pat.bundleMatch.contains { kw in
          a.bundleId.lowercased().contains(kw.lowercased()) || a.name.lowercased().contains(kw.lowercased())
        }
      }
      let instMatch = installed.first { a in
        pat.bundleMatch.contains { kw in
          a.bundleId.lowercased().contains(kw.lowercased()) || a.name.lowercased().contains(kw.lowercased())
        }
      }
      let cliMatch: String? = {
        if let cmd = pat.cliCommand, cliBins.contains(cmd) { return cmd }
        for kw in pat.bundleMatch where cliBins.contains(kw.lowercased()) {
          return kw.lowercased()
        }
        return nil
      }()

      if runMatch != nil || instMatch != nil || cliMatch != nil {
        seen.insert(id)
        let bundleId = runMatch?.bundleId ?? instMatch?.bundleId ?? "local.cli.\(pat.id)"
        discovered.append(
          DiscoveredAgent(
            id: id,
            name: runMatch?.name ?? instMatch?.name ?? pat.name,
            bundleId: bundleId,
            appPath: runMatch?.appPath ?? instMatch?.appPath,
            modeLabel: pat.modeLabel,
            cwd: pat.defaultCwd ?? fallbackProjectRoot,
            cliCommand: cliMatch ?? pat.cliCommand,
            source: (runMatch != nil || instMatch != nil) ? "builtin-app" : "cli-dir",
            running: runMatch != nil
          )
        )
      }
    }

    for custom in cfg.customAgents {
      if seen.contains(custom.id) { continue }
      seen.insert(custom.id)
      let runMatch = runningApps.first {
        $0.bundleId == custom.bundleId || $0.name.lowercased() == custom.name.lowercased()
      }
      discovered.append(
        DiscoveredAgent(
          id: custom.id,
          name: custom.name,
          bundleId: runMatch?.bundleId ?? custom.bundleId,
          appPath: runMatch?.appPath ?? custom.appPath,
          modeLabel: custom.modeLabel ?? "自定义 Agent",
          cwd: custom.cwd ?? fallbackProjectRoot,
          cliCommand: custom.cliCommand,
          source: "custom",
          running: runMatch != nil
        )
      )
    }

    return discovered
  }

  /// agents 配置只在文件修改时间变化时重读
  private func cachedAgentsConfig() -> AgentsConfigFileDTO {
    let mtime = (try? FileManager.default.attributesOfItem(atPath: agentsConfigPath)[.modificationDate]) as? Date
    cacheLock.lock()
    if let c = agentsConfigCache, c.mtime == mtime {
      cacheLock.unlock()
      return c.cfg
    }
    cacheLock.unlock()
    let cfg = loadAgentsConfig()
    cacheLock.lock()
    agentsConfigCache = (mtime, cfg)
    cacheLock.unlock()
    return cfg
  }

  /// 本地 CLI 很少新装，5 分钟扫一次
  private func cachedCliBinaries() -> Set<String> {
    cacheLock.lock()
    if let c = cliBinsCache, Date().timeIntervalSince(c.at) < 300 {
      cacheLock.unlock()
      return c.bins
    }
    cacheLock.unlock()
    let bins = scanLocalCliBinaries()
    cacheLock.lock()
    cliBinsCache = (Date(), bins)
    cacheLock.unlock()
    return bins
  }

  private func scanLocalCliBinaries() -> Set<String> {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let dirs = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    let targets = Set(["omp", "claude", "codex", "opencode", "zcode"])
    var found = Set<String>()
    let fm = FileManager.default
    for d in dirs {
      guard let files = try? fm.contentsOfDirectory(atPath: d) else { continue }
      for f in files where targets.contains(f) {
        found.insert(f)
      }
    }
    return found
  }

  /// 下载目录增删文件会改目录修改时间；没变就复用上次结果（另加 30s 兜底，覆盖文件内容变化）
  func listDownloads(limit: Int = 16) -> [DownloadFile] {
    let dirPath = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true).path
    let mtime = (try? FileManager.default.attributesOfItem(atPath: dirPath)[.modificationDate]) as? Date
    cacheLock.lock()
    if let c = downloadsCache, c.mtime == mtime, c.limit == limit, Date().timeIntervalSince(c.at) < 30 {
      cacheLock.unlock()
      return c.files
    }
    cacheLock.unlock()
    let files = scanDownloads(limit: limit)
    cacheLock.lock()
    downloadsCache = (mtime, Date(), limit, files)
    cacheLock.unlock()
    return files
  }

  private func scanDownloads(limit: Int) -> [DownloadFile] {
    let fm = FileManager.default
    let dirURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    guard let urls = try? fm.contentsOfDirectory(
      at: dirURL,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) else {
      return []
    }

    var results: [DownloadFile] = []
    for u in urls {
      guard let vals = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
            vals.isRegularFile == true else {
        continue
      }
      let ext = u.pathExtension.lowercased()
      let isImg = imageExts.contains(ext)
      let size = vals.fileSize ?? 0
      let mtimeMs = (vals.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0
      let b64 = Data(u.path.utf8).base64EncodedString()
      results.append(
        DownloadFile(
          id: b64,
          name: u.lastPathComponent,
          path: u.path,
          sizeBytes: size,
          modifiedMs: mtimeMs,
          ext: ext.isEmpty ? "file" : ".\(ext)",
          isImage: isImg,
          previewUrl: nil
        )
      )
    }
    results.sort { $0.modifiedMs > $1.modifiedMs }
    return Array(results.prefix(limit))
  }

  func getFinderSelectionPaths() -> [String] {
    let script = """
    tell application "Finder"
      set sel to selection
      set outList to {}
      repeat with f in sel
        set end of outList to POSIX path of (f as alias)
      end repeat
      return outList
    end tell
    """
    var paths: [String] = []
    if let appleScript = NSAppleScript(source: script) {
      var error: NSDictionary?
      let res = appleScript.executeAndReturnError(&error)
      if error == nil, res.numberOfItems > 0 {
        for i in 1...res.numberOfItems {
          if let p = res.atIndex(i)?.stringValue, !p.isEmpty {
            paths.append(p)
          }
        }
      }
    }
    return paths
  }

  func copyFileToPasteboard(filePath: String, targetBundleId: String?, autoActivate: Bool) -> Bool {
    let url = URL(fileURLWithPath: filePath)
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
    let pb = NSPasteboard.general
    pb.clearContents()
    let ok = pb.writeObjects([url as NSURL])
    if autoActivate, let bid = targetBundleId, !bid.isEmpty {
      activateApp(bundleId: bid)
    }
    return ok
  }

  func activateApp(bundleId: String) {
    if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId }) {
      running.activate(options: [])
      return
    }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
      NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
  }
}

@MainActor
final class AgentRunner: ObservableObject {
  @Published var runningEntityIds: Set<String> = []

  private final class CancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    var isCancelled: Bool {
      lock.lock()
      defer { lock.unlock() }
      return _cancelled
    }
    func markCancelled() {
      lock.lock()
      _cancelled = true
      lock.unlock()
    }
  }

  private struct ActiveProcess {
    let runId: UUID
    let process: Process
    let cancelState: CancelState
    var timeoutTask: Task<Void, Never>?
  }

  private var activeRuns: [String: ActiveProcess] = [:]
  private let fallbackRoot = AppPaths.projectRoot

  func resolveCliSpec(
    bundleId: String,
    cliCommand: String?,
    prompt: String,
    cwd: String
  ) -> (bin: String, args: [String])? {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot
    let cmd = (cliCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

    if bundleId == BundleID.ompCLI || cmd == "omp" {
      return (resolveBinaryPath("omp"), ["-p", "--cwd", safeCwd, prompt])
    }
    if bundleId == BundleID.claude || cmd == "claude" {
      return (resolveBinaryPath("claude"), ["-p", prompt])
    }
    if bundleId == BundleID.codexCLI || cmd == "codex" {
      return (resolveBinaryPath("codex"), ["exec", prompt])
    }
    if !cmd.isEmpty {
      return (resolveBinaryPath(cmd), [prompt])
    }
    return nil
  }

  private func resolveBinaryPath(_ name: String) -> String {
    if name.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: name) {
      return name
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    for prefix in ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
      let full = "\(prefix)/\(name)"
      if FileManager.default.isExecutableFile(atPath: full) {
        return full
      }
    }
    return name
  }

  func runPrompt(
    entityId: String,
    bundleId: String,
    cliCommand: String?,
    prompt: String,
    cwd: String,
    onChunk: @escaping (String) -> Void,
    onDone: @escaping (String, Bool, Bool) -> Void
  ) -> Bool {
    let safeCwd = FileManager.default.fileExists(atPath: cwd) ? cwd : fallbackRoot
    guard let spec = resolveCliSpec(bundleId: bundleId, cliCommand: cliCommand, prompt: prompt, cwd: safeCwd) else {
      return false
    }

    if activeRuns[entityId] != nil {
      cancel(entityId: entityId)
    }

    let runId = UUID()
    let cancelState = CancelState()

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: spec.bin)
    proc.arguments = spec.args
    proc.currentDirectoryURL = URL(fileURLWithPath: safeCwd)

    let home = FileManager.default.homeDirectoryForCurrentUser.path
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
    env["NO_COLOR"] = "1"
    env["TERM"] = "dumb"
    proc.environment = env

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    var active = ActiveProcess(runId: runId, process: proc, cancelState: cancelState, timeoutTask: nil)
    active.timeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 180_000_000_000)
      guard !Task.isCancelled else { return }
      guard let self, self.activeRuns[entityId]?.runId == runId else { return }
      self.cancel(entityId: entityId)
    }
    activeRuns[entityId] = active
    runningEntityIds = Set(activeRuns.keys)

    final class OutputBox: @unchecked Sendable {
      let lock = NSLock()
      var text = ""
      var lastEmit = Date.distantPast
      func append(_ str: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        text += str
        let now = Date()
        if now.timeIntervalSince(lastEmit) > 0.14 {
          lastEmit = now
          return text
        }
        return nil
      }
      func full() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
      }
    }
    let box = OutputBox()

    let handleData: (Data) -> Void = { data in
      guard !data.isEmpty else { return }
      let raw = String(decoding: data, as: UTF8.self)
      guard !raw.isEmpty else { return }
      let clean = Self.stripAnsi(raw)
      if let emitted = box.append(clean) {
        Task { @MainActor in
          onChunk(emitted.trimmingCharacters(in: .newlines))
        }
      }
    }

    outPipe.fileHandleForReading.readabilityHandler = { fh in
      let data = fh.availableData
      if !data.isEmpty { handleData(data) }
    }
    errPipe.fileHandleForReading.readabilityHandler = { fh in
      let data = fh.availableData
      if !data.isEmpty { handleData(data) }
    }

    proc.terminationHandler = { [weak self] finishedProc in
      outPipe.fileHandleForReading.readabilityHandler = nil
      errPipe.fileHandleForReading.readabilityHandler = nil
      if let remOut = try? outPipe.fileHandleForReading.readToEnd(), !remOut.isEmpty {
        handleData(remOut)
      }
      if let remErr = try? errPipe.fileHandleForReading.readToEnd(), !remErr.isEmpty {
        handleData(remErr)
      }
      Task { @MainActor [weak self] in
        if let self, let cur = self.activeRuns[entityId], cur.runId == runId {
          cur.timeoutTask?.cancel()
          self.activeRuns.removeValue(forKey: entityId)
          self.runningEntityIds = Set(self.activeRuns.keys)
        }

        let wasCancelled = cancelState.isCancelled
        let trimmed = box.full().trimmingCharacters(in: .whitespacesAndNewlines)
        if wasCancelled {
          onDone(trimmed.isEmpty ? "[已中断本次执行]" : "\(trimmed)\n\n[已中断本次执行]", false, true)
        } else if finishedProc.terminationStatus == 0 {
          onDone(trimmed.isEmpty ? "（已完成执行，无文本输出）" : trimmed, true, false)
        } else {
          onDone(trimmed.isEmpty ? "命令退出码 \(finishedProc.terminationStatus)" : trimmed, false, false)
        }
      }
    }

    do {
      try proc.run()
      return true
    } catch {
      active.timeoutTask?.cancel()
      if activeRuns[entityId]?.runId == runId {
        activeRuns.removeValue(forKey: entityId)
        runningEntityIds = Set(activeRuns.keys)
      }
      return false
    }
  }

  func cancel(entityId: String) {
    guard let run = activeRuns[entityId] else { return }
    run.cancelState.markCancelled()
    run.timeoutTask?.cancel()
    if run.process.isRunning {
      run.process.terminate()
    }
  }

  private nonisolated static func stripAnsi(_ s: String) -> String {
    s.replacingOccurrences(of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
      .replacingOccurrences(of: "\r", with: "")
  }
}
