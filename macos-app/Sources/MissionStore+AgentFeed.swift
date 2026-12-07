import SwiftUI

// 顶栏 Agent 动态：把各 Agent / 聊天 App 的状态信号交给 AgentActivityFeed，生成滚动通知。
// 存储属性 agentTickerItems / agentFeed 定义在 MissionStore.swift。
extension MissionStore {
  func agentSignals() -> [AgentSignal] {
    entities
      .filter { $0.id == $0.baseId && $0.isRunning }
      .filter { $0.kind == .agent || $0.unreadCount > 0 || AppProfile.isSelfDrawnChatApp(bundleId: $0.bundleId, name: $0.name) }
      .map { e in
        let snap = transcriptService.snapshot(for: e.id)
        let last = snap?.turns.last(where: { $0.role != .status })
        let lastAssistant = snap?.turns.last(where: { $0.role == .assistant })
        let updated = snap.flatMap { s in
          s.availableSessions.first(where: { $0.id == s.activeSessionId })?.updatedAt.timeIntervalSince1970
        } ?? 0
        return AgentSignal(
          id: e.id,
          name: e.name,
          isStreaming: e.isStreaming,
          unreadCount: e.unreadCount,
          lastTurnId: last?.id,
          lastTurnRole: last.map { $0.role == .assistant ? "assistant" : "user" },
          lastAssistantPreview: Self.tickerPreview(lastAssistant?.text ?? ""),
          sessionUpdatedAt: updated
        )
      }
  }

  /// 取第一行有字的内容，去掉 Markdown 前缀，最多 36 字
  static func tickerPreview(_ text: String) -> String {
    let line = text.split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .first { !$0.isEmpty && !$0.hasPrefix("```") } ?? ""
    let stripped = line.drop { "#>*-` ".contains($0) }
    return String(stripped.prefix(36))
  }

  func refreshAgentTicker() {
    let signals = agentSignals()
    let now = Date().timeIntervalSince1970
    agentFeed.ingest(signals, now: now)
    let items = agentFeed.tickerItems(signals, now: now)
    if items != agentTickerItems {
      agentTickerItems = items
    }
  }
}

private struct TickerTrackWidthKey: PreferenceKey {
  static var defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    let n = nextValue()
    if n > 0 { value = n }
  }
}

private struct TickerItemRange: Equatable {
  let entityId: String
  let minX: CGFloat
  let maxX: CGFloat
}

private struct TickerItemRangesKey: PreferenceKey {
  static var defaultValue: [TickerItemRange] = []
  static func reduce(value: inout [TickerItemRange], nextValue: () -> [TickerItemRange]) {
    value.append(contentsOf: nextValue())
  }
}

/// 多 Agent 信息横向跑马灯（纯文字无胶囊形态、14px 字号、与对话栏同一行并排）：
/// 固定长度、由右向左连续平滑滚动、左右边缘渐入渐出；
/// 使用 CoreAnimation `.repeatForever` 平移（渲染在 WindowServer GPU，主进程近零 CPU），
/// 点击时按启动时间戳精确反算当前命中的 Agent 并跳转/放大。
struct AgentTickerView: View {
  @EnvironmentObject var store: MissionStore
  var fixedWidth: CGFloat = 480
  var height: CGFloat = 28
  var fontSize: CGFloat = 14

  @State private var contentWidth: CGFloat = 0
  @State private var itemRanges: [TickerItemRange] = []
  @State private var animating: Bool = false
  @State private var animEpoch: Int = 0
  @State private var startedAt: Date = Date()
  @State private var isHovered: Bool = false
  @State private var appActive: Bool = NSApp?.isActive ?? true
  @State private var screenAsleep: Bool = false

  /// 滚动速度（pt/s），与额度跑马灯一致的匀速柔和滚动
  private let speed: CGFloat = 28
  private let itemSpacing: CGFloat = 26

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let items = store.agentTickerItems
    let fallbackText = store.latestTickerText
    let signature = items.isEmpty
      ? "empty|\(fallbackText)"
      : items.map { "\($0.id):\($0.text)" }.joined(separator: "|")

    let viewW = max(140, fixedWidth)
    let gap: CGFloat = 64
    let cycle: CGFloat = max(1, contentWidth + gap)
    let repeatCount: Int = contentWidth > 0 ? min(4, max(2, Int(ceil((viewW + cycle) / cycle)) + 1)) : 1
    let duration: Double = max(2.0, Double(cycle / speed))
    let fadeFrac = min(0.16, max(0.06, 36.0 / viewW))
    let pausedForBackground = screenAsleep || (store.viewMode == .spatial && !appActive)

    ZStack(alignment: .leading) {
      if pausedForBackground || contentWidth <= 0 {
        trackView(items: items, fallbackText: fallbackText, palette: palette, measure: true)
          .fixedSize(horizontal: true, vertical: false)
      } else {
        HStack(spacing: gap) {
          ForEach(0..<repeatCount, id: \.self) { copyIdx in
            trackView(items: items, fallbackText: fallbackText, palette: palette, measure: copyIdx == 0)
          }
        }
        .fixedSize(horizontal: true, vertical: false)
        .offset(x: animating ? -cycle : 0)
        .animation(
          animating ? .linear(duration: duration).repeatForever(autoreverses: false) : nil,
          value: animating
        )
        .id(animEpoch)
      }
    }
    .frame(width: viewW, height: height, alignment: .leading)
    .clipped()
    .mask(
      LinearGradient(
        stops: [
          .init(color: .clear, location: 0.0),
          .init(color: .black.opacity(0.45), location: fadeFrac * 0.45),
          .init(color: .black, location: fadeFrac),
          .init(color: .black, location: 1.0 - fadeFrac),
          .init(color: .black.opacity(0.45), location: 1.0 - fadeFrac * 0.45),
          .init(color: .clear, location: 1.0),
        ],
        startPoint: .leading,
        endPoint: .trailing
      )
    )
    .opacity(isHovered ? 1.0 : 0.94)
    .contentShape(Rectangle())
    .gesture(
      SpatialTapGesture().onEnded { value in
        handleTap(atX: value.location.x, items: items, cycle: cycle)
      }
    )
    .onHover { isHovered = $0 }
    .onPreferenceChange(TickerTrackWidthKey.self) { w in
      if (contentWidth == 0 && w > 0) || abs(w - contentWidth) > 8 {
        contentWidth = w
        restartAnimation()
      }
    }
    .onPreferenceChange(TickerItemRangesKey.self) { ranges in
      if itemRanges != ranges {
        itemRanges = ranges
      }
    }
    .onChange(of: fixedWidth) { oldW, newW in
      if abs(newW - oldW) > 24 && contentWidth > 0 {
        restartAnimation()
      }
    }
    .onChange(of: signature) { _, _ in
      restartAnimation()
    }
    .onAppear {
      appActive = NSApp?.isActive ?? true
      if contentWidth > 0 {
        restartAnimation()
      }
    }
    .onChange(of: store.viewMode) { _, mode in
      if mode == .spatial && !(NSApp?.isActive ?? appActive) {
        appActive = false
        pauseAnimation()
      } else if contentWidth > 0 && !screenAsleep {
        restartAnimation()
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      appActive = true
      if store.viewMode == .spatial && contentWidth > 0 && !screenAsleep {
        restartAnimation()
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
      appActive = false
      if store.viewMode == .spatial {
        pauseAnimation()
      }
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
      screenAsleep = true
      pauseAnimation()
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in
      screenAsleep = false
      if contentWidth > 0 {
        restartAnimation()
      }
    }
    .help(
      items.isEmpty
        ? fallbackText
        : items.map { "\($0.name)：\($0.text)" }.joined(separator: "\n") + "\n（点击可跳转到对应 Agent）"
    )
  }

  private func pauseAnimation() {
    var t = Transaction()
    t.disablesAnimations = true
    withTransaction(t) {
      animating = false
      animEpoch &+= 1
    }
  }

  private func restartAnimation() {
    let activeNow = NSApp?.isActive ?? appActive
    guard !screenAsleep, !(store.viewMode == .spatial && !activeNow) else {
      pauseAnimation()
      return
    }
    var t = Transaction()
    t.disablesAnimations = true
    withTransaction(t) {
      animating = false
      animEpoch &+= 1
      startedAt = Date()
    }
    let epoch = animEpoch
    DispatchQueue.main.async {
      let currentActive = NSApp?.isActive ?? appActive
      guard animEpoch == epoch, !screenAsleep, !(store.viewMode == .spatial && !currentActive) else { return }
      startedAt = Date()
      animating = true
    }
  }

  private func handleTap(atX tapX: CGFloat, items: [AgentFeedItem], cycle: CGFloat) {
    guard !items.isEmpty else { return }
    let elapsed = max(0, Date().timeIntervalSince(startedAt))
    let scrolled = CGFloat(elapsed) * speed
    let trackX = (tapX + scrolled).truncatingRemainder(dividingBy: cycle)
    let matchedId = itemRanges.first(where: { trackX >= $0.minX - 6 && trackX <= $0.maxX + 6 })?.entityId
      ?? items.first?.entityId
    guard let eid = matchedId else { return }
    if store.viewMode == .spatial {
      store.openSpatialPeek(eid)
    } else {
      store.focusRibbonEntity(eid)
    }
  }

  @ViewBuilder
  private func trackView(items: [AgentFeedItem], fallbackText: String, palette: StagePalette, measure: Bool) -> some View {
    HStack(spacing: itemSpacing) {
      if items.isEmpty {
        Text(fallbackText)
          .font(.system(size: fontSize))
          .foregroundColor(palette.textSecondary)
          .lineLimit(1)
      } else {
        ForEach(Array(items.enumerated()), id: \.element.id) { idx, it in
          if idx > 0 {
            Text("·")
              .font(.system(size: fontSize, weight: .bold))
              .foregroundColor(palette.textMuted.opacity(0.65))
              .padding(.horizontal, -12)
          }
          itemChip(it, palette: palette)
            .background {
              if measure {
                GeometryReader { geo in
                  let frame = geo.frame(in: .named("agentTickerTrack"))
                  Color.clear.preference(
                    key: TickerItemRangesKey.self,
                    value: [TickerItemRange(entityId: it.entityId, minX: frame.minX, maxX: frame.maxX)]
                  )
                }
              }
            }
        }
      }
    }
    .coordinateSpace(name: "agentTickerTrack")
    .background {
      if measure {
        GeometryReader { geo in
          Color.clear.preference(key: TickerTrackWidthKey.self, value: geo.size.width)
        }
      }
    }
  }

  @ViewBuilder
  private func itemChip(_ it: AgentFeedItem, palette: StagePalette) -> some View {
    let appTint = StageAppColors.color(entityId: it.entityId, name: it.name, isDark: palette.isDark)
    HStack(spacing: 5) {
      RoundedRectangle(cornerRadius: 1.5)
        .fill(appTint)
        .frame(width: 2.5, height: max(10, fontSize - 2))
      Circle()
        .fill(appTint)
        .frame(width: 6, height: 6)
        .overlay {
          if it.kind == .unread || it.kind == .message {
            Circle().stroke(palette.urgentAmber, lineWidth: 1.2).padding(-1.5)
          }
        }
      Text(it.name)
        .font(.system(size: fontSize, weight: .semibold))
        .foregroundColor(appTint)
        .lineLimit(1)
      Text(it.text)
        .font(.system(size: fontSize))
        .foregroundColor(appTint.opacity(palette.isDark ? 0.82 : 0.88))
        .lineLimit(1)
    }
  }
}

/// 为不同 App 与额度/Token 速度档位提供高对比且一致的语义颜色。
enum StageAppColors {
  static func color(entityId: String, name: String, isDark: Bool) -> Color {
    let hay = (entityId + " " + name).lowercased()
    if hay.contains("antigravity") || hay.contains("gemini") {
      return isDark ? Color(red: 0.42, green: 0.72, blue: 1.00) : Color(red: 0.14, green: 0.44, blue: 0.88)
    }
    if hay.contains("claude") {
      return isDark ? Color(red: 1.00, green: 0.56, blue: 0.36) : Color(red: 0.82, green: 0.34, blue: 0.14)
    }
    if hay.contains("codex") || hay.contains("chatgpt") || hay.contains("openai") {
      return isDark ? Color(red: 0.25, green: 0.86, blue: 0.64) : Color(red: 0.06, green: 0.58, blue: 0.40)
    }
    if hay.contains("wechat") || hay.contains("微信") {
      return isDark ? Color(red: 0.24, green: 0.84, blue: 0.42) : Color(red: 0.07, green: 0.58, blue: 0.24)
    }
    if hay.contains("cursor") {
      return isDark ? Color(red: 0.68, green: 0.56, blue: 1.00) : Color(red: 0.42, green: 0.28, blue: 0.82)
    }
    if hay.contains("windsurf") {
      return isDark ? Color(red: 0.28, green: 0.86, blue: 0.92) : Color(red: 0.06, green: 0.54, blue: 0.64)
    }
    if hay.contains("trae") {
      return isDark ? Color(red: 0.40, green: 0.92, blue: 0.68) : Color(red: 0.08, green: 0.60, blue: 0.38)
    }
    if hay.contains("qoder") || hay.contains("qwen") {
      return isDark ? Color(red: 0.96, green: 0.48, blue: 0.76) : Color(red: 0.76, green: 0.18, blue: 0.52)
    }
    if hay.contains("deepseek") {
      return isDark ? Color(red: 0.46, green: 0.64, blue: 1.00) : Color(red: 0.18, green: 0.38, blue: 0.86)
    }
    if hay.contains("kimi") {
      return isDark ? Color(red: 0.58, green: 0.62, blue: 1.00) : Color(red: 0.30, green: 0.34, blue: 0.82)
    }
    if hay.contains("terminal") || hay.contains("终端") {
      return isDark ? Color(red: 0.96, green: 0.76, blue: 0.30) : Color(red: 0.70, green: 0.48, blue: 0.05)
    }
    let fallbackDark: [Color] = [
      Color(red: 0.42, green: 0.76, blue: 0.98),
      Color(red: 0.98, green: 0.62, blue: 0.42),
      Color(red: 0.46, green: 0.88, blue: 0.64),
      Color(red: 0.84, green: 0.58, blue: 0.98),
      Color(red: 0.98, green: 0.78, blue: 0.36),
      Color(red: 0.36, green: 0.88, blue: 0.84),
      Color(red: 0.96, green: 0.52, blue: 0.68),
      Color(red: 0.64, green: 0.82, blue: 0.38),
    ]
    let fallbackLight: [Color] = [
      Color(red: 0.12, green: 0.46, blue: 0.80),
      Color(red: 0.78, green: 0.34, blue: 0.14),
      Color(red: 0.10, green: 0.56, blue: 0.32),
      Color(red: 0.52, green: 0.24, blue: 0.76),
      Color(red: 0.70, green: 0.46, blue: 0.04),
      Color(red: 0.06, green: 0.52, blue: 0.56),
      Color(red: 0.76, green: 0.18, blue: 0.42),
      Color(red: 0.32, green: 0.52, blue: 0.10),
    ]
    let key = (entityId.isEmpty ? name : entityId).unicodeScalars.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1.value) }
    let idx = abs(key) % fallbackDark.count
    return isDark ? fallbackDark[idx] : fallbackLight[idx]
  }

  static func quotaColor(_ level: QuotaHealthLevel, isDark: Bool) -> Color {
    switch level {
    case .high:
      return isDark ? Color(red: 0.24, green: 0.88, blue: 0.54) : Color(red: 0.06, green: 0.58, blue: 0.28)
    case .medium:
      return isDark ? Color(red: 0.36, green: 0.76, blue: 1.00) : Color(red: 0.10, green: 0.46, blue: 0.84)
    case .low:
      return isDark ? Color(red: 0.98, green: 0.74, blue: 0.26) : Color(red: 0.74, green: 0.46, blue: 0.04)
    case .critical:
      return isDark ? Color(red: 1.00, green: 0.42, blue: 0.42) : Color(red: 0.82, green: 0.16, blue: 0.18)
    case .expired:
      return isDark ? Color.white.opacity(0.45) : Color.black.opacity(0.42)
    }
  }

  static func speedColor(_ level: TokenSpeedLevel, isLive: Bool, isDark: Bool) -> Color {
    let base: Color = {
      switch level {
      case .fast:
        return isDark ? Color(red: 0.24, green: 0.90, blue: 0.58) : Color(red: 0.06, green: 0.60, blue: 0.32)
      case .normal:
        return isDark ? Color(red: 0.34, green: 0.80, blue: 1.00) : Color(red: 0.08, green: 0.48, blue: 0.82)
      case .slow:
        return isDark ? Color(red: 0.98, green: 0.74, blue: 0.26) : Color(red: 0.74, green: 0.46, blue: 0.04)
      case .sluggish:
        return isDark ? Color(red: 1.00, green: 0.44, blue: 0.44) : Color(red: 0.82, green: 0.16, blue: 0.18)
      }
    }()
    return isLive ? base : base.opacity(0.72)
  }
}
