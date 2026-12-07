import Foundation

/// Agent 会话记录的来源种类（决定去哪里找本地会话文件 / AX 文本）。
enum AgentTranscriptKind: String {
  case antigravity
  case claude
  case omp
}

/// 每个应用在空间卡片上的内容来源判定——全项目唯一的判定入口。
///
/// 优先级：Agent 会话记录 > 自绘聊天 App 的 OCR 摘要 > AX 结构化卡片（访达/终端/设置/备忘录/FlClash/通用）。
/// 新增一种 App 适配时只改这里，并在 macos-app/Tests/AppProfileTests.swift 补用例。
enum AppProfile {
  enum CardSource: Equatable {
    case agentTranscript(AgentTranscriptKind)
    case chatOCR
    case structuredAppCard
  }

  static func cardSource(bundleId: String, baseId: String, name: String) -> CardSource {
    if let kind = transcriptKind(bundleId: bundleId, baseId: baseId, name: name) {
      return .agentTranscript(kind)
    }
    if isSelfDrawnChatApp(bundleId: bundleId, name: name) {
      return .chatOCR
    }
    return .structuredAppCard
  }

  /// 能读取结构化会话记录的 Agent。按 baseId / bundleId / 名称依次匹配。
  static func transcriptKind(bundleId: String, baseId: String, name: String) -> AgentTranscriptKind? {
    let bid = bundleId.lowercased()
    let base = baseId.lowercased()
    let lname = name.lowercased()
    if base == EntityID.antigravity || bid.contains("antigravity") || lname.contains("antigravity") {
      return .antigravity
    }
    if base == EntityID.claude || bid.contains("claude") || lname.contains("claude") {
      return .claude
    }
    if base == EntityID.omp || bid == BundleID.ompCLI || bid.contains("omp") || lname == "omp" {
      return .omp
    }
    return nil
  }

  /// 界面自绘、AX 读不到消息内容的聊天 App，只能截图 + OCR（见 WindowDigestService）。
  static func isSelfDrawnChatApp(bundleId: String, name: String) -> Bool {
    let bid = bundleId.lowercased()
    let lname = name.lowercased()
    return bid.contains("xinwechat") || lname.contains("微信") || lname.contains("wechat")
      || bid.contains("qq") || bid.contains("telegram")
  }
}

extension StageEntity {
  var cardSource: AppProfile.CardSource {
    AppProfile.cardSource(bundleId: bundleId, baseId: baseId, name: name)
  }
}
