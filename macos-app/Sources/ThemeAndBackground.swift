import AVFoundation
import AppKit
import SwiftUI

struct StagePalette {
  let theme: ThemeTone

  var isDark: Bool { theme == .dusk }

  var canvasTop: Color {
    isDark ? Color(red: 0.035, green: 0.042, blue: 0.062) : Color(red: 0.968, green: 0.955, blue: 0.928)
  }

  var canvasBottom: Color {
    isDark ? Color(red: 0.055, green: 0.064, blue: 0.092) : Color(red: 0.935, green: 0.916, blue: 0.880)
  }

  var accent: Color {
    isDark ? Color(red: 0.890, green: 0.714, blue: 0.475) : Color(red: 0.710, green: 0.460, blue: 0.165)
  }

  var accentSoft: Color {
    accent.opacity(isDark ? 0.18 : 0.13)
  }

  var cardBg: Color {
    isDark ? Color(red: 0.090, green: 0.102, blue: 0.138).opacity(0.84) : Color.white.opacity(0.84)
  }

  var cardElevatedBg: Color {
    isDark ? Color(red: 0.115, green: 0.128, blue: 0.168).opacity(0.92) : Color.white.opacity(0.94)
  }

  var panelBg: Color {
    isDark ? Color(red: 0.068, green: 0.078, blue: 0.108).opacity(0.88) : Color(red: 0.985, green: 0.978, blue: 0.962).opacity(0.92)
  }

  var rimBorder: Color {
    isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.09)
  }

  var rimHighlight: Color {
    isDark ? Color.white.opacity(0.24) : Color.white.opacity(0.85)
  }

  var textPrimary: Color {
    isDark ? Color(red: 0.965, green: 0.955, blue: 0.935) : Color(red: 0.11, green: 0.11, blue: 0.13)
  }

  var textSecondary: Color {
    isDark ? Color(red: 0.67, green: 0.68, blue: 0.72) : Color(red: 0.40, green: 0.39, blue: 0.37)
  }

  var textMuted: Color {
    isDark ? Color.white.opacity(0.42) : Color.black.opacity(0.42)
  }

  var inputBg: Color {
    isDark ? Color.black.opacity(0.32) : Color.black.opacity(0.045)
  }

  var liveGreen: Color {
    Color(red: 0.24, green: 0.82, blue: 0.52)
  }

  var urgentAmber: Color {
    Color(red: 0.95, green: 0.64, blue: 0.25)
  }

  /// 舞台底栏/槽位：正常选中（未置顶）光标色（冷调冰蓝，与暖金置顶色强对比）
  var ribbonSelectTint: Color {
    isDark ? Color(red: 0.30, green: 0.78, blue: 1.00) : Color(red: 0.08, green: 0.48, blue: 0.88)
  }

  /// 舞台底栏/槽位：双击置顶/固定常驻光标色（暖调琥珀金）
  var ribbonPinTint: Color {
    isDark ? Color(red: 0.98, green: 0.72, blue: 0.24) : Color(red: 0.78, green: 0.46, blue: 0.04)
  }
}

struct AmbientNatureBackgroundView: View {
  let theme: ThemeTone
  /// false 时只画静态一帧。即使为 true，MacStage 不在前台时也会暂停（省主线程与 GPU）。
  let animated: Bool
  private let palette: StagePalette
  @State private var appActive: Bool = NSApp?.isActive ?? true

  init(theme: ThemeTone, animated: Bool = true) {
    self.theme = theme
    self.animated = animated
    self.palette = StagePalette(theme: theme)
  }

  /// 预渲染的无缝循环背景视频（scripts/render_background.swift 生成，build.sh 拷进 Contents/Resources）。
  /// 找不到时回退到下方的 Canvas 实时绘制。
  private var videoURL: URL? {
    Bundle.main.url(forResource: theme == .dusk ? "bg-dusk" : "bg-dawn", withExtension: "mp4")
  }

  var body: some View {
    ZStack {
      LinearGradient(
        colors: [palette.canvasTop, palette.canvasBottom],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
      )

      if let videoURL {
        if animated {
          // 硬件解码播放预渲染视频；前后台与窗口可见性暂停由 NSView 自己监听。
          LoopingVideoBackground(url: videoURL)
        } else {
          // 静态背景窗（如统一舞台 backdrop）只取第 0 帧静态图，绝不创建第二套 AVQueuePlayer/AVPlayerLooper。
          StaticVideoFrameView(url: videoURL)
        }
      } else {
        // Ambient atmospheric radial aura（仅无预渲染视频时作为回退）
        RadialGradient(
          colors: [
            palette.accent.opacity(theme == .dusk ? 0.14 : 0.12),
            .clear,
          ],
          center: UnitPoint(x: 0.78, y: 0.18),
          startRadius: 20,
          endRadius: 560
        )

        RadialGradient(
          colors: [
            (theme == .dusk ? Color(red: 0.30, green: 0.52, blue: 0.85) : Color(red: 0.56, green: 0.74, blue: 0.60))
              .opacity(theme == .dusk ? 0.10 : 0.12),
            .clear,
          ],
          center: UnitPoint(x: 0.18, y: 0.82),
          startRadius: 20,
          endRadius: 520
        )

        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !(animated && appActive))) { timeline in
          Canvas { ctx, size in
            let t = timeline.date.timeIntervalSinceReferenceDate
            if theme == .dusk {
              drawNightMeteorsAndStars(ctx: &ctx, size: size, t: t)
            } else {
              drawDayLeavesAndBlossoms(ctx: &ctx, size: size, t: t)
            }
          }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
          if !appActive { appActive = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
          if appActive { appActive = false }
        }
      }
    }
    .ignoresSafeArea()
  }

  private func drawNightMeteorsAndStars(ctx: inout GraphicsContext, size: CGSize, t: TimeInterval) {
    // Twinkling dust stars
    for i in 0..<42 {
      let seed = Double(i) * 1.6180339
      let x = ((sin(seed * 19.3) + 1) * 0.5) * size.width
      let y = ((cos(seed * 31.7) + 1) * 0.5) * size.height
      let twinkle = 0.25 + 0.55 * (0.5 + 0.5 * sin(t * (0.7 + Double(i % 5) * 0.22) + seed * 10))
      let r = (i % 6 == 0) ? 1.8 : 1.1
      let starRect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
      let starColor = (i % 5 == 0)
        ? Color(red: 0.92, green: 0.78, blue: 0.56).opacity(twinkle)
        : Color.white.opacity(twinkle * 0.8)
      ctx.fill(Path(ellipseIn: starRect), with: .color(starColor))
    }

    // Periodic shooting meteors
    for m in 0..<4 {
      let period = 7.5 + Double(m) * 2.7
      let phase = (t + Double(m) * 2.1).truncatingRemainder(dividingBy: period)
      let activeDuration = 1.65
      guard phase <= activeDuration else { continue }

      let progress = phase / activeDuration
      let startX = size.width * (0.30 + Double(m) * 0.17)
      let startY = size.height * (0.04 + Double(m % 2) * 0.12)
      let travelX = -320.0 * progress
      let travelY = 195.0 * progress

      let head = CGPoint(x: startX + travelX, y: startY + travelY)
      let tail = CGPoint(x: head.x + 88, y: head.y - 54)
      let alpha = sin(progress * .pi)

      var path = Path()
      path.move(to: tail)
      path.addLine(to: head)
      ctx.stroke(
        path,
        with: .linearGradient(
          Gradient(colors: [
            Color.white.opacity(0.0),
            Color(red: 0.94, green: 0.80, blue: 0.58).opacity(alpha * 0.85),
          ]),
          startPoint: tail,
          endPoint: head
        ),
        style: StrokeStyle(lineWidth: 1.7, lineCap: .round)
      )

      let glowRect = CGRect(x: head.x - 2.4, y: head.y - 2.4, width: 4.8, height: 4.8)
      ctx.fill(Path(ellipseIn: glowRect), with: .color(Color.white.opacity(alpha)))
    }
  }

  private func drawDayLeavesAndBlossoms(ctx: inout GraphicsContext, size: CGSize, t: TimeInterval) {
    let w = max(1, size.width)
    let h = max(1, size.height)

    for i in 0..<18 {
      let seed = Double(i) * 2.317
      let cycle = 16.0 + Double(i % 5) * 3.5
      let p = ((t + seed * 3.1).truncatingRemainder(dividingBy: cycle)) / cycle
      let baseX = ((sin(seed * 11.4) + 1) * 0.5) * w
      let swayX = sin(t * 0.95 + seed * 4) * 36.0 + p * 44.0
      let x = (baseX + swayX).truncatingRemainder(dividingBy: w)
      let y = -30 + p * (h + 60)
      let angle = Angle(radians: sin(t * 0.8 + seed) * 0.9 + p * 2.4)
      let alpha = min(1.0, p * 6.0) * min(1.0, (1.0 - p) * 5.0) * 0.72

      ctx.drawLayer { layer in
        layer.translateBy(x: x, y: y)
        layer.rotate(by: angle)

        if i % 3 == 0 {
          // Delicate 5-petal blossom
          let petalColor = (i % 6 == 0)
            ? Color(red: 0.95, green: 0.74, blue: 0.77).opacity(alpha)
            : Color(red: 0.98, green: 0.89, blue: 0.84).opacity(alpha)
          for k in 0..<5 {
            let a = Double(k) * (.pi * 2 / 5)
            let px = cos(a) * 4.0
            let py = sin(a) * 4.0
            let rect = CGRect(x: px - 3.0, y: py - 3.0, width: 6.0, height: 6.0)
            layer.fill(Path(ellipseIn: rect), with: .color(petalColor))
          }
          layer.fill(
            Path(ellipseIn: CGRect(x: -1.6, y: -1.6, width: 3.2, height: 3.2)),
            with: .color(Color(red: 0.85, green: 0.62, blue: 0.25).opacity(alpha))
          )
        } else {
          // Soft botanical leaf
          var leaf = Path()
          leaf.move(to: CGPoint(x: 0, y: -7))
          leaf.addQuadCurve(to: CGPoint(x: 0, y: 7), control: CGPoint(x: 6.5, y: 0))
          leaf.addQuadCurve(to: CGPoint(x: 0, y: -7), control: CGPoint(x: -6.5, y: 0))
          let leafColor = (i % 2 == 0)
            ? Color(red: 0.56, green: 0.70, blue: 0.48).opacity(alpha)
            : Color(red: 0.83, green: 0.69, blue: 0.42).opacity(alpha)
          layer.fill(leaf, with: .color(leafColor))
        }
      }
    }
  }
}

// MARK: - 预渲染循环视频背景 & 静态首帧缓存

@MainActor
private enum StaticVideoFrameCache {
  private static var cache: [URL: NSImage] = [:]
  private static var inFlight: Set<URL> = []

  static func image(for url: URL) -> NSImage? {
    cache[url]
  }

  static func loadIfNeeded(for url: URL, completion: @escaping @MainActor (NSImage?) -> Void) {
    if let cached = cache[url] {
      completion(cached)
      return
    }
    guard !inFlight.contains(url) else { return }
    inFlight.insert(url)
    Task.detached(priority: .utility) {
      let asset = AVURLAsset(url: url)
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 2560, height: 1600)
      let cgImg = try? generator.copyCGImage(at: .zero, actualTime: nil)
      let nsImg = cgImg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
      await MainActor.run {
        inFlight.remove(url)
        if let nsImg {
          cache[url] = nsImg
        }
        completion(nsImg)
      }
    }
  }
}

private struct StaticVideoFrameView: View {
  let url: URL
  @State private var image: NSImage? = nil

  var body: some View {
    Group {
      if let img = image ?? StaticVideoFrameCache.image(for: url) {
        Image(nsImage: img)
          .resizable()
          .aspectRatio(contentMode: .fill)
      } else {
        Color.clear
      }
    }
    .task(id: url) {
      if let cached = StaticVideoFrameCache.image(for: url) {
        image = cached
      } else {
        StaticVideoFrameCache.loadIfNeeded(for: url) { loaded in
          if let loaded { image = loaded }
        }
      }
    }
  }
}

/// 用 AVPlayerLayer + AVQueuePlayer + AVPlayerLooper 循环播放背景视频（硬件 HEVC 解码，不占主线程绘制）。
struct LoopingVideoBackground: NSViewRepresentable {
  let url: URL

  func makeNSView(context: Context) -> LoopingVideoBackgroundNSView {
    let view = LoopingVideoBackgroundNSView(frame: .zero)
    view.configure(url: url)
    return view
  }

  func updateNSView(_ nsView: LoopingVideoBackgroundNSView, context: Context) {
    nsView.configure(url: url)
  }

  static func dismantleNSView(_ nsView: LoopingVideoBackgroundNSView, coordinator: ()) {
    nsView.tearDown()
  }
}

final class LoopingVideoBackgroundNSView: NSView {
  private let playerLayer = AVPlayerLayer()
  private let player = AVQueuePlayer()
  private var looper: AVPlayerLooper?
  private var currentURL: URL?
  private var appActive = NSApp?.isActive ?? true
  private weak var observedWindow: NSWindow?

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    player.isMuted = true
    player.preventsDisplaySleepDuringVideoPlayback = false
    player.allowsExternalPlayback = false
    player.actionAtItemEnd = .advance
    // 不用 AVPlayerView / MPNowPlayingInfoCenter，视频本身也无音轨，因此不会出现在“正在播放”。
    playerLayer.player = player
    playerLayer.videoGravity = .resizeAspectFill
    playerLayer.backgroundColor = NSColor.clear.cgColor
    layer = playerLayer  // layer-hosting：尺寸随 view 自动跟随
    wantsLayer = true

    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(appDidBecomeActive),
                       name: NSApplication.didBecomeActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(appDidResignActive),
                       name: NSApplication.didResignActiveNotification, object: nil)
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  /// 背景层不接收任何鼠标事件。
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func configure(url: URL) {
    if url != currentURL {
      currentURL = url
      looper?.disableLooping()
      player.removeAllItems()
      looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
    }
    applyPlaybackState()
  }

  func tearDown() {
    NotificationCenter.default.removeObserver(self)
    observedWindow = nil
    player.pause()
    looper?.disableLooping()
    looper = nil
    player.removeAllItems()
    playerLayer.player = nil
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NotificationCenter.default
    if let oldWin = observedWindow, oldWin !== window {
      center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: oldWin)
    }
    if let newWin = window, newWin !== observedWindow {
      center.addObserver(self, selector: #selector(windowOcclusionChanged),
                         name: NSWindow.didChangeOcclusionStateNotification, object: newWin)
      observedWindow = newWin
    } else if window == nil {
      observedWindow = nil
    }
    applyPlaybackState()
  }

  @objc private func windowOcclusionChanged() {
    applyPlaybackState()
  }

  @objc private func appDidBecomeActive() {
    appActive = true
    applyPlaybackState()
  }

  @objc private func appDidResignActive() {
    appActive = false
    applyPlaybackState()
  }

  private func applyPlaybackState() {
    let winVisible = window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false
    if appActive && winVisible {
      if player.rate == 0 { player.play() }
    } else {
      player.pause()
    }
  }
}
