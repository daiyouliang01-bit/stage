import AVFoundation
import AppKit
import SwiftUI

struct StagePalette {
  let theme: ThemeTone
  var isDark: Bool { theme == .dusk }
  var onAccent: Color { isDark ? .black : .white }
  var dangerRed: Color { Color(red: 0.93, green: 0.36, blue: 0.33) }
  var canvasTop: Color { isDark ? Color(red: 0.035, green: 0.042, blue: 0.062) : Color(red: 0.968, green: 0.955, blue: 0.928) }
  var canvasBottom: Color { isDark ? Color(red: 0.055, green: 0.064, blue: 0.092) : Color(red: 0.935, green: 0.916, blue: 0.880) }
  var accent: Color { isDark ? Color(red: 0.890, green: 0.714, blue: 0.475) : Color(red: 0.710, green: 0.460, blue: 0.165) }
  var accentSoft: Color { accent.opacity(isDark ? 0.18 : 0.13) }
  var cardBg: Color { isDark ? Color(red: 0.090, green: 0.102, blue: 0.138).opacity(0.84) : Color.white.opacity(0.84) }
  var cardElevatedBg: Color { isDark ? Color(red: 0.115, green: 0.128, blue: 0.168).opacity(0.92) : Color.white.opacity(0.94) }
  var panelBg: Color { isDark ? Color(red: 0.068, green: 0.078, blue: 0.108).opacity(0.88) : Color(red: 0.985, green: 0.978, blue: 0.962).opacity(0.92) }
  var rimBorder: Color { isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.09) }
  var rimHighlight: Color { isDark ? Color.white.opacity(0.24) : Color.white.opacity(0.85) }
  var textPrimary: Color { isDark ? Color(red: 0.965, green: 0.955, blue: 0.935) : Color(red: 0.11, green: 0.11, blue: 0.13) }
  var textSecondary: Color { isDark ? Color(red: 0.67, green: 0.68, blue: 0.72) : Color(red: 0.40, green: 0.39, blue: 0.37) }
  var textMuted: Color { isDark ? Color.white.opacity(0.42) : Color.black.opacity(0.42) }
  var inputBg: Color { isDark ? Color.black.opacity(0.32) : Color.black.opacity(0.045) }
  var liveGreen: Color { Color(red: 0.24, green: 0.82, blue: 0.52) }
  var urgentAmber: Color { Color(red: 0.95, green: 0.64, blue: 0.25) }
  var ribbonSelectTint: Color { isDark ? Color(red: 0.30, green: 0.78, blue: 1.00) : Color(red: 0.08, green: 0.48, blue: 0.88) }
  var ribbonPinTint: Color { isDark ? Color(red: 0.98, green: 0.72, blue: 0.24) : Color(red: 0.78, green: 0.46, blue: 0.04) }
}

// MARK: - Bundle Resolution Cache (BUG-050 / BUG-067)

enum AppBundleLocator {
  private static let lock = NSLock()
  private static var cache: [String: (path: String?, expiresAt: TimeInterval)] = [:]

  static func invalidateCache() { lock.withLock { cache.removeAll() } }

  static func appPath(bundleId: String, fallbackPath: String? = nil) -> String? {
    let key = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    if !key.isEmpty {
      let now = ProcessInfo.processInfo.systemUptime
      let cached: (hit: Bool, path: String?) = lock.withLock { guard let e = cache[key], now < e.expiresAt else { return (false, nil) }; return (true, e.path) }
      if cached.hit { return cached.path ?? fallbackPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } }
      let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: key)?.path
      lock.withLock { if cache.count > 256 { cache.removeAll() }; cache[key] = (resolved, now + (resolved != nil ? 300.0 : 30.0)) }
      if let resolved { return resolved }
    }
    return fallbackPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
  }

  static func isInstalled(bundleId: String, fallbackPath: String? = nil) -> Bool { appPath(bundleId: bundleId, fallbackPath: fallbackPath) != nil }

  static func openOrActivate(bundleId: String, fallbackPath: String? = nil) {
    if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first { running.activate(options: []); return }
    if let path = appPath(bundleId: bundleId, fallbackPath: fallbackPath) { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init()) }
  }
}

// MARK: - Shared View Modifiers & Composable UI Primitives

extension View {
  func stageGlass<S: InsettableShape>(_ shape: S, palette: StagePalette, fill: Color?, material: Bool, border: Color?, lineWidth: CGFloat) -> some View {
    self.background { if material { shape.fill(.ultraThinMaterial) } }.background(fill ?? palette.panelBg, in: shape).overlay(shape.strokeBorder(border ?? palette.rimBorder, lineWidth: lineWidth))
  }
  func stageCapsule(palette: StagePalette, fill: Color? = nil, material: Bool = false, border: Color? = nil, lineWidth: CGFloat = 1) -> some View { stageGlass(Capsule(), palette: palette, fill: fill ?? palette.cardElevatedBg, material: material, border: border, lineWidth: lineWidth) }
  func stageSurface(palette: StagePalette, radius: CGFloat = 12, fill: Color? = nil, material: Bool = false, border: Color? = nil, lineWidth: CGFloat = 1) -> some View { stageGlass(RoundedRectangle(cornerRadius: radius, style: .continuous), palette: palette, fill: fill, material: material, border: border, lineWidth: lineWidth) }
  func stageIconCircle(palette: StagePalette, size: CGFloat = 24, fill: Color? = nil, border: Bool = false) -> some View { frame(width: size, height: size).background(fill ?? palette.inputBg, in: Circle()).overlay { if border { Circle().strokeBorder(palette.rimBorder, lineWidth: 0.85) } } }
  func stagePill(fg: Color, bg: Color, size: CGFloat = 10.5, weight: Font.Weight = .medium, design: Font.Design = .default, hPad: CGFloat = 8, vPad: CGFloat = 3.5) -> some View { font(.system(size: size, weight: weight, design: design)).foregroundColor(fg).padding(.horizontal, hPad).padding(.vertical, vPad).background(bg, in: Capsule()) }
  func stageKeyBadge(palette: StagePalette, radius: CGFloat = 5) -> some View { font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(palette.textPrimary).padding(.horizontal, 5.5).padding(.vertical, 2).background(palette.cardElevatedBg, in: RoundedRectangle(cornerRadius: radius)).overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(palette.rimBorder, lineWidth: 0.7)) }
}

struct TrafficLightsView: View {
  var spacing: CGFloat = 8; var canClose = true; var minimizeSymbol = "minus"
  var closeHelp: String; var minimizeHelp: String; var zoomHelp: String
  let onClose: () -> Void; let onMinimize: () -> Void; let onZoom: () -> Void
  @State private var hovering = false

  var body: some View {
    HStack(spacing: spacing) {
      light(Color(red: 1.0, green: 0.373, blue: 0.341), "xmark", 6.5, canClose, closeHelp, onClose)
      light(Color(red: 0.996, green: 0.737, blue: 0.180), minimizeSymbol, 6.5, true, minimizeHelp, onMinimize)
      light(Color(red: 0.157, green: 0.784, blue: 0.251), "arrow.up.left.and.arrow.down.right", 6.0, true, zoomHelp, onZoom)
    }.fixedSize().onHover { hovering = $0 }
  }

  private func light(_ color: Color, _ symbol: String, _ size: CGFloat, _ enabled: Bool, _ help: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      ZStack {
        Circle().fill(enabled ? color : Color.gray.opacity(0.35)).overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
        if hovering && enabled { Image(systemName: symbol).font(.system(size: size, weight: .bold)).foregroundColor(Color.black.opacity(0.62)) }
      }.frame(width: 12, height: 12).contentShape(Circle())
    }.buttonStyle(.plain).disabled(!enabled).help(help)
  }
}

struct StageDisplayPickerMenu<TriggerLabel: View>: View {
  @ObservedObject var store: MissionStore
  var includeCycleAction = false; var hideIndicator = false
  @ViewBuilder let label: (_ matchedDisplay: StageDisplayDescriptor?) -> TriggerLabel
  var body: some View {
    let matched = store.preferredStageDisplayMatch()
    let menu = Menu {
      Button { store.setStageDisplayPreference(nil) } label: { HStack { Text("跟随空间主窗"); if store.stageDisplayPreferenceKey.isEmpty { Image(systemName: "checkmark") } } }
      if !store.availableDisplays.isEmpty {
        Divider()
        ForEach(store.availableDisplays) { d in
          Button { store.setStageDisplayPreference(d) } label: {
            HStack { Text(d.displayLabel + (store.stageDisplayPreferenceKey.isEmpty && d.id == store.activeStageDisplayID ? " · 当前" : "")); if matched?.id == d.id { Image(systemName: "checkmark") } }
          }
        }
      }
      if includeCycleAction { Divider(); Button { store.cycleStageDisplay() } label: { Label("切换到下一块屏幕", systemImage: "arrow.triangle.2.circlepath") } }
    } label: { label(matched) }.menuStyle(.borderlessButton).fixedSize()
    if hideIndicator { menu.menuIndicator(.hidden) } else { menu }
  }
}

struct DrawerShell<Trailing: View, Content: View>: View {
  let palette: StagePalette; let width: CGFloat; var cornerRadius: CGFloat = 24
  let title: String; var icon: String? = nil; var onClose: (() -> Void)? = nil
  @ViewBuilder let trailing: () -> Trailing; @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        if let icon { Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundColor(palette.accent) }
        Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
        Spacer(); trailing()
        if let onClose {
          Button(action: onClose) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundColor(palette.textSecondary).stageIconCircle(palette: palette, size: 24)
          }.buttonStyle(.plain)
        }
      }.padding(.horizontal, 13).padding(.vertical, 12)
      Divider().overlay(palette.rimBorder)
      content()
    }.frame(width: width).stageSurface(palette: palette, radius: cornerRadius, fill: palette.panelBg, material: true)
  }
}

extension DrawerShell where Trailing == EmptyView {
  init(palette: StagePalette, width: CGFloat, cornerRadius: CGFloat = 24, title: String, icon: String? = nil, onClose: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) {
    self.init(palette: palette, width: width, cornerRadius: cornerRadius, title: title, icon: icon, onClose: onClose, trailing: { EmptyView() }, content: content)
  }
}

struct QuotaRingView: View {
  let fraction: Double; let color: Color; var diameter: CGFloat = 30; var lineWidth: CGFloat = 3
  var dashed = false; var centerText: String? = nil; var centerColor: Color = .primary
  var body: some View {
    let clamped = fraction.isFinite ? max(0.015, min(1.0, fraction)) : 0.015
    ZStack {
      Circle().stroke(Color.primary.opacity(0.11), lineWidth: lineWidth)
      if dashed { Circle().stroke(color, style: StrokeStyle(lineWidth: max(2, lineWidth - 1), dash: [3, 3])) }
      else { Circle().trim(from: 0, to: clamped).stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)).rotationEffect(.degrees(-90)) }
      if let centerText {
        Text(centerText).font(.system(size: dashed ? 9 : 9.5, weight: dashed ? .semibold : .bold, design: .rounded)).monospacedDigit().foregroundColor(centerColor)
      }
    }.frame(width: diameter, height: diameter)
  }
}

struct SettingsCard<Content: View>: View {
  let title: String; let icon: String; let palette: StagePalette; @ViewBuilder let content: () -> Content
  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 5) {
        Image(systemName: icon).font(.system(size: 11, weight: .semibold)).foregroundColor(palette.accent)
        Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundColor(palette.textSecondary)
      }
      content()
    }.padding(11).frame(maxWidth: .infinity, alignment: .leading).stageSurface(palette: palette, radius: 12, fill: palette.cardBg, lineWidth: 0.8)
  }
}

struct SettingsToggleRow: View {
  let title: String; var subtitle: String? = nil; let palette: StagePalette; @Binding var isOn: Bool
  var body: some View {
    Toggle(isOn: $isOn) {
      VStack(alignment: .leading, spacing: 1.5) {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary)
        if let subtitle { Text(subtitle).font(.system(size: 10.5)).foregroundColor(palette.textSecondary) }
      }
    }.toggleStyle(.switch).controlSize(.small)
  }
}

struct SettingsSegmentedRow<Option: Hashable>: View {
  let title: String; let options: [(value: Option, label: String)]; let selection: Option; let palette: StagePalette; let onSelect: (Option) -> Void
  var body: some View {
    HStack {
      Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary); Spacer()
      HStack(spacing: 4) {
        ForEach(options, id: \.value) { opt in
          let active = opt.value == selection
          Button(opt.label) { onSelect(opt.value) }.buttonStyle(.plain)
            .stagePill(fg: active ? palette.onAccent : palette.textSecondary, bg: active ? palette.accent : palette.inputBg, size: 11, weight: active ? .semibold : .medium, hPad: 10, vPad: 4.5)
        }
      }
    }
  }
}

struct PopoverHeader<Trailing: View>: View {
  let title: String; var badge: (text: String, color: Color)? = nil; var subtitle: String? = nil
  var appBundleId: String? = nil; var fallbackName = ""; @ViewBuilder let trailing: () -> Trailing
  var body: some View {
    HStack(spacing: 8) {
      if let bid = appBundleId { RealAppIconView(appPath: AppBundleLocator.appPath(bundleId: bid), bundleId: bid, fallbackName: fallbackName, size: 22, cornerRadius: 6) }
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 6) {
          Text(title).font(.system(size: 13, weight: .semibold))
          if let badge { Text(badge.text).stagePill(fg: badge.color, bg: Color.primary.opacity(0.06), size: 10, hPad: 6, vPad: 1.5) }
        }
        if let subtitle { Text(subtitle).font(.system(size: 10.5)).foregroundColor(.secondary) }
      }
      Spacer(); trailing()
    }
  }
}

struct MetricDockCard<Leading: View>: View {
  let palette: StagePalette; let tint: Color; let primary: String
  var primaryColor: Color? = nil; var primaryBadge: String? = nil; var secondary: String? = nil; var secondaryMaxWidth: CGFloat? = nil
  @ViewBuilder let leading: () -> Leading
  var body: some View {
    HStack(spacing: 8) {
      leading()
      VStack(alignment: .leading, spacing: 0.5) {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
          Text(primary).font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit().foregroundColor(primaryColor ?? palette.textPrimary)
          if let primaryBadge { Text(primaryBadge).font(.system(size: 9, weight: .semibold)).foregroundColor(palette.textSecondary) }
        }
        if let secondary {
          Text(secondary).font(.system(size: 9.5)).foregroundColor(palette.textSecondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: secondaryMaxWidth, alignment: .leading)
        }
      }
    }.modifier(WidgetChip(palette: palette, tint: tint, height: 40))
  }
}

struct FlClashModeStrip: View {
  let currentMode: String; let palette: StagePalette
  var labels: [(key: String, title: String)] = [("rule", "规则 Rule"), ("global", "全局 Global"), ("direct", "直连 Direct")]
  let onSelect: (String) -> Void
  var body: some View {
    HStack(spacing: 6) {
      ForEach(labels, id: \.key) { item in
        let active = currentMode.lowercased() == item.key
        Button(item.title) { onSelect(item.key) }.buttonStyle(.plain)
          .stagePill(fg: active ? palette.onAccent : palette.textPrimary, bg: active ? palette.accent : palette.inputBg, size: 10.5, weight: active ? .semibold : .medium, hPad: 9, vPad: 4)
      }
    }
  }
}

// MARK: - Unified Continuous-Phase Horizontal Marquee (BUG-065 / BUG-066 / INV-040b)

private struct MarqueeWidthKey: PreferenceKey {
  static var defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { let n = nextValue(); if n > 0 { value = n } }
}

private final class MarqueePhaseDriver {
  private var phase = 0.0, lastTick: Double? = nil
  func currentPhase(cycle: Double) -> Double { (cycle.isFinite && cycle >= 1 && phase.isFinite && phase >= 0) ? phase.truncatingRemainder(dividingBy: cycle) : 0 }
  func pause() { lastTick = nil }
  func advance(now: Double, cycle: Double, speed: Double, running: Bool) -> Double {
    guard running, cycle.isFinite, cycle >= 1 else { lastTick = nil; return currentPhase(cycle: cycle) }
    let dt = (lastTick.flatMap { (now.isFinite && $0.isFinite && now >= $0) ? min(0.25, now - $0) : nil }) ?? 0
    lastTick = now.isFinite ? now : nil
    phase = advanceMarqueePhase(phase: phase, dt: dt, cycle: cycle, speed: speed)
    return phase
  }
}

struct HorizontalMarqueeView<Content: View>: View {
  let width: CGFloat; let height: CGFloat; var gap: CGFloat = 24; var speed: CGFloat = 28
  let signature: String; let isSpatialMode: Bool; var alwaysMarquee = true; var pauseOnHover = false
  var onTapTrackX: ((CGFloat) -> Void)? = nil
  @ViewBuilder let content: (_ isPrimaryCopy: Bool) -> Content

  @State private var contentWidth: CGFloat = 0
  @State private var phaseDriver = MarqueePhaseDriver()
  @State private var isHovered = false; @State private var appActive = NSApp?.isActive ?? true; @State private var screenAsleep = false

  var body: some View {
    let viewW = width.isFinite ? min(100_000, max(1, width)) : 140
    let safeGap = gap.isFinite ? max(0, gap) : 24
    let safeSpeed = (speed.isFinite && speed > 0) ? min(240, max(8, speed)) : 28
    let frame = computeMarqueeFrame(viewportWidth: Double(viewW), contentWidth: Double(contentWidth),
                                    gap: Double(safeGap), elapsed: 0, speed: Double(safeSpeed), alwaysMarquee: alwaysMarquee)
    let overflow = contentWidth > viewW + 4
    let shouldScroll = frame.shouldScroll && !(pauseOnHover && isHovered) && !(screenAsleep || (isSpatialMode && !appActive))
    let cycle = CGFloat(frame.cycleWidth)
    let repeatCount = max(1, frame.repeatCount)
    let fadeFrac = min(0.10, max(0.008, 18.0 / viewW))

    let base = Group {
      if pauseOnHover && isHovered {
        if overflow { ScrollView(.horizontal, showsIndicators: false) { measuredCopy(true) } }
        else { measuredCopy(true).frame(maxWidth: viewW, alignment: .leading) }
      } else if shouldScroll {
        TimelineView(.animation(minimumInterval: nil, paused: !shouldScroll)) { ctx in
          let phase = phaseDriver.advance(now: ctx.date.timeIntervalSinceReferenceDate, cycle: Double(cycle), speed: Double(safeSpeed), running: shouldScroll)
          ZStack(alignment: .leading) {
            HStack(spacing: safeGap) { ForEach(0..<repeatCount, id: \.self) { measuredCopy($0 == 0) } }
              .fixedSize(horizontal: true, vertical: false)
              .offset(x: -CGFloat(phase))
          }.frame(width: viewW, height: height, alignment: .leading).clipped().mask(edgeFadeMask(fadeFrac))
        }
      } else {
        measuredCopy(true).fixedSize(horizontal: true, vertical: false)
          .frame(width: viewW, height: height, alignment: .leading).clipped()
          .mask { if alwaysMarquee { edgeFadeMask(fadeFrac) } else { Rectangle() } }
      }
    }
    .frame(width: viewW, height: height, alignment: .leading).clipped()
    .opacity(!pauseOnHover ? (isHovered ? 1.0 : 0.94) : 1.0)
    .animation(pauseOnHover ? .easeInOut(duration: 0.16) : nil, value: isHovered)
    .onHover { h in isHovered = h; if pauseOnHover && h { phaseDriver.pause() } }
    .onPreferenceChange(MarqueeWidthKey.self) { w in
      if w > 0, (contentWidth == 0 || abs(w - contentWidth) > 1.0) { contentWidth = w }
    }
    .onAppear { appActive = NSApp?.isActive ?? true }
    .onDisappear { phaseDriver.pause() }
    .onChange(of: shouldScroll) { _, active in if !active { phaseDriver.pause() } }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in appActive = true }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in appActive = false; if isSpatialMode { phaseDriver.pause() } }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in screenAsleep = true; phaseDriver.pause() }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in screenAsleep = false }

    if let onTapTrackX {
      base.contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { val in
        let curPhase = shouldScroll ? phaseDriver.currentPhase(cycle: Double(cycle)) : 0
        onTapTrackX(CGFloat(marqueeTrackX(tapX: Double(val.location.x), phase: curPhase, cycle: Double(cycle))))
      })
    } else { base }
  }

  private func measuredCopy(_ primary: Bool) -> some View {
    content(primary).background { if primary { GeometryReader { Color.clear.preference(key: MarqueeWidthKey.self, value: $0.size.width) } } }
  }

  private func edgeFadeMask(_ f: CGFloat) -> LinearGradient {
    LinearGradient(stops: [
      .init(color: .clear, location: 0), .init(color: .black.opacity(0.45), location: f * 0.45), .init(color: .black, location: f),
      .init(color: .black, location: 1 - f), .init(color: .black.opacity(0.45), location: 1 - f * 0.45), .init(color: .clear, location: 1),
    ], startPoint: .leading, endPoint: .trailing)
  }
}

// MARK: - Window Occlusion Observer, Base NSView & Looping Player Box

final class WindowOcclusionObserver {
  private weak var observedWindow: NSWindow?
  private var winToken: NSObjectProtocol?, extraTokens: [(NotificationCenter, NSObjectProtocol)] = []
  private let onChange: () -> Void
  private(set) var appActive = NSApp?.isActive ?? true, screenAsleep = false

  init(watchAppActive: Bool = false, watchScreenSleep: Bool = false, onChange: @escaping () -> Void) {
    self.onChange = onChange
    if watchAppActive {
      let nc = NotificationCenter.default
      extraTokens.append((nc, nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.appActive = true; self?.onChange() }))
      extraTokens.append((nc, nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.appActive = false; self?.onChange() }))
    }
    if watchScreenSleep {
      let ws = NSWorkspace.shared.notificationCenter
      extraTokens.append((ws, ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.screenAsleep = true; self?.onChange() }))
      extraTokens.append((ws, ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.screenAsleep = false; self?.onChange() }))
    }
  }
  func attach(to window: NSWindow?) {
    guard observedWindow !== window else { return }
    if let winToken { NotificationCenter.default.removeObserver(winToken); self.winToken = nil }
    observedWindow = window
    if let window { winToken = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in self?.onChange() } }
  }
  var isWindowVisible: Bool { observedWindow.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }
  func invalidate() { attach(to: nil); for (c, t) in extraTokens { c.removeObserver(t) }; extraTokens.removeAll() }
  deinit { invalidate() }
}

class NonInteractiveObservedNSView: NSView {
  fileprivate var observer: WindowOcclusionObserver?
  init(frame: NSRect = .zero, watchAppActive: Bool = false, watchScreenSleep: Bool = false) {
    super.init(frame: frame); observer = WindowOcclusionObserver(watchAppActive: watchAppActive, watchScreenSleep: watchScreenSleep) { [weak self] in self?.onActivityChanged() }
  }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); observer?.attach(to: window); onActivityChanged() }
  func onActivityChanged() {}
}

private final class LoopingPlayerBox {
  let player = AVQueuePlayer(); private var looper: AVPlayerLooper?; private(set) var currentURL: URL?
  init() { player.isMuted = true; player.preventsDisplaySleepDuringVideoPlayback = false; player.allowsExternalPlayback = false; player.actionAtItemEnd = .advance }
  func load(url: URL) { guard url != currentURL else { return }; currentURL = url; looper?.disableLooping(); player.removeAllItems(); looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url)) }
  func setPlaying(_ playing: Bool) { if playing && currentURL != nil { if player.rate == 0 { player.play() } } else { player.pause() } }
  func stop() { player.pause(); looper?.disableLooping(); looper = nil; player.removeAllItems(); currentURL = nil }
}

// MARK: - Ambient Background & Static Video Frame Cache (BUG-049)

struct AmbientNatureBackgroundView: View {
  let theme: ThemeTone; let animated: Bool; private let palette: StagePalette
  init(theme: ThemeTone, animated: Bool = true) { self.theme = theme; self.animated = animated; self.palette = StagePalette(theme: theme) }
  private var videoURL: URL? { Bundle.main.url(forResource: theme == .dusk ? "bg-dusk" : "bg-dawn", withExtension: "mp4") }

  var body: some View {
    ZStack {
      LinearGradient(colors: [palette.canvasTop, palette.canvasBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
      if let videoURL {
        if animated { LoopingVideoBackground(url: videoURL) } else { StaticVideoFrameView(url: videoURL) }
      } else {
        RadialGradient(colors: [palette.accent.opacity(theme == .dusk ? 0.16 : 0.13), .clear], center: UnitPoint(x: 0.78, y: 0.18), startRadius: 20, endRadius: 560)
        RadialGradient(colors: [(theme == .dusk ? Color(red: 0.30, green: 0.52, blue: 0.85) : Color(red: 0.56, green: 0.74, blue: 0.60)).opacity(0.12), .clear], center: UnitPoint(x: 0.18, y: 0.82), startRadius: 20, endRadius: 520)
      }
    }.ignoresSafeArea()
  }
}

@MainActor
enum StaticVideoFrameCache {
  private static var cache: [URL: NSImage] = [:]
  private static var waiters: [URL: [@MainActor (NSImage?) -> Void]] = [:]

  static func image(for url: URL) -> NSImage? { cache[url] }
  static func resetForTesting() { cache.removeAll(); waiters.removeAll() }

  static func loadIfNeeded(for url: URL, loader: (@Sendable (URL) async -> NSImage?)? = nil, completion: @escaping @MainActor (NSImage?) -> Void) {
    if let cached = cache[url] { completion(cached); return }
    if waiters[url] != nil { waiters[url]?.append(completion); return }
    waiters[url] = [completion]
    let decode = loader ?? defaultDecodeFrame
    Task.detached(priority: .utility) {
      let img = await decode(url)
      await MainActor.run {
        if let img { cache[url] = img }
        for cb in waiters.removeValue(forKey: url) ?? [] { cb(img) }
      }
    }
  }

  private static let defaultDecodeFrame: @Sendable (URL) async -> NSImage? = { url in
    let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    gen.appliesPreferredTrackTransform = true; gen.maximumSize = CGSize(width: 2560, height: 1600)
    guard let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
  }
}

private struct StaticVideoFrameView: View {
  let url: URL
  @State private var image: NSImage? = nil; @State private var loadedURL: URL? = nil
  var body: some View {
    GeometryReader { geo in
      if let img = (loadedURL == url ? image : nil) ?? StaticVideoFrameCache.image(for: url) {
        Image(nsImage: img).resizable().aspectRatio(contentMode: .fill).frame(width: geo.size.width, height: geo.size.height).clipped()
      } else { Color.clear }
    }.task(id: url) {
      if let cached = StaticVideoFrameCache.image(for: url) { image = cached; loadedURL = url }
      else { image = nil; loadedURL = nil; StaticVideoFrameCache.loadIfNeeded(for: url) { if let loaded = $0 { image = loaded; loadedURL = url } } }
    }
  }
}

// MARK: - Looping Video & Shared Stage Bar Dynamic Backdrop (BUG-050)

struct LoopingVideoBackground: NSViewRepresentable {
  let url: URL
  func makeNSView(context: Context) -> LoopingVideoBackgroundNSView { let v = LoopingVideoBackgroundNSView(); v.configure(url: url); return v }
  func updateNSView(_ v: LoopingVideoBackgroundNSView, context: Context) { v.configure(url: url) }
  static func dismantleNSView(_ v: LoopingVideoBackgroundNSView, coordinator: ()) { v.tearDown() }
}

final class LoopingVideoBackgroundNSView: NonInteractiveObservedNSView {
  private let playerLayer = AVPlayerLayer()
  private let box = LoopingPlayerBox()

  init() {
    super.init(frame: .zero, watchAppActive: true)
    playerLayer.player = box.player; playerLayer.videoGravity = .resizeAspectFill; playerLayer.backgroundColor = NSColor.clear.cgColor
    layer = playerLayer; wantsLayer = true
  }
  func configure(url: URL) { box.load(url: url); onActivityChanged() }
  func tearDown() { observer?.invalidate(); box.stop(); playerLayer.player = nil }
  override func onActivityChanged() { box.setPlaying((observer?.appActive ?? false) && (observer?.isWindowVisible ?? false)) }
}

  @MainActor
  final class SharedStageBarVideoPlayer {
    static let shared = SharedStageBarVideoPlayer()
    private struct HolderEntry { weak var holder: AnyObject?; var visible: Bool }
    private let box = LoopingPlayerBox(); private var holders: [ObjectIdentifier: HolderEntry] = [:], sleepObserver: WindowOcclusionObserver?
    var activeHolderCount: Int { pruneDeadHolders(); return holders.count }
    private init() { sleepObserver = WindowOcclusionObserver(watchScreenSleep: true) { [weak self] in self?.updatePlayback() } }
    func pruneDeadHolders() { let b = holders.count; holders = holders.filter { $0.value.holder != nil }; if holders.isEmpty && b > 0 { box.stop() } else if holders.count != b { updatePlayback() } }
    func attach(holder: AnyObject, url: URL, visible: Bool) -> AVQueuePlayer { pruneDeadHolders(); holders[ObjectIdentifier(holder)] = HolderEntry(holder: holder, visible: visible); box.load(url: url); updatePlayback(); return box.player }
    func updateVisibility(holder: AnyObject, visible: Bool) { pruneDeadHolders(); let id = ObjectIdentifier(holder); if holders[id] != nil { holders[id] = HolderEntry(holder: holder, visible: visible) }; updatePlayback() }
    func detach(holderId: ObjectIdentifier) { holders.removeValue(forKey: holderId); pruneDeadHolders(); if holders.isEmpty { box.stop() } else { updatePlayback() } }
    private func updatePlayback() { box.setPlaying(!(sleepObserver?.screenAsleep ?? false) && holders.values.contains { $0.holder != nil && $0.visible }) }
  }

enum StageBarVideoEdge { case top, bottom }

private struct StageBarVideoSliceView: NSViewRepresentable {
  let url: URL; let edge: StageBarVideoEdge
  func makeNSView(context: Context) -> StageBarVideoSliceNSView { let v = StageBarVideoSliceNSView(); v.configure(url: url, edge: edge); return v }
  func updateNSView(_ v: StageBarVideoSliceNSView, context: Context) { v.configure(url: url, edge: edge) }
  static func dismantleNSView(_ v: StageBarVideoSliceNSView, coordinator: ()) { v.tearDown() }
}

private final class StageBarVideoSliceNSView: NonInteractiveObservedNSView {
  private let playerLayer = AVPlayerLayer()
  private var edge: StageBarVideoEdge = .top
  private var currentURL: URL?

  init() {
    super.init(frame: .zero)
    wantsLayer = true; layer?.masksToBounds = true
    playerLayer.videoGravity = .resizeAspectFill; playerLayer.backgroundColor = NSColor.clear.cgColor
    layer?.addSublayer(playerLayer)
  }

  deinit {
    let id = ObjectIdentifier(self)
    Task { @MainActor in SharedStageBarVideoPlayer.shared.detach(holderId: id) }
  }

  func configure(url: URL, edge: StageBarVideoEdge) {
    let changed = (self.edge != edge); self.edge = edge
    let visible = observer?.isWindowVisible ?? false
    if url != currentURL || playerLayer.player == nil {
      currentURL = url; playerLayer.player = SharedStageBarVideoPlayer.shared.attach(holder: self, url: url, visible: visible)
    } else { SharedStageBarVideoPlayer.shared.updateVisibility(holder: self, visible: visible) }
    if changed { needsLayout = true }
  }

  func tearDown() { observer?.invalidate(); currentURL = nil; playerLayer.player = nil; SharedStageBarVideoPlayer.shared.detach(holderId: ObjectIdentifier(self)) }

  override func onActivityChanged() { SharedStageBarVideoPlayer.shared.updateVisibility(holder: self, visible: observer?.isWindowVisible ?? false) }

  override func layout() {
    super.layout()
    CATransaction.begin(); CATransaction.setDisableActions(true)
    let w = max(1, bounds.width), h = max(1, bounds.height), fullH = max(h, w * (900.0 / 1440.0))
    playerLayer.frame = CGRect(x: 0, y: (edge == .top) ? (isFlipped ? 0 : h - fullH) : (isFlipped ? h - fullH : 0), width: w, height: fullH)
    CATransaction.commit()
  }
}

struct StageBarDynamicBackdropView: View {
  let theme: ThemeTone; let edge: StageBarVideoEdge
  private var videoURL: URL? { Bundle.main.url(forResource: theme == .dusk ? "bg-dusk" : "bg-dawn", withExtension: "mp4") }
  var body: some View {
    let palette = StagePalette(theme: theme)
    ZStack {
      LinearGradient(colors: [palette.canvasTop, palette.canvasBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
      if let videoURL { StageBarVideoSliceView(url: videoURL, edge: edge) }
      (theme == .dusk ? Color(red: 0.055, green: 0.065, blue: 0.10) : Color(red: 0.985, green: 0.976, blue: 0.955)).opacity(0.46)
    }
  }
}

// MARK: - Pinned App GPU Conic Shimmer Border

struct PinShimmerBorderView: NSViewRepresentable {
  let tint: Color; let lineWidth: CGFloat; let cornerRadius: CGFloat?; let isPrimary: Bool; let isDark: Bool; let animated: Bool
  func makeNSView(context: Context) -> PinShimmerBorderNSView { let v = PinShimmerBorderNSView(); updateNSView(v, context: context); return v }
  func updateNSView(_ v: PinShimmerBorderNSView, context: Context) {
    v.configure(tint: NSColor(tint), lineWidth: lineWidth, cornerRadius: cornerRadius, isPrimary: isPrimary, isDark: isDark, animated: animated)
  }
  static func dismantleNSView(_ v: PinShimmerBorderNSView, coordinator: ()) { v.tearDown() }
}

final class PinShimmerBorderNSView: NonInteractiveObservedNSView {
  private let conicLayer = CAGradientLayer()
  private let maskLayer = CAShapeLayer()
  private var lineWidth: CGFloat = 1.6, customCornerRadius: CGFloat? = nil
  private var isPrimary = true, isDark = true, animated = true, lastAnimDuration: Double = 0

  init() {
    super.init(frame: .zero, watchScreenSleep: true)
    wantsLayer = true; layer?.masksToBounds = false
    conicLayer.type = .conic; conicLayer.startPoint = CGPoint(x: 0.5, y: 0.5); conicLayer.endPoint = CGPoint(x: 1, y: 0.5)
    conicLayer.locations = [0, 0.28, 0.42, 0.50, 0.58, 0.72, 1]; layer?.addSublayer(conicLayer)
    maskLayer.fillColor = nil; maskLayer.strokeColor = NSColor.white.cgColor; layer?.mask = maskLayer
  }

  func configure(tint: NSColor, lineWidth: CGFloat, cornerRadius: CGFloat?, isPrimary: Bool, isDark: Bool, animated: Bool) {
    self.lineWidth = lineWidth; self.customCornerRadius = cornerRadius
    self.isPrimary = isPrimary; self.isDark = isDark; self.animated = animated
    let base = tint.usingColorSpace(.sRGB) ?? tint
    let hi = isDark ? NSColor(srgbRed: 1, green: 0.96, blue: 0.84, alpha: isPrimary ? 1 : 0.88) : NSColor(srgbRed: 1, green: 0.94, blue: 0.76, alpha: isPrimary ? 1 : 0.90)
    let lo = base.withAlphaComponent(isDark ? 0.18 : 0.24).cgColor, mid = base.withAlphaComponent(isDark ? 0.42 : 0.50).cgColor, br = base.withAlphaComponent(isDark ? 0.88 : 0.90).cgColor
    conicLayer.colors = [lo, mid, br, hi.cgColor, br, mid, lo]
    needsLayout = true; onActivityChanged()
  }

  func tearDown() { conicLayer.removeAnimation(forKey: "pinShimmerSpin"); observer?.invalidate() }

  override func layout() {
    super.layout()
    CATransaction.begin(); CATransaction.setDisableActions(true)
    let rect = bounds.insetBy(dx: lineWidth * 0.5, dy: lineWidth * 0.5)
    if rect.width > 1 && rect.height > 1 {
      let r = min(customCornerRadius ?? (rect.height * 0.5), min(rect.width, rect.height) * 0.5)
      maskLayer.frame = bounds; maskLayer.lineWidth = lineWidth; maskLayer.path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
    } else { maskLayer.path = nil }
    let side = ceil(hypot(bounds.width, bounds.height)) + 8
    conicLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side); conicLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    CATransaction.commit()
  }

  override func onActivityChanged() {
    if animated && !(observer?.screenAsleep ?? false) && (observer?.isWindowVisible ?? false) {
      let dur = isPrimary ? 4.8 : 6.4
      if conicLayer.animation(forKey: "pinShimmerSpin") == nil || abs(lastAnimDuration - dur) > 0.01 {
        lastAnimDuration = dur
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = 0.0; anim.toValue = (isFlipped ? 1.0 : -1.0) * Double.pi * 2.0
        anim.duration = dur; anim.repeatCount = .infinity; anim.isRemovedOnCompletion = false
        anim.timingFunction = CAMediaTimingFunction(name: .linear); conicLayer.add(anim, forKey: "pinShimmerSpin")
      }
    } else { conicLayer.removeAnimation(forKey: "pinShimmerSpin"); lastAnimDuration = 0 }
  }
}
