import Foundation

// MARK: - Round 2 Pure Core PBTs: Universal Quotas, Symlink Discovery, Multi-App Feed & Marquee Math (BUG-059..066 / INV-039..040)

enum UniversalQuotaFeedTests {
  static func run() {
    print("UniversalQuotaFeedTests (PBT_SEED=\(PBT.baseSeed), defaultIterations=\(PBT.defaultIterations))")
    propBug059_UniversalFuzzyQuotaNormalization()
    propBug060_MultiDirAndSymlinkSafeQuotaDiscovery()
    propBug061_CollisionFreeQuotaMatcherAndFixedPointToken()
    propBug063_UniversalTitleActivityExtraction()
    propBug064_AntiSpamCoalescingFairnessAndSWO()
    propBug065_066_UltrawideMarqueeAndContinuousPhaseMath()
  }

  // MARK: - PROP-BUG-059 (Universal Fuzzy JSON Quota Normalizer, INV-039a)

  private struct QuotaRatioCase: CustomStringConvertible {
    let used: Double
    let limit: Double
    let tps: Double
    let style: Int
    var description: String { "used=\(used) limit=\(limit) tps=\(tps) style=\(style)" }
  }

  private static func propBug059_UniversalFuzzyQuotaNormalization() {
    let now = Date(timeIntervalSince1970: 1_760_000_000)

    // 1. Concrete P0 & Z3 INV-039a witnesses (ratio, remaining/total, credits_*, rate_limits, Float64 overflow, zero/neg denom)
    let concreteSeeds: [(label: String, json: String, expectCount: Int, expectUsed: Double?, expectTps: Double?)] = [
      ("BUG-059 used/limit", #"{"provider":"openrouter","used":350,"limit":1000}"#, 1, 35.0, nil),
      ("BUG-059 remaining/total", #"{"provider":"acme","remaining":750,"total":1000}"#, 1, 25.0, nil),
      ("BUG-059 credits + tok_s", #"{"provider":"mytool","credits_used":40,"credits_limit":200,"tok_s":85.5,"matchAliases":["MyTool"],"bundleIds":["com.example.mytool"],"status":"Generating"}"#, 1, 20.0, 85.5),
      ("INV-039a Float64 overflow", #"{"provider":"huge","used":1e308,"limit":1e-308}"#, 1, 100.0, nil),
      ("Zero denominator rejected", #"{"provider":"zerolim","used":350,"limit":0}"#, 0, nil, nil),
      ("Negative denominator rejected", #"{"provider":"neglim","used":50,"limit":-100}"#, 0, nil, nil),
      ("rate_limits nested map", #"{"provider":"custom-api","rate_limits":{"primary":{"used":20,"limit":100},"secondary":{"remaining":80,"total":100}}}"#, 1, 20.0, nil),
      ("providers map wrapper + numeric balance", #"{"providers":{"ollama":{"balance":12.5,"currency":"USD","tps":142.0,"windows":[{"usedFraction":0.25,"label":"5h"}]}}}"#, 1, 25.0, 142.0),
      ("remainingFraction", #"{"provider":"frac","remaining_fraction":0.7,"output_tps":64}"#, 1, 30.0, 64.0),
      ("string numbers + percent", #"{"provider":"strnum","used":"450","limit":"1000","tps":"91.2"}"#, 1, 45.0, 91.2),
      ("invalid huge tps filtered", #"{"provider":"badtps","used":10,"limit":100,"tok_s":9999999}"#, 1, 10.0, nil),
    ]

    let ratioSeeds: [QuotaRatioCase] = [
      QuotaRatioCase(used: 350, limit: 1000, tps: 85, style: 0),
      QuotaRatioCase(used: 0, limit: 1000, tps: 0, style: 0),
      QuotaRatioCase(used: 1000, limit: 1000, tps: 50_000, style: 1),
      QuotaRatioCase(used: 1500, limit: 1000, tps: -5, style: 0),
      QuotaRatioCase(used: -50, limit: 1000, tps: 50_001, style: 1),
      QuotaRatioCase(used: 1e308, limit: 1e-308, tps: 120, style: 0),
      QuotaRatioCase(used: 1e-308, limit: 1e308, tps: 120, style: 2),
      QuotaRatioCase(used: 350, limit: 0, tps: 42, style: 0),
      QuotaRatioCase(used: 350, limit: -10, tps: 42, style: 1),
    ]

    PBT.forAll(
      "PROP-BUG-059",
      "parseUniversalQuotaJSON normalizes used/limit, remaining/total, credits, rate_limits, tok_s with [0,100] complementarity, Float64 safety & idempotence (INV-039a)",
      iterations: 350,
      adversarialSeeds: ratioSeeds,
      generate: { rng in
        let lim: Double = switch rng.nextInt(in: 0...6) {
        case 0: 0
        case 1: -rng.nextDouble(in: 1...1000)
        case 2: 1e-308
        case 3: 1e200
        default: rng.nextDouble(in: 1...1_000_000)
        }
        let used: Double = switch rng.nextInt(in: 0...6) {
        case 0: -rng.nextDouble(in: 1...500)
        case 1: 1e308
        case 2: 0
        default: rng.nextDouble(in: 0...(max(1, abs(lim)) * 1.3))
        }
        let tps: Double = rng.nextInt(in: 0...4) == 0 ? rng.choose([-10, 0, 50_000, 50_001, 1e9]) : rng.nextDouble(in: 0.1...5000)
        return QuotaRatioCase(used: used, limit: lim, tps: tps, style: rng.nextInt(in: 0...3))
      },
      property: { c in
        // A. Verify all concrete seeds deterministically
        for s in concreteSeeds {
          let b = parseUniversalQuotaJSON(Data(s.json.utf8), fallbackUpdatedAt: now, fileName: "test.json")
          if b.accounts.count != s.expectCount {
            return "concrete '\(s.label)' count=\(b.accounts.count), expected \(s.expectCount)"
          }
          if let expU = s.expectUsed {
            guard let w = b.accounts.first?.windows.first else { return "concrete '\(s.label)' missing window" }
            if abs(w.usedPercent - expU) > 1e-6 {
              return "concrete '\(s.label)' usedPercent=\(w.usedPercent), expected \(expU)"
            }
            if abs((w.usedPercent + w.remainingPercent) - 100.0) > 1e-6 {
              return "concrete '\(s.label)' complementarity broken: \(w.usedPercent) + \(w.remainingPercent)"
            }
          }
          if let expT = s.expectTps {
            guard let sp = b.speeds.first, abs(sp.tokensPerSecond - expT) <= 1e-6 else {
              return "concrete '\(s.label)' speed mismatch: \(b.speeds)"
            }
          } else if s.label == "invalid huge tps filtered" && !b.speeds.isEmpty {
            return "concrete '\(s.label)' accepted out-of-range tps: \(b.speeds)"
          }
        }

        // B. Randomized ratio + equivalence + idempotence + Float64 safety
        let payload: [String: Any]
        switch c.style {
        case 0: payload = ["provider": "fuzz", "used": c.used, "limit": c.limit, "tok_s": c.tps]
        case 1: payload = ["provider": "fuzz", "remaining": c.used, "total": c.limit, "tps": c.tps]
        case 2: payload = ["provider": "fuzz", "credits_used": c.used, "credits_limit": c.limit, "tokensPerSecond": c.tps]
        default: payload = ["provider": "fuzz", "windows": [["requests_used": c.used, "requests_limit": c.limit, "label": "1h"]], "output_tps": c.tps]
        }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        let bundle = parseUniversalQuotaJSON(data, fallbackUpdatedAt: now, fileName: "fuzz.json")

        for sp in bundle.speeds {
          if !sp.tokensPerSecond.isFinite || sp.tokensPerSecond <= 0 || sp.tokensPerSecond > 50_000 {
            return "invalid speed emitted: \(sp.tokensPerSecond)"
          }
        }
        if c.limit <= 0 {
          if !bundle.accounts.isEmpty {
            return "non-positive denominator limit=\(c.limit) produced account \(bundle.accounts)"
          }
          return nil
        }
        guard let w = bundle.accounts.first?.windows.first else {
          return "valid positive limit=\(c.limit) failed to produce window for \(c)"
        }
        if !w.usedPercent.isFinite || w.usedPercent < 0 || w.usedPercent > 100 {
          return "usedPercent out of [0,100]: \(w.usedPercent)"
        }
        if !w.remainingPercent.isFinite || w.remainingPercent < 0 || w.remainingPercent > 100 {
          return "remainingPercent out of [0,100]: \(w.remainingPercent)"
        }
        if abs((w.usedPercent + w.remainingPercent) - 100.0) > 1e-6 {
          return "complementarity failed: \(w.usedPercent) + \(w.remainingPercent)"
        }
        // Idempotence: re-normalizing normalized usedPercent yields identical result
        if let idemData = try? JSONSerialization.data(withJSONObject: ["provider": "fuzz", "usedPercent": w.usedPercent]) {
          let idem = parseUniversalQuotaJSON(idemData, fallbackUpdatedAt: now, fileName: "fuzz.json")
          guard let w2 = idem.accounts.first?.windows.first, abs(w2.usedPercent - w.usedPercent) <= 1e-6 else {
            return "normalization not idempotent for usedPercent=\(w.usedPercent)"
          }
        }
        // Equivalence: for 0 <= used <= limit (moderate finite range), used/limit == remaining=(limit-used)/total
        if c.style == 0, c.used >= 0, c.used <= c.limit, c.limit >= 1, c.limit <= 1e9 {
          let rem = c.limit - c.used
          if let eqData = try? JSONSerialization.data(withJSONObject: ["provider": "fuzz", "remaining": rem, "total": c.limit]),
             let wEq = parseUniversalQuotaJSON(eqData, fallbackUpdatedAt: now, fileName: "fuzz.json").accounts.first?.windows.first {
            if abs(wEq.usedPercent - w.usedPercent) > 1e-4 {
              return "used/limit (\(w.usedPercent)) != remaining/total (\(wEq.usedPercent)) for used=\(c.used), limit=\(c.limit)"
            }
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-060 (Multi-Dir Discovery & Symlink-Safe quotas.d Scanner)

  private static func propBug060_MultiDirAndSymlinkSafeQuotaDiscovery() {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("macstage-pbt-q60-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }

    PBT.forAll(
      "PROP-BUG-060",
      "AppPaths.universalQuotasDirs prioritizes standard dirs & discoverQuotaDropFiles safely follows symlinks, deduplicates realpaths & skips broken/cyclic/oversized entries",
      iterations: 60,
      generate: { rng in
        (rng.nextInt(in: 1...6), rng.nextInt(in: 1...10), rng.nextBool())
      },
      property: { (validCount, maxFiles, setEnvOverride) in
        // 1. Directory priority & deduplication
        let fakeHome = "/tmp/stage-home-\(validCount)"
        var env: [String: String] = [:]
        if setEnvOverride { env["STAGE_QUOTAS_DIR"] = "~/custom-quotas/" }
        env["MACSTAGE_QUOTAS_DIR"] = "\(fakeHome)/.stage/quotas.d" // dup of standard dir!
        let dirs = AppPaths.universalQuotasDirs(environment: env, homeDir: fakeHome)
        if Set(dirs).count != dirs.count {
          return "universalQuotasDirs emitted duplicates: \(dirs)"
        }
        if setEnvOverride && dirs.first != "\(fakeHome)/custom-quotas" {
          return "STAGE_QUOTAS_DIR was not first or tilde-expanded: \(dirs)"
        }
        let expectedStd = [
          "\(fakeHome)/.stage/quotas.d",
          "\(fakeHome)/.config/stage/quotas.d",
          "\(fakeHome)/Library/Application Support/MacStage/quotas.d",
          "\(fakeHome)/.config/macstage/quotas.d",
        ]
        for d in expectedStd where !dirs.contains(d) {
          return "universalQuotasDirs missing standard dir \(d): \(dirs)"
        }

        // 2. Real filesystem symlink safety test
        let runDir = root.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        let dirA = runDir.appendingPathComponent("dirA", isDirectory: true)
        let dirB = runDir.appendingPathComponent("dirB", isDirectory: true)
        let external = runDir.appendingPathComponent("external", isDirectory: true)
        let subDir = external.appendingPathComponent("folder", isDirectory: true)
        try? fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try? fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: runDir) }

        let payload = Data(#"{"provider":"ok","used":10,"limit":100}"#.utf8)
        for i in 0..<validCount {
          let target = external.appendingPathComponent("target-\(i).json")
          try? payload.write(to: target)
          // Symlink in dirA AND duplicate symlink in dirB pointing to SAME target!
          try? fm.createSymbolicLink(atPath: dirA.appendingPathComponent("link-\(i).json").path, withDestinationPath: target.path)
          try? fm.createSymbolicLink(atPath: dirB.appendingPathComponent("dup-\(i).json").path, withDestinationPath: target.path)
        }
        // Broken symlink
        try? fm.createSymbolicLink(atPath: dirA.appendingPathComponent("broken.json").path, withDestinationPath: "/nonexistent/nowhere.json")
        // Self-cyclic symlink
        let loopPath = dirA.appendingPathComponent("loop.json").path
        try? fm.createSymbolicLink(atPath: loopPath, withDestinationPath: loopPath)
        // Directory symlink named *.json
        try? fm.createSymbolicLink(atPath: dirA.appendingPathComponent("isdir.json").path, withDestinationPath: subDir.path)
        // Hidden file, empty file, oversized file
        try? payload.write(to: dirA.appendingPathComponent(".hidden.json"))
        try? Data().write(to: dirA.appendingPathComponent("empty.json"))
        try? Data(repeating: 0x20, count: 4096).write(to: dirA.appendingPathComponent("huge.json"))

        let found = AppPaths.discoverQuotaDropFiles(in: [dirA.path, dirB.path], maxFileBytes: 1024, maxFiles: maxFiles)
        let expectedFound = min(validCount, maxFiles)
        if found.count != expectedFound {
          return "discoverQuotaDropFiles returned \(found.count) files, expected \(expectedFound): \(found.map(\.path))"
        }
        if Set(found.map(\.resolvedPath)).count != found.count {
          return "discoverQuotaDropFiles failed to deduplicate symlink realpaths"
        }
        if found.contains(where: { $0.path.contains("broken") || $0.path.contains("loop") || $0.path.contains("isdir") || $0.path.contains(".hidden") || $0.path.contains("empty") || $0.path.contains("huge") }) {
          return "discoverQuotaDropFiles admitted unsafe/invalid entry: \(found.map(\.path))"
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-061 (Non-Colliding QuotaMatcher & Fixed-Point normalizedToken, INV-039b)

  private static func propBug061_CollisionFreeQuotaMatcherAndFixedPointToken() {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    func mkAcc(
      id: String, provider: String, name: String, active: Bool = true, dt: Double = 0,
      aliases: [String] = [], bundleIds: [String] = [], processNames: [String] = [], titleKeywords: [String] = []
    ) -> QuotaAccountInfo {
      QuotaAccountInfo(
        id: id, provider: provider, name: name, user: "u", plan: nil,
        updatedAt: now.addingTimeInterval(dt),
        windows: [QuotaWindowInfo(id: "\(id)#0", label: "5h", pool: nil, usedPercent: 25, display: nil, resetsAt: nil)],
        source: "自定义本地", isActiveAccount: active,
        matchAliases: aliases, bundleIds: bundleIds, processNames: processNames, titleKeywords: titleKeywords
      )
    }

    let pool: [QuotaAccountInfo] = [
      mkAcc(id: "acc-opencode", provider: "opencode", name: "OpenCode"),
      mkAcc(id: "acc-zcode", provider: "zcode", name: "ZCode"),
      mkAcc(id: "acc-codex", provider: "codex", name: "ChatGPT"),
      mkAcc(id: "acc-codebuddy", provider: "codebuddy", name: "CodeBuddy"),
      mkAcc(id: "acc-cursor-1", provider: "cursor", name: "Cursor", active: true, dt: 10, bundleIds: ["com.todesktop.230313mzl4w4u92"]),
      mkAcc(id: "acc-cursor-2", provider: "cursor", name: "Cursor", active: false, dt: 20),
      mkAcc(id: "acc-windsurf", provider: "windsurf", name: "Windsurf"),
      mkAcc(id: "acc-wecom", provider: "wecom", name: "WeCom", aliases: ["企业微信"], bundleIds: ["com.tencent.WeWorkMac"]),
      mkAcc(id: "acc-wxdt", provider: "wechatdevtools", name: "WeChat DevTools", bundleIds: ["com.tencent.webplusdevtools"]),
      mkAcc(id: "acc-stranger", provider: "openrouter", name: "OpenRouter", aliases: ["StrangeIDE"], bundleIds: ["org.stranger.ide"], processNames: ["strange-bin.exe"], titleKeywords: ["OpenRouter"]),
    ]

    let tokenSeeds = [
      "acme-pass!", "acme-pass-app", "ab-pass!", "abc-pass!", "cline-pass-mac",
      "Code", "OpenCode", "VS Code", "微信", "企业微信", "a", "", "   ---!!!   ",
    ]

    PBT.forAll(
      "PROP-BUG-061",
      "QuotaMatcher eliminates VS Code/Code->opencode/codex collisions, respects 5-tier metadata matching, permutation invariance & normalizedToken fixed point (INV-039b)",
      iterations: 300,
      adversarialSeeds: tokenSeeds,
      generate: { rng in
        let base = rng.choose(["acme", "cline", "code", "cursor", "wind", "chat", "微信", "企业微信", "a", "stranger"])
        let mid = rng.choose(["", "-pass", "_pass", "pass", "-app", "-cn", "-ai", "-go", "-desktop"])
        let tail = rng.choose(["", "!", "-app", "-pass!", "pass-mac", "  ", "###", "pass"])
        return base + mid + tail
      },
      shrink: { PBTShrink.string($0) },
      property: { rawTok in
        // 1. Fixed-point idempotence of normalizedToken (INV-039b: "acme-pass!")
        let t1 = QuotaMatcher.normalizedToken(rawTok)
        let t2 = QuotaMatcher.normalizedToken(t1)
        if t1 != t2 {
          return "normalizedToken not idempotent on \(rawTok.debugDescription): f=\(t1.debugDescription) != f(f)=\(t2.debugDescription)"
        }

        // 2. Non-collision matrix (BUG-061 / INV-039b)
        let mustNotMatch: [(QuotaEntityQuery, String)] = [
          (QuotaEntityQuery(bundleId: "com.microsoft.VSCode", processName: "Code", appName: "Code"), "VS Code -> opencode/zcode/codex/cursor"),
          (QuotaEntityQuery(bundleId: "com.microsoft.VSCodeInsiders", processName: "Code - Insiders", appName: "Code"), "VS Code Insiders"),
          (QuotaEntityQuery(bundleId: "com.tencent.xinWeChat", processName: "WeChat", appName: "微信"), "WeChat -> wecom/wechatdevtools"),
          (QuotaEntityQuery(bundleId: "com.tencent.xinWeChat", processName: "WeChat", appName: "WeChat"), "WeChat EN -> wechatdevtools"),
          (QuotaEntityQuery(bundleId: "com.stranger.wind", processName: "Wind", appName: "Wind"), "Wind -> windsurf"),
          (QuotaEntityQuery(bundleId: "com.stranger.chat", processName: "Chat", appName: "Chat"), "Chat -> ChatGPT/codex"),
        ]
        for (q, desc) in mustNotMatch {
          let hits = matchEntityToQuota(q, in: pool)
          if !hits.isEmpty {
            return "false-positive collision (\(desc)): matched \(hits.map(\.provider))"
          }
        }

        // 3. Cursor NEVER matches Windsurf; positive tier priority checks
        let cursorHits = matchEntityToQuota(QuotaEntityQuery(bundleId: "com.todesktop.230313mzl4w4u92", processName: "Cursor", appName: "Cursor"), in: pool)
        if cursorHits.contains(where: { $0.provider == "windsurf" }) || cursorHits.first?.id != "acc-cursor-1" {
          return "Cursor match wrong: \(cursorHits.map(\.id))"
        }
        // Tier 600: boundProvider overrides VS Code
        let boundHits = matchEntityToQuota(QuotaEntityQuery(bundleId: "com.microsoft.VSCode", appName: "Code", boundProvider: "openrouter"), in: pool)
        if boundHits.map(\.provider) != ["openrouter"] {
          return "boundProvider failed: \(boundHits.map(\.provider))"
        }
        // Tier 500: bundleId, Tier 400: processName (.exe stripped), Tier 300: alias, Tier 100: titleKeyword
        if matchEntityToQuota(QuotaEntityQuery(bundleId: "org.stranger.ide", appName: "Unrelated"), in: pool).first?.provider != "openrouter" {
          return "bundleIds tier match failed"
        }
        if matchEntityToQuota(QuotaEntityQuery(processName: "/usr/local/bin/strange-bin", appName: "Unrelated"), in: pool).first?.provider != "openrouter" {
          return "processNames tier match failed"
        }
        if matchEntityToQuota(QuotaEntityQuery(appName: "StrangeIDE"), in: pool).first?.provider != "openrouter" {
          return "matchAliases tier match failed"
        }
        if matchEntityToQuota(QuotaEntityQuery(appName: "Browser", windowTitle: "Dashboard - OpenRouter Console"), in: pool).first?.provider != "openrouter" {
          return "titleKeywords tier match failed"
        }
        // Word-boundary guard on titleKeyword: "MyOpenRouterApp" must NOT match word "OpenRouter"
        if !matchEntityToQuota(QuotaEntityQuery(appName: "Browser", windowTitle: "MyOpenRouterApp"), in: pool).isEmpty {
          return "titleKeywords matched mid-word without word boundary!"
        }

        // 4. Permutation invariance across randomized pool orderings
        var rng = SplitMix64(seed: PBT.derivedSeed(for: "perm-\(rawTok)"))
        let qPerm = QuotaEntityQuery(bundleId: nil, processName: nil, appName: "Cursor")
        let baseOrder = matchEntityToQuota(qPerm, in: pool).map(\.id)
        for _ in 0..<4 {
          let shuf = rng.shuffle(pool)
          if matchEntityToQuota(qPerm, in: shuf).map(\.id) != baseOrder {
            return "matchEntityToQuota not permutation-invariant"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-063 (Universal Stranger-App Title/Badge/Progress Activity Extraction)

  private static func propBug063_UniversalTitleActivityExtraction() {
    struct TitleCase: CustomStringConvertible {
      let prev: String?
      let curr: String
      let badge: String?
      let pct: Double?
      let busy: Bool
      var description: String { "prev=\(String(describing: prev)) curr=\(curr.debugDescription) badge=\(String(describing: badge)) pct=\(String(describing: pct)) busy=\(busy)" }
    }

    let concreteCases: [(TitleCase, AgentFeedItem.Kind, ActivityPriority)] = [
      (TitleCase(prev: nil, curr: "(4) Inbox - Mail", badge: nil, pct: nil, busy: false), .unread, .high),
      (TitleCase(prev: nil, curr: "Blender - Rendering 68%", badge: nil, pct: nil, busy: false), .progress, .live),
      (TitleCase(prev: nil, curr: "Xcode — Build Failed", badge: nil, pct: nil, busy: false), .error, .urgent),
      (TitleCase(prev: nil, curr: "Chrome — Downloading [3/10]", badge: nil, pct: nil, busy: false), .progress, .live),
      (TitleCase(prev: nil, curr: "Slack", badge: "7", pct: nil, busy: false), .unread, .high),
      (TitleCase(prev: nil, curr: "Messages", badge: "•", pct: nil, busy: false), .unread, .high),
      (TitleCase(prev: "Exporting 85%", curr: "Final Cut Pro", badge: nil, pct: nil, busy: false), .finished, .normal),
      (TitleCase(prev: nil, curr: "Rate Limit 429 on API", badge: "3", pct: 40, busy: true), .error, .urgent),
      (TitleCase(prev: nil, curr: "终端 — 编译中", badge: nil, pct: nil, busy: false), .working, .live),
    ]

    PBT.forAll(
      "PROP-BUG-063",
      "extractTitleActivity reliably extracts error/progress/busy/unread/done signals from arbitrary stranger apps & guards NaN/Inf progress",
      iterations: 300,
      adversarialSeeds: concreteCases.map(\.0),
      generate: { rng in
        let titles = [
          "(3) Slack", "[12] Discord", "• 5 Mail", "3 条未读", "Rendering 68.5%", "Downloading [4/10]",
          "Build Failed", "Error 429", "Compiling project", "Done!", "Untitled Document", "", "🚀 100%", "999999%",
          rng.nextString(maxLength: 30, mode: .unicode),
        ]
        let badges: [String?] = [nil, "", "1", "99+", "•", "0", "abc"]
        let pcts: [Double?] = [nil, -10, 0, 42.5, 100, 150, .nan, .infinity, -.infinity]
        return TitleCase(
          prev: rng.nextBool() ? rng.choose(titles) : nil,
          curr: rng.choose(titles),
          badge: rng.choose(badges),
          pct: rng.choose(pcts),
          busy: rng.nextBool()
        )
      },
      property: { c in
        // Check all concrete stranger-app witnesses
        for (tc, expKind, expPrio) in concreteCases {
          guard let ex = extractTitleActivity(prevTitle: tc.prev, currTitle: tc.curr, badgeLabel: tc.badge, progressPct: tc.pct, isBusy: tc.busy) else {
            return "extractTitleActivity returned nil for concrete witness \(tc)"
          }
          if ex.kind != expKind || ex.priority != expPrio {
            return "concrete witness \(tc) got (\(ex.kind), \(ex.priority)), expected (\(expKind), \(expPrio))"
          }
        }

        // Check randomized input safety & invariants
        if let ex = extractTitleActivity(prevTitle: c.prev, currTitle: c.curr, badgeLabel: c.badge, progressPct: c.pct, isBusy: c.busy) {
          if ex.summary.isEmpty { return "extracted activity has empty summary for \(c)" }
          if let p = ex.progressPct, (!p.isFinite || p < 0 || p > 100) {
            return "extracted progressPct out of [0,100]: \(p)"
          }
          if let u = ex.unreadCount, u <= 0 {
            return "extracted non-positive unreadCount: \(u)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-064 (Anti-Spam Coalescing, Anti-Starvation Fairness & Priority SWO, INV-040a)

  private struct FairnessCase: CustomStringConvertible {
    let quietApps: Int
    let noisyBurst: Int
    let limit: Int
    var description: String { "quietApps=\(quietApps) noisyBurst=\(noisyBurst) limit=\(limit)" }
  }

  private static func propBug064_AntiSpamCoalescingFairnessAndSWO() {
    let seeds: [FairnessCase] = [
      FairnessCase(quietApps: 4, noisyBurst: 12, limit: 8),  // Exact INV-040a witness!
      FairnessCase(quietApps: 5, noisyBurst: 50, limit: 6),
      FairnessCase(quietApps: 3, noisyBurst: 25, limit: 4),
      FairnessCase(quietApps: 6, noisyBurst: 20, limit: 3),
      FairnessCase(quietApps: 2, noisyBurst: 15, limit: 0),
      FairnessCase(quietApps: 2, noisyBurst: 15, limit: -3),
    ]

    PBT.forAll(
      "PROP-BUG-064",
      "AgentActivityFeed coalesces burst spam, guarantees anti-starvation per-app fairness, strict unique IDs & compareItems SWO (INV-040a)",
      iterations: 200,
      adversarialSeeds: seeds,
      generate: { rng in
        FairnessCase(
          quietApps: rng.nextInt(in: 1...8),
          noisyBurst: rng.nextInt(in: 1...30),
          limit: rng.choose([-2, 0, 1, 2, 4, 6, 8, 12, 20])
        )
      },
      property: { c in
        // 1. Verify compareItems Strict Weak Ordering over randomized & tied AgentFeedItems
        var rng = SplitMix64(seed: PBT.derivedSeed(for: "swo-\(c.quietApps)-\(c.noisyBurst)-\(c.limit)"))
        let kinds: [AgentFeedItem.Kind] = [.error, .working, .progress, .unread, .finished, .status]
        var swoItems: [AgentFeedItem] = []
        for i in 0..<14 {
          let k = rng.choose(kinds)
          swoItems.append(AgentFeedItem(
            id: "id-\(i % 7)", entityId: "ent-\(i % 4)", name: "App", kind: k, text: "t",
            at: rng.choose([0, 100, 100.0, 200, .nan]),
            priority: k.defaultPriority, seq: UInt64(rng.nextInt(in: 0...4)), isLive: rng.nextBool()
          ))
        }
        if let err = PBT.verifyStrictWeakOrdering(swoItems, by: AgentActivityFeed.compareItems) {
          return "AgentActivityFeed.compareItems violated SWO: \(err)"
        }

        // 2. Anti-spam coalescing: 20 progress ticks within 30s cooldown coalesce into 1 history item with repeatCount == 20
        var coalFeed = AgentActivityFeed()
        coalFeed.ingestUniversal([UniversalAppSignal(entityId: "blender", appName: "Blender", windowTitle: "Idle")], now: 100)
        for k in 1...20 {
          coalFeed.ingestUniversal([UniversalAppSignal(entityId: "blender", appName: "Blender", windowTitle: "Rendering \(k * 4)%")], now: 100 + Double(k))
        }
        if coalFeed.events.count != 1 {
          return "anti-spam coalescing failed: expected 1 event for 20 ticks within 30s, got \(coalFeed.events.count)"
        }
        if coalFeed.events[0].repeatCount != 20 {
          return "coalesced repeatCount=\(coalFeed.events[0].repeatCount), expected 20"
        }

        // 3. Anti-starvation fairness under burst storm + duplicate signal deduplication (INV-040a)
        var feed = AgentActivityFeed()
        var baseSigs: [UniversalAppSignal] = [UniversalAppSignal(entityId: "noisy", appName: "Noisy", windowTitle: "Idle")]
        for q in 0..<c.quietApps {
          baseSigs.append(UniversalAppSignal(entityId: "quiet-\(q)", appName: "Quiet\(q)", windowTitle: "Idle"))
        }
        feed.ingestUniversal(baseSigs, now: 1000)

        // Quiet apps emit real events first
        var quietEventSigs = baseSigs
        for q in 0..<c.quietApps {
          quietEventSigs[q + 1].windowTitle = "Build Failed #\(q)"
        }
        feed.ingestUniversal(quietEventSigs, now: 1005)

        // Noisy app blasts `c.noisyBurst` distinct spaced events (outside cooldown to stress eviction!)
        for b in 0..<c.noisyBurst {
          let t = 1050 + Double(b) * 35.0
          var sigs = baseSigs
          sigs[0].windowTitle = "Error burst \(b)"
          feed.ingestUniversal(sigs, now: t)
          // Check strict history bounds
          if feed.events.count > AgentActivityFeed.maxEvents {
            return "events.count \(feed.events.count) exceeded maxEvents \(AgentActivityFeed.maxEvents)"
          }
          let noisyHistCount = feed.events.filter { $0.entityId == "noisy" }.count
          if noisyHistCount > AgentActivityFeed.maxPerEntity {
            return "noisy app history \(noisyHistCount) exceeded maxPerEntity \(AgentActivityFeed.maxPerEntity)"
          }
        }

        // Now ask universalTickerItems with duplicate live signals + active quiet apps!
        let nowTick = 1050 + Double(c.noisyBurst) * 35.0 + 1.0
        var liveSigs: [UniversalAppSignal] = [
          UniversalAppSignal(entityId: "noisy", appName: "Noisy", windowTitle: "Rendering 55%", isStreaming: true),
          UniversalAppSignal(entityId: "noisy", appName: "Noisy", windowTitle: "Rendering 55%", isStreaming: true), // duplicate signal!
        ]
        for q in 0..<c.quietApps {
          liveSigs.append(UniversalAppSignal(entityId: "quiet-\(q)", appName: "Quiet\(q)", windowTitle: "(\(q + 1)) Mail"))
        }
        let ticker = feed.universalTickerItems(liveSigs, now: nowTick, limit: c.limit)
        if c.limit <= 0 {
          if !ticker.isEmpty { return "non-positive limit \(c.limit) returned \(ticker.count) items" }
          return nil
        }
        if ticker.count > c.limit {
          return "ticker count \(ticker.count) exceeded limit \(c.limit)"
        }
        let ids = ticker.map(\.id)
        if Set(ids).count != ids.count {
          return "duplicate IDs emitted in universalTickerItems: \(ids)"
        }
        // Fairness theorem (INV-040a): distinct entities served MUST equal min(limit, totalActiveDistinctApps)!
        let totalActiveApps = c.quietApps + 1
        let distinctServed = Set(ticker.map(\.entityId))
        let expectedDistinct = min(c.limit, totalActiveApps)
        if distinctServed.count < expectedDistinct {
          return "starvation detected! served \(distinctServed.count) distinct apps < min(\(c.limit), \(totalActiveApps))=\(expectedDistinct)"
        }
        if totalActiveApps <= c.limit {
          for q in 0..<c.quietApps where !distinctServed.contains("quiet-\(q)") {
            return "quiet-\(q) was starved despite totalActiveApps=\(totalActiveApps) <= limit=\(c.limit)"
          }
        }
        return nil
      }
    )
  }

  // MARK: - PROP-BUG-065 & PROP-BUG-066 (Ultrawide Marquee Coverage & Continuous Phase Math, INV-040b)

  private struct MarqueeCase: CustomStringConvertible {
    let viewW, contentW, gap, elapsed, speed, phase, dt, tapX: Double
    var description: String {
      "vw=\(viewW) cw=\(contentW) gap=\(gap) el=\(elapsed) spd=\(speed) ph=\(phase) dt=\(dt) tap=\(tapX)"
    }
  }

  private static func propBug065_066_UltrawideMarqueeAndContinuousPhaseMath() {
    let seeds: [MarqueeCase] = [
      // Z3 INV-040b witness 1: viewW=960, cycle=184 -> old cap 4 left 408pt blank gap!
      MarqueeCase(viewW: 960, contentW: 160, gap: 24, elapsed: 3.5, speed: 28, phase: 12, dt: 0.016, tapX: 50),
      // Ultrawide 5K/super-ultrawide
      MarqueeCase(viewW: 2400, contentW: 156, gap: 24, elapsed: 10.0, speed: 32, phase: 40, dt: 0.008, tapX: 120),
      MarqueeCase(viewW: 5120, contentW: 200, gap: 24, elapsed: 25.0, speed: 38, phase: 0, dt: 0.016, tapX: 300),
      // Short content (BUG-066: old max(2.0, cycle/speed) broke click hit-test speed!)
      MarqueeCase(viewW: 640, contentW: 20, gap: 20, elapsed: 1.0, speed: 28, phase: 10, dt: 0.5, tapX: 15),
      // Adversarial NaN / Inf / 1e308
      MarqueeCase(viewW: .nan, contentW: .infinity, gap: -10, elapsed: 1e308, speed: .nan, phase: .nan, dt: 1e308, tapX: .nan),
      MarqueeCase(viewW: 10_000, contentW: 500, gap: 24, elapsed: 1e308, speed: 38, phase: 1e308, dt: 1e308, tapX: 1e308),
      MarqueeCase(viewW: 640, contentW: 0, gap: 24, elapsed: 5, speed: 0, phase: -5, dt: -1, tapX: -20),
    ]

    PBT.forAll(
      "PROP-BUG-065-066",
      "computeMarqueeFrame covers ultrawide [640, 10000] without cutoff, preserves true linear speed & finite continuous phase/tap math (INV-040b)",
      iterations: 400,
      adversarialSeeds: seeds,
      generate: { rng in
        let adv = rng.nextInt(in: 0...5) == 0
        return MarqueeCase(
          viewW: adv ? rng.nextAdversarialDouble(in: -100...12_000) : rng.nextDouble(in: 640...10_000),
          contentW: adv ? rng.nextAdversarialDouble(in: -50...3000) : rng.nextDouble(in: 20...2000),
          gap: adv ? rng.nextAdversarialDouble(in: -20...100) : rng.choose([0, 16, 24, 32]),
          elapsed: adv ? rng.nextAdversarialDouble(in: -10...1e6) : rng.nextDouble(in: 0...10_000),
          speed: adv ? rng.nextAdversarialDouble(in: -50...400) : rng.nextDouble(in: 8...240),
          phase: adv ? rng.nextAdversarialDouble(in: -50...5000) : rng.nextDouble(in: 0...1000),
          dt: adv ? rng.nextAdversarialDouble(in: -5...1e6) : rng.nextDouble(in: 0...10),
          tapX: adv ? rng.nextAdversarialDouble(in: -50...5000) : rng.nextDouble(in: 0...2000)
        )
      },
      property: { c in
        let f = computeMarqueeFrame(viewportWidth: c.viewW, contentWidth: c.contentW, gap: c.gap, elapsed: c.elapsed, speed: c.speed)
        if !f.cycleWidth.isFinite || f.cycleWidth < 1.0 {
          return "invalid cycleWidth \(f.cycleWidth)"
        }
        if !f.primaryOffset.isFinite || f.primaryOffset < 0 || f.primaryOffset >= f.cycleWidth {
          return "primaryOffset \(f.primaryOffset) out of [0, \(f.cycleWidth))"
        }
        if !f.primaryX.isFinite || !f.secondaryX.isFinite {
          return "non-finite primaryX/secondaryX"
        }
        if f.repeatCount < 1 || f.repeatCount > 64 {
          return "repeatCount \(f.repeatCount) out of [1, 64]"
        }
        // Ultrawide coverage guarantee whenever ratio <= 62 (BUG-065 / INV-040b)
        if c.viewW.isFinite, c.viewW >= 640, c.viewW <= 10_000, c.contentW.isFinite, c.contentW > 0, c.gap.isFinite, c.gap >= 0 {
          if c.viewW / f.cycleWidth <= 62.0 {
            if Double(f.repeatCount) * f.cycleWidth + 1e-6 < c.viewW + f.cycleWidth {
              return "blank cutoff! repeatCount=\(f.repeatCount) * cycle=\(f.cycleWidth) < viewW=\(c.viewW) + cycle"
            }
          }
        }
        // Short-content true linear speed (BUG-066): no 2.0s floor distortion!
        if c.contentW == 20 && c.gap == 20 && c.elapsed == 1.0 && c.speed == 28 {
          if abs(f.primaryOffset - 28.0) > 1e-6 {
            return "short-content speed distorted! expected offset 28.0, got \(f.primaryOffset)"
          }
        }
        // Continuous phase advance: ALWAYS finite in [0, cycle)
        let nextP = advanceMarqueePhase(phase: c.phase, dt: c.dt, cycle: f.cycleWidth, speed: c.speed)
        if !nextP.isFinite || nextP < 0 || nextP >= f.cycleWidth {
          return "advanceMarqueePhase returned \(nextP) outside [0, \(f.cycleWidth))"
        }
        // Tap track X: ALWAYS finite in [0, cycle)
        let tx = marqueeTrackX(tapX: c.tapX, phase: nextP, cycle: f.cycleWidth)
        if !tx.isFinite || tx < 0 || tx >= f.cycleWidth {
          return "marqueeTrackX returned \(tx) outside [0, \(f.cycleWidth))"
        }
        return nil
      }
    )
  }
}
