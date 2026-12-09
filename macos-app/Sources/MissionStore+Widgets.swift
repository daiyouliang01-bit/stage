import Cocoa
import Foundation
import SwiftUI

struct LiveAppQuotaChipItem: Identifiable, Equatable {
  let id, entityId, appName, chipLabel, provider, source, accountUser: String
  let appPath, bundleId, plan: String?
  let updatedAt: Date?
  let primaryWindow: QuotaWindowInfo
  let primaryExpired: Bool
  let secondaryWindow: QuotaWindowInfo?
  let healthLevel: QuotaHealthLevel
  let speed: TokenSpeedSample?
  var isStandalone: Bool = false
}

/// Reusable stamped cache replacing 7× duplicated local quota caches (`PERF-010`).
private final class StampedCache<K: Equatable, V>: @unchecked Sendable {
  private let lock = NSLock()
  private var key: K?
  private var value: V
  init(_ initial: V) { self.value = initial }
  func matches(_ nextKey: K) -> Bool { lock.withLock { key == nextKey } }
  func get(_ nextKey: K, compute: () -> V) -> V {
    if let hit = lock.withLock({ key == nextKey ? value : nil }) { return hit }
    let fresh = compute()
    lock.withLock { key = nextKey; value = fresh }
    return fresh
  }
}

private struct FileStamp: Equatable { let mtime: Date; let size: UInt64 }
private struct DropStamp: Equatable { let path: String; let stamp: FileStamp }
private struct PathStamp: Equatable { let path: String?; let stamp: FileStamp? }

private final class QuotaCacheBag: @unchecked Sendable {
  let lock = NSLock()
  var lastDiscoveryAt: Date = .distantPast, hasInitialized = false
  var discovered: (codex: String?, agy: String?, claude: String?) = (nil, nil, nil)
  let magpie = StampedCache<FileStamp?, [QuotaAccountInfo]>([])
  let agyBundle = StampedCache<[FileStamp?], (email: String?, accounts: [QuotaAccountInfo])>((nil, []))
  let agySpeed = StampedCache<PathStamp, TokenSpeedSample?>(nil)
  let claudeMeta = StampedCache<FileStamp?, (email: String?, plan: String?)>((nil, nil))
  let claudeHist = StampedCache<[FileStamp?], QuotaAccountInfo?>(nil)
  let claudeSpeed = StampedCache<PathStamp, TokenSpeedSample?>(nil)
  let codex = StampedCache<PathStamp, (account: QuotaAccountInfo?, speed: TokenSpeedSample?)>((nil, nil))
  let customDrops = StampedCache<[String: DropStamp], (accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample])>(([], []))
}

extension MissionStore {
  private nonisolated static let quotaCache = QuotaCacheBag()

  func toggleQuotaBarLayoutMode() {
    quotaBarLayoutMode = (quotaBarLayoutMode == .twoByTwo) ? .singleRow : .twoByTwo
    storage.saveSetting(key: "quota_bar_layout_mode", value: quotaBarLayoutMode.rawValue)
  }

  func setQuotaAllowAggregatorFallback(_ enabled: Bool) {
    guard quotaAllowAggregatorFallback != enabled else { return }
    quotaAllowAggregatorFallback = enabled; storage.saveSetting(key: "quota_allow_aggregator_fallback", value: enabled)
    showToast(enabled ? "已开启已打开 App 聚合器额度补全" : "已切换为仅本机直读额度")
  }

  func openCustomQuotasDirectory() {
    let fm = FileManager.default, dirURL = URL(fileURLWithPath: AppPaths.customQuotasDir, isDirectory: true)
    try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
    if ((try? fm.contentsOfDirectory(atPath: dirURL.path))?.filter { !$0.hasPrefix(".") } ?? []).isEmpty {
      let ex = "{\n  \"provider\": \"my-ai-tool\", \"name\": \"My AI Tool\", \"plan\": \"Pro\", \"isActive\": true,\n  \"matchAliases\": [\"MyApp\"],\n  \"windows\": [{ \"label\": \"5h\", \"used\": 350, \"limit\": 1000 }, { \"label\": \"7d\", \"remainingPercent\": 64 }],\n  \"tok_s\": 62.5, \"status\": \"Ready\"\n}\n"
      try? ex.write(to: dirURL.appendingPathComponent("my-ai-tool.json.example"), atomically: true, encoding: .utf8)
    }
    NSWorkspace.shared.open(dirURL)
  }

  func runningDirectQuotaChips(now: Date = Date()) -> [LiveAppQuotaChipItem] {
    guard showQuotaStrip else { return [] }
    let runningApps = entities.filter { $0.id == $0.baseId && ($0.isRunning || $0.windowCount > 0) }
    let hasTitleRules = directQuotaAccounts.contains { !$0.titleKeywords.isEmpty }
      || (quotaAllowAggregatorFallback && quotaAccounts.contains { !$0.titleKeywords.isEmpty })
    var fp = ["m=\(Int(now.timeIntervalSince1970 / 60))", "fb=\(quotaAllowAggregatorFallback ? 1 : 0)"]
    fp.append(contentsOf: runningApps.map { "\($0.id):\($0.bundleId):\($0.processName ?? ""):\($0.windowBadge ?? ""):\(quotaProviderBindings[$0.baseId] ?? ""):\(hasTitleRules ? $0.windowTitle : "")" })
    fp.append(contentsOf: directQuotaAccounts.map { "d:\($0.id):\(Int($0.updatedAt?.timeIntervalSince1970 ?? 0)):\($0.isActiveAccount ? 1 : 0)" })
    if quotaAllowAggregatorFallback { fp.append(contentsOf: quotaAccounts.map { "m:\($0.id):\(Int($0.updatedAt?.timeIntervalSince1970 ?? 0))" }) }
    fp.append(contentsOf: tokenSpeedByProvider.sorted { $0.key < $1.key }.map { "s:\($0.key):\(Int($0.value.tokensPerSecond)):\(Int($0.value.sampledAt.timeIntervalSince1970))" })
    let fingerprint = fp.joined(separator: "|")
    if let cached = cachedRunningQuotaChips, cached.fingerprint == fingerprint { return cached.items }

    var chips: [LiveAppQuotaChipItem] = [], matchedProviders = Set<String>()
    func appendChips(for acc: QuotaAccountInfo, entityId: String, baseName: String, appPath: String?, bundleId: String?, isStandalone: Bool) {
      let windows: [QuotaWindowInfo] = !acc.windows.isEmpty ? acc.windows : (acc.balance?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
        $0.isEmpty ? nil : [QuotaWindowInfo(id: "\(acc.id)#balance", label: "余额", pool: nil, usedPercent: 0, display: $0, resetsAt: nil)]
      } ?? []
      guard !windows.isEmpty else { return }
      var pools: [String] = [], byPool: [String: [QuotaWindowInfo]] = [:]
      for w in windows {
        let k = w.pool?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if byPool[k] == nil { pools.append(k) }
        byPool[k, default: []].append(w)
      }
      let multiPool = pools.filter { !$0.isEmpty }.count > 1
      let speed = tokenSpeedByProvider[acc.provider.lowercased()]
      for (idx, pk) in pools.enumerated() {
        guard let pw = byPool[pk], !pw.isEmpty else { continue }
        let active = pw.first { !$0.isExpired(updatedAt: acc.updatedAt, now: now) }
        let primary = active ?? pw[0], expired = (active == nil)
        let secondary = pw.first { $0.id != primary.id && !$0.isExpired(updatedAt: acc.updatedAt, now: now) }
        let shortLabel: String = {
          guard multiPool, !pk.isEmpty else { return isStandalone ? QuotaMatcher.providerShortName(for: acc) : baseName }
          let l = pk.lowercased()
          let ps = l.contains("gemini") ? "Gem" : ((l.contains("claude") || l.contains("gpt")) ? "CG" : QuotaFormat.poolAbbrev(pk))
          return "\(acc.provider.lowercased() == "antigravity" ? "AG" : String(baseName.prefix(4)))·\(ps)"
        }()
        chips.append(LiveAppQuotaChipItem(
          id: "\(entityId)#\(pk.isEmpty ? "main" : pk)", entityId: entityId, appName: baseName, chipLabel: shortLabel,
          provider: acc.provider, source: acc.source, accountUser: acc.user, appPath: appPath, bundleId: bundleId,
          plan: acc.plan, updatedAt: acc.updatedAt, primaryWindow: primary, primaryExpired: expired, secondaryWindow: secondary,
          healthLevel: QuotaHealthLevel.from(remainingPercent: primary.remainingPercent, isExpired: expired),
          speed: idx == 0 ? speed : nil, isStandalone: isStandalone
        ))
      }
    }

    for ent in runningApps {
      guard let acc = QuotaMatcher.selectRunningAppAccount(
        bundleId: ent.bundleId, name: ent.name, boundProvider: quotaProviderBindings[ent.baseId],
        directAccounts: directQuotaAccounts, mergedAccounts: quotaAccounts,
        allowAggregatorFallback: quotaAllowAggregatorFallback, now: now,
        processName: ent.processName, windowTitle: ent.windowTitle
      ), acc.hasQuotaData else { continue }
      matchedProviders.insert(acc.provider.lowercased())
      appendChips(for: acc, entityId: ent.id, baseName: ent.windowBadge ?? ent.name, appPath: ent.appPath, bundleId: ent.bundleId, isStandalone: false)
    }

    // BUG-062: Expose active standalone CLI/API `quotas.d` accounts even without a running GUI app.
    var standaloneByProv: [String: QuotaAccountInfo] = [:]
    for acc in directQuotaAccounts where acc.hasQuotaData && acc.isActiveAccount && acc.source != "Magpie" && acc.id.hasPrefix("custom-drop/") {
      let pk = acc.provider.lowercased()
      guard !matchedProviders.contains(pk) else { continue }
      if let prev = standaloneByProv[pk] {
        if (acc.updatedAt ?? .distantPast) > (prev.updatedAt ?? .distantPast) { standaloneByProv[pk] = acc }
      } else { standaloneByProv[pk] = acc }
    }
    for pk in standaloneByProv.keys.sorted() {
      guard let acc = standaloneByProv[pk] else { continue }
      appendChips(for: acc, entityId: "quota-standalone:\(acc.provider)", baseName: QuotaMatcher.providerDisplayName(for: acc),
                  appPath: nil, bundleId: acc.bundleIds.first, isStandalone: true)
    }
    cachedRunningQuotaChips = (fingerprint, chips)
    return chips
  }

  func applyTelemetry(_ tel: WidgetsTelemetry) {
    if !widgetsTelemetry.hasSamePayload(as: tel) { widgetsTelemetry = tel }
    let port = configuredGatewayPort != 7890 ? configuredGatewayPort : tel.flclash.mixedPort
    let label = tel.flclash.running ? "FlClash · \(tel.flclash.primaryNode)" : (tel.flclash.tcpLatencyMs > 0 ? "Proxy :\(port)" : "本机网络")
    let next = GatewayStatus(port: port, online: tel.flclash.running || tel.flclash.tcpLatencyMs > 0,
                             latencyMs: tel.flclash.proxyDelayMs ?? tel.flclash.tcpLatencyMs, engineLabel: label)
    if gateway != next { gateway = next }
  }

  func refreshTelemetry(forcePing: Bool, forceQuota: Bool = false) async {
    applyTelemetry(await telemetryService.collectAll(forcePing: forcePing, configuredPort: configuredGatewayPort))
    await refreshQuotaAccounts(force: forceQuota)
  }

  func refreshQuotaAccounts(force: Bool = false) async {
    if !force && !showQuotaStrip && !settingsOpen && !(viewMode == .stage && focusRightShelfOpen && ribbonEffectiveColumns == 1) { return }
    if quotaRefreshInFlight { quotaRefreshPending = true; return }
    quotaRefreshInFlight = true; defer { quotaRefreshInFlight = false }
    let home = NSHomeDirectory(), quotaDirs = AppPaths.universalQuotasDirs()
    let res = await Task.detached(priority: .utility) { () -> ([String: Date], [QuotaAccountInfo]?, [QuotaAccountInfo]?, [String: TokenSpeedSample]?, Int?) in
      let fm = FileManager.default, bag = Self.quotaCache
      var mtimes: [String: Date] = [:]
      func st(_ p: String?) -> FileStamp? {
        guard let p, let a = try? fm.attributesOfItem(atPath: p), (a[.type] as? FileAttributeType) == .typeRegular, let mt = a[.modificationDate] as? Date else { return nil }
        mtimes[p] = mt; return FileStamp(mtime: mt, size: (a[.size] as? NSNumber)?.uint64Value ?? 0)
      }
      let disc: (codex: String?, agy: String?, claude: String?) = {
        let now = Date()
        if let hit = bag.lock.withLock({ (!force && now.timeIntervalSince(bag.lastDiscoveryAt) < 20.0) ? bag.discovered : nil }) { return hit }
        let fresh = (
          Self.findLatestCodexSessionPath(root: home + "/.codex/sessions"),
          SessionTranscriptService.cachedLatestPath(for: .antigravity) ?? Self.findLatestAntigravityTranscriptPath(root: home + "/.gemini/antigravity/brain"),
          SessionTranscriptService.cachedLatestPath(for: .claude) ?? Self.findLatestClaudeSessionPath(root: home + "/.claude/projects")
        )
        bag.lock.withLock { bag.discovered = fresh; bag.lastDiscoveryAt = now }
        return fresh
      }()

      let mpDir = home + "/.config/magpie", pMp = mpDir + "/quotas.json"
      let pAgyS = home + "/.gemini/antigravity/plugin_data/agy-powertools/quota-samples.json"
      let pAgyT = home + "/.gemini/antigravity/plugin_data/agy-powertools/account-timeline.json"
      let pAgyA = home + "/.gemini/antigravity/plugin_data/agy-powertools/accounts.json"
      let pGoog = home + "/.gemini/google_accounts.json"
      let pClH = home + "/Library/Application Support/Claude/plan-usage-history.json", pClM = home + "/.claude.json"

      let mpSt = fm.fileExists(atPath: mpDir) ? st(pMp) : nil
      let agySt = [st(pAgyS), st(pAgyT), st(pAgyA), st(pGoog)], agyKey = PathStamp(path: disc.agy, stamp: st(disc.agy))
      let clMSt = st(pClM), clHSt = [st(pClH), clMSt], clKey = PathStamp(path: disc.claude, stamp: st(disc.claude)), cxKey = PathStamp(path: disc.codex, stamp: st(disc.codex))
      var drops: [String: DropStamp] = [:]
      for f in AppPaths.discoverQuotaDropFiles(in: quotaDirs) {
        mtimes[f.resolvedPath] = f.mtime
        drops[f.resolvedPath] = DropStamp(path: f.path, stamp: FileStamp(mtime: f.mtime, size: f.size))
      }
      let first = bag.lock.withLock { () -> Bool in let f = !bag.hasInitialized; bag.hasInitialized = true; return f }
      guard force || first || !bag.magpie.matches(mpSt) || !bag.agyBundle.matches(agySt) || !bag.agySpeed.matches(agyKey)
        || !bag.claudeMeta.matches(clMSt) || !bag.claudeHist.matches(clHSt) || !bag.claudeSpeed.matches(clKey)
        || !bag.codex.matches(cxKey) || !bag.customDrops.matches(drops) else { return (mtimes, nil, nil, nil, nil) }

      let magpie = bag.magpie.get(mpSt) { mpSt == nil ? [] : (fm.contents(atPath: pMp).map(QuotaParser.parse) ?? []) }
      let agyRes = bag.agyBundle.get(agySt) {
        let tl = fm.contents(atPath: pAgyT), ga = fm.contents(atPath: pGoog), ac = fm.contents(atPath: pAgyA)
        var accs = ac.map(LocalQuotaParser.parseAntigravityAccountsSnapshot) ?? []
        if let sd = fm.contents(atPath: pAgyS) { accs.append(contentsOf: LocalQuotaParser.parseAntigravitySamples(sd, tiers: LocalQuotaParser.parseAntigravityTiers(accountsData: ac))) }
        return (LocalQuotaParser.parseAntigravityActiveEmail(timelineData: tl, googleAccountsData: ga, accountsData: ac), accs)
      }
      let agySpd = bag.agySpeed.get(agyKey) { disc.agy.flatMap { p in FileTailReader.readTailData(path: p, maxBytes: 65_536).flatMap { LocalTokenSpeedParser.parseAntigravityTranscript($0.data, fallbackEndAt: mtimes[p]) } } }
      let clMeta = bag.claudeMeta.get(clMSt) { clMSt == nil ? (nil, nil) : (fm.contents(atPath: pClM).map(LocalQuotaParser.parseClaudeAccountMeta) ?? (nil, nil)) }
      let clHist = bag.claudeHist.get(clHSt) { fm.contents(atPath: pClH).flatMap { LocalQuotaParser.parseClaudeUsageHistory($0, email: clMeta.email, plan: clMeta.plan) } }
      let clSpd = bag.claudeSpeed.get(clKey) { disc.claude.flatMap { FileTailReader.readTailData(path: $0, maxBytes: 65_536).flatMap { LocalTokenSpeedParser.parseClaudeSession($0.data) } } }
      let cxRes = bag.codex.get(cxKey) {
        guard let p = disc.codex, let t = FileTailReader.readTailData(path: p, maxBytes: 65_536)?.data else { return (nil, nil) }
        return (LocalQuotaParser.parseCodexSessionRateLimits(t, fallbackUpdatedAt: mtimes[p]), LocalTokenSpeedParser.parseCodexSession(t))
      }
      let dropRes = bag.customDrops.get(drops) {
        var accs: [QuotaAccountInfo] = [], spds: [TokenSpeedSample] = []
        for resolved in drops.keys.sorted() {
          if let d = fm.contents(atPath: resolved), let entry = drops[resolved] {
            let b = LocalQuotaParser.parseUniversalQuotaJSON(d, fallbackUpdatedAt: entry.stamp.mtime, fileName: (entry.path as NSString).lastPathComponent)
            accs.append(contentsOf: b.accounts); spds.append(contentsOf: b.speeds)
          }
        }
        return (accs, spds)
      }

      let direct = agyRes.accounts + [clHist, cxRes.account].compactMap { $0 } + dropRes.accounts
      var activeUsers: [String: String] = [:], speeds: [String: TokenSpeedSample] = [:]
      if let e = agyRes.email { activeUsers["antigravity"] = e }; if let e = clMeta.email { activeUsers["claude"] = e }
      if let s = agySpd { speeds["antigravity"] = s }; if let s = clSpd { speeds["claude"] = s }; if let s = cxRes.speed { speeds["codex"] = s }
      for spd in dropRes.speeds where speeds[spd.provider].map({ spd.sampledAt > $0.sampledAt }) ?? true { speeds[spd.provider] = spd }
      return (mtimes, QuotaMerger.merge(direct: direct, magpie: magpie, activeUsersByProvider: activeUsers),
              QuotaMerger.merge(direct: direct, magpie: [], activeUsersByProvider: activeUsers), speeds, dropRes.accounts.count)
    }.value

    quotaFileMtimes = res.0
    if let p = res.1, p != quotaAccounts { quotaAccounts = p }
    if let d = res.2, d != directQuotaAccounts { directQuotaAccounts = d }
    if let s = res.3, s != tokenSpeedByProvider { tokenSpeedByProvider = s }
    if let c = res.4, c != customQuotaDropCount { customQuotaDropCount = c }
    if quotaRefreshPending { quotaRefreshPending = false; await refreshQuotaAccounts(force: false) }
  }

  func setQuotaProviderBinding(for baseId: String, provider: String?) {
    let trimmed = provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    quotaProviderBindings[baseId] = trimmed.isEmpty ? nil : trimmed
    storage.saveSetting(key: "quota_provider_bindings", value: quotaProviderBindings)
    if trimmed.isEmpty { showToast("已恢复自动匹配订阅额度"); return }
    let label = quotaAccounts.first(where: { $0.provider.caseInsensitiveCompare(trimmed) == .orderedSame }).map(QuotaMatcher.providerDisplayName) ?? trimmed
    showToast("已绑定 \(label) 额度到当前 App")
  }

  private nonisolated static func newestJSONL(in dir: String) -> (path: String, mtime: Date)? {
    let fm = FileManager.default; var best: (path: String, mtime: Date)?
    for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".jsonl") {
      let full = dir + "/" + f; if let mt = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date, best == nil || mt > best!.mtime { best = (full, mt) }
    }
    return best
  }
  private nonisolated static func findLatestCodexSessionPath(root: String) -> String? {
    func numDirs(_ d: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.allSatisfy(\.isNumber) }.sorted(by: >).map { d + "/" + $0 } }
    for y in numDirs(root) { for m in numDirs(y) { for d in numDirs(m) { if let b = newestJSONL(in: d) { return b.path } } } }; return nil
  }
  private nonisolated static func findLatestAntigravityTranscriptPath(root: String) -> String? {
    let fm = FileManager.default; var best: (path: String, mtime: Date)?
    for d in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where !d.hasPrefix(".") {
      let full = root + "/" + d + "/.system_generated/logs/transcript.jsonl"
      if let mt = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date, best == nil || mt > best!.mtime { best = (full, mt) }
    }
    return best?.path
  }
  private nonisolated static func findLatestClaudeSessionPath(root: String) -> String? {
    let fm = FileManager.default
    let dirs = ((try? fm.contentsOfDirectory(atPath: root)) ?? []).filter { !$0.hasPrefix(".") }.map { p -> (String, Date) in
      let full = root + "/" + p; return (full, ((try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date) ?? .distantPast)
    }.sorted { $0.1 > $1.1 }.prefix(8)
    var best: (path: String, mtime: Date)?
    for (d, _) in dirs { if let hit = newestJSONL(in: d), best == nil || hit.mtime > best!.mtime { best = hit } }
    return best?.path
  }
  func selectFlClashProxy(groupName: String, proxyName: String) {
    let snap = widgetsTelemetry.flclash
    Task { let (ok, msg) = await telemetryService.selectFlClashProxy(groupName: groupName, proxyName: proxyName, telemetry: snap); showToast(msg); if ok { try? await Task.sleep(nanoseconds: 350_000_000); await refreshTelemetry(forcePing: true) } }
  }
  func selectFlClashMode(_ mode: String) {
    Task { let (ok, msg) = await telemetryService.selectFlClashMode(mode); showToast(msg); if ok { try? await Task.sleep(nanoseconds: 250_000_000); telemetryService.invalidateFlClashCache(); await refreshTelemetry(forcePing: false) } }
  }
  func setGatewayPort(_ port: Int) {
    guard port > 0 && port < 65536 else { return }
    configuredGatewayPort = port; storage.saveSetting(key: "gateway_port", value: port)
    Task { await refreshTelemetry(forcePing: true); showToast("网关探测端口已切换为 \(port)") }
  }
}
