import Foundation

// Pure quota & local token-speed engine (Foundation-only, zero regex, lock-free ASCII ISO8601).
private let maxQuotaJSONBytes = 8 * 1024 * 1024
private let maxParsedSamples = 20_000
private let maxUniversalEntries = 512
private let maxWindowsPerAccount = 64

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
private func trim(_ v: Any?) -> String? { (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
private func trimLow(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
private func jsonObj(_ d: Data) -> [String: Any]? { guard d.count <= maxQuotaJSONBytes else { return nil }; return try? JSONSerialization.jsonObject(with: d) as? [String: Any] }
private func jsonArr(_ d: Data) -> [[String: Any]]? { guard d.count <= maxQuotaJSONBytes else { return nil }; return try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] }
private func jsonFiniteDouble(_ v: Any?) -> Double? {
  if let d = v as? Double { return d.isFinite ? d : nil }; if let i = v as? Int { return Double(i) }
  if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { let d = n.doubleValue; return d.isFinite ? d : nil }; return nil
}
private func jsonFuzzyDouble(_ v: Any?) -> Double? {
  if let d = jsonFiniteDouble(v) { return d }; guard var t = trim(v) else { return nil }
  if t.hasSuffix("%") { t = String(t.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }; return Double(t).flatMap { $0.isFinite ? $0 : nil }
}
private func clampInt(_ v: Double, round: Bool = false, min lo: Int = Int.min, max hi: Int = Int.max) -> Int? {
  guard v.isFinite else { return nil }; let x = round ? v.rounded() : v; return !x.isFinite ? nil : (x >= Double(hi) ? hi : (x <= Double(lo) ? lo : Int(x)))
}
private func jsonSafeInt(_ v: Any?, min lo: Int = Int.min, max hi: Int = Int.max) -> Int? { (v as? Int).map { max(lo, min(hi, $0)) } ?? jsonFiniteDouble(v).flatMap { clampInt($0, round: true, min: lo, max: hi) } }
private func safeEpochDate(_ sec: Double) -> Date? { (sec.isFinite && (-62_135_596_800...253_402_300_799).contains(sec)) ? Date(timeIntervalSince1970: sec) : nil }
private func sortAccountsDesc(_ a: QuotaAccountInfo, _ b: QuotaAccountInfo) -> Bool { let da = a.updatedAt ?? .distantPast, db = b.updatedAt ?? .distantPast; return da != db ? da > db : a.id < b.id }
private func splitJSONLSlices(_ data: Data, maxTrailingSlices: Int = 2000) -> [Data.SubSequence] {
  var out: [Data.SubSequence] = [], s = data.startIndex
  while s < data.endIndex {
    let e = data[s..<data.endIndex].firstIndex(of: 0x0A) ?? data.endIndex, le = (e > s && data[data.index(before: e)] == 0x0D) ? data.index(before: e) : e
    if le > s { out.append(data[s..<le]) }; s = e < data.endIndex ? data.index(after: e) : data.endIndex
  }
  return out.count > maxTrailingSlices ? Array(out.suffix(maxTrailingSlices)) : out
}

struct QuotaWindowInfo: Equatable, Identifiable {
  let id, label: String; let pool: String?; let usedPercent: Double; let display: String?; let resetsAt: Date?; let windowDurationSeconds: TimeInterval?
  init(id: String, label: String, pool: String?, usedPercent: Double, display: String?, resetsAt: Date?, windowDurationSeconds: TimeInterval? = nil) {
    self.id = id; self.label = label; self.pool = pool; self.display = display; self.resetsAt = resetsAt
    self.usedPercent = usedPercent.isFinite ? max(0, min(100, usedPercent)) : 0; self.windowDurationSeconds = windowDurationSeconds.flatMap { $0.isFinite ? $0 : nil }
  }
  var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }
  func isExpired(updatedAt: Date?, now: Date = Date()) -> Bool { resetsAt.map { $0 <= now } ?? windowDurationSeconds.flatMap { d in d > 0 ? updatedAt.map { now.timeIntervalSince($0) > d } : nil } ?? false }
}
struct QuotaAccountInfo: Equatable, Identifiable {
  let id, provider, name, user: String; let plan: String?; let updatedAt: Date?; let windows: [QuotaWindowInfo]
  var balance: String? = nil, source: String = "Magpie", isActiveAccount: Bool = false
  var matchAliases: [String] = [], bundleIds: [String] = [], processNames: [String] = [], titleKeywords: [String] = [], statusText: String? = nil
  var hasQuotaData: Bool { !windows.isEmpty || (balance?.isEmpty == false) }
}
struct UniversalQuotaBundle: Equatable { let accounts: [QuotaAccountInfo]; let speeds: [TokenSpeedSample] }
struct QuotaEntityQuery: Equatable { var bundleId: String? = nil, processName: String? = nil; var appName: String; var windowTitle: String? = nil, boundProvider: String? = nil }

enum QuotaParser {
  private static let periodTable = ["weekly": "每周", "week": "每周", "month": "本月", "monthly": "本月", "daily": "每日", "day": "每日", "hourly": "每小时", "hour": "每小时", "minute": "每分钟", "minutes": "每分钟", "rpm": "每分钟", "tpm": "每分钟", "rpd": "每日", "tpd": "每日", "today": "今日", "session": "本轮", "rolling": "滚动", "cycle": "周期", "credits": "积分", "extra credits": "附加积分", "add-on credits": "附加积分", "total credits": "积分合计", "daily grant": "每日赠送"]
  static func parse(_ data: Data) -> [QuotaAccountInfo] {
    autoreleasepool {
      guard let root = jsonObj(data) else { return [] }
      return root.prefix(maxUniversalEntries).compactMap { key, raw -> QuotaAccountInfo? in
        guard let entry = raw as? [String: Any], let q = entry["quota"] as? [String: Any] else { return nil }
        let prov = (q["provider"] as? String) ?? key, name = ((q["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let wins = ((q["windows"] as? [[String: Any]]) ?? []).prefix(maxWindowsPerAccount).enumerated().compactMap { i, w -> QuotaWindowInfo? in
          guard w["family"] == nil && (w["text"] as? Bool) != true else { return nil }
          let used: Double; if let r = w["used"] { guard let u = jsonFiniteDouble(r) else { return nil }; used = u } else { used = 0 }
          let (pool, period) = splitPool(rawName: (w["name"] as? String) ?? "额度", explicitPool: w["pool"] as? String)
          return QuotaWindowInfo(id: "\(key)#\(i)", label: localizedPeriod(period), pool: pool, usedPercent: used, display: w["display"] as? String, resetsAt: (w["resetsAt"] as? String).flatMap(parseDate))
        }
        return QuotaAccountInfo(id: key, provider: prov, name: name.isEmpty ? prov : name, user: (q["user"] as? String) ?? "", plan: q["plan"] as? String, updatedAt: (entry["at"] as? String).flatMap(parseDate), windows: wins, balance: trim(q["balance"]))
      }.sorted(by: sortAccountsDesc)
    }
  }
  static func splitPool(rawName: String, explicitPool: String?) -> (pool: String?, period: String) {
    if let explicitPool, !explicitPool.isEmpty { return (explicitPool, rawName) }
    let p = rawName.components(separatedBy: " · "); return p.count == 2 ? (p[0], p[1]) : (nil, rawName)
  }
  static func localizedPeriod(_ raw: String, allowShortUnits: Bool = false) -> String {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines), l = s.lowercased(), d = l.prefix(while: { $0 >= "0" && $0 <= "9" })
    if !d.isEmpty {
      let u = l.dropFirst(d.count).trimmingCharacters(in: .whitespaces)
      if u == "minute" || u == "minutes" || (allowShortUnits && ["m", "min", "mins"].contains(u)) { return "\(d) 分钟" }
      if u == "hour" || u == "hours" || (allowShortUnits && ["h", "hr", "hrs"].contains(u)) { return "\(d) 小时" }
      if u == "day" || u == "days" || (allowShortUnits && u == "d") { return "\(d) 天" }
    }
    return periodTable[l] ?? s
  }
  static func parseDate(_ s: String) -> Date? {
    let b = Array(s.utf8), n = b.count
    guard n >= 20, b[4] == 45, b[7] == 45, (b[10] == 84 || b[10] == 116 || b[10] == 32), b[13] == 58, b[16] == 58 else { return nil }
    func num(_ i: Int, _ len: Int) -> Int? { guard i + len <= n else { return nil }; var a = 0; for k in i..<(i + len) { let c = b[k]; guard c >= 48 && c <= 57 else { return nil }; a = a * 10 + Int(c - 48) }; return a }
    guard let y = num(0, 4), let m = num(5, 2), let d = num(8, 2), let hh = num(11, 2), let mm = num(14, 2), let ss = num(17, 2), (1...9999).contains(y), (1...12).contains(m), (0...23).contains(hh), (0...59).contains(mm), (0...60).contains(ss), d >= 1 && d <= (m == 2 ? (((y % 4 == 0 && y % 100 != 0) || y % 400 == 0) ? 29 : 28) : ([4, 6, 9, 11].contains(m) ? 30 : 31)) else { return nil }
    var i = 19, frac = 0.0
    if i < n && b[i] == 46 { i += 1; var sc = 0.1, seen = false; while i < n && b[i] >= 48 && b[i] <= 57 { seen = true; if sc >= 1e-9 { frac += Double(b[i] - 48) * sc; sc *= 0.1 }; i += 1 }; guard seen else { return nil } }
    guard i < n else { return nil }; let tzOff: Int
    if b[i] == 90 || b[i] == 122 { tzOff = 0; i += 1 }
    else if b[i] == 43 || b[i] == 45 { let sign = b[i] == 43 ? 1 : -1; i += 1; guard let tzH = num(i, 2), (0...23).contains(tzH) else { return nil }; i += (i + 2 < n && b[i + 2] == 58) ? 3 : 2; guard let tzM = num(i, 2), (0...59).contains(tzM) else { return nil }; i += 2; tzOff = sign * (tzH * 3600 + tzM * 60) }
    else { return nil }
    guard i == n else { return nil }
    let yA = m <= 2 ? y - 1 : y, era = (yA >= 0 ? yA : yA - 399) / 400, yoe = yA - era * 400
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 719_469
    return Date(timeIntervalSince1970: Double(days) * 86_400 + Double(hh * 3600 + mm * 60 + ss - tzOff) + frac)
  }
}

enum QuotaMatcher {
  private static let rules: [([String], [String])] = [
    (["codex", "chatgpt", "openai", "gpt"], ["codex"]), (["antigravity", "gemini"], ["antigravity", "antigravity-bridge"]), (["claude", "claudefordesktop"], ["claude"]), (["deepseek"], ["deepseek"]), (["trae"], ["trae-cn", "trae"]), (["qoder"], ["qoder-cn", "qoder"]), (["kiro"], ["kiro"]),
    (["workbuddy", "codebuddy"], ["workbuddy", "workbuddy-ai"]), (["cline", "clinepass"], ["clinepass", "cline"]), (["opencode"], ["opencode-go", "opencode"]), (["autoclaw", "zhipu", "glm"], ["autoclaw-cn", "autoclaw"]), (["raccoon", "小浣熊"], ["raccoon"]), (["loomy"], ["loomy"]),
    (["cursor"], ["cursor"]), (["windsurf"], ["windsurf"]), (["copilot"], ["copilot", "github-copilot"]), (["doubao", "豆包"], ["doubao"]), (["kimi", "moonshot"], ["kimi"]), (["minimax"], ["minimax"]), (["qwen", "通义"], ["qwen"]), (["zcode"], ["zcode"]),
  ]
  private static let displayNames: [String: (String, String)] = ["codex": ("GPT / Codex", "GPT"), "antigravity": ("Antigravity", "AGY"), "antigravity-bridge": ("AGY Bridge", "AGY·B"), "claude": ("Claude", "Claude"), "deepseek": ("DeepSeek", "DS"), "trae-cn": ("Trae CN", "Trae"), "qoder-cn": ("Qoder CN", "Qoder"), "opencode-go": ("OpenCode", "OC"), "autoclaw-cn": ("AutoClaw", "Claw"), "clinepass": ("ClinePass", "Cline"), "workbuddy": ("WorkBuddy", "WB"), "workbuddy-ai": ("WorkBuddy AI", "WB·AI"), "raccoon": ("小浣熊", "小浣熊"), "kiro": ("Kiro", "Kiro"), "loomy": ("Loomy", "Loomy")]
  private static let stopTokens: Set<String> = ["app", "application", "code", "chat", "client", "desktop", "editor", "browser", "window", "main", "helper", "studio", "pro", "plus", "tool", "tools", "work", "home", "view", "viewer", "player", "mail", "note", "notes", "docs", "file", "files", "terminal", "shell", "console", "electron", "chromium", "exe", "bin", "com", "org", "net", "io", "ai", "dev", "mac", "win", "win32", "windows", "macos", "cn", "us", "local", "cloud", "web", "gui", "cli", "microsoft", "apple", "google", "tencent", "jetbrains"]
  private static func isCJK(_ u: UnicodeScalar) -> Bool { (0x4E00...0x9FFF).contains(u.value) }
  private static func isIdent(_ u: UnicodeScalar) -> Bool { CharacterSet.alphanumerics.contains(u) || isCJK(u) }
  private static func isSig(_ t: String) -> Bool { !t.isEmpty && (t.unicodeScalars.contains(where: isCJK) ? t.count >= 2 : t.count >= 4) }
  private static func matchRule(_ segs: Set<String>, _ text: String) -> [String]? { rules.first { $0.0.contains { n in n.unicodeScalars.contains(where: isCJK) ? text.contains(n) : segs.contains(n) } }?.1 }
  static func normalizeProcessStem(_ raw: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return "" }
    var b = t.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? t.lowercased()
    for ext in [".exe", ".app", ".bin", ".cmd", ".bat"] where b.hasSuffix(ext) { b = String(b.dropLast(ext.count)); break }; return b.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  static func splitIdentitySegments(_ raw: String) -> [String] {
    var out: [String] = [], seen = Set<String>(), cur: [UnicodeScalar] = []
    func push(_ s: String) { if !s.isEmpty && seen.insert(s).inserted { out.append(s) } }
    func flush() {
      guard !cur.isEmpty else { return }; let w = String(String.UnicodeScalarView(cur)); push(w.lowercased()); let ch = Array(w); var st = 0
      for i in 1..<ch.count {
        let p = ch[i - 1], c = ch[i], nLow = (i + 1 < ch.count) && ch[i + 1].isLowercase
        if (p.isLowercase && c.isUppercase) || (p.isUppercase && c.isUppercase && nLow) || (p.isLetter && c.isNumber) || (p.isNumber && c.isLetter) { let seg = String(ch[st..<i]).lowercased(); if seg.count >= 2 { push(seg) }; st = i }
      }
      if st > 0 && st < ch.count { let seg = String(ch[st...]).lowercased(); if seg.count >= 2 { push(seg) } }; cur.removeAll(keepingCapacity: true)
    }
    for u in raw.unicodeScalars { if isIdent(u) { cur.append(u) } else { flush() } }; flush(); return out
  }
  static func containsWordBoundaryCI(_ haystack: String, _ needle: String) -> Bool {
    let n = trimLow(needle); guard !n.isEmpty else { return false }; let h = haystack.lowercased()
    if n.unicodeScalars.contains(where: isCJK) { return n.count >= 2 && h.contains(n) }; guard n.count >= 3 else { return false }; var st = h.startIndex
    while let r = h.range(of: n, range: st..<h.endIndex) {
      let lOk = r.lowerBound == h.startIndex || !(h[h.index(before: r.lowerBound)].unicodeScalars.last.map(isIdent) ?? false)
      let rOk = r.upperBound == h.endIndex || !(h[r.upperBound].unicodeScalars.first.map(isIdent) ?? false)
      if lOk && rOk { return true }; st = h.index(after: r.lowerBound); if st >= h.endIndex { break }
    }
    return false
  }
  private static func detectFamily(bundleId: String?, processStem: String, appName: String) -> String? {
    let set = Set(splitIdentitySegments(appName) + (bundleId.map(splitIdentitySegments) ?? []) + (processStem.isEmpty ? [] : splitIdentitySegments(processStem))), bid = trimLow(bundleId), norm = normalizedToken(appName)
    if set.contains("wework") || set.contains("weworkmac") || set.contains("wecom") || appName.contains("企业微信") { return "wecom" }
    if set.contains("webplusdevtools") || set.contains("wechatdevtools") || norm == "wechatdevtools" { return "wechatdevtools" }
    if set.contains("xinwechat") || set.contains("wechat") || appName.contains("微信") { return "wechat" }
    if bid == "com.microsoft.vscode" || bid == "com.microsoft.vscodeinsiders" || set.contains("vscode") || set.contains("vscodeinsiders") || norm == "visualstudiocode" || (processStem == "code" && !set.contains("codex") && !set.contains("opencode") && !set.contains("zcode")) { return "vscode" }
    return matchRule(set, appName)?.last
  }
  static func providers(bundleId: String?, name: String) -> [String] { matchRule(Set(splitIdentitySegments(name) + (bundleId.map(splitIdentitySegments) ?? [])), name.lowercased()) ?? [] }
  static func normalizedToken(_ raw: String) -> String {
    var s = trimLow(raw); let suffixes = ["-bridge", "-cn", "-ai", "-go", "-pass", "pass", "-desktop", "-mac", "-app"]
    while let suf = suffixes.first(where: { s.hasSuffix($0) && s.count > $0.count + 2 }) { s = String(s.dropLast(suf.count)) }
    var cleaned = String(String.UnicodeScalarView(s.unicodeScalars.filter { isIdent($0) }))
    while cleaned.hasSuffix("pass") && cleaned.count > 6 { cleaned = String(cleaned.dropLast(4)) }; return cleaned
  }
  static func accounts(for bundleId: String?, name: String, in all: [QuotaAccountInfo], boundProvider: String? = nil) -> [QuotaAccountInfo] { matchEntityToQuota(QuotaEntityQuery(bundleId: bundleId, appName: name, boundProvider: boundProvider), in: all) }
  static func matchEntityToQuota(_ query: QuotaEntityQuery, in accounts: [QuotaAccountInfo]) -> [QuotaAccountInfo] {
    let avail = accounts.filter(\.hasQuotaData); guard !avail.isEmpty else { return [] }
    let bidTrim = trim(query.bundleId), bidLow = bidTrim?.lowercased(), procStem = query.processName.map(normalizeProcessStem) ?? "", appTrim = query.appName.trimmingCharacters(in: .whitespacesAndNewlines), appLow = appTrim.lowercased(), titleTrim = trim(query.windowTitle)
    let normName = normalizedToken(appTrim), normProc = normalizedToken(procStem), normBidLast = normalizedToken(bidTrim?.split(separator: ".").last.map(String.init) ?? "")
    let qSegs = splitIdentitySegments(appTrim) + (bidTrim.map(splitIdentitySegments) ?? []) + (procStem.isEmpty ? [] : splitIdentitySegments(procStem))
    let qTokenSet = Set([normName, normProc, normBidLast].filter { isSig($0) && !stopTokens.contains($0) } + qSegs.filter { !stopTokens.contains($0) }.map(normalizedToken))
    let qFam = detectFamily(bundleId: bidTrim, processStem: procStem, appName: appTrim)
    let known = { let k = providers(bundleId: bidTrim, name: appTrim); return (!k.isEmpty || procStem.isEmpty) ? k : providers(bundleId: nil, name: procStem) }()
    let boundTrim = trim(query.boundProvider), boundNorm = boundTrim.map(normalizedToken)
    var scored: [(Int, QuotaAccountInfo)] = [], bestTier = 0
    for acc in avail {
      let apn = normalizedToken(acc.provider), ann = normalizedToken(acc.name), accFam = detectFamily(bundleId: nil, processStem: acc.provider, appName: acc.name), conflict = (qFam != nil && accFam != nil && qFam != accFam)
      let tier: Int
      if let b = boundTrim, acc.provider.caseInsensitiveCompare(b) == .orderedSame || (boundNorm.map { !$0.isEmpty && $0 == apn } ?? false) { tier = 600 }
      else if let bl = bidLow, acc.bundleIds.contains(where: { trimLow($0) == bl }) { tier = 500 }
      else if !procStem.isEmpty, acc.processNames.contains(where: { normalizeProcessStem($0) == procStem }) { tier = 400 }
      else if acc.matchAliases.contains(where: { raw in
        let al = trimLow(raw); guard !al.isEmpty else { return false }
        if (!appLow.isEmpty && al == appLow) || (!procStem.isEmpty && normalizeProcessStem(al) == procStem) || (bidLow == al) { return true }
        let alN = normalizedToken(al); guard isSig(alN), !stopTokens.contains(alN) else { return false }
        return (!normName.isEmpty && alN == normName) || (!normProc.isEmpty && alN == normProc) || (!normBidLast.isEmpty && alN == normBidLast)
      }) { tier = 300 }
      else if !conflict, known.contains(where: { acc.provider.caseInsensitiveCompare($0) == .orderedSame }) { tier = 200 }
      else if !conflict, [apn, ann].contains(where: { isSig($0) && !stopTokens.contains($0) && qTokenSet.contains($0) }) { tier = 150 }
      else if !conflict, (qFam == nil || qFam == accFam), let title = titleTrim, acc.titleKeywords.contains(where: { containsWordBoundaryCI(title, $0) }) { tier = 100 }
      else { tier = 0 }
      if tier > 0 { bestTier = max(bestTier, tier); scored.append((tier, acc)) }
    }
    guard bestTier > 0 else { return [] }
    return scored.filter { $0.0 == bestTier }.map(\.1).sorted { $0.isActiveAccount != $1.isActiveAccount ? $0.isActiveAccount : sortAccountsDesc($0, $1) }
  }
  static func bestEntityQuota(_ query: QuotaEntityQuery, in accounts: [QuotaAccountInfo]) -> QuotaAccountInfo? { matchEntityToQuota(query, in: accounts).first }
  static func selectRunningAppAccount(bundleId: String?, name: String, boundProvider: String? = nil, directAccounts: [QuotaAccountInfo], mergedAccounts: [QuotaAccountInfo], allowAggregatorFallback: Bool, now: Date = Date(), processName: String? = nil, windowTitle: String? = nil) -> QuotaAccountInfo? {
    let q = QuotaEntityQuery(bundleId: bundleId, processName: processName, appName: name, windowTitle: windowTitle, boundProvider: boundProvider)
    let dBest = matchEntityToQuota(q, in: directAccounts.filter { $0.source != "Magpie" }).first; guard allowAggregatorFallback else { return dBest }
    let mBest = matchEntityToQuota(q, in: mergedAccounts).first; guard let d = dBest else { return mBest }; guard let m = mBest, !(d.id == m.id && d.source == m.source) else { return d }
    let dExp = !d.windows.isEmpty && d.windows.allSatisfy { $0.isExpired(updatedAt: d.updatedAt, now: now) }
    let mAct = m.windows.isEmpty ? (m.balance?.isEmpty == false) : m.windows.contains { !$0.isExpired(updatedAt: m.updatedAt, now: now) }
    return (mAct && (dExp || (m.updatedAt ?? .distantPast).timeIntervalSince(d.updatedAt ?? .distantPast) > 60)) ? m : d
  }
  static func allProviderSummaries(in all: [QuotaAccountInfo], now: Date = Date()) -> [QuotaAccountInfo] {
    var best: [String: QuotaAccountInfo] = [:]
    for acc in all where acc.hasQuotaData { let k = acc.provider.lowercased(); if let p = best[k] { if (acc.isActiveAccount != p.isActiveAccount ? acc.isActiveAccount : sortAccountsDesc(acc, p)) { best[k] = acc } } else { best[k] = acc } }
    return best.values.sorted { a, b in if a.isActiveAccount != b.isActiveAccount { return a.isActiveAccount }; let af = !QuotaFormat.isStale(a.updatedAt, now: now), bf = !QuotaFormat.isStale(b.updatedAt, now: now); return af != bf ? af : sortAccountsDesc(a, b) }
  }
  static func providerDisplayName(for acc: QuotaAccountInfo) -> String { displayNames[acc.provider.lowercased()]?.0 ?? (acc.name.isEmpty ? acc.provider : acc.name) }
  static func providerShortName(for acc: QuotaAccountInfo) -> String { displayNames[acc.provider.lowercased()]?.1 ?? String(providerDisplayName(for: acc).prefix(6)) }
  static func headlineMetric(for acc: QuotaAccountInfo, now: Date = Date()) -> String {
    if let live = acc.windows.first(where: { !$0.isExpired(updatedAt: acc.updatedAt, now: now) }) { return "\(clampInt(live.remainingPercent, round: true, min: 0, max: 100) ?? 0)%" }
    return acc.balance?.nilIfEmpty ?? (acc.windows.isEmpty ? "--" : "已重置")
  }
}

enum LocalQuotaParser {
  private static let rateLimitsNeedle = Data("rate_limits".utf8)
  private static func periodMeta(_ wn: String) -> (String, TimeInterval?) { wn == "5h" ? ("5 小时", 5 * 3600) : (wn == "weekly" ? ("7 天", 7 * 86_400) : (QuotaParser.localizedPeriod(wn), nil)) }
  private static func firstStr(_ d: [String: Any], _ ks: [String]) -> String? { ks.lazy.compactMap { trim(d[$0]) }.first }
  private static func firstNum(_ d: [String: Any], _ ks: [String]) -> Double? { ks.lazy.compactMap { jsonFuzzyDouble(d[$0]) }.first }
  private static func parseDropTs(_ v: Any?) -> Date? { (v as? String).flatMap(QuotaParser.parseDate) ?? jsonFuzzyDouble(v).flatMap { $0 > 0 ? safeEpochDate($0 > 1e10 ? $0 / 1000 : $0) : nil } }
  private static func strList(_ d: [String: Any], _ ks: [String]) -> [String] {
    var out: [String] = [], seen = Set<String>()
    func push(_ s: String) { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty && out.count < 64 && seen.insert(t.lowercased()).inserted { out.append(t) } }
    for k in ks { if let s = d[k] as? String { push(s) } else if let a = d[k] as? [Any] { a.prefix(64).compactMap { $0 as? String }.forEach(push) } }; return out
  }
  private static func fmtMetric(_ v: Double) -> String { abs(v - v.rounded()) < 1e-6 ? "\(clampInt(v, round: true) ?? 0)" : String(format: "%.1f", v) }
  private static func fmtBal(_ v: Double, _ cur: String?) -> String? {
    guard v.isFinite else { return nil }; let sym = ["USD": "$", "$": "$", "CNY": "¥", "RMB": "¥", "¥": "¥", "EUR": "€", "€": "€", "GBP": "£", "£": "£"][cur?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""] ?? ""; return "\(sym)\(String(format: "%.2f", v))"
  }
  private static func ratioPct(_ num: Double, _ den: Double, inv: Bool) -> Double? {
    guard num.isFinite, den.isFinite, den > 0 else { return nil }; let raw = (min(max(num, 0), den) / den) * 100; guard raw.isFinite else { return nil }; let p = min(100, max(0, raw)); return inv ? min(100, max(0, 100 - p)) : p
  }
  private static func dictEntries(_ map: [String: Any], skip: String? = nil) -> [(String?, [String: Any])] { map.keys.sorted().filter { $0 != skip }.prefix(maxUniversalEntries).compactMap { k in (map[k] as? [String: Any]).map { (trimLow(k), $0) } } }

  static func parseAntigravityActiveEmail(timelineData: Data?, googleAccountsData: Data?, accountsData: Data?) -> String? {
    autoreleasepool {
      if let d = timelineData, let e = jsonArr(d)?.suffix(maxParsedSamples).reversed().compactMap({ trim($0["email"]) }).first { return e }
      if let d = googleAccountsData, let a = trim(jsonObj(d)?["active"]) { return a }
      guard let d = accountsData, let obj = jsonObj(d), let aid = obj["activeId"] as? String else { return nil }
      return (obj["accounts"] as? [[String: Any]])?.prefix(maxUniversalEntries).first { ($0["id"] as? String) == aid }.flatMap { trim($0["email"]) }
    }
  }
  static func parseAntigravityTiers(accountsData: Data?) -> [String: String] {
    autoreleasepool {
      guard let d = accountsData, let list = jsonObj(d)?["accounts"] as? [[String: Any]] else { return [:] }
      return Dictionary(list.prefix(maxUniversalEntries).compactMap { i in trim(i["email"]).flatMap { e in trim((i["tier"] as? [String: Any])?["name"]).map { (e.lowercased(), $0) } } }, uniquingKeysWith: { _, b in b })
    }
  }
  static func parseAntigravitySamples(_ data: Data, tiers: [String: String] = [:]) -> [QuotaAccountInfo] {
    autoreleasepool {
      guard let list = jsonArr(data) else { return [] }
      struct S { let emailRaw, bucket: String; let atMs, remFrac: Double; let resetMs: Double? }
      var latest: [String: S] = [:], grouped: [String: [S]] = [:]
      for e in list.suffix(maxParsedSamples) {
        guard let rawId = e["id"] as? String, let sep = rawId.range(of: "::") else { continue }
        let email = rawId[..<sep.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), bucket = trimLow(String(rawId[sep.upperBound...])); guard !email.isEmpty, !bucket.isEmpty else { continue }
        var bestCp: (Double, Double)?
        for cp in ((e["checkpoints"] as? [[String: Any]]) ?? []).suffix(2048) { guard let f = jsonFiniteDouble(cp["fraction"]) else { continue }; let ms = jsonFiniteDouble(cp["atMs"]) ?? 0; if bestCp == nil || ms >= bestCp!.0 { bestCp = (ms, f) } }
        guard let cp = bestCp else { continue }; let lastAt = max(jsonFiniteDouble(e["lastAt"]) ?? 0, cp.0), key = "\(email.lowercased())::\(bucket)"
        guard lastAt > 0, latest[key].map({ $0.atMs <= lastAt }) ?? true else { continue }
        latest[key] = S(emailRaw: email, bucket: bucket, atMs: lastAt, remFrac: max(0, min(1, cp.1)), resetMs: jsonFiniteDouble(e["resetTimeMs"]))
      }
      for s in latest.values { grouped[s.emailRaw.lowercased(), default: []].append(s) }
      let rank = ["gemini-5h": 0, "gemini-weekly": 1, "3p-5h": 2, "3p-weekly": 3]
      return grouped.map { el, samples in
        let ord = samples.sorted { let r0 = rank[$0.bucket] ?? 10, r1 = rank[$1.bucket] ?? 10; return r0 != r1 ? r0 < r1 : $0.bucket < $1.bucket }, newestMs = ord.map(\.atMs).max() ?? 0
        let wins = ord.prefix(maxWindowsPerAccount).map { s -> QuotaWindowInfo in
          let p = s.bucket.split(separator: "-", maxSplits: 1).map(String.init), pool: String? = p.count == 2 ? (p[0] == "3p" ? "Claude & GPT" : (p[0] == "gemini" ? "Gemini" : p[0].capitalized)) : nil, (lbl, dur) = p.count == 2 ? periodMeta(p[1]) : (QuotaParser.localizedPeriod(s.bucket), nil)
          return QuotaWindowInfo(id: "agy-live/\(el)#\(s.bucket)", label: lbl, pool: pool, usedPercent: (1 - s.remFrac) * 100, display: nil, resetsAt: s.resetMs.flatMap { safeEpochDate($0 / 1000) }, windowDurationSeconds: dur)
        }
        return QuotaAccountInfo(id: "agy-live/\(el)", provider: "antigravity", name: "Antigravity", user: ord.first?.emailRaw ?? el, plan: tiers[el], updatedAt: newestMs > 0 ? safeEpochDate(newestMs / 1000) : nil, windows: wins, source: "Antigravity 实时")
      }.sorted(by: sortAccountsDesc)
    }
  }
  static func parseAntigravityAccountsSnapshot(_ data: Data) -> [QuotaAccountInfo] {
    autoreleasepool {
      guard let list = jsonObj(data)?["accounts"] as? [[String: Any]] else { return [] }
      return list.prefix(maxUniversalEntries).compactMap { item in
        guard let email = trim(item["email"]) else { return nil }; let syncedMs = jsonFiniteDouble(item["syncedAtMs"]) ?? 0; var wins: [QuotaWindowInfo] = []
        for g in ((item["groups"] as? [[String: Any]]) ?? []).prefix(32) {
          let gName = (g["displayName"] as? String) ?? "", lg = gName.lowercased(), pool = lg.contains("gemini") ? "Gemini" : ((lg.contains("claude") || lg.contains("gpt")) ? "Claude & GPT" : gName)
          for b in ((g["buckets"] as? [[String: Any]]) ?? []).prefix(16) {
            guard wins.count < maxWindowsPerAccount else { break }
            guard let wn = (b["window"] as? String)?.lowercased(), let frac = jsonFiniteDouble(b["remainingFraction"]) else { continue }; let (lbl, dur) = periodMeta(wn)
            wins.append(QuotaWindowInfo(id: "agy-acct/\(email.lowercased())#\(pool)#\(wn)", label: lbl, pool: pool.nilIfEmpty, usedPercent: (1 - max(0, min(1, frac))) * 100, display: nil, resetsAt: (b["resetTime"] as? String).flatMap(QuotaParser.parseDate), windowDurationSeconds: dur))
          }
        }
        guard !wins.isEmpty else { return nil }
        return QuotaAccountInfo(id: "agy-acct/\(email.lowercased())", provider: "antigravity", name: "Antigravity", user: email, plan: trim((item["tier"] as? [String: Any])?["name"]), updatedAt: syncedMs > 0 ? safeEpochDate(syncedMs / 1000) : nil, windows: wins, source: "Antigravity 本地")
      }.sorted(by: sortAccountsDesc)
    }
  }
  static func parseClaudeAccountMeta(_ data: Data) -> (email: String?, plan: String?) {
    autoreleasepool {
      guard let oa = jsonObj(data)?["oauthAccount"] as? [String: Any] else { return (nil, nil) }
      return (trim(oa["emailAddress"]), trim(oa["subscriptionType"]) ?? (trim(oa["billingType"]) == "apple_subscription" ? "订阅" : nil))
    }
  }
  static func parseClaudeUsageHistory(_ data: Data, email: String?, plan: String?) -> QuotaAccountInfo? {
    autoreleasepool {
      guard let samples = jsonObj(data)?["samples"] as? [[String: Any]] else { return nil }
      var best: (Double, [String: Any], [String: Any])?
      for s in samples.suffix(maxParsedSamples) { guard let ms = jsonFiniteDouble(s["t"]), ms > 0, let u = s["u"] as? [String: Any] else { continue }; if best == nil || ms >= best!.0 { best = (ms, s, u) } }
      guard let c = best else { return nil }
      let wins = [("fh", "claude-local#5h", "5 小时", 5.0 * 3600), ("sd", "claude-local#7d", "7 天", 7.0 * 86_400)].compactMap { k, id, l, d in jsonFiniteDouble(c.2[k]).map { QuotaWindowInfo(id: id, label: l, pool: nil, usedPercent: $0, display: nil, resetsAt: nil, windowDurationSeconds: d) } }
      guard !wins.isEmpty else { return nil }; let who = trim(email) ?? (c.1["org"] as? String).map { String($0.prefix(8)) } ?? "local"
      return QuotaAccountInfo(id: "claude-local/\(who.lowercased())", provider: "claude", name: "Claude", user: who, plan: plan, updatedAt: safeEpochDate(c.0 / 1000), windows: wins, source: "Claude 本地")
    }
  }
  static func parseCodexSessionRateLimits(_ tailData: Data, fallbackUpdatedAt: Date?, user: String = "") -> QuotaAccountInfo? {
    autoreleasepool {
      for slice in splitJSONLSlices(tailData).reversed() {
        guard slice.range(of: rateLimitsNeedle) != nil, let obj = jsonObj(Data(slice)), let rl = (obj["payload"] as? [String: Any])?["rate_limits"] as? [String: Any] else { continue }
        let wins = [(0, "primary"), (1, "secondary")].compactMap { slot, key -> QuotaWindowInfo? in
          guard let w = rl[key] as? [String: Any], let used = jsonFiniteDouble(w["used_percent"]) else { return nil }
          let mins = jsonSafeInt(w["window_minutes"], min: 0, max: 5_256_000) ?? 0
          let lbl = mins == 300 ? "5 小时" : (mins == 10080 ? "7 天" : (mins >= 1440 && mins % 1440 == 0 ? "\(mins / 1440) 天" : (mins >= 60 && mins % 60 == 0 ? "\(mins / 60) 小时" : (slot == 0 ? "5 小时" : "7 天"))))
          return QuotaWindowInfo(id: "codex-local#\(key)", label: lbl, pool: nil, usedPercent: used, display: nil, resetsAt: jsonFiniteDouble(w["resets_at"]).flatMap(safeEpochDate), windowDurationSeconds: mins > 0 ? TimeInterval(mins) * 60.0 : nil)
        }
        guard !wins.isEmpty else { continue }
        return QuotaAccountInfo(id: "codex-local/\(user.isEmpty ? "active" : user.lowercased())", provider: "codex", name: "Codex", user: user, plan: trim(rl["plan_type"]), updatedAt: (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate) ?? fallbackUpdatedAt, windows: wins, source: "Codex 本地")
      }
      return nil
    }
  }

  private static let singleMarkers: Set<String> = ["provider", "service", "tool", "windows", "limits", "buckets", "rate_limits", "rateLimits", "used", "limit", "remaining", "total", "usedPercent", "used_percent", "remainingPercent", "remaining_percent", "credits_used", "creditsUsed", "credits_limit", "creditsLimit", "balance", "tokensPerSecond", "tokens_per_second", "tok_s", "tps", "matchAliases", "match_aliases", "bundleIds", "bundle_ids", "processNames", "process_names"]
  private static let ratioFamilies: [(used: [String], rem: [String], lim: [String])] = [
    (["credits_used", "creditsUsed", "credit_used", "creditUsed"], ["credits_remaining", "creditsRemaining", "credit_remaining", "creditRemaining"], ["credits_limit", "creditsLimit", "credits_total", "creditsTotal", "credit_limit", "creditLimit"]),
    (["tokens_used", "tokensUsed"], ["tokens_remaining", "tokensRemaining"], ["tokens_limit", "tokensLimit", "tokens_total", "tokensTotal"]),
    (["requests_used", "requestsUsed"], ["requests_remaining", "requestsRemaining"], ["requests_limit", "requestsLimit", "requests_total", "requestsTotal"]),
    (["used", "usage", "consumed", "spent", "current", "count"], ["remaining", "left", "available"], ["limit", "total", "max", "quota", "budget", "cap", "capacity", "allowance"]),
  ]
  private static let allLimKeys = Set(ratioFamilies.flatMap(\.lim))
  private static let pctSpecs: [([String], Double, Bool)] = [(["usedPercent", "used_percent", "percentUsed", "percent_used", "usagePercent", "usage_percent", "usedPct", "used_pct", "utilization"], 1, false), (["remainingPercent", "remaining_percent", "percentRemaining", "percent_remaining", "leftPercent", "left_percent", "remainingPct", "remaining_pct"], 1, true), (["usedRatio", "used_ratio", "usedFraction", "used_fraction"], 100, false), (["remainingRatio", "remaining_ratio", "remainingFraction", "remaining_fraction"], 100, true)]

  private static func parseUniversalWindow(_ w: [String: Any], _ defaultId: String, _ defaultLabel: String = "额度") -> QuotaWindowInfo? {
    let hasLim = allLimKeys.contains { w[$0] != nil }; var usedPct: Double?, autoDisp: String?
    for f in ratioFamilies where usedPct == nil {
      if let d = firstNum(w, f.lim) {
        if let n = firstNum(w, f.used), let p = ratioPct(n, d, inv: false) { usedPct = p; autoDisp = "\(fmtMetric(n)) / \(fmtMetric(d))" }
        else if let n = firstNum(w, f.rem), let p = ratioPct(n, d, inv: true) { usedPct = p; autoDisp = "\(fmtMetric(n)) / \(fmtMetric(d))" }
      }
    }
    if usedPct == nil, !hasLim, let u = firstNum(w, ["used", "credits_used", "creditsUsed"]), let r = firstNum(w, ["remaining", "left", "credits_remaining", "creditsRemaining"]), u >= 0, r >= 0, (u + r).isFinite, u + r > 0 { usedPct = ratioPct(u, u + r, inv: false) }
    if usedPct == nil {
      for (ks, sc, inv) in pctSpecs where usedPct == nil { if let v = firstNum(w, ks) { let c = min(100, max(0, (sc == 100 ? min(1, max(0, v)) : v) * sc)); usedPct = inv ? min(100, max(0, 100 - c)) : c } }
      if usedPct == nil, !hasLim { usedPct = jsonFuzzyDouble(w["used"]).map { min(100, max(0, $0)) } ?? jsonFuzzyDouble(w["remaining"]).map { min(100, max(0, 100 - min(100, max(0, $0)))) } }
    }
    guard let finalUsed = usedPct, finalUsed.isFinite else { return nil }
    let dur = [(["windowDurationSeconds", "window_duration_seconds", "windowSeconds", "window_seconds"], 1.0), (["windowMinutes", "window_minutes"], 60.0), (["windowHours", "window_hours"], 3600.0)].lazy.compactMap { ks, mul in firstNum(w, ks).flatMap { $0 > 0 ? $0 * mul : nil } }.first
    let rst = ["resetsAt", "resets_at", "resetAt", "reset_at", "resetTime", "reset_time", "resetTimeMs", "reset_time_ms"].lazy.compactMap { parseDropTs(w[$0]) }.first
    return QuotaWindowInfo(id: firstStr(w, ["id"]) ?? defaultId, label: QuotaParser.localizedPeriod(firstStr(w, ["label", "name", "window", "period"]) ?? defaultLabel, allowShortUnits: true), pool: firstStr(w, ["pool", "family", "group", "tier"]), usedPercent: finalUsed, display: firstStr(w, ["display", "summary", "text"]) ?? autoDisp, resetsAt: rst, windowDurationSeconds: dur)
  }

  private static func parseUniversalSpeed(_ o: [String: Any], _ fbProv: String, _ fbTs: Date?) -> TokenSpeedSample? {
    let prov = (firstStr(o, ["provider", "service", "tool"]) ?? fbProv).lowercased(); guard !prov.isEmpty else { return nil }
    let ks = ["tokensPerSecond", "tokens_per_second", "tokPerSec", "tok_per_sec", "tok_s", "tokS", "tps", "outputTps", "output_tps", "speed"], nested = (o["speed"] as? [String: Any]) ?? (o["metrics"] as? [String: Any]) ?? (o["performance"] as? [String: Any])
    guard let tps = firstNum(o, ks) ?? nested.flatMap({ firstNum($0, ks) }), tps.isFinite, tps > 0, tps <= 50_000 else { return nil }
    return TokenSpeedSample(provider: prov, tokensPerSecond: tps, lastOutputTokens: jsonSafeInt(o["lastOutputTokens"] ?? o["last_output_tokens"] ?? o["outputTokens"] ?? o["output_tokens"], min: 0) ?? 0, durationSeconds: max(0, firstNum(o, ["durationSeconds", "duration_seconds", "duration", "elapsedSeconds", "elapsed_seconds"]) ?? 0), sampledAt: parseDropTs(o["sampledAt"] ?? o["sampled_at"] ?? o["updatedAt"] ?? o["updated_at"]) ?? fbTs ?? .distantPast, model: firstStr(o, ["model", "modelName", "model_name"]))
  }

  static func parseUniversalQuotaJSON(_ data: Data, fallbackUpdatedAt: Date? = nil, fileName: String = "custom.json") -> UniversalQuotaBundle {
    autoreleasepool {
      guard data.count <= maxQuotaJSONBytes, let root = try? JSONSerialization.jsonObject(with: data) else { return UniversalQuotaBundle(accounts: [], speeds: []) }
      let stem = trimLow((fileName as NSString).deletingPathExtension); var entries: [(String?, [String: Any])] = [], outAcc: [QuotaAccountInfo] = [], outSpd: [TokenSpeedSample] = []
      if let arr = root as? [[String: Any]] { entries = arr.prefix(maxUniversalEntries).map { (nil, $0) } }
      else if let dict = root as? [String: Any] {
        outSpd.append(contentsOf: ((dict["speeds"] as? [[String: Any]]) ?? []).prefix(maxUniversalEntries).compactMap { parseUniversalSpeed($0, stem, fallbackUpdatedAt) })
        var found = false
        for ck in ["accounts", "providers", "quotas", "items", "entries", "services", "tools"] where !found {
          if let arr = dict[ck] as? [[String: Any]] { entries = arr.prefix(maxUniversalEntries).map { (nil, $0) }; found = true }
          else if let map = dict[ck] as? [String: Any], !map.isEmpty, map.values.allSatisfy({ $0 is [String: Any] }) { entries = dictEntries(map); found = true }
        }
        if !found, let dv = dict["data"] { if let arr = dv as? [[String: Any]] { entries = arr.prefix(maxUniversalEntries).map { (nil, $0) }; found = true } else if let o = dv as? [String: Any] { entries = [(nil, o)]; found = true } }
        if !found { let single = dict.keys.contains(where: singleMarkers.contains); if !single, !dict.isEmpty, dict.values.allSatisfy({ $0 is [String: Any] }) { entries = dictEntries(dict, skip: "speeds") } else if dict["speeds"] == nil || single { entries = [(nil, dict)] } }
      }
      for (idx, (imp, e)) in entries.prefix(maxUniversalEntries).enumerated() {
        let prov = (firstStr(e, ["provider", "service", "tool", "vendor"])?.lowercased()) ?? imp?.nilIfEmpty ?? stem; guard !prov.isEmpty else { continue }
        let pfx = "custom-drop/\(prov)/\(idx)", user = firstStr(e, ["user", "email", "account", "username"]) ?? "", rawSrc = firstStr(e, ["source"]), src = (rawSrc != nil && rawSrc!.caseInsensitiveCompare("Magpie") != .orderedSame) ? rawSrc! : "自定义本地"
        let upd = parseDropTs(e["updatedAt"] ?? e["updated_at"] ?? e["timestamp"] ?? e["at"]) ?? fallbackUpdatedAt, bal = firstStr(e, ["balance", "balanceText", "balance_text"]) ?? firstNum(e, ["balance", "credits_balance", "creditsBalance"]).flatMap { fmtBal($0, firstStr(e, ["currency", "unit"])) }
        var wins: [QuotaWindowInfo] = []
        for ak in ["windows", "limits", "buckets", "quotas"] where wins.isEmpty { if let a = e[ak] as? [[String: Any]] { wins = a.prefix(maxWindowsPerAccount).enumerated().compactMap { parseUniversalWindow($0.element, "\(pfx)#\($0.offset)") } } }
        if wins.isEmpty, let rl = e["rate_limits"] ?? e["rateLimits"] {
          if let a = rl as? [[String: Any]] { wins = a.prefix(maxWindowsPerAccount).enumerated().compactMap { parseUniversalWindow($0.element, "\(pfx)#rl\($0.offset)") } }
          else if let m = rl as? [String: Any] { wins = m.keys.sorted().prefix(maxWindowsPerAccount).enumerated().compactMap { i, k in (m[k] as? [String: Any]).flatMap { parseUniversalWindow($0, "\(pfx)#\(i)", k == "primary" ? "5 小时" : (k == "secondary" ? "7 天" : k)) } } }
        }
        if wins.isEmpty { for nk in ["quota", "usage", "credits"] where wins.isEmpty { if let sub = e[nk] as? [String: Any], let pw = parseUniversalWindow(sub, "\(pfx)#0") { wins = [pw] } } }
        if wins.isEmpty, let sh = parseUniversalWindow(e, "\(pfx)#0") { wins = [sh] }
        let isAct = (e["isActiveAccount"] as? Bool) ?? (e["is_active_account"] as? Bool) ?? (e["isActive"] as? Bool) ?? (e["active"] as? Bool) ?? true
        if !wins.isEmpty || bal != nil {
          outAcc.append(QuotaAccountInfo(id: firstStr(e, ["id"]) ?? "custom-drop/\(prov)/\(user.isEmpty ? stem : user.lowercased())#\(idx)", provider: prov, name: firstStr(e, ["name", "displayName", "display_name", "title"]) ?? prov, user: user, plan: firstStr(e, ["plan", "tier", "subscription"]), updatedAt: upd, windows: wins, balance: bal, source: src, isActiveAccount: isAct, matchAliases: strList(e, ["matchAliases", "match_aliases", "aliases", "alias"]), bundleIds: strList(e, ["bundleIds", "bundle_ids", "bundleId", "bundle_id"]), processNames: strList(e, ["processNames", "process_names", "processName", "process_name", "executables", "executable", "exe"]), titleKeywords: strList(e, ["titleKeywords", "title_keywords", "windowTitles", "window_titles"]), statusText: firstStr(e, ["status", "statusText", "status_text", "activity", "activityText", "activity_text"])))
        }
        if let sp = parseUniversalSpeed(e, prov, upd) { outSpd.append(sp) }
      }
      return UniversalQuotaBundle(accounts: outAcc, speeds: outSpd)
    }
  }
  static func parseCustomQuotaDropFile(_ data: Data, fallbackUpdatedAt: Date?, fileName: String) -> (accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample]) { let b = parseUniversalQuotaJSON(data, fallbackUpdatedAt: fallbackUpdatedAt, fileName: fileName); return (b.accounts, b.speeds) }
}

func parseUniversalQuotaJSON(_ data: Data, fallbackUpdatedAt: Date? = nil, fileName: String = "custom.json") -> UniversalQuotaBundle { LocalQuotaParser.parseUniversalQuotaJSON(data, fallbackUpdatedAt: fallbackUpdatedAt, fileName: fileName) }
func matchEntityToQuota(_ query: QuotaEntityQuery, in accounts: [QuotaAccountInfo]) -> [QuotaAccountInfo] { QuotaMatcher.matchEntityToQuota(query, in: accounts) }

enum QuotaMerger {
  static func merge(direct: [QuotaAccountInfo], magpie: [QuotaAccountInfo], activeUsersByProvider: [String: String] = [:]) -> [QuotaAccountInfo] {
    let codexUsers = Set(magpie.filter { $0.provider == "codex" && !$0.user.isEmpty }.map(\.user)), soleCodex = codexUsers.count == 1 ? codexUsers.first : nil
    let normDirect = direct.map { a -> QuotaAccountInfo in
      guard a.provider == "codex", a.user.isEmpty, let u = soleCodex else { return a }
      return QuotaAccountInfo(id: "codex-local/\(u.lowercased())", provider: a.provider, name: a.name, user: u, plan: a.plan, updatedAt: a.updatedAt, windows: a.windows, balance: a.balance, source: a.source, isActiveAccount: a.isActiveAccount, matchAliases: a.matchAliases, bundleIds: a.bundleIds, processNames: a.processNames, titleKeywords: a.titleKeywords, statusText: a.statusText)
    }
    struct Meta { var plan, bal, st: String?; var al: [String] = [], bid: [String] = [], proc: [String] = [], kw: [String] = [] }
    func add(_ dst: inout [String], _ src: [String]) { var seen = Set(dst.map { $0.lowercased() }); for s in src { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty && seen.insert(t.lowercased()).inserted { dst.append(t) } } }
    var best: [String: QuotaAccountInfo] = [:], meta: [String: Meta] = [:]
    for acc in magpie + normDirect {
      let uk = trimLow(acc.user), key = uk.isEmpty ? "\(acc.provider.lowercased())|\(acc.id)" : "\(acc.provider.lowercased())|\(uk)"; var m = meta[key] ?? Meta()
      if let p = trim(acc.plan), m.plan == nil || (m.plan == "订阅" && p != "订阅") { m.plan = p }; if let b = acc.balance, !b.isEmpty, m.bal == nil { m.bal = b }; if let st = trim(acc.statusText), m.st == nil { m.st = st }
      add(&m.al, acc.matchAliases); add(&m.bid, acc.bundleIds); add(&m.proc, acc.processNames); add(&m.kw, acc.titleKeywords); meta[key] = m
      if let prev = best[key] { let pd = prev.updatedAt ?? .distantPast, cd = acc.updatedAt ?? .distantPast, cD = acc.source != "Magpie", pD = prev.source != "Magpie"; if cd > pd || (cd == pd && (cD != pD ? cD : acc.id < prev.id)) { best[key] = acc } } else { best[key] = acc }
    }
    var activeLower: [String: String] = [:]
    for (k, v) in activeUsersByProvider.sorted(by: { $0.key < $1.key }) { let lk = k.lowercased(), lv = trimLow(v); if !lv.isEmpty || activeLower[lk] == nil { activeLower[lk] = lv } }
    return best.map { key, acc in
      let m = meta[key] ?? Meta(), activeUser = activeLower[acc.provider.lowercased()], isAct = (activeUser?.isEmpty == false) ? (trimLow(acc.user) == activeUser) : acc.isActiveAccount
      return QuotaAccountInfo(id: acc.id, provider: acc.provider, name: acc.name, user: acc.user, plan: (acc.plan?.isEmpty == false && acc.plan != "订阅") ? acc.plan : (m.plan ?? acc.plan), updatedAt: acc.updatedAt, windows: acc.windows, balance: (acc.balance?.isEmpty == false) ? acc.balance : m.bal, source: acc.source, isActiveAccount: isAct, matchAliases: m.al, bundleIds: m.bid, processNames: m.proc, titleKeywords: m.kw, statusText: trim(acc.statusText) ?? m.st)
    }.sorted(by: sortAccountsDesc)
  }
}

enum QuotaFormat {
  private static let shortMap = ["每周": "周", "本月": "月", "每日": "日", "积分合计": "合计", "附加积分": "附加", "每日赠送": "赠送"]
  private static func formatAge(_ date: Date?, now: Date, _ u: (String, String, String, String, String)) -> String {
    guard let date, let raw = clampInt(now.timeIntervalSince(date)) else { return u.0 }; let s = max(0, raw)
    return s < 60 ? u.1 : (s < 3600 ? "\(s / 60)\(u.2)" : (s < 86_400 ? "\(s / 3600)\(u.3)" : "\(s / 86_400)\(u.4)"))
  }
  static func ageText(_ date: Date?, now: Date = Date()) -> String { formatAge(date, now: now, ("更新时间未知", "刚刚更新", " 分钟前", " 小时前", " 天前")) }
  static func ageShort(_ date: Date?, now: Date = Date()) -> String { formatAge(date, now: now, ("未知", "刚刚", "分", "时", "天")) }
  static func isStale(_ date: Date?, now: Date = Date()) -> Bool { date.map { let dt = now.timeIntervalSince($0); return !dt.isFinite || dt > 6 * 3600 || dt < -3600 } ?? true }
  static func resetText(_ date: Date?, now: Date = Date()) -> String? {
    guard let date, let secs = clampInt(date.timeIntervalSince(now)) else { return nil }; if secs <= 0 { return "已重置" }; if secs < 60 { return "即将重置" }
    let d = secs / 86_400, h = (secs % 86_400) / 3600, m = (secs % 3600) / 60
    return d > 0 ? (h > 0 ? "\(d) 天 \(h) 小时后重置" : "\(d) 天后重置") : (h > 0 ? (m > 0 ? "\(h) 小时 \(m) 分后重置" : "\(h) 小时后重置") : "\(m) 分后重置")
  }
  static func shortReset(_ date: Date?, now: Date = Date()) -> String? {
    guard let date, let secs = clampInt(date.timeIntervalSince(now)), secs > 0 else { return nil }; let d = secs / 86_400, h = (secs % 86_400) / 3600, m = (secs % 3600) / 60
    return d > 0 ? (h > 0 ? "\(d)d\(h)h" : "\(d)d") : (h > 0 ? (m > 0 ? "\(h)h\(m)m" : "\(h)h") : "\(max(1, m))m")
  }
  static func shortLabel(_ text: String) -> String {
    let b = text.trimmingCharacters(in: .whitespaces)
    if b.hasSuffix(" 小时") { let d = b.dropLast(3); if !d.isEmpty && d.allSatisfy(\.isNumber) { return "\(d)h" } }
    else if b.hasSuffix(" 天") { let d = b.dropLast(2); if !d.isEmpty && d.allSatisfy(\.isNumber) { return "\(d)d" } }
    return shortMap[b] ?? String(b.prefix(4))
  }
  static func shortLabel(_ w: QuotaWindowInfo) -> String { (w.pool?.isEmpty == false) ? "\(poolAbbrev(w.pool!))·\(shortLabel(w.label))" : shortLabel(w.label) }
  static func poolAbbrev(_ pool: String) -> String { pool.split(whereSeparator: { $0 == " " || $0 == "&" || $0 == "/" }).compactMap { $0.first.map { String($0).uppercased() } }.joined() }
  static func shortModel(_ model: String) -> String { var m = model.split(separator: "/").last.map(String.init) ?? model; for p in ["claude-", "anthropic-"] where m.lowercased().hasPrefix(p) { m = String(m.dropFirst(p.count)) }; return m }
  static func maskedUser(_ user: String) -> String { user.firstIndex(of: "@").map { String(user[..<$0].prefix(3)) + "***" + user[$0...] } ?? user }
}

enum QuotaBarLayoutMode: String, Codable, CaseIterable { case twoByTwo, singleRow; var title: String { self == .twoByTwo ? "2×2" : "单排" } }
enum QuotaHealthLevel: Equatable { case high, medium, low, critical, expired; static func from(remainingPercent: Double, isExpired: Bool) -> Self { isExpired ? .expired : (!remainingPercent.isFinite ? .critical : (remainingPercent >= 60 ? .high : (remainingPercent >= 30 ? .medium : (remainingPercent >= 15 ? .low : .critical)))) } }
enum TokenSpeedLevel: Equatable { case fast, normal, slow, sluggish; static func from(tokensPerSecond: Double) -> Self { !tokensPerSecond.isFinite ? .sluggish : (tokensPerSecond >= 70 ? .fast : (tokensPerSecond >= 35 ? .normal : (tokensPerSecond >= 15 ? .slow : .sluggish))) } }
struct TokenSpeedSample: Equatable {
  let provider: String; let tokensPerSecond: Double; let lastOutputTokens: Int; let durationSeconds: Double; let sampledAt: Date; let model: String?
  func isLive(now: Date = Date()) -> Bool { let dt = now.timeIntervalSince(sampledAt); return dt.isFinite && dt >= -60 && dt <= 180 }
  var compactText: String { guard tokensPerSecond.isFinite, tokensPerSecond >= 0 else { return "0.0t/s" }; return tokensPerSecond >= 10 ? "\(clampInt(tokensPerSecond, round: true, min: 0) ?? 0)t/s" : String(format: "%.1ft/s", tokensPerSecond) }
  var detailText: String { let tps = tokensPerSecond.isFinite ? tokensPerSecond : 0; return (lastOutputTokens > 0 && durationSeconds.isFinite && durationSeconds > 0) ? String(format: "%.1f tok/s（%d tok / %.1fs）", tps, lastOutputTokens, durationSeconds) : String(format: "%.1f tok/s", tps) }
}

enum LocalTokenSpeedParser {
  private static let nPlanner = Data("PLANNER_RESPONSE".utf8), nCreated = Data("created_at".utf8), nTokenCount = Data("token_count".utf8), nOutTok = Data("output_tokens".utf8), nTs = Data("timestamp".utf8), nModel = Data("model".utf8), nAsst = Data("assistant".utf8)
  private static func build(_ prov: String, out: Int, start: Date, end: Date, minDt: Double, model: String?) -> TokenSpeedSample? {
    let dt = end.timeIntervalSince(start); guard dt.isFinite, dt >= minDt && dt <= 600 else { return nil }; let tps = Double(out) / dt; guard tps.isFinite, tps >= 0.5 && tps <= 600 else { return nil }
    return TokenSpeedSample(provider: prov, tokensPerSecond: tps, lastOutputTokens: out, durationSeconds: dt, sampledAt: end, model: model)
  }

  static func parseAntigravityTranscript(_ tailData: Data, fallbackEndAt: Date?) -> TokenSpeedSample? {
    autoreleasepool {
      let slices = splitJSONLSlices(tailData)
      guard !slices.isEmpty else { return nil }
      struct AGRow { let type: String; let createdAt: Date?; let outputTokens: Int; let model: String? }
      enum Cached { case invalid, valid(AGRow) }
      var cache: [Int: Cached] = [:]
      func row(_ idx: Int) -> AGRow? {
        if let hit = cache[idx] { if case .valid(let r) = hit { return r }; return nil }
        guard let obj = jsonObj(Data(slices[idx])), let type = obj["type"] as? String else { cache[idx] = .invalid; return nil }
        let r = AGRow(type: type, createdAt: (obj["created_at"] as? String).flatMap(QuotaParser.parseDate), outputTokens: jsonSafeInt(obj["output_tokens"], min: 0) ?? 0, model: trim(obj["model"]))
        cache[idx] = .valid(r)
        return r
      }
      var lastValid = slices.count - 1
      while lastValid >= 0 && row(lastValid) == nil { lastValid -= 1 }
      guard lastValid >= 0 else { return nil }
      for i in stride(from: lastValid, through: 0, by: -1) {
        guard slices[i].range(of: nPlanner) != nil, let r = row(i), r.type == "PLANNER_RESPONSE", r.outputTokens > 0, let start = r.createdAt else { continue }
        var endAt: Date? = i == lastValid ? fallbackEndAt : nil
        if i < lastValid {
          for j in (i + 1)...lastValid where slices[j].range(of: nCreated) != nil {
            if let next = row(j), let ts = next.createdAt, ts > start { endAt = ts; break }
          }
        }
        if let end = endAt, let s = build("antigravity", out: r.outputTokens, start: start, end: end, minDt: 0.8, model: r.model) { return s }
      }
      return nil
    }
  }

  static func parseCodexSession(_ tailData: Data) -> TokenSpeedSample? {
    autoreleasepool {
      let slices = splitJSONLSlices(tailData)
      guard slices.count >= 2 else { return nil }
      struct CodexRow { let ts: Date?; let payloadType: String; let outTokens: Int; let model: String? }
      enum Cached { case invalid, valid(CodexRow) }
      var cache: [Int: Cached] = [:]
      func row(_ idx: Int) -> CodexRow? {
        if let hit = cache[idx] { if case .valid(let r) = hit { return r }; return nil }
        guard let obj = jsonObj(Data(slices[idx])), let p = obj["payload"] as? [String: Any], let pt = p["type"] as? String else { cache[idx] = .invalid; return nil }
        let info = p["info"] as? [String: Any]
        let out = jsonSafeInt((info?["last_token_usage"] as? [String: Any])?["output_tokens"], min: 0) ?? 0
        let model = trim(info?["model"]) ?? trim(p["model"])
        let r = CodexRow(ts: (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate), payloadType: pt, outTokens: out, model: model)
        cache[idx] = .valid(r)
        return r
      }
      for i in stride(from: slices.count - 1, through: 1, by: -1) {
        guard slices[i].range(of: nTokenCount) != nil, slices[i].range(of: nOutTok) != nil,
              let cur = row(i), cur.payloadType == "token_count", cur.outTokens > 0, let curTs = cur.ts else { continue }
        var model = cur.model, startAt: Date?
        for j in stride(from: i - 1, through: 0, by: -1) {
          guard (startAt == nil && slices[j].range(of: nTs) != nil) || (model == nil && slices[j].range(of: nModel) != nil), let prev = row(j) else { continue }
          if model == nil { model = prev.model }
          if startAt == nil, let pts = prev.ts, curTs.timeIntervalSince(pts) >= 0.5 { startAt = pts }
          if startAt != nil && model != nil { break }
        }
        if let start = startAt, let s = build("codex", out: cur.outTokens, start: start, end: curTs, minDt: 0.5, model: model) { return s }
      }
      return nil
    }
  }

  static func parseClaudeSession(_ tailData: Data) -> TokenSpeedSample? {
    autoreleasepool {
      let slices = splitJSONLSlices(tailData)
      guard slices.count >= 2 else { return nil }
      typealias Row = (ts: Date, type: String, msgId: String?, out: Int, model: String?)
      enum Cached { case invalid, valid(Row) }
      var cache: [Int: Cached] = [:]
      func row(_ idx: Int) -> Row? {
        if let hit = cache[idx] { if case .valid(let r) = hit { return r }; return nil }
        let s = slices[idx]
        guard s.range(of: nTs) != nil, let obj = jsonObj(Data(s)), let ts = (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate), let type = obj["type"] as? String else {
          cache[idx] = .invalid; return nil
        }
        let msg = obj["message"] as? [String: Any], usage = (msg?["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any])
        let r: Row = (ts, type, msg?["id"] as? String, jsonSafeInt(usage?["output_tokens"], min: 0) ?? 0, trim(msg?["model"]) ?? trim(obj["model"]))
        cache[idx] = .valid(r)
        return r
      }
      var i = slices.count - 1
      while i >= 1 {
        guard slices[i].range(of: nAsst) != nil, slices[i].range(of: nOutTok) != nil, let cur = row(i), cur.type == "assistant" else { i -= 1; continue }
        var startIdx = i, tEnd = cur.ts, maxOut = cur.out, model = cur.model
        if let mid = cur.msgId, !mid.isEmpty {
          var k = i - 1
          while k >= 0 {
            guard let prev = row(k) else { k -= 1; continue }
            guard prev.type == "assistant" && prev.msgId == mid else { break }
            startIdx = k; tEnd = max(tEnd, prev.ts); maxOut = max(maxOut, prev.out); model = model ?? prev.model; k -= 1
          }
        }
        i = startIdx - 1; guard maxOut > 0, startIdx > 0 else { continue }; var startAt: Date?
        for j in stride(from: startIdx - 1, through: 0, by: -1) {
          guard let c = row(j), (cur.msgId == nil || c.msgId != cur.msgId) else { continue }
          if tEnd.timeIntervalSince(c.ts) >= 0.5 { startAt = c.ts; break }
        }
        if let start = startAt, let s = build("claude", out: maxOut, start: start, end: tEnd, minDt: 0.5, model: model) { return s }
      }
      return nil
    }
  }
}
