import AVFoundation
import AppKit
import SwiftUI

struct StagePalette {
  struct RGBA: Equatable, Sendable {
    let r, g, b, a: Double
    init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) { (self.r, self.g, self.b, self.a) = (r, g, b, a) }
    var color: Color { Color(red: r, green: g, blue: b).opacity(a) }
  }
  struct Tokens: Equatable, Sendable {
    let canvasTop, canvasBottom, panelBg, cardBg, cardElevatedBg, inputBg, rimBorder, rimHighlight: RGBA
    let textPrimary, textSecondary, textMuted, accent, onAccent, liveGreen, urgentAmber, dangerRed, ribbonSelectTint, ribbonPinTint: RGBA
  }
  private static func c(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> RGBA { RGBA(r, g, b, a) }
  static let duskTokens = Tokens(
    canvasTop: c(0.043, 0.051, 0.075), canvasBottom: c(0.063, 0.074, 0.106), panelBg: c(0.078, 0.088, 0.122, 0.86), cardBg: c(0.102, 0.114, 0.154, 0.84),
    cardElevatedBg: c(0.124, 0.137, 0.182, 0.92), inputBg: c(0, 0, 0, 0.28), rimBorder: c(1, 1, 1, 0.14), rimHighlight: c(1, 1, 1, 0.28),
    textPrimary: c(0.969, 0.965, 0.953), textSecondary: c(0.745, 0.761, 0.808), textMuted: c(0.569, 0.592, 0.651), accent: c(0.925, 0.757, 0.510),
    onAccent: c(0.067, 0.059, 0.047), liveGreen: c(0.286, 0.855, 0.569), urgentAmber: c(0.976, 0.690, 0.302), dangerRed: c(0.980, 0.443, 0.420),
    ribbonSelectTint: c(0.376, 0.804, 1.000), ribbonPinTint: c(0.988, 0.749, 0.294))
  static let dawnTokens = Tokens(
    canvasTop: c(0.973, 0.965, 0.949), canvasBottom: c(0.941, 0.929, 0.906), panelBg: c(0.990, 0.986, 0.978, 0.88), cardBg: c(1.000, 0.996, 0.988, 0.86),
    cardElevatedBg: c(1.000, 1.000, 0.996, 0.94), inputBg: c(0, 0, 0, 0.045), rimBorder: c(0, 0, 0, 0.085), rimHighlight: c(1, 1, 1, 0.92),
    textPrimary: c(0.098, 0.102, 0.122), textSecondary: c(0.310, 0.314, 0.341), textMuted: c(0.400, 0.404, 0.431), accent: c(0.576, 0.329, 0.071),
    onAccent: c(1.000, 0.996, 0.988), liveGreen: c(0.059, 0.451, 0.239), urgentAmber: c(0.592, 0.318, 0.008), dangerRed: c(0.737, 0.149, 0.141),
    ribbonSelectTint: c(0.047, 0.376, 0.745), ribbonPinTint: c(0.584, 0.322, 0.012))
  static func tokens(for theme: ThemeTone) -> Tokens { theme == .dusk ? duskTokens : dawnTokens }
  static func forTheme(_ theme: ThemeTone) -> StagePalette { StagePalette(theme: theme) }
  let theme: ThemeTone; var tokens: Tokens { Self.tokens(for: theme) }; var isDark: Bool { theme == .dusk }
  var canvasTop: Color { tokens.canvasTop.color }; var canvasBottom: Color { tokens.canvasBottom.color }; var panelBg: Color { tokens.panelBg.color }; var cardBg: Color { tokens.cardBg.color }
  var cardElevatedBg: Color { tokens.cardElevatedBg.color }; var inputBg: Color { tokens.inputBg.color }; var rimBorder: Color { tokens.rimBorder.color }; var rimHighlight: Color { tokens.rimHighlight.color }
  var textPrimary: Color { tokens.textPrimary.color }; var textSecondary: Color { tokens.textSecondary.color }; var textMuted: Color { tokens.textMuted.color }; var accent: Color { tokens.accent.color }
  var onAccent: Color { tokens.onAccent.color }; var accentSoft: Color { accent.opacity(isDark ? 0.18 : 0.13) }; var liveGreen: Color { tokens.liveGreen.color }; var urgentAmber: Color { tokens.urgentAmber.color }
  var dangerRed: Color { tokens.dangerRed.color }; var ribbonSelectTint: Color { tokens.ribbonSelectTint.color }; var ribbonPinTint: Color { tokens.ribbonPinTint.color }
}

enum StageMotion {
  static let quick = Animation.spring(response: 0.24, dampingFraction: 0.84), smooth = Animation.spring(response: 0.32, dampingFraction: 0.82), gentle = Animation.spring(response: 0.40, dampingFraction: 0.86)
  static func spring(_ anim: Animation, reduceMotion: Bool) -> Animation? { reduceMotion ? nil : anim }
}
enum AppBundleLocator {
  private static let lock = NSLock(); private static var cache: [String: (path: String?, exp: TimeInterval)] = [:]
  static func invalidateCache() { lock.withLock { cache.removeAll() } }
  static func appPath(bundleId: String, fallbackPath: String? = nil) -> String? {
    let key = bundleId.trimmingCharacters(in: .whitespacesAndNewlines), fb = { fallbackPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } }
    guard !key.isEmpty else { return fb() }
    let now = ProcessInfo.processInfo.systemUptime
    if let hit: String? = lock.withLock({ guard let e = cache[key], now < e.exp else { return nil }; return e.path }) { return hit ?? fb() }
    let res = NSWorkspace.shared.urlForApplication(withBundleIdentifier: key)?.path
    lock.withLock { if cache.count > 256 { cache.removeAll() }; cache[key] = (res, now + (res != nil ? 300 : 30)) }; return res ?? fb()
  }
  static func isInstalled(bundleId: String, fallbackPath: String? = nil) -> Bool { appPath(bundleId: bundleId, fallbackPath: fallbackPath) != nil }
  static func openOrActivate(bundleId: String, fallbackPath: String? = nil) {
    if let r = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first { r.activate(options: []); return }
    if let p = appPath(bundleId: bundleId, fallbackPath: fallbackPath) { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: p), configuration: .init()) }
  }
}

final class BoundedIconCache<Key: Hashable, Value> {
  enum Lookup { case hit(Value), negativeHit, miss }
  let maxCapacity: Int, negativeTTLSeconds: TimeInterval
  private var values: [Key: Value] = [:], lruOrder: [Key] = [], missingExpiry: [Key: TimeInterval] = [:]
  init(maxCapacity: Int = 128, negativeTTLSeconds: TimeInterval = 30.0) { (self.maxCapacity, self.negativeTTLSeconds) = (max(1, maxCapacity), max(0, negativeTTLSeconds)) }
  var count: Int { values.count }; var negativeCount: Int { missingExpiry.count }
  func removeAll() { values.removeAll(); lruOrder.removeAll(); missingExpiry.removeAll() }
  func lookup(_ key: Key, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Lookup {
    if let v = values[key] { touch(key); return .hit(v) }
    if let exp = missingExpiry[key] { if now < exp { return .negativeHit }; missingExpiry.removeValue(forKey: key) }; return .miss
  }
  func insert(_ value: Value, forKey key: Key) {
    missingExpiry.removeValue(forKey: key); values[key] = value; touch(key)
    while values.count > maxCapacity, let victim = lruOrder.first { lruOrder.removeFirst(); values.removeValue(forKey: victim) }
  }
  func recordMissing(forKey key: Key, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    if missingExpiry.count >= maxCapacity * 2 { missingExpiry = missingExpiry.filter { $0.value > now } }
    if missingExpiry.count >= maxCapacity * 2, let k = missingExpiry.keys.first { missingExpiry.removeValue(forKey: k) }; missingExpiry[key] = now + negativeTTLSeconds
  }
  private func touch(_ key: Key) { if let i = lruOrder.firstIndex(of: key) { lruOrder.remove(at: i) }; lruOrder.append(key) }
}
enum AppIconCache {
  private static let lock = NSLock(), store = BoundedIconCache<String, NSImage>(maxCapacity: 128, negativeTTLSeconds: 30.0)
  private static var inFlight: [String: Task<NSImage?, Never>] = [:]
  static func cacheKey(appPath: String?, bundleId: String?) -> String { appPath?.isEmpty == false ? "p:\(appPath!)" : (bundleId?.isEmpty == false ? "b:\(bundleId!.lowercased())" : "") }
  static func icon(for appPath: String?, bundleId: String?) -> NSImage? {
    let k = cacheKey(appPath: appPath, bundleId: bundleId); guard !k.isEmpty else { return nil }
    if case .hit(let img) = lock.withLock({ store.lookup(k) }) { return img }; return nil
  }
  static func loadAsync(appPath: String?, bundleId: String?) async -> NSImage? {
    let k = cacheKey(appPath: appPath, bundleId: bundleId); guard !k.isEmpty else { return nil }
    let task: Task<NSImage?, Never>? = lock.withLock {
      switch store.lookup(k) {
      case .hit(let img): return Task { img }
      case .negativeHit: return nil
      case .miss:
        if let ex = inFlight[k] { return ex }
        let t = Task.detached(priority: .utility) { () -> NSImage? in
          let p = appPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? bundleId.flatMap { AppBundleLocator.appPath(bundleId: $0) }
          let img = p.map { let s = NSWorkspace.shared.icon(forFile: $0), sz = NSSize(width: 64, height: 64), o = NSImage(size: sz); o.lockFocus(); NSGraphicsContext.current?.imageInterpolation = .high; s.draw(in: NSRect(origin: .zero, size: sz), from: .zero, operation: .copy, fraction: 1); o.unlockFocus(); return o }
          lock.withLock { inFlight.removeValue(forKey: k); if let img { store.insert(img, forKey: k) } else { store.recordMissing(forKey: k) } }; return img
        }; inFlight[k] = t; return t
      }
    }; return await task?.value
  }
}

struct RealAppIconView: View {
  @Environment(\.colorScheme) private var colorScheme
  let appPath: String?, bundleId: String?, fallbackName: String; var size: CGFloat = 28, cornerRadius: CGFloat = 8
  @State private var loaded: (key: String, image: NSImage)? = nil
  var body: some View {
    let key = AppIconCache.cacheKey(appPath: appPath, bundleId: bundleId), shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let img = AppIconCache.icon(for: appPath, bundleId: bundleId) ?? (loaded?.key == key ? loaded?.image : nil), p = StagePalette(theme: colorScheme == .dark ? .dusk : .gallery)
    Group {
      if let img { Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit).frame(width: size, height: size).clipShape(shape) }
      else { ZStack { shape.fill(p.accentSoft).overlay(shape.strokeBorder(p.accent.opacity(0.42), lineWidth: 0.85)); Text(String(fallbackName.prefix(1)).uppercased()).font(.system(size: size * 0.44, weight: .semibold, design: .rounded)).foregroundColor(p.accent) }.frame(width: size, height: size) }
    }.task(id: key) { guard !key.isEmpty, AppIconCache.icon(for: appPath, bundleId: bundleId) == nil else { return }; if let i = await AppIconCache.loadAsync(appPath: appPath, bundleId: bundleId), !Task.isCancelled { loaded = (key, i) } }
  }
}
extension View {
  func stageGlass(palette: StagePalette, radius: CGFloat = 16, elevated: Bool = false) -> some View {
    let s = RoundedRectangle(cornerRadius: radius, style: .continuous)
    return background(.ultraThinMaterial, in: s).background(elevated ? palette.cardElevatedBg : palette.panelBg, in: s).overlay(s.strokeBorder(palette.rimBorder, lineWidth: 0.75))
      .overlay(s.strokeBorder(LinearGradient(colors: [palette.rimHighlight, .clear], startPoint: .top, endPoint: .center), lineWidth: 1))
      .shadow(color: Color.black.opacity(palette.isDark ? 0.34 : 0.10), radius: elevated ? 16 : 10, y: elevated ? 7 : 4)
  }
  func stageGlass<S: InsettableShape>(_ shape: S, palette: StagePalette, fill: Color?, material: Bool, border: Color?, lineWidth: CGFloat) -> some View {
    background { if material { shape.fill(.ultraThinMaterial) } }.background(fill ?? palette.panelBg, in: shape).overlay(shape.strokeBorder(border ?? palette.rimBorder, lineWidth: lineWidth))
      .overlay { if material { shape.strokeBorder(LinearGradient(colors: [palette.rimHighlight.opacity(0.55), .clear], startPoint: .top, endPoint: .center), lineWidth: 0.75) } }
  }
  func stageCapsule(palette: StagePalette, fill: Color? = nil, material: Bool = false, border: Color? = nil, lineWidth: CGFloat = 0.85) -> some View { stageGlass(Capsule(), palette: palette, fill: fill ?? palette.cardElevatedBg, material: material, border: border, lineWidth: lineWidth) }
  func stageSurface(palette: StagePalette, radius: CGFloat = 12, fill: Color? = nil, material: Bool = false, border: Color? = nil, lineWidth: CGFloat = 0.85) -> some View { stageGlass(RoundedRectangle(cornerRadius: radius, style: .continuous), palette: palette, fill: fill, material: material, border: border, lineWidth: lineWidth) }
  func stageIconCircle(palette: StagePalette, size: CGFloat = 24, fill: Color? = nil, border: Bool = false) -> some View { frame(width: size, height: size).background(fill ?? palette.inputBg, in: Circle()).overlay { if border { Circle().strokeBorder(palette.rimBorder, lineWidth: 0.75) } } }
  func stagePill(fg: Color, bg: Color, size: CGFloat = 10.5, weight: Font.Weight = .medium, design: Font.Design = .default, hPad: CGFloat = 8, vPad: CGFloat = 3.5) -> some View { font(.system(size: size, weight: weight, design: design)).foregroundColor(fg).padding(.horizontal, hPad).padding(.vertical, vPad).background(bg, in: Capsule()) }
  func stageKeyBadge(palette: StagePalette, radius: CGFloat = 5) -> some View { font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(palette.textPrimary).padding(.horizontal, 5.5).padding(.vertical, 2).background(palette.cardElevatedBg, in: RoundedRectangle(cornerRadius: radius)).overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(palette.rimBorder, lineWidth: 0.7)) }
}

struct StagePillButton: View {
  let title: String; var icon: String? = nil; let active: Bool; let palette: StagePalette; let action: () -> Void
  var body: some View { Button(action: action) { Group { if let icon { Label(title, systemImage: icon) } else { Text(title) } }.stagePill(fg: active ? palette.onAccent : palette.textPrimary, bg: active ? palette.accent : palette.inputBg, size: 11, weight: active ? .semibold : .medium, hPad: 9, vPad: 4.5).lineLimit(1).fixedSize(horizontal: true, vertical: false) }.buttonStyle(.plain) }
}
struct StageIconBtn: View {
  let icon, help: String; let palette: StagePalette; var size: CGFloat = 20; var fg: Color? = nil; var fill: Color? = nil; let action: () -> Void
  var body: some View { Button(action: action) { Image(systemName: icon).font(.system(size: max(9, size * 0.48), weight: .semibold)).foregroundColor(fg ?? palette.textSecondary).stageIconCircle(palette: palette, size: size, fill: fill ?? palette.cardBg) }.buttonStyle(.plain).help(help) }
}
struct ModalShell<Trailing: View, Content: View>: View {
  let title: String; var subtitle: String? = nil; var icon: String? = nil; let palette: StagePalette; let width, height: CGFloat; @ViewBuilder let trailing: () -> Trailing; @ViewBuilder let content: () -> Content
  var body: some View { VStack(alignment: .leading, spacing: 12) { HStack(spacing: 8) { if let icon { Image(systemName: icon).font(.system(size: 14, weight: .semibold)).foregroundColor(palette.accent) }; VStack(alignment: .leading, spacing: 1) { Text(title).font(.system(size: 15, weight: .semibold)).foregroundColor(palette.textPrimary); if let subtitle { Text(subtitle).font(.system(size: 10.5)).foregroundColor(palette.textSecondary) } }; Spacer(); trailing() }; content() }.padding(16).frame(width: width, height: height).stageGlass(palette: palette, radius: 22, elevated: true) }
}
struct SettingRow<Trailing: View>: View {
  let title: String; var subtitle: String? = nil; let palette: StagePalette; @ViewBuilder let trailing: () -> Trailing
  var body: some View { HStack { VStack(alignment: .leading, spacing: 2) { Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary); if let subtitle { Text(subtitle).font(.system(size: 10.5)).foregroundColor(palette.textSecondary) } }; Spacer(minLength: 6); trailing() } }
}
struct DrawerShell<Trailing: View, Content: View>: View {
  let palette: StagePalette; let width: CGFloat; var cornerRadius: CGFloat = 22; let title: String; var icon: String? = nil; var onClose: (() -> Void)? = nil; @ViewBuilder let trailing: () -> Trailing; @ViewBuilder let content: () -> Content
  var body: some View { VStack(spacing: 0) { HStack(spacing: 6) { if let icon { Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundColor(palette.accent) }; Text(title).font(.system(size: 13.5, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1); Spacer(); trailing(); if let onClose { StageIconBtn(icon: "xmark", help: "关闭", palette: palette, size: 22, fill: palette.inputBg, action: onClose) } }.padding(.horizontal, 13).padding(.vertical, 11); Divider().overlay(palette.rimBorder); content() }.frame(width: width).stageSurface(palette: palette, radius: cornerRadius, fill: palette.panelBg, material: true) }
}
extension DrawerShell where Trailing == EmptyView {
  init(palette: StagePalette, width: CGFloat, cornerRadius: CGFloat = 22, title: String, icon: String? = nil, onClose: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) { self.init(palette: palette, width: width, cornerRadius: cornerRadius, title: title, icon: icon, onClose: onClose, trailing: { EmptyView() }, content: content) }
}
struct SettingsCard<Content: View>: View {
  let title, icon: String; let palette: StagePalette; @ViewBuilder let content: () -> Content
  var body: some View { VStack(alignment: .leading, spacing: 9) { HStack(spacing: 5) { Image(systemName: icon).font(.system(size: 11, weight: .semibold)).foregroundColor(palette.accent); Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundColor(palette.textSecondary) }; content() }.padding(11).frame(maxWidth: .infinity, alignment: .leading).stageSurface(palette: palette, radius: 14, fill: palette.cardBg, lineWidth: 0.75) }
}
struct SettingsToggleRow: View {
  let title: String; var subtitle: String? = nil; let palette: StagePalette; @Binding var isOn: Bool
  var body: some View { Toggle(isOn: $isOn) { VStack(alignment: .leading, spacing: 1.5) { Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary); if let subtitle { Text(subtitle).font(.system(size: 10.5)).foregroundColor(palette.textSecondary) } } }.toggleStyle(.switch).controlSize(.small) }
}
struct SettingsSegmentedRow<Option: Hashable>: View {
  let title: String; let options: [(value: Option, label: String)]; let selection: Option; let palette: StagePalette; let onSelect: (Option) -> Void
  var body: some View { SettingRow(title: title, palette: palette) { HStack(spacing: 4) { ForEach(options, id: \.value) { o in StagePillButton(title: o.label, active: o.value == selection, palette: palette) { onSelect(o.value) } } } } }
}

private struct MarqueeMeasure: Equatable { let signature: String; let width: CGFloat }
private struct MarqueeWidthKey: PreferenceKey {
  static var defaultValue = MarqueeMeasure(signature: "", width: 0)
  static func reduce(value: inout MarqueeMeasure, nextValue: () -> MarqueeMeasure) {
    let n = nextValue()
    if n.width > 0 || !n.signature.isEmpty { value = n }
  }
}
private final class MarqueePhaseDriver {
  private var phase = 0.0, animStartMediaTime: CFTimeInterval? = nil, animStartPhase = 0.0, animSpeed = 28.0
  func currentPhase(cycle: Double) -> Double {
    guard cycle.isFinite, cycle >= 1 else { return 0 }
    if let t0 = animStartMediaTime {
      let dt = max(0, CACurrentMediaTime() - t0)
      return advanceMarqueePhase(phase: animStartPhase, dt: dt, cycle: cycle, speed: animSpeed)
    }
    return (phase.isFinite && phase >= 0) ? phase.truncatingRemainder(dividingBy: cycle) : 0
  }
  func beginCAAnimation(startMediaTime: CFTimeInterval, startPhase: Double, cycle: Double, speed: Double) {
    let clean = (cycle.isFinite && cycle >= 1 && startPhase.isFinite && startPhase >= 0) ? startPhase.truncatingRemainder(dividingBy: cycle) : 0
    animStartMediaTime = startMediaTime; animStartPhase = clean; animSpeed = (speed.isFinite && speed > 0) ? speed : 28.0; phase = clean
  }
  func pause(cycle: Double = 0) {
    if let t0 = animStartMediaTime, cycle.isFinite, cycle >= 1 {
      let dt = max(0, CACurrentMediaTime() - t0)
      phase = advanceMarqueePhase(phase: animStartPhase, dt: dt, cycle: cycle, speed: animSpeed)
    }
    animStartMediaTime = nil
  }
}
private struct MarqueeGPUTrackView: NSViewRepresentable {
  let content: AnyView
  let renderKey: String
  let cycle: CGFloat
  let speed: CGFloat
  let running: Bool
  let passThroughClicks: Bool
  let phaseDriver: MarqueePhaseDriver
  func makeNSView(context: Context) -> MarqueeGPUHostNSView {
    let v = MarqueeGPUHostNSView()
    v.configure(content: content, renderKey: renderKey, cycle: cycle, speed: speed, running: running, passThroughClicks: passThroughClicks, phaseDriver: phaseDriver)
    return v
  }
  func updateNSView(_ v: MarqueeGPUHostNSView, context: Context) {
    v.configure(content: content, renderKey: renderKey, cycle: cycle, speed: speed, running: running, passThroughClicks: passThroughClicks, phaseDriver: phaseDriver)
  }
  static func dismantleNSView(_ v: MarqueeGPUHostNSView, coordinator: ()) { v.tearDown() }
}
private final class MarqueeGPUHostNSView: NSView {
  private static let animKey = "macstage.marquee.gpu.tx"
  private let trackHost = NSHostingView<AnyView>(rootView: AnyView(EmptyView()))
  private var occToken: NSObjectProtocol?, lastRenderKey = "", targetCycle: CGFloat = 0, targetSpeed: CGFloat = 28
  private var requestedRunning = false, passThroughClicks = false, animActive = false, activeCycle: CGFloat = 0, activeSpeed: CGFloat = 0
  private weak var phaseDriver: MarqueePhaseDriver?
  private var isWinVis: Bool { window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }
  init() {
    super.init(frame: .zero)
    wantsLayer = true; layer?.masksToBounds = true
    trackHost.sizingOptions = []; trackHost.wantsLayer = true
    addSubview(trackHost)
  }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  deinit {
    if let t = occToken { NotificationCenter.default.removeObserver(t) }
    trackHost.layer?.removeAnimation(forKey: Self.animKey)
  }
  override func hitTest(_ point: NSPoint) -> NSView? { passThroughClicks ? nil : super.hitTest(point) }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let t = occToken { NotificationCenter.default.removeObserver(t); occToken = nil }
    if let w = window {
      occToken = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.syncAnimation() }
      }
    }
    syncAnimation()
  }
  func configure(content: AnyView, renderKey: String, cycle: CGFloat, speed: CGFloat, running: Bool, passThroughClicks: Bool, phaseDriver: MarqueePhaseDriver) {
    self.phaseDriver = phaseDriver; self.passThroughClicks = passThroughClicks
    let geomChanged = abs(targetCycle - cycle) > 0.5 || abs(targetSpeed - speed) > 0.5
    self.targetCycle = cycle; self.targetSpeed = speed; self.requestedRunning = running
    if renderKey != lastRenderKey {
      lastRenderKey = renderKey
      trackHost.rootView = content
      needsLayout = true
    } else if geomChanged {
      needsLayout = true
    }
    syncAnimation()
  }
  func tearDown() {
    if let t = occToken { NotificationCenter.default.removeObserver(t); occToken = nil }
    stopAnimation()
  }
  override func layout() {
    super.layout()
    let fitW = trackHost.fittingSize.width
    let trackW = max(bounds.width, fitW.isFinite ? ceil(fitW) : bounds.width)
    let trackH = max(1, bounds.height)
    let nextFrame = NSRect(x: 0, y: 0, width: trackW, height: trackH)
    if trackHost.frame != nextFrame {
      CATransaction.begin(); CATransaction.setDisableActions(true)
      trackHost.frame = nextFrame
      CATransaction.commit()
    }
    syncAnimation()
  }
  private func stopAnimation() {
    if animActive {
      phaseDriver?.pause(cycle: Double(activeCycle))
      trackHost.layer?.removeAnimation(forKey: Self.animKey)
      animActive = false; activeCycle = 0; activeSpeed = 0
    }
  }
  private func syncAnimation() {
    guard let layer = trackHost.layer else { return }
    let canRun = requestedRunning && isWinVis && targetCycle.isFinite && targetCycle >= 1 && targetSpeed.isFinite && targetSpeed > 0
    guard canRun else { stopAnimation(); return }
    if animActive, layer.animation(forKey: Self.animKey) != nil, abs(targetCycle - activeCycle) <= 0.5, abs(targetSpeed - activeSpeed) <= 0.5 { return }
    let cycleD = Double(targetCycle), speedD = Double(targetSpeed)
    let startPhase = phaseDriver?.currentPhase(cycle: cycleD) ?? 0
    let dur = max(0.25, cycleD / speedD)
    let anim = CABasicAnimation(keyPath: "transform.translation.x")
    anim.fromValue = 0.0
    anim.toValue = -cycleD
    anim.duration = dur
    anim.timingFunction = CAMediaTimingFunction(name: .linear)
    anim.repeatCount = .greatestFiniteMagnitude
    anim.isRemovedOnCompletion = false
    if startPhase > 0 && startPhase < cycleD { anim.timeOffset = startPhase / speedD }
    let nowMedia = CACurrentMediaTime()
    layer.removeAnimation(forKey: Self.animKey)
    layer.add(anim, forKey: Self.animKey)
    phaseDriver?.beginCAAnimation(startMediaTime: nowMedia, startPhase: startPhase, cycle: cycleD, speed: speedD)
    animActive = true; activeCycle = targetCycle; activeSpeed = targetSpeed
  }
}
struct HorizontalMarqueeView<Content: View>: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var colorScheme
  let width, height: CGFloat; var gap: CGFloat = 24, speed: CGFloat = 28; let signature: String; let isSpatialMode: Bool
  var alwaysMarquee = true, pauseOnHover = false; var onTapTrackX: ((CGFloat) -> Void)? = nil; @ViewBuilder let content: (Bool) -> Content
  @State private var contentWidth: CGFloat = 0; @State private var measuredSignature = ""; @State private var phaseDriver = MarqueePhaseDriver(); @State private var isHovered = false
  @State private var appActive = NSApp?.isActive ?? true; @State private var screenAsleep = false; @State private var isVisible = true
  var body: some View {
    let viewW = width.isFinite ? min(100_000, max(1, width)) : 140, safeGap = gap.isFinite ? max(0, gap) : 24, safeSpeed = (speed.isFinite && speed > 0) ? min(240, max(8, speed)) : 28
    let frame = computeMarqueeFrame(viewportWidth: Double(viewW), contentWidth: Double(contentWidth), gap: Double(safeGap), elapsed: 0, speed: Double(safeSpeed), alwaysMarquee: alwaysMarquee)
    let shouldScroll = frame.shouldScroll && !reduceMotion && isVisible && !(pauseOnHover && isHovered) && !(screenAsleep || (isSpatialMode && !appActive))
    let cycle = CGFloat(frame.cycleWidth), reps = max(1, frame.repeatCount), f = min(0.10, max(0.008, 18 / viewW))
    let mask = LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.45), location: f * 0.45), .init(color: .black, location: f), .init(color: .black, location: 1 - f), .init(color: .black.opacity(0.45), location: 1 - f * 0.45), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing)
    let base = Group {
      if pauseOnHover && isHovered { if contentWidth > viewW + 4 { ScrollView(.horizontal, showsIndicators: false) { content(true) } } else { content(true).frame(maxWidth: viewW, alignment: .leading) } }
      else if shouldScroll {
        if measuredSignature == signature {
          let strip = AnyView(HStack(spacing: safeGap) { ForEach(0..<reps, id: \.self) { content($0 == 0) } }.fixedSize(horizontal: true, vertical: false).frame(height: height, alignment: .leading).environment(\.colorScheme, colorScheme))
          MarqueeGPUTrackView(content: strip, renderKey: "\(signature)|\(reps)|\(Int(safeGap))|\(Int(height))|\(colorScheme == .dark ? 1 : 0)", cycle: cycle, speed: safeSpeed, running: shouldScroll, passThroughClicks: onTapTrackX != nil, phaseDriver: phaseDriver)
            .frame(width: viewW, height: height, alignment: .leading).mask(mask)
        } else {
          content(true).fixedSize(horizontal: true, vertical: false).frame(width: viewW, height: height, alignment: .leading).mask(mask)
        }
      } else { content(true).fixedSize(horizontal: true, vertical: false).frame(width: viewW, height: height, alignment: .leading).mask { if alwaysMarquee { mask } else { Rectangle() } } }
    }
    .background(alignment: .leading) { content(false).fixedSize().hidden().background { GeometryReader { Color.clear.preference(key: MarqueeWidthKey.self, value: MarqueeMeasure(signature: signature, width: $0.size.width)) } }.id(signature) }
    .frame(width: viewW, height: height, alignment: .leading).clipped().opacity(!pauseOnHover ? (isHovered ? 1 : 0.94) : 1)
    .onHover { h in isHovered = h; if pauseOnHover && h { phaseDriver.pause(cycle: Double(cycle)) } }
    .onPreferenceChange(MarqueeWidthKey.self) { m in
      let w = m.width
      if w.isFinite, w > 0 {
        if contentWidth == 0 || abs(w - contentWidth) > 0.5 { contentWidth = w }
        if measuredSignature != m.signature { measuredSignature = m.signature }
      }
    }
    .onAppear { isVisible = true; appActive = NSApp?.isActive ?? true }.onDisappear { isVisible = false; phaseDriver.pause(cycle: Double(cycle)) }.onChange(of: shouldScroll) { _, a in if !a { phaseDriver.pause(cycle: Double(cycle)) } }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).merge(with: NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification))) { n in appActive = (n.name == NSApplication.didBecomeActiveNotification); if !appActive && isSpatialMode { phaseDriver.pause(cycle: Double(cycle)) } }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification).merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification))) { n in screenAsleep = (n.name == NSWorkspace.screensDidSleepNotification); if screenAsleep { phaseDriver.pause(cycle: Double(cycle)) } }
    if let onTapTrackX { base.contentShape(Rectangle()).gesture(SpatialTapGesture().onEnded { v in onTapTrackX(CGFloat(marqueeTrackX(tapX: Double(v.location.x), phase: shouldScroll ? phaseDriver.currentPhase(cycle: Double(cycle)) : 0, cycle: Double(cycle)))) }) } else { base }
  }
}

@MainActor enum StaticVideoFrameCache {
  private static var cache: [URL: NSImage] = [:], waiters: [URL: [@MainActor (NSImage?) -> Void]] = [:]
  static func image(for url: URL) -> NSImage? { cache[url] }; static func resetForTesting() { cache.removeAll(); waiters.removeAll() }
  static func loadIfNeeded(for url: URL, loader: (@Sendable (URL) async -> NSImage?)? = nil, completion: @escaping @MainActor (NSImage?) -> Void) {
    if let c = cache[url] { completion(c); return }; if waiters[url] != nil { waiters[url]?.append(completion); return }
    waiters[url] = [completion]; let decode = loader ?? { u in let g = AVAssetImageGenerator(asset: AVURLAsset(url: u)); g.appliesPreferredTrackTransform = true; g.maximumSize = CGSize(width: 2560, height: 1600); return (try? g.copyCGImage(at: .zero, actualTime: nil)).map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) } }
    Task.detached(priority: .utility) { let img = await decode(url); await MainActor.run { if let img { cache[url] = img }; for cb in waiters.removeValue(forKey: url) ?? [] { cb(img) } } }
  }
}
@MainActor final class SharedStageBarVideoPlayer {
  static let shared = SharedStageBarVideoPlayer(); private struct Holder { weak var obj: AnyObject?; var vis: Bool }
  private let player = AVQueuePlayer(); private var looper: AVPlayerLooper?, currentURL: URL?, holders: [ObjectIdentifier: Holder] = [:], tokens: [NSObjectProtocol] = [], asleep = false
  var activeHolderCount: Int { pruneDeadHolders(); return holders.count }
  private init() {
    player.isMuted = true; player.preventsDisplaySleepDuringVideoPlayback = false; player.allowsExternalPlayback = false; player.actionAtItemEnd = .advance
    tokens = [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)].map { n, s in NSWorkspace.shared.notificationCenter.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.asleep = s; self?.sync() } } }
  }
  func pruneDeadHolders() { let b = holders.count; holders = holders.filter { $0.value.obj != nil }; if holders.count != b || holders.isEmpty { sync() } }
  func attach(holder: AnyObject, url: URL, visible: Bool) -> AVQueuePlayer {
    pruneDeadHolders(); holders[ObjectIdentifier(holder)] = Holder(obj: holder, vis: visible)
    if url != currentURL { currentURL = url; looper?.disableLooping(); player.removeAllItems(); looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url)) }
    sync(); return player
  }
  func updateVisibility(holder: AnyObject, visible: Bool) { pruneDeadHolders(); let id = ObjectIdentifier(holder); if holders[id] != nil { holders[id] = Holder(obj: holder, vis: visible) }; sync() }
  func detach(holderId: ObjectIdentifier) { holders.removeValue(forKey: holderId); pruneDeadHolders(); sync() }
  private func sync() {
    if holders.isEmpty { player.pause(); looper?.disableLooping(); looper = nil; player.removeAllItems(); currentURL = nil; return }
    if !asleep && currentURL != nil && holders.values.contains(where: { $0.obj != nil && $0.vis }) { if player.rate == 0 { player.play() } } else { player.pause() }
  }
}
enum StageBarVideoEdge { case full, top, bottom }
private struct SharedVideoHostView: NSViewRepresentable {
  let url: URL; let edge: StageBarVideoEdge
  func makeNSView(context: Context) -> SharedVideoHostNSView { let v = SharedVideoHostNSView(); v.configure(url: url, edge: edge); return v }
  func updateNSView(_ v: SharedVideoHostNSView, context: Context) { v.configure(url: url, edge: edge) }
  static func dismantleNSView(_ v: SharedVideoHostNSView, coordinator: ()) { v.tearDown() }
}
private final class SharedVideoHostNSView: NSView {
  private let playerLayer = AVPlayerLayer(); private var edge: StageBarVideoEdge = .full, currentURL: URL?, occToken: NSObjectProtocol?
  private var isWinVis: Bool { window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false }
  init() { super.init(frame: .zero); wantsLayer = true; layer?.masksToBounds = true; playerLayer.videoGravity = .resizeAspectFill; playerLayer.backgroundColor = NSColor.clear.cgColor; layer?.addSublayer(playerLayer) }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  deinit { let id = ObjectIdentifier(self); if let t = occToken { NotificationCenter.default.removeObserver(t) }; Task { @MainActor in SharedStageBarVideoPlayer.shared.detach(holderId: id) } }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if let t = occToken { NotificationCenter.default.removeObserver(t); occToken = nil }; if let w = window { occToken = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.syncVis() } } }; syncVis() }
  func configure(url: URL, edge: StageBarVideoEdge) {
    let ch = self.edge != edge; self.edge = edge
    if url != currentURL || playerLayer.player == nil { currentURL = url; playerLayer.player = SharedStageBarVideoPlayer.shared.attach(holder: self, url: url, visible: isWinVis) } else { syncVis() }; if ch { needsLayout = true }
  }
  func tearDown() { if let t = occToken { NotificationCenter.default.removeObserver(t); occToken = nil }; currentURL = nil; playerLayer.player = nil; SharedStageBarVideoPlayer.shared.detach(holderId: ObjectIdentifier(self)) }
  private func syncVis() { SharedStageBarVideoPlayer.shared.updateVisibility(holder: self, visible: isWinVis) }
  override func layout() {
    super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true)
    let w = max(1, bounds.width), h = max(1, bounds.height), fullH = edge == .full ? h : max(h, w * (900.0 / 1440.0))
    playerLayer.frame = CGRect(x: 0, y: edge == .full ? 0 : ((edge == .top) ? (isFlipped ? 0 : h - fullH) : (isFlipped ? h - fullH : 0)), width: w, height: fullH); CATransaction.commit()
  }
}
private func stageBgVideoURL(_ theme: ThemeTone) -> URL? { Bundle.main.url(forResource: theme == .dusk ? "bg-dusk" : "bg-dawn", withExtension: "mp4") }
typealias AnimatedAmbientBackdrop = AmbientNatureBackgroundView
struct AmbientNatureBackgroundView: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let theme: ThemeTone; let animated: Bool; private let palette: StagePalette; @State private var staticImg: (URL, NSImage)? = nil
  init(theme: ThemeTone, animated: Bool = false) { (self.theme, self.animated, self.palette) = (theme, animated, StagePalette(theme: theme)) }
  var body: some View {
    let u = stageBgVideoURL(theme)
    ZStack {
      LinearGradient(colors: [palette.canvasTop, palette.canvasBottom], startPoint: .topLeading, endPoint: .bottomTrailing)
      if animated && !reduceMotion, let u { SharedVideoHostView(url: u, edge: .full) }
      else if let u, let img = (staticImg?.0 == u ? staticImg?.1 : nil) ?? StaticVideoFrameCache.image(for: u) { GeometryReader { g in Image(nsImage: img).resizable().aspectRatio(contentMode: .fill).frame(width: g.size.width, height: g.size.height).clipped() }.opacity(theme == .dusk ? 0.42 : 0.34) }
      RadialGradient(colors: [palette.accent.opacity(theme == .dusk ? 0.14 : 0.10), .clear], center: UnitPoint(x: 0.78, y: 0.16), startRadius: 16, endRadius: 560)
      RadialGradient(colors: [palette.ribbonSelectTint.opacity(theme == .dusk ? 0.10 : 0.08), .clear], center: UnitPoint(x: 0.18, y: 0.84), startRadius: 16, endRadius: 520)
    }.ignoresSafeArea().task(id: u) { guard let u, !animated else { return }; if let c = StaticVideoFrameCache.image(for: u) { staticImg = (u, c) } else { StaticVideoFrameCache.loadIfNeeded(for: u) { if let i = $0 { staticImg = (u, i) } } } }
  }
}
struct StageBarDynamicBackdropView: View {
  let theme: ThemeTone; let edge: StageBarVideoEdge
  var body: some View { let p = StagePalette(theme: theme); ZStack { LinearGradient(colors: [p.canvasTop, p.canvasBottom], startPoint: .topLeading, endPoint: .bottomTrailing); if let u = stageBgVideoURL(theme) { SharedVideoHostView(url: u, edge: edge) }; p.panelBg.opacity(0.55) } }
}
