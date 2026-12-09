import Foundation

// Pure quota & local token-speed engine (Foundation-only, zero regex, lock-free ASCII ISO8601).

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
private func jsonObj(_ d: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: d) as? [String: Any] }
private func jsonArr(_ d: Data) -> [[String: Any]]? { try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] }
private func trimmedNonEmpty(_ v: Any?) -> String? { (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
private func jsonFiniteDouble(_ v: Any?) -> Double? {
  if let d = v as? Double { return d.isFinite ? d : nil }
  if let i = v as? Int { return Double(i) }
  if let n = v as? NSNumber {
    if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
    let d = n.doubleValue; return d.isFinite ? d : nil
  }
  return nil
}
private func jsonFuzzyDouble(_ v: Any?) -> Double? {
  if let d = jsonFiniteDouble(v) { return d }
  guard let s = v as? String else { return nil }
  var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
  if t.hasSuffix("%") { t = String(t.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
  guard let d = Double(t), d.isFinite else { return nil }
  return d
}
private func clampInt(_ v: Double, round: Bool = false, min lo: Int = Int.min, max hi: Int = Int.max) -> Int? {
  guard v.isFinite else { return nil }
  let x = round ? v.rounded() : v
  return !x.isFinite ? nil : (x >= Double(hi) ? hi : (x <= Double(lo) ? lo : Int(x)))
}
private func jsonSafeInt(_ v: Any?, min lo: Int = Int.min, max hi: Int = Int.max) -> Int? {
  (v as? Int).map { max(lo, min(hi, $0)) } ?? jsonFiniteDouble(v).flatMap { clampInt($0, round: true, min: lo, max: hi) }
}
private func safeEpochDate(_ sec: Double) -> Date? {
  (sec.isFinite && (-62_135_596_800...253_402_300_799).contains(sec)) ? Date(timeIntervalSince1970: sec) : nil
}
private func sortAccountsDesc(_ a: QuotaAccountInfo, _ b: QuotaAccountInfo) -> Bool {
  let da = a.updatedAt ?? .distantPast, db = b.updatedAt ?? .distantPast
  return da != db ? da > db : a.id < b.id
}
private func splitJSONLSlices(_ data: Data) -> [Data.SubSequence] {
  var slices: [Data.SubSequence] = [], start = data.startIndex
  while start < data.endIndex {
    let end = data[start..<data.endIndex].firstIndex(of: 0x0A) ?? data.endIndex
    let lineEnd = (end > start && data[data.index(before: end)] == 0x0D) ? data.index(before: end) : end
    if lineEnd > start { slices.append(data[start..<lineEnd]) }
    start = end < data.endIndex ? data.index(after: end) : data.endIndex
  }
  return slices
}

struct QuotaWindowInfo: Equatable, Identifiable {
  let id, label: String; let pool: String?; let usedPercent: Double
  let display: String?; let resetsAt: Date?; let windowDurationSeconds: TimeInterval?

  init(id: String, label: String, pool: String?, usedPercent: Double, display: String?, resetsAt: Date?, windowDurationSeconds: TimeInterval? = nil) {
    self.id = id; self.label = label; self.pool = pool; self.display = display; self.resetsAt = resetsAt
    self.usedPercent = usedPercent.isFinite ? max(0, min(100, usedPercent)) : 0
    self.windowDurationSeconds = windowDurationSeconds.flatMap { $0.isFinite ? $0 : nil }
  }

  var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }
  func isExpired(updatedAt: Date?, now: Date = Date()) -> Bool {
    if let resetsAt { return resetsAt <= now }
    return windowDurationSeconds.flatMap { dur in dur > 0 ? updatedAt.map { now.timeIntervalSince($0) > dur } : nil } ?? false
  }
}

struct QuotaAccountInfo: Equatable, Identifiable {
  let id, provider, name, user: String; let plan: String?; let updatedAt: Date?
  let windows: [QuotaWindowInfo]
  var balance: String? = nil; var source: String = "Magpie"; var isActiveAccount: Bool = false
  var matchAliases: [String] = []; var bundleIds: [String] = []
  var processNames: [String] = []; var titleKeywords: [String] = []
  var statusText: String? = nil
  var hasQuotaData: Bool { !windows.isEmpty || (balance?.isEmpty == false) }
}

struct UniversalQuotaBundle: Equatable {
  let accounts: [QuotaAccountInfo]
  let speeds: [TokenSpeedSample]
}

struct QuotaEntityQuery: Equatable {
  var bundleId: String? = nil; var processName: String? = nil
  var appName: String; var windowTitle: String? = nil; var boundProvider: String? = nil
}

enum QuotaParser {
  private static let periodTable = [
    "weekly": "每周", "week": "每周", "month": "本月", "monthly": "本月", "daily": "每日", "day": "每日",
    "hourly": "每小时", "hour": "每小时", "minute": "每分钟", "minutes": "每分钟", "rpm": "每分钟", "tpm": "每分钟",
    "rpd": "每日", "tpd": "每日", "today": "今日", "session": "本轮", "rolling": "滚动", "cycle": "周期",
    "credits": "积分", "extra credits": "附加积分", "add-on credits": "附加积分", "total credits": "积分合计", "daily grant": "每日赠送",
  ]

  static func parse(_ data: Data) -> [QuotaAccountInfo] {
    guard let root = jsonObj(data) else { return [] }
    return root.compactMap { key, raw -> QuotaAccountInfo? in
      guard let entry = raw as? [String: Any], let q = entry["quota"] as? [String: Any] else { return nil }
      let provider = (q["provider"] as? String) ?? key, name = ((q["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
      let windows = ((q["windows"] as? [[String: Any]]) ?? []).enumerated().compactMap { idx, w -> QuotaWindowInfo? in
        guard w["family"] == nil && (w["text"] as? Bool) != true else { return nil }
        let used: Double
        if let r = w["used"] { guard let u = jsonFiniteDouble(r) else { return nil }; used = u } else { used = 0 }
        let (pool, period) = splitPool(rawName: (w["name"] as? String) ?? "额度", explicitPool: w["pool"] as? String)
        return QuotaWindowInfo(id: "\(key)#\(idx)", label: localizedPeriod(period), pool: pool, usedPercent: used,
                               display: w["display"] as? String, resetsAt: (w["resetsAt"] as? String).flatMap(parseDate))
      }
      return QuotaAccountInfo(id: key, provider: provider, name: name.isEmpty ? provider : name, user: (q["user"] as? String) ?? "",
                              plan: q["plan"] as? String, updatedAt: (entry["at"] as? String).flatMap(parseDate),
                              windows: windows, balance: trimmedNonEmpty(q["balance"]))
    }.sorted(by: sortAccountsDesc)
  }

  static func splitPool(rawName: String, explicitPool: String?) -> (pool: String?, period: String) {
    if let explicitPool, !explicitPool.isEmpty { return (explicitPool, rawName) }
    let parts = rawName.components(separatedBy: " · ")
    return parts.count == 2 ? (parts[0], parts[1]) : (nil, rawName)
  }

  static func localizedPeriod(_ raw: String, allowShortUnits: Bool = false) -> String {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines), lower = s.lowercased()
    let digits = lower.prefix(while: { $0 >= "0" && $0 <= "9" })
    if !digits.isEmpty {
      let u = lower.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
      if u == "minute" || u == "minutes" || (allowShortUnits && (u == "m" || u == "min" || u == "mins")) { return "\(digits) 分钟" }
      if u == "hour" || u == "hours" || (allowShortUnits && (u == "h" || u == "hr" || u == "hrs")) { return "\(digits) 小时" }
      if u == "day" || u == "days" || (allowShortUnits && u == "d") { return "\(digits) 天" }
    }
    return periodTable[lower] ?? s
  }

  /// Lock-free ASCII RFC3339/ISO8601 parser (ms/µs/ns & Z/±HH:MM).
  static func parseDate(_ s: String) -> Date? {
    let b = Array(s.utf8), n = b.count
    guard n >= 20, b[4] == 45, b[7] == 45, (b[10] == 84 || b[10] == 116 || b[10] == 32), b[13] == 58, b[16] == 58 else { return nil }
    func num(_ i: Int, _ len: Int) -> Int? {
      guard i + len <= n else { return nil }
      var acc = 0
      for k in i..<(i + len) { let c = b[k]; guard c >= 48 && c <= 57 else { return nil }; acc = acc * 10 + Int(c - 48) }
      return acc
    }
    guard let y = num(0, 4), let m = num(5, 2), let d = num(8, 2), let hh = num(11, 2), let mm = num(14, 2), let ss = num(17, 2),
          (1...9999).contains(y), (1...12).contains(m), (0...23).contains(hh), (0...59).contains(mm), (0...60).contains(ss),
          d >= 1 && d <= (m == 2 ? (((y % 4 == 0 && y % 100 != 0) || y % 400 == 0) ? 29 : 28) : ([4, 6, 9, 11].contains(m) ? 30 : 31)) else { return nil }
    var i = 19, frac = 0.0
    if i < n && b[i] == 46 {
      i += 1; var scale = 0.1, seen = false
      while i < n && b[i] >= 48 && b[i] <= 57 { seen = true; if scale >= 1e-9 { frac += Double(b[i] - 48) * scale; scale *= 0.1 }; i += 1 }
      guard seen else { return nil }
    }
    guard i < n else { return nil }
    let tzOff: Int
    if b[i] == 90 || b[i] == 122 { tzOff = 0; i += 1 }
    else if b[i] == 43 || b[i] == 45 {
      let sign = b[i] == 43 ? 1 : -1; i += 1
      guard let tzH = num(i, 2), (0...23).contains(tzH) else { return nil }; i += (i + 2 < n && b[i + 2] == 58) ? 3 : 2
      guard let tzM = num(i, 2), (0...59).contains(tzM) else { return nil }; i += 2
      tzOff = sign * (tzH * 3600 + tzM * 60)
    } else { return nil }
    guard i == n else { return nil }
    let yAdj = m <= 2 ? y - 1 : y, era = (yAdj >= 0 ? yAdj : yAdj - 399) / 400, yoe = yAdj - era * 400
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 719_469
    return Date(timeIntervalSince1970: Double(days) * 86_400.0 + Double(hh * 3600 + mm * 60 + ss - tzOff) + frac)
  }
}

enum QuotaMatcher {
  private static let rules: [([String], [String])] = [
    (["codex", "chatgpt", "openai", "gpt"], ["codex"]), (["antigravity", "gemini"], ["antigravity", "antigravity-bridge"]),
    (["claude", "claudefordesktop"], ["claude"]), (["deepseek"], ["deepseek"]), (["trae"], ["trae-cn", "trae"]), (["qoder"], ["qoder-cn", "qoder"]),
    (["kiro"], ["kiro"]), (["workbuddy", "codebuddy"], ["workbuddy", "workbuddy-ai"]), (["cline", "clinepass"], ["clinepass", "cline"]),
    (["opencode"], ["opencode-go", "opencode"]), (["autoclaw", "zhipu", "glm"], ["autoclaw-cn", "autoclaw"]),
    (["raccoon", "小浣熊"], ["raccoon"]), (["loomy"], ["loomy"]), (["cursor"], ["cursor"]), (["windsurf"], ["windsurf"]),
    (["copilot"], ["copilot", "github-copilot"]), (["doubao", "豆包"], ["doubao"]), (["kimi", "moonshot"], ["kimi"]),
    (["minimax"], ["minimax"]), (["qwen", "通义"], ["qwen"]), (["zcode"], ["zcode"]),
  ]
  private static let displayNames: [String: (String, String)] = [
    "codex": ("GPT / Codex", "GPT"), "antigravity": ("Antigravity", "AGY"), "antigravity-bridge": ("AGY Bridge", "AGY·B"),
    "claude": ("Claude", "Claude"), "deepseek": ("DeepSeek", "DS"), "trae-cn": ("Trae CN", "Trae"), "qoder-cn": ("Qoder CN", "Qoder"),
    "opencode-go": ("OpenCode", "OC"), "autoclaw-cn": ("AutoClaw", "Claw"), "clinepass": ("ClinePass", "Cline"),
    "workbuddy": ("WorkBuddy", "WB"), "workbuddy-ai": ("WorkBuddy AI", "WB·AI"), "raccoon": ("小浣熊", "小浣熊"), "kiro": ("Kiro", "Kiro"), "loomy": ("Loomy", "Loomy"),
  ]
  private static let genericStopTokens: Set<String> = [
    "app", "application", "code", "chat", "client", "desktop", "editor", "browser", "window", "main", "helper",
    "studio", "pro", "plus", "tool", "tools", "work", "home", "view", "viewer", "player", "mail", "note", "notes",
    "docs", "file", "files", "terminal", "shell", "console", "electron", "chromium", "exe", "bin", "com", "org",
    "net", "io", "ai", "dev", "mac", "win", "win32", "windows", "macos", "cn", "us", "local", "cloud", "web",
    "gui", "cli", "microsoft", "apple", "google", "tencent", "jetbrains",
  ]
  private static func isCJK(_ u: UnicodeScalar) -> Bool { (0x4E00...0x9FFF).contains(u.value) }
  private static func isIdentChar(_ u: UnicodeScalar) -> Bool { CharacterSet.alphanumerics.contains(u) || isCJK(u) }

  static func normalizeProcessStem(_ raw: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return "" }
    var base = t.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? t.lowercased()
    for ext in [".exe", ".app", ".bin", ".cmd", ".bat"] where base.hasSuffix(ext) { base = String(base.dropLast(ext.count)); break }
    return base.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func splitIdentitySegments(_ raw: String) -> [String] {
    var out: [String] = [], seen = Set<String>()
    func push(_ s: String) { if !s.isEmpty && seen.insert(s).inserted { out.append(s) } }
    var cur: [UnicodeScalar] = []
    func flush() {
      guard !cur.isEmpty else { return }
      let word = String(String.UnicodeScalarView(cur)); push(word.lowercased())
      let chars = Array(word); var start = 0
      for i in 1..<chars.count {
        let p = chars[i - 1], c = chars[i], nLow = (i + 1 < chars.count) && chars[i + 1].isLowercase
        let bnd = (p.isLowercase && c.isUppercase) || (p.isUppercase && c.isUppercase && nLow) || (p.isLetter && c.isNumber) || (p.isNumber && c.isLetter)
        if bnd { let seg = String(chars[start..<i]).lowercased(); if seg.count >= 2 { push(seg) }; start = i }
      }
      if start > 0 && start < chars.count { let seg = String(chars[start...]).lowercased(); if seg.count >= 2 { push(seg) } }
      cur.removeAll(keepingCapacity: true)
    }
    for u in raw.unicodeScalars { if isIdentChar(u) { cur.append(u) } else { flush() } }
    flush(); return out
  }

  static func containsWordBoundaryCI(_ haystack: String, _ needle: String) -> Bool {
    let n = needle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !n.isEmpty else { return false }
    let h = haystack.lowercased()
    if n.unicodeScalars.contains(where: isCJK) { return n.count >= 2 && h.contains(n) }
    guard n.count >= 3 else { return false }
    var searchStart = h.startIndex
    while let r = h.range(of: n, range: searchStart..<h.endIndex) {
      let leftOk = r.lowerBound == h.startIndex || !(h[h.index(before: r.lowerBound)].unicodeScalars.last.map(isIdentChar) ?? false)
      let rightOk = r.upperBound == h.endIndex || !(h[r.upperBound].unicodeScalars.first.map(isIdentChar) ?? false)
      if leftOk && rightOk { return true }
      searchStart = h.index(after: r.lowerBound)
      if searchStart >= h.endIndex { break }
    }
    return false
  }

  private static func detectDistinctFamily(bundleId: String?, processStem: String, appName: String) -> String? {
    var segs = splitIdentitySegments(appName)
    if let b = bundleId { segs.append(contentsOf: splitIdentitySegments(b)) }
    if !processStem.isEmpty { segs.append(contentsOf: splitIdentitySegments(processStem)) }
    let set = Set(segs), bidLow = (bundleId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), norm = normalizedToken(appName)
    if set.contains("wework") || set.contains("weworkmac") || set.contains("wecom") || appName.contains("企业微信") { return "wecom" }
    if set.contains("webplusdevtools") || set.contains("wechatdevtools") || norm == "wechatdevtools" { return "wechatdevtools" }
    if set.contains("xinwechat") || set.contains("wechat") || appName.contains("微信") { return "wechat" }
    if bidLow == "com.microsoft.vscode" || bidLow == "com.microsoft.vscodeinsiders" || set.contains("vscode") || set.contains("vscodeinsiders")
      || norm == "visualstudiocode" || (processStem == "code" && !set.contains("codex") && !set.contains("opencode") && !set.contains("zcode")) { return "vscode" }
    return rules.first { r in r.0.contains { n in n.unicodeScalars.contains(where: isCJK) ? appName.contains(n) : set.contains(n) } }?.1.last
  }

  static func providers(bundleId: String?, name: String) -> [String] {
    var segs = splitIdentitySegments(name); if let b = bundleId { segs.append(contentsOf: splitIdentitySegments(b)) }
    let segSet = Set(segs), lowerName = name.lowercased()
    return rules.first { $0.0.contains { n in n.unicodeScalars.contains(where: isCJK) ? lowerName.contains(n) : segSet.contains(n) } }?.1 ?? []
  }

  static func normalizedToken(_ raw: String) -> String {
    var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    let suffixes = ["-bridge", "-cn", "-ai", "-go", "-pass", "pass", "-desktop", "-mac", "-app"]
    while let suf = suffixes.first(where: { s.hasSuffix($0) && s.count > $0.count + 2 }) { s = String(s.dropLast(suf.count)) }
    var cleaned = String(String.UnicodeScalarView(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || (0x4E00...0x9FFF).contains($0.value) }))
    while cleaned.hasSuffix("pass") && cleaned.count > 6 { cleaned = String(cleaned.dropLast(4)) }
    return cleaned
  }

  private static func isSignificant(_ tok: String) -> Bool {
    !tok.isEmpty && (tok.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } ? tok.count >= 2 : tok.count >= 4)
  }

  static func accounts(for bundleId: String?, name: String, in all: [QuotaAccountInfo], boundProvider: String? = nil) -> [QuotaAccountInfo] {
    matchEntityToQuota(QuotaEntityQuery(bundleId: bundleId, appName: name, boundProvider: boundProvider), in: all)
  }

  /// Deterministic collision-free tiered matcher (`BUG-061`, `INV-039b`).
  static func matchEntityToQuota(_ query: QuotaEntityQuery, in accounts: [QuotaAccountInfo]) -> [QuotaAccountInfo] {
    let avail = accounts.filter(\.hasQuotaData); guard !avail.isEmpty else { return [] }
    let bidTrim = trimmedNonEmpty(query.bundleId), bidLow = bidTrim?.lowercased(), procStem = query.processName.map(normalizeProcessStem) ?? ""
    let appTrim = query.appName.trimmingCharacters(in: .whitespacesAndNewlines), appLow = appTrim.lowercased(), titleTrim = trimmedNonEmpty(query.windowTitle)
    let normName = normalizedToken(appTrim), normProc = normalizedToken(procStem), normBidLast = normalizedToken(bidTrim?.split(separator: ".").last.map(String.init) ?? "")
    let qSegs = splitIdentitySegments(appTrim) + (bidTrim.map(splitIdentitySegments) ?? []) + (procStem.isEmpty ? [] : splitIdentitySegments(procStem))
    let qFam = detectDistinctFamily(bundleId: bidTrim, processStem: procStem, appName: appTrim)
    let knownKeys = { let k = providers(bundleId: bidTrim, name: appTrim); return (!k.isEmpty || procStem.isEmpty) ? k : providers(bundleId: nil, name: procStem) }()
    let boundTrim = trimmedNonEmpty(query.boundProvider), boundNorm = boundTrim.map(normalizedToken)

    var scored: [(Int, QuotaAccountInfo)] = [], bestTier = 0
    for acc in avail {
      let apn = normalizedToken(acc.provider), ann = normalizedToken(acc.name)
      let accFam = detectDistinctFamily(bundleId: nil, processStem: acc.provider, appName: acc.name), famConflict = (qFam != nil && accFam != nil && qFam != accFam)
      var tier = 0
      if let b = boundTrim, acc.provider.caseInsensitiveCompare(b) == .orderedSame || (boundNorm.map { !$0.isEmpty && $0 == apn } ?? false) { tier = 600 }
      else if let bl = bidLow, acc.bundleIds.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == bl }) { tier = 500 }
      else if !procStem.isEmpty, acc.processNames.contains(where: { normalizeProcessStem($0) == procStem }) { tier = 400 }
      else if acc.matchAliases.contains(where: { raw in
        let al = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); guard !al.isEmpty else { return false }
        if (!appLow.isEmpty && al == appLow) || (!procStem.isEmpty && normalizeProcessStem(al) == procStem) || (bidLow == al) { return true }
        let alN = normalizedToken(al); guard isSignificant(alN), !genericStopTokens.contains(alN) else { return false }
        return (!normName.isEmpty && alN == normName) || (!normProc.isEmpty && alN == normProc) || (!normBidLast.isEmpty && alN == normBidLast)
      }) { tier = 300 }
      else if !famConflict, knownKeys.contains(where: { acc.provider.caseInsensitiveCompare($0) == .orderedSame }) { tier = 200 }
      else if !famConflict, [apn, ann].filter({ isSignificant($0) && !genericStopTokens.contains($0) }).contains(where: { tok in
        [normName, normProc, normBidLast].contains { isSignificant($0) && !genericStopTokens.contains($0) && $0 == tok }
          || qSegs.contains { !genericStopTokens.contains($0) && normalizedToken($0) == tok }
      }) { tier = 150 }
      else if !famConflict, (qFam == nil || qFam == accFam), let title = titleTrim, acc.titleKeywords.contains(where: { containsWordBoundaryCI(title, $0) }) { tier = 100 }
      if tier > 0 { if tier > bestTier { bestTier = tier }; scored.append((tier, acc)) }
    }
    guard bestTier > 0 else { return [] }
    return scored.filter { $0.0 == bestTier }.map(\.1).sorted { $0.isActiveAccount != $1.isActiveAccount ? $0.isActiveAccount : sortAccountsDesc($0, $1) }
  }

  static func bestEntityQuota(_ query: QuotaEntityQuery, in accounts: [QuotaAccountInfo]) -> QuotaAccountInfo? { matchEntityToQuota(query, in: accounts).first }

  static func selectRunningAppAccount(
    bundleId: String?, name: String, boundProvider: String? = nil, directAccounts: [QuotaAccountInfo],
    mergedAccounts: [QuotaAccountInfo], allowAggregatorFallback: Bool, now: Date = Date(),
    processName: String? = nil, windowTitle: String? = nil
  ) -> QuotaAccountInfo? {
    let q = QuotaEntityQuery(bundleId: bundleId, processName: processName, appName: name, windowTitle: windowTitle, boundProvider: boundProvider)
    let dBest = matchEntityToQuota(q, in: directAccounts.filter { $0.source != "Magpie" }).first
    guard allowAggregatorFallback else { return dBest }
    let mBest = matchEntityToQuota(q, in: mergedAccounts).first
    guard let d = dBest else { return mBest }
    guard let m = mBest, !(d.id == m.id && d.source == m.source) else { return d }
    let dExp = !d.windows.isEmpty && d.windows.allSatisfy { $0.isExpired(updatedAt: d.updatedAt, now: now) }
    let mAct = m.windows.isEmpty ? (m.balance?.isEmpty == false) : m.windows.contains { !$0.isExpired(updatedAt: m.updatedAt, now: now) }
    return (mAct && (dExp || (m.updatedAt ?? .distantPast).timeIntervalSince(d.updatedAt ?? .distantPast) > 60)) ? m : d
  }

  static func allProviderSummaries(in all: [QuotaAccountInfo], now: Date = Date()) -> [QuotaAccountInfo] {
    var best: [String: QuotaAccountInfo] = [:]
    for acc in all where acc.hasQuotaData {
      let k = acc.provider.lowercased()
      if let p = best[k] { if (acc.isActiveAccount != p.isActiveAccount ? acc.isActiveAccount : sortAccountsDesc(acc, p)) { best[k] = acc } }
      else { best[k] = acc }
    }
    return best.values.sorted { a, b in
      if a.isActiveAccount != b.isActiveAccount { return a.isActiveAccount }
      let af = !QuotaFormat.isStale(a.updatedAt, now: now), bf = !QuotaFormat.isStale(b.updatedAt, now: now)
      return af != bf ? af : sortAccountsDesc(a, b)
    }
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
  private static func periodMeta(_ wn: String) -> (String, TimeInterval?) {
    wn == "5h" ? ("5 小时", 5 * 3600) : (wn == "weekly" ? ("7 天", 7 * 86_400) : (QuotaParser.localizedPeriod(wn), nil))
  }

  static func parseAntigravityActiveEmail(timelineData: Data?, googleAccountsData: Data?, accountsData: Data?) -> String? {
    if let d = timelineData, let e = jsonArr(d)?.reversed().compactMap({ trimmedNonEmpty($0["email"]) }).first { return e }
    if let d = googleAccountsData, let a = trimmedNonEmpty(jsonObj(d)?["active"]) { return a }
    guard let d = accountsData, let obj = jsonObj(d), let aid = obj["activeId"] as? String else { return nil }
    return (obj["accounts"] as? [[String: Any]])?.first(where: { ($0["id"] as? String) == aid }).flatMap { trimmedNonEmpty($0["email"]) }
  }

  static func parseAntigravityTiers(accountsData: Data?) -> [String: String] {
    guard let d = accountsData, let list = jsonObj(d)?["accounts"] as? [[String: Any]] else { return [:] }
    return Dictionary(list.compactMap { i in
      trimmedNonEmpty(i["email"]).flatMap { e in trimmedNonEmpty((i["tier"] as? [String: Any])?["name"]).map { (e.lowercased(), $0) } }
    }, uniquingKeysWith: { _, b in b })
  }

  static func parseAntigravitySamples(_ data: Data, tiers: [String: String] = [:]) -> [QuotaAccountInfo] {
    guard let list = jsonArr(data) else { return [] }
    struct S { let emailRaw, bucket: String; let atMs, remFrac: Double; let resetMs: Double? }
    var latest: [String: S] = [:], grouped: [String: [S]] = [:]
    for e in list {
      guard let rawId = e["id"] as? String, let sep = rawId.range(of: "::") else { continue }
      let email = rawId[..<sep.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines), bucket = rawId[sep.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !email.isEmpty, !bucket.isEmpty else { continue }
      var bestCp: (atMs: Double, frac: Double)? = nil
      for cp in (e["checkpoints"] as? [[String: Any]]) ?? [] {
        guard let frac = jsonFiniteDouble(cp["fraction"]) else { continue }
        let atMs = jsonFiniteDouble(cp["atMs"]) ?? 0; if bestCp == nil || atMs >= bestCp!.atMs { bestCp = (atMs, frac) }
      }
      guard let cp = bestCp else { continue }
      let lastAt = max(jsonFiniteDouble(e["lastAt"]) ?? 0, cp.atMs), key = "\(email.lowercased())::\(bucket)"
      guard lastAt > 0, latest[key].map({ $0.atMs <= lastAt }) ?? true else { continue }
      latest[key] = S(emailRaw: email, bucket: bucket, atMs: lastAt, remFrac: max(0, min(1, cp.frac)), resetMs: jsonFiniteDouble(e["resetTimeMs"]))
    }
    for s in latest.values { grouped[s.emailRaw.lowercased(), default: []].append(s) }
    let rank = ["gemini-5h": 0, "gemini-weekly": 1, "3p-5h": 2, "3p-weekly": 3]
    return grouped.map { el, samples in
      let ordered = samples.sorted { let r0 = rank[$0.bucket] ?? 10, r1 = rank[$1.bucket] ?? 10; return r0 != r1 ? r0 < r1 : $0.bucket < $1.bucket }
      let newestMs = ordered.map(\.atMs).max() ?? 0
      let wins = ordered.map { s -> QuotaWindowInfo in
        let p = s.bucket.split(separator: "-", maxSplits: 1).map(String.init)
        let pool: String? = p.count == 2 ? (p[0] == "3p" ? "Claude & GPT" : (p[0] == "gemini" ? "Gemini" : p[0].capitalized)) : nil
        let (label, dur) = p.count == 2 ? periodMeta(p[1]) : (QuotaParser.localizedPeriod(s.bucket), nil)
        return QuotaWindowInfo(id: "agy-live/\(el)#\(s.bucket)", label: label, pool: pool, usedPercent: (1.0 - s.remFrac) * 100.0,
                               display: nil, resetsAt: s.resetMs.flatMap { safeEpochDate($0 / 1000.0) }, windowDurationSeconds: dur)
      }
      return QuotaAccountInfo(id: "agy-live/\(el)", provider: "antigravity", name: "Antigravity", user: ordered.first?.emailRaw ?? el,
                              plan: tiers[el], updatedAt: newestMs > 0 ? safeEpochDate(newestMs / 1000.0) : nil, windows: wins, source: "Antigravity 实时")
    }.sorted(by: sortAccountsDesc)
  }

  static func parseAntigravityAccountsSnapshot(_ data: Data) -> [QuotaAccountInfo] {
    guard let list = jsonObj(data)?["accounts"] as? [[String: Any]] else { return [] }
    return list.compactMap { item in
      guard let email = trimmedNonEmpty(item["email"]) else { return nil }
      let syncedMs = jsonFiniteDouble(item["syncedAtMs"]) ?? 0
      var wins: [QuotaWindowInfo] = []
      for g in (item["groups"] as? [[String: Any]]) ?? [] {
        let gName = (g["displayName"] as? String) ?? "", lg = gName.lowercased()
        let pool = lg.contains("gemini") ? "Gemini" : ((lg.contains("claude") || lg.contains("gpt")) ? "Claude & GPT" : gName)
        for b in (g["buckets"] as? [[String: Any]]) ?? [] {
          guard let wn = (b["window"] as? String)?.lowercased(), let frac = jsonFiniteDouble(b["remainingFraction"]) else { continue }
          let (label, dur) = periodMeta(wn)
          wins.append(QuotaWindowInfo(id: "agy-acct/\(email.lowercased())#\(pool)#\(wn)", label: label, pool: pool.nilIfEmpty,
                                      usedPercent: (1.0 - max(0, min(1, frac))) * 100.0, display: nil,
                                      resetsAt: (b["resetTime"] as? String).flatMap(QuotaParser.parseDate), windowDurationSeconds: dur))
        }
      }
      guard !wins.isEmpty else { return nil }
      return QuotaAccountInfo(id: "agy-acct/\(email.lowercased())", provider: "antigravity", name: "Antigravity", user: email,
                              plan: trimmedNonEmpty((item["tier"] as? [String: Any])?["name"]),
                              updatedAt: syncedMs > 0 ? safeEpochDate(syncedMs / 1000.0) : nil, windows: wins, source: "Antigravity 本地")
    }.sorted(by: sortAccountsDesc)
  }

  static func parseClaudeAccountMeta(_ data: Data) -> (email: String?, plan: String?) {
    guard let oa = jsonObj(data)?["oauthAccount"] as? [String: Any] else { return (nil, nil) }
    return (trimmedNonEmpty(oa["emailAddress"]), trimmedNonEmpty(oa["subscriptionType"]) ?? (trimmedNonEmpty(oa["billingType"]) == "apple_subscription" ? "订阅" : nil))
  }

  static func parseClaudeUsageHistory(_ data: Data, email: String?, plan: String?) -> QuotaAccountInfo? {
    guard let samples = jsonObj(data)?["samples"] as? [[String: Any]] else { return nil }
    var best: (tMs: Double, dict: [String: Any], u: [String: Any])? = nil
    for s in samples {
      guard let tMs = jsonFiniteDouble(s["t"]), tMs > 0, let u = s["u"] as? [String: Any] else { continue }
      if best == nil || tMs >= best!.tMs { best = (tMs, s, u) }
    }
    guard let c = best else { return nil }
    let wins = [("fh", "claude-local#5h", "5 小时", 5.0 * 3600), ("sd", "claude-local#7d", "7 天", 7.0 * 86_400)].compactMap { k, id, l, d in
      jsonFiniteDouble(c.u[k]).map { QuotaWindowInfo(id: id, label: l, pool: nil, usedPercent: $0, display: nil, resetsAt: nil, windowDurationSeconds: d) }
    }
    guard !wins.isEmpty else { return nil }
    let who = trimmedNonEmpty(email) ?? (c.dict["org"] as? String).map { String($0.prefix(8)) } ?? "local"
    return QuotaAccountInfo(id: "claude-local/\(who.lowercased())", provider: "claude", name: "Claude", user: who,
                            plan: plan, updatedAt: safeEpochDate(c.tMs / 1000.0), windows: wins, source: "Claude 本地")
  }

  static func parseCodexSessionRateLimits(_ tailData: Data, fallbackUpdatedAt: Date?, user: String = "") -> QuotaAccountInfo? {
    for slice in splitJSONLSlices(tailData).reversed() {
      guard slice.range(of: rateLimitsNeedle) != nil, let obj = jsonObj(Data(slice)),
            let rl = (obj["payload"] as? [String: Any])?["rate_limits"] as? [String: Any] else { continue }
      let wins = [(0, "primary"), (1, "secondary")].compactMap { slot, key -> QuotaWindowInfo? in
        guard let w = rl[key] as? [String: Any], let used = jsonFiniteDouble(w["used_percent"]) else { return nil }
        let mins = jsonSafeInt(w["window_minutes"], min: 0, max: 5_256_000) ?? 0
        let label = mins == 300 ? "5 小时" : (mins == 10080 ? "7 天"
          : (mins >= 1440 && mins % 1440 == 0 ? "\(mins / 1440) 天" : (mins >= 60 && mins % 60 == 0 ? "\(mins / 60) 小时" : (slot == 0 ? "5 小时" : "7 天"))))
        return QuotaWindowInfo(id: "codex-local#\(key)", label: label, pool: nil, usedPercent: used, display: nil,
                               resetsAt: jsonFiniteDouble(w["resets_at"]).flatMap(safeEpochDate), windowDurationSeconds: mins > 0 ? TimeInterval(mins) * 60.0 : nil)
      }
      guard !wins.isEmpty else { continue }
      return QuotaAccountInfo(id: "codex-local/\(user.isEmpty ? "active" : user.lowercased())", provider: "codex", name: "Codex", user: user,
                              plan: trimmedNonEmpty(rl["plan_type"]), updatedAt: (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate) ?? fallbackUpdatedAt,
                              windows: wins, source: "Codex 本地")
    }
    return nil
  }

  private static func parseDropTs(_ v: Any?) -> Date? {
    (v as? String).flatMap(QuotaParser.parseDate) ?? jsonFuzzyDouble(v).flatMap { $0 > 0 ? safeEpochDate($0 > 10_000_000_000 ? $0 / 1000.0 : $0) : nil }
  }
  private static func firstStr(_ d: [String: Any], _ keys: [String]) -> String? { for k in keys { if let s = trimmedNonEmpty(d[k]) { return s } }; return nil }
  private static func firstNum(_ d: [String: Any], _ keys: [String]) -> Double? { for k in keys { if let v = jsonFuzzyDouble(d[k]) { return v } }; return nil }
  private static func strList(_ d: [String: Any], _ keys: [String]) -> [String] {
    var out: [String] = [], seen = Set<String>()
    func push(_ raw: String) { let t = raw.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty && seen.insert(t.lowercased()).inserted { out.append(t) } }
    for k in keys { if let s = d[k] as? String { push(s) } else if let arr = d[k] as? [Any] { arr.compactMap { $0 as? String }.forEach(push) } }
    return out
  }
  private static func fmtMetric(_ v: Double) -> String { abs(v - v.rounded()) < 1e-6 ? "\(clampInt(v, round: true) ?? 0)" : String(format: "%.1f", v) }
  private static func fmtNumericBalance(_ v: Double, currency: String?) -> String? {
    guard v.isFinite else { return nil }
    let sym = ["USD": "$", "$": "$", "CNY": "¥", "RMB": "¥", "¥": "¥", "EUR": "€", "€": "€", "GBP": "£", "£": "£"][currency?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""] ?? ""
    return "\(sym)\(String(format: "%.2f", v))"
  }
  private static func ratioToUsedPct(num: Double, den: Double, invert: Bool) -> Double? {
    guard num.isFinite, den.isFinite, den > 0 else { return nil }
    let raw = (min(max(num, 0.0), den) / den) * 100.0; guard raw.isFinite else { return nil }
    let pct = min(100.0, max(0.0, raw)); return invert ? min(100.0, max(0.0, 100.0 - pct)) : pct
  }
  private static let singleAccountMarkers: Set<String> = [
    "provider", "service", "tool", "windows", "limits", "buckets", "rate_limits", "rateLimits", "used", "limit", "remaining", "total",
    "usedPercent", "used_percent", "remainingPercent", "remaining_percent", "credits_used", "creditsUsed", "credits_limit", "creditsLimit",
    "balance", "tokensPerSecond", "tokens_per_second", "tok_s", "tps", "matchAliases", "match_aliases", "bundleIds", "bundle_ids", "processNames", "process_names",
  ]
  private static func parseUniversalWindow(_ w: [String: Any], defaultId: String, defaultLabel: String) -> QuotaWindowInfo? {
    let limK = ["limit", "total", "max", "quota", "budget", "cap", "capacity", "allowance"]
    let cLimK = ["credits_limit", "creditsLimit", "credits_total", "creditsTotal", "credit_limit", "creditLimit"]
    let tLimK = ["tokens_limit", "tokensLimit", "tokens_total", "tokensTotal"], rLimK = ["requests_limit", "requestsLimit", "requests_total", "requestsTotal"]
    let hasLimit = (limK + cLimK + tLimK + rLimK).contains { w[$0] != nil }
    var usedPct: Double? = nil, autoDisp: String? = nil
    for (nk, dk, inv) in [
      (["credits_used", "creditsUsed", "credit_used", "creditUsed"], cLimK, false), (["credits_remaining", "creditsRemaining", "credit_remaining", "creditRemaining"], cLimK, true),
      (["tokens_used", "tokensUsed"], tLimK, false), (["tokens_remaining", "tokensRemaining"], tLimK, true),
      (["requests_used", "requestsUsed"], rLimK, false), (["requests_remaining", "requestsRemaining"], rLimK, true),
      (["used", "usage", "consumed", "spent", "current", "count"], limK, false), (["remaining", "left", "available"], limK, true),
    ] as [([String], [String], Bool)] where usedPct == nil {
      if let n = firstNum(w, nk), let d = firstNum(w, dk), let p = ratioToUsedPct(num: n, den: d, invert: inv) { usedPct = p; autoDisp = "\(fmtMetric(n)) / \(fmtMetric(d))" }
    }
    if usedPct == nil, !hasLimit, let u = firstNum(w, ["used", "credits_used", "creditsUsed"]), let r = firstNum(w, ["remaining", "left", "credits_remaining", "creditsRemaining"]), u >= 0, r >= 0, (u + r).isFinite, u + r > 0 {
      usedPct = ratioToUsedPct(num: u, den: u + r, invert: false)
    }
    if usedPct == nil {
      if let u = firstNum(w, ["usedPercent", "used_percent", "percentUsed", "percent_used", "usagePercent", "usage_percent", "usedPct", "used_pct", "utilization"]) { usedPct = min(100, max(0, u)) }
      else if let r = firstNum(w, ["remainingPercent", "remaining_percent", "percentRemaining", "percent_remaining", "leftPercent", "left_percent", "remainingPct", "remaining_pct"]) { usedPct = min(100, max(0, 100.0 - min(100, max(0, r)))) }
      else if let f = firstNum(w, ["usedRatio", "used_ratio", "usedFraction", "used_fraction"]) { usedPct = min(100, max(0, min(1, max(0, f)) * 100.0)) }
      else if let f = firstNum(w, ["remainingRatio", "remaining_ratio", "remainingFraction", "remaining_fraction"]) { usedPct = min(100, max(0, (1.0 - min(1, max(0, f))) * 100.0)) }
      else if !hasLimit { usedPct = jsonFuzzyDouble(w["used"]).map { min(100, max(0, $0)) } ?? jsonFuzzyDouble(w["remaining"]).map { min(100, max(0, 100.0 - min(100, max(0, $0)))) } }
    }
    guard let finalUsed = usedPct, finalUsed.isFinite else { return nil }
    let dur = firstNum(w, ["windowDurationSeconds", "window_duration_seconds", "windowSeconds", "window_seconds"]).flatMap { $0 > 0 ? $0 : nil }
      ?? firstNum(w, ["windowMinutes", "window_minutes"]).flatMap { $0 > 0 ? $0 * 60 : nil }
      ?? firstNum(w, ["windowHours", "window_hours"]).flatMap { $0 > 0 ? $0 * 3600 : nil }
    let rst = parseDropTs(w["resetsAt"] ?? w["resets_at"] ?? w["resetAt"] ?? w["reset_at"] ?? w["resetTime"] ?? w["reset_time"] ?? w["resetTimeMs"] ?? w["reset_time_ms"])
    return QuotaWindowInfo(id: firstStr(w, ["id"]) ?? defaultId, label: QuotaParser.localizedPeriod(firstStr(w, ["label", "name", "window", "period"]) ?? defaultLabel, allowShortUnits: true),
                           pool: firstStr(w, ["pool", "family", "group", "tier"]), usedPercent: finalUsed,
                           display: firstStr(w, ["display", "summary", "text"]) ?? autoDisp, resetsAt: rst, windowDurationSeconds: dur)
  }

  private static func parseUniversalSpeed(_ obj: [String: Any], fallbackProv: String, fallbackTs: Date?) -> TokenSpeedSample? {
    let prov = (firstStr(obj, ["provider", "service", "tool"]) ?? fallbackProv).lowercased(); guard !prov.isEmpty else { return nil }
    let spdKeys = ["tokensPerSecond", "tokens_per_second", "tokPerSec", "tok_per_sec", "tok_s", "tokS", "tps", "outputTps", "output_tps", "speed"]
    let nested = (obj["speed"] as? [String: Any]) ?? (obj["metrics"] as? [String: Any]) ?? (obj["performance"] as? [String: Any])
    guard let tps = firstNum(obj, spdKeys) ?? nested.flatMap({ firstNum($0, spdKeys) }), tps.isFinite, tps > 0, tps <= 50_000 else { return nil }
    return TokenSpeedSample(provider: prov, tokensPerSecond: tps,
                            lastOutputTokens: jsonSafeInt(obj["lastOutputTokens"] ?? obj["last_output_tokens"] ?? obj["outputTokens"] ?? obj["output_tokens"], min: 0) ?? 0,
                            durationSeconds: max(0, firstNum(obj, ["durationSeconds", "duration_seconds", "duration", "elapsedSeconds", "elapsed_seconds"]) ?? 0),
                            sampledAt: parseDropTs(obj["sampledAt"] ?? obj["sampled_at"] ?? obj["updatedAt"] ?? obj["updated_at"]) ?? fallbackTs ?? .distantPast,
                            model: firstStr(obj, ["model", "modelName", "model_name"]))
  }

  /// Universal fuzzy JSON quota normalizer (`BUG-059`, `INV-039a`).
  static func parseUniversalQuotaJSON(_ data: Data, fallbackUpdatedAt: Date? = nil, fileName: String = "custom.json") -> UniversalQuotaBundle {
    guard let root = try? JSONSerialization.jsonObject(with: data) else { return UniversalQuotaBundle(accounts: [], speeds: []) }
    let stem = (fileName as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    var entries: [(String?, [String: Any])] = [], outAcc: [QuotaAccountInfo] = [], outSpd: [TokenSpeedSample] = []
    if let arr = root as? [[String: Any]] { entries = arr.map { (nil, $0) } }
    else if let dict = root as? [String: Any] {
      for sp in (dict["speeds"] as? [[String: Any]]) ?? [] { if let s = parseUniversalSpeed(sp, fallbackProv: stem, fallbackTs: fallbackUpdatedAt) { outSpd.append(s) } }
      var found = false
      for ck in ["accounts", "providers", "quotas", "items", "entries", "services", "tools"] {
        if let arr = dict[ck] as? [[String: Any]] { entries = arr.map { (nil, $0) }; found = true; break }
        if let map = dict[ck] as? [String: Any], !map.isEmpty, map.values.allSatisfy({ $0 is [String: Any] }) {
          entries = map.keys.sorted().compactMap { k in (map[k] as? [String: Any]).map { (k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), $0) } }; found = true; break
        }
      }
      if !found, let dv = dict["data"] {
        if let arr = dv as? [[String: Any]] { entries = arr.map { (nil, $0) }; found = true } else if let o = dv as? [String: Any] { entries = [(nil, o)]; found = true }
      }
      if !found {
        let isSingle = dict.keys.contains(where: singleAccountMarkers.contains)
        if !isSingle, !dict.isEmpty, dict.values.allSatisfy({ $0 is [String: Any] }) {
          entries = dict.keys.sorted().filter { $0 != "speeds" }.compactMap { k in (dict[k] as? [String: Any]).map { (k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), $0) } }
        } else if dict["speeds"] == nil || isSingle { entries = [(nil, dict)] }
      }
    }
    for (idx, (impProv, e)) in entries.enumerated() {
      let prov = (firstStr(e, ["provider", "service", "tool", "vendor"])?.lowercased()) ?? (impProv?.nilIfEmpty) ?? stem
      guard !prov.isEmpty else { continue }
      let user = firstStr(e, ["user", "email", "account", "username"]) ?? "", rawSrc = firstStr(e, ["source"])
      let src = (rawSrc != nil && rawSrc!.caseInsensitiveCompare("Magpie") != .orderedSame) ? rawSrc! : "自定义本地"
      let upd = parseDropTs(e["updatedAt"] ?? e["updated_at"] ?? e["timestamp"] ?? e["at"]) ?? fallbackUpdatedAt, cur = firstStr(e, ["currency", "unit"])
      let bal = firstStr(e, ["balance", "balanceText", "balance_text"]) ?? firstNum(e, ["balance", "credits_balance", "creditsBalance"]).flatMap { fmtNumericBalance($0, currency: cur) }
      var wins: [QuotaWindowInfo] = []
      for ak in ["windows", "limits", "buckets", "quotas"] where wins.isEmpty {
        if let arr = e[ak] as? [[String: Any]] { wins = arr.enumerated().compactMap { parseUniversalWindow($0.element, defaultId: "custom-drop/\(prov)/\(idx)#\($0.offset)", defaultLabel: "额度") } }
      }
      if wins.isEmpty, let rl = e["rate_limits"] ?? e["rateLimits"] {
        if let arr = rl as? [[String: Any]] { wins = arr.enumerated().compactMap { parseUniversalWindow($0.element, defaultId: "custom-drop/\(prov)/\(idx)#rl\($0.offset)", defaultLabel: "额度") } }
        else if let map = rl as? [String: Any] {
          wins = map.keys.sorted().enumerated().compactMap { wi, k in (map[k] as? [String: Any]).flatMap { parseUniversalWindow($0, defaultId: "custom-drop/\(prov)/\(idx)#\(wi)", defaultLabel: k == "primary" ? "5 小时" : (k == "secondary" ? "7 天" : k)) } }
        }
      }
      if wins.isEmpty { for nk in ["quota", "usage", "credits"] { if let sub = e[nk] as? [String: Any], let pw = parseUniversalWindow(sub, defaultId: "custom-drop/\(prov)/\(idx)#0", defaultLabel: "额度") { wins = [pw]; break } } }
      if wins.isEmpty, let short = parseUniversalWindow(e, defaultId: "custom-drop/\(prov)/\(idx)#0", defaultLabel: "额度") { wins = [short] }
      let isAct = (e["isActiveAccount"] as? Bool) ?? (e["is_active_account"] as? Bool) ?? (e["isActive"] as? Bool) ?? (e["active"] as? Bool) ?? true
      if !wins.isEmpty || bal != nil {
        outAcc.append(QuotaAccountInfo(
          id: firstStr(e, ["id"]) ?? "custom-drop/\(prov)/\(user.isEmpty ? stem : user.lowercased())#\(idx)", provider: prov,
          name: firstStr(e, ["name", "displayName", "display_name", "title"]) ?? prov, user: user, plan: firstStr(e, ["plan", "tier", "subscription"]),
          updatedAt: upd, windows: wins, balance: bal, source: src, isActiveAccount: isAct,
          matchAliases: strList(e, ["matchAliases", "match_aliases", "aliases", "alias"]), bundleIds: strList(e, ["bundleIds", "bundle_ids", "bundleId", "bundle_id"]),
          processNames: strList(e, ["processNames", "process_names", "processName", "process_name", "executables", "executable", "exe"]),
          titleKeywords: strList(e, ["titleKeywords", "title_keywords", "windowTitles", "window_titles"]),
          statusText: firstStr(e, ["status", "statusText", "status_text", "activity", "activityText", "activity_text"])
        ))
      }
      if let sp = parseUniversalSpeed(e, fallbackProv: prov, fallbackTs: upd) { outSpd.append(sp) }
    }
    return UniversalQuotaBundle(accounts: outAcc, speeds: outSpd)
  }

  static func parseCustomQuotaDropFile(_ data: Data, fallbackUpdatedAt: Date?, fileName: String) -> (accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample]) {
    let b = parseUniversalQuotaJSON(data, fallbackUpdatedAt: fallbackUpdatedAt, fileName: fileName); return (b.accounts, b.speeds)
  }
}

func parseUniversalQuotaJSON(_ data: Data, fallbackUpdatedAt: Date? = nil, fileName: String = "custom.json") -> UniversalQuotaBundle { LocalQuotaParser.parseUniversalQuotaJSON(data, fallbackUpdatedAt: fallbackUpdatedAt, fileName: fileName) }
func matchEntityToQuota(_ query: QuotaEntityQuery, in accounts: [QuotaAccountInfo]) -> [QuotaAccountInfo] { QuotaMatcher.matchEntityToQuota(query, in: accounts) }

enum QuotaMerger {
  static func merge(direct: [QuotaAccountInfo], magpie: [QuotaAccountInfo], activeUsersByProvider: [String: String] = [:]) -> [QuotaAccountInfo] {
    let codexUsers = Set(magpie.filter { $0.provider == "codex" && !$0.user.isEmpty }.map(\.user))
    let soleCodex = codexUsers.count == 1 ? codexUsers.first : nil
    let normDirect = direct.map { a -> QuotaAccountInfo in
      guard a.provider == "codex", a.user.isEmpty, let u = soleCodex else { return a }
      return QuotaAccountInfo(id: "codex-local/\(u.lowercased())", provider: a.provider, name: a.name, user: u,
                              plan: a.plan, updatedAt: a.updatedAt, windows: a.windows, balance: a.balance,
                              source: a.source, isActiveAccount: a.isActiveAccount, matchAliases: a.matchAliases,
                              bundleIds: a.bundleIds, processNames: a.processNames, titleKeywords: a.titleKeywords, statusText: a.statusText)
    }
    func mergeList(_ dst: inout [String], _ src: [String]) {
      var seen = Set(dst.map { $0.lowercased() })
      for s in src { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty && seen.insert(t.lowercased()).inserted { dst.append(t) } }
    }
    var best: [String: QuotaAccountInfo] = [:], planBy: [String: String] = [:], balBy: [String: String] = [:]
    var aliasBy: [String: [String]] = [:], bidBy: [String: [String]] = [:], procBy: [String: [String]] = [:], kwBy: [String: [String]] = [:], stBy: [String: String] = [:]
    for acc in magpie + normDirect {
      let uk = acc.user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let key = uk.isEmpty ? "\(acc.provider.lowercased())|\(acc.id)" : "\(acc.provider.lowercased())|\(uk)"
      if let p = trimmedNonEmpty(acc.plan), planBy[key] == nil || (planBy[key] == "订阅" && p != "订阅") { planBy[key] = p }
      if let b = acc.balance, !b.isEmpty, balBy[key] == nil { balBy[key] = b }
      mergeList(&aliasBy[key, default: []], acc.matchAliases); mergeList(&bidBy[key, default: []], acc.bundleIds)
      mergeList(&procBy[key, default: []], acc.processNames); mergeList(&kwBy[key, default: []], acc.titleKeywords)
      if let st = trimmedNonEmpty(acc.statusText), stBy[key] == nil { stBy[key] = st }
      if let prev = best[key] {
        let pd = prev.updatedAt ?? .distantPast, cd = acc.updatedAt ?? .distantPast, cDir = acc.source != "Magpie", pDir = prev.source != "Magpie"
        if cd > pd || (cd == pd && (cDir != pDir ? cDir : acc.id < prev.id)) { best[key] = acc }
      } else { best[key] = acc }
    }
    var activeLower: [String: String] = [:]
    for (k, v) in activeUsersByProvider.sorted(by: { $0.key < $1.key }) {
      let lk = k.lowercased(), lv = v.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if !lv.isEmpty || activeLower[lk] == nil { activeLower[lk] = lv }
    }
    return best.map { key, acc in
      let activeUser = activeLower[acc.provider.lowercased()]
      let isActive = (activeUser?.isEmpty == false) ? (acc.user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == activeUser) : acc.isActiveAccount
      return QuotaAccountInfo(id: acc.id, provider: acc.provider, name: acc.name, user: acc.user,
                              plan: (acc.plan?.isEmpty == false && acc.plan != "订阅") ? acc.plan : (planBy[key] ?? acc.plan),
                              updatedAt: acc.updatedAt, windows: acc.windows,
                              balance: (acc.balance?.isEmpty == false) ? acc.balance : balBy[key],
                              source: acc.source, isActiveAccount: isActive,
                              matchAliases: aliasBy[key] ?? acc.matchAliases, bundleIds: bidBy[key] ?? acc.bundleIds,
                              processNames: procBy[key] ?? acc.processNames, titleKeywords: kwBy[key] ?? acc.titleKeywords,
                              statusText: trimmedNonEmpty(acc.statusText) ?? stBy[key])
    }.sorted(by: sortAccountsDesc)
  }
}

enum QuotaFormat {
  private static let shortMap = ["每周": "周", "本月": "月", "每日": "日", "积分合计": "合计", "附加积分": "附加", "每日赠送": "赠送"]

  private static func formatAge(_ date: Date?, now: Date, _ u: (String, String, String, String, String)) -> String {
    guard let date, let raw = clampInt(now.timeIntervalSince(date)) else { return u.0 }
    let s = max(0, raw)
    return s < 60 ? u.1 : (s < 3600 ? "\(s / 60)\(u.2)" : (s < 86_400 ? "\(s / 3600)\(u.3)" : "\(s / 86_400)\(u.4)"))
  }

  static func ageText(_ date: Date?, now: Date = Date()) -> String { formatAge(date, now: now, ("更新时间未知", "刚刚更新", " 分钟前", " 小时前", " 天前")) }
  static func ageShort(_ date: Date?, now: Date = Date()) -> String { formatAge(date, now: now, ("未知", "刚刚", "分", "时", "天")) }
  static func isStale(_ date: Date?, now: Date = Date()) -> Bool { date.map { let dt = now.timeIntervalSince($0); return !dt.isFinite || dt > 6 * 3600 } ?? true }

  static func resetText(_ date: Date?, now: Date = Date()) -> String? {
    guard let date, let secs = clampInt(date.timeIntervalSince(now)) else { return nil }
    if secs <= 0 { return "已重置" }; if secs < 60 { return "即将重置" }
    let d = secs / 86_400, h = (secs % 86_400) / 3600, m = (secs % 3600) / 60
    if d > 0 { return h > 0 ? "\(d) 天 \(h) 小时后重置" : "\(d) 天后重置" }
    return h > 0 ? (m > 0 ? "\(h) 小时 \(m) 分后重置" : "\(h) 小时后重置") : "\(m) 分后重置"
  }

  static func shortReset(_ date: Date?, now: Date = Date()) -> String? {
    guard let date, let secs = clampInt(date.timeIntervalSince(now)), secs > 0 else { return nil }
    let d = secs / 86_400, h = (secs % 86_400) / 3600, m = (secs % 3600) / 60
    return d > 0 ? (h > 0 ? "\(d)d\(h)h" : "\(d)d") : (h > 0 ? (m > 0 ? "\(h)h\(m)m" : "\(h)h") : "\(max(1, m))m")
  }

  static func shortLabel(_ text: String) -> String {
    let base = text.trimmingCharacters(in: .whitespaces)
    if base.hasSuffix(" 小时") { let d = base.dropLast(3); if !d.isEmpty && d.allSatisfy(\.isNumber) { return "\(d)h" } }
    else if base.hasSuffix(" 天") { let d = base.dropLast(2); if !d.isEmpty && d.allSatisfy(\.isNumber) { return "\(d)d" } }
    return shortMap[base] ?? String(base.prefix(4))
  }

  static func shortLabel(_ w: QuotaWindowInfo) -> String { (w.pool?.isEmpty == false) ? "\(poolAbbrev(w.pool!))·\(shortLabel(w.label))" : shortLabel(w.label) }
  static func poolAbbrev(_ pool: String) -> String { pool.split(whereSeparator: { $0 == " " || $0 == "&" || $0 == "/" }).compactMap { $0.first.map { String($0).uppercased() } }.joined() }
  static func shortModel(_ model: String) -> String {
    var m = model.split(separator: "/").last.map(String.init) ?? model
    for p in ["claude-", "anthropic-"] where m.lowercased().hasPrefix(p) { m = String(m.dropFirst(p.count)) }
    return m
  }
  static func maskedUser(_ user: String) -> String { user.firstIndex(of: "@").map { String(user[..<$0].prefix(3)) + "***" + user[$0...] } ?? user }
}

enum QuotaBarLayoutMode: String, Codable, CaseIterable { case twoByTwo, singleRow; var title: String { self == .twoByTwo ? "2×2" : "单排" } }
enum QuotaHealthLevel: Equatable {
  case high, medium, low, critical, expired
  static func from(remainingPercent: Double, isExpired: Bool) -> QuotaHealthLevel {
    isExpired ? .expired : (!remainingPercent.isFinite ? .critical : (remainingPercent >= 60 ? .high : (remainingPercent >= 30 ? .medium : (remainingPercent >= 15 ? .low : .critical))))
  }
}
enum TokenSpeedLevel: Equatable {
  case fast, normal, slow, sluggish
  static func from(tokensPerSecond: Double) -> TokenSpeedLevel {
    !tokensPerSecond.isFinite ? .sluggish : (tokensPerSecond >= 70 ? .fast : (tokensPerSecond >= 35 ? .normal : (tokensPerSecond >= 15 ? .slow : .sluggish)))
  }
}

struct TokenSpeedSample: Equatable {
  let provider: String; let tokensPerSecond: Double; let lastOutputTokens: Int
  let durationSeconds: Double; let sampledAt: Date; let model: String?
  func isLive(now: Date = Date()) -> Bool { now.timeIntervalSince(sampledAt) <= 180 }
  var compactText: String {
    guard tokensPerSecond.isFinite, tokensPerSecond >= 0 else { return "0.0t/s" }
    return tokensPerSecond >= 10 ? "\(clampInt(tokensPerSecond, round: true, min: 0) ?? 0)t/s" : String(format: "%.1ft/s", tokensPerSecond)
  }
  var detailText: String {
    let tps = tokensPerSecond.isFinite ? tokensPerSecond : 0
    return (lastOutputTokens > 0 && durationSeconds.isFinite && durationSeconds > 0)
      ? String(format: "%.1f tok/s（%d tok / %.1fs）", tps, lastOutputTokens, durationSeconds) : String(format: "%.1f tok/s", tps)
  }
}

enum LocalTokenSpeedParser {
  private static let nPlanner = Data("PLANNER_RESPONSE".utf8), nCreated = Data("created_at".utf8), nTokenCount = Data("token_count".utf8)
  private static let nOutTok = Data("output_tokens".utf8), nTimestamp = Data("timestamp".utf8), nModel = Data("model".utf8), nAssistant = Data("assistant".utf8)

  private static func buildSample(_ prov: String, out: Int, start: Date, end: Date, minDt: Double, model: String?) -> TokenSpeedSample? {
    let dt = end.timeIntervalSince(start); guard dt.isFinite, dt >= minDt && dt <= 600.0 else { return nil }
    let tps = Double(out) / dt; guard tps.isFinite, tps >= 0.5 && tps <= 600.0 else { return nil }
    return TokenSpeedSample(provider: prov, tokensPerSecond: tps, lastOutputTokens: out, durationSeconds: dt, sampledAt: end, model: model)
  }

  static func parseAntigravityTranscript(_ tailData: Data, fallbackEndAt: Date?) -> TokenSpeedSample? {
    let slices = splitJSONLSlices(tailData); var lastValid = slices.count - 1
    while lastValid >= 0 && !(jsonObj(Data(slices[lastValid]))?["type"] is String) { lastValid -= 1 }
    guard lastValid >= 0 else { return nil }
    for i in stride(from: lastValid, through: 0, by: -1) {
      guard slices[i].range(of: nPlanner) != nil, let obj = jsonObj(Data(slices[i])), (obj["type"] as? String) == "PLANNER_RESPONSE",
            let out = jsonSafeInt(obj["output_tokens"], min: 0), out > 0, let start = (obj["created_at"] as? String).flatMap(QuotaParser.parseDate) else { continue }
      var endAt: Date? = i == lastValid ? fallbackEndAt : nil
      if i < lastValid { for j in (i + 1)...lastValid where slices[j].range(of: nCreated) != nil { if let next = jsonObj(Data(slices[j])), next["type"] is String, let ts = (next["created_at"] as? String).flatMap(QuotaParser.parseDate), ts > start { endAt = ts; break } } }
      if let end = endAt, let s = buildSample("antigravity", out: out, start: start, end: end, minDt: 0.8, model: trimmedNonEmpty(obj["model"])) { return s }
    }
    return nil
  }

  static func parseCodexSession(_ tailData: Data) -> TokenSpeedSample? {
    let slices = splitJSONLSlices(tailData); guard slices.count >= 2 else { return nil }
    for i in stride(from: slices.count - 1, through: 1, by: -1) {
      guard slices[i].range(of: nTokenCount) != nil, slices[i].range(of: nOutTok) != nil, let obj = jsonObj(Data(slices[i])),
            let curTs = (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate), let p = obj["payload"] as? [String: Any], (p["type"] as? String) == "token_count" else { continue }
      let info = p["info"] as? [String: Any]
      guard let out = jsonSafeInt((info?["last_token_usage"] as? [String: Any])?["output_tokens"], min: 0), out > 0 else { continue }
      var model = trimmedNonEmpty(info?["model"]) ?? trimmedNonEmpty(p["model"]), startAt: Date? = nil
      for j in stride(from: i - 1, through: 0, by: -1) {
        let needTs = startAt == nil && slices[j].range(of: nTimestamp) != nil, needM = model == nil && slices[j].range(of: nModel) != nil
        guard needTs || needM, let prev = jsonObj(Data(slices[j])), let pp = prev["payload"] as? [String: Any], pp["type"] is String else { continue }
        if model == nil { model = trimmedNonEmpty((pp["info"] as? [String: Any])?["model"]) ?? trimmedNonEmpty(pp["model"]) }
        if startAt == nil, let pts = (prev["timestamp"] as? String).flatMap(QuotaParser.parseDate), curTs.timeIntervalSince(pts) >= 0.5 { startAt = pts }
        if startAt != nil && model != nil { break }
      }
      if let start = startAt, let s = buildSample("codex", out: out, start: start, end: curTs, minDt: 0.5, model: model) { return s }
    }
    return nil
  }

  static func parseClaudeSession(_ tailData: Data) -> TokenSpeedSample? {
    let slices = splitJSONLSlices(tailData); guard slices.count >= 2 else { return nil }
    func row(_ s: Data.SubSequence) -> (ts: Date, type: String, msgId: String?, out: Int, model: String?)? {
      guard s.range(of: nTimestamp) != nil, let obj = jsonObj(Data(s)), let ts = (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate), let type = obj["type"] as? String else { return nil }
      let msg = obj["message"] as? [String: Any], usage = (msg?["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any])
      return (ts, type, msg?["id"] as? String, jsonSafeInt(usage?["output_tokens"], min: 0) ?? 0, trimmedNonEmpty(msg?["model"]) ?? trimmedNonEmpty(obj["model"]))
    }
    var i = slices.count - 1
    while i >= 1 {
      guard slices[i].range(of: nAssistant) != nil, slices[i].range(of: nOutTok) != nil, let cur = row(slices[i]), cur.type == "assistant" else { i -= 1; continue }
      var startIdx = i, tEnd = cur.ts, maxOut = cur.out, model = cur.model
      if let mid = cur.msgId, !mid.isEmpty {
        var k = i - 1
        while k >= 0 { guard let prev = row(slices[k]) else { k -= 1; continue }; guard prev.type == "assistant" && prev.msgId == mid else { break }; startIdx = k; tEnd = max(tEnd, prev.ts); maxOut = max(maxOut, prev.out); model = model ?? prev.model; k -= 1 }
      }
      i = startIdx - 1; guard maxOut > 0, startIdx > 0 else { continue }
      var startAt: Date? = nil
      for j in stride(from: startIdx - 1, through: 0, by: -1) {
        guard let c = row(slices[j]), (cur.msgId == nil || c.msgId != cur.msgId) else { continue }
        if tEnd.timeIntervalSince(c.ts) >= 0.5 { startAt = c.ts; break }
      }
      if let start = startAt, let s = buildSample("claude", out: maxOut, start: start, end: tEnd, minDt: 0.5, model: model) { return s }
    }
    return nil
  }
}
