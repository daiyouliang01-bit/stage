import Foundation

enum AppQuotaTests {
  static func run() {
    let json = """
    {
      "codex/a@b.com": {"at": "2026-12-06T06:31:10.123456+08:00",
        "quota": {"provider": "codex", "name": "Codex", "user": "alice1234@example.com", "plan": "plus",
          "windows": [{"name": "5 hours", "used": 12.5, "resetsAt": "2026-12-06T02:00:00Z"},
                      {"name": "7 days", "used": 7, "resetsAt": "2026-12-10T00:00:00Z"}]}},
      "antigravity/x": {"at": "2026-11-15T21:39:19.399032+08:00",
        "quota": {"provider": "antigravity", "name": "Antigravity", "user": "x@y.com",
          "windows": [{"name": "Gemini 3 Flash", "used": 0, "family": "Gemini", "pool": "Gemini"},
                      {"name": "7 days", "used": 5.7, "pool": "Gemini"},
                      {"name": "5 hours", "used": 0, "pool": "Claude & GPT"}]}},
      "bridge/k": {"at": "2026-11-14T23:16:28+08:00",
        "quota": {"provider": "antigravity-bridge", "windows": [{"name": "Claude & GPT · 7 days", "used": 44.6}]}},
      "empty/z": {"at": "2026-11-01T00:00:00Z", "quota": {"provider": "deepseek", "windows": []}}
    }
    """
    let accounts = QuotaParser.parse(Data(json.utf8))

    test("解析：按更新时间倒序，过滤逐模型明细") {
      check(accounts.count == 4, "4 个账号")
      check(accounts.first?.provider == "codex", "最新的 codex 在前")
      let ag = accounts.first { $0.provider == "antigravity" }
      check(ag?.windows.count == 2, "去掉 family 明细后剩 2 个窗口")
      check(ag?.windows.first?.pool == "Gemini" && ag?.windows.first?.label == "7 天", "显式 pool + 本地化周期")
      let br = accounts.first { $0.provider == "antigravity-bridge" }
      check(br?.windows.first?.pool == "Claude & GPT", "名称里的「池 · 周期」拆分")
      check(br?.windows.first?.label == "7 天", "拆分后周期本地化")
      check(accounts.first?.updatedAt != nil, "微秒精度时间可解析")
      check(accounts.first?.windows.first?.remainingPercent == 87.5, "剩余百分比")
    }

    test("App → 服务商匹配") {
      check(QuotaMatcher.providers(bundleId: "com.openai.codex", name: "Codex") == ["codex"], "codex")
      check(QuotaMatcher.providers(bundleId: "com.google.antigravity", name: "Antigravity").first == "antigravity", "antigravity 优先于 claude 规则")
      check(QuotaMatcher.providers(bundleId: "com.anthropic.claudefordesktop", name: "Claude") == ["claude"], "claude")
      check(QuotaMatcher.providers(bundleId: "com.tencent.xinWeChat", name: "微信").isEmpty, "微信没有额度")
      let ag = QuotaMatcher.accounts(for: nil, name: "Antigravity", in: accounts)
      check(ag.count == 2 && ag.first?.provider == "antigravity", "antigravity 两个来源、按时间排序")
      check(QuotaMatcher.accounts(for: nil, name: "DeepSeek", in: accounts).isEmpty, "无窗口账号不显示")
    }

    test("周期名本地化") {
      check(QuotaParser.localizedPeriod("5 hours") == "5 小时", "5 hours")
      check(QuotaParser.localizedPeriod("1 day") == "1 天", "1 day")
      check(QuotaParser.localizedPeriod("Weekly") == "每周", "weekly")
      check(QuotaParser.localizedPeriod("Month") == "本月", "month")
      check(QuotaParser.localizedPeriod("本轮消耗") == "本轮消耗", "中文原样")
    }

    test("倒计时与更新时间文案") {
      let now = Date(timeIntervalSince1970: 1_000_000)
      check(QuotaFormat.resetText(now.addingTimeInterval(2 * 3600 + 13 * 60 + 5), now: now) == "2 小时 13 分后重置", "小时+分")
      check(QuotaFormat.resetText(now.addingTimeInterval(3 * 86_400 + 4 * 3600), now: now) == "3 天 4 小时后重置", "天+小时")
      check(QuotaFormat.resetText(now.addingTimeInterval(-5), now: now) == "已重置", "过期")
      check(QuotaFormat.resetText(nil, now: now) == nil, "无重置时间")
      check(QuotaFormat.ageText(now.addingTimeInterval(-400), now: now) == "6 分钟前", "分钟前")
      check(QuotaFormat.isStale(now.addingTimeInterval(-7 * 3600), now: now), "7 小时前算过旧")
      check(!QuotaFormat.isStale(now.addingTimeInterval(-600), now: now), "10 分钟前不算过旧")
      check(QuotaFormat.maskedUser("alice1234@example.com") == "ali***@example.com", "邮箱打码")
      check(QuotaFormat.maskedUser("186****1688") == "186****1688", "非邮箱原样")
      check(QuotaFormat.shortReset(now.addingTimeInterval(2 * 3600 + 13 * 60), now: now) == "2h13m", "短倒计时 小时")
      check(QuotaFormat.shortReset(now.addingTimeInterval(3 * 86_400 + 4 * 3600), now: now) == "3d4h", "短倒计时 天")
      check(QuotaFormat.shortReset(now.addingTimeInterval(-1), now: now) == nil, "过期不显示")
    }

    test("圆环短标签") {
      let w = { (label: String, pool: String?) in QuotaWindowInfo(id: "x", label: label, pool: pool, usedPercent: 0, display: nil, resetsAt: nil) }
      check(QuotaFormat.shortLabel(w("5 小时", nil)) == "5h", "5h")
      check(QuotaFormat.shortLabel(w("7 天", nil)) == "7d", "7d")
      check(QuotaFormat.shortLabel(w("本月", nil)) == "月", "月")
      check(QuotaFormat.shortLabel(w("5 小时", "Gemini")) == "G·5h", "带池名")
      check(QuotaFormat.shortLabel(w("7 天", "Claude & GPT")) == "CG·7d", "带池名 2")
      check(QuotaFormat.shortLabel(w("7 天", "Gemini 4 Argon")) == "G4A·7d", "池名不撞")
      check(QuotaFormat.ageShort(Date().addingTimeInterval(-20 * 86_400 - 5)) == "20天", "短更新时间")
      check(QuotaFormat.shortModel("claude-opus-5-5-medium") == "opus-5-5-medium", "模型缩写")
      check(QuotaFormat.shortModel("openai/gpt-5.5") == "gpt-5.5", "模型去路径")
    }

    test("过期周期判断：resetsAt 与 windowDurationSeconds") {
      let now = Date(timeIntervalSince1970: 2_000_000)
      let expiredByReset = QuotaWindowInfo(id: "1", label: "5 小时", pool: nil, usedPercent: 100, display: nil, resetsAt: now.addingTimeInterval(-10))
      let activeByReset = QuotaWindowInfo(id: "2", label: "5 小时", pool: nil, usedPercent: 40, display: nil, resetsAt: now.addingTimeInterval(600))
      let expiredByDur = QuotaWindowInfo(id: "3", label: "5 小时", pool: nil, usedPercent: 34, display: nil, resetsAt: nil, windowDurationSeconds: 5 * 3600)
      check(expiredByReset.isExpired(updatedAt: now.addingTimeInterval(-1000), now: now), "已过 resetsAt")
      check(!activeByReset.isExpired(updatedAt: now.addingTimeInterval(-60), now: now), "未过 resetsAt")
      check(expiredByDur.isExpired(updatedAt: now.addingTimeInterval(-6 * 3600), now: now), "无 resetsAt 且超出 5h 窗口")
      check(!expiredByDur.isExpired(updatedAt: now.addingTimeInterval(-2 * 3600), now: now), "无 resetsAt 但在 5h 窗口内")
    }

    test("本地直读解析：Antigravity 实时采样 + Claude 历史 + Codex rate_limits + 合并优先当前账号") {
      let timeline = Data("""
      [{"email":"old@example.com","sinceMs":1000},{"email":"active@example.com","sinceMs":2000}]
      """.utf8)
      let activeEmail = LocalQuotaParser.parseAntigravityActiveEmail(timelineData: timeline, googleAccountsData: nil, accountsData: nil)
      check(activeEmail == "active@example.com", "timeline 最后一条优先")

      let samples = Data("""
      [
        {"id":"active@example.com::gemini-5h","resetTimeMs":1796587711000,"lastAt":1796573000000,"checkpoints":[{"atMs":1796573000000,"fraction":0.5}]},
        {"id":"active@example.com::gemini-5h","resetTimeMs":1796587711000,"lastAt":1796573229000,"checkpoints":[{"atMs":1796573229000,"fraction":0.96}]},
        {"id":"active@example.com::3p-weekly","resetTimeMs":1797072780000,"lastAt":1796573229000,"checkpoints":[{"atMs":1796573229000,"fraction":0.0}]},
        {"id":"gemini-5h","resetTimeMs":1796587711000,"lastAt":1796573999000,"checkpoints":[{"atMs":1796573999000,"fraction":0.1}]}
      ]
      """.utf8)
      let agy = LocalQuotaParser.parseAntigravitySamples(samples, tiers: ["active@example.com": "Google AI Pro"])
      check(agy.count == 1, "忽略无邮箱前缀的旧采样")
      check(agy.first?.plan == "Google AI Pro" && agy.first?.source == "Antigravity 实时", "套餐与来源")
      check(Int((agy.first?.windows.first?.remainingPercent ?? 0).rounded()) == 96, "取最新采样 fraction=0.96")
      check(agy.first?.windows.last?.pool == "Claude & GPT" && agy.first?.windows.last?.remainingPercent == 0, "3p-weekly")

      let claudeHist = Data("""
      {"version":2,"samples":[{"t":1796400000000,"org":"abc","u":{"fh":10,"sd":20}},{"t":1796416940000,"org":"abc","u":{"fh":34,"sd":30}}]}
      """.utf8)
      let claudeMeta = LocalQuotaParser.parseClaudeAccountMeta(Data("""
      {"oauthAccount":{"emailAddress":"me@example.com","billingType":"apple_subscription"}}
      """.utf8))
      let cl = LocalQuotaParser.parseClaudeUsageHistory(claudeHist, email: claudeMeta.email, plan: claudeMeta.plan)
      check(cl?.user == "me@example.com" && cl?.windows.count == 2 && cl?.windows.first?.remainingPercent == 66, "Claude 本地 5h=66%")

      let codexTail = Data("""
      {"timestamp":"2026-12-07T00:05:00Z","payload":{"rate_limits":{"plan_type":"plus","primary":{"used_percent":12,"window_minutes":300,"resets_at":1796590000},"secondary":{"used_percent":8,"window_minutes":10080,"resets_at":1796900000}}}}
      """.utf8)
      let cx = LocalQuotaParser.parseCodexSessionRateLimits(codexTail, fallbackUpdatedAt: nil)
      check(cx?.plan == "plus" && cx?.windows.first?.remainingPercent == 88 && cx?.windows.last?.label == "7 天", "Codex 本地")

      let oldMagpie = [
        QuotaAccountInfo(id: "m1", provider: "antigravity", name: "Antigravity", user: "other@example.com", plan: "Google AI Pro", updatedAt: Date(timeIntervalSince1970: 1_900_000_000), windows: [QuotaWindowInfo(id: "w", label: "5 小时", pool: "Gemini", usedPercent: 0, display: nil, resetsAt: nil)]),
        QuotaAccountInfo(id: "m2", provider: "claude", name: "Claude", user: "me@example.com", plan: "pro", updatedAt: Date(timeIntervalSince1970: 1_700_000_000), windows: [QuotaWindowInfo(id: "w2", label: "5 小时", pool: nil, usedPercent: 100, display: nil, resetsAt: nil)]),
        QuotaAccountInfo(id: "m3", provider: "codex", name: "Codex", user: "me@example.com", plan: "plus", updatedAt: Date(timeIntervalSince1970: 1_700_000_000), windows: [QuotaWindowInfo(id: "w3", label: "5 小时", pool: nil, usedPercent: 50, display: nil, resetsAt: nil)]),
      ]
      let merged = QuotaMerger.merge(direct: agy + [cl, cx].compactMap { $0 }, magpie: oldMagpie, activeUsersByProvider: ["antigravity": "active@example.com", "claude": "me@example.com"])
      let matchedAgy = QuotaMatcher.accounts(for: nil, name: "Antigravity", in: merged)
      check(matchedAgy.first?.user == "active@example.com" && matchedAgy.first?.isActiveAccount == true, "活跃账号排第一即使旧账号时间更新")
      let matchedClaude = QuotaMatcher.accounts(for: nil, name: "Claude", in: merged)
      check(matchedClaude.count == 1 && matchedClaude.first?.source == "Claude 本地" && matchedClaude.first?.plan == "pro", "同账号去重取最新并继承具体套餐名")
      let matchedCodex = QuotaMatcher.accounts(for: nil, name: "Codex", in: merged)
      check(matchedCodex.count == 1 && matchedCodex.first?.user == "me@example.com" && matchedCodex.first?.source == "Codex 本地", "Codex 单账号自动对齐去重")
    }

    test("通用订阅额度：余额解析、ChatGPT→codex、动态发现、手动绑定与总览") {
      let extraJson = """
      {
        "deepseek/me": {"at": "2026-12-06T08:00:00+08:00",
          "quota": {"provider": "deepseek", "name": "DeepSeek", "balance": "¥12.50", "windows": []}},
        "windsurf/me": {"at": "2026-12-07T07:50:00+08:00",
          "quota": {"provider": "windsurf-cn", "name": "Windsurf", "plan": "pro",
            "windows": [{"name": "Month", "used": 25}]}},
        "codex/me": {"at": "2026-12-07T08:00:00+08:00",
          "quota": {"provider": "codex", "name": "Codex", "user": "gpt@example.com", "plan": "plus",
            "windows": [{"name": "5 hours", "used": 10}, {"name": "7 days", "used": 20}]}},
        "claude/me": {"at": "2026-12-05T04:00:00+08:00",
          "quota": {"provider": "claude", "name": "Claude", "user": "cl@example.com", "plan": "pro",
            "windows": [{"name": "7 days", "used": 30}]}}
      }
      """
      let extra = QuotaParser.parse(Data(extraJson.utf8))
      let ds = QuotaMatcher.accounts(for: "com.deepseek.dsh", name: "DeepSeek Harness", in: extra)
      check(ds.count == 1 && ds.first?.hasQuotaData == true && ds.first?.balance == "¥12.50", "DeepSeek 仅余额也可展示")
      check(QuotaMatcher.headlineMetric(for: ds[0]) == "¥12.50", "余额型主指标")

      let gpt = QuotaMatcher.accounts(for: "com.openai.chat", name: "ChatGPT", in: extra)
      check(gpt.count == 1 && gpt.first?.provider == "codex", "ChatGPT 自动映射到 codex")

      let ws = QuotaMatcher.accounts(for: "com.codeium.windsurf", name: "Windsurf", in: extra)
      check(ws.count == 1 && ws.first?.provider == "windsurf-cn", "未知后缀服务商动态自动匹配")

      let boundTerm = QuotaMatcher.accounts(for: "com.apple.Terminal", name: "终端", in: extra, boundProvider: "claude")
      check(boundTerm.count == 1 && boundTerm.first?.provider == "claude", "手动绑定覆盖任意 App")

      let summaries = QuotaMatcher.allProviderSummaries(in: extra)
      check(summaries.count == 4, "全部订阅按服务商去重汇总 \(summaries.count)")
      check(QuotaMatcher.headlineMetric(for: gpt[0], now: gpt[0].updatedAt ?? Date()) == "90%", "百分比型主指标")
    }

    test("LocalTokenSpeedParser 与额度/速度分色档位边界") {
      // 1) Antigravity：PLANNER_RESPONSE.created_at 为开始时间，下一条 GENERIC.created_at 为结束时间；过滤 dt<0.8s 异常尖峰
      let agyLog = """
      {"type":"PLANNER_RESPONSE","created_at":"2026-12-07T12:40:00Z","output_tokens":1000,"model":"gemini-4-neon-xhigh"}
      {"type":"GENERIC","created_at":"2026-12-07T12:40:20Z"}
      {"type":"PLANNER_RESPONSE","created_at":"2026-12-07T12:41:00.000Z","output_tokens":300,"model":"gemini-4-neon-xhigh"}
      {"type":"GENERIC","created_at":"2026-12-07T12:41:00.200Z"}
      """
      let agySpd = LocalTokenSpeedParser.parseAntigravityTranscript(Data(agyLog.utf8), fallbackEndAt: nil)
      check(agySpd != nil && agySpd?.provider == "antigravity", "Antigravity 解析成功")
      check(abs((agySpd?.tokensPerSecond ?? 0) - 50.0) < 0.01 && agySpd?.lastOutputTokens == 1000, "Antigravity 跳过异常尖峰取真实 50 tok/s：\(String(describing: agySpd))")

      // 末尾为 PLANNER_RESPONSE 时回退 fallbackEndAt
      let agyTailOnly = """
      {"type":"PLANNER_RESPONSE","created_at":"2026-12-07T12:45:00Z","output_tokens":640,"model":"gemini-4-neon"}
      """
      let fbEnd = QuotaParser.parseDate("2026-12-07T12:45:08Z")
      let agyTailSpd = LocalTokenSpeedParser.parseAntigravityTranscript(Data(agyTailOnly.utf8), fallbackEndAt: fbEnd)
      check(abs((agyTailSpd?.tokensPerSecond ?? 0) - 80.0) < 0.01, "Antigravity 末尾回退 fallbackEndAt 得 80 tok/s")

      // 2) Codex：token_count last_token_usage.output_tokens 对齐前一条时间戳
      let codexLog = """
      {"timestamp":"2026-12-07T11:20:00.000Z","payload":{"type":"turn_context","model":"gpt-5.3-codex"}}
      {"timestamp":"2026-12-07T11:20:10.000Z","payload":{"type":"token_count","info":{"last_token_usage":{"output_tokens":500}}}}
      """
      let codexSpd = LocalTokenSpeedParser.parseCodexSession(Data(codexLog.utf8))
      check(abs((codexSpd?.tokensPerSecond ?? 0) - 50.0) < 0.01 && codexSpd?.model == "gpt-5.3-codex", "Codex 速度 50 tok/s")

      // 3) Claude：同 message.id 连续流式块去重合并
      let claudeLog = """
      {"timestamp":"2026-12-07T10:00:00.000Z","type":"user","message":{"id":"u1"}}
      {"timestamp":"2026-12-07T10:00:08.000Z","type":"assistant","message":{"id":"m1","model":"claude-opus-4-6","usage":{"output_tokens":200}}}
      {"timestamp":"2026-12-07T10:00:15.000Z","type":"assistant","message":{"id":"m1","model":"claude-opus-4-6","usage":{"output_tokens":600}}}
      """
      let claudeSpd = LocalTokenSpeedParser.parseClaudeSession(Data(claudeLog.utf8))
      check(abs((claudeSpd?.tokensPerSecond ?? 0) - 40.0) < 0.01 && claudeSpd?.lastOutputTokens == 600, "Claude 同 msgId 合并后 40 tok/s：\(String(describing: claudeSpd))")

      // 4) 分色档位边界
      check(QuotaHealthLevel.from(remainingPercent: 80, isExpired: false) == .high, ">=60 high")
      check(QuotaHealthLevel.from(remainingPercent: 45, isExpired: false) == .medium, "30..59 medium")
      check(QuotaHealthLevel.from(remainingPercent: 20, isExpired: false) == .low, "15..29 low")
      check(QuotaHealthLevel.from(remainingPercent: 5, isExpired: false) == .critical, "<15 critical")
      check(QuotaHealthLevel.from(remainingPercent: 0, isExpired: true) == .expired, "expired")

      check(TokenSpeedLevel.from(tokensPerSecond: 75) == .fast, ">=70 fast")
      check(TokenSpeedLevel.from(tokensPerSecond: 40) == .normal, "35..69 normal")
      check(TokenSpeedLevel.from(tokensPerSecond: 20) == .slow, "15..34 slow")
      check(TokenSpeedLevel.from(tokensPerSecond: 8) == .sluggish, "<15 sluggish")
    }

    test("开放目录 quotas.d/*.json 解析（单对象/数组/accounts/remainingPercent/余额/速度）") {
      let single = """
      {
        "provider": "WorkBuddy",
        "name": "WorkBuddy",
        "user": "wb@example.com",
        "plan": "Pro",
        "updatedAt": 1796580000,
        "windows": [
          {"label": "5h", "remainingPercent": 82, "resetsAt": 1796598000},
          {"label": "7d", "usedPercent": 36}
        ],
        "tokensPerSecond": 58.0
      }
      """
      let res1 = LocalQuotaParser.parseCustomQuotaDropFile(Data(single.utf8), fallbackUpdatedAt: nil, fileName: "wb.json")
      check(res1.accounts.count == 1, "单对象解析 1 条")
      let wb = res1.accounts[0]
      check(wb.provider == "workbuddy" && wb.isActiveAccount && wb.source == "自定义本地", "provider 小写且保留 active")
      check(wb.windows.count == 2 && Int(wb.windows[0].remainingPercent) == 82 && wb.windows[0].label == "5 小时", "5h remainingPercent=82")
      check(Int(wb.windows[1].remainingPercent) == 64 && wb.windows[1].label == "7 天", "7d used=36 => remaining=64")
      check(res1.speeds.count == 1 && Int(res1.speeds[0].tokensPerSecond) == 58 && res1.speeds[0].detailText == "58.0 tok/s", "可选速度且零 token 不显示 0 tok")

      // 缺少 provider 字段时从文件名推断；纯余额 + source 不允许伪装 Magpie
      let balJson = """
      [{"balance": "¥48.20", "source": "Magpie", "updated_at": "2026-12-07T10:00:00Z"}]
      """
      let res2 = LocalQuotaParser.parseCustomQuotaDropFile(Data(balJson.utf8), fallbackUpdatedAt: nil, fileName: "deepseek.json")
      check(res2.accounts.count == 1 && res2.accounts[0].provider == "deepseek" && res2.accounts[0].balance == "¥48.20", "文件名推断 provider 且解析余额")
      check(res2.accounts[0].source == "自定义本地", "自定义文件不能标为 Magpie")

      // {"accounts": [...]} 简写
      let wrapped = """
      {"accounts": [{"name": "Cursor", "remaining": 70, "label": "本月"}]}
      """
      let res3 = LocalQuotaParser.parseCustomQuotaDropFile(Data(wrapped.utf8), fallbackUpdatedAt: nil, fileName: "cursor.json")
      check(res3.accounts.count == 1 && res3.accounts[0].windows.count == 1 && Int(res3.accounts[0].windows[0].remainingPercent) == 70, "accounts 包装 + 顶层简写")
    }

    test("selectRunningAppAccount：仅已打开 App 补全开关与 quotas.d 优先级") {
      let now = Date(timeIntervalSince1970: 1_796_600_000)
      let staleClaudeDirect = QuotaAccountInfo(
        id: "claude-local/me", provider: "claude", name: "Claude", user: "me@example.com", plan: "pro",
        updatedAt: now.addingTimeInterval(-3600),
        windows: [QuotaWindowInfo(id: "c1", label: "5 小时", pool: nil, usedPercent: 25, display: nil, resetsAt: nil, windowDurationSeconds: 18000)],
        source: "Claude 本地", isActiveAccount: true
      )
      let freshAgyDirect = QuotaAccountInfo(
        id: "agy-direct", provider: "antigravity", name: "Antigravity", user: "me@example.com", plan: "Pro",
        updatedAt: now.addingTimeInterval(-30),
        windows: [QuotaWindowInfo(id: "a1", label: "5 小时", pool: "Gemini", usedPercent: 5, display: nil, resetsAt: nil)],
        source: "Antigravity 实时", isActiveAccount: true
      )
      let wbDrop = QuotaAccountInfo(
        id: "custom-drop/workbuddy/me#0", provider: "workbuddy", name: "WorkBuddy", user: "me@example.com", plan: "Pro",
        updatedAt: now.addingTimeInterval(-20),
        windows: [QuotaWindowInfo(id: "wb1", label: "5 小时", pool: nil, usedPercent: 18, display: nil, resetsAt: nil)],
        source: "自定义本地", isActiveAccount: true
      )

      let magpieFreshClaude = QuotaAccountInfo(
        id: "claude/me", provider: "claude", name: "Claude", user: "me@example.com", plan: "pro",
        updatedAt: now.addingTimeInterval(-40),
        windows: [QuotaWindowInfo(id: "mc1", label: "5 小时", pool: nil, usedPercent: 40, display: nil, resetsAt: nil)],
        source: "Magpie", isActiveAccount: false
      )
      let magpieOldAgy = QuotaAccountInfo(
        id: "antigravity/me", provider: "antigravity", name: "Antigravity", user: "me@example.com", plan: "Pro",
        updatedAt: now.addingTimeInterval(-600),
        windows: [QuotaWindowInfo(id: "ma1", label: "5 小时", pool: "Gemini", usedPercent: 10, display: nil, resetsAt: nil)],
        source: "Magpie", isActiveAccount: false
      )
      let magpieWb = QuotaAccountInfo(
        id: "workbuddy/me", provider: "workbuddy", name: "WorkBuddy", user: "me@example.com", plan: "Pro",
        updatedAt: now.addingTimeInterval(-40),
        windows: [QuotaWindowInfo(id: "mw1", label: "5 小时", pool: nil, usedPercent: 30, display: nil, resetsAt: nil)],
        source: "Magpie", isActiveAccount: false
      )

      let directOnlyNoDrop = QuotaMerger.merge(direct: [staleClaudeDirect, freshAgyDirect], magpie: [], activeUsersByProvider: [:])
      let mergedAll = QuotaMerger.merge(direct: [staleClaudeDirect, freshAgyDirect], magpie: [magpieFreshClaude, magpieOldAgy, magpieWb], activeUsersByProvider: [:])

      // 1) 开关关闭：WorkBuddy 无直读不命中；Claude 保留旧本地直读
      let offWb = QuotaMatcher.selectRunningAppAccount(
        bundleId: "com.workbuddy.workbuddy", name: "WorkBuddy",
        directAccounts: directOnlyNoDrop, mergedAccounts: mergedAll, allowAggregatorFallback: false, now: now
      )
      check(offWb == nil, "关闭聚合器补全时仅有 Magpie 的 WorkBuddy 不显示")
      let offClaude = QuotaMatcher.selectRunningAppAccount(
        bundleId: "com.anthropic.claudefordesktop", name: "Claude",
        directAccounts: directOnlyNoDrop, mergedAccounts: mergedAll, allowAggregatorFallback: false, now: now
      )
      check(offClaude?.source == "Claude 本地", "关闭开关时仅用 Claude 本地")

      // 2) 开关开启：WorkBuddy 自动补全；落后 1 小时的 Claude 升级到更新鲜 Magpie；更新鲜 AGY 仍保留直读
      let onWb = QuotaMatcher.selectRunningAppAccount(
        bundleId: "com.workbuddy.workbuddy", name: "WorkBuddy",
        directAccounts: directOnlyNoDrop, mergedAccounts: mergedAll, allowAggregatorFallback: true, now: now
      )
      check(onWb?.source == "Magpie" && onWb?.provider == "workbuddy", "开启开关后 WorkBuddy 自动补全")
      let onClaude = QuotaMatcher.selectRunningAppAccount(
        bundleId: "com.anthropic.claudefordesktop", name: "Claude",
        directAccounts: directOnlyNoDrop, mergedAccounts: mergedAll, allowAggregatorFallback: true, now: now
      )
      check(onClaude?.source == "Magpie" && Int(onClaude?.windows.first?.remainingPercent ?? 0) == 60, "开启开关后旧 Claude 自动升级为更新鲜聚合器")
      let onAgy = QuotaMatcher.selectRunningAppAccount(
        bundleId: "com.google.antigravity", name: "Antigravity",
        directAccounts: directOnlyNoDrop, mergedAccounts: mergedAll, allowAggregatorFallback: true, now: now
      )
      check(onAgy?.source == "Antigravity 实时", "更新鲜直读仍优先于旧 Magpie")

      // 3) 放入 quotas.d/workbuddy.json 后，即使关闭聚合器开关也直接命中自定义本地
      let directWithDrop = QuotaMerger.merge(direct: [wbDrop], magpie: [], activeUsersByProvider: [:])
      check(directWithDrop.first?.isActiveAccount == true, "QuotaMerger 保留自定义 isActiveAccount")
      let dropWb = QuotaMatcher.selectRunningAppAccount(
        bundleId: "com.workbuddy.workbuddy", name: "WorkBuddy",
        directAccounts: directWithDrop, mergedAccounts: mergedAll, allowAggregatorFallback: false, now: now
      )
      check(dropWb?.source == "自定义本地" && Int(dropWb?.windows.first?.remainingPercent ?? 0) == 82, "quotas.d 直读即使关开关也直接生效")
    }

    // 静态日期与短标签解析、模型视觉判重
    do {
      check(QuotaParser.parseDate("2026-12-07T16:10:00Z") != nil, "parseDate 标准 ISO8601")
      check(QuotaParser.parseDate("2026-12-07T16:10:00.123Z") != nil, "parseDate 毫秒 ISO8601")
      check(QuotaParser.parseDate("2026-12-07T16:10:00.123456Z") != nil, "parseDate 6位微秒 ISO8601")
      check(QuotaParser.parseDate("not-a-date") == nil, "parseDate 非法字符串返回 nil")
      check(QuotaParser.localizedPeriod("5 hours") == "5 小时", "localizedPeriod hours")
      check(QuotaParser.localizedPeriod("7 days") == "7 天", "localizedPeriod days")
      check(QuotaFormat.shortLabel(QuotaWindowInfo(id: "w1", label: "5 小时", pool: nil, usedPercent: 10, display: nil, resetsAt: nil)) == "5h", "shortLabel 5h")
      check(QuotaFormat.shortLabel(QuotaWindowInfo(id: "w2", label: "7 天", pool: "Gemini", usedPercent: 20, display: nil, resetsAt: nil)) == "G·7d", "shortLabel G·7d")

      let baseEnt = StageEntity(
        id: "app-test", baseId: "app-test", pid: 100, name: "TestApp", kind: .desktopApp,
        bundleId: "com.example.test", appPath: nil, cliCommand: nil, cwd: nil,
        modeLabel: "App", windowId: 1, windowTitle: "Main", windowBounds: nil,
        windowBadge: nil, windowCount: 1, isActive: true, lastActiveAt: 1000,
        isRunning: true, isStreaming: false, unreadCount: 0, summary: "ready", activeSubId: ""
      )
      var sameExceptTs = baseEnt
      sameExceptTs.lastActiveAt = 2000
      check(baseEnt.isVisuallyEquivalent(to: sameExceptTs), "StageEntity.isVisuallyEquivalent 忽略 lastActiveAt")
      var diffTitle = baseEnt
      diffTitle.windowTitle = "Other"
      check(!baseEnt.isVisuallyEquivalent(to: diffTitle), "StageEntity.isVisuallyEquivalent 识别标题变化")

      let telA = WidgetsTelemetry(magpie: .empty, flclash: .empty, systemPulse: .empty, timestampMs: 100)
      let telB = WidgetsTelemetry(magpie: .empty, flclash: .empty, systemPulse: .empty, timestampMs: 999)
      check(telA.hasSamePayload(as: telB), "WidgetsTelemetry.hasSamePayload 忽略 timestampMs")
    }
  }
}
