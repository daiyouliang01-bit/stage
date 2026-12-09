import ApplicationServices
import Cocoa
import Darwin
import SQLite3
final class TelemetryService: @unchecked Sendable {
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path, cacheLock = NSLock()
  private var lastProxyDelayMs: Int?, lastProxyPingDate: Date = .distantPast
  private var lastCpuTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?, flclashCache: (at: Date, value: FlClashTelemetry)?
  private static let ioQueue = DispatchQueue(label: "macstage.telemetry.io", qos: .utility, attributes: .concurrent)
  private static let cachedHostPort: mach_port_t = mach_host_self()
  private static let pathAllowed: CharacterSet = { var cs = CharacterSet.urlPathAllowed; cs.remove(charactersIn: "/?#%[]"); return cs }()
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
  private func runBlockingIO<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T { await withCheckedContinuation { c in Self.ioQueue.async { c.resume(returning: work()) } } }
  func collectAllLocalOnly(forceFresh: Bool = false, configuredPort: Int = 7890) -> WidgetsTelemetry {
    WidgetsTelemetry(magpie: collectMagpieTelemetry(), flclash: collectFlClashTelemetry(forceFresh: forceFresh, configuredPort: configuredPort), systemPulse: collectSystemPulse(), timestampMs: Date().timeIntervalSince1970 * 1000)
  }
  func collectAll(forcePing: Bool = false, configuredPort: Int = 7890) async -> WidgetsTelemetry {
    let base = await runBlockingIO { [self] in self.collectAllLocalOnly(forceFresh: forcePing, configuredPort: configuredPort) }; var fc = base.flclash
    if fc.running && (forcePing || Date().timeIntervalSince(cacheLock.withLock { lastProxyPingDate }) >= 12) {
      let ms = await measureProxyDelay(port: fc.mixedPort); cacheLock.withLock { lastProxyDelayMs = ms; lastProxyPingDate = Date() }
      fc = FlClashTelemetry(running: fc.running, mode: fc.mode, mixedPort: fc.mixedPort, tcpLatencyMs: fc.tcpLatencyMs, proxyDelayMs: ms, systemProxy: fc.systemProxy, tunEnabled: fc.tunEnabled, profileLabel: fc.profileLabel, primaryGroup: fc.primaryGroup, primaryNode: fc.primaryNode, externalController: fc.externalController, groups: fc.groups)
    }
    return WidgetsTelemetry(magpie: base.magpie, flclash: fc, systemPulse: base.systemPulse, timestampMs: Date().timeIntervalSince1970 * 1000)
  }
  func collectMagpieTelemetry() -> MagpieTelemetry {
    let run = !NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.magpie).isEmpty
    guard Self.shouldProbeMagpie(isInstalled: AppBundleLocator.isInstalled(bundleId: BundleID.magpie), isRunning: run, configDirExists: FileManager.default.fileExists(atPath: "\(homeDir)/.config/magpie")), run else { return .empty }
    return MagpieTelemetry(online: true, version: "", todayRequests: 0, rateLimitedCount: 0, inTokens: 0, outTokens: 0, cacheReadTokens: 0, avgLatencyMs: 0, quotas: [], routes: [])
  }
  func collectFlClashTelemetry(forceFresh: Bool = false, configuredPort: Int = 7890) -> FlClashTelemetry {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash), running = !apps.isEmpty
    if !forceFresh, let c = cacheLock.withLock({ flclashCache }), c.value.running == running, Date().timeIntervalSince(c.at) < 15 { return c.value }
    let fm = FileManager.default, plistPath = "\(homeDir)/Library/Preferences/com.follow.clash.plist", fcDir = "\(homeDir)/Library/Application Support/com.follow.clash"
    guard Self.shouldProbeFlClash(isInstalled: AppBundleLocator.isInstalled(bundleId: BundleID.flclash), isRunning: running, configuredPort: configuredPort, hasConfigFiles: fm.fileExists(atPath: plistPath) || fm.fileExists(atPath: fcDir)) else { cacheLock.withLock { flclashCache = (Date(), .empty) }; return .empty }
    var mixedPort = (1..<65536).contains(configuredPort) ? configuredPort : 7890, mode = "rule", sysProxy = false, tun = false, extCtrl = "", profileId: Int64?, profileLabel = "FlClash", selectedMap: [String: String] = [:]
    if let d = fm.contents(atPath: plistPath), let pl = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any], let raw = pl["flutter.config"] as? String, let cfg = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
      profileId = (cfg["currentProfileId"] as? Int64) ?? (cfg["currentProfileId"] as? NSNumber)?.int64Value
      if let p = cfg["patchClashConfig"] as? [String: Any] { mixedPort = (p["mixed-port"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? mixedPort; mode = (p["mode"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mode; extCtrl = (p["external-controller"] as? String) ?? "" }
      if let v = cfg["vpnProps"] as? [String: Any] { sysProxy = (v["systemProxy"] as? Bool) ?? false; tun = (v["enable"] as? Bool) ?? false }
    }
    var db: OpaquePointer?, st: OpaquePointer?
    if fm.fileExists(atPath: "\(fcDir)/database.sqlite"), sqlite3_open_v2("\(fcDir)/database.sqlite", &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
      defer { sqlite3_close(db) }
      if sqlite3_prepare_v2(db, "SELECT id, label, selected_map FROM profiles LIMIT 5;", -1, &st, nil) == SQLITE_OK {
        defer { sqlite3_finalize(st) }
        while sqlite3_step(st) == SQLITE_ROW { let pid = sqlite3_column_int64(st, 0); guard profileId == nil || profileId == pid else { continue }; profileLabel = sqlite3_column_text(st, 1).map { String(cString: $0) } ?? "FlClash"; if let s = sqlite3_column_text(st, 2).map({ String(cString: $0) }), let m = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: String] { selectedMap = m }; if profileId == pid { break } }
      }
    }
    var groups = parseClashGroups(yamlPath: profileId.map { "\(fcDir)/profiles/\($0).yaml" }.flatMap { fm.fileExists(atPath: $0) ? $0 : nil } ?? "\(fcDir)/config.yaml", selectedMap: selectedMap)
    if let pid = apps.first?.processIdentifier, AXIsProcessTrusted(), let bar = extrasMenuBar(pid: pid) {
      let live = readFlClashMenuMarks(bar: bar, known: Set(groups.map(\.name))); if let m = live.mode { mode = m }
      if !live.selected.isEmpty { groups = groups.map { g in live.selected[g.name].flatMap { $0.isEmpty ? nil : FlClashGroup(name: g.name, type: g.type, proxies: g.proxies, selected: $0) } ?? g } }
    }
    let tcp = (running || ((1..<65536).contains(configuredPort) && configuredPort != 7890)) ? probeTcpSync(port: mixedPort) : (false, 0)
    let pref = groups.first { $0.type.lowercased() == "select" } ?? groups.first, pGroup = pref?.name ?? "节点选择"
    let value = FlClashTelemetry(running: running, mode: mode, mixedPort: mixedPort, tcpLatencyMs: tcp.0 ? tcp.1 : 0, proxyDelayMs: cacheLock.withLock { lastProxyDelayMs }, systemProxy: sysProxy, tunEnabled: tun, profileLabel: profileLabel, primaryGroup: pGroup, primaryNode: pref?.selected ?? selectedMap[pGroup] ?? (running ? "直连/默认" : "离线"), externalController: extCtrl, groups: groups)
    cacheLock.withLock { flclashCache = (Date(), value) }; return value
  }
  private func parseClashGroups(yamlPath: String, selectedMap: [String: String]) -> [FlClashGroup] {
    guard let content = try? String(contentsOfFile: yamlPath, encoding: .utf8) else { return [] }
    var inG = false, inP = false, out: [FlClashGroup] = [], name: String?, type = "select", proxies: [String] = []; let q = CharacterSet(charactersIn: " \"'")
    func flush() { guard let n = name, !n.isEmpty else { return }; out.append(FlClashGroup(name: n, type: type, proxies: proxies, selected: selectedMap[n] ?? proxies.first ?? "DIRECT")); name = nil; type = "select"; proxies = []; inP = false }
    for raw in content.components(separatedBy: .newlines) {
      let t = raw.trimmingCharacters(in: .whitespaces); if !inG { if t == "proxy-groups:" { inG = true }; continue }
      if !raw.hasPrefix(" ") && !raw.hasPrefix("-") && !t.isEmpty && !t.hasPrefix("#") { flush(); break }
      if t.hasPrefix("- name:") { flush(); name = String(t.dropFirst(7)).trimmingCharacters(in: q) } else if t.hasPrefix("name:") && name == nil { name = String(t.dropFirst(5)).trimmingCharacters(in: q) } else if name != nil { if t.hasPrefix("type:") { inP = false; type = String(t.dropFirst(5)).trimmingCharacters(in: q) } else if t == "proxies:" { inP = true } else if inP && t.hasPrefix("- ") { let p = String(t.dropFirst(2)).trimmingCharacters(in: q); if !p.isEmpty { proxies.append(p) } } else if t.contains(":") { inP = false } }
    }
    flush(); return out
  }
  private func extrasMenuBar(pid: pid_t) -> AXUIElement? { let el = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(el, seconds: 0.6); var ref: CFTypeRef?; return AXUIElementCopyAttributeValue(el, "AXExtrasMenuBar" as CFString, &ref) == .success ? AXWindowGateway.asAXElement(ref) : nil }
  private func readFlClashMenuMarks(bar: AXUIElement, known: Set<String>) -> (mode: String?, selected: [String: String]) {
    var mode: String?, sel: [String: String] = [:]
    func walk(_ el: AXUIElement, _ parent: String?, _ depth: Int) {
      guard depth <= 4 else { return }; var ref: CFTypeRef?; guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] else { return }
      for c in kids { let t = AXWindowGateway.title(of: c) ?? ""; if !(AXWindowGateway.string(of: c, attribute: kAXMenuItemMarkCharAttribute as CFString) ?? "").isEmpty, !t.isEmpty { let l = t.lowercased(); if l.contains("rule") || l.contains("规则") { mode = "rule" } else if l.contains("global") || l.contains("全局") { mode = "global" } else if l.contains("direct") || l.contains("直连") { mode = "direct" } else if let pt = parent, known.contains(pt) { sel[pt] = t } }; walk(c, t.isEmpty ? parent : t, depth + 1) }
    }
    walk(bar, nil, 0); return (mode, sel)
  }
  private func withFlClashBar(_ body: @escaping @Sendable (AXUIElement, NSRunningApplication) -> (Bool, String)) async -> (Bool, String) {
    await runBlockingIO { [self] in guard AXIsProcessTrusted() else { return (false, "请先授权「辅助功能」以启用静默切换") }; guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).first else { return (false, "FlClash 当前未运行") }; guard let bar = self.extrasMenuBar(pid: app.processIdentifier) else { return (false, "FlClash 状态栏菜单未开启") }; return body(bar, app) }
  }
  func selectFlClashProxy(groupName: String, proxyName: String, telemetry: FlClashTelemetry) async -> (Bool, String) {
    if !telemetry.externalController.isEmpty, let u = URL(string: "\(telemetry.externalController.hasPrefix("http") ? telemetry.externalController : "http://\(telemetry.externalController)")/proxies/\(Self.encodePathSegment(groupName))"), let body = try? JSONSerialization.data(withJSONObject: ["name": proxyName]) {
      var req = URLRequest(url: u); req.httpMethod = "PUT"; req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = body
      if let (_, r) = try? await URLSession.shared.data(for: req), ((r as? HTTPURLResponse)?.statusCode ?? 500) < 300 { return (true, "已切换「\(groupName)」→ \(proxyName)") }
    }
    return await withFlClashBar { bar, app in
      let root = groupName.isEmpty ? bar : (AXWindowGateway.findMenuItem(root: bar, maxDepth: 4) { AXWindowGateway.title(of: $0) == groupName } ?? bar)
      if let t = AXWindowGateway.findMenuItem(root: root, maxDepth: 4, predicate: { AXWindowGateway.title(of: $0) == proxyName }), AXUIElementPerformAction(t, kAXPressAction as CFString) == .success { return (true, "已将「\(groupName)」切换至 \(proxyName)") }
      app.activate(options: []); return (false, "状态栏未暴露该子菜单，已为您前置 FlClash 面板")
    }
  }
  func selectFlClashMode(_ mode: String) async -> (Bool, String) {
    await withFlClashBar { bar, _ in
      for kw in (mode.lowercased() == "global" ? ["global", "全局"] : (mode.lowercased() == "direct" ? ["direct", "直连"] : ["rule", "规则"])) { if let it = AXWindowGateway.findMenuItem(root: bar, maxDepth: 4, predicate: { let t = (AXWindowGateway.title(of: $0) ?? "").lowercased(); return t == kw || t.hasPrefix(kw) }), AXUIElementPerformAction(it, kAXPressAction as CFString) == .success { return (true, "已切换出站模式：\(mode.uppercased())") } }
      return (false, "状态栏菜单未提供模式快捷项，请在 FlClash 主窗切换")
    }
  }
  private func probeTcpSync(port: Int) -> (Bool, Int) {
    guard (1..<65536).contains(port) else { return (false, 0) }; let start = DispatchTime.now().uptimeNanoseconds, sock = socket(AF_INET, SOCK_STREAM, 0); guard sock >= 0 else { return (false, 0) }; defer { close(sock) }
    var tv = timeval(tv_sec: 0, tv_usec: 250_000), addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: in_port_t(UInt16(port).bigEndian), sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0,0,0,0,0,0,0,0))
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size)); setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    return (withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0, max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)))
  }
  func measureProxyDelay(port: Int) async -> Int? {
    guard (1..<65536).contains(port), let u = URL(string: "https://www.gstatic.com/generate_204") else { return nil }; let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 2; cfg.timeoutIntervalForResource = 2.5
    cfg.connectionProxyDictionary = [kCFNetworkProxiesHTTPEnable as String: 1, kCFNetworkProxiesHTTPProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPPort as String: port, kCFNetworkProxiesHTTPSEnable as String: 1, kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPSPort as String: port]
    let session = URLSession(configuration: cfg); defer { session.invalidateAndCancel() }; let start = Date(); guard let (_, r) = try? await session.data(from: u), let c = (r as? HTTPURLResponse)?.statusCode, (200..<400).contains(c) else { return nil }; return max(1, Int(Date().timeIntervalSince(start) * 1000))
  }
  func collectSystemPulse() -> SystemPulse {
    var cpu = host_cpu_load_info(), cCnt = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride), cpuPct = 12.0
    if withUnsafeMutablePointer(to: &cpu, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(cCnt)) { host_statistics(Self.cachedHostPort, HOST_CPU_LOAD_INFO, $0, &cCnt) } }) == KERN_SUCCESS {
      let cur = (UInt32(cpu.cpu_ticks.0), UInt32(cpu.cpu_ticks.1), UInt32(cpu.cpu_ticks.2), UInt32(cpu.cpu_ticks.3)), prev = cacheLock.withLock { () -> (UInt32, UInt32, UInt32, UInt32)? in let o = lastCpuTicks; lastCpuTicks = cur; return o }
      if let prev { let p = Self.cpuUsagePercent(prev: prev, curr: cur); if p > 0 { cpuPct = max(0.5, p) } } else { var avg: [Double] = [0, 0, 0]; if getloadavg(&avg, 3) > 0 { cpuPct = min(88, max(3, (avg[0] / Double(max(1, ProcessInfo.processInfo.activeProcessorCount))) * 28)) } }
    }
    let totalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0; var vm = vm_statistics64(), vCnt = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride), usedGB = totalGB * 0.5
    if withUnsafeMutablePointer(to: &vm, { $0.withMemoryRebound(to: integer_t.self, capacity: Int(vCnt)) { host_statistics64(Self.cachedHostPort, HOST_VM_INFO64, $0, &vCnt) } }) == KERN_SUCCESS { usedGB = min(totalGB, max(0.5, (Double(vm.active_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)) * Double(vm_kernel_page_size) / 1_073_741_824.0)) }
    let memPct = min(100, max(0, (usedGB / max(1, totalGB)) * 100)); return SystemPulse(cpuPercent: cpuPct, usedMemoryGB: usedGB, totalMemoryGB: totalGB, memoryPercent: memPct, pressureLabel: memPct >= 86 ? "高压" : (memPct >= 70 ? "偏高" : "充裕"))
  }
}
