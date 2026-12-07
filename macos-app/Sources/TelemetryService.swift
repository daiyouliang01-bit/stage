import ApplicationServices
import Cocoa
import Darwin
import Foundation
import SQLite3

final class TelemetryService {
  private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
  private var lastProxyDelayMs: Int? = nil
  private var lastProxyPingDate: Date = .distantPast
  private var lastCpuTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)? = nil

  // 遥测缓存：Magpie 按文件签名、FlClash 按 15s TTL，避免每 3s 重解析 JSON / YAML / SQLite 和遍历菜单栏 AX
  private let cacheLock = NSLock()
  private var magpieCache: (signature: String, value: MagpieTelemetry)?
  private var flclashCache: (at: Date, value: FlClashTelemetry)?
  private static let flclashCacheTTL: TimeInterval = 15

  /// 切换 FlClash 模式 / 节点后调用，下一次采集读最新状态
  func invalidateFlClashCache() {
    cacheLock.lock()
    flclashCache = nil
    cacheLock.unlock()
  }

  func collectAllLocalOnly(forceFresh: Bool = false) -> WidgetsTelemetry {
    let magpie = collectMagpieTelemetry()
    let flclash = collectFlClashTelemetry(forceFresh: forceFresh)
    let systemPulse = collectSystemPulse()
    return WidgetsTelemetry(
      magpie: magpie,
      flclash: flclash,
      systemPulse: systemPulse,
      timestampMs: Date().timeIntervalSince1970 * 1000.0
    )
  }

  func collectAll(forcePing: Bool = false) async -> WidgetsTelemetry {
    let base = collectAllLocalOnly(forceFresh: forcePing)
    var flclash = base.flclash
    let now = Date()
    let lastPing = cacheLock.withLock { lastProxyPingDate }
    if flclash.running && (forcePing || now.timeIntervalSince(lastPing) >= 12.0) {
      let measured = await measureProxyDelay(port: flclash.mixedPort)
      cacheLock.withLock {
        lastProxyDelayMs = measured
        lastProxyPingDate = Date()
      }
      flclash = FlClashTelemetry(
        running: flclash.running,
        mode: flclash.mode,
        mixedPort: flclash.mixedPort,
        tcpLatencyMs: flclash.tcpLatencyMs,
        proxyDelayMs: measured,
        systemProxy: flclash.systemProxy,
        tunEnabled: flclash.tunEnabled,
        profileLabel: flclash.profileLabel,
        primaryGroup: flclash.primaryGroup,
        primaryNode: flclash.primaryNode,
        externalController: flclash.externalController,
        groups: flclash.groups
      )
    }

    return WidgetsTelemetry(
      magpie: base.magpie,
      flclash: flclash,
      systemPulse: base.systemPulse,
      timestampMs: Date().timeIntervalSince1970 * 1000.0
    )
  }

  // MARK: - Magpie Read-Only Telemetry (Never calls 127.0.0.1:3425, never reads secrets/prompts)
  func collectMagpieTelemetry() -> MagpieTelemetry {
    let sig = magpieSignature()
    cacheLock.lock()
    if let c = magpieCache, c.signature == sig {
      cacheLock.unlock()
      return c.value
    }
    cacheLock.unlock()
    let value = collectMagpieTelemetryUncached()
    cacheLock.lock()
    magpieCache = (sig, value)
    cacheLock.unlock()
    return value
  }

  /// 关键文件的修改时间 + 大小，外加 20s 时间桶（覆盖 routing 日志、跨日、网关在线状态）
  private func magpieSignature() -> String {
    let mpDir = "\(homeDir)/.config/magpie"
    var parts = [String(Int(Date().timeIntervalSince1970 / 20))]
    for name in ["gateway.json", "rests.json", "quotas.json", "credits-daily.json", "usage.jsonl"] {
      let attrs = try? FileManager.default.attributesOfItem(atPath: "\(mpDir)/\(name)")
      let m = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
      let s = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
      parts.append("\(m):\(s)")
    }
    return parts.joined(separator: "|")
  }

  private func collectMagpieTelemetryUncached() -> MagpieTelemetry {
    let mpDir = "\(homeDir)/.config/magpie"
    guard FileManager.default.fileExists(atPath: mpDir) else {
      return .empty
    }

    var online = false
    var version = ""
    if let gwData = FileManager.default.contents(atPath: "\(mpDir)/gateway.json"),
       let gwObj = try? JSONSerialization.jsonObject(with: gwData) as? [String: Any] {
      version = (gwObj["version"] as? String) ?? ""
      if let pidNum = gwObj["pid"] as? Int32, pidNum > 0 {
        online = (kill(pidNum, 0) == 0)
      }
    }
    if !online {
      online = !NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.magpie).isEmpty
    }

    // 1. Parse rests.json for active rate-limited keys
    var rateLimitedProviders = Set<String>()
    let nowISO = ISO8601DateFormatter().string(from: Date())
    if let restsData = FileManager.default.contents(atPath: "\(mpDir)/rests.json"),
       let restsObj = try? JSONSerialization.jsonObject(with: restsData) as? [String: Any] {
      for (key, val) in restsObj {
        if let dict = val as? [String: Any],
           let until = dict["until"] as? String,
           until > nowISO {
          rateLimitedProviders.insert(key.lowercased())
        }
      }
    }

    // 2. Parse quotas.json (sorted by most recent `at`)
    var quotas: [MagpieQuotaItem] = []
    if let qData = FileManager.default.contents(atPath: "\(mpDir)/quotas.json"),
       let qObj = try? JSONSerialization.jsonObject(with: qData) as? [String: Any] {
      var entries: [(key: String, at: String, quota: [String: Any])] = []
      for (k, v) in qObj {
        if let d = v as? [String: Any], let q = d["quota"] as? [String: Any] {
          entries.append((k, (d["at"] as? String) ?? "", q))
        }
      }
      entries.sort { $0.at > $1.at }

      for item in entries.prefix(12) {
        let provider = (item.quota["provider"] as? String) ?? item.key
        let rawName = ((item.quota["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? provider.capitalized : rawName
        let user = (item.quota["user"] as? String) ?? ""
        let windows = ((item.quota["windows"] as? [[String: Any]]) ?? []).filter { ($0["text"] as? Bool) != true }
        // Prefer primary meaningful numeric window
        if let win = windows.first(where: {
          let amt = $0["amount"] as? Double
          let lim = $0["limit"] as? Double
          let u = ($0["used"] as? Double) ?? 0
          return (amt != nil && lim != nil) || u > 0
        }) ?? windows.first {
          let winLabel = (win["name"] as? String) ?? "额度"
          let rawUsed = (win["used"] as? Double) ?? Double((win["used"] as? Int) ?? 0)
          let amount = win["amount"] as? Double
          let limit = win["limit"] as? Double
          var usedPct = rawUsed
          if let amount, let limit, limit > 0, usedPct == 0 {
            usedPct = (amount / limit) * 100.0
          }
          usedPct = min(100.0, max(0.0, usedPct))
          let display: String = {
            if let disp = win["display"] as? String, !disp.isEmpty { return disp }
            if let amount, let limit, limit > 0 {
              return String(format: "%.0f / %.0f (%.0f%%)", amount, limit, usedPct)
            }
            return String(format: "已用 %.0f%% · 余 %.0f%%", usedPct, max(0.0, 100.0 - usedPct))
          }()
          let resetsAt = win["resetsAt"] as? String
          let isLimited = usedPct >= 99.5 || rateLimitedProviders.contains(provider.lowercased())
          quotas.append(
            MagpieQuotaItem(
              id: item.key,
              provider: provider,
              name: name,
              user: user,
              windowLabel: winLabel,
              usedPercent: usedPct,
              displayText: display,
              resetsAt: resetsAt,
              isRateLimited: isLimited
            )
          )
        }
      }
    }

    // 3. Parse credits-daily.json (autoclaw-cn / kiro / qoder active cycle)
    if let cData = FileManager.default.contents(atPath: "\(mpDir)/credits-daily.json"),
       let cObj = try? JSONSerialization.jsonObject(with: cData) as? [String: Any] {
      var creditEntries: [(key: String, at: String, used: Double, total: Double)] = []
      for (k, v) in cObj {
        if let d = v as? [String: Any],
           let last = d["last"] as? [String: Any],
           let used = last["used"] as? Double,
           let total = last["total"] as? Double,
           total > 0 {
          creditEntries.append((k, (last["at"] as? String) ?? "", used, total))
        }
      }
      creditEntries.sort { $0.at > $1.at }
      for ce in creditEntries.prefix(4) {
        let parts = ce.key.split(separator: "|").map(String.init)
        let prov = parts.first ?? ce.key
        let usr = parts.count > 1 ? parts[1] : ""
        let pct = min(100.0, max(0.0, (ce.used / ce.total) * 100.0))
        if !quotas.contains(where: { $0.provider == prov && $0.user == usr }) {
          quotas.append(
            MagpieQuotaItem(
              id: "credit-\(ce.key)",
              provider: prov,
              name: prov,
              user: usr,
              windowLabel: parts.count > 2 ? parts[2] : "本轮额度",
              usedPercent: pct,
              displayText: String(format: "%.0f / %.0f (%.0f%%)", ce.used, ce.total, pct),
              resetsAt: nil,
              isRateLimited: pct >= 99.5
            )
          )
        }
      }
    }

    // 4. Tail-read usage.jsonl (last 192KB only, <3ms)
    let dfDay = DateFormatter()
    dfDay.dateFormat = "yyyy-MM-dd"
    let todayPrefix = dfDay.string(from: Date())

    var todayReqs = 0
    var rateLimitedCount = 0
    var inTokens = 0
    var outTokens = 0
    var cacheReadTokens = 0
    var latencySum = 0
    var latencyCount = 0
    var recentRoutes: [MagpieRouteEvent] = []

    let usageLines = readTailLines(path: "\(mpDir)/usage.jsonl", maxBytes: 196_608)
    for line in usageLines {
      guard let d = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
      let t = (obj["t"] as? String) ?? ""
      let status = (obj["status"] as? Int) ?? 0
      let ms = (obj["ms"] as? Int) ?? 0
      let tokIn = (obj["in"] as? Int) ?? 0
      let tokOut = (obj["out"] as? Int) ?? 0
      let tokCache = (obj["cache_read"] as? Int) ?? 0

      if t.hasPrefix(todayPrefix) {
        todayReqs += 1
        inTokens += tokIn
        outTokens += tokOut
        cacheReadTokens += tokCache
        if status == 429 || status == 402 { rateLimitedCount += 1 }
        if ms > 0 {
          latencySum += ms
          latencyCount += 1
        }
      }

      let hhmm: String = {
        if let tIdx = t.firstIndex(of: "T") {
          let afterT = t[t.index(after: tIdx)...]
          return String(afterT.prefix(5))
        }
        return "--:--"
      }()
      let model = ((obj["req"] as? String) ?? (obj["model"] as? String) ?? "unknown")
        .replacingOccurrences(of: "group/", with: "")
      let provider = (obj["provider"] as? String) ?? "-"
      let agent = (obj["agent"] as? String) ?? "client"
      let routeId = "\(obj["route_id"] ?? line.hashValue)-\(t)"
      recentRoutes.append(
        MagpieRouteEvent(
          id: routeId,
          timeLabel: hhmm,
          agent: agent,
          model: model,
          provider: provider,
          status: status,
          latencyMs: ms,
          totalTokens: tokIn + tokOut + tokCache
        )
      )
    }

    // Fallback/supplement with routing/YYYY-MM-DD.jsonl if usage.jsonl has fewer recent lines (strictly omit `prompt`)
    let routingPath = "\(mpDir)/routing/\(todayPrefix).jsonl"
    if FileManager.default.fileExists(atPath: routingPath) && recentRoutes.count < 8 {
      let rtLines = readTailLines(path: routingPath, maxBytes: 65_536)
      for line in rtLines {
        guard let d = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
        let t = (obj["time"] as? String) ?? ""
        let hhmm = t.contains("T") ? String(t.split(separator: "T").last?.prefix(5) ?? "--:--") : "--:--"
        let model = ((obj["model"] as? String) ?? "model").replacingOccurrences(of: "group/", with: "")
        let provider = (obj["provider"] as? String) ?? "-"
        let agent = (obj["agent"] as? String) ?? "agent"
        let status = (obj["status"] as? Int) ?? 0
        let ms = (obj["ms"] as? Int) ?? 0
        let rid = "rt-\(obj["id"] ?? line.hashValue)"
        if !recentRoutes.contains(where: { $0.timeLabel == hhmm && $0.model == model }) {
          recentRoutes.append(
            MagpieRouteEvent(
              id: rid,
              timeLabel: hhmm,
              agent: agent,
              model: model,
              provider: provider,
              status: status,
              latencyMs: ms,
              totalTokens: 0
            )
          )
        }
      }
    }

    let orderedRoutes = Array(recentRoutes.suffix(14).reversed())
    let avgMs = latencyCount > 0 ? latencySum / latencyCount : 0

    return MagpieTelemetry(
      online: online,
      version: version,
      todayRequests: todayReqs,
      rateLimitedCount: rateLimitedCount,
      inTokens: inTokens,
      outTokens: outTokens,
      cacheReadTokens: cacheReadTokens,
      avgLatencyMs: avgMs,
      quotas: Array(quotas.prefix(8)),
      routes: orderedRoutes
    )
  }

  private func readTailLines(path: String, maxBytes: UInt64) -> [String] {
    FileTailReader.readTailLines(path: path, maxBytes: maxBytes)
  }

  // MARK: - FlClash Read-Only Config + Live Menu Inspection + Direct Switcher
  func collectFlClashTelemetry(forceFresh: Bool = false) -> FlClashTelemetry {
    let running = !NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).isEmpty
    cacheLock.lock()
    if !forceFresh, let c = flclashCache, c.value.running == running,
       Date().timeIntervalSince(c.at) < Self.flclashCacheTTL {
      cacheLock.unlock()
      return c.value
    }
    cacheLock.unlock()
    let value = collectFlClashTelemetryUncached()
    cacheLock.lock()
    flclashCache = (Date(), value)
    cacheLock.unlock()
    return value
  }

  private func collectFlClashTelemetryUncached() -> FlClashTelemetry {
    let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash)
    let running = !runningApps.isEmpty

    var mixedPort = 7890
    var mode = "rule"
    var systemProxy = false
    var tunEnabled = false
    var currentProfileId: Int64? = nil
    var externalController = ""

    let plistPath = "\(homeDir)/Library/Preferences/com.follow.clash.plist"
    if let pData = FileManager.default.contents(atPath: plistPath),
       let plist = try? PropertyListSerialization.propertyList(from: pData, options: [], format: nil) as? [String: Any],
       let rawCfgStr = plist["flutter.config"] as? String,
       let rawCfgData = rawCfgStr.data(using: .utf8),
       let fcfg = try? JSONSerialization.jsonObject(with: rawCfgData) as? [String: Any] {
      if let pidVal = fcfg["currentProfileId"] as? Int64 {
        currentProfileId = pidVal
      } else if let pidNum = fcfg["currentProfileId"] as? NSNumber {
        currentProfileId = pidNum.int64Value
      }
      if let patch = fcfg["patchClashConfig"] as? [String: Any] {
        if let mp = patch["mixed-port"] as? Int, mp > 0 { mixedPort = mp }
        if let m = patch["mode"] as? String, !m.isEmpty { mode = m }
        if let ec = patch["external-controller"] as? String { externalController = ec }
      }
      if let vpn = fcfg["vpnProps"] as? [String: Any] {
        systemProxy = (vpn["systemProxy"] as? Bool) ?? systemProxy
        tunEnabled = (vpn["enable"] as? Bool) ?? tunEnabled
      }
    }

    let fcDir = "\(homeDir)/Library/Application Support/com.follow.clash"
    var profileLabel = "FlClash"
    var selectedMap: [String: String] = [:]

    let dbPath = "\(fcDir)/database.sqlite"
    if FileManager.default.fileExists(atPath: dbPath) {
      var db: OpaquePointer?
      if sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db {
        var stmt: OpaquePointer?
        let sql = "SELECT id, label, selected_map FROM profiles LIMIT 5;"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
          while sqlite3_step(stmt) == SQLITE_ROW {
            let pid = sqlite3_column_int64(stmt, 0)
            let lbl = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "FlClash"
            let selStr = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "{}"
            if currentProfileId == nil || currentProfileId == pid {
              profileLabel = lbl
              if let sData = selStr.data(using: .utf8),
                 let map = try? JSONSerialization.jsonObject(with: sData) as? [String: String] {
                selectedMap = map
              }
              if currentProfileId == pid { break }
            }
          }
          sqlite3_finalize(stmt)
        }
        sqlite3_close(db)
      }
    }

    // Parse proxy-groups from profile yaml (fallback to config.yaml)
    var yamlPath = "\(fcDir)/config.yaml"
    if let pid = currentProfileId {
      let profYaml = "\(fcDir)/profiles/\(pid).yaml"
      if FileManager.default.fileExists(atPath: profYaml) {
        yamlPath = profYaml
      }
    }
    var groups = parseClashProxyGroups(yamlPath: yamlPath, selectedMap: selectedMap)

    // Refine live selection directly from FlClash AXExtrasMenuBar checkmarks when AX is authorized
    if let pid = runningApps.first?.processIdentifier, AXIsProcessTrusted() {
      let live = readFlClashLiveMenuMarks(pid: pid, knownGroups: groups.map(\.name))
      if let m = live.mode { mode = m }
      if !live.selectedByGroup.isEmpty {
        groups = groups.map { grp in
          if let liveSel = live.selectedByGroup[grp.name], !liveSel.isEmpty {
            return FlClashGroup(name: grp.name, type: grp.type, proxies: grp.proxies, selected: liveSel)
          }
          return grp
        }
      }
    }

    let tcpProbe = probeTcpSync(port: mixedPort)
    let preferredGroup = groups.first(where: { $0.type.lowercased() == "select" }) ?? groups.first
    let primaryGroup = preferredGroup?.name ?? "节点选择"
    let primaryNode = preferredGroup?.selected ?? selectedMap[primaryGroup] ?? (running ? "直连/默认" : "离线")

    return FlClashTelemetry(
      running: running,
      mode: mode,
      mixedPort: mixedPort,
      tcpLatencyMs: tcpProbe.online ? tcpProbe.latencyMs : 0,
      proxyDelayMs: cacheLock.withLock { lastProxyDelayMs },
      systemProxy: systemProxy,
      tunEnabled: tunEnabled,
      profileLabel: profileLabel,
      primaryGroup: primaryGroup,
      primaryNode: primaryNode,
      externalController: externalController,
      groups: groups
    )
  }

  private func parseClashProxyGroups(yamlPath: String, selectedMap: [String: String]) -> [FlClashGroup] {
    guard let content = try? String(contentsOfFile: yamlPath, encoding: .utf8) else { return [] }
    let lines = content.components(separatedBy: .newlines)
    var inGroupsSection = false
    var groups: [FlClashGroup] = []

    var curName: String? = nil
    var curType = "select"
    var curProxies: [String] = []
    var inProxiesList = false

    func flushGroup() {
      guard let name = curName, !name.isEmpty else { return }
      let sel = selectedMap[name] ?? curProxies.first ?? "DIRECT"
      groups.append(FlClashGroup(name: name, type: curType, proxies: curProxies, selected: sel))
      curName = nil
      curType = "select"
      curProxies = []
      inProxiesList = false
    }

    for raw in lines {
      let trimmed = raw.trimmingCharacters(in: .whitespaces)
      if !inGroupsSection {
        if trimmed == "proxy-groups:" {
          inGroupsSection = true
        }
        continue
      }

      // Leave proxy-groups when hitting next top-level YAML key (indent 0 and ends with ':')
      if !raw.hasPrefix(" ") && !raw.hasPrefix("-") && !trimmed.isEmpty && !trimmed.hasPrefix("#") {
        flushGroup()
        break
      }

      if trimmed.hasPrefix("- name:") {
        flushGroup()
        curName = trimmed.replacingOccurrences(of: "- name:", with: "")
          .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        continue
      }
      if trimmed.hasPrefix("name:") && curName == nil {
        curName = trimmed.replacingOccurrences(of: "name:", with: "")
          .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        continue
      }
      if curName == nil { continue }

      if trimmed.hasPrefix("type:") {
        inProxiesList = false
        curType = trimmed.replacingOccurrences(of: "type:", with: "")
          .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
      } else if trimmed == "proxies:" {
        inProxiesList = true
      } else if inProxiesList && trimmed.hasPrefix("- ") {
        let p = String(trimmed.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        if !p.isEmpty { curProxies.append(p) }
      } else if trimmed.contains(":") {
        inProxiesList = false
      }
    }
    flushGroup()
    return groups
  }

  private func readFlClashLiveMenuMarks(pid: pid_t, knownGroups: [String]) -> (mode: String?, selectedByGroup: [String: String]) {
    let appEl = AXUIElementCreateApplication(pid)
    var extrasObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasObj) == .success,
          let extrasBar = extrasObj else {
      return (nil, [:])
    }

    var foundMode: String? = nil
    var selectedMap: [String: String] = [:]

    func walk(el: AXUIElement, parentTitle: String?, depth: Int) {
      if depth > 4 { return }
      var childrenRef: CFTypeRef?
      guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
            let children = childrenRef as? [AXUIElement] else { return }

      for child in children {
        var titleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleRef)
        let title = (titleRef as? String) ?? ""

        var markRef: CFTypeRef?
        AXUIElementCopyAttributeValue(child, kAXMenuItemMarkCharAttribute as CFString, &markRef)
        let marked = !((markRef as? String) ?? "").isEmpty

        if marked && !title.isEmpty {
          let lower = title.lowercased()
          if lower.contains("rule") || lower.contains("规则") { foundMode = "rule" }
          else if lower.contains("global") || lower.contains("全局") { foundMode = "global" }
          else if lower.contains("direct") || lower.contains("直连") { foundMode = "direct" }
          else if let pt = parentTitle, knownGroups.contains(pt) {
            selectedMap[pt] = title
          }
        }
        walk(el: child, parentTitle: title.isEmpty ? parentTitle : title, depth: depth + 1)
      }
    }

    walk(el: extrasBar as! AXUIElement, parentTitle: nil, depth: 0)
    return (foundMode, selectedMap)
  }

  func selectFlClashProxy(groupName: String, proxyName: String, telemetry: FlClashTelemetry) async -> (Bool, String) {
    // 1. If Mihomo external-controller is active, call REST API directly
    if !telemetry.externalController.isEmpty {
      let host = telemetry.externalController.hasPrefix("http")
        ? telemetry.externalController
        : "http://\(telemetry.externalController)"
      let encodedGroup = groupName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? groupName
      if let url = URL(string: "\(host)/proxies/\(encodedGroup)"),
         let body = try? JSONSerialization.data(withJSONObject: ["name": proxyName]) {
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        if let (_, resp) = try? await URLSession.shared.data(for: req),
           (resp as? HTTPURLResponse)?.statusCode ?? 500 < 300 {
          return (true, "已通过核心控制接口切换「\(groupName)」→ \(proxyName)")
        }
      }
    }

    // 2. Native silent Accessibility AXExtrasMenuBar switch (zero flash!)
    guard AXIsProcessTrusted() else {
      return (false, "请先授权「辅助功能」以启用底座一键静默切换节点")
    }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).first else {
      return (false, "FlClash 当前未运行")
    }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    var extrasObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasObj) == .success,
          let extrasBar = extrasObj else {
      return (false, "FlClash 状态栏未开启，请先点击图标或在 FlClash 面板内切换")
    }

    if let targetItem = findMenuItem(root: extrasBar as! AXUIElement, groupHint: groupName, targetTitle: proxyName, depth: 0) {
      let err = AXUIElementPerformAction(targetItem, kAXPressAction as CFString)
      if err == .success {
        return (true, "已将「\(groupName)」切换至 \(proxyName)")
      }
    }

    // Fallback: open FlClash dashboard gently
    app.activate(options: [])
    return (false, "状态栏未暴露该子菜单，已为您前置 FlClash 面板")
  }

  func selectFlClashMode(_ mode: String) async -> (Bool, String) {
    guard AXIsProcessTrusted(),
          let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).first else {
      return (false, "需开启「辅助功能」权限以静默切换模式")
    }
    let candidates: [String] = {
      switch mode.lowercased() {
      case "global": return ["global", "全局"]
      case "direct": return ["direct", "直连"]
      default: return ["rule", "规则"]
      }
    }()
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    var extrasObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, "AXExtrasMenuBar" as CFString, &extrasObj) == .success,
          let extrasBar = extrasObj else {
      return (false, "未能访问 FlClash 状态栏菜单")
    }

    for kw in candidates {
      if let item = findMenuItemContaining(root: extrasBar as! AXUIElement, keyword: kw, depth: 0) {
        if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
          return (true, "已切换出站模式：\(mode.uppercased())")
        }
      }
    }
    return (false, "状态栏菜单未提供模式快捷项，请在 FlClash 主窗切换")
  }

  private func findMenuItem(root: AXUIElement, groupHint: String, targetTitle: String, depth: Int, inGroup: Bool = false) -> AXUIElement? {
    if depth > 4 { return nil }
    var childrenRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(root, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement] else { return nil }

    let canMatchHere = groupHint.isEmpty || inGroup
    for child in children {
      var titleRef: CFTypeRef?
      AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleRef)
      let title = (titleRef as? String) ?? ""

      if canMatchHere && title == targetTitle {
        return child
      }
      let nextInGroup = inGroup || (!groupHint.isEmpty && title == groupHint)
      if let hit = findMenuItem(root: child, groupHint: groupHint, targetTitle: targetTitle, depth: depth + 1, inGroup: nextInGroup) {
        return hit
      }
    }
    return nil
  }

  private func findMenuItemContaining(root: AXUIElement, keyword: String, depth: Int) -> AXUIElement? {
    if depth > 4 { return nil }
    var childrenRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(root, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement] else { return nil }
    for child in children {
      var titleRef: CFTypeRef?
      AXUIElementCopyAttributeValue(child, kAXTitleAttribute as CFString, &titleRef)
      let title = ((titleRef as? String) ?? "").lowercased()
      if title == keyword || title.hasPrefix(keyword) {
        return child
      }
      if let hit = findMenuItemContaining(root: child, keyword: keyword, depth: depth + 1) {
        return hit
      }
    }
    return nil
  }

  private func probeTcpSync(port: Int) -> (online: Bool, latencyMs: Int) {
    guard port > 0 && port < 65536 else { return (false, 0) }
    let start = DispatchTime.now().uptimeNanoseconds
    let sock = socket(AF_INET, SOCK_STREAM, 0)
    guard sock >= 0 else { return (false, 0) }
    defer { close(sock) }

    var tv = timeval(tv_sec: 0, tv_usec: 250_000)
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let res = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    let elapsedMs = max(1, Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000))
    return (res == 0, elapsedMs)
  }

  func measureProxyDelay(port: Int) async -> Int? {
    guard port > 0 && port < 65536,
          let url = URL(string: "https://www.gstatic.com/generate_204") else { return nil }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 2.0
    cfg.timeoutIntervalForResource = 2.5
    cfg.connectionProxyDictionary = [
      kCFNetworkProxiesHTTPEnable as String: 1,
      kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
      kCFNetworkProxiesHTTPPort as String: port,
      kCFNetworkProxiesHTTPSEnable as String: 1,
      kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
      kCFNetworkProxiesHTTPSPort as String: port,
    ]
    let session = URLSession(configuration: cfg)
    defer { session.invalidateAndCancel() }
    let start = Date()
    do {
      let (_, resp) = try await session.data(from: url)
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      guard code >= 200 && code < 400 else { return nil }
      return max(1, Int(Date().timeIntervalSince(start) * 1000.0))
    } catch {
      return nil
    }
  }

  // MARK: - Mach System Pulse (CPU + 16G Memory)
  func collectSystemPulse() -> SystemPulse {
    // CPU delta from host_processor_info / host_statistics HOST_CPU_LOAD_INFO
    var cpuLoad = host_cpu_load_info()
    var cpuCount = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
    let cpuRes = withUnsafeMutablePointer(to: &cpuLoad) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) {
        host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &cpuCount)
      }
    }

    var cpuPercent = 12.0
    if cpuRes == KERN_SUCCESS {
      let u = UInt64(cpuLoad.cpu_ticks.0)
      let s = UInt64(cpuLoad.cpu_ticks.1)
      let i = UInt64(cpuLoad.cpu_ticks.2)
      let n = UInt64(cpuLoad.cpu_ticks.3)
      cacheLock.lock()
      let prev = lastCpuTicks
      lastCpuTicks = (u, s, i, n)
      cacheLock.unlock()
      if let prev {
        let du = u &- prev.user
        let ds = s &- prev.system
        let di = i &- prev.idle
        let dn = n &- prev.nice
        let total = du + ds + di + dn
        if total > 0 {
          cpuPercent = min(100.0, max(0.5, Double(du + ds + dn) / Double(total) * 100.0))
        }
      } else {
        var avg: [Double] = [0, 0, 0]
        if getloadavg(&avg, 3) > 0 {
          let cores = Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
          cpuPercent = min(88.0, max(3.0, (avg[0] / cores) * 28.0))
        }
      }
    }

    // Memory via host_statistics64
    let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
    let totalGB = totalBytes / 1_073_741_824.0
    var vmStats = vm_statistics64()
    var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    let vmRes = withUnsafeMutablePointer(to: &vmStats) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
        host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &vmCount)
      }
    }

    var usedGB = totalGB * 0.5
    if vmRes == KERN_SUCCESS {
      let pageSize = Double(vm_kernel_page_size)
      let active = Double(vmStats.active_count) * pageSize
      let wired = Double(vmStats.wire_count) * pageSize
      let compressed = Double(vmStats.compressor_page_count) * pageSize
      usedGB = min(totalGB, max(0.5, (active + wired + compressed) / 1_073_741_824.0))
    }

    let memPct = min(100.0, max(0.0, (usedGB / max(1.0, totalGB)) * 100.0))
    let pressure = memPct >= 86.0 ? "高压" : (memPct >= 70.0 ? "偏高" : "充裕")

    return SystemPulse(
      cpuPercent: cpuPercent,
      usedMemoryGB: usedGB,
      totalMemoryGB: totalGB,
      memoryPercent: memPct,
      pressureLabel: pressure
    )
  }
}
