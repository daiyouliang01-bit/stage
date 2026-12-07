import Cocoa
import Foundation
import os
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

  /// 仅返回「当前已打开（运行中或有窗）App」的实时订阅额度条目（按输入状态与分钟桶记忆化缓存，避免每次 body 重算）。
  func runningDirectQuotaChips(now: Date = Date()) -> [LiveAppQuotaChipItem] {
    let runningApps = entities.filter { $0.id == $0.baseId && ($0.isRunning || $0.windowCount > 0) }
    let minuteBucket = Int(now.timeIntervalSince1970 / 60)
    var fpParts: [String] = ["m=\(minuteBucket)", "fb=\(quotaAllowAggregatorFallback ? 1 : 0)"]
    for e in runningApps {
      let b = quotaProviderBindings[e.baseId] ?? ""
      fpParts.append("\(e.id):\(e.bundleId):\(e.windowBadge ?? ""):\(b)")
    }
    for a in directQuotaAccounts {
      fpParts.append("d:\(a.id):\(Int(a.updatedAt?.timeIntervalSince1970 ?? 0)):\(a.isActiveAccount ? 1 : 0)")
    }
    if quotaAllowAggregatorFallback {
      for a in quotaAccounts {
        fpParts.append("m:\(a.id):\(Int(a.updatedAt?.timeIntervalSince1970 ?? 0))")
      }
    }
    for (p, s) in tokenSpeedByProvider.sorted(by: { $0.key < $1.key }) {
      fpParts.append("s:\(p):\(Int(s.tokensPerSecond)):\(Int(s.sampledAt.timeIntervalSince1970))")
    }
    let fingerprint = fpParts.joined(separator: "|")
    if let cached = cachedRunningQuotaChips, cached.fingerprint == fingerprint {
      return cached.items
    }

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
    cachedRunningQuotaChips = (fingerprint: fingerprint, items: chips)
    return chips
  }

  func applyTelemetry(_ tel: WidgetsTelemetry) {
    if !widgetsTelemetry.hasSamePayload(as: tel) {
      widgetsTelemetry = tel
    }
    let effectivePort = configuredGatewayPort != 7890 ? configuredGatewayPort : tel.flclash.mixedPort
    let activeLatency = tel.flclash.proxyDelayMs ?? tel.flclash.tcpLatencyMs
    let nextGateway = GatewayStatus(
      port: effectivePort,
      online: tel.flclash.running || tel.flclash.tcpLatencyMs > 0,
      latencyMs: activeLatency,
      engineLabel: tel.flclash.running
        ? "FlClash · \(tel.flclash.primaryNode)"
        : "Port \(effectivePort)"
    )
    if gateway != nextGateway {
      gateway = nextGateway
    }
  }

  func refreshTelemetry(forcePing: Bool, forceQuota: Bool = false) async {
    let tel = await telemetryService.collectAll(forcePing: forcePing)
    applyTelemetry(tel)
    await refreshQuotaAccounts(force: forceQuota)
  }

  private nonisolated static let quotaReadCache = QuotaLocalReadCache()

  /// 只读合并本机各 App 的订阅额度缓存（Antigravity / Claude / Codex）与 Magpie quotas.json（绝不调网关接口）；
  /// 同时按文件级 (mtime, size) 增量缓存，活跃会话追加时不重复读静态 JSON，目录发现带 20s 缓存。
  func refreshQuotaAccounts(force: Bool = false) async {
    if quotaRefreshInFlight {
      quotaRefreshPending = true
      return
    }
    quotaRefreshInFlight = true
    defer { quotaRefreshInFlight = false }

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

    let result: (
      mtimes: [String: Date],
      accounts: [QuotaAccountInfo]?,
      directOnly: [QuotaAccountInfo]?,
      speeds: [String: TokenSpeedSample]?,
      customDropCount: Int?
    ) = await Task.detached(priority: .utility) {
      let fm = FileManager.default
      func stamp(_ path: String) -> QuotaFileStamp? {
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let mt = attrs[.modificationDate] as? Date else { return nil }
        let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return QuotaFileStamp(mtime: mt, size: sz)
      }

      let cache = Self.quotaReadCache
      let discovered = cache.discoveredPaths(force: force) {
        (
          codex: Self.findLatestCodexSessionPath(root: codexSessionsDir),
          agy: Self.findLatestAntigravityTranscriptPath(root: agyBrainDir),
          claude: Self.findLatestClaudeSessionPath(root: claudeProjectsDir)
        )
      }
      let latestCodexPath = discovered.codex
      let latestAgyTranscriptPath = discovered.agy
      let latestClaudeSessionPath = discovered.claude

      let customDropFiles: [String] = {
        guard let names = try? fm.contentsOfDirectory(atPath: customQuotasDir) else { return [] }
        return names
          .filter { !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".json") }
          .sorted()
          .prefix(64)
          .map { (customQuotasDir as NSString).appendingPathComponent($0) }
      }()

      var curMtimes: [String: Date] = [:]
      func trackStamp(_ path: String?) -> QuotaFileStamp? {
        guard let path, let s = stamp(path) else { return nil }
        curMtimes[path] = s.mtime
        return s
      }

      let magpieStamp = trackStamp(magpiePath)
      let agySamplesStamp = trackStamp(agySamplesPath)
      let agyTimelineStamp = trackStamp(agyTimelinePath)
      let agyAccountsStamp = trackStamp(agyAccountsPath)
      let googleAcctStamp = trackStamp(googleAccountsPath)
      let claudeHistStamp = trackStamp(claudeHistoryPath)
      let claudeMetaStamp = trackStamp(claudeMetaPath)
      let agyTransStamp = trackStamp(latestAgyTranscriptPath)
      let claudeSessStamp = trackStamp(latestClaudeSessionPath)
      let codexSessStamp = trackStamp(latestCodexPath)
      var customDropStamps: [String: QuotaFileStamp] = [:]
      for p in customDropFiles {
        if let s = trackStamp(p), s.size > 0, s.size <= 512 * 1024 {
          customDropStamps[p] = s
        }
      }

      if !cache.hasAnyDelta(
        force: force,
        magpie: magpieStamp,
        agyBundle: [agySamplesStamp, agyTimelineStamp, agyAccountsStamp, googleAcctStamp],
        agyTransPath: latestAgyTranscriptPath, agyTransStamp: agyTransStamp,
        claudeMeta: claudeMetaStamp, claudeHist: claudeHistStamp,
        claudeSessPath: latestClaudeSessionPath, claudeSessStamp: claudeSessStamp,
        codexPath: latestCodexPath, codexStamp: codexSessStamp,
        customDrops: customDropStamps
      ) {
        return (curMtimes, nil, nil, nil, nil)
      }

      // 逐块增量更新，未变动的文件直接命中缓存，不再重复 FileRead/JSONSerialization
      let magpie = cache.magpie(stamp: magpieStamp) {
        fm.contents(atPath: magpiePath).map(QuotaParser.parse) ?? []
      }

      let agyStamps = [agySamplesStamp, agyTimelineStamp, agyAccountsStamp, googleAcctStamp]
      let agyResult = cache.agyBundle(stamps: agyStamps) {
        let agyTimelineData = fm.contents(atPath: agyTimelinePath)
        let googleAcctData = fm.contents(atPath: googleAccountsPath)
        let agyAcctData = fm.contents(atPath: agyAccountsPath)
        let email = LocalQuotaParser.parseAntigravityActiveEmail(
          timelineData: agyTimelineData,
          googleAccountsData: googleAcctData,
          accountsData: agyAcctData
        )
        let tiers = LocalQuotaParser.parseAntigravityTiers(accountsData: agyAcctData)
        var accs: [QuotaAccountInfo] = []
        if let acctData = agyAcctData {
          accs.append(contentsOf: LocalQuotaParser.parseAntigravityAccountsSnapshot(acctData))
        }
        if let sampleData = fm.contents(atPath: agySamplesPath) {
          accs.append(contentsOf: LocalQuotaParser.parseAntigravitySamples(sampleData, tiers: tiers))
        }
        return (email: email, accounts: accs)
      }

      let agySpeed = cache.agySpeed(path: latestAgyTranscriptPath, stamp: agyTransStamp) {
        guard let ap = latestAgyTranscriptPath,
              let tail = FileTailReader.readTailData(path: ap, maxBytes: 65_536)?.data else { return nil }
        return LocalTokenSpeedParser.parseAntigravityTranscript(tail, fallbackEndAt: curMtimes[ap])
      }

      let claudeMeta = cache.claudeMeta(stamp: claudeMetaStamp) {
        fm.contents(atPath: claudeMetaPath).map(LocalQuotaParser.parseClaudeAccountMeta) ?? (nil, nil)
      }
      let claudeHistAcc = cache.claudeHistory(stamps: [claudeHistStamp, claudeMetaStamp]) {
        guard let histData = fm.contents(atPath: claudeHistoryPath) else { return nil }
        return LocalQuotaParser.parseClaudeUsageHistory(histData, email: claudeMeta.email, plan: claudeMeta.plan)
      }
      let claudeSpeed = cache.claudeSpeed(path: latestClaudeSessionPath, stamp: claudeSessStamp) {
        guard let clp = latestClaudeSessionPath,
              let tail = FileTailReader.readTailData(path: clp, maxBytes: 65_536)?.data else { return nil }
        return LocalTokenSpeedParser.parseClaudeSession(tail)
      }

      let codexParsed = cache.codex(path: latestCodexPath, stamp: codexSessStamp) {
        guard let cp = latestCodexPath,
              let tail = FileTailReader.readTailData(path: cp, maxBytes: 65_536)?.data else { return (nil, nil) }
        return (
          LocalQuotaParser.parseCodexSessionRateLimits(tail, fallbackUpdatedAt: curMtimes[cp]),
          LocalTokenSpeedParser.parseCodexSession(tail)
        )
      }

      var direct: [QuotaAccountInfo] = agyResult.accounts
      var activeUsers: [String: String] = [:]
      if let email = agyResult.email { activeUsers["antigravity"] = email }
      if let email = claudeMeta.email { activeUsers["claude"] = email }
      if let acc = claudeHistAcc { direct.append(acc) }
      if let acc = codexParsed.account { direct.append(acc) }

      var speeds: [String: TokenSpeedSample] = [:]
      if let s = agySpeed { speeds["antigravity"] = s }
      if let s = claudeSpeed { speeds["claude"] = s }
      if let s = codexParsed.speed { speeds["codex"] = s }

      let dropParsed = cache.customDrops(stamps: customDropStamps) { path, st in
        guard let data = fm.contents(atPath: path) else { return ([], []) }
        let fileName = (path as NSString).lastPathComponent
        return LocalQuotaParser.parseCustomQuotaDropFile(data, fallbackUpdatedAt: st.mtime, fileName: fileName)
      }
      direct.append(contentsOf: dropParsed.accounts)
      let customDropCount = dropParsed.accounts.count
      for spd in dropParsed.speeds {
        if let existing = speeds[spd.provider] {
          if spd.sampledAt > existing.sampledAt { speeds[spd.provider] = spd }
        } else {
          speeds[spd.provider] = spd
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
    if quotaRefreshPending {
      quotaRefreshPending = false
      await refreshQuotaAccounts(force: false)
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
    func sortedNumericDirs(in dir: String) -> [String] {
      guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
      return items.filter { $0.allSatisfy(\.isNumber) }.sorted(by: >).map { dir + "/" + $0 }
    }
    // 支持跨日空目录回退：按年/月/日倒序检索第一个含 .jsonl 的目录
    for y in sortedNumericDirs(in: root) {
      for m in sortedNumericDirs(in: y) {
        for d in sortedNumericDirs(in: m) {
          guard let files = try? fm.contentsOfDirectory(atPath: d) else { continue }
          var best: (path: String, mtime: Date)? = nil
          for f in files where f.hasSuffix(".jsonl") {
            let full = d + "/" + f
            if let mt = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date {
              if best == nil || mt > best!.mtime { best = (full, mt) }
            }
          }
          if let best { return best.path }
        }
      }
    }
    return nil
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
    // 先按项目目录 mtime 降序排列，只扫最近活跃的 8 个项目目录，避免两层全量遍历
    let sortedProjects: [(path: String, mtime: Date)] = projects
      .filter { !$0.hasPrefix(".") }
      .compactMap { proj in
        let projDir = root + "/" + proj
        let mt = ((try? fm.attributesOfItem(atPath: projDir)[.modificationDate]) as? Date) ?? .distantPast
        return (projDir, mt)
      }
      .sorted { $0.mtime > $1.mtime }
      .prefix(8)
      .map { $0 }

    var best: (path: String, mtime: Date)? = nil
    for proj in sortedProjects {
      guard let files = try? fm.contentsOfDirectory(atPath: proj.path) else { continue }
      for f in files where f.hasSuffix(".jsonl") {
        let full = proj.path + "/" + f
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

private struct QuotaFileStamp: Equatable {
  let mtime: Date
  let size: UInt64
}

private final class QuotaLocalReadCache: @unchecked Sendable {
  private let lock = NSLock()
  private var lastDiscoveryAt: Date = .distantPast
  private var cachedDiscovery: (codex: String?, agy: String?, claude: String?) = (nil, nil, nil)

  private var magpieStamp: QuotaFileStamp?
  private var magpieAccounts: [QuotaAccountInfo] = []

  private var agyBundleStamps: [QuotaFileStamp?] = []
  private var agyBundleResult: (email: String?, accounts: [QuotaAccountInfo]) = (nil, [])

  private var agySpeedKey: (path: String?, stamp: QuotaFileStamp?) = (nil, nil)
  private var agySpeedSample: TokenSpeedSample?

  private var claudeMetaStamp: QuotaFileStamp?
  private var claudeMetaValue: (email: String?, plan: String?) = (nil, nil)

  private var claudeHistoryStamps: [QuotaFileStamp?] = []
  private var claudeHistoryAccount: QuotaAccountInfo?

  private var claudeSpeedKey: (path: String?, stamp: QuotaFileStamp?) = (nil, nil)
  private var claudeSpeedSample: TokenSpeedSample?

  private var codexKey: (path: String?, stamp: QuotaFileStamp?) = (nil, nil)
  private var codexResult: (account: QuotaAccountInfo?, speed: TokenSpeedSample?) = (nil, nil)

  private var customDropsByPath: [String: (stamp: QuotaFileStamp, accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample])] = [:]
  private var hasInitializedOnce = false

  func discoveredPaths(force: Bool, compute: () -> (codex: String?, agy: String?, claude: String?)) -> (codex: String?, agy: String?, claude: String?) {
    lock.lock()
    let now = Date()
    if !force && now.timeIntervalSince(lastDiscoveryAt) < 20.0 {
      let cached = cachedDiscovery
      lock.unlock()
      return cached
    }
    lock.unlock()
    let fresh = compute()
    lock.lock()
    cachedDiscovery = fresh
    lastDiscoveryAt = now
    lock.unlock()
    return fresh
  }

  func hasAnyDelta(
    force: Bool,
    magpie: QuotaFileStamp?,
    agyBundle: [QuotaFileStamp?],
    agyTransPath: String?, agyTransStamp: QuotaFileStamp?,
    claudeMeta: QuotaFileStamp?, claudeHist: QuotaFileStamp?,
    claudeSessPath: String?, claudeSessStamp: QuotaFileStamp?,
    codexPath: String?, codexStamp: QuotaFileStamp?,
    customDrops: [String: QuotaFileStamp]
  ) -> Bool {
    lock.lock()
    defer {
      hasInitializedOnce = true
      lock.unlock()
    }
    if force || !hasInitializedOnce { return true }
    if magpie != magpieStamp { return true }
    if agyBundle != agyBundleStamps { return true }
    if agyTransPath != agySpeedKey.path || agyTransStamp != agySpeedKey.stamp { return true }
    if claudeMeta != claudeMetaStamp { return true }
    if [claudeHist, claudeMeta] != claudeHistoryStamps { return true }
    if claudeSessPath != claudeSpeedKey.path || claudeSessStamp != claudeSpeedKey.stamp { return true }
    if codexPath != codexKey.path || codexStamp != codexKey.stamp { return true }
    if Set(customDrops.keys) != Set(customDropsByPath.keys) { return true }
    for (p, s) in customDrops {
      if customDropsByPath[p]?.stamp != s { return true }
    }
    return false
  }

  func magpie(stamp: QuotaFileStamp?, parse: () -> [QuotaAccountInfo]) -> [QuotaAccountInfo] {
    lock.lock()
    if stamp == magpieStamp && magpieStamp != nil {
      let res = magpieAccounts
      lock.unlock()
      return res
    }
    lock.unlock()
    let fresh = stamp == nil ? [] : parse()
    lock.lock()
    magpieStamp = stamp
    magpieAccounts = fresh
    lock.unlock()
    return fresh
  }

  func agyBundle(stamps: [QuotaFileStamp?], parse: () -> (email: String?, accounts: [QuotaAccountInfo])) -> (email: String?, accounts: [QuotaAccountInfo]) {
    lock.lock()
    if stamps == agyBundleStamps {
      let res = agyBundleResult
      lock.unlock()
      return res
    }
    lock.unlock()
    let fresh = parse()
    lock.lock()
    agyBundleStamps = stamps
    agyBundleResult = fresh
    lock.unlock()
    return fresh
  }

  func agySpeed(path: String?, stamp: QuotaFileStamp?, parse: () -> TokenSpeedSample?) -> TokenSpeedSample? {
    lock.lock()
    if path == agySpeedKey.path && stamp == agySpeedKey.stamp {
      let res = agySpeedSample
      lock.unlock()
      return res
    }
    lock.unlock()
    let fresh = (path != nil && stamp != nil) ? parse() : nil
    lock.lock()
    agySpeedKey = (path, stamp)
    agySpeedSample = fresh
    lock.unlock()
    return fresh
  }

  func claudeMeta(stamp: QuotaFileStamp?, parse: () -> (email: String?, plan: String?)) -> (email: String?, plan: String?) {
    lock.lock()
    if stamp == claudeMetaStamp && claudeMetaStamp != nil {
      let res = claudeMetaValue
      lock.unlock()
      return res
    }
    lock.unlock()
    let fresh = stamp == nil ? (nil, nil) : parse()
    lock.lock()
    claudeMetaStamp = stamp
    claudeMetaValue = fresh
    lock.unlock()
    return fresh
  }

  func claudeHistory(stamps: [QuotaFileStamp?], parse: () -> QuotaAccountInfo?) -> QuotaAccountInfo? {
    lock.lock()
    if stamps == claudeHistoryStamps {
      let res = claudeHistoryAccount
      lock.unlock()
      return res
    }
    lock.unlock()
    let fresh = parse()
    lock.lock()
    claudeHistoryStamps = stamps
    claudeHistoryAccount = fresh
    lock.unlock()
    return fresh
  }

  func claudeSpeed(path: String?, stamp: QuotaFileStamp?, parse: () -> TokenSpeedSample?) -> TokenSpeedSample? {
    lock.lock()
    if path == claudeSpeedKey.path && stamp == claudeSpeedKey.stamp {
      let res = claudeSpeedSample
      lock.unlock()
      return res
    }
    lock.unlock()
    let fresh = (path != nil && stamp != nil) ? parse() : nil
    lock.lock()
    claudeSpeedKey = (path, stamp)
    claudeSpeedSample = fresh
    lock.unlock()
    return fresh
  }

  func codex(path: String?, stamp: QuotaFileStamp?, parse: () -> (account: QuotaAccountInfo?, speed: TokenSpeedSample?)) -> (account: QuotaAccountInfo?, speed: TokenSpeedSample?) {
    lock.lock()
    if path == codexKey.path && stamp == codexKey.stamp {
      let res = codexResult
      lock.unlock()
      return res
    }
    lock.unlock()
    let fresh = (path != nil && stamp != nil) ? parse() : (nil, nil)
    lock.lock()
    codexKey = (path, stamp)
    codexResult = fresh
    lock.unlock()
    return fresh
  }

  func customDrops(stamps: [String: QuotaFileStamp], parse: (String, QuotaFileStamp) -> (accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample])) -> (accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample]) {
    lock.lock()
    for existingPath in Array(customDropsByPath.keys) where stamps[existingPath] == nil {
      customDropsByPath.removeValue(forKey: existingPath)
    }
    var toParse: [(String, QuotaFileStamp)] = []
    for (p, s) in stamps.sorted(by: { $0.key < $1.key }) {
      if customDropsByPath[p]?.stamp != s {
        toParse.append((p, s))
      }
    }
    lock.unlock()

    var parsedUpdates: [(String, QuotaFileStamp, [QuotaAccountInfo], [TokenSpeedSample])] = []
    for (p, s) in toParse {
      let res = parse(p, s)
      parsedUpdates.append((p, s, res.accounts, res.speeds))
    }

    lock.lock()
    for (p, s, accs, spds) in parsedUpdates {
      customDropsByPath[p] = (s, accs, spds)
    }
    var allAccounts: [QuotaAccountInfo] = []
    var allSpeeds: [TokenSpeedSample] = []
    for p in stamps.keys.sorted() {
      if let entry = customDropsByPath[p] {
        allAccounts.append(contentsOf: entry.accounts)
        allSpeeds.append(contentsOf: entry.speeds)
      }
    }
    lock.unlock()
    return (allAccounts, allSpeeds)
  }
}
