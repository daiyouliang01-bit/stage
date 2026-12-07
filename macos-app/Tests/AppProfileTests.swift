enum AppProfileTests {
  static func run() {
    test("Agent 会话来源识别") {
      check(AppProfile.cardSource(bundleId: BundleID.antigravity, baseId: EntityID.antigravity, name: "Antigravity") == .agentTranscript(.antigravity), "antigravity")
      check(AppProfile.cardSource(bundleId: BundleID.claude, baseId: EntityID.claude, name: "Claude") == .agentTranscript(.claude), "claude")
      check(AppProfile.cardSource(bundleId: BundleID.ompCLI, baseId: EntityID.omp, name: "OMP") == .agentTranscript(.omp), "omp")
      check(AppProfile.cardSource(bundleId: "x", baseId: "agent-claude#win-9", name: "Claude") == .agentTranscript(.claude), "多窗口按名称匹配")
    }

    test("自绘聊天 App 走 OCR") {
      check(AppProfile.cardSource(bundleId: BundleID.wechat, baseId: EntityID.wechat, name: "微信") == .chatOCR, "wechat")
      check(AppProfile.isSelfDrawnChatApp(bundleId: "ru.keepcoder.Telegram", name: "Telegram"), "telegram")
      check(AppProfile.isSelfDrawnChatApp(bundleId: "com.tencent.qq", name: "QQ"), "qq")
    }

    test("其余 App 与无本地会话文件的第三方 Agent 优先走 AX 结构化卡片（免 OCR）") {
      check(AppProfile.cardSource(bundleId: "com.apple.finder", baseId: "app-com-apple-finder", name: "访达") == .structuredAppCard, "finder")
      check(AppProfile.cardSource(bundleId: "com.apple.Terminal", baseId: "app-com-apple-terminal", name: "终端") == .structuredAppCard, "terminal")
      check(AppProfile.cardSource(bundleId: "com.openai.codex", baseId: "agent-codex", name: "Codex") == .structuredAppCard, "codex agent AX")
      check(AppProfile.cardSource(bundleId: "com.bytedance.doubao", baseId: "agent-doubao", name: "豆包") == .structuredAppCard, "doubao agent AX")
      check(AppProfile.cardSource(bundleId: "com.marscode.trae", baseId: "agent-trae", name: "Trae") == .structuredAppCard, "trae agent AX")
    }
  }
}
