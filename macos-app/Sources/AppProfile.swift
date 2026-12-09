import Foundation

enum AgentTranscriptKind: String { case antigravity, claude, omp }

enum AppProfile {
  enum CardSource: Equatable { case agentTranscript(AgentTranscriptKind), chatOCR, structuredAppCard }
  static func cardSource(bundleId: String, baseId: String, name: String) -> CardSource {
    transcriptKind(bundleId: bundleId, baseId: baseId, name: name).map(CardSource.agentTranscript)
      ?? (isSelfDrawnChatApp(bundleId: bundleId, name: name) ? .chatOCR : .structuredAppCard)
  }
  static func transcriptKind(bundleId: String, baseId: String, name: String) -> AgentTranscriptKind? {
    let bid = bundleId.lowercased(), base = baseId.lowercased(), ln = name.lowercased()
    if base == EntityID.antigravity || bid.contains("antigravity") || ln.contains("antigravity") { return .antigravity }
    if base == EntityID.claude || bid.contains("claude") || ln.contains("claude") { return .claude }
    if base == EntityID.omp || bid == BundleID.ompCLI || bid.contains("omp") || ln == "omp" { return .omp }
    return nil
  }
  static func isSelfDrawnChatApp(bundleId: String, name: String) -> Bool {
    let bid = bundleId.lowercased(), ln = name.lowercased()
    if bid.contains("xinwechat") || bid.contains("qq") || bid.contains("telegram") { return true }
    if !bid.isEmpty && (bid.contains("devtools") || bid.contains("wework")) { return false }
    return ln == "微信" || ln == "wechat" || (bid.isEmpty && (ln.contains("微信") || ln.contains("wechat")))
  }
}

extension StageEntity { var cardSource: AppProfile.CardSource { AppProfile.cardSource(bundleId: bundleId, baseId: baseId, name: name) } }
