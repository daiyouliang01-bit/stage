import ApplicationServices
import Cocoa
import SwiftUI

/// Throttled background Dock `AXStatusLabel` badge collector — never blocks `@MainActor` (`BUG-063`).
private final class DockBadgeCache: @unchecked Sendable {
  private let lock = NSLock(), queue = DispatchQueue(label: "macstage.dock.badges", qos: .utility)
  private var badges: [String: String] = [:], lastRefreshAt: TimeInterval = 0, inFlight = false

  func badge(for entity: StageEntity) -> String? {
    lock.withLock { badges[entity.name.lowercased()] ?? entity.processName.flatMap { badges[$0.lowercased()] } }
  }
  func refreshIfNeeded() {
    guard AXIsProcessTrusted() else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard lock.withLock({ guard !inFlight, (now - lastRefreshAt) >= 3.0 else { return false }; inFlight = true; lastRefreshAt = now; return true }) else { return }
    queue.async { [self] in let next = Self.readDockBadges(); lock.withLock { badges = next; inFlight = false } }
  }
  private static func readDockBadges() -> [String: String] {
    guard let dockPid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else { return [:] }
    let appEl = AXUIElementCreateApplication(dockPid); AXWindowGateway.applyTimeout(appEl, seconds: 0.35)
    var rootRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXChildrenAttribute as CFString, &rootRef) == .success, let topKids = rootRef as? [AXUIElement] else { return [:] }
    var out: [String: String] = [:]
    for listEl in topKids {
      var kidsRef: CFTypeRef?
      guard AXUIElementCopyAttributeValue(listEl, kAXChildrenAttribute as CFString, &kidsRef) == .success, let items = kidsRef as? [AXUIElement] else { continue }
      for item in items {
        if let title = AXWindowGateway.title(of: item)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
           let label = AXWindowGateway.string(of: item, attribute: "AXStatusLabel" as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
          out[title.lowercased()] = label
        }
      }
    }
    return out
  }
}

extension MissionStore {
  private nonisolated static let dockBadgeCache = DockBadgeCache()

  func agentSignals() -> [AgentSignal] {
    entities.filter { $0.id == $0.baseId && $0.isRunning }
      .filter { $0.kind == .agent || $0.unreadCount > 0 || AppProfile.isSelfDrawnChatApp(bundleId: $0.bundleId, name: $0.name) }
      .map { e in
        let snap = transcriptService.snapshot(for: e.id), last = snap?.turns.last(where: { $0.role != .status })
        let updated = snap.flatMap { s in s.availableSessions.first(where: { $0.id == s.activeSessionId })?.updatedAt.timeIntervalSince1970 } ?? 0
        return AgentSignal(id: e.id, name: e.name, isStreaming: e.isStreaming, unreadCount: e.unreadCount, lastTurnId: last?.id,
                           lastTurnRole: last.map { $0.role == .assistant ? "assistant" : "user" },
                           lastAssistantPreview: Self.tickerPreview(snap?.turns.last(where: { $0.role == .assistant })?.text ?? ""), sessionUpdatedAt: updated)
      }
  }

  /// Universal stranger-app signal collector feeding ALL running desktop apps, Dock badges, transcripts & `quotas.d` status hooks (`BUG-063`).
  func universalAppSignals() -> [UniversalAppSignal] {
    let statusAccounts = directQuotaAccounts.filter { $0.statusText?.isEmpty == false }
    var matchedProvs = Set<String>()
    var signals: [UniversalAppSignal] = entities.filter { $0.id == $0.baseId && ($0.isRunning || $0.windowCount > 0) }.map { e in
      let snap = transcriptService.snapshot(for: e.id), last = snap?.turns.last(where: { $0.role != .status })
      let updated = snap.flatMap { s in s.availableSessions.first(where: { $0.id == s.activeSessionId })?.updatedAt.timeIntervalSince1970 } ?? 0
      let hit = statusAccounts.isEmpty ? nil : QuotaMatcher.bestEntityQuota(
        QuotaEntityQuery(bundleId: e.bundleId, processName: e.processName, appName: e.name, windowTitle: e.windowTitle, boundProvider: quotaProviderBindings[e.baseId]),
        in: statusAccounts)
      if let hit { matchedProvs.insert(hit.provider.lowercased()) }
      return UniversalAppSignal(
        entityId: e.id, appName: e.windowBadge ?? e.name, windowTitle: e.windowTitle,
        badgeLabel: e.dockBadgeLabel ?? Self.dockBadgeCache.badge(for: e), isBusy: e.isStreaming, isStreaming: e.isStreaming,
        unreadCount: e.unreadCount, lastTurnId: last?.id, lastTurnRole: last.map { $0.role == .assistant ? "assistant" : "user" },
        lastAssistantPreview: Self.tickerPreview(snap?.turns.last(where: { $0.role == .assistant })?.text ?? ""),
        sessionUpdatedAt: updated, statusHint: hit?.statusText
      )
    }
    for acc in statusAccounts where acc.isActiveAccount && matchedProvs.insert(acc.provider.lowercased()).inserted {
      if let st = acc.statusText, !st.isEmpty {
        signals.append(UniversalAppSignal(entityId: "quota-standalone:\(acc.provider)", appName: QuotaMatcher.providerDisplayName(for: acc), statusHint: st))
      }
    }
    return signals
  }

  static func tickerPreview(_ text: String) -> String {
    let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty && !$0.hasPrefix("```") } ?? ""
    return String(line.drop { "#>*-` ".contains($0) }.prefix(36))
  }

  func refreshAgentTicker() {
    guard showActivityMarquee else { return }
    Self.dockBadgeCache.refreshIfNeeded()
    let signals = universalAppSignals(), now = Date().timeIntervalSince1970
    agentFeed.ingestUniversal(signals, now: now)
    let items = agentFeed.universalTickerItems(signals, now: now)
    if items != agentTickerItems { agentTickerItems = items }
  }
}

private struct TickerItemRange: Equatable { let entityId: String; let minX, maxX: CGFloat }
private struct TickerItemRangesKey: PreferenceKey {
  static var defaultValue: [TickerItemRange] = []
  static func reduce(value: inout [TickerItemRange], nextValue: () -> [TickerItemRange]) { value.append(contentsOf: nextValue()) }
}

/// 通用全 App 横向活动跑马灯：仅订阅 `store.liveFeed` 隔离高频刷新（`BUG-063`/`BUG-066`/`BUG-069`）。
struct AgentTickerView: View {
  @EnvironmentObject var store: MissionStore
  var fixedWidth: CGFloat = 480; var height: CGFloat = 28; var fontSize: CGFloat = 14
  var body: some View {
    AgentTickerContentView(liveFeed: store.liveFeed, theme: store.theme, isSpatialMode: store.viewMode == .spatial,
                           fixedWidth: fixedWidth, height: height, fontSize: fontSize) { eid in
      if eid.hasPrefix("quota-standalone:") { store.openCustomQuotasDirectory() }
      else if store.viewMode == .spatial { store.openSpatialPeek(eid) } else { store.focusRibbonEntity(eid) }
    }
  }
}

private struct AgentTickerContentView: View {
  @ObservedObject var liveFeed: LiveFeedState
  let theme: ThemeTone; let isSpatialMode: Bool; let fixedWidth, height, fontSize: CGFloat; let onSelectEntity: (String) -> Void
  @State private var itemRanges: [TickerItemRange] = []; @State private var isHovered = false

  var body: some View {
    let palette = StagePalette(theme: theme), items = liveFeed.agentTickerItems, fallback = liveFeed.latestTickerText
    let sig = items.isEmpty ? "empty|\(fallback)" : items.map { "\($0.id):\($0.text):\($0.repeatCount)" }.joined(separator: "|")
    HorizontalMarqueeView(
      width: max(120, fixedWidth), height: height, gap: 64, speed: 28, signature: sig,
      isSpatialMode: isSpatialMode, alwaysMarquee: true, pauseOnHover: false,
      onTapTrackX: { x in
        guard let eid = itemRanges.first(where: { x >= $0.minX - 6 && x <= $0.maxX + 6 })?.entityId ?? items.first?.entityId else { return }
        onSelectEntity(eid)
      }
    ) { isPrimary in
      HStack(spacing: 26) {
        if items.isEmpty {
          Text(fallback).font(.system(size: fontSize)).foregroundColor(palette.textSecondary).lineLimit(1)
        } else {
          ForEach(Array(items.enumerated()), id: \.element.id) { idx, it in
            if idx > 0 { Text("·").font(.system(size: fontSize, weight: .bold)).foregroundColor(palette.textMuted.opacity(0.65)).padding(.horizontal, -12) }
            itemChip(it, palette: palette).background {
              if isPrimary { GeometryReader { g in let f = g.frame(in: .named("agentTickerTrack")); Color.clear.preference(key: TickerItemRangesKey.self, value: [TickerItemRange(entityId: it.entityId, minX: f.minX, maxX: f.maxX)]) } }
            }
          }
        }
      }.coordinateSpace(name: "agentTickerTrack")
    }
    .opacity(isHovered ? 1.0 : 0.94).onHover { isHovered = $0 }
    .onPreferenceChange(TickerItemRangesKey.self) { if itemRanges != $0 { itemRanges = $0 } }
    .help(items.isEmpty ? fallback : items.map { "\($0.name)：\($0.text)" }.joined(separator: "\n") + "\n（点击可聚焦对应应用）")
  }

  @ViewBuilder
  private func itemChip(_ it: AgentFeedItem, palette: StagePalette) -> some View {
    let tint = it.kind == .error ? palette.dangerRed : StageAppColors.color(entityId: it.entityId, name: it.name, isDark: palette.isDark)
    HStack(spacing: 5) {
      RoundedRectangle(cornerRadius: 1.5).fill(tint).frame(width: 2.5, height: max(10, fontSize - 2))
      Circle().fill(tint).frame(width: 6, height: 6).overlay {
        if it.kind == .unread || it.kind == .message { Circle().stroke(palette.urgentAmber, lineWidth: 1.2).padding(-1.5) }
        else if it.kind == .error { Circle().stroke(palette.dangerRed.opacity(0.6), lineWidth: 1.4).padding(-1.5) }
      }
      Text(it.name).font(.system(size: fontSize, weight: .semibold)).foregroundColor(tint).lineLimit(1)
      Text(it.repeatCount > 1 ? "\(it.text) ×\(it.repeatCount)" : it.text)
        .font(.system(size: fontSize)).foregroundColor(tint.opacity(palette.isDark ? 0.84 : 0.88)).lineLimit(1)
    }
  }
}

/// 高对比度语义配色表（无符号 UInt64 哈希，杜绝 `abs(Int.min)` 崩溃 `BUG-038`）。
enum StageAppColors {
  private typealias RGB = (Double, Double, Double)
  private static let keywordTable: [([String], RGB, RGB)] = [
    (["antigravity", "gemini"], (0.42, 0.72, 1.00), (0.14, 0.44, 0.88)), (["claude"], (1.00, 0.56, 0.36), (0.82, 0.34, 0.14)),
    (["codex", "chatgpt", "openai"], (0.25, 0.86, 0.64), (0.06, 0.58, 0.40)), (["wechat", "微信"], (0.24, 0.84, 0.42), (0.07, 0.58, 0.24)),
    (["cursor"], (0.68, 0.56, 1.00), (0.42, 0.28, 0.82)), (["windsurf"], (0.28, 0.86, 0.92), (0.06, 0.54, 0.64)),
    (["trae"], (0.40, 0.92, 0.68), (0.08, 0.60, 0.38)), (["qoder", "qwen"], (0.96, 0.48, 0.76), (0.76, 0.18, 0.52)),
    (["deepseek"], (0.46, 0.64, 1.00), (0.18, 0.38, 0.86)), (["kimi"], (0.58, 0.62, 1.00), (0.30, 0.34, 0.82)),
    (["terminal", "终端"], (0.96, 0.76, 0.30), (0.70, 0.48, 0.05)),
  ]
  private static let fallbackTable: [(RGB, RGB)] = [
    ((0.42, 0.76, 0.98), (0.12, 0.46, 0.80)), ((0.98, 0.62, 0.42), (0.78, 0.34, 0.14)),
    ((0.46, 0.88, 0.64), (0.10, 0.56, 0.32)), ((0.84, 0.58, 0.98), (0.52, 0.24, 0.76)),
    ((0.98, 0.78, 0.36), (0.70, 0.46, 0.04)), ((0.36, 0.88, 0.84), (0.06, 0.52, 0.56)),
    ((0.96, 0.52, 0.68), (0.76, 0.18, 0.42)), ((0.64, 0.82, 0.38), (0.32, 0.52, 0.10)),
  ]
  private static func rgb(_ c: RGB) -> Color { Color(red: c.0, green: c.1, blue: c.2) }

  /// Overflow-free unsigned djb2 bucket index (`BUG-038`).
  static func colorIndex(for key: String, bucketCount: Int) -> Int {
    guard bucketCount > 0 else { return 0 }
    let hash = key.unicodeScalars.reduce(UInt64(5381)) { (($0 &<< 5) &+ $0) &+ UInt64($1.value) }
    return Int(hash % UInt64(bucketCount))
  }

  static func color(entityId: String, name: String, isDark: Bool) -> Color {
    let hay = (entityId + " " + name).lowercased()
    if let hit = keywordTable.first(where: { $0.0.contains(where: hay.contains) }) { return rgb(isDark ? hit.1 : hit.2) }
    let pair = fallbackTable[colorIndex(for: entityId.isEmpty ? name : entityId, bucketCount: fallbackTable.count)]
    return rgb(isDark ? pair.0 : pair.1)
  }

  static func quotaColor(_ level: QuotaHealthLevel, isDark: Bool) -> Color {
    switch level {
    case .high: return rgb(isDark ? (0.24, 0.88, 0.54) : (0.06, 0.58, 0.28))
    case .medium: return rgb(isDark ? (0.36, 0.76, 1.00) : (0.10, 0.46, 0.84))
    case .low: return rgb(isDark ? (0.98, 0.74, 0.26) : (0.74, 0.46, 0.04))
    case .critical: return rgb(isDark ? (1.00, 0.42, 0.42) : (0.82, 0.16, 0.18))
    case .expired: return isDark ? Color.white.opacity(0.45) : Color.black.opacity(0.42)
    }
  }

  static func speedColor(_ level: TokenSpeedLevel, isLive: Bool, isDark: Bool) -> Color {
    let c: RGB = switch level {
    case .fast: isDark ? (0.24, 0.90, 0.58) : (0.06, 0.60, 0.32)
    case .normal: isDark ? (0.34, 0.80, 1.00) : (0.08, 0.48, 0.82)
    case .slow: isDark ? (0.98, 0.74, 0.26) : (0.74, 0.46, 0.04)
    case .sluggish: isDark ? (1.00, 0.44, 0.44) : (0.82, 0.16, 0.18)
    }
    return isLive ? rgb(c) : rgb(c).opacity(0.72)
  }
}
