import Cocoa
import Foundation
import SwiftUI

// 顶栏小组件：FlClash / Magpie / 系统脉搏遥测。
// 存储属性仍定义在 MissionStore.swift。

struct LiveAppQuotaChipItem: Identifiable, Equatable {
  let id: String
  let entityId: String
  let appName: String
  let chipLabel: String
  let appPath: String?
  let bundleId: String?
  let provider: String
  let source: String
  let accountUser: String
  let plan: String?
  let updatedAt: Date?
  let primaryWindow: QuotaWindowInfo
  let primaryExpired: Bool
  let secondaryWindow: QuotaWindowInfo?
  let healthLevel: QuotaHealthLevel
  let speed: TokenSpeedSample?
}

extension MissionStore {
  func toggleQuotaBarLayoutMode() {
    quotaBarLayoutMode = (quotaBarLayoutMode == .twoByTwo) ? .singleRow : .twoByTwo
    storage.saveSetting(key: "quota_bar_layout_mode", value: quotaBarLayoutMode.rawValue)
  }

  func setQuotaAllowAggregatorFallback(_ enabled: Bool) {
    guard quotaAllowAggregatorFallback != enabled else { return }
    quotaAllowAggregatorFallback = enabled
    storage.saveSetting(key: "quota_allow_aggregator_fallback", value: enabled)
    showToast(enabled ? "已开启已打开 App 聚合器额度补全" : "已切换为仅本机直读额度")
  }

  /// 确保开放额度目录 `~/.config/macstage/quotas.d` 存在并在空目录时写入示例文件，随后在访达中打开。
  func openCustomQuotasDirectory() {
    let fm = FileManager.default
    let dirURL = URL(fileURLWithPath: AppPaths.customQuotasDir, isDirectory: true)
    try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
    let existing = (try? fm.contentsOfDirectory(atPath: dirURL.path))?.filter { !$0.hasPrefix(".") } ?? []
    if existing.isEmpty {
      let example = """
      {
        "provider": "workbuddy",
        "name": "WorkBuddy",
        "plan": "Pro",
        "isActive": true,
        "windows": [
          { "label": "5h", "remainingPercent": 82 },
          { "label": "7d", "remainingPercent": 64 }
        ],
        "tokensPerSecond": 58.0
      }
      """
      let exampleURL = dirURL.appendingPathComponent("workbuddy.json.example")
      try? example.write(to: exampleURL, atomically: true, encoding: .utf8)
    }
    NSWorkspace.shared.open(dirURL)
  }

  /// 仅返回「当前已打开（运行中或有窗）App」的实时订阅额度条目。
  /// 默认严格仅直读（含 `quotas.d/*.json`，不含 Magpie）；开启 `quotaAllowAggregatorFallback` 时仅按已打开 App 补全。
  func runningDirectQuotaChips(now: Date = Date()) -> [LiveAppQuotaChipItem] {
    let runningApps = entities.filter { $0.id == $0.baseId && ($0.isRunning || $0.windowCount > 0) }
    var chips: [LiveAppQuotaChipItem] = []
    for ent in runningApps {
      guard let acc = QuotaMatcher.selectRunningAppAccount(
        bundleId: ent.bundleId,
        name: ent.name,
        boundProvider: quotaProviderBindings[ent.baseId],
        directAccounts: directQuotaAccounts,
        mergedAccounts: quotaAccounts,
        allowAggregatorFallback: quotaAllowAggregatorFallback,
        now: now
      ), acc.hasQuotaData else { continue }

      let effectiveWindows: [QuotaWindowInfo] = {
        if !acc.windows.isEmpty { return acc.windows }
        if let bal = acc.balance?.trimmingCharacters(in: .whitespacesAndNewlines), !bal.isEmpty {
          return [QuotaWindowInfo(id: "\(acc.id)#balance", label: "余额", pool: nil, usedPercent: 0, display: bal, resetsAt: nil)]
        }
        return []
      }()
      guard !effectiveWindows.isEmpty else { continue }

      // 提取去重池顺序（如 Antigravity 的 "Gemini" 与 "Claude & GPT"）
      var orderedPools: [String] = []
      var groupedByPool: [String: [QuotaWindowInfo]] = [:]
      for w in effectiveWindows {
        let poolKey = (w.pool?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? ""
        if groupedByPool[poolKey] == nil { orderedPools.append(poolKey) }
        groupedByPool[poolKey, default: []].append(w)
      }
      let multiPool = orderedPools.filter { !$0.isEmpty }.count > 1
      let speed = tokenSpeedByProvider[acc.provider.lowercased()]
      let baseDisplayName = ent.windowBadge ?? ent.name

      for (idx, poolKey) in orderedPools.enumerated() {
        let poolWindows = groupedByPool[poolKey] ?? []
        guard !poolWindows.isEmpty else { continue }
        let activeWin = poolWindows.first(where: { !$0.isExpired(updatedAt: acc.updatedAt, now: now) })
        let primary = activeWin ?? poolWindows[0]
        let isExpired = (activeWin == nil)
        let secondary = poolWindows.first(where: {
          $0.id != primary.id && !$0.isExpired(updatedAt: acc.updatedAt, now: now)
        })
        let shortLabel: String = {
          guard multiPool, !poolKey.isEmpty else { return baseDisplayName }
          let lower = poolKey.lowercased()
          let poolShort = lower.contains("gemini") ? "Gem"
            : (lower.contains("claude") || lower.contains("gpt") ? "CG" : QuotaFormat.poolAbbrev(poolKey))
          let prefix = acc.provider.lowercased() == "antigravity" ? "AG" : String(baseDisplayName.prefix(4))
          return "\(prefix)·\(poolShort)"
        }()
        let health = QuotaHealthLevel.from(remainingPercent: primary.remainingPercent, isExpired: isExpired)
        chips.append(LiveAppQuotaChipItem(
          id: "\(ent.id)#\(poolKey.isEmpty ? "main" : poolKey)",
          entityId: ent.id,
          appName: baseDisplayName,
          chipLabel: shortLabel,
          appPath: ent.appPath,
          bundleId: ent.bundleId,
          provider: acc.provider,
          source: acc.source,
          accountUser: acc.user,
          plan: acc.plan,
          updatedAt: acc.updatedAt,
          primaryWindow: primary,
          primaryExpired: isExpired,
          secondaryWindow: secondary,
          healthLevel: health,
          speed: idx == 0 ? speed : nil
        ))
      }
    }
    return chips
  }

  func applyTelemetry(_ tel: WidgetsTelemetry) {
    widgetsTelemetry = tel
    let effectivePort = configuredGatewayPort != 7890 ? configuredGatewayPort : tel.flclash.mixedPort
    let activeLatency = tel.flclash.proxyDelayMs ?? tel.flclash.tcpLatencyMs
    gateway = GatewayStatus(
      port: effectivePort,
      online: tel.flclash.running || tel.flclash.tcpLatencyMs > 0,
      latencyMs: activeLatency,
      engineLabel: tel.flclash.running
        ? "FlClash · \(tel.flclash.primaryNode)"
        : "Port \(effectivePort)"
    )
  }

  func refreshTelemetry(forcePing: Bool) async {
    let tel = await telemetryService.collectAll(forcePing: forcePing)
    applyTelemetry(tel)
    await refreshQuotaAccounts()
  }

  /// 只读合并本机各 App 的订阅额度缓存（Antigravity / Claude / Codex）与 Magpie quotas.json（绝不调网关接口）；
  /// 同时按 mtime 增量采样最近一轮真实输出 Token 速度；所有监听文件未变化时直接跳过解析。
  func refreshQuotaAccounts(force: Bool = false) async {
    let home = NSHomeDirectory()
    let magpiePath = home + "/.config/magpie/quotas.json"
    let agySamplesPath = home + "/.gemini/antigravity/plugin_data/agy-powertools/quota-samples.json"
    let agyTimelinePath = home + "/.gemini/antigravity/plugin_data/agy-powertools/account-timeline.json"
    let agyAccountsPath = home + "/.gemini/antigravity/plugin_data/agy-powertools/accounts.json"
    let agyBrainDir = home + "/.gemini/antigravity/brain"
    let googleAccountsPath = home + "/.gemini/google_accounts.json"
    let claudeHistoryPath = home + "/Library/Application Support/Claude/plan-usage-history.json"
    let claudeProjectsDir = home + "/.claude/projects"
    let claudeMetaPath = home + "/.claude.json"
    let codexSessionsDir = home + "/.codex/sessions"
    let customQuotasDir = AppPaths.customQuotasDir

    let prevMtimes = quotaFileMtimes
    let result: (
      mtimes: [String: Date],
      accounts: [QuotaAccountInfo]?,
      directOnly: [QuotaAccountInfo]?,
      speeds: [String: TokenSpeedSample]?,
      customDropCount: Int?
    ) = await Task.detached(priority: .utility) {
      let fm = FileManager.default
      func mtime(_ path: String) -> Date? {
        (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date
      }
      // 仅扫描最新会话文件，避免全树遍历开销
      let latestCodexPath = Self.findLatestCodexSessionPath(root: codexSessionsDir)
      let latestAgyTranscriptPath = Self.findLatestAntigravityTranscriptPath(root: agyBrainDir)
      let latestClaudeSessionPath = Self.findLatestClaudeSessionPath(root: claudeProjectsDir)
      let customDropFiles: [String] = {
        guard let names = try? fm.contentsOfDirectory(atPath: customQuotasDir) else { return [] }
        return names
          .filter { !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".json") }
          .sorted()
          .prefix(64)
          .map { (customQuotasDir as NSString).appendingPathComponent($0) }
      }()

      var curMtimes: [String: Date] = [:]
      for p in [magpiePath, agySamplesPath, agyTimelinePath, agyAccountsPath, googleAccountsPath, claudeHistoryPath, claudeMetaPath] {
        if let d = mtime(p) { curMtimes[p] = d }
      }
      for p in [latestCodexPath, latestAgyTranscriptPath, latestClaudeSessionPath].compactMap({ $0 }) {
        if let d = mtime(p) { curMtimes[p] = d }
      }
      for p in customDropFiles {
        if let d = mtime(p) { curMtimes[p] = d }
      }
      if !force && curMtimes == prevMtimes {
        return (curMtimes, nil, nil, nil, nil)
      }

      let magpie = fm.contents(atPath: magpiePath).map(QuotaParser.parse) ?? []
      var direct: [QuotaAccountInfo] = []
      var activeUsers: [String: String] = [:]
      var speeds: [String: TokenSpeedSample] = [:]

      // 1) Antigravity（优先 agy-powertools 实时采样，再补 accounts.json 快照）
      let agyTimelineData = fm.contents(atPath: agyTimelinePath)
      let googleAcctData = fm.contents(atPath: googleAccountsPath)
      let agyAcctData = fm.contents(atPath: agyAccountsPath)
      if let email = LocalQuotaParser.parseAntigravityActiveEmail(
        timelineData: agyTimelineData,
        googleAccountsData: googleAcctData,
        accountsData: agyAcctData
      ) {
        activeUsers["antigravity"] = email
      }
      let tiers = LocalQuotaParser.parseAntigravityTiers(accountsData: agyAcctData)
      if let acctData = agyAcctData {
        direct.append(contentsOf: LocalQuotaParser.parseAntigravityAccountsSnapshot(acctData))
      }
      if let sampleData = fm.contents(atPath: agySamplesPath) {
        direct.append(contentsOf: LocalQuotaParser.parseAntigravitySamples(sampleData, tiers: tiers))
      }
      if let ap = latestAgyTranscriptPath,
         let tail = FileTailReader.readTailData(path: ap, maxBytes: 65_536)?.data,
         let spd = LocalTokenSpeedParser.parseAntigravityTranscript(tail, fallbackEndAt: curMtimes[ap]) {
        speeds["antigravity"] = spd
      }

      // 2) Claude Desktop 本地 plan-usage-history.json + ~/.claude.json + Claude 会话速度
      let claudeMeta: (email: String?, plan: String?) = fm.contents(atPath: claudeMetaPath).map(LocalQuotaParser.parseClaudeAccountMeta) ?? (email: nil, plan: nil)
      if let email = claudeMeta.email {
        activeUsers["claude"] = email
      }
      if let histData = fm.contents(atPath: claudeHistoryPath),
         let acc = LocalQuotaParser.parseClaudeUsageHistory(histData, email: claudeMeta.email, plan: claudeMeta.plan) {
        direct.append(acc)
      }
      if let clp = latestClaudeSessionPath,
         let tail = FileTailReader.readTailData(path: clp, maxBytes: 65_536)?.data,
         let spd = LocalTokenSpeedParser.parseClaudeSession(tail) {
        speeds["claude"] = spd
      }

      // 3) Codex 最新会话尾部 rate_limits + token_count 速度
      if let cp = latestCodexPath, let tail = FileTailReader.readTailData(path: cp, maxBytes: 65_536)?.data {
        if let acc = LocalQuotaParser.parseCodexSessionRateLimits(tail, fallbackUpdatedAt: curMtimes[cp]) {
          direct.append(acc)
        }
        if let spd = LocalTokenSpeedParser.parseCodexSession(tail) {
          speeds["codex"] = spd
        }
      }

      // 4) 开放目录 ~/.config/macstage/quotas.d/*.json（让任意第三方 App/脚本按统一格式接入额度与速度）
      var customDropCount = 0
      for path in customDropFiles {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size > 0, size <= 512 * 1024,
              let data = fm.contents(atPath: path) else { continue }
        let fileName = (path as NSString).lastPathComponent
        let parsed = LocalQuotaParser.parseCustomQuotaDropFile(data, fallbackUpdatedAt: curMtimes[path], fileName: fileName)
        direct.append(contentsOf: parsed.accounts)
        customDropCount += parsed.accounts.count
        for spd in parsed.speeds {
          if let existing = speeds[spd.provider] {
            if spd.sampledAt > existing.sampledAt {
              speeds[spd.provider] = spd
            }
          } else {
            speeds[spd.provider] = spd
          }
        }
      }

      let merged = QuotaMerger.merge(direct: direct, magpie: magpie, activeUsersByProvider: activeUsers)
      let directOnly = QuotaMerger.merge(direct: direct, magpie: [], activeUsersByProvider: activeUsers)
      return (curMtimes, merged, directOnly, speeds, customDropCount)
    }.value

    quotaFileMtimes = result.mtimes
    if let parsed = result.accounts, parsed != quotaAccounts {
      quotaAccounts = parsed
    }
    if let directParsed = result.directOnly, directParsed != directQuotaAccounts {
      directQuotaAccounts = directParsed
    }
    if let parsedSpeeds = result.speeds, parsedSpeeds != tokenSpeedByProvider {
      tokenSpeedByProvider = parsedSpeeds
    }
    if let cCount = result.customDropCount, cCount != customQuotaDropCount {
      customQuotaDropCount = cCount
    }
  }

  /// 为指定 App（按 baseId）手动绑定或解绑订阅额度服务商；持久化到 kv_store。
  func setQuotaProviderBinding(for baseId: String, provider: String?) {
    let trimmed = provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty {
      quotaProviderBindings.removeValue(forKey: baseId)
      storage.saveSetting(key: "quota_provider_bindings", value: quotaProviderBindings)
      showToast("已恢复自动匹配订阅额度")
      return
    }
    quotaProviderBindings[baseId] = trimmed
    storage.saveSetting(key: "quota_provider_bindings", value: quotaProviderBindings)
    let label = quotaAccounts
      .first(where: { $0.provider.caseInsensitiveCompare(trimmed) == .orderedSame })
      .map(QuotaMatcher.providerDisplayName) ?? trimmed
    showToast("已绑定 \(label) 额度到当前 App")
  }

  private nonisolated static func findLatestCodexSessionPath(root: String) -> String? {
    let fm = FileManager.default
    func latestDir(in dir: String) -> String? {
      guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return nil }
      let numeric = items.filter { $0.allSatisfy(\.isNumber) }.sorted(by: >)
      return numeric.first.map { dir + "/" + $0 }
    }
    guard let y = latestDir(in: root), let m = latestDir(in: y), let d = latestDir(in: m),
          let files = try? fm.contentsOfDirectory(atPath: d) else { return nil }
    var best: (path: String, mtime: Date)? = nil
    for f in files where f.hasSuffix(".jsonl") {
      let full = d + "/" + f
      if let mt = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date {
        if best == nil || mt > best!.mtime { best = (full, mt) }
      }
    }
    return best?.path
  }

  private nonisolated static func findLatestAntigravityTranscriptPath(root: String) -> String? {
    let fm = FileManager.default
    guard let dirs = try? fm.contentsOfDirectory(atPath: root) else { return nil }
    var best: (path: String, mtime: Date)? = nil
    for dir in dirs where !dir.hasPrefix(".") {
      let full = root + "/" + dir + "/.system_generated/logs/transcript.jsonl"
      if let mt = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date {
        if best == nil || mt > best!.mtime { best = (full, mt) }
      }
    }
    return best?.path
  }

  private nonisolated static func findLatestClaudeSessionPath(root: String) -> String? {
    let fm = FileManager.default
    guard let projects = try? fm.contentsOfDirectory(atPath: root) else { return nil }
    var best: (path: String, mtime: Date)? = nil
    for proj in projects where !proj.hasPrefix(".") {
      let projDir = root + "/" + proj
      guard let files = try? fm.contentsOfDirectory(atPath: projDir) else { continue }
      for f in files where f.hasSuffix(".jsonl") {
        let full = projDir + "/" + f
        if let mt = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date {
          if best == nil || mt > best!.mtime { best = (full, mt) }
        }
      }
    }
    return best?.path
  }

  func selectFlClashProxy(groupName: String, proxyName: String) {
    let snapshot = widgetsTelemetry.flclash
    Task {
      let (ok, msg) = await telemetryService.selectFlClashProxy(
        groupName: groupName,
        proxyName: proxyName,
        telemetry: snapshot
      )
      showToast(msg)
      if ok {
        try? await Task.sleep(nanoseconds: 350_000_000)
        await refreshTelemetry(forcePing: true)
      }
    }
  }

  func selectFlClashMode(_ mode: String) {
    Task {
      let (ok, msg) = await telemetryService.selectFlClashMode(mode)
      showToast(msg)
      if ok {
        try? await Task.sleep(nanoseconds: 250_000_000)
        telemetryService.invalidateFlClashCache()
        await refreshTelemetry(forcePing: false)
      }
    }
  }

  func setGatewayPort(_ port: Int) {
    guard port > 0 && port < 65536 else { return }
    configuredGatewayPort = port
    storage.saveSetting(key: "gateway_port", value: port)
    Task {
      await refreshTelemetry(forcePing: true)
      showToast("网关探测端口已切换为 \(port)")
    }
  }
}
