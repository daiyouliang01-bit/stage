import Cocoa
import Foundation

enum ViewMode: String, Codable, CaseIterable {
  case spatial, stage
  var title: String { self == .spatial ? "空间" : "舞台" }
  static func fromPersisted(_ raw: String) -> (mode: ViewMode, preferredColumns: Int?)? { raw == "spatial" ? (.spatial, nil) : (raw == "focus" ? (.stage, 1) : ((raw == "ribbon" || raw == "stage") ? (.stage, nil) : nil)) }
  init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer(), raw = try c.decode(String.self)
    guard let r = Self.fromPersisted(raw) else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unknown ViewMode: \(raw)") }; self = r.mode
  }
}
enum UnifiedWorkspaceMode: Equatable, Hashable, Sendable {
  case spatial, stage(Int)
  var viewMode: ViewMode { if case .spatial = self { return .spatial }; return .stage }
  var columns: Int? { if case .stage(let n) = self { return max(1, n) }; return nil }
  static func from(mode: ViewMode, columns: Int) -> Self { mode == .spatial ? .spatial : .stage(max(1, columns)) }
}
enum ThemeTone: String, Codable, CaseIterable { case dusk, gallery; var title: String { self == .dusk ? "暗夜" : "晨光" } }
enum ThemePreference: String, Codable, CaseIterable {
  case system, gallery, dusk
  var title: String { self == .system ? "跟随电脑" : (self == .gallery ? "白天" : "黑夜") }
  var icon: String { self == .system ? "circle.lefthalf.filled" : (self == .gallery ? "sun.max.fill" : "moon.stars.fill") }
  var subtitle: String { self == .system ? "随 macOS 外观自动切换" : (self == .gallery ? "浅色外观" : "深色外观") }
}
enum SpatialCardDisplayStyle: String, Codable, CaseIterable { case nativeDigest, livePreview; var title: String { self == .nativeDigest ? "原生会话流" : "实景画面" } }

struct DigestLineItem: Identifiable, Equatable {
  enum Role: String, Equatable { case header, incoming, outgoing, status, body, timestamp }
  let id: String; let role: Role; let text: String; var inlineImage: NSImage? = nil
  static func == (l: Self, r: Self) -> Bool { l.id == r.id && l.role == r.role && l.text == r.text && (l.inlineImage != nil) == (r.inlineImage != nil) }
}
struct WindowDigestSnapshot: Equatable { let entityId, headerTitle: String; let items: [DigestLineItem]; let hasVisualMediaHint: Bool; let previewThumbnail: NSImage?; let updatedAt: Date }
struct SpatialRect: Codable, Equatable { var x, y, width, height: Double }
struct CropROI: Codable, Equatable {
  var x, y, width, height: Double
  static let full = CropROI(x: 0, y: 0, width: 1, height: 1), wechatChat = CropROI(x: 0.34, y: 0, width: 0.66, height: 0.86)
  static let antigravityMain = CropROI(x: 0.245, y: 0.07, width: 0.505, height: 0.81), claudeMain = CropROI(x: 0.265, y: 0.06, width: 0.705, height: 0.80)
  static let ideSession = CropROI(x: 0.54, y: 0.03, width: 0.46, height: 0.97), assistantMain = CropROI(x: 0.24, y: 0, width: 0.76, height: 1), centerFocus = CropROI(x: 0.16, y: 0.04, width: 0.68, height: 0.94)
  func clamped() -> CropROI {
    let w = width.isFinite ? min(1, max(0.18, width)) : 1, h = height.isFinite ? min(1, max(0.18, height)) : 1
    return CropROI(x: x.isFinite ? min(1 - w, max(0, x)) : 0, y: y.isFinite ? min(1 - h, max(0, y)) : 0, width: w, height: h)
  }
}

struct WindowBounds: Codable, Equatable { let x, y, width, height: Double }
struct AppWindowInfo: Codable, Equatable {
  let windowId: Int; let title: String; let bounds: WindowBounds; let pid: Int?
  init(windowId: Int, title: String, bounds: WindowBounds, pid: Int? = nil) { self.windowId = windowId; self.title = title; self.bounds = bounds; self.pid = pid }
}
struct RunningApp: Codable, Equatable {
  let pid: Int; let name, bundleId, appPath: String; let isActive: Bool; let windowCount: Int; let primaryWindowId: Int?; let windowTitle: String; let bounds: WindowBounds?; let windows: [AppWindowInfo]?; let processName, dockBadgeLabel: String?
  init(pid: Int, name: String, bundleId: String, appPath: String, isActive: Bool, windowCount: Int, primaryWindowId: Int?, windowTitle: String, bounds: WindowBounds?, windows: [AppWindowInfo]?, processName: String? = nil, dockBadgeLabel: String? = nil) {
    self.pid = pid; self.name = name; self.bundleId = bundleId; self.appPath = appPath; self.isActive = isActive; self.windowCount = windowCount; self.primaryWindowId = primaryWindowId; self.windowTitle = windowTitle; self.bounds = bounds; self.windows = windows; self.processName = processName; self.dockBadgeLabel = dockBadgeLabel
  }
}
struct InstalledApp: Codable, Identifiable, Equatable { var id: String { "\(bundleId)-\(appPath)" }; let name, bundleId, appPath: String }
struct GatewayStatus: Codable, Equatable { let port: Int; let online: Bool; let latencyMs: Int; let engineLabel: String }
struct DownloadFile: Codable, Identifiable, Equatable { let id, name, path: String; let sizeBytes: Int; let modifiedMs: Double; let ext: String; let isImage: Bool; let previewUrl: String? }
struct DiscoveredAgent: Codable, Identifiable, Equatable { let id, name, bundleId: String; let appPath: String?; let modeLabel: String; let cwd, cliCommand: String?; let source: String; let running: Bool }
struct StoredMessage: Codable, Identifiable, Equatable { let id, entityId, subId, role, author: String; var text: String; let timeLabel: String; var status: String; var progress: Int?; let attachments: [String]?; let createdAt: Double }
struct TodoTask: Codable, Identifiable, Equatable { let id, title, projectDir, assigneeId, assigneeName: String; var status: String; let createdAt: String; let updatedAt: Double }

struct StageEntity: Identifiable, Equatable {
  enum Kind: String { case agent, desktopApp }
  let id, baseId: String; let pid: Int; let name: String; let kind: Kind; let bundleId: String; let appPath, cliCommand, cwd: String?; let modeLabel: String
  var windowId: Int?; var windowTitle: String; var windowBounds: WindowBounds?; var windowBadge: String?; var windowCount: Int; var isActive: Bool; var lastActiveAt: Double; var isRunning, isStreaming: Bool
  var unreadCount: Int; var summary, activeSubId: String; var processName: String? = nil; var dockBadgeLabel: String? = nil
  var hasCliRunner: Bool { bundleId == BundleID.ompCLI || bundleId == BundleID.codexCLI || !(cliCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
  func isVisuallyEquivalent(to o: StageEntity) -> Bool {
    id == o.id && baseId == o.baseId && pid == o.pid && name == o.name && kind == o.kind && bundleId == o.bundleId && appPath == o.appPath && cliCommand == o.cliCommand && cwd == o.cwd && modeLabel == o.modeLabel
      && windowId == o.windowId && windowTitle == o.windowTitle && windowBounds == o.windowBounds && windowBadge == o.windowBadge && windowCount == o.windowCount && isActive == o.isActive && isRunning == o.isRunning && isStreaming == o.isStreaming && unreadCount == o.unreadCount && summary == o.summary && activeSubId == o.activeSubId && dockBadgeLabel == o.dockBadgeLabel
  }
}

struct DockShortcutItem: Codable, Identifiable, Equatable {
  enum ItemType: String, Codable { case app, downloads, gateway, flclash, magpie, systemPulse, appLiveCrop, url }
  var id: String; var type: ItemType; var label: String; var expanded: Bool; var appPath, bundleId, entityId, url: String?; var cropROI: CropROI? = nil
}
struct MagpieQuotaItem: Codable, Identifiable, Equatable { let id, provider, name, user, windowLabel: String; let usedPercent: Double; let displayText: String; let resetsAt: String?; let isRateLimited: Bool }
struct MagpieRouteEvent: Codable, Identifiable, Equatable { let id, timeLabel, agent, model, provider: String; let status, latencyMs, totalTokens: Int }
struct MagpieTelemetry: Codable, Equatable {
  let online: Bool; let version: String; let todayRequests, rateLimitedCount, inTokens, outTokens, cacheReadTokens, avgLatencyMs: Int; let quotas: [MagpieQuotaItem]; let routes: [MagpieRouteEvent]
  static let empty = MagpieTelemetry(online: false, version: "", todayRequests: 0, rateLimitedCount: 0, inTokens: 0, outTokens: 0, cacheReadTokens: 0, avgLatencyMs: 0, quotas: [], routes: [])
}
struct FlClashGroup: Codable, Identifiable, Equatable { var id: String { name }; let name, type: String; let proxies: [String]; let selected: String }
struct FlClashTelemetry: Codable, Equatable {
  let running: Bool; let mode: String; let mixedPort, tcpLatencyMs: Int; let proxyDelayMs: Int?; let systemProxy, tunEnabled: Bool; let profileLabel, primaryGroup, primaryNode, externalController: String; let groups: [FlClashGroup]
  static let empty = FlClashTelemetry(running: false, mode: "rule", mixedPort: 7890, tcpLatencyMs: 0, proxyDelayMs: nil, systemProxy: false, tunEnabled: false, profileLabel: "FlClash", primaryGroup: "节点选择", primaryNode: "未连接", externalController: "", groups: [])
}
struct SystemPulse: Codable, Equatable { let cpuPercent, usedMemoryGB, totalMemoryGB, memoryPercent: Double; let pressureLabel: String; static let empty = SystemPulse(cpuPercent: 0, usedMemoryGB: 0, totalMemoryGB: 16, memoryPercent: 0, pressureLabel: "平稳") }
struct WidgetsTelemetry: Codable, Equatable {
  let magpie: MagpieTelemetry; let flclash: FlClashTelemetry; let systemPulse: SystemPulse; let timestampMs: Double
  static let empty = WidgetsTelemetry(magpie: .empty, flclash: .empty, systemPulse: .empty, timestampMs: 0)
  func hasSamePayload(as o: WidgetsTelemetry) -> Bool { magpie == o.magpie && flclash == o.flclash && systemPulse == o.systemPulse }
}
struct CompanionItem: Identifiable, Equatable { let id, title, subtitle, tag, payloadText: String }
struct CompanionWorkbench: Identifiable, Equatable { let id, name, subtitle: String; let items: [CompanionItem] }

func formatByteSize(_ bytes: Int64) -> String {
  let b = max(Int64(0), bytes); if b < 1024 { return "\(b) B" }; if b < 1_048_576 { return "\(b / 1024) KB" }
  let mb = Double(b) / 1_048_576.0; return mb < 1024 ? String(format: "%.1f MB", mb) : String(format: "%.2f GB", mb / 1024)
}
func formatByteSize(_ bytes: Int) -> String { formatByteSize(Int64(bytes)) }

@MainActor enum StageActivity { static var isIdle = false; static func sleepNanos(_ base: UInt64) -> UInt64 { isIdle ? base * StageTiming.idleSlowdownFactor : base } }

enum MarkdownLite {
  private final class Box<T> { let value: T; init(_ v: T) { value = v } }
  private static func makeCache<T>(_ n: Int) -> NSCache<NSString, Box<T>> { let c = NSCache<NSString, Box<T>>(); c.countLimit = n; return c }
  private static let cache: NSCache<NSString, Box<AttributedString>> = makeCache(600), blocksCache: NSCache<NSString, Box<[(isCode: Bool, lang: String, content: String)]>> = makeCache(400)
  private static func cached<T>(_ k: String, in s: NSCache<NSString, Box<T>>, _ build: () -> T) -> T {
    let ns = k as NSString; if let hit = s.object(forKey: ns) { return hit.value }; let v = build(); s.setObject(Box(v), forKey: ns); return v
  }
  static func render(_ text: String) -> AttributedString { cached(text, in: cache) { parse(text) } }
  static func parse(_ text: String) -> AttributedString {
    let src = text.split(separator: "\n", omittingEmptySubsequences: false).map { rewriteLinePrefix(String($0)) }.joined(separator: "\n")
    return (try? AttributedString(markdown: src, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible))) ?? AttributedString(text)
  }
  static func codeBlocks(_ text: String) -> [(isCode: Bool, lang: String, content: String)] {
    cached(text, in: blocksCache) {
      let chunks = text.components(separatedBy: "```"); guard chunks.count > 1 else { return [(false, "", text)] }
      var out: [(isCode: Bool, lang: String, content: String)] = []
      for (i, chunk) in chunks.enumerated() {
        let isCode = (i & 1) == 1; var lang = "", body = chunk
        if isCode, let nl = body.firstIndex(of: "\n") { let first = body[..<nl].trimmingCharacters(in: .whitespaces); if first.count <= 18 && !first.contains(" ") { lang = first; body = String(body[body.index(after: nl)...]) } }
        let t = body.trimmingCharacters(in: .whitespacesAndNewlines); if !t.isEmpty { out.append((isCode, lang, t)) }
      }
      return out.isEmpty ? [(false, "", text)] : out
    }
  }
  static func rewriteLinePrefix(_ line: String) -> String {
    let tr = line.drop(while: { $0 == " " }), indent = String(repeating: " ", count: line.count - tr.count), hashes = tr.prefix(while: { $0 == "#" })
    if (1...6).contains(hashes.count), let f = tr.dropFirst(hashes.count).first, f == " " || f == "\t" {
      let body = tr.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces); return body.isEmpty ? "" : indent + "**" + body.replacingOccurrences(of: "**", with: "") + "**"
    }
    if tr.hasPrefix(">") { return indent + "▎ " + tr.drop(while: { $0 == ">" || $0 == " " }) }
    if tr.hasPrefix("- ") || tr.hasPrefix("* ") || tr.hasPrefix("+ ") { return indent + "• " + tr.dropFirst(2) }
    return (tr == "---" || tr == "***") ? indent + "———" : line
  }
}
