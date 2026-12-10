import ApplicationServices
import Cocoa
import Darwin
import SQLite3

final class TelemetryService: @unchecked Sendable {
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path, cacheLock = NSLock()
  private var lastProxyDelayMs: Int?, lastProxyPingUptime: TimeInterval = -1000, consecutivePingFailures = 0
  private var lastCpuTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?, lastCpuPercent: Double?
  private var flclashCache: (at: TimeInterval, pid: pid_t, value: FlClashTelemetry)?
  private var proxyPingSession: (port: Int, session: URLSession)?
  private var controllerSession: URLSession?
  private var inFlightCollect: Task<WidgetsTelemetry, Never>?
  private var inFlightPing: (port: Int, task: Task<Int?, Never>)?

  // Dedicated serial queues: zero thread-pool explosion while preserving "macstage.telemetry.io" contract.
  private static let ioQueue = DispatchQueue(label: "macstage.telemetry.io", qos: .utility)
  private static let actionQueue = DispatchQueue(label: "macstage.telemetry.action", qos: .userInitiated)
  private static let cachedHostPort: mach_port_t = mach_host_self()
  private static let pathAllowed: CharacterSet = { var cs = CharacterSet.urlPathAllowed; cs.remove(charactersIn: "/?#%[]"); return cs }()

  deinit { invalidateSessions() }

  func invalidateSessions() {
    let sessions: (URLSession?, URLSession?) = cacheLock.withLock {
      let s1 = proxyPingSession?.session; proxyPingSession = nil
      let s2 = controllerSession; controllerSession = nil
      return (s1, s2)
    }
    sessions.0?.invalidateAndCancel()
    sessions.1?.invalidateAndCancel()
  }

  static func cpuUsagePercent(prev: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32), curr: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)) -> Double {
    let du = UInt64(curr.user &- prev.user), ds = UInt64(curr.system &- prev.system), di = UInt64(curr.idle &- prev.idle), dn = UInt64(curr.nice &- prev.nice), tot = du + ds + di + dn
    return tot > 0 ? min(100, max(0, Double(du + ds + dn) / Double(tot) * 100)) : 0
  }
  static func encodePathSegment(_ segment: String) -> String { segment.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? segment }
  static func isRateLimited(untilISO: String?, now: Date = Date()) -> Bool { untilISO.flatMap(QuotaParser.parseDate).map { $0 > now } ?? false }
  static func stableHashHex(_ input: String) -> String { TranscriptIncrementalHelper.stableHashHex(input) }
  func invalidateFlClashCache() { cacheLock.withLock { flclashCache = nil } }
  static func shouldProbeFlClash(isInstalled: Bool, isRunning: Bool, configuredPort: Int = 7890, hasConfigFiles: Bool = false) -> Bool { isRunning || isInstalled || hasConfigFiles || ((1..<65536).contains(configuredPort) && configuredPort != 7890) }
  static func shouldProbeMagpie(isInstalled: Bool, isRunning: Bool, configDirExists: Bool) -> Bool { isRunning || isInstalled || configDirExists }

  private func runBlockingIO<T: Sendable>(on queue: DispatchQueue = TelemetryService.ioQueue, _ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { c in queue.async { c.resume(returning: work()) } }
  }

  func collectAllLocalOnly(forceFresh: Bool = false, configuredPort: Int = 7890) -> WidgetsTelemetry {
    WidgetsTelemetry(magpie: collectMagpieTelemetry(), flclash: collectFlClashTelemetry(forceFresh: forceFresh, configuredPort: configuredPort), systemPulse: collectSystemPulse(), timestampMs: Date().timeIntervalSince1970 * 1000)
  }

  func collectAll(forcePing: Bool = false, configuredPort: Int = 7890) async -> WidgetsTelemetry {
    if !forcePing, let existing = cacheLock.withLock({ inFlightCollect }) { return await existing.value }
    let task = Task<WidgetsTelemetry, Never> { [self] in
      let base = await self.runBlockingIO { [self] in self.collectAllLocalOnly(forceFresh: forcePing, configuredPort: configuredPort) }
      var fc = base.flclash
      let nowUp = ProcessInfo.processInfo.systemUptime
      let (lastUp, fails) = self.cacheLock.withLock { (self.lastProxyPingUptime, self.consecutivePingFailures) }
      let pingInterval: TimeInterval = fails >= 2 ? 30.0 : 18.0
      if fc.running && (forcePing || (nowUp - lastUp) >= pingInterval) {
        let ms = await self.measureProxyDelay(port: fc.mixedPort)
        self.cacheLock.withLock {
          self.lastProxyDelayMs = ms
          self.lastProxyPingUptime = ProcessInfo.processInfo.systemUptime
          self.consecutivePingFailures = (ms == nil) ? min(10, self.consecutivePingFailures + 1) : 0
        }
        fc = FlClashTelemetry(running: fc.running, mode: fc.mode, mixedPort: fc.mixedPort, tcpLatencyMs: fc.tcpLatencyMs, proxyDelayMs: ms, systemProxy: fc.systemProxy, tunEnabled: fc.tunEnabled, profileLabel: fc.profileLabel, primaryGroup: fc.primaryGroup, primaryNode: fc.primaryNode, externalController: fc.externalController, groups: fc.groups)
      }
      return WidgetsTelemetry(magpie: base.magpie, flclash: fc, systemPulse: base.systemPulse, timestampMs: Date().timeIntervalSince1970 * 1000)
    }
    if !forcePing { cacheLock.withLock { inFlightCollect = task } }
    let result = await task.value
    if !forcePing { cacheLock.withLock { if inFlightCollect == task { inFlightCollect = nil } } }
    return result
  }

  func collectMagpieTelemetry() -> MagpieTelemetry {
    let run = !NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.magpie).isEmpty
    return (run && Self.shouldProbeMagpie(isInstalled: AppBundleLocator.isInstalled(bundleId: BundleID.magpie), isRunning: run, configDirExists: FileManager.default.fileExists(atPath: "\(homeDir)/.config/magpie"))) ? MagpieTelemetry(online: true) : .empty
  }

  private static func readCappedRegularFile(path: String, maxBytes: Int) -> Data? {
    let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    let size = Int(min(Int64(maxBytes), max(0, Int64(st.st_size))))
    guard size > 0 else { return Data() }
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
    return data
  }

  private static func isRegularFile(_ path: String) -> Bool {
    var st = stat()
    return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
  }

  func collectFlClashTelemetry(forceFresh: Bool = false, configuredPort: Int = 7890) -> FlClashTelemetry {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash)
    let running = !apps.isEmpty, activePid = apps.first?.processIdentifier ?? 0
    let nowUp = ProcessInfo.processInfo.systemUptime
    if !forceFresh, let c = cacheLock.withLock({ flclashCache }), c.value.running == running, c.pid == activePid, (nowUp - c.at) < 15.0 { return c.value }
    let fm = FileManager.default, plistPath = "\(homeDir)/Library/Preferences/com.follow.clash.plist", fcDir = "\(homeDir)/Library/Application Support/com.follow.clash"
    guard Self.shouldProbeFlClash(isInstalled: AppBundleLocator.isInstalled(bundleId: BundleID.flclash), isRunning: running, configuredPort: configuredPort, hasConfigFiles: fm.fileExists(atPath: plistPath) || fm.fileExists(atPath: fcDir)) else {
      cacheLock.withLock { flclashCache = (nowUp, activePid, .empty); lastProxyDelayMs = nil }
      return .empty
    }
    var mixedPort = (1..<65536).contains(configuredPort) ? configuredPort : 7890, mode = "rule", sysProxy = false, tun = false, extCtrl = "", profileId: Int64?, profileLabel = "FlClash", selectedMap: [String: String] = [:]
    if let d = Self.readCappedRegularFile(path: plistPath, maxBytes: 2 * 1024 * 1024),
       let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
       let raw = pl["flutter.config"] as? String,
       let cfg = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
      profileId = (cfg["currentProfileId"] as? Int64) ?? (cfg["currentProfileId"] as? NSNumber)?.int64Value
      if let p = cfg["patchClashConfig"] as? [String: Any] { mixedPort = (p["mixed-port"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? mixedPort; mode = (p["mode"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mode; extCtrl = (p["external-controller"] as? String) ?? "" }
      if let v = cfg["vpnProps"] as? [String: Any] { sysProxy = (v["systemProxy"] as? Bool) ?? false; tun = (v["enable"] as? Bool) ?? false }
    }
    let dbPath = "\(fcDir)/database.sqlite"
    if Self.isRegularFile(dbPath) {
      var db: OpaquePointer?
      defer { if let db { sqlite3_close_v2(db) } }
      if sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle = db {
        sqlite3_busy_timeout(handle, 150)
        var st: OpaquePointer?
        let sql = profileId != nil ? "SELECT id, label, selected_map FROM profiles WHERE id = ? LIMIT 1;" : "SELECT id, label, selected_map FROM profiles LIMIT 20;"
        if sqlite3_prepare_v2(handle, sql, -1, &st, nil) == SQLITE_OK, let stmt = st {
          defer { sqlite3_finalize(stmt) }
          if let pid = profileId { sqlite3_bind_int64(stmt, 1, pid) }
          while sqlite3_step(stmt) == SQLITE_ROW {
            let pid = sqlite3_column_int64(stmt, 0)
            guard profileId == nil || profileId == pid else { continue }
            profileLabel = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "FlClash"
            if let s = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
               let m = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: String] { selectedMap = m }
            break
          }
        }
      }
    }
    var groups = parseClashGroups(yamlPath: profileId.map { "\(fcDir)/profiles/\($0).yaml" }.flatMap { fm.fileExists(atPath: $0) ? $0 : nil } ?? "\(fcDir)/config.yaml", selectedMap: selectedMap)
    if running, activePid > 0, AXIsProcessTrusted(), let bar = extrasMenuBar(pid: activePid) {
      let live = readFlClashMenuMarks(bar: bar, known: Set(groups.map(\.name)))
      if let m = live.mode { mode = m }
      if !live.selected.isEmpty { groups = groups.map { g in live.selected[g.name].flatMap { $0.isEmpty ? nil : FlClashGroup(name: g.name, type: g.type, proxies: g.proxies, selected: $0) } ?? g } }
    }
    let tcp = (running || ((1..<65536).contains(configuredPort) && configuredPort != 7890)) ? probeTcpSync(port: mixedPort) : (false, 0)
    let pref = groups.first { $0.type.lowercased() == "select" } ?? groups.first, pGroup = pref?.name ?? "节点选择"
    var deadSession: URLSession?
    let proxyDelay: Int? = cacheLock.withLock {
      if !running && !tcp.0 {
        lastProxyDelayMs = nil
        consecutivePingFailures = 0
        deadSession = proxyPingSession?.session
        proxyPingSession = nil
        return nil
      }
      return lastProxyDelayMs
    }
    deadSession?.invalidateAndCancel()
    let value = FlClashTelemetry(running: running, mode: mode, mixedPort: mixedPort, tcpLatencyMs: tcp.0 ? tcp.1 : 0, proxyDelayMs: proxyDelay, systemProxy: sysProxy, tunEnabled: tun, profileLabel: profileLabel, primaryGroup: pGroup, primaryNode: pref?.selected ?? selectedMap[pGroup] ?? (running ? "直连/默认" : "离线"), externalController: extCtrl, groups: groups)
    cacheLock.withLock { flclashCache = (ProcessInfo.processInfo.systemUptime, activePid, value) }
    return value
  }

  private func parseClashGroups(yamlPath: String, selectedMap: [String: String]) -> [FlClashGroup] {
    let fd = Darwin.open(yamlPath, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return [] }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return [] }

    let maxReadBytes = 4 * 1024 * 1024
    let chunkSize = 65_536
    var readBuf = [UInt8](repeating: 0, count: chunkSize)
    var lineBuf = Data()
    var totalRead = 0
    var inG = false, inP = false, finishedSection = false
    var out: [FlClashGroup] = [], name: String?, type = "select", proxies: [String] = []
    let q = CharacterSet(charactersIn: " \"'")

    func flush() {
      guard let n = name, !n.isEmpty else { return }
      out.append(FlClashGroup(name: n, type: type, proxies: proxies, selected: selectedMap[n] ?? proxies.first ?? "DIRECT"))
      name = nil; type = "select"; proxies = []; inP = false
    }

    func processLine(_ raw: String) -> Bool {
      let t = raw.trimmingCharacters(in: .whitespaces)
      if !inG { if t == "proxy-groups:" { inG = true }; return true }
      if !raw.hasPrefix(" ") && !raw.hasPrefix("-") && !t.isEmpty && !t.hasPrefix("#") { flush(); return false }
      if t.hasPrefix("- name:") { flush(); name = String(t.dropFirst(7)).trimmingCharacters(in: q) }
      else if t.hasPrefix("name:") && name == nil { name = String(t.dropFirst(5)).trimmingCharacters(in: q) }
      else if name != nil {
        if t.hasPrefix("type:") { inP = false; type = String(t.dropFirst(5)).trimmingCharacters(in: q) }
        else if t == "proxies:" { inP = true }
        else if inP && t.hasPrefix("- ") {
          let p = String(t.dropFirst(2)).trimmingCharacters(in: q)
          if !p.isEmpty && proxies.count < 2048 { proxies.append(p) }
        } else if t.contains(":") { inP = false }
      }
      return out.count < 128
    }

    while totalRead < maxReadBytes && !finishedSection {
      let toRead = min(chunkSize, maxReadBytes - totalRead)
      let n = readBuf.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.read(fd, base, toRead)
      }
      if n < 0 { if errno == EINTR { continue }; break }
      if n == 0 { break }
      totalRead += n
      var start = 0
      for i in 0..<n {
        if readBuf[i] == 0x0A {
          var end = i
          if end > start && readBuf[end - 1] == 0x0D { end -= 1 }
          let line: String
          if lineBuf.isEmpty {
            line = String(decoding: readBuf[start..<end], as: UTF8.self)
          } else {
            if end > start { lineBuf.append(contentsOf: readBuf[start..<end]) }
            if lineBuf.last == 0x0D { lineBuf.removeLast() }
            line = String(decoding: lineBuf, as: UTF8.self)
            lineBuf.removeAll(keepingCapacity: true)
          }
          if !processLine(line) { finishedSection = true; break }
          start = i + 1
        }
      }
      if !finishedSection && start < n {
        if lineBuf.count + (n - start) <= 65_536 {
          lineBuf.append(contentsOf: readBuf[start..<n])
        } else {
          lineBuf.removeAll(keepingCapacity: true)
        }
      }
    }
    if !finishedSection && !lineBuf.isEmpty {
      if lineBuf.last == 0x0D { lineBuf.removeLast() }
      _ = processLine(String(decoding: lineBuf, as: UTF8.self))
    }
    flush()
    return out
  }

  private func extrasMenuBar(pid: pid_t) -> AXUIElement? {
    let el = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(el, seconds: 0.4)
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, "AXExtrasMenuBar" as CFString, &ref) == .success,
          let bar = AXWindowGateway.asAXElement(ref) else { return nil }
    AXWindowGateway.applyTimeout(bar, seconds: 0.35)
    return bar
  }

  private func readFlClashMenuMarks(bar: AXUIElement, known: Set<String>) -> (mode: String?, selected: [String: String]) {
    var mode: String?, sel: [String: String] = [:], parents: [Int: String] = [:]
    let deadline = ProcessInfo.processInfo.systemUptime + 0.45
    AXWindowGateway.walkTree(of: bar, maxNodes: 200, maxDepth: 4) { c, _, d in
      guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
      AXWindowGateway.applyTimeout(c, seconds: 0.2)
      let parent = d > 0 ? parents[d - 1] : nil, t = AXWindowGateway.title(of: c) ?? ""; parents[d] = t.isEmpty ? parent : t
      if !(AXWindowGateway.string(of: c, attribute: kAXMenuItemMarkCharAttribute as CFString) ?? "").isEmpty, !t.isEmpty {
        let l = t.lowercased()
        if l.contains("rule") || l.contains("规则") { mode = "rule" }
        else if l.contains("global") || l.contains("全局") { mode = "global" }
        else if l.contains("direct") || l.contains("直连") { mode = "direct" }
        else if let pt = parent, known.contains(pt) { sel[pt] = t }
      }
      return true
    }
    return (mode, sel)
  }

  private static func findMenuItemBounded(root: AXUIElement, maxDepth: Int = 4, maxNodes: Int = 250, budgetSeconds: TimeInterval = 0.65, predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    let deadline = ProcessInfo.processInfo.systemUptime + budgetSeconds
    var found: AXUIElement?
    AXWindowGateway.walkTree(of: root, maxNodes: maxNodes, maxDepth: maxDepth) { el, _, _ in
      guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
      AXWindowGateway.applyTimeout(el, seconds: 0.25)
      if predicate(el) { found = el; return false }
      return true
    }
    return found
  }

  private func withFlClashBar(_ body: @escaping @Sendable (AXUIElement, NSRunningApplication) -> (Bool, String)) async -> (Bool, String) {
    await runBlockingIO(on: Self.actionQueue) { [self] in
      guard AXIsProcessTrusted() else { return (false, "请先授权「辅助功能」以启用静默切换") }
      guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).first else { return (false, "FlClash 当前未运行") }
      guard let bar = self.extrasMenuBar(pid: app.processIdentifier) else { return (false, "FlClash 状态栏菜单未开启") }
      return body(bar, app)
    }
  }

  private func sharedControllerSession() -> URLSession {
    cacheLock.withLock {
      if let ex = controllerSession { return ex }
      let cfg = URLSessionConfiguration.ephemeral
      cfg.timeoutIntervalForRequest = 1.5
      cfg.timeoutIntervalForResource = 2.0
      cfg.httpMaximumConnectionsPerHost = 2
      cfg.waitsForConnectivity = false
      cfg.urlCache = nil
      cfg.httpCookieStorage = nil
      cfg.httpShouldSetCookies = false
      cfg.connectionProxyDictionary = [:]
      let s = URLSession(configuration: cfg)
      controllerSession = s
      return s
    }
  }

  static func normalizedLoopbackControllerURL(_ rawController: String, groupName: String) -> URL? {
    var trimmed = rawController.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    while trimmed.hasSuffix("/") { trimmed.removeLast() }
    if trimmed.hasPrefix(":") { trimmed = "http://127.0.0.1\(trimmed)" }
    else if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") { trimmed = "http://\(trimmed)" }
    guard var comps = URLComponents(string: trimmed),
          let scheme = comps.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
          let host = comps.host?.lowercased(), !host.isEmpty else { return nil }
    if host == "0.0.0.0" { comps.host = "127.0.0.1" }
    else if host == "::" || host == "[::]" { comps.host = "::1" }
    else if host != "127.0.0.1" && host != "localhost" && host != "::1" && host != "[::1]" { return nil }
    guard let base = comps.url?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else { return nil }
    return URL(string: "\(base)/proxies/\(Self.encodePathSegment(groupName))")
  }

  func selectFlClashProxy(groupName: String, proxyName: String, telemetry: FlClashTelemetry) async -> (Bool, String) {
    if let u = Self.normalizedLoopbackControllerURL(telemetry.externalController, groupName: groupName),
       let body = try? JSONSerialization.data(withJSONObject: ["name": proxyName]) {
      var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
      req.httpMethod = "PUT"; req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = body
      if let (_, r) = try? await sharedControllerSession().data(for: req), ((r as? HTTPURLResponse)?.statusCode ?? 500) < 300 {
        invalidateFlClashCache()
        return (true, "已切换「\(groupName)」→ \(proxyName)")
      }
    }
    return await withFlClashBar { bar, app in
      let root = groupName.isEmpty ? bar : (Self.findMenuItemBounded(root: bar, maxDepth: 4, maxNodes: 220) { AXWindowGateway.title(of: $0) == groupName } ?? bar)
      if let t = Self.findMenuItemBounded(root: root, maxDepth: 4, maxNodes: 250, predicate: { AXWindowGateway.title(of: $0) == proxyName }) {
        AXWindowGateway.applyTimeout(t, seconds: 0.4)
        if AXUIElementPerformAction(t, kAXPressAction as CFString) == .success { return (true, "已将「\(groupName)」切换至 \(proxyName)") }
      }
      DispatchQueue.main.async { app.activate(options: []) }
      return (false, "状态栏未暴露该子菜单，已为您前置 FlClash 面板")
    }
  }

  func selectFlClashMode(_ mode: String) async -> (Bool, String) {
    await withFlClashBar { bar, _ in
      for kw in (mode.lowercased() == "global" ? ["global", "全局"] : (mode.lowercased() == "direct" ? ["direct", "直连"] : ["rule", "规则"])) {
        if let it = Self.findMenuItemBounded(root: bar, maxDepth: 4, maxNodes: 200, predicate: { let t = (AXWindowGateway.title(of: $0) ?? "").lowercased(); return t == kw || t.hasPrefix(kw) }) {
          AXWindowGateway.applyTimeout(it, seconds: 0.4)
          if AXUIElementPerformAction(it, kAXPressAction as CFString) == .success { return (true, "已切换出站模式：\(mode.uppercased())") }
        }
      }
      return (false, "状态栏菜单未提供模式快捷项，请在 FlClash 主窗切换")
    }
  }

  private func probeTcpSync(port: Int) -> (Bool, Int) {
    guard (1..<65536).contains(port) else { return (false, 0) }
    let start = DispatchTime.now().uptimeNanoseconds, sock = socket(AF_INET, SOCK_STREAM, 0)
    guard sock >= 0 else { return (false, 0) }
    defer { close(sock) }
    var noSigPipe: Int32 = 1
    _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    let flags = fcntl(sock, F_GETFL, 0)
    guard flags >= 0, fcntl(sock, F_SETFL, flags | O_NONBLOCK) == 0 else { return (false, 0) }
    var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: in_port_t(UInt16(port).bigEndian), sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0,0,0,0,0,0,0,0))
    let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if rc == 0 { return (true, max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))) }
    guard errno == EINPROGRESS else { return (false, 0) }
    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
    let pr = Darwin.poll(&pfd, 1, 250)
    guard pr > 0, (pfd.revents & Int16(POLLOUT)) != 0, (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) == 0 else { return (false, 0) }
    var soErr: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else { return (false, 0) }
    return (true, max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)))
  }

  private func reusableProxyPingSession(port: Int) -> URLSession {
    var stale: URLSession?
    let session: URLSession = cacheLock.withLock {
      if let ex = proxyPingSession, ex.port == port { return ex.session }
      stale = proxyPingSession?.session
      let cfg = URLSessionConfiguration.ephemeral
      cfg.timeoutIntervalForRequest = 2.0
      cfg.timeoutIntervalForResource = 2.5
      cfg.httpMaximumConnectionsPerHost = 1
      cfg.waitsForConnectivity = false
      cfg.urlCache = nil
      cfg.httpCookieStorage = nil
      cfg.httpShouldSetCookies = false
      cfg.connectionProxyDictionary = [
        kCFNetworkProxiesHTTPEnable as String: 1, kCFNetworkProxiesHTTPProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPPort as String: port,
        kCFNetworkProxiesHTTPSEnable as String: 1, kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPSPort as String: port,
      ]
      let s = URLSession(configuration: cfg)
      proxyPingSession = (port, s)
      return s
    }
    stale?.invalidateAndCancel()
    return session
  }

  func measureProxyDelay(port: Int) async -> Int? {
    guard (1..<65536).contains(port), let u = URL(string: "https://www.gstatic.com/generate_204") else { return nil }
    if let existing = cacheLock.withLock({ inFlightPing?.port == port ? inFlightPing?.task : nil }) {
      return await existing.value
    }
    let task = Task<Int?, Never> { [self] in
      let session = self.reusableProxyPingSession(port: port)
      let start = ProcessInfo.processInfo.systemUptime
      var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2.0)
      req.httpMethod = "HEAD"
      do {
        let (_, r) = try await session.data(for: req)
        guard let c = (r as? HTTPURLResponse)?.statusCode, (200..<400).contains(c) else { return nil }
        return max(1, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
      } catch {
        let dead: URLSession? = self.cacheLock.withLock {
          guard self.proxyPingSession?.session === session else { return nil }
          self.proxyPingSession = nil
          return session
        }
        dead?.invalidateAndCancel()
        return nil
      }
    }
    cacheLock.withLock { inFlightPing = (port, task) }
    let res = await task.value
    cacheLock.withLock { if inFlightPing?.task == task { inFlightPing = nil } }
    return res
  }

  func collectSystemPulse() -> SystemPulse {
    var cpu = host_cpu_load_info(), cCnt = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
    var cpuPct = cacheLock.withLock { lastCpuPercent } ?? 12.0
    if withUnsafeMutablePointer(to: &cpu, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(cCnt)) { host_statistics(Self.cachedHostPort, HOST_CPU_LOAD_INFO, $0, &cCnt) } }) == KERN_SUCCESS {
      let cur = (UInt32(cpu.cpu_ticks.0), UInt32(cpu.cpu_ticks.1), UInt32(cpu.cpu_ticks.2), UInt32(cpu.cpu_ticks.3))
      let prev = cacheLock.withLock { () -> (UInt32, UInt32, UInt32, UInt32)? in let o = lastCpuTicks; lastCpuTicks = cur; return o }
      if let prev {
        let p = Self.cpuUsagePercent(prev: prev, curr: cur)
        if p > 0 { cpuPct = max(0.5, p); cacheLock.withLock { lastCpuPercent = cpuPct } }
      } else {
        var avg: [Double] = [0, 0, 0]
        if getloadavg(&avg, 3) > 0 { cpuPct = min(88, max(3, (avg[0] / Double(max(1, ProcessInfo.processInfo.activeProcessorCount))) * 28)); cacheLock.withLock { lastCpuPercent = cpuPct } }
      }
    }
    let totalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0; var vm = vm_statistics64(), vCnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride), usedGB = totalGB * 0.5
    if withUnsafeMutablePointer(to: &vm, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(vCnt)) { host_statistics64(Self.cachedHostPort, HOST_VM_INFO64, $0, &vCnt) } }) == KERN_SUCCESS { usedGB = min(totalGB, max(0.5, (Double(vm.active_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)) * Double(vm_kernel_page_size) / 1_073_741_824.0)) }
    let memPct = min(100, max(0, (usedGB / max(1, totalGB)) * 100)); return SystemPulse(cpuPercent: cpuPct, usedMemoryGB: usedGB, totalMemoryGB: totalGB, memoryPercent: memPct, pressureLabel: memPct >= 86 ? "高压" : (memPct >= 70 ? "偏高" : "充裕"))
  }
}
