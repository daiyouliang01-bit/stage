import ApplicationServices
import Cocoa
import Darwin
import Foundation
import SQLite3

final class TelemetryService: @unchecked Sendable {
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path, cacheLock = NSLock()
  private var lastProxyDelayMs: Int?, lastProxyPingDate: Date = .distantPast
  private var lastCpuTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?
  private var magpieCache: (signature: String, value: MagpieTelemetry)?, flclashCache: (at: Date, value: FlClashTelemetry)?
  private static let flclashCacheTTL: TimeInterval = 15
  /// Dedicated blocking-IO utility queue isolating TCP/SQLite/AX probes off Swift Concurrency's cooperative pool (`BUG-068`).
  private static let ioQueue = DispatchQueue(label: "macstage.telemetry.io", qos: .utility, attributes: .concurrent)

  /// Cached single Mach host port send-right — zero port leaks (`BUG-027`).
  private static let cachedHostPort: mach_port_t = mach_host_self()
  private static let fmtLock = NSLock()
  private static let dayFormatter: DateFormatter = { let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"; return df }()
  private static let isoFormatter = ISO8601DateFormatter()
  private static let pathSegmentAllowed: CharacterSet = { var cs = CharacterSet.urlPathAllowed; cs.remove(charactersIn: "/?#%[]"); return cs }()

  static func cpuUsagePercent(prev: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32),
                              curr: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)) -> Double {
    let du = UInt64(curr.user &- prev.user), ds = UInt64(curr.system &- prev.system)
    let di = UInt64(curr.idle &- prev.idle), dn = UInt64(curr.nice &- prev.nice)
    let total = du + ds + di + dn
    return total > 0 ? min(100.0, max(0.0, Double(du + ds + dn) / Double(total) * 100.0)) : 0.0
  }

  static func encodePathSegment(_ segment: String) -> String { segment.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? segment }

  static func isRateLimited(untilISO: String?, now: Date = Date()) -> Bool {
    guard let untilISO, let untilDate = QuotaParser.parseDate(untilISO) else { return false }
    return untilDate > now
  }

  static func stableHashHex(_ input: String) -> String { TranscriptIncrementalHelper.stableHashHex(input) }
  func invalidateFlClashCache() { cacheLock.withLock { flclashCache = nil } }

  /// Lazy zero-probe gating so general users without FlClash/Magpie trigger 0 localhost probes (`BUG-068`).
  static func shouldProbeFlClash(isInstalled: Bool, isRunning: Bool, configuredPort: Int = 7890, hasConfigFiles: Bool = false) -> Bool {
    isRunning || isInstalled || hasConfigFiles || (configuredPort > 0 && configuredPort < 65536 && configuredPort != 7890)
  }

  static func shouldProbeMagpie(isInstalled: Bool, isRunning: Bool, configDirExists: Bool) -> Bool {
    isRunning || isInstalled || configDirExists
  }

  private func runBlockingIO<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { cont in Self.ioQueue.async { cont.resume(returning: work()) } }
  }

  func collectAllLocalOnly(forceFresh: Bool = false, configuredPort: Int = 7890) -> WidgetsTelemetry {
    WidgetsTelemetry(magpie: collectMagpieTelemetry(), flclash: collectFlClashTelemetry(forceFresh: forceFresh, configuredPort: configuredPort),
                     systemPulse: collectSystemPulse(), timestampMs: Date().timeIntervalSince1970 * 1000.0)
  }

  func collectAll(forcePing: Bool = false, configuredPort: Int = 7890) async -> WidgetsTelemetry {
    let base = await runBlockingIO { [self] in self.collectAllLocalOnly(forceFresh: forcePing, configuredPort: configuredPort) }
    var fc = base.flclash
    if fc.running && (forcePing || Date().timeIntervalSince(cacheLock.withLock { lastProxyPingDate }) >= 12.0) {
      let measured = await measureProxyDelay(port: fc.mixedPort)
      cacheLock.withLock { lastProxyDelayMs = measured; lastProxyPingDate = Date() }
      fc = FlClashTelemetry(running: fc.running, mode: fc.mode, mixedPort: fc.mixedPort, tcpLatencyMs: fc.tcpLatencyMs, proxyDelayMs: measured,
                            systemProxy: fc.systemProxy, tunEnabled: fc.tunEnabled, profileLabel: fc.profileLabel, primaryGroup: fc.primaryGroup,
                            primaryNode: fc.primaryNode, externalController: fc.externalController, groups: fc.groups)
    }
    return WidgetsTelemetry(magpie: base.magpie, flclash: fc, systemPulse: base.systemPulse, timestampMs: Date().timeIntervalSince1970 * 1000.0)
  }

  func collectMagpieTelemetry() -> MagpieTelemetry {
    let mpDir = "\(homeDir)/.config/magpie", fm = FileManager.default
    let dirExists = fm.fileExists(atPath: mpDir)
    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.magpie).isEmpty
    guard Self.shouldProbeMagpie(isInstalled: AppBundleLocator.isInstalled(bundleId: BundleID.magpie), isRunning: running, configDirExists: dirExists) else { return .empty }
    guard dirExists else {
      return running ? MagpieTelemetry(online: true, version: "", todayRequests: 0, rateLimitedCount: 0, inTokens: 0, outTokens: 0, cacheReadTokens: 0, avgLatencyMs: 0, quotas: [], routes: []) : .empty
    }
    let sig = ([String(Int(Date().timeIntervalSince1970 / 20))] + ["gateway.json", "rests.json", "quotas.json", "credits-daily.json", "usage.jsonl"].map {
      let a = try? fm.attributesOfItem(atPath: "\(mpDir)/\($0)")
      return "\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\((a?[.size] as? NSNumber)?.int64Value ?? 0)"
    }).joined(separator: "|")
    if let c = cacheLock.withLock({ magpieCache }), c.signature == sig { return c.value }
    let value = collectMagpieTelemetryUncached(mpDir: mpDir)
    cacheLock.withLock { magpieCache = (sig, value) }
    return value
  }

  private func readJSON(_ path: String) -> [String: Any]? {
    FileManager.default.contents(atPath: path).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
  }

  private func collectMagpieTelemetryUncached(mpDir: String) -> MagpieTelemetry {
    let fm = FileManager.default; guard fm.fileExists(atPath: mpDir) else { return .empty }
    var online = false, version = ""
    if let gw = readJSON("\(mpDir)/gateway.json") {
      version = (gw["version"] as? String) ?? ""; if let pid = gw["pid"] as? Int32, pid > 0 { online = (kill(pid, 0) == 0) }
    }
    if !online { online = !NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.magpie).isEmpty }
    let now = Date(); var rateLimited = Set<String>(), quotas: [MagpieQuotaItem] = []
    for (k, v) in readJSON("\(mpDir)/rests.json") ?? [:] { if let d = v as? [String: Any], Self.isRateLimited(untilISO: d["until"] as? String, now: now) { rateLimited.insert(k.lowercased()) } }
    if let qData = fm.contents(atPath: "\(mpDir)/quotas.json") {
      for acc in QuotaParser.parse(qData).prefix(12) {
        guard let win = acc.windows.first(where: { $0.usedPercent > 0 }) ?? acc.windows.first else { continue }
        let resetsISO = win.resetsAt.map { d in Self.fmtLock.withLock { Self.isoFormatter.string(from: d) } }
        let disp = win.display ?? String(format: "已用 %.0f%% · 余 %.0f%%", win.usedPercent, max(0.0, 100.0 - win.usedPercent))
        quotas.append(MagpieQuotaItem(id: acc.id, provider: acc.provider, name: acc.name, user: acc.user, windowLabel: win.label, usedPercent: win.usedPercent, displayText: disp, resetsAt: resetsISO, isRateLimited: win.usedPercent >= 99.5 || rateLimited.contains(acc.provider.lowercased())))
      }
    }
    if let cObj = readJSON("\(mpDir)/credits-daily.json") {
      let credits = cObj.compactMap { k, v -> (key: String, at: Date, used: Double, total: Double)? in
        guard let l = (v as? [String: Any])?["last"] as? [String: Any], let u = l["used"] as? Double, let t = l["total"] as? Double, u.isFinite, t.isFinite, t > 0 else { return nil }
        return (k, (l["at"] as? String).flatMap(QuotaParser.parseDate) ?? .distantPast, u, t)
      }.sorted { $0.at != $1.at ? $0.at > $1.at : $0.key < $1.key }
      for ce in credits.prefix(4) {
        let p = ce.key.split(separator: "|").map(String.init), prov = p.first ?? ce.key, usr = p.count > 1 ? p[1] : "", pct = min(100.0, max(0.0, (ce.used / ce.total) * 100.0))
        if !quotas.contains(where: { $0.provider == prov && $0.user == usr }) {
          quotas.append(MagpieQuotaItem(id: "credit-\(ce.key)", provider: prov, name: prov, user: usr, windowLabel: p.count > 2 ? p[2] : "本轮额度", usedPercent: pct, displayText: String(format: "%.0f / %.0f (%.0f%%)", ce.used, ce.total, pct), resetsAt: nil, isRateLimited: pct >= 99.5))
        }
      }
    }
    let today = Self.fmtLock.withLock { Self.dayFormatter.string(from: now) }
    var todayReqs = 0, rlCount = 0, inTok = 0, outTok = 0, cacheTok = 0, latSum = 0, latCnt = 0, routes: [MagpieRouteEvent] = []
    func strId(_ v: Any?) -> String? { (v as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (v as? NSNumber)?.stringValue }
    func hhmm(_ iso: String) -> String { iso.firstIndex(of: "T").map { String(iso[iso.index(after: $0)...].prefix(5)) } ?? "--:--" }
    for line in FileTailReader.readTailLines(path: "\(mpDir)/usage.jsonl", maxBytes: 196_608) {
      guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
      let t = (obj["t"] as? String) ?? "", st = (obj["status"] as? Int) ?? 0, ms = (obj["ms"] as? Int) ?? 0
      let i = (obj["in"] as? Int) ?? 0, o = (obj["out"] as? Int) ?? 0, c = (obj["cache_read"] as? Int) ?? 0
      if t.hasPrefix(today) { todayReqs += 1; inTok += i; outTok += o; cacheTok += c; if st == 429 || st == 402 { rlCount += 1 }; if ms > 0 { latSum += ms; latCnt += 1 } }
      let model = ((obj["req"] as? String) ?? (obj["model"] as? String) ?? "unknown").replacingOccurrences(of: "group/", with: "")
      routes.append(MagpieRouteEvent(id: "\(strId(obj["route_id"]) ?? Self.stableHashHex(line))-\(t)", timeLabel: hhmm(t), agent: (obj["agent"] as? String) ?? "client", model: model, provider: (obj["provider"] as? String) ?? "-", status: st, latencyMs: ms, totalTokens: i + o + c))
    }
    let rtPath = "\(mpDir)/routing/\(today).jsonl"
    if fm.fileExists(atPath: rtPath) && routes.count < 8 {
      for line in FileTailReader.readTailLines(path: rtPath, maxBytes: 65_536) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
        let hm = hhmm((obj["time"] as? String) ?? ""), model = ((obj["model"] as? String) ?? "model").replacingOccurrences(of: "group/", with: "")
        guard !routes.contains(where: { $0.timeLabel == hm && $0.model == model }) else { continue }
        routes.append(MagpieRouteEvent(id: "rt-\(strId(obj["id"]) ?? Self.stableHashHex(line))", timeLabel: hm, agent: (obj["agent"] as? String) ?? "agent", model: model, provider: (obj["provider"] as? String) ?? "-", status: (obj["status"] as? Int) ?? 0, latencyMs: (obj["ms"] as? Int) ?? 0, totalTokens: 0))
      }
    }
    return MagpieTelemetry(online: online, version: version, todayRequests: todayReqs, rateLimitedCount: rlCount, inTokens: inTok, outTokens: outTok, cacheReadTokens: cacheTok, avgLatencyMs: latCnt > 0 ? latSum / latCnt : 0, quotas: Array(quotas.prefix(8)), routes: Array(routes.suffix(14).reversed()))
  }

  func collectFlClashTelemetry(forceFresh: Bool = false, configuredPort: Int = 7890) -> FlClashTelemetry {
    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).isEmpty
    if !forceFresh, let c = cacheLock.withLock({ flclashCache }), c.value.running == running, Date().timeIntervalSince(c.at) < Self.flclashCacheTTL { return c.value }
    let value = collectFlClashTelemetryUncached(configuredPort: configuredPort)
    cacheLock.withLock { flclashCache = (Date(), value) }
    return value
  }

  private func collectFlClashTelemetryUncached(configuredPort: Int) -> FlClashTelemetry {
    let fm = FileManager.default
    let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash), running = !runningApps.isEmpty
    let plistPath = "\(homeDir)/Library/Preferences/com.follow.clash.plist"
    let fcDir = "\(homeDir)/Library/Application Support/com.follow.clash"
    let hasFiles = fm.fileExists(atPath: plistPath) || fm.fileExists(atPath: fcDir)
    let installed = AppBundleLocator.isInstalled(bundleId: BundleID.flclash)
    guard Self.shouldProbeFlClash(isInstalled: installed, isRunning: running, configuredPort: configuredPort, hasConfigFiles: hasFiles) else {
      return .empty
    }
    var mixedPort = (configuredPort > 0 && configuredPort < 65536) ? configuredPort : 7890
    var mode = "rule", systemProxy = false, tunEnabled = false, extCtrl = "", currentProfileId: Int64?

    if let pData = fm.contents(atPath: plistPath),
       let plist = try? PropertyListSerialization.propertyList(from: pData, options: [], format: nil) as? [String: Any],
       let rawStr = plist["flutter.config"] as? String,
       let fcfg = (try? JSONSerialization.jsonObject(with: Data(rawStr.utf8))) as? [String: Any] {
      currentProfileId = (fcfg["currentProfileId"] as? Int64) ?? (fcfg["currentProfileId"] as? NSNumber)?.int64Value
      if let p = fcfg["patchClashConfig"] as? [String: Any] {
        if let mp = p["mixed-port"] as? Int, mp > 0 { mixedPort = mp }
        if let m = p["mode"] as? String, !m.isEmpty { mode = m }
        if let ec = p["external-controller"] as? String { extCtrl = ec }
      }
      if let v = fcfg["vpnProps"] as? [String: Any] {
        systemProxy = (v["systemProxy"] as? Bool) ?? systemProxy; tunEnabled = (v["enable"] as? Bool) ?? tunEnabled
      }
    }

    var profileLabel = "FlClash", selectedMap: [String: String] = [:], db: OpaquePointer?
    if fm.fileExists(atPath: "\(fcDir)/database.sqlite"),
       sqlite3_open_v2("\(fcDir)/database.sqlite", &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
      defer { sqlite3_close(db) }
      var stmt: OpaquePointer?
      if sqlite3_prepare_v2(db, "SELECT id, label, selected_map FROM profiles LIMIT 5;", -1, &stmt, nil) == SQLITE_OK {
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
          let pid = sqlite3_column_int64(stmt, 0); guard currentProfileId == nil || currentProfileId == pid else { continue }
          profileLabel = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "FlClash"
          if let sel = sqlite3_column_text(stmt, 2).map({ String(cString: $0) }),
             let map = (try? JSONSerialization.jsonObject(with: Data(sel.utf8))) as? [String: String] { selectedMap = map }
          if currentProfileId == pid { break }
        }
      }
    }

    let profYaml = currentProfileId.map { "\(fcDir)/profiles/\($0).yaml" }
    let yamlPath = profYaml.flatMap { fm.fileExists(atPath: $0) ? $0 : nil } ?? "\(fcDir)/config.yaml"
    var groups = parseClashProxyGroups(yamlPath: yamlPath, selectedMap: selectedMap)
    if let pid = runningApps.first?.processIdentifier, AXIsProcessTrusted() {
      let live = readFlClashLiveMenuMarks(pid: pid, knownGroups: Set(groups.map(\.name)))
      if let m = live.mode { mode = m }
      if !live.selectedByGroup.isEmpty {
        groups = groups.map { g in live.selectedByGroup[g.name].flatMap { $0.isEmpty ? nil : FlClashGroup(name: g.name, type: g.type, proxies: g.proxies, selected: $0) } ?? g }
      }
    }
    let shouldTcp = running || (configuredPort > 0 && configuredPort < 65536 && configuredPort != 7890)
    let tcp = shouldTcp ? probeTcpSync(port: mixedPort) : (online: false, latencyMs: 0)
    let pref = groups.first(where: { $0.type.lowercased() == "select" }) ?? groups.first
    let pGroup = pref?.name ?? "节点选择", pNode = pref?.selected ?? selectedMap[pGroup] ?? (running ? "直连/默认" : "离线")
    return FlClashTelemetry(running: running, mode: mode, mixedPort: mixedPort, tcpLatencyMs: tcp.online ? tcp.latencyMs : 0,
                            proxyDelayMs: cacheLock.withLock { lastProxyDelayMs }, systemProxy: systemProxy, tunEnabled: tunEnabled,
                            profileLabel: profileLabel, primaryGroup: pGroup, primaryNode: pNode, externalController: extCtrl, groups: groups)
  }

  private func parseClashProxyGroups(yamlPath: String, selectedMap: [String: String]) -> [FlClashGroup] {
    guard let content = try? String(contentsOfFile: yamlPath, encoding: .utf8) else { return [] }
    var inGroups = false, inProxies = false, groups: [FlClashGroup] = [], curName: String?, curType = "select", curProxies: [String] = []
    let q = CharacterSet(charactersIn: " \"'")
    func flush() { guard let n = curName, !n.isEmpty else { return }; groups.append(FlClashGroup(name: n, type: curType, proxies: curProxies, selected: selectedMap[n] ?? curProxies.first ?? "DIRECT")); curName = nil; curType = "select"; curProxies = []; inProxies = false }
    for raw in content.components(separatedBy: .newlines) {
      let t = raw.trimmingCharacters(in: .whitespaces)
      if !inGroups { if t == "proxy-groups:" { inGroups = true }; continue }
      if !raw.hasPrefix(" ") && !raw.hasPrefix("-") && !t.isEmpty && !t.hasPrefix("#") { flush(); break }
      if t.hasPrefix("- name:") { flush(); curName = String(t.dropFirst(7)).trimmingCharacters(in: q) }
      else if t.hasPrefix("name:") && curName == nil { curName = String(t.dropFirst(5)).trimmingCharacters(in: q) }
      else if curName != nil {
        if t.hasPrefix("type:") { inProxies = false; curType = String(t.dropFirst(5)).trimmingCharacters(in: q) }
        else if t == "proxies:" { inProxies = true }
        else if inProxies && t.hasPrefix("- ") { let p = String(t.dropFirst(2)).trimmingCharacters(in: q); if !p.isEmpty { curProxies.append(p) } }
        else if t.contains(":") { inProxies = false }
      }
    }
    flush(); return groups
  }

  private func extrasMenuBar(pid: pid_t) -> AXUIElement? {
    let appEl = AXUIElementCreateApplication(pid); AXWindowGateway.applyTimeout(appEl, seconds: 0.6)
    var ref: CFTypeRef?; return AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &ref) == .success ? AXWindowGateway.asAXElement(ref) : nil
  }

  private func readFlClashLiveMenuMarks(pid: pid_t, knownGroups: Set<String>) -> (mode: String?, selectedByGroup: [String: String]) {
    guard let bar = extrasMenuBar(pid: pid) else { return (nil, [:]) }
    var foundMode: String?, selected: [String: String] = [:]
    func walk(_ el: AXUIElement, parent: String?, depth: Int) {
      guard depth <= 4 else { return }; var ref: CFTypeRef?
      guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let kids = ref as? [AXUIElement] else { return }
      for child in kids {
        let title = AXWindowGateway.title(of: child) ?? ""
        if !(AXWindowGateway.string(of: child, attribute: kAXMenuItemMarkCharAttribute as CFString) ?? "").isEmpty, !title.isEmpty {
          let l = title.lowercased()
          if l.contains("rule") || l.contains("规则") { foundMode = "rule" } else if l.contains("global") || l.contains("全局") { foundMode = "global" } else if l.contains("direct") || l.contains("直连") { foundMode = "direct" } else if let pt = parent, knownGroups.contains(pt) { selected[pt] = title }
        }
        walk(child, parent: title.isEmpty ? parent : title, depth: depth + 1)
      }
    }
    walk(bar, parent: nil, depth: 0); return (foundMode, selected)
  }

  func selectFlClashProxy(groupName: String, proxyName: String, telemetry: FlClashTelemetry) async -> (Bool, String) {
    if !telemetry.externalController.isEmpty {
      let host = telemetry.externalController.hasPrefix("http") ? telemetry.externalController : "http://\(telemetry.externalController)"
      if let url = URL(string: "\(host)/proxies/\(Self.encodePathSegment(groupName))"), let body = try? JSONSerialization.data(withJSONObject: ["name": proxyName]) {
        var req = URLRequest(url: url); req.httpMethod = "PUT"; req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = body
        if let (_, resp) = try? await URLSession.shared.data(for: req), ((resp as? HTTPURLResponse)?.statusCode ?? 500) < 300 {
          return (true, "已通过核心控制接口切换「\(groupName)」→ \(proxyName)")
        }
      }
    }
    return await runBlockingIO { [self] in
      guard AXIsProcessTrusted() else { return (false, "请先授权「辅助功能」以启用底座一键静默切换节点") }
      guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).first else { return (false, "FlClash 当前未运行") }
      guard let bar = self.extrasMenuBar(pid: app.processIdentifier) else { return (false, "FlClash 状态栏未开启，请先点击图标或在 FlClash 面板内切换") }
      let root = groupName.isEmpty ? bar : (AXWindowGateway.findMenuItem(root: bar, maxDepth: 4) { AXWindowGateway.title(of: $0) == groupName } ?? bar)
      if let target = AXWindowGateway.findMenuItem(root: root, maxDepth: 4, predicate: { AXWindowGateway.title(of: $0) == proxyName }),
         AXUIElementPerformAction(target, kAXPressAction as CFString) == .success { return (true, "已将「\(groupName)」切换至 \(proxyName)") }
      app.activate(options: []); return (false, "状态栏未暴露该子菜单，已为您前置 FlClash 面板")
    }
  }

  func selectFlClashMode(_ mode: String) async -> (Bool, String) {
    await runBlockingIO { [self] in
      guard AXIsProcessTrusted(), let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).first else { return (false, "需开启「辅助功能」权限以静默切换模式") }
      guard let bar = self.extrasMenuBar(pid: app.processIdentifier) else { return (false, "未能访问 FlClash 状态栏菜单") }
      let kws = mode.lowercased() == "global" ? ["global", "全局"] : (mode.lowercased() == "direct" ? ["direct", "直连"] : ["rule", "规则"])
      for kw in kws {
        if let item = AXWindowGateway.findMenuItem(root: bar, maxDepth: 4, predicate: { let t = (AXWindowGateway.title(of: $0) ?? "").lowercased(); return t == kw || t.hasPrefix(kw) }),
           AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { return (true, "已切换出站模式：\(mode.uppercased())") }
      }
      return (false, "状态栏菜单未提供模式快捷项，请在 FlClash 主窗切换")
    }
  }

  private func probeTcpSync(port: Int) -> (online: Bool, latencyMs: Int) {
    guard port > 0 && port < 65536 else { return (false, 0) }
    let start = DispatchTime.now().uptimeNanoseconds, sock = socket(AF_INET, SOCK_STREAM, 0); guard sock >= 0 else { return (false, 0) }
    defer { close(sock) }
    var tv = timeval(tv_sec: 0, tv_usec: 250_000)
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                           sin_port: in_port_t(UInt16(port).bigEndian), sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0,0,0,0,0,0,0,0))
    let res = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    return (res == 0, max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)))
  }

  func measureProxyDelay(port: Int) async -> Int? {
    guard port > 0 && port < 65536, let url = URL(string: "https://www.gstatic.com/generate_204") else { return nil }
    let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 2.0; cfg.timeoutIntervalForResource = 2.5
    cfg.connectionProxyDictionary = [
      kCFNetworkProxiesHTTPEnable as String: 1, kCFNetworkProxiesHTTPProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPPort as String: port,
      kCFNetworkProxiesHTTPSEnable as String: 1, kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1", kCFNetworkProxiesHTTPSPort as String: port,
    ]
    let session = URLSession(configuration: cfg); defer { session.invalidateAndCancel() }
    let start = Date()
    guard let (_, resp) = try? await session.data(from: url), let code = (resp as? HTTPURLResponse)?.statusCode, (200..<400).contains(code) else { return nil }
    return max(1, Int(Date().timeIntervalSince(start) * 1000.0))
  }

  func collectSystemPulse() -> SystemPulse {
    var cpuLoad = host_cpu_load_info(), cpuCount = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
    let cpuRes = withUnsafeMutablePointer(to: &cpuLoad) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) { host_statistics(Self.cachedHostPort, HOST_CPU_LOAD_INFO, $0, &cpuCount) } }
    var cpuPercent = 12.0
    if cpuRes == KERN_SUCCESS {
      let curr = (user: UInt32(cpuLoad.cpu_ticks.0), system: UInt32(cpuLoad.cpu_ticks.1), idle: UInt32(cpuLoad.cpu_ticks.2), nice: UInt32(cpuLoad.cpu_ticks.3))
      let prev = cacheLock.withLock { () -> (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)? in let o = lastCpuTicks; lastCpuTicks = curr; return o }
      if let prev { let pct = Self.cpuUsagePercent(prev: prev, curr: curr); if pct > 0 { cpuPercent = max(0.5, pct) } }
      else { var avg: [Double] = [0, 0, 0]; if getloadavg(&avg, 3) > 0 { cpuPercent = min(88.0, max(3.0, (avg[0] / Double(max(1, ProcessInfo.processInfo.activeProcessorCount))) * 28.0)) } }
    }
    let totalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
    var vmStats = vm_statistics64(), vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    let vmRes = withUnsafeMutablePointer(to: &vmStats) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { host_statistics64(Self.cachedHostPort, HOST_VM_INFO64, $0, &vmCount) } }
    var usedGB = totalGB * 0.5
    if vmRes == KERN_SUCCESS {
      let bytes = (Double(vmStats.active_count) + Double(vmStats.wire_count) + Double(vmStats.compressor_page_count)) * Double(vm_kernel_page_size)
      usedGB = min(totalGB, max(0.5, bytes / 1_073_741_824.0))
    }
    let memPct = min(100.0, max(0.0, (usedGB / max(1.0, totalGB)) * 100.0))
    return SystemPulse(cpuPercent: cpuPercent, usedMemoryGB: usedGB, totalMemoryGB: totalGB, memoryPercent: memPct,
                       pressureLabel: memPct >= 86.0 ? "高压" : (memPct >= 70.0 ? "偏高" : "充裕"))
  }
}
