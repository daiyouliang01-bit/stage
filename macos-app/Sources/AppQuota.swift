import Foundation

// App 额度卡的纯逻辑：合并本机各 App 直接订阅缓存（Antigravity / Claude / Codex）与 Magpie quotas.json，
// 把 App 对应到服务商、优先当前登录账号、识别已过期重置周期、格式化重置倒计时。
// 只依赖 Foundation，可单测（见 Tests/AppQuotaTests.swift）。数据只读本地文件，绝不调网关或读取凭证密钥。

struct QuotaWindowInfo: Equatable, Identifiable {
  let id: String
  /// 已本地化的周期名：「5 小时」「7 天」「本月」「积分」等
  let label: String
  /// 额度池（Antigravity 的「Gemini」「Claude & GPT」），没有则为 nil
  let pool: String?
  let usedPercent: Double
  /// 服务商给的原文展示（如「375 / 500 积分」），没有则为 nil
  let display: String?
  let resetsAt: Date?
  /// 当数据源未提供明确 resetsAt（如 Claude 本地 plan-usage-history.json）时，用于判断快照是否已跨过整段周期
  let windowDurationSeconds: TimeInterval?

  init(
    id: String,
    label: String,
    pool: String?,
    usedPercent: Double,
    display: String?,
    resetsAt: Date?,
    windowDurationSeconds: TimeInterval? = nil
  ) {
    self.id = id
    self.label = label
    self.pool = pool
    self.usedPercent = usedPercent
    self.display = display
    self.resetsAt = resetsAt
    self.windowDurationSeconds = windowDurationSeconds
  }

  var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }

  /// 该窗口是否已经跨过重置时间（避免把几天/几周前的旧 100% 用量误显示为当前剩余 0%）
  func isExpired(updatedAt: Date?, now: Date = Date()) -> Bool {
    if let resetsAt {
      return resetsAt <= now
    }
    if let dur = windowDurationSeconds, dur > 0, let updatedAt {
      return now.timeIntervalSince(updatedAt) > dur
    }
    return false
  }
}

struct QuotaAccountInfo: Equatable, Identifiable {
  let id: String
  let provider: String
  let name: String
  let user: String
  let plan: String?
  let updatedAt: Date?
  let windows: [QuotaWindowInfo]
  /// 余额原文（如 DeepSeek「¥12.50」、积分「1000 credits」、余额「$20.00」），没有则为 nil
  let balance: String?
  /// 数据来源标识：「Antigravity 实时」「Claude 本地」「Codex 本地」「Magpie」等
  let source: String
  /// 是否为该 App 当前在本机登录的活跃账号
  let isActiveAccount: Bool

  /// 是否有可展示的额度数据（周期/积分窗口或账户余额）
  var hasQuotaData: Bool {
    !windows.isEmpty || (balance?.isEmpty == false)
  }

  init(
    id: String,
    provider: String,
    name: String,
    user: String,
    plan: String?,
    updatedAt: Date?,
    windows: [QuotaWindowInfo],
    balance: String? = nil,
    source: String = "Magpie",
    isActiveAccount: Bool = false
  ) {
    self.id = id
    self.provider = provider
    self.name = name
    self.user = user
    self.plan = plan
    self.updatedAt = updatedAt
    self.windows = windows
    self.balance = balance
    self.source = source
    self.isActiveAccount = isActiveAccount
  }
}

enum QuotaParser {
  /// 解析 quotas.json。逐模型的明细窗口（带 family 字段）和纯文字窗口（text=true）不进卡片，只保留周期/积分窗口。
  static func parse(_ data: Data) -> [QuotaAccountInfo] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
    var out: [QuotaAccountInfo] = []
    for (key, raw) in root {
      guard let entry = raw as? [String: Any], let q = entry["quota"] as? [String: Any] else { continue }
      let provider = (q["provider"] as? String) ?? key
      let name = ((q["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
      let windowsRaw = (q["windows"] as? [[String: Any]]) ?? []
      var windows: [QuotaWindowInfo] = []
      for (idx, w) in windowsRaw.enumerated() {
        if w["family"] != nil || (w["text"] as? Bool) == true { continue }
        let rawName = (w["name"] as? String) ?? "额度"
        let (pool, period) = splitPool(rawName: rawName, explicitPool: w["pool"] as? String)
        let used = number(w["used"]) ?? 0
        windows.append(QuotaWindowInfo(
          id: "\(key)#\(idx)",
          label: localizedPeriod(period),
          pool: pool,
          usedPercent: max(0, min(100, used)),
          display: w["display"] as? String,
          resetsAt: (w["resetsAt"] as? String).flatMap(parseDate)
        ))
      }
      let rawBalance = (q["balance"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      out.append(QuotaAccountInfo(
        id: key,
        provider: provider,
        name: name.isEmpty ? provider : name,
        user: (q["user"] as? String) ?? "",
        plan: q["plan"] as? String,
        updatedAt: (entry["at"] as? String).flatMap(parseDate),
        windows: windows,
        balance: rawBalance?.isEmpty == false ? rawBalance : nil
      ))
    }
    return out.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
  }

  /// 「Claude & GPT · 7 days」→ (pool: "Claude & GPT", period: "7 days")；显式 pool 字段优先。
  static func splitPool(rawName: String, explicitPool: String?) -> (pool: String?, period: String) {
    if let explicitPool, !explicitPool.isEmpty { return (explicitPool, rawName) }
    let parts = rawName.components(separatedBy: " · ")
    if parts.count == 2 { return (parts[0], parts[1]) }
    return (nil, rawName)
  }

  private static let dateLock = NSLock()
  private static let isoFractionalFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  private static let isoStandardFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
  }()
  private static let hoursPeriodRegex = try? NSRegularExpression(pattern: "^(\\d+)\\s*hours?$", options: [.caseInsensitive])
  private static let daysPeriodRegex = try? NSRegularExpression(pattern: "^(\\d+)\\s*days?$", options: [.caseInsensitive])
  private static let microsecondFracRegex = try? NSRegularExpression(pattern: "\\.(\\d{3})\\d+")

  static func localizedPeriod(_ raw: String) -> String {
    let s = raw.trimmingCharacters(in: .whitespaces)
    let lower = s.lowercased()
    let ns = lower as NSString
    let fullRange = NSRange(location: 0, length: ns.length)
    if let m = hoursPeriodRegex?.firstMatch(in: lower, range: fullRange), m.numberOfRanges >= 2 {
      return ns.substring(with: m.range(at: 1)) + " 小时"
    }
    if let m = daysPeriodRegex?.firstMatch(in: lower, range: fullRange), m.numberOfRanges >= 2 {
      return ns.substring(with: m.range(at: 1)) + " 天"
    }
    switch lower {
    case "weekly", "week": return "每周"
    case "month", "monthly": return "本月"
    case "daily", "day": return "每日"
    case "credits": return "积分"
    case "extra credits", "add-on credits": return "附加积分"
    case "total credits": return "积分合计"
    case "daily grant": return "每日赠送"
    default: return s
    }
  }

  private static func number(_ v: Any?) -> Double? {
    if let d = v as? Double { return d }
    if let i = v as? Int { return Double(i) }
    if let n = v as? NSNumber { return n.doubleValue }
    return nil
  }

  static func parseDate(_ s: String) -> Date? {
    dateLock.lock()
    defer { dateLock.unlock() }
    if let d = isoFractionalFormatter.date(from: s) { return d }
    if let d = isoStandardFormatter.date(from: s) { return d }
    // Magpie 的 at 字段是微秒精度（6 位小数），ISO8601DateFormatter 不认，截到毫秒再试
    let ns = s as NSString
    if let m = microsecondFracRegex?.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
      let truncated = ns.replacingCharacters(in: m.range, with: "." + ns.substring(with: m.range(at: 1)))
      return isoFractionalFormatter.date(from: truncated)
    }
    return nil
  }
}

enum QuotaMatcher {
  /// App（按 bundleId / 名称）→ 已知服务商别名表。按顺序匹配；未命中时 `accounts(...)` 还会按服务商名做动态自动匹配。
  private static let rules: [(needles: [String], providers: [String])] = [
    (["codex", "chatgpt", "openai", "gpt"], ["codex"]),
    (["antigravity", "gemini"], ["antigravity", "antigravity-bridge"]),
    (["claude"], ["claude"]),
    (["deepseek"], ["deepseek"]),
    (["trae"], ["trae-cn", "trae"]),
    (["qoder"], ["qoder-cn", "qoder"]),
    (["kiro"], ["kiro"]),
    (["workbuddy", "codebuddy"], ["workbuddy", "workbuddy-ai"]),
    (["cline"], ["clinepass", "cline"]),
    (["opencode"], ["opencode-go", "opencode"]),
    (["autoclaw", "zhipu", "glm"], ["autoclaw-cn", "autoclaw"]),
    (["raccoon", "小浣熊"], ["raccoon"]),
    (["loomy"], ["loomy"]),
    (["cursor"], ["cursor"]),
    (["windsurf"], ["windsurf"]),
    (["copilot"], ["copilot", "github-copilot"]),
    (["doubao", "豆包"], ["doubao"]),
    (["kimi", "moonshot"], ["kimi"]),
    (["minimax"], ["minimax"]),
    (["qwen", "通义"], ["qwen"]),
    (["zcode"], ["zcode"]),
  ]

  static func providers(bundleId: String?, name: String) -> [String] {
    let hay = ((bundleId ?? "") + " " + name).lowercased()
    for rule in rules where rule.needles.contains(where: { hay.contains($0) }) {
      return rule.providers
    }
    return []
  }

  /// 归一化标识符：小写、去掉常见地区/后缀（-cn/-ai/-go/-bridge/-pass/pass）与标点空白，供动态自动匹配未来新增服务商。
  static func normalizedToken(_ raw: String) -> String {
    var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    for suffix in ["-bridge", "-cn", "-ai", "-go", "-pass", "pass", "-desktop", "-mac", "-app"] {
      if s.hasSuffix(suffix) && s.count > suffix.count + 2 {
        s = String(s.dropLast(suffix.count))
      }
    }
    let allowed = s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || ($0.value >= 0x4E00 && $0.value <= 0x9FFF) }
    return String(String.UnicodeScalarView(allowed))
  }

  private static func isSignificantToken(_ tok: String) -> Bool {
    guard !tok.isEmpty else { return false }
    let hasCJK = tok.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
    return hasCJK ? tok.count >= 2 : tok.count >= 4
  }

  /// 该 App 的全部账号（支持：1. 用户手动绑定 boundProvider → 2. 别名表 → 3. 动态服务商名自动匹配）；
  /// 当前登录的活跃账号优先，再按更新时间倒序；保留有周期窗口或余额的账号。
  static func accounts(
    for bundleId: String?,
    name: String,
    in all: [QuotaAccountInfo],
    boundProvider: String? = nil
  ) -> [QuotaAccountInfo] {
    let available = all.filter(\.hasQuotaData)
    let sortRule: (QuotaAccountInfo, QuotaAccountInfo) -> Bool = { a, b in
      if a.isActiveAccount != b.isActiveAccount { return a.isActiveAccount }
      return (a.updatedAt ?? .distantPast) > (b.updatedAt ?? .distantPast)
    }

    if let bound = boundProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !bound.isEmpty {
      let direct = available.filter { $0.provider.caseInsensitiveCompare(bound) == .orderedSame }
      if !direct.isEmpty { return direct.sorted(by: sortRule) }
    }

    let keys = providers(bundleId: bundleId, name: name)
    if !keys.isEmpty {
      let hits = available.filter { keys.contains($0.provider) }
      if !hits.isEmpty { return hits.sorted(by: sortRule) }
    }

    // 动态自动发现：任意新出现在 Magpie quotas.json 的服务商，只要名称/key 与当前 App 匹配即自动展示
    let normName = normalizedToken(name)
    let normBundle = normalizedToken(bundleId ?? "")
    let appHay = normName + " " + normBundle
    guard isSignificantToken(normName) || isSignificantToken(normBundle) else { return [] }

    let dynamic = available.filter { acc in
      let candidates = [normalizedToken(acc.provider), normalizedToken(acc.name)]
      return candidates.contains { tok in
        guard isSignificantToken(tok) else { return false }
        if appHay.contains(tok) { return true }
        if isSignificantToken(normName) && tok.contains(normName) { return true }
        return false
      }
    }
    return dynamic.sorted(by: sortRule)
  }

  /// 为「当前已打开的单个 App」挑选最合适的顶栏额度账号：
  /// - `allowAggregatorFallback == false`：严格仅返回本机直读（含 `quotas.d/*.json`，绝不含 Magpie）。
  /// - `allowAggregatorFallback == true`：无直读时回退到 `mergedAccounts` 的最优活跃账号；
  ///   已有直读但主窗口全过期或 `updatedAt` 落后 `mergedAccounts` 最优账号 > 60s 时，自动升级为更新鲜的那份。
  static func selectRunningAppAccount(
    bundleId: String?,
    name: String,
    boundProvider: String? = nil,
    directAccounts: [QuotaAccountInfo],
    mergedAccounts: [QuotaAccountInfo],
    allowAggregatorFallback: Bool,
    now: Date = Date()
  ) -> QuotaAccountInfo? {
    let pureDirect = directAccounts.filter { $0.source != "Magpie" }
    let directBest = accounts(for: bundleId, name: name, in: pureDirect, boundProvider: boundProvider).first
    guard allowAggregatorFallback else { return directBest }

    let mergedBest = accounts(for: bundleId, name: name, in: mergedAccounts, boundProvider: boundProvider).first
    guard let d = directBest else { return mergedBest }
    guard let m = mergedBest else { return d }
    if d.id == m.id && d.source == m.source { return d }

    let dAllExpired = !d.windows.isEmpty && d.windows.allSatisfy { $0.isExpired(updatedAt: d.updatedAt, now: now) }
    let mHasActive = m.windows.isEmpty
      ? (m.balance?.isEmpty == false)
      : m.windows.contains { !$0.isExpired(updatedAt: m.updatedAt, now: now) }
    let mDate = m.updatedAt ?? .distantPast
    let dDate = d.updatedAt ?? .distantPast
    if (dAllExpired && mHasActive) || (mDate.timeIntervalSince(dDate) > 60) {
      return m
    }
    return d
  }

  /// 汇总全部有额度的服务商代表账号（每个服务商取当前登录或最新一条），供「全部订阅」总览与手动绑定菜单使用。
  static func allProviderSummaries(in all: [QuotaAccountInfo], now: Date = Date()) -> [QuotaAccountInfo] {
    let valid = all.filter(\.hasQuotaData)
    var bestByProvider: [String: QuotaAccountInfo] = [:]
    for acc in valid {
      let pKey = acc.provider.lowercased()
      if let prev = bestByProvider[pKey] {
        let pickNew: Bool = {
          if acc.isActiveAccount != prev.isActiveAccount { return acc.isActiveAccount }
          return (acc.updatedAt ?? .distantPast) > (prev.updatedAt ?? .distantPast)
        }()
        if pickNew { bestByProvider[pKey] = acc }
      } else {
        bestByProvider[pKey] = acc
      }
    }
    return bestByProvider.values.sorted { a, b in
      if a.isActiveAccount != b.isActiveAccount { return a.isActiveAccount }
      let aFresh = !QuotaFormat.isStale(a.updatedAt, now: now)
      let bFresh = !QuotaFormat.isStale(b.updatedAt, now: now)
      if aFresh != bFresh { return aFresh }
      return (a.updatedAt ?? .distantPast) > (b.updatedAt ?? .distantPast)
    }
  }

  /// 紧凑易读的服务商展示名
  static func providerDisplayName(for acc: QuotaAccountInfo) -> String {
    switch acc.provider.lowercased() {
    case "codex": return "GPT / Codex"
    case "antigravity": return "Antigravity"
    case "antigravity-bridge": return "AGY Bridge"
    case "claude": return "Claude"
    case "deepseek": return "DeepSeek"
    case "trae-cn": return "Trae CN"
    case "qoder-cn": return "Qoder CN"
    case "opencode-go": return "OpenCode"
    case "autoclaw-cn": return "AutoClaw"
    case "clinepass": return "ClinePass"
    case "workbuddy": return "WorkBuddy"
    case "workbuddy-ai": return "WorkBuddy AI"
    case "raccoon": return "小浣熊"
    case "kiro": return "Kiro"
    case "loomy": return "Loomy"
    default: return acc.name.isEmpty ? acc.provider : acc.name
    }
  }

  /// 短名称（用于单行折叠总览条）
  static func providerShortName(for acc: QuotaAccountInfo) -> String {
    switch acc.provider.lowercased() {
    case "codex": return "GPT"
    case "antigravity": return "AGY"
    case "antigravity-bridge": return "AGY·B"
    case "claude": return "Claude"
    case "deepseek": return "DS"
    case "trae-cn": return "Trae"
    case "qoder-cn": return "Qoder"
    case "opencode-go": return "OC"
    case "autoclaw-cn": return "Claw"
    case "clinepass": return "Cline"
    case "workbuddy": return "WB"
    case "workbuddy-ai": return "WB·AI"
    case "raccoon": return "小浣熊"
    default: return String(providerDisplayName(for: acc).prefix(6))
    }
  }

  /// 单行核心余量文本（如「95%」「¥12.50」「--」）
  static func headlineMetric(for acc: QuotaAccountInfo, now: Date = Date()) -> String {
    if let liveWin = acc.windows.first(where: { !$0.isExpired(updatedAt: acc.updatedAt, now: now) }) {
      return "\(Int(liveWin.remainingPercent.rounded()))%"
    }
    if let bal = acc.balance, !bal.isEmpty {
      return bal
    }
    return acc.windows.isEmpty ? "--" : "已重置"
  }
}

/// 直接读取本机各 App 写入的只读订阅/额度缓存（绝不读取 token/密钥，不发网络请求）。
enum LocalQuotaParser {
  private static func dbl(_ v: Any?) -> Double? {
    if let d = v as? Double { return d }
    if let i = v as? Int { return Double(i) }
    if let n = v as? NSNumber { return n.doubleValue }
    return nil
  }

  /// Antigravity 当前登录邮箱：优先 account-timeline.json 最后一条 → google_accounts.json.active → accounts.json.activeId
  static func parseAntigravityActiveEmail(
    timelineData: Data?,
    googleAccountsData: Data?,
    accountsData: Data?
  ) -> String? {
    if let timelineData,
       let arr = try? JSONSerialization.jsonObject(with: timelineData) as? [[String: Any]],
       let lastEmail = arr.reversed().compactMap({ ($0["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty }) {
      return lastEmail
    }
    if let googleAccountsData,
       let obj = try? JSONSerialization.jsonObject(with: googleAccountsData) as? [String: Any],
       let active = (obj["active"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
       !active.isEmpty {
      return active
    }
    if let accountsData,
       let obj = try? JSONSerialization.jsonObject(with: accountsData) as? [String: Any],
       let activeId = obj["activeId"] as? String,
       let list = obj["accounts"] as? [[String: Any]],
       let hit = list.first(where: { ($0["id"] as? String) == activeId }),
       let email = (hit["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
       !email.isEmpty {
      return email
    }
    return nil
  }

  /// 从 agy-powertools/accounts.json 提取各账号的订阅套餐名（如 Google AI Pro）
  static func parseAntigravityTiers(accountsData: Data?) -> [String: String] {
    guard let accountsData,
          let obj = try? JSONSerialization.jsonObject(with: accountsData) as? [String: Any],
          let list = obj["accounts"] as? [[String: Any]] else { return [:] }
    var out: [String: String] = [:]
    for item in list {
      guard let email = (item["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !email.isEmpty,
            let tier = item["tier"] as? [String: Any],
            let name = (tier["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !name.isEmpty else { continue }
      out[email] = name
    }
    return out
  }

  /// 解析 agy-powertools/quota-samples.json：按 (email, bucket) 取最新采样。fraction 为剩余比例（0...1）。
  static func parseAntigravitySamples(_ data: Data, tiers: [String: String] = [:]) -> [QuotaAccountInfo] {
    guard let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
    struct BucketSample {
      let emailRaw: String
      let bucket: String
      let sampleAtMs: Double
      let remainingFraction: Double
      let resetTimeMs: Double?
    }
    var latestByKey: [String: BucketSample] = [:]
    for entry in list {
      guard let rawId = entry["id"] as? String, let sep = rawId.range(of: "::") else { continue }
      let email = String(rawId[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
      let bucket = String(rawId[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard !email.isEmpty, !bucket.isEmpty else { continue }
      let checkpoints = (entry["checkpoints"] as? [[String: Any]]) ?? []
      guard let lastCp = checkpoints.last, let frac = dbl(lastCp["fraction"]) else { continue }
      let lastAt = max(dbl(entry["lastAt"]) ?? 0, dbl(lastCp["atMs"]) ?? 0)
      guard lastAt > 0 else { continue }
      let key = "\(email.lowercased())::\(bucket)"
      if let prev = latestByKey[key], prev.sampleAtMs > lastAt { continue }
      latestByKey[key] = BucketSample(
        emailRaw: email,
        bucket: bucket,
        sampleAtMs: lastAt,
        remainingFraction: max(0, min(1, frac)),
        resetTimeMs: dbl(entry["resetTimeMs"])
      )
    }
    var grouped: [String: [BucketSample]] = [:]
    for s in latestByKey.values {
      grouped[s.emailRaw.lowercased(), default: []].append(s)
    }
    let bucketRank: (String) -> Int = { b in
      switch b {
      case "gemini-5h": return 0
      case "gemini-weekly": return 1
      case "3p-5h": return 2
      case "3p-weekly": return 3
      default: return 10
      }
    }
    var out: [QuotaAccountInfo] = []
    for (emailLower, samples) in grouped {
      let ordered = samples.sorted {
        let r0 = bucketRank($0.bucket), r1 = bucketRank($1.bucket)
        return r0 != r1 ? r0 < r1 : $0.bucket < $1.bucket
      }
      let emailDisplay = ordered.first?.emailRaw ?? emailLower
      let newestMs = ordered.map(\.sampleAtMs).max() ?? 0
      let windows: [QuotaWindowInfo] = ordered.map { s in
        let (pool, label, dur) = antigravityBucketMeta(s.bucket)
        let resetsAt = s.resetTimeMs.map { Date(timeIntervalSince1970: $0 / 1000.0) }
        return QuotaWindowInfo(
          id: "agy-live/\(emailLower)#\(s.bucket)",
          label: label,
          pool: pool,
          usedPercent: max(0, min(100, (1.0 - s.remainingFraction) * 100.0)),
          display: nil,
          resetsAt: resetsAt,
          windowDurationSeconds: dur
        )
      }
      out.append(QuotaAccountInfo(
        id: "agy-live/\(emailLower)",
        provider: "antigravity",
        name: "Antigravity",
        user: emailDisplay,
        plan: tiers[emailLower],
        updatedAt: newestMs > 0 ? Date(timeIntervalSince1970: newestMs / 1000.0) : nil,
        windows: windows,
        source: "Antigravity 实时"
      ))
    }
    return out.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
  }

  /// 解析 agy-powertools/accounts.json 内嵌的账号快照（当某账号在 quota-samples.json 中无更新记录时补充）
  static func parseAntigravityAccountsSnapshot(_ data: Data) -> [QuotaAccountInfo] {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = obj["accounts"] as? [[String: Any]] else { return [] }
    var out: [QuotaAccountInfo] = []
    for item in list {
      guard let email = (item["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !email.isEmpty else { continue }
      let tierName = ((item["tier"] as? [String: Any])?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let syncedMs = dbl(item["syncedAtMs"]) ?? 0
      let groups = (item["groups"] as? [[String: Any]]) ?? []
      var windows: [QuotaWindowInfo] = []
      for g in groups {
        let gName = (g["displayName"] as? String) ?? ""
        let pool: String = gName.lowercased().contains("gemini") ? "Gemini"
          : (gName.lowercased().contains("claude") || gName.lowercased().contains("gpt") ? "Claude & GPT" : gName)
        let buckets = (g["buckets"] as? [[String: Any]]) ?? []
        for b in buckets {
          guard let wName = (b["window"] as? String)?.lowercased(),
                let frac = dbl(b["remainingFraction"]) else { continue }
          let (label, dur): (String, TimeInterval?) = wName == "5h" ? ("5 小时", 5 * 3600)
            : (wName == "weekly" ? ("7 天", 7 * 86_400) : (QuotaParser.localizedPeriod(wName), nil))
          let resetsAt = (b["resetTime"] as? String).flatMap(QuotaParser.parseDate)
          windows.append(QuotaWindowInfo(
            id: "agy-acct/\(email.lowercased())#\(pool)#\(wName)",
            label: label,
            pool: pool.isEmpty ? nil : pool,
            usedPercent: max(0, min(100, (1.0 - max(0, min(1, frac))) * 100.0)),
            display: nil,
            resetsAt: resetsAt,
            windowDurationSeconds: dur
          ))
        }
      }
      if !windows.isEmpty {
        out.append(QuotaAccountInfo(
          id: "agy-acct/\(email.lowercased())",
          provider: "antigravity",
          name: "Antigravity",
          user: email,
          plan: tierName?.isEmpty == false ? tierName : nil,
          updatedAt: syncedMs > 0 ? Date(timeIntervalSince1970: syncedMs / 1000.0) : nil,
          windows: windows,
          source: "Antigravity 本地"
        ))
      }
    }
    return out
  }

  private static func antigravityBucketMeta(_ bucket: String) -> (pool: String?, label: String, duration: TimeInterval?) {
    switch bucket {
    case "gemini-5h": return ("Gemini", "5 小时", 5 * 3600)
    case "gemini-weekly": return ("Gemini", "7 天", 7 * 86_400)
    case "3p-5h": return ("Claude & GPT", "5 小时", 5 * 3600)
    case "3p-weekly": return ("Claude & GPT", "7 天", 7 * 86_400)
    default:
      let parts = bucket.split(separator: "-", maxSplits: 1).map(String.init)
      if parts.count == 2 {
        let pool = parts[0] == "3p" ? "Claude & GPT" : parts[0].capitalized
        let label = parts[1] == "5h" ? "5 小时" : (parts[1] == "weekly" ? "7 天" : QuotaParser.localizedPeriod(parts[1]))
        let dur: TimeInterval? = parts[1] == "5h" ? 5 * 3600 : (parts[1] == "weekly" ? 7 * 86_400 : nil)
        return (pool, label, dur)
      }
      return (nil, QuotaParser.localizedPeriod(bucket), nil)
    }
  }

  /// 读取 ~/.claude.json 中的非敏感账号元信息（邮箱与订阅类型）
  static func parseClaudeAccountMeta(_ data: Data) -> (email: String?, plan: String?) {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let oa = obj["oauthAccount"] as? [String: Any] else { return (nil, nil) }
    let email = (oa["emailAddress"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let sub = (oa["subscriptionType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let billing = (oa["billingType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let plan: String? = {
      if let sub, !sub.isEmpty { return sub }
      if billing == "apple_subscription" { return "订阅" }
      return nil
    }()
    return (email?.isEmpty == false ? email : nil, plan)
  }

  /// 解析 Claude Desktop 写入的 plan-usage-history.json（u.fh=5小时已用%、u.sd=7天已用%）
  static func parseClaudeUsageHistory(_ data: Data, email: String?, plan: String?) -> QuotaAccountInfo? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let samples = obj["samples"] as? [[String: Any]],
          let last = samples.last,
          let u = last["u"] as? [String: Any],
          let tMs = dbl(last["t"]), tMs > 0 else { return nil }
    var windows: [QuotaWindowInfo] = []
    if let fh = dbl(u["fh"]) {
      windows.append(QuotaWindowInfo(
        id: "claude-local#5h",
        label: "5 小时",
        pool: nil,
        usedPercent: max(0, min(100, fh)),
        display: nil,
        resetsAt: nil,
        windowDurationSeconds: 5 * 3600
      ))
    }
    if let sd = dbl(u["sd"]) {
      windows.append(QuotaWindowInfo(
        id: "claude-local#7d",
        label: "7 天",
        pool: nil,
        usedPercent: max(0, min(100, sd)),
        display: nil,
        resetsAt: nil,
        windowDurationSeconds: 7 * 86_400
      ))
    }
    guard !windows.isEmpty else { return nil }
    let who = (email?.isEmpty == false ? email! : ((last["org"] as? String).map { String($0.prefix(8)) } ?? "local"))
    return QuotaAccountInfo(
      id: "claude-local/\(who.lowercased())",
      provider: "claude",
      name: "Claude",
      user: who,
      plan: plan,
      updatedAt: Date(timeIntervalSince1970: tMs / 1000.0),
      windows: windows,
      source: "Claude 本地"
    )
  }

  /// 从 Codex 会话 JSONL 尾部提取最新 rate_limits（primary / secondary / plan_type）
  static func parseCodexSessionRateLimits(_ tailData: Data, fallbackUpdatedAt: Date?, user: String = "") -> QuotaAccountInfo? {
    let text = String(decoding: tailData, as: UTF8.self)
    for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
      guard rawLine.contains("rate_limits"),
            let lineData = rawLine.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
            let payload = obj["payload"] as? [String: Any],
            let rl = payload["rate_limits"] as? [String: Any] else { continue }
      var windows: [QuotaWindowInfo] = []
      for (slot, key) in [(0, "primary"), (1, "secondary")] {
        guard let w = rl[key] as? [String: Any], let used = dbl(w["used_percent"]) else { continue }
        let mins = Int(dbl(w["window_minutes"]) ?? 0)
        let label: String = {
          if mins == 300 { return "5 小时" }
          if mins == 10080 { return "7 天" }
          if mins >= 1440 && mins % 1440 == 0 { return "\(mins / 1440) 天" }
          if mins >= 60 && mins % 60 == 0 { return "\(mins / 60) 小时" }
          return slot == 0 ? "5 小时" : "7 天"
        }()
        let resetsAt = dbl(w["resets_at"]).map { Date(timeIntervalSince1970: $0) }
        windows.append(QuotaWindowInfo(
          id: "codex-local#\(key)",
          label: label,
          pool: nil,
          usedPercent: max(0, min(100, used)),
          display: nil,
          resetsAt: resetsAt,
          windowDurationSeconds: mins > 0 ? TimeInterval(mins * 60) : nil
        ))
      }
      guard !windows.isEmpty else { continue }
      let ts = (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate) ?? fallbackUpdatedAt
      let plan = (rl["plan_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      return QuotaAccountInfo(
        id: "codex-local/\(user.isEmpty ? "active" : user.lowercased())",
        provider: "codex",
        name: "Codex",
        user: user,
        plan: plan?.isEmpty == false ? plan : nil,
        updatedAt: ts,
        windows: windows,
        source: "Codex 本地"
      )
    }
    return nil
  }

  private static func parseDropTimestamp(_ v: Any?) -> Date? {
    if let s = v as? String {
      return QuotaParser.parseDate(s)
    }
    if let num = dbl(v), num > 0 {
      return Date(timeIntervalSince1970: num > 10_000_000_000 ? num / 1000.0 : num)
    }
    return nil
  }

  private static func normalizeDropWindowLabel(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    if let m = lower.range(of: "^(\\d+)\\s*h$", options: .regularExpression) {
      let digits = lower[m].components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
      return "\(digits) 小时"
    }
    if let m = lower.range(of: "^(\\d+)\\s*d$", options: .regularExpression) {
      let digits = lower[m].components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
      return "\(digits) 天"
    }
    return QuotaParser.localizedPeriod(trimmed)
  }

  /// 解析开放本地目录 `~/.config/macstage/quotas.d/*.json` 中的自定义额度文件：
  /// 仅读取非敏感余量/周期/速度字段，绝不执行脚本或读取密钥。
  static func parseCustomQuotaDropFile(
    _ data: Data,
    fallbackUpdatedAt: Date?,
    fileName: String
  ) -> (accounts: [QuotaAccountInfo], speeds: [TokenSpeedSample]) {
    guard let root = try? JSONSerialization.jsonObject(with: data) else { return ([], []) }
    let entries: [[String: Any]] = {
      if let arr = root as? [[String: Any]] { return arr }
      if let dict = root as? [String: Any] {
        if let nested = dict["accounts"] as? [[String: Any]] { return nested }
        return [dict]
      }
      return []
    }()
    guard !entries.isEmpty else { return ([], []) }

    let fileStem = (fileName as NSString).deletingPathExtension
      .trimmingCharacters(in: .whitespacesAndNewlines)

    var outAccounts: [QuotaAccountInfo] = []
    var outSpeeds: [TokenSpeedSample] = []

    for (idx, entry) in entries.enumerated() {
      let rawProvider = (entry["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let provider = (rawProvider?.isEmpty == false) ? rawProvider! : fileStem.lowercased()
      guard !provider.isEmpty else { continue }

      let rawName = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let name = (rawName?.isEmpty == false) ? rawName! : provider
      let user = (entry["user"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let rawPlan = (entry["plan"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let plan = (rawPlan?.isEmpty == false) ? rawPlan : nil
      let rawSource = (entry["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let source: String = {
        if let s = rawSource, !s.isEmpty, s.caseInsensitiveCompare("Magpie") != .orderedSame {
          return s
        }
        return "自定义本地"
      }()
      let isActive = (entry["isActive"] as? Bool) ?? (entry["active"] as? Bool) ?? true
      let updatedAt = parseDropTimestamp(entry["updatedAt"] ?? entry["updated_at"]) ?? fallbackUpdatedAt
      let rawBalance = (entry["balance"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let balance = (rawBalance?.isEmpty == false) ? rawBalance : nil

      var windows: [QuotaWindowInfo] = []
      func parseWindow(_ w: [String: Any], slotIdx: Int) -> QuotaWindowInfo? {
        let usedPct: Double
        if let u = dbl(w["usedPercent"] ?? w["used"]) {
          usedPct = max(0, min(100, u))
        } else if let rem = dbl(w["remainingPercent"] ?? w["remaining"]) {
          usedPct = max(0, min(100, 100.0 - max(0, min(100, rem))))
        } else {
          return nil
        }
        let rawLabel = ((w["label"] as? String) ?? (w["name"] as? String) ?? "额度")
        let label = normalizeDropWindowLabel(rawLabel)
        let rawPool = (w["pool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pool = (rawPool?.isEmpty == false) ? rawPool : nil
        let rawDisp = (w["display"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = (rawDisp?.isEmpty == false) ? rawDisp : nil
        let resetsAt = parseDropTimestamp(w["resetsAt"] ?? w["resets_at"])
        let durSec: TimeInterval? = {
          if let sec = dbl(w["windowSeconds"] ?? w["window_seconds"]), sec > 0 { return sec }
          if let mins = dbl(w["windowMinutes"] ?? w["window_minutes"]), mins > 0 { return mins * 60 }
          return nil
        }()
        return QuotaWindowInfo(
          id: "custom-drop/\(provider)/\(idx)#\(slotIdx)",
          label: label,
          pool: pool,
          usedPercent: usedPct,
          display: display,
          resetsAt: resetsAt,
          windowDurationSeconds: durSec
        )
      }

      if let rawWins = entry["windows"] as? [[String: Any]] {
        for (wIdx, w) in rawWins.enumerated() {
          if let parsed = parseWindow(w, slotIdx: wIdx) {
            windows.append(parsed)
          }
        }
      }
      if windows.isEmpty, let shorthand = parseWindow(entry, slotIdx: 0) {
        windows.append(shorthand)
      }

      if !windows.isEmpty || balance != nil {
        let userSlug = user.isEmpty ? fileStem.lowercased() : user.lowercased()
        outAccounts.append(QuotaAccountInfo(
          id: "custom-drop/\(provider)/\(userSlug)#\(idx)",
          provider: provider,
          name: name,
          user: user,
          plan: plan,
          updatedAt: updatedAt,
          windows: windows,
          balance: balance,
          source: source,
          isActiveAccount: isActive
        ))
      }

      if let tps = dbl(entry["tokensPerSecond"] ?? entry["tokPerSec"] ?? entry["tokens_per_second"]),
         tps.isFinite, tps > 0, tps <= 50_000 {
        let outToks = max(0, Int((dbl(entry["lastOutputTokens"] ?? entry["last_output_tokens"]) ?? 0).rounded()))
        let durSec = max(0, dbl(entry["durationSeconds"] ?? entry["duration_seconds"]) ?? 0)
        let rawModel = (entry["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (rawModel?.isEmpty == false) ? rawModel : nil
        outSpeeds.append(TokenSpeedSample(
          provider: provider,
          tokensPerSecond: tps,
          lastOutputTokens: outToks,
          durationSeconds: durSec,
          sampledAt: updatedAt ?? .distantPast,
          model: model
        ))
      }
    }

    return (outAccounts, outSpeeds)
  }
}

enum QuotaMerger {
  /// 合并 App 本地直读额度与 Magpie quotas.json：同 (provider, user) 保留更新时间最新的那份，并继承缺失的套餐名。
  static func merge(
    direct: [QuotaAccountInfo],
    magpie: [QuotaAccountInfo],
    activeUsersByProvider: [String: String] = [:]
  ) -> [QuotaAccountInfo] {
    // 若本地 Codex 会话没有邮箱而 Magpie 恰好只有一个 Codex 账号，自动对齐到同一账号避免重复卡片
    let magpieCodexUsers = Set(magpie.filter { $0.provider == "codex" && !$0.user.isEmpty }.map(\.user))
    let soleCodexUser = magpieCodexUsers.count == 1 ? magpieCodexUsers.first : nil

    let normalizedDirect: [QuotaAccountInfo] = direct.map { acc in
      if acc.provider == "codex", acc.user.isEmpty, let u = soleCodexUser {
        return QuotaAccountInfo(
          id: "codex-local/\(u.lowercased())",
          provider: acc.provider,
          name: acc.name,
          user: u,
          plan: acc.plan,
          updatedAt: acc.updatedAt,
          windows: acc.windows,
          source: acc.source,
          isActiveAccount: acc.isActiveAccount
        )
      }
      return acc
    }

    var bestByKey: [String: QuotaAccountInfo] = [:]
    var planByKey: [String: String] = [:]
    var balanceByKey: [String: String] = [:]

    func considerPlan(_ plan: String?, for key: String) {
      guard let p = plan?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty else { return }
      if let existing = planByKey[key] {
        // 用具体套餐名覆盖泛化标签「订阅」
        if existing == "订阅" && p != "订阅" { planByKey[key] = p }
      } else {
        planByKey[key] = p
      }
    }

    for acc in magpie + normalizedDirect {
      let userKey = acc.user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let key = userKey.isEmpty ? "\(acc.provider.lowercased())|\(acc.id)" : "\(acc.provider.lowercased())|\(userKey)"
      considerPlan(acc.plan, for: key)
      if let b = acc.balance, !b.isEmpty, balanceByKey[key] == nil {
        balanceByKey[key] = b
      }
      if let prev = bestByKey[key] {
        let prevDate = prev.updatedAt ?? .distantPast
        let curDate = acc.updatedAt ?? .distantPast
        let curIsDirect = acc.source != "Magpie"
        let prevIsDirect = prev.source != "Magpie"
        if curDate > prevDate || (curDate == prevDate && curIsDirect && !prevIsDirect) {
          bestByKey[key] = acc
        }
      } else {
        bestByKey[key] = acc
      }
    }

    let activeLower = Dictionary(
      uniqueKeysWithValues: activeUsersByProvider.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    )

    return bestByKey.map { key, acc in
      let chosenPlan: String? = {
        if let p = acc.plan, !p.isEmpty, p != "订阅" { return p }
        return planByKey[key] ?? acc.plan
      }()
      let chosenBalance = (acc.balance?.isEmpty == false) ? acc.balance : balanceByKey[key]
      let activeUser = activeLower[acc.provider.lowercased()]
      let isActive: Bool = {
        if let activeUser, !activeUser.isEmpty {
          return acc.user.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == activeUser
        }
        return acc.isActiveAccount
      }()
      return QuotaAccountInfo(
        id: acc.id,
        provider: acc.provider,
        name: acc.name,
        user: acc.user,
        plan: chosenPlan,
        updatedAt: acc.updatedAt,
        windows: acc.windows,
        balance: chosenBalance,
        source: acc.source,
        isActiveAccount: isActive
      )
    }
    .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
  }
}

enum QuotaFormat {
  /// 「2 小时 13 分后重置」「3 天 4 小时后重置」「即将重置」；已过期返回「已重置」
  static func resetText(_ date: Date?, now: Date = Date()) -> String? {
    guard let date else { return nil }
    let secs = Int(date.timeIntervalSince(now))
    if secs <= 0 { return "已重置" }
    if secs < 60 { return "即将重置" }
    let d = secs / 86_400, h = (secs % 86_400) / 3600, m = (secs % 3600) / 60
    if d > 0 { return h > 0 ? "\(d) 天 \(h) 小时后重置" : "\(d) 天后重置" }
    if h > 0 { return m > 0 ? "\(h) 小时 \(m) 分后重置" : "\(h) 小时后重置" }
    return "\(m) 分后重置"
  }

  /// 「刚刚更新」「6 分钟前」「3 小时前」「2 天前」
  static func ageText(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "更新时间未知" }
    let secs = max(0, Int(now.timeIntervalSince(date)))
    if secs < 60 { return "刚刚更新" }
    if secs < 3600 { return "\(secs / 60) 分钟前" }
    if secs < 86_400 { return "\(secs / 3600) 小时前" }
    return "\(secs / 86_400) 天前"
  }

  /// 数据超过 6 小时视为过旧（Magpie 没在刷新这个账号）
  static func isStale(_ date: Date?, now: Date = Date()) -> Bool {
    guard let date else { return true }
    return now.timeIntervalSince(date) > 6 * 3600
  }

  /// 圆环下的短倒计时：「2h13m」「3d4h」「45m」；已过期或无重置时间返回 nil
  static func shortReset(_ date: Date?, now: Date = Date()) -> String? {
    guard let date else { return nil }
    let secs = Int(date.timeIntervalSince(now))
    guard secs > 0 else { return nil }
    let d = secs / 86_400, h = (secs % 86_400) / 3600, m = max(1, (secs % 3600) / 60)
    if d > 0 { return h > 0 ? "\(d)d\(h)h" : "\(d)d" }
    if h > 0 { return "\(h)h\(m)m" }
    return "\(m)m"
  }

  /// 圆环下的短周期名：「5 小时」→5h、「7 天」→7d、「本月」→月；有额度池时加池名首字母（G·5h）
  static func shortLabel(_ w: QuotaWindowInfo) -> String {
    var base = w.label
    if base.hasSuffix(" 小时") {
      let digits = base.dropLast(3)
      if !digits.isEmpty && digits.allSatisfy(\.isNumber) {
        base = "\(digits)h"
      }
    } else if base.hasSuffix(" 天") {
      let digits = base.dropLast(2)
      if !digits.isEmpty && digits.allSatisfy(\.isNumber) {
        base = "\(digits)d"
      }
    } else {
      let map = ["每周": "周", "本月": "月", "每日": "日", "积分合计": "合计", "附加积分": "附加", "每日赠送": "赠送"]
      base = map[base] ?? String(base.prefix(4))
    }
    guard let pool = w.pool, !pool.isEmpty else { return base }
    return "\(poolAbbrev(pool))·\(base)"
  }

  /// 额度池缩写：每个词取首字符（数字保留），Gemini→G、Gemini 4 Argon→G4A、Claude & GPT→CG
  static func poolAbbrev(_ pool: String) -> String {
    let words = pool.split(whereSeparator: { $0 == " " || $0 == "&" || $0 == "/" }).filter { !$0.isEmpty }
    return words.compactMap { $0.first.map { String($0).uppercased() } }.joined()
  }

  /// 头部用的短更新时间：「刚刚」「6分」「3时」「20天」
  static func ageShort(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "未知" }
    let secs = max(0, Int(now.timeIntervalSince(date)))
    if secs < 60 { return "刚刚" }
    if secs < 3600 { return "\(secs / 60)分" }
    if secs < 86_400 { return "\(secs / 3600)时" }
    return "\(secs / 86_400)天"
  }

  /// 模型名缩写：去掉服务商前缀和路径，claude-opus-5-5-medium → opus-5-5-medium
  static func shortModel(_ model: String) -> String {
    var m = model.split(separator: "/").last.map(String.init) ?? model
    for prefix in ["claude-", "anthropic-"] where m.lowercased().hasPrefix(prefix) {
      m = String(m.dropFirst(prefix.count))
    }
    return m
  }

  /// 邮箱只露前 3 位：alice1234@example.com → ali***@example.com
  static func maskedUser(_ user: String) -> String {
    guard let at = user.firstIndex(of: "@") else { return user }
    let local = user[..<at]
    return String(local.prefix(3)) + "***" + user[at...]
  }
}

enum QuotaBarLayoutMode: String, Codable, CaseIterable {
  case twoByTwo
  case singleRow

  var title: String {
    switch self {
    case .twoByTwo: return "2×2"
    case .singleRow: return "单排"
    }
  }
}

enum QuotaHealthLevel: Equatable {
  case high
  case medium
  case low
  case critical
  case expired

  static func from(remainingPercent: Double, isExpired: Bool) -> QuotaHealthLevel {
    if isExpired { return .expired }
    if remainingPercent >= 60 { return .high }
    if remainingPercent >= 30 { return .medium }
    if remainingPercent >= 15 { return .low }
    return .critical
  }
}

enum TokenSpeedLevel: Equatable {
  case fast
  case normal
  case slow
  case sluggish

  static func from(tokensPerSecond: Double) -> TokenSpeedLevel {
    if tokensPerSecond >= 70 { return .fast }
    if tokensPerSecond >= 35 { return .normal }
    if tokensPerSecond >= 15 { return .slow }
    return .sluggish
  }
}

struct TokenSpeedSample: Equatable {
  let provider: String
  let tokensPerSecond: Double
  let lastOutputTokens: Int
  let durationSeconds: Double
  let sampledAt: Date
  let model: String?

  func isLive(now: Date = Date()) -> Bool {
    now.timeIntervalSince(sampledAt) <= 180
  }

  var compactText: String {
    if tokensPerSecond >= 10 {
      return "\(Int(tokensPerSecond.rounded()))t/s"
    }
    return String(format: "%.1ft/s", tokensPerSecond)
  }

  var detailText: String {
    if lastOutputTokens > 0 && durationSeconds > 0 {
      return String(format: "%.1f tok/s（%d tok / %.1fs）", tokensPerSecond, lastOutputTokens, durationSeconds)
    }
    return String(format: "%.1f tok/s", tokensPerSecond)
  }
}

/// 从本机只读会话日志文件尾部解析真实最近一轮输出 Token 速度（不读密钥、不联网）。
enum LocalTokenSpeedParser {
  private static func dbl(_ v: Any?) -> Double? {
    if let d = v as? Double { return d }
    if let i = v as? Int { return Double(i) }
    if let n = v as? NSNumber { return n.doubleValue }
    return nil
  }

  private static func intVal(_ v: Any?) -> Int? {
    if let i = v as? Int { return i }
    if let d = v as? Double { return Int(d.rounded()) }
    if let n = v as? NSNumber { return n.intValue }
    return nil
  }

  /// Antigravity `transcript.jsonl`：`PLANNER_RESPONSE.created_at` 为该轮开始时间，其后紧邻条目的 `created_at`（或文件 mtime）为结束时间。
  static func parseAntigravityTranscript(_ tailData: Data, fallbackEndAt: Date?) -> TokenSpeedSample? {
    struct Row {
      let type: String
      let createdAt: Date?
      let outputTokens: Int
      let model: String?
    }
    let text = String(decoding: tailData, as: UTF8.self)
    var rows: [Row] = []
    for rawLine in text.split(whereSeparator: \.isNewline) {
      guard let data = rawLine.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = obj["type"] as? String else { continue }
      let ts = (obj["created_at"] as? String).flatMap(QuotaParser.parseDate)
      let outTok = intVal(obj["output_tokens"]) ?? 0
      let model = (obj["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      rows.append(Row(type: type, createdAt: ts, outputTokens: outTok, model: model))
    }
    guard !rows.isEmpty else { return nil }
    for i in stride(from: rows.count - 1, through: 0, by: -1) {
      let cur = rows[i]
      guard cur.type == "PLANNER_RESPONSE", cur.outputTokens > 0, let start = cur.createdAt else { continue }
      var endAt: Date? = nil
      for j in (i + 1)..<rows.count {
        if let ts = rows[j].createdAt, ts > start {
          endAt = ts
          break
        }
      }
      if endAt == nil && i == rows.count - 1 {
        endAt = fallbackEndAt
      }
      guard let end = endAt else { continue }
      let dt = end.timeIntervalSince(start)
      guard dt >= 0.8 && dt <= 600.0 else { continue }
      let tps = Double(cur.outputTokens) / dt
      guard tps >= 0.5 && tps <= 600.0 else { continue }
      return TokenSpeedSample(
        provider: "antigravity",
        tokensPerSecond: tps,
        lastOutputTokens: cur.outputTokens,
        durationSeconds: dt,
        sampledAt: end,
        model: cur.model?.isEmpty == false ? cur.model : nil
      )
    }
    return nil
  }

  /// Codex 会话 JSONL：`payload.type == "token_count"` 中含 `last_token_usage.output_tokens`，取前面最近早于它的事件算耗时。
  static func parseCodexSession(_ tailData: Data) -> TokenSpeedSample? {
    struct Row {
      let ts: Date
      let payloadType: String
      let outputTokens: Int
      let model: String?
    }
    let text = String(decoding: tailData, as: UTF8.self)
    var rows: [Row] = []
    var latestModel: String? = nil
    for rawLine in text.split(whereSeparator: \.isNewline) {
      guard let data = rawLine.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let ts = (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate),
            let payload = obj["payload"] as? [String: Any],
            let pType = payload["type"] as? String else { continue }
      let info = payload["info"] as? [String: Any]
      if let m = (info?["model"] as? String) ?? (payload["model"] as? String), !m.isEmpty {
        latestModel = m
      }
      let lastUsage = info?["last_token_usage"] as? [String: Any]
      let outTok = (pType == "token_count") ? (intVal(lastUsage?["output_tokens"]) ?? 0) : 0
      rows.append(Row(ts: ts, payloadType: pType, outputTokens: outTok, model: latestModel))
    }
    guard rows.count >= 2 else { return nil }
    for i in stride(from: rows.count - 1, through: 1, by: -1) {
      let cur = rows[i]
      guard cur.payloadType == "token_count", cur.outputTokens > 0 else { continue }
      var startAt: Date? = nil
      for j in stride(from: i - 1, through: 0, by: -1) {
        let gap = cur.ts.timeIntervalSince(rows[j].ts)
        if gap >= 0.5 {
          startAt = rows[j].ts
          break
        }
      }
      guard let start = startAt else { continue }
      let dt = cur.ts.timeIntervalSince(start)
      guard dt >= 0.5 && dt <= 600.0 else { continue }
      let tps = Double(cur.outputTokens) / dt
      guard tps >= 0.5 && tps <= 600.0 else { continue }
      return TokenSpeedSample(
        provider: "codex",
        tokensPerSecond: tps,
        lastOutputTokens: cur.outputTokens,
        durationSeconds: dt,
        sampledAt: cur.ts,
        model: cur.model
      )
    }
    return nil
  }

  /// Claude 会话 JSONL：按相同 `message.id` 去重合并流式块取最大 `output_tokens` 与最晚时间戳，对比前一条事件耗时。
  static func parseClaudeSession(_ tailData: Data) -> TokenSpeedSample? {
    struct RawRow {
      let ts: Date
      let type: String
      let msgId: String?
      let outputTokens: Int
      let model: String?
    }
    struct MergedTurn {
      let startIdx: Int
      let type: String
      let msgId: String?
      let tEnd: Date
      let outputTokens: Int
      let model: String?
    }
    let text = String(decoding: tailData, as: UTF8.self)
    var rawRows: [RawRow] = []
    for rawLine in text.split(whereSeparator: \.isNewline) {
      guard let data = rawLine.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let ts = (obj["timestamp"] as? String).flatMap(QuotaParser.parseDate),
            let type = obj["type"] as? String else { continue }
      let msg = obj["message"] as? [String: Any]
      let msgId = msg?["id"] as? String
      let usage = (msg?["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any])
      let outTok = intVal(usage?["output_tokens"]) ?? 0
      let model = (msg?["model"] as? String) ?? (obj["model"] as? String)
      rawRows.append(RawRow(ts: ts, type: type, msgId: msgId, outputTokens: outTok, model: model))
    }
    guard rawRows.count >= 2 else { return nil }

    var merged: [MergedTurn] = []
    for (idx, r) in rawRows.enumerated() {
      if let last = merged.last,
         let mid = r.msgId, !mid.isEmpty, last.msgId == mid, r.type == "assistant", last.type == "assistant" {
        merged[merged.count - 1] = MergedTurn(
          startIdx: last.startIdx,
          type: last.type,
          msgId: mid,
          tEnd: max(last.tEnd, r.ts),
          outputTokens: max(last.outputTokens, r.outputTokens),
          model: r.model ?? last.model
        )
      } else {
        merged.append(MergedTurn(
          startIdx: idx,
          type: r.type,
          msgId: r.msgId,
          tEnd: r.ts,
          outputTokens: r.outputTokens,
          model: r.model
        ))
      }
    }

    for turn in merged.reversed() {
      guard turn.type == "assistant", turn.outputTokens > 0 else { continue }
      var startAt: Date? = nil
      if turn.startIdx > 0 {
        for j in stride(from: turn.startIdx - 1, through: 0, by: -1) {
          let candidate = rawRows[j]
          if let mid = turn.msgId, candidate.msgId == mid { continue }
          if turn.tEnd.timeIntervalSince(candidate.ts) >= 0.5 {
            startAt = candidate.ts
            break
          }
        }
      }
      guard let start = startAt else { continue }
      let dt = turn.tEnd.timeIntervalSince(start)
      guard dt >= 0.5 && dt <= 600.0 else { continue }
      let tps = Double(turn.outputTokens) / dt
      guard tps >= 0.5 && tps <= 600.0 else { continue }
      return TokenSpeedSample(
        provider: "claude",
        tokensPerSecond: tps,
        lastOutputTokens: turn.outputTokens,
        durationSeconds: dt,
        sampledAt: turn.tEnd,
        model: turn.model
      )
    }
    return nil
  }
}
