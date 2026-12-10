import Cocoa
import Darwin
import Foundation
import SwiftUI

struct LiveAppQuotaChipItem: Identifiable, Equatable {
  let id, entityId, appName, chipLabel, provider, source, accountUser: String; let appPath, bundleId, plan: String?; let updatedAt: Date?
  let primaryWindow: QuotaWindowInfo; let primaryExpired: Bool; let secondaryWindow: QuotaWindowInfo?; let healthLevel: QuotaHealthLevel; let speed: TokenSpeedSample?; var isStandalone = false
}

private final class StampedCache<K: Equatable, V>: @unchecked Sendable {
  private let lock = NSLock(); private var key: K?, value: V; init(_ initial: V) { value = initial }
  func matches(_ next: K) -> Bool { lock.withLock { key == next } }
  func get(_ next: K, _ build: () -> V) -> V { if let hit = lock.withLock({ key == next ? value : nil }) { return hit }; let v = build(); lock.withLock { key = next; value = v }; return v }
}
private struct FileStamp: Equatable { let mtime: Date; let size: UInt64 }
private struct DropStamp: Equatable { let path: String; let stamp: FileStamp }
private struct PathStamp: Equatable { let path: String?; let stamp: FileStamp? }

private final class QuotaCacheBag: @unchecked Sendable {
  let lock = NSLock(); var lastDiscAt: Date = .distantPast, hasInit = false, disc: (codex: String?, agy: String?, claude: String?) = (nil, nil, nil)
  let magpie = StampedCache<FileStamp?, [QuotaAccountInfo]>([]), agyBundle = StampedCache<[FileStamp?], (email: String?, accounts: [QuotaAccountInfo])>((nil, []))
  let agySpeed = StampedCache<PathStamp, TokenSpeedSample?>(nil), claudeMeta = StampedCache<FileStamp?, (email: String?, plan: String?)>((nil, nil))
  let claudeHist = StampedCache<[FileStamp?], QuotaAccountInfo?>(nil), claudeSpeed = StampedCache<PathStamp, TokenSpeedSample?>(nil)
  let codex = StampedCache<PathStamp, (account: QuotaAccountInfo?, speed: TokenSpeedSample?)>((nil, nil)), customDrops = StampedCache<[String: DropStamp], (accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample])>(([], []))
}

extension MissionStore {
  private nonisolated static let quotaCache = QuotaCacheBag()
  nonisolated static let maxExternalQuotaFileBytes = 4 * 1024 * 1024
  private nonisolated static let maxScannedSessionDirs = 2048
  private nonisolated static let maxScannedSessionFiles = 256

  nonisolated static func readRegularFileCapped(path: String, maxBytes: Int = maxExternalQuotaFileBytes) -> Data? {
    guard maxBytes > 0 else { return nil }
    let fd = open(path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    guard st.st_size >= 0, st.st_size <= off_t(maxBytes) else { return nil }
    let targetLen = Int(st.st_size)
    if targetLen == 0 { return Data() }
    var out = Data()
    out.reserveCapacity(targetLen)
    var buf = [UInt8](repeating: 0, count: min(65_536, targetLen))
    while out.count < maxBytes {
      let n = read(fd, &buf, min(buf.count, maxBytes - out.count))
      if n > 0 { out.append(buf, count: n) }
      else if n == 0 { break }
      else if errno == EINTR { continue }
      else { return nil }
    }
    return out
  }

  func toggleQuotaBarLayoutMode() { quotaBarLayoutMode = quotaBarLayoutMode == .twoByTwo ? .singleRow : .twoByTwo; storage.saveSetting(key: "quota_bar_layout_mode", value: quotaBarLayoutMode.rawValue) }
  func setQuotaAllowAggregatorFallback(_ enabled: Bool) {
    guard quotaAllowAggregatorFallback != enabled else { return }; quotaAllowAggregatorFallback = enabled; storage.saveSetting(key: "quota_allow_aggregator_fallback", value: enabled)
    showToast(enabled ? "已开启已打开 App 聚合器额度补全" : "已切换为仅本机直读额度")
  }
  func openCustomQuotasDirectory() {
    let fm = FileManager.default, dir = URL(fileURLWithPath: AppPaths.customQuotasDir, isDirectory: true); try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    if ((try? fm.contentsOfDirectory(atPath: dir.path))?.filter { !$0.hasPrefix(".") } ?? []).isEmpty {
      try? "{\n  \"provider\": \"my-ai-tool\", \"name\": \"My AI Tool\", \"plan\": \"Pro\", \"isActive\": true, \"matchAliases\": [\"MyApp\"],\n  \"windows\": [{ \"label\": \"5h\", \"used\": 350, \"limit\": 1000 }, { \"label\": \"7d\", \"remainingPercent\": 64 }], \"tok_s\": 62.5, \"status\": \"Ready\"\n}\n".write(to: dir.appendingPathComponent("my-ai-tool.json.example"), atomically: true, encoding: .utf8)
    }
    NSWorkspace.shared.open(dir)
  }

  func runningDirectQuotaChips(now: Date = Date()) -> [LiveAppQuotaChipItem] {
    guard showQuotaStrip else { return [] }
    let running = entities.filter { $0.id == $0.baseId && ($0.isRunning || $0.windowCount > 0) }
    let hasTitles = directQuotaAccounts.contains { !$0.titleKeywords.isEmpty } || (quotaAllowAggregatorFallback && quotaAccounts.contains { !$0.titleKeywords.isEmpty })
    var fp = ["m=\(Int(now.timeIntervalSince1970 / 60))", "fb=\(quotaAllowAggregatorFallback ? 1 : 0)"]
    fp += running.map { "\($0.id):\($0.bundleId):\($0.processName ?? ""):\($0.windowBadge ?? ""):\(quotaProviderBindings[$0.baseId] ?? ""):\(hasTitles ? $0.windowTitle : "")" }
    fp += directQuotaAccounts.map { "d:\($0.id):\(Int($0.updatedAt?.timeIntervalSince1970 ?? 0)):\($0.isActiveAccount ? 1 : 0)" }
    if quotaAllowAggregatorFallback { fp += quotaAccounts.map { "m:\($0.id):\(Int($0.updatedAt?.timeIntervalSince1970 ?? 0))" } }
    fp += tokenSpeedByProvider.sorted { $0.key < $1.key }.map { "s:\($0.key):\(Int($0.value.tokensPerSecond)):\(Int($0.value.sampledAt.timeIntervalSince1970))" }
    let key = fp.joined(separator: "|"); if let c = cachedRunningQuotaChips, c.fingerprint == key { return c.items }
    var chips: [LiveAppQuotaChipItem] = [], matched = Set<String>()
    func addChips(_ acc: QuotaAccountInfo, _ eid: String, _ base: String, _ path: String?, _ bid: String?, _ standalone: Bool) {
      let wins = !acc.windows.isEmpty ? acc.windows : (acc.balance?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : [QuotaWindowInfo(id: "\(acc.id)#balance", label: "余额", pool: nil, usedPercent: 0, display: $0, resetsAt: nil)] } ?? []
      guard !wins.isEmpty else { return }; var pools: [String] = [], byPool: [String: [QuotaWindowInfo]] = [:]
      for w in wins { let k = w.pool?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""; if byPool[k] == nil { pools.append(k) }; byPool[k, default: []].append(w) }
      let multi = pools.filter { !$0.isEmpty }.count > 1, spd = tokenSpeedByProvider[acc.provider.lowercased()]
      for (i, pk) in pools.enumerated() {
        guard let pw = byPool[pk], !pw.isEmpty else { continue }
        let act = pw.first { !$0.isExpired(updatedAt: acc.updatedAt, now: now) }, pri = act ?? pw[0], exp = act == nil, sec = pw.first { $0.id != pri.id && !$0.isExpired(updatedAt: acc.updatedAt, now: now) }
        let label = (multi && !pk.isEmpty) ? "\(acc.provider.lowercased() == "antigravity" ? "AG" : String(base.prefix(4)))·\(pk.lowercased().contains("gemini") ? "Gem" : ((pk.lowercased().contains("claude") || pk.lowercased().contains("gpt")) ? "CG" : QuotaFormat.poolAbbrev(pk)))" : (standalone ? QuotaMatcher.providerShortName(for: acc) : base)
        chips.append(LiveAppQuotaChipItem(id: "\(eid)#\(pk.isEmpty ? "main" : pk)", entityId: eid, appName: base, chipLabel: label, provider: acc.provider, source: acc.source, accountUser: acc.user, appPath: path, bundleId: bid, plan: acc.plan, updatedAt: acc.updatedAt, primaryWindow: pri, primaryExpired: exp, secondaryWindow: sec, healthLevel: QuotaHealthLevel.from(remainingPercent: pri.remainingPercent, isExpired: exp), speed: i == 0 ? spd : nil, isStandalone: standalone))
      }
    }
    for e in running {
      guard let acc = QuotaMatcher.selectRunningAppAccount(bundleId: e.bundleId, name: e.name, boundProvider: quotaProviderBindings[e.baseId], directAccounts: directQuotaAccounts, mergedAccounts: quotaAccounts, allowAggregatorFallback: quotaAllowAggregatorFallback, now: now, processName: e.processName, windowTitle: e.windowTitle), acc.hasQuotaData else { continue }
      matched.insert(acc.provider.lowercased()); addChips(acc, e.id, e.windowBadge ?? e.name, e.appPath, e.bundleId, false)
    }
    var standalone: [String: QuotaAccountInfo] = [:]
    for acc in directQuotaAccounts where acc.hasQuotaData && acc.isActiveAccount && acc.source != "Magpie" && acc.id.hasPrefix("custom-drop/") {
      let pk = acc.provider.lowercased(); guard !matched.contains(pk) else { continue }
      if standalone[pk].map({ (acc.updatedAt ?? .distantPast) > ($0.updatedAt ?? .distantPast) }) ?? true { standalone[pk] = acc }
    }
    for pk in standalone.keys.sorted() { if let acc = standalone[pk] { addChips(acc, "quota-standalone:\(acc.provider)", QuotaMatcher.providerDisplayName(for: acc), nil, acc.bundleIds.first, true) } }
    cachedRunningQuotaChips = (key, chips); return chips
  }

  func applyTelemetry(_ tel: WidgetsTelemetry) {
    if !widgetsTelemetry.hasSamePayload(as: tel) { widgetsTelemetry = tel }
    let port = configuredGatewayPort != 7890 ? configuredGatewayPort : tel.flclash.mixedPort
    let next = GatewayStatus(port: port, online: tel.flclash.running || tel.flclash.tcpLatencyMs > 0, latencyMs: tel.flclash.proxyDelayMs ?? tel.flclash.tcpLatencyMs, engineLabel: tel.flclash.running ? "FlClash · \(tel.flclash.primaryNode)" : (tel.flclash.tcpLatencyMs > 0 ? "Proxy :\(port)" : "本机网络"))
    if gateway != next { gateway = next }
  }
  func refreshTelemetry(forcePing: Bool, forceQuota: Bool = false) async {
    guard !hasShutDown else { return }
    let tel = await telemetryService.collectAll(forcePing: forcePing, configuredPort: configuredGatewayPort)
    guard !hasShutDown else { return }
    applyTelemetry(tel)
    await refreshQuotaAccounts(force: forceQuota)
  }

  func refreshQuotaAccounts(force: Bool = false) async {
    guard !hasShutDown else { return }
    if !force && !showQuotaStrip && !settingsOpen && !(viewMode == .stage && focusRightShelfOpen && ribbonEffectiveColumns == 1) { return }
    if quotaRefreshInFlight { quotaRefreshPending = true; return }
    quotaRefreshInFlight = true
    defer { quotaRefreshInFlight = false }

    var nextForce = force
    while !hasShutDown && !Task.isCancelled {
      quotaRefreshPending = false
      let currentForce = nextForce
      let home = NSHomeDirectory(), quotaDirs = AppPaths.universalQuotasDirs()
      let res = await Task.detached(priority: .utility) { () -> ([QuotaAccountInfo]?, [QuotaAccountInfo]?, [String: TokenSpeedSample]?, Int?) in
        let fm = FileManager.default, bag = Self.quotaCache; var mtimes: [String: Date] = [:]
        func st(_ p: String?) -> FileStamp? {
          guard let p, let a = try? fm.attributesOfItem(atPath: p), (a[.type] as? FileAttributeType) == .typeRegular, let mt = a[.modificationDate] as? Date else { return nil }
          let sz = (a[.size] as? NSNumber)?.uint64Value ?? 0
          mtimes[p] = mt; return FileStamp(mtime: mt, size: sz)
        }
        let disc: (codex: String?, agy: String?, claude: String?) = {
          let now = Date(); if let h = bag.lock.withLock({ (!currentForce && now.timeIntervalSince(bag.lastDiscAt) < 20) ? bag.disc : nil }) { return h }
          let f = (Self.findLatestCodex(home + "/.codex/sessions"), SessionTranscriptService.cachedLatestPath(for: .antigravity) ?? Self.findLatestAG(home + "/.gemini/antigravity/brain"), SessionTranscriptService.cachedLatestPath(for: .claude) ?? Self.findLatestClaude(home + "/.claude/projects"))
          bag.lock.withLock { bag.disc = f; bag.lastDiscAt = now }; return f
        }()
        let mpDir = home + "/.config/magpie", pMp = mpDir + "/quotas.json", agBase = home + "/.gemini/antigravity/plugin_data/agy-powertools"
        let (pAgyS, pAgyT, pAgyA, pGoog) = (agBase + "/quota-samples.json", agBase + "/account-timeline.json", agBase + "/accounts.json", home + "/.gemini/google_accounts.json")
        let (pClH, pClM) = (home + "/Library/Application Support/Claude/plan-usage-history.json", home + "/.claude.json")
        let mpSt = fm.fileExists(atPath: mpDir) ? st(pMp) : nil, agySt = [st(pAgyS), st(pAgyT), st(pAgyA), st(pGoog)], agyKey = PathStamp(path: disc.agy, stamp: st(disc.agy))
        let clMSt = st(pClM), clHSt = [st(pClH), clMSt], clKey = PathStamp(path: disc.claude, stamp: st(disc.claude)), cxKey = PathStamp(path: disc.codex, stamp: st(disc.codex))
        var drops: [String: DropStamp] = [:]; for f in AppPaths.discoverQuotaDropFiles(in: quotaDirs) { mtimes[f.resolvedPath] = f.mtime; drops[f.resolvedPath] = DropStamp(path: f.path, stamp: FileStamp(mtime: f.mtime, size: f.size)) }
        let first = bag.lock.withLock { let f = !bag.hasInit; bag.hasInit = true; return f }
        guard currentForce || first || !bag.magpie.matches(mpSt) || !bag.agyBundle.matches(agySt) || !bag.agySpeed.matches(agyKey) || !bag.claudeMeta.matches(clMSt) || !bag.claudeHist.matches(clHSt) || !bag.claudeSpeed.matches(clKey) || !bag.codex.matches(cxKey) || !bag.customDrops.matches(drops) else { return (nil, nil, nil, nil) }
        let magpie = bag.magpie.get(mpSt) { mpSt == nil ? [] : (Self.readRegularFileCapped(path: pMp).map(QuotaParser.parse) ?? []) }
        let agyRes = bag.agyBundle.get(agySt) {
          let tl = Self.readRegularFileCapped(path: pAgyT), ga = Self.readRegularFileCapped(path: pGoog), ac = Self.readRegularFileCapped(path: pAgyA)
          var accs = ac.map(LocalQuotaParser.parseAntigravityAccountsSnapshot) ?? []
          if let sd = Self.readRegularFileCapped(path: pAgyS) { accs += LocalQuotaParser.parseAntigravitySamples(sd, tiers: LocalQuotaParser.parseAntigravityTiers(accountsData: ac)) }
          return (LocalQuotaParser.parseAntigravityActiveEmail(timelineData: tl, googleAccountsData: ga, accountsData: ac), accs)
        }
        let agySpd = bag.agySpeed.get(agyKey) { disc.agy.flatMap { p in FileTailReader.readTailData(path: p, maxBytes: 65_536).flatMap { LocalTokenSpeedParser.parseAntigravityTranscript($0.data, fallbackEndAt: mtimes[p]) } } }
        let clMeta = bag.claudeMeta.get(clMSt) { clMSt == nil ? (nil, nil) : (Self.readRegularFileCapped(path: pClM).map(LocalQuotaParser.parseClaudeAccountMeta) ?? (nil, nil)) }
        let clHist = bag.claudeHist.get(clHSt) { Self.readRegularFileCapped(path: pClH).flatMap { LocalQuotaParser.parseClaudeUsageHistory($0, email: clMeta.email, plan: clMeta.plan) } }
        let clSpd = bag.claudeSpeed.get(clKey) { disc.claude.flatMap { FileTailReader.readTailData(path: $0, maxBytes: 65_536).flatMap { LocalTokenSpeedParser.parseClaudeSession($0.data) } } }
        let cxRes = bag.codex.get(cxKey) { guard let p = disc.codex, let t = FileTailReader.readTailData(path: p, maxBytes: 65_536)?.data else { return (nil, nil) }; return (LocalQuotaParser.parseCodexSessionRateLimits(t, fallbackUpdatedAt: mtimes[p]), LocalTokenSpeedParser.parseCodexSession(t)) }
        let dropRes = bag.customDrops.get(drops) {
          var accs: [QuotaAccountInfo] = [], spds: [TokenSpeedSample] = []
          for r in drops.keys.sorted() { if let d = Self.readRegularFileCapped(path: r, maxBytes: 512 * 1024), let e = drops[r] { let b = LocalQuotaParser.parseUniversalQuotaJSON(d, fallbackUpdatedAt: e.stamp.mtime, fileName: (e.path as NSString).lastPathComponent); accs += b.accounts; spds += b.speeds } }
          return (accs, spds)
        }
        let direct = agyRes.accounts + [clHist, cxRes.account].compactMap { $0 } + dropRes.accounts; var activeUsers: [String: String] = [:], speeds: [String: TokenSpeedSample] = [:]
        if let e = agyRes.email { activeUsers["antigravity"] = e }; if let e = clMeta.email { activeUsers["claude"] = e }
        if let s = agySpd { speeds["antigravity"] = s }; if let s = clSpd { speeds["claude"] = s }; if let s = cxRes.speed { speeds["codex"] = s }
        for spd in dropRes.speeds where speeds[spd.provider].map({ spd.sampledAt > $0.sampledAt }) ?? true { speeds[spd.provider] = spd }
        return (QuotaMerger.merge(direct: direct, magpie: magpie, activeUsersByProvider: activeUsers), QuotaMerger.merge(direct: direct, magpie: [], activeUsersByProvider: activeUsers), speeds, dropRes.accounts.count)
      }.value
      guard !hasShutDown && !Task.isCancelled else { break }
      if let p = res.0, p != quotaAccounts { quotaAccounts = p }
      if let d = res.1, d != directQuotaAccounts { directQuotaAccounts = d }
      if let s = res.2, s != tokenSpeedByProvider { tokenSpeedByProvider = s }
      if let c = res.3, c != customQuotaDropCount { customQuotaDropCount = c }
      if quotaRefreshPending { nextForce = false; continue }
      break
    }
  }

  func setQuotaProviderBinding(for baseId: String, provider: String?) {
    let t = provider?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""; quotaProviderBindings[baseId] = t.isEmpty ? nil : t; storage.saveSetting(key: "quota_provider_bindings", value: quotaProviderBindings)
    showToast(t.isEmpty ? "已恢复自动匹配订阅额度" : "已绑定 \(quotaAccounts.first { $0.provider.caseInsensitiveCompare(t) == .orderedSame }.map(QuotaMatcher.providerDisplayName) ?? t) 额度到当前 App")
  }
  private nonisolated static func newestJSONL(in dir: String) -> (String, Date)? {
    let dirURL = URL(fileURLWithPath: dir, isDirectory: true)
    guard let urls = try? FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
    var best: (String, Date)?
    var scanned = 0
    for u in urls where u.pathExtension.lowercased() == "jsonl" {
      scanned += 1; if scanned > maxScannedSessionFiles { break }
      guard let rv = try? u.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), rv.isRegularFile == true, let mt = rv.contentModificationDate else { continue }
      if best.map({ mt > $0.1 }) ?? true { best = (u.path, mt) }
    }
    return best
  }
  private nonisolated static func findLatestCodex(_ root: String) -> String? {
    func dirs(_ d: String, cap: Int) -> [String] { Array(((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.allSatisfy(\.isNumber) }.sorted(by: >).prefix(cap)).map { "\(d)/\($0)" } }
    for y in dirs(root, cap: 3) { for m in dirs(y, cap: 12) { for d in dirs(m, cap: 31) { if let b = newestJSONL(in: d) { return b.0 } } } }; return nil
  }
  private nonisolated static func recentSubdirs(in root: String, topK: Int) -> [URL] {
    let rootURL = URL(fileURLWithPath: root, isDirectory: true)
    guard let urls = try? FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
    var ranked: [(URL, Date)] = []
    ranked.reserveCapacity(min(urls.count, maxScannedSessionDirs))
    for u in urls.prefix(maxScannedSessionDirs) {
      guard let rv = try? u.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey]), rv.isDirectory == true else { continue }
      ranked.append((u, rv.contentModificationDate ?? .distantPast))
    }
    return ranked.sorted { $0.1 > $1.1 }.prefix(topK).map(\.0)
  }
  private nonisolated static func findLatestAG(_ root: String) -> String? {
    let fm = FileManager.default
    var best: (String, Date)?
    for dirURL in recentSubdirs(in: root, topK: 16) {
      let p = dirURL.appendingPathComponent(".system_generated/logs/transcript.jsonl").path
      if let mt = (try? fm.attributesOfItem(atPath: p)[.modificationDate]) as? Date {
        if best.map({ mt > $0.1 }) ?? true { best = (p, mt) }
      }
    }
    return best?.0
  }
  private nonisolated static func findLatestClaude(_ root: String) -> String? {
    return recentSubdirs(in: root, topK: 8).compactMap { newestJSONL(in: $0.path) }.max { $0.1 < $1.1 }?.0
  }
  func selectFlClashProxy(groupName: String, proxyName: String) {
    let snap = widgetsTelemetry.flclash
    Task { [weak self] in
      guard let self, !self.hasShutDown else { return }
      let (ok, msg) = await self.telemetryService.selectFlClashProxy(groupName: groupName, proxyName: proxyName, telemetry: snap)
      guard !self.hasShutDown else { return }
      self.showToast(msg)
      if ok { try? await Task.sleep(nanoseconds: 350_000_000); guard !self.hasShutDown else { return }; await self.refreshTelemetry(forcePing: true) }
    }
  }
  func selectFlClashMode(_ mode: String) {
    Task { [weak self] in
      guard let self, !self.hasShutDown else { return }
      let (ok, msg) = await self.telemetryService.selectFlClashMode(mode)
      guard !self.hasShutDown else { return }
      self.showToast(msg)
      if ok { try? await Task.sleep(nanoseconds: 250_000_000); guard !self.hasShutDown else { return }; self.telemetryService.invalidateFlClashCache(); await self.refreshTelemetry(forcePing: false) }
    }
  }
}
