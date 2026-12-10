import Foundation

enum AgentTranscriptKind: String { case antigravity, claude, omp }

enum AppProfile {
  enum CardSource: Equatable { case agentTranscript(AgentTranscriptKind), chatOCR, structuredAppCard }
  static func cardSource(bundleId: String, baseId: String, name: String) -> CardSource {
    transcriptKind(bundleId: bundleId, baseId: baseId, name: name).map(CardSource.agentTranscript)
      ?? (isSelfDrawnChatApp(bundleId: bundleId, name: name) ? .chatOCR : .structuredAppCard)
  }
  private static func hasIdentifierSegment(_ text: String, segment: String) -> Bool {
    guard !text.isEmpty, !segment.isEmpty else { return false }
    if text == segment { return true }
    return text.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.contains { $0 == segment }
  }
  static func transcriptKind(bundleId: String, baseId: String, name: String) -> AgentTranscriptKind? {
    let bid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let base = baseId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let ln = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if base == EntityID.antigravity || hasIdentifierSegment(bid, segment: "antigravity") || hasIdentifierSegment(ln, segment: "antigravity") { return .antigravity }
    if base == EntityID.claude || hasIdentifierSegment(bid, segment: "claude") || bid.contains("claudefordesktop") || hasIdentifierSegment(ln, segment: "claude") { return .claude }
    if base == EntityID.omp || bid == BundleID.ompCLI || hasIdentifierSegment(bid, segment: "omp") || ln == "omp" { return .omp }
    return nil
  }
  static func isSelfDrawnChatApp(bundleId: String, name: String) -> Bool {
    let bid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let ln = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !bid.isEmpty && (bid.contains("devtools") || bid.contains("wework")) { return false }
    if bid.contains("xinwechat") || hasIdentifierSegment(bid, segment: "qq") || hasIdentifierSegment(bid, segment: "telegram") { return true }
    return ln == "微信" || ln == "wechat" || (bid.isEmpty && (ln.contains("微信") || ln.contains("wechat")))
  }
}

extension StageEntity { var cardSource: AppProfile.CardSource { AppProfile.cardSource(bundleId: bundleId, baseId: baseId, name: name) } }
