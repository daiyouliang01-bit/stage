// MacStage 64s 产品介绍视频离线渲染器（1920x1080 @ 30fps, 输出 straight BGRA 到 stdout）。
//
// 编译（CommandLineTools 环境下需显式指定 MacOSX26.5.sdk）：
//   SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swiftc -O -target arm64-apple-macosx14.0 \
//     scripts/render_promo.swift -o /tmp/render_promo \
//     -framework AppKit -framework CoreGraphics -framework CoreText -framework Accelerate -framework Foundation
//
// 单帧调试：/tmp/render_promo --root . --keyframe 36.8 /tmp/kf.png
// 全片管道：/tmp/render_promo --root . | ffmpeg ...

import Accelerate
import AppKit
import CoreGraphics
import CoreText
import Foundation

// MARK: - 全局规格

let W = 1920
let H = 1080
let FPS = 30
let DURATION: Double = 64.0
let TOTAL_FRAMES = Int(DURATION * Double(FPS)) // 1920

@inline(__always) func clamp01(_ x: Double) -> Double { min(1.0, max(0.0, x)) }
@inline(__always) func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
@inline(__always) func lerpCG(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat { a + (b - a) * CGFloat(t) }
@inline(__always) func easeOutCubic(_ x: Double) -> Double {
  let u = clamp01(x)
  let inv = 1.0 - u
  return 1.0 - inv * inv * inv
}
@inline(__always) func easeInOutCubic(_ x: Double) -> Double {
  let u = clamp01(x)
  return u < 0.5 ? 4.0 * u * u * u : 1.0 - pow(-2.0 * u + 2.0, 3.0) / 2.0
}
@inline(__always) func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
  let diff = edge1 - edge0
  if abs(diff) < 1e-6 { return x >= edge0 ? 1.0 : 0.0 }
  let u = clamp01((x - edge0) / diff)
  return u * u * (3.0 - 2.0 * u)
}
@inline(__always) func sceneAlpha(_ t: Double, start: Double, end: Double, fadeIn: Double = 0.45, fadeOut: Double = 0.45) -> Double {
  guard t >= start && t <= end else { return 0.0 }
  let fi = fadeIn > 0 ? smoothstep(start, start + fadeIn, t) : 1.0
  let fo = fadeOut > 0 ? smoothstep(end, end - fadeOut, t) : 1.0
  return fi * fo
}

func lerpRect(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
  CGRect(
    x: lerpCG(a.origin.x, b.origin.x, t),
    y: lerpCG(a.origin.y, b.origin.y, t),
    width: lerpCG(a.size.width, b.size.width, t),
    height: lerpCG(a.size.height, b.size.height, t)
  )
}

func logErr(_ msg: String) {
  FileHandle.standardError.write(Data((msg + "\n").utf8))
}

// MARK: - 色板（对齐 StagePalette）

struct RGBA {
  let r: CGFloat
  let g: CGFloat
  let b: CGFloat
  let a: CGFloat

  init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) {
    self.r = r; self.g = g; self.b = b; self.a = a
  }

  func alpha(_ newA: CGFloat) -> RGBA { RGBA(r, g, b, a * newA) }
  var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
  var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

enum Palette {
  static let duskBgMask = RGBA(0.035, 0.042, 0.062, 0.36)
  static let accent = RGBA(0.890, 0.714, 0.475, 1.0)       // #E3B679 暖香槟金
  static let accentDeep = RGBA(0.710, 0.460, 0.165, 1.0)   // #B5752A 晨光暖金
  static let cardBg = RGBA(0.090, 0.102, 0.138, 0.88)
  static let cardElevated = RGBA(0.115, 0.128, 0.168, 0.94)
  static let panelBg = RGBA(0.068, 0.078, 0.108, 0.91)
  static let inputBg = RGBA(0.025, 0.030, 0.045, 0.62)
  static let rim = RGBA(1.0, 1.0, 1.0, 0.14)
  static let rimBright = RGBA(1.0, 1.0, 1.0, 0.28)
  static let textPrimary = RGBA(0.965, 0.955, 0.935, 1.0)  // #F6F4EF
  static let textSecondary = RGBA(0.67, 0.68, 0.72, 1.0)   // #ABADB8
  static let textMuted = RGBA(1.0, 1.0, 1.0, 0.45)
  static let liveGreen = RGBA(0.24, 0.82, 0.52, 1.0)
  static let urgentAmber = RGBA(0.95, 0.64, 0.25, 1.0)
  static let ribbonPin = RGBA(0.98, 0.72, 0.24, 1.0)       // 琥珀暖金置顶色
  static let ribbonSelect = RGBA(0.30, 0.78, 1.00, 1.0)    // 冷调冰蓝选中色
  static let shimmerPeak = RGBA(1.00, 0.97, 0.86, 1.0)     // 香槟白金流光高光
  static let alertRed = RGBA(0.96, 0.36, 0.36, 1.0)

  // App 品牌点缀色
  static let appAG = RGBA(0.36, 0.66, 1.00, 1.0)
  static let appClaude = RGBA(0.91, 0.52, 0.33, 1.0)
  static let appGPT = RGBA(0.24, 0.82, 0.52, 1.0)
  static let appWeChat = RGBA(0.21, 0.78, 0.35, 1.0)
  static let appTerminal = RGBA(0.65, 0.55, 0.98, 1.0)
  static let appNotes = RGBA(0.96, 0.77, 0.32, 1.0)

  // 红黄绿交通灯
  static let redDot = RGBA(0.99, 0.38, 0.36, 1.0)
  static let yellowDot = RGBA(0.99, 0.74, 0.25, 1.0)
  static let greenDot = RGBA(0.20, 0.79, 0.34, 1.0)
}

// MARK: - 资源加载

struct DemoApp {
  let id: String
  let name: String
  let tint: RGBA
  let icon: NSImage
  let badge: String
  let summaryLines: [String]
}

final class Assets {
  let appIcon: NSImage
  let appsLauncherIcon: NSImage
  let apps: [DemoApp]
  let colorSpace = CGColorSpaceCreateDeviceRGB()

  init(rootDir: URL) {
    let iconURL = rootDir.appendingPathComponent("macos-app/Resources/AppIcon.icns")
    if let loaded = NSImage(contentsOf: iconURL) {
      self.appIcon = loaded
    } else {
      self.appIcon = Self.makeFallbackIcon(letter: "M", tint: Palette.accent)
    }

    self.appsLauncherIcon = Self.loadAppIcon(
      paths: ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"],
      fallbackLetter: "A",
      tint: RGBA(0.45, 0.68, 0.98, 1.0)
    )

    let specs: [(id: String, name: String, paths: [String], letter: String, tint: RGBA, badge: String, lines: [String])] = [
      (
        "ag", "Antigravity",
        ["/Applications/Antigravity.app"], "A", Palette.appAG, "架构工作区",
        ["• 核心模块重构完成，等待验证", "• 单元测试 306/306 全部通过", "• Ready · 可合并进入主分支"]
      ),
      (
        "claude", "Claude",
        ["/Applications/Claude.app"], "C", Palette.appClaude, "接口设计",
        ["• 已输出多端 API 契约草案", "• 数据模型边界校验通过", "• 建议补充增量缓存策略"]
      ),
      (
        "gpt", "ChatGPT",
        ["/Applications/ChatGPT.app"], "G", Palette.appGPT, "发版清单",
        ["• 已整理本周迭代里程碑文档", "• 导出变更摘要与回滚检查表", "• 待确认最终发版版本号"]
      ),
      (
        "wechat", "微信",
        ["/Applications/WeChat.app"], "微", Palette.appWeChat, "项目群",
        ["设计组：新版视觉图标已定稿", "前端组：桌面端回归校验已通过", "下午 3 点同步发布会演示流程"]
      ),
      (
        "notes", "备忘录",
        ["/System/Applications/Notes.app"], "备", Palette.appNotes, "待办清单",
        ["1. 核对本周产品演示大纲", "2. 复查跨屏布局自适应边界", "3. 归档旧版原型与决策文档"]
      ),
      (
        "terminal", "终端",
        ["/System/Applications/Utilities/Terminal.app"], "T", Palette.appTerminal, "zsh · 构建",
        ["$ swift test --parallel", "✓ 306 passed, 0 failed (1.42s)", "$ ./scripts/build.sh --release"]
      ),
    ]

    self.apps = specs.map { s in
      DemoApp(
        id: s.id,
        name: s.name,
        tint: s.tint,
        icon: Self.loadAppIcon(paths: s.paths, fallbackLetter: s.letter, tint: s.tint),
        badge: s.badge,
        summaryLines: s.lines
      )
    }
  }

  private static func loadAppIcon(paths: [String], fallbackLetter: String, tint: RGBA) -> NSImage {
    let fm = FileManager.default
    for p in paths where fm.fileExists(atPath: p) {
      let icon = NSWorkspace.shared.icon(forFile: p)
      icon.size = NSSize(width: 128, height: 128)
      return icon
    }
    return makeFallbackIcon(letter: fallbackLetter, tint: tint)
  }

  private static func makeFallbackIcon(letter: String, tint: RGBA) -> NSImage {
    let sz = NSSize(width: 128, height: 128)
    let img = NSImage(size: sz)
    img.lockFocus()
    let rect = NSRect(origin: .zero, size: sz).insetBy(dx: 4, dy: 4)
    let path = NSBezierPath(roundedRect: rect, xRadius: 28, yRadius: 28)
    tint.nsColor.setFill()
    path.fill()
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 64, weight: .bold),
      .foregroundColor: NSColor.white,
    ]
    let str = NSAttributedString(string: letter, attributes: attrs)
    let sSz = str.size()
    str.draw(at: NSPoint(x: (128 - sSz.width) * 0.5, y: (128 - sSz.height) * 0.5))
    img.unlockFocus()
    return img
  }
}

// MARK: - 绘图原子

func roundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
  let r = min(radius, min(rect.width, rect.height) * 0.5)
  return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
}

func fillRoundRect(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: RGBA) {
  guard rect.width > 0.5, rect.height > 0.5, color.a > 0.002 else { return }
  ctx.saveGState()
  ctx.addPath(roundedRectPath(rect, radius: radius))
  ctx.setFillColor(color.cgColor)
  ctx.fillPath()
  ctx.restoreGState()
}

func strokeRoundRect(_ ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: RGBA, lineWidth: CGFloat = 1.0) {
  guard rect.width > 0.5, rect.height > 0.5, color.a > 0.002 else { return }
  ctx.saveGState()
  ctx.addPath(roundedRectPath(rect.insetBy(dx: lineWidth * 0.5, dy: lineWidth * 0.5), radius: max(0, radius - lineWidth * 0.5)))
  ctx.setStrokeColor(color.cgColor)
  ctx.setLineWidth(lineWidth)
  ctx.strokePath()
  ctx.restoreGState()
}

func drawGlassPanel(
  _ ctx: CGContext,
  _ rect: CGRect,
  radius: CGFloat,
  fill: RGBA,
  border: RGBA = Palette.rim,
  borderWidth: CGFloat = 1.0,
  shadowAlpha: CGFloat = 0.32,
  shadowRadius: CGFloat = 24
) {
  ctx.saveGState()
  if shadowAlpha > 0.01 {
    ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: shadowRadius, color: RGBA(0, 0, 0, shadowAlpha).cgColor)
  }
  ctx.addPath(roundedRectPath(rect, radius: radius))
  ctx.setFillColor(fill.cgColor)
  ctx.fillPath()
  ctx.restoreGState()

  // 顶部极细高光线
  ctx.saveGState()
  ctx.addPath(roundedRectPath(rect, radius: radius))
  ctx.clip()
  fillRoundRect(ctx, CGRect(x: rect.minX + 12, y: rect.minY, width: max(0, rect.width - 24), height: 1.0), radius: 0.5, color: RGBA(1, 1, 1, 0.14 * fill.a))
  ctx.restoreGState()

  strokeRoundRect(ctx, rect, radius: radius, color: border, lineWidth: borderWidth)
}

func drawGlow(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: RGBA, colorSpace: CGColorSpace) {
  guard color.a > 0.002, radius > 1 else { return }
  let colors = [color.cgColor, color.alpha(0.32).cgColor, color.alpha(0).cgColor] as CFArray
  let locs: [CGFloat] = [0.0, 0.45, 1.0]
  guard let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locs) else { return }
  ctx.saveGState()
  ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
  ctx.restoreGState()
}

func drawImage(_ image: NSImage, in rect: CGRect, cornerRadius: CGFloat = 0, ctx: CGContext, alpha: CGFloat = 1.0) {
  guard alpha > 0.005 else { return }
  ctx.saveGState()
  if cornerRadius > 0 {
    ctx.addPath(roundedRectPath(rect, radius: cornerRadius))
    ctx.clip()
  }
  image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
  ctx.restoreGState()
}

func drawSymbol(_ name: String, in rect: CGRect, color: RGBA, weight: NSFont.Weight = .semibold) {
  let cfg = NSImage.SymbolConfiguration(pointSize: min(rect.width, rect.height) * 0.78, weight: weight)
  guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
  let tinted = NSImage(size: img.size, flipped: false) { dst in
    img.draw(in: dst)
    color.nsColor.set()
    dst.fill(using: .sourceAtop)
    return true
  }
  let sz = tinted.size
  let drawR = CGRect(
    x: rect.midX - sz.width * 0.5,
    y: rect.midY - sz.height * 0.5,
    width: sz.width,
    height: sz.height
  )
  tinted.draw(in: drawR, from: .zero, operation: .sourceOver, fraction: color.a, respectFlipped: true, hints: nil)
}

func makeFont(size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false, rounded: Bool = false) -> NSFont {
  if mono {
    return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
  }
  let base = NSFont.systemFont(ofSize: size, weight: weight)
  if rounded, let desc = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: desc, size: size) {
    return f
  }
  return base
}

func measureText(_ text: String, font: NSFont) -> CGSize {
  let s = NSAttributedString(string: text, attributes: [.font: font])
  let b = s.size()
  return CGSize(width: ceil(b.width), height: ceil(b.height))
}

func drawText(
  _ text: String,
  at point: CGPoint,
  font: NSFont,
  color: RGBA,
  alignment: NSTextAlignment = .left,
  maxWidth: CGFloat? = nil
) {
  guard color.a > 0.002 else { return }
  let style = NSMutableParagraphStyle()
  style.alignment = alignment
  style.lineBreakMode = .byTruncatingTail
  let attrs: [NSAttributedString.Key: Any] = [
    .font: font,
    .foregroundColor: color.nsColor,
    .paragraphStyle: style,
  ]
  let attr = NSAttributedString(string: text, attributes: attrs)
  let sz = attr.size()
  if let maxW = maxWidth {
    let rect = CGRect(
      x: alignment == .center ? point.x - maxW * 0.5 : (alignment == .right ? point.x - maxW : point.x),
      y: point.y,
      width: maxW,
      height: ceil(sz.height) + 4
    )
    attr.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
  } else {
    let x: CGFloat
    switch alignment {
    case .center: x = point.x - sz.width * 0.5
    case .right: x = point.x - sz.width
    default: x = point.x
    }
    attr.draw(at: NSPoint(x: x, y: point.y))
  }
}

func drawTrafficLights(_ ctx: CGContext, origin: CGPoint, dotSize: CGFloat = 11, spacing: CGFloat = 7, alpha: CGFloat = 1.0) {
  let dots = [Palette.redDot, Palette.yellowDot, Palette.greenDot]
  for (i, c) in dots.enumerated() {
    let r = CGRect(x: origin.x + CGFloat(i) * (dotSize + spacing), y: origin.y, width: dotSize, height: dotSize)
    fillRoundRect(ctx, r, radius: dotSize * 0.5, color: c.alpha(alpha))
  }
}

func drawPill(
  _ ctx: CGContext,
  text: String,
  center: CGPoint,
  font: NSFont,
  textColor: RGBA,
  fill: RGBA,
  border: RGBA,
  padH: CGFloat = 16,
  height: CGFloat = 34
) -> CGRect {
  let tSz = measureText(text, font: font)
  let w = tSz.width + padH * 2
  let r = CGRect(x: center.x - w * 0.5, y: center.y - height * 0.5, width: w, height: height)
  fillRoundRect(ctx, r, radius: height * 0.5, color: fill)
  strokeRoundRect(ctx, r, radius: height * 0.5, color: border, lineWidth: 1.0)
  drawText(text, at: CGPoint(x: r.midX, y: r.midY - tSz.height * 0.52), font: font, color: textColor, alignment: .center)
  return r
}

// MARK: - 带真实透明 6-stop 渐隐遮罩的离屏跑马灯合成

func drawMaskedHorizontalStrip(
  into mainCtx: CGContext,
  colorSpace: CGColorSpace,
  destRect: CGRect,
  fadePixels: CGFloat = 34,
  overallAlpha: CGFloat = 1.0,
  drawContent: (CGContext, CGSize) -> Void
) {
  let pw = max(2, Int(ceil(destRect.width)))
  let ph = max(2, Int(ceil(destRect.height)))
  let bpr = pw * 4
  let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
  guard let offCtx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: bpr, space: colorSpace, bitmapInfo: info) else {
    return
  }
  offCtx.translateBy(x: 0, y: CGFloat(ph))
  offCtx.scaleBy(x: 1, y: -1)

  let prevGC = NSGraphicsContext.current
  NSGraphicsContext.current = NSGraphicsContext(cgContext: offCtx, flipped: true)
  drawContent(offCtx, CGSize(width: pw, height: ph))
  NSGraphicsContext.current = prevGC

  // 6-stop 水平柔和淡入淡出（destinationIn 在透明背景下完美渐隐，无暗边）
  let fadeFrac = min(0.18, max(0.05, fadePixels / CGFloat(pw)))
  let maskColors = [
    RGBA(1, 1, 1, 0.0).cgColor,
    RGBA(1, 1, 1, 0.45).cgColor,
    RGBA(1, 1, 1, 1.0).cgColor,
    RGBA(1, 1, 1, 1.0).cgColor,
    RGBA(1, 1, 1, 0.45).cgColor,
    RGBA(1, 1, 1, 0.0).cgColor,
  ] as CFArray
  let maskLocs: [CGFloat] = [0.0, fadeFrac * 0.45, fadeFrac, 1.0 - fadeFrac, 1.0 - fadeFrac * 0.45, 1.0]
  if let grad = CGGradient(colorsSpace: colorSpace, colors: maskColors, locations: maskLocs) {
    offCtx.saveGState()
    offCtx.setBlendMode(.destinationIn)
    offCtx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: CGFloat(pw), y: 0), options: [])
    offCtx.restoreGState()
  }

  if let cgImg = offCtx.makeImage() {
    mainCtx.saveGState()
    mainCtx.setAlpha(overallAlpha)
    // mainCtx 已经垂直翻转；CGContext.draw(image:in:) 会按未翻转方向画 CGImage，所以包一层局部翻转保证不倒置
    mainCtx.translateBy(x: destRect.minX, y: destRect.maxY)
    mainCtx.scaleBy(x: 1, y: -1)
    mainCtx.draw(cgImg, in: CGRect(x: 0, y: 0, width: destRect.width, height: destRect.height))
    mainCtx.restoreGState()
  }
}

// MARK: - 共用 UI 组件（MacStage 顶栏、跑马灯、卡片、40pt 底栏）

struct QuotaSampleChip {
  let label: String
  let appIndex: Int
  let period: String
  let pct: Int
  let healthColor: RGBA
  let speedText: String?
  let speedColor: RGBA
  let isActive: Bool
}

let promoQuotaChips: [QuotaSampleChip] = [
  QuotaSampleChip(label: "AG·Gem", appIndex: 0, period: "5h", pct: 95, healthColor: Palette.liveGreen, speedText: "86t/s", speedColor: Palette.liveGreen, isActive: true),
  QuotaSampleChip(label: "AG·CG", appIndex: 0, period: "7d", pct: 42, healthColor: Palette.urgentAmber, speedText: nil, speedColor: Palette.liveGreen, isActive: true),
  QuotaSampleChip(label: "Claude", appIndex: 1, period: "7d", pct: 64, healthColor: Palette.liveGreen, speedText: "62t/s", speedColor: Palette.appAG, isActive: false),
  QuotaSampleChip(label: "ChatGPT", appIndex: 2, period: "5h", pct: 85, healthColor: Palette.liveGreen, speedText: "107t/s", speedColor: Palette.liveGreen, isActive: false),
]

let promoTickerItems: [(appIndex: Int, name: String, text: String)] = [
  (0, "Antigravity", "核心模块重构完成，单元测试 306 项全部通过"),
  (1, "Claude", "已输出多端 API 契约与边界校验草案"),
  (2, "ChatGPT", "已整理本周里程碑摘要与发布检查清单"),
]

func drawLiveQuotaMarqueeStrip(
  _ ctx: CGContext,
  assets: Assets,
  rect: CGRect,
  t: Double,
  scale s: CGFloat = 1.0,
  alpha: CGFloat = 1.0
) {
  // 按 2x2 双排样式绘制并在水平跑马灯中以 28*s pt/s 匀速循环滚动
  drawMaskedHorizontalStrip(into: ctx, colorSpace: assets.colorSpace, destRect: rect, fadePixels: 28 * s, overallAlpha: alpha) { oc, sz in
    let speedPt: CGFloat = 28 * s
    let colW: CGFloat = 178 * s
    let colGap: CGFloat = 8 * s
    let pairSpacing = colW + colGap
    let unitW = pairSpacing * 2 + 16 * s // 两对 2x2 列组成完整 4 项循环
    let shift = CGFloat(t) * speedPt
    let offset = shift.truncatingRemainder(dividingBy: unitW)

    let copies = Int(ceil((sz.width + unitW) / unitW)) + 1
    for c in 0..<copies {
      let baseX = CGFloat(c) * unitW - offset
      for col in 0..<2 {
        let cx = baseX + CGFloat(col) * pairSpacing
        for row in 0..<2 {
          let chipIdx = col * 2 + row
          let item = promoQuotaChips[chipIdx]
          let app = assets.apps[item.appIndex]
          let chipH: CGFloat = 15.5 * s
          let cy = (sz.height - (chipH * 2 + 2.5 * s)) * 0.5 + CGFloat(row) * (chipH + 2.5 * s)
          let cr = CGRect(x: cx, y: cy, width: colW, height: chipH)

          let fillA: CGFloat = item.isActive ? 0.22 : 0.13
          let strokeA: CGFloat = item.isActive ? 0.88 : 0.56
          fillRoundRect(oc, cr, radius: chipH * 0.5, color: app.tint.alpha(fillA))
          strokeRoundRect(oc, cr, radius: chipH * 0.5, color: app.tint.alpha(strokeA), lineWidth: (item.isActive ? 1.1 : 0.8) * s)

          let iconSz: CGFloat = 10.5 * s
          drawImage(app.icon, in: CGRect(x: cr.minX + 5 * s, y: cr.midY - iconSz * 0.5, width: iconSz, height: iconSz), cornerRadius: 2.5 * s, ctx: oc)
          let lblF = makeFont(size: 8.8 * s, weight: .semibold)
          drawText(item.label, at: CGPoint(x: cr.minX + 18.5 * s, y: cr.midY - 5.5 * s), font: lblF, color: app.tint)

          // 迷你进度条
          let barR = CGRect(x: cr.minX + 62 * s, y: cr.midY - 1.8 * s, width: 17 * s, height: 3.6 * s)
          fillRoundRect(oc, barR, radius: 1.8 * s, color: item.healthColor.alpha(0.22))
          fillRoundRect(oc, CGRect(x: barR.minX, y: barR.minY, width: max(2 * s, barR.width * CGFloat(item.pct) / 100.0), height: barR.height), radius: 1.8 * s, color: item.healthColor)

          let pctF = makeFont(size: 8.2 * s, weight: .bold, mono: true)
          drawText("\(item.period) \(item.pct)%", at: CGPoint(x: barR.maxX + 4 * s, y: cr.midY - 5.2 * s), font: pctF, color: item.healthColor)

          if let spd = item.speedText {
            let spdF = makeFont(size: 7.8 * s, weight: .semibold, mono: true)
            drawText("⚡\(spd)", at: CGPoint(x: cr.maxX - 5 * s, y: cr.midY - 5.0 * s), font: spdF, color: item.speedColor, alignment: .right)
          }
        }
      }
    }
  }
}

func drawAgentTickerStrip(
  _ ctx: CGContext,
  assets: Assets,
  rect: CGRect,
  t: Double,
  fontSize: CGFloat = 13.0,
  scale s: CGFloat = 1.0,
  alpha: CGFloat = 1.0
) {
  drawMaskedHorizontalStrip(into: ctx, colorSpace: assets.colorSpace, destRect: rect, fadePixels: 34 * s, overallAlpha: alpha) { oc, sz in
    let font = makeFont(size: fontSize * s, weight: .medium)
    let boldFont = makeFont(size: fontSize * s, weight: .semibold)
    let gap: CGFloat = 46 * s

    var segmentWidths: [CGFloat] = []
    for it in promoTickerItems {
      let app = assets.apps[it.appIndex]
      let nw = measureText(it.name, font: boldFont).width
      let tw = measureText(it.text, font: font).width
      segmentWidths.append(12 * s + nw + 8 * s + tw + gap)
      _ = app
    }
    let unitW = max(1, segmentWidths.reduce(0, +))
    let shift = CGFloat(t) * (28.0 * s)
    let offset = shift.truncatingRemainder(dividingBy: unitW)
    let copies = Int(ceil((sz.width + unitW) / unitW)) + 1

    for c in 0..<copies {
      var x = CGFloat(c) * unitW - offset
      for (idx, it) in promoTickerItems.enumerated() {
        let app = assets.apps[it.appIndex]
        let dotR = CGRect(x: x, y: sz.height * 0.5 - 3.5 * s, width: 7 * s, height: 7 * s)
        fillRoundRect(ctx: oc, dotR, radius: 3.5 * s, color: app.tint)
        let nw = measureText(it.name, font: boldFont).width
        let th = measureText(it.name, font: boldFont).height
        drawText(it.name, at: CGPoint(x: x + 12 * s, y: sz.height * 0.5 - th * 0.52), font: boldFont, color: app.tint)
        drawText("· " + it.text, at: CGPoint(x: x + 12 * s + nw + 6 * s, y: sz.height * 0.5 - th * 0.52), font: font, color: Palette.textPrimary.alpha(0.90))
        x += segmentWidths[idx]
      }
    }
  }
}

private func fillRoundRect(ctx: CGContext, _ rect: CGRect, radius: CGFloat, color: RGBA) {
  fillRoundRect(ctx, rect, radius: radius, color: color)
}

func drawStageTopRow(
  _ ctx: CGContext,
  assets: Assets,
  rect: CGRect,
  modeIsStage: Bool,
  alpha: CGFloat = 1.0
) {
  let rx = rect.minX
  let cy = rect.midY
  if modeIsStage {
    drawTrafficLights(ctx, origin: CGPoint(x: rx + 14, y: cy - 5.5), dotSize: 10, spacing: 6, alpha: alpha)
  }
  let clockX = rx + (modeIsStage ? 72 : 24)
  drawText("21:30", at: CGPoint(x: clockX, y: cy - 15), font: makeFont(size: 24, weight: .light, rounded: true), color: Palette.textPrimary.alpha(alpha))
  fillRoundRect(ctx, CGRect(x: clockX + 74, y: cy - 3, width: 6, height: 6), radius: 3, color: Palette.liveGreen.alpha(alpha))
  drawText("6 在线", at: CGPoint(x: clockX + 85, y: cy - 7), font: makeFont(size: 11, weight: .medium), color: Palette.textSecondary.alpha(alpha))

  // 仪表胶囊（全通用指标）
  let pebbles = [("24ms", "延迟", Palette.liveGreen), ("CPU 28%", "负载", Palette.accent), ("11.2G", "内存", Palette.appAG)]
  var px = clockX + 148
  for (v, k, c) in pebbles {
    let r = CGRect(x: px, y: cy - 15, width: 84, height: 30)
    fillRoundRect(ctx, r, radius: 15, color: Palette.cardElevated.alpha(0.75 * alpha))
    strokeRoundRect(ctx, r, radius: 15, color: Palette.rim.alpha(alpha), lineWidth: 0.8)
    drawText(v, at: CGPoint(x: r.midX, y: r.minY + 4), font: makeFont(size: 10.5, weight: .bold, mono: true), color: c.alpha(alpha), alignment: .center)
    drawText(k, at: CGPoint(x: r.midX, y: r.minY + 17), font: makeFont(size: 8.5, weight: .medium), color: Palette.textSecondary.alpha(alpha), alignment: .center)
    px += 92
  }

  // 右侧模式分段按钮 [空间 | 舞台]
  let segR = CGRect(x: rect.maxX - 246, y: cy - 15, width: 112, height: 30)
  fillRoundRect(ctx, segR, radius: 15, color: Palette.cardElevated.alpha(0.9 * alpha))
  strokeRoundRect(ctx, segR, radius: 15, color: Palette.rim.alpha(alpha), lineWidth: 0.8)
  let pillW: CGFloat = 52
  let activeSegR = CGRect(x: modeIsStage ? segR.minX + 57 : segR.minX + 3, y: segR.minY + 3, width: pillW, height: 24)
  fillRoundRect(ctx, activeSegR, radius: 12, color: Palette.accent.alpha(alpha))
  drawText("空间", at: CGPoint(x: segR.minX + 29, y: segR.midY - 7), font: makeFont(size: 11.5, weight: .semibold), color: (modeIsStage ? Palette.textSecondary : RGBA(0.08, 0.08, 0.10)).alpha(alpha), alignment: .center)
  drawText("舞台", at: CGPoint(x: segR.minX + 83, y: segR.midY - 7), font: makeFont(size: 11.5, weight: .semibold), color: (modeIsStage ? RGBA(0.08, 0.08, 0.10) : Palette.textSecondary).alpha(alpha), alignment: .center)

  // 右侧主题切换小圆按钮
  let themePill = CGRect(x: rect.maxX - 122, y: cy - 14, width: 104, height: 28)
  fillRoundRect(ctx, themePill, radius: 14, color: Palette.cardElevated.alpha(0.75 * alpha))
  strokeRoundRect(ctx, themePill, radius: 14, color: Palette.rim.alpha(alpha), lineWidth: 0.8)
  drawText("暗夜 · 已授权", at: CGPoint(x: themePill.midX, y: themePill.midY - 6.5), font: makeFont(size: 10.5, weight: .medium), color: Palette.textSecondary.alpha(alpha), alignment: .center)
}

func drawDemoWindowCard(
  _ ctx: CGContext,
  app: DemoApp,
  rect: CGRect,
  highlighted: Bool = false,
  alpha: CGFloat = 1.0,
  compact: Bool = false
) {
  let fill = highlighted ? Palette.cardElevated : Palette.cardBg
  let border = highlighted ? app.tint.alpha(0.85 * alpha) : Palette.rim.alpha(alpha)
  drawGlassPanel(ctx, rect, radius: 14, fill: fill.alpha(alpha), border: border, borderWidth: highlighted ? 1.5 : 1.0, shadowAlpha: 0.34 * alpha)

  // 顶栏
  let headerH: CGFloat = compact ? 32 : 36
  let headerR = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: headerH)
  drawTrafficLights(ctx, origin: CGPoint(x: rect.minX + 12, y: rect.minY + (headerH - 9) * 0.5), dotSize: 8.5, spacing: 5, alpha: alpha)

  let iconSz: CGFloat = compact ? 16 : 18
  let iconR = CGRect(x: rect.minX + 54, y: rect.minY + (headerH - iconSz) * 0.5, width: iconSz, height: iconSz)
  drawImage(app.icon, in: iconR, cornerRadius: 4, ctx: ctx, alpha: alpha)
  drawText(app.name, at: CGPoint(x: iconR.maxX + 7, y: rect.minY + headerH * 0.5 - 7.5), font: makeFont(size: 12.5, weight: .semibold), color: Palette.textPrimary.alpha(alpha))

  if rect.width > 240 {
    let badgeR = CGRect(x: rect.maxX - 88, y: rect.minY + 8, width: 76, height: headerH - 16)
    fillRoundRect(ctx, badgeR, radius: 6, color: app.tint.alpha(0.16 * alpha))
    drawText(app.badge, at: CGPoint(x: badgeR.midX, y: badgeR.midY - 6), font: makeFont(size: 10, weight: .medium), color: app.tint.alpha(alpha), alignment: .center)
  }

  // 分割线
  fillRoundRect(ctx, CGRect(x: rect.minX + 1, y: headerR.maxY, width: rect.width - 2, height: 1), radius: 0, color: Palette.rim.alpha(0.7 * alpha))

  // 内容行（100% 脱敏演示内容 + 优雅占位骨架线）
  var ly = headerR.maxY + 14
  let lineFont = makeFont(size: compact ? 11.5 : 12.5, weight: .regular)
  for (i, line) in app.summaryLines.enumerated() {
    if ly + 22 > rect.maxY - 38 { break }
    drawText(line, at: CGPoint(x: rect.minX + 16, y: ly), font: lineFont, color: (i == 0 ? Palette.textPrimary : Palette.textSecondary).alpha(alpha), maxWidth: rect.width - 32)
    ly += compact ? 22 : 25
  }

  // 模拟工作区视觉纹理（代码条 / 卡片条）
  let skelStartY = ly + 6
  let skelWidths: [CGFloat] = [0.74, 0.58, 0.86, 0.48]
  for (idx, frac) in skelWidths.enumerated() {
    let sy = skelStartY + CGFloat(idx) * 18
    if sy + 10 > rect.maxY - 46 { break }
    let sr = CGRect(x: rect.minX + 16, y: sy, width: max(30, (rect.width - 42) * frac), height: 8)
    fillRoundRect(ctx, sr, radius: 4, color: (idx == 1 ? app.tint.alpha(0.24 * alpha) : RGBA(1, 1, 1, 0.08 * alpha)))
  }

  // 底部快捷输入栏
  if rect.height > 150 {
    let barR = CGRect(x: rect.minX + 12, y: rect.maxY - 34, width: rect.width - 24, height: 24)
    fillRoundRect(ctx, barR, radius: 12, color: Palette.inputBg.alpha(alpha))
    strokeRoundRect(ctx, barR, radius: 12, color: Palette.rim.alpha(0.8 * alpha), lineWidth: 0.75)
    drawText("发送指令到 \(app.name)…", at: CGPoint(x: barR.minX + 12, y: barR.midY - 6), font: makeFont(size: 10.5), color: Palette.textMuted.alpha(alpha))
  }
}

func drawBottomControlBar(
  _ ctx: CGContext,
  assets: Assets,
  rect: CGRect,
  activeCols: Int,
  orderedIndices: [Int],
  activeAppIdx: Int,
  visibleIndices: Set<Int>,
  dragState: (dragIdx: Int, ghostX: CGFloat, insertX: CGFloat)? = nil,
  scale s: CGFloat = 1.0,
  alpha: CGFloat = 1.0
) {
  drawGlassPanel(ctx, rect, radius: rect.height * 0.5, fill: Palette.panelBg.alpha(alpha), border: Palette.rimBright.alpha(0.85 * alpha), borderWidth: 1.0, shadowAlpha: 0.36 * alpha)

  let cy = rect.midY
  var x = rect.minX + 12 * s

  // 0. 左下角：纯图标系统 Apps 启动键（无「应用」文字）
  let appsBtnSz = 30 * s
  let appsBtnR = CGRect(x: x, y: cy - appsBtnSz * 0.5, width: appsBtnSz, height: appsBtnSz)
  fillRoundRect(ctx, appsBtnR, radius: 9 * s, color: Palette.inputBg.alpha(0.88 * alpha))
  strokeRoundRect(ctx, appsBtnR, radius: 9 * s, color: Palette.rim.alpha(0.8 * alpha), lineWidth: 0.8 * s)
  let appsIconSz = 22 * s
  drawImage(assets.appsLauncherIcon, in: CGRect(x: appsBtnR.midX - appsIconSz * 0.5, y: appsBtnR.midY - appsIconSz * 0.5, width: appsIconSz, height: appsIconSz), cornerRadius: 5.5 * s, ctx: ctx, alpha: alpha)
  x += appsBtnSz + 9 * s

  // 分割线
  fillRoundRect(ctx, CGRect(x: x, y: cy - 10 * s, width: 1 * s, height: 20 * s), radius: 0.5, color: Palette.rim.alpha(0.75 * alpha))
  x += 10 * s

  // 1. [1栏 | 2栏 | 3栏]
  let segW = 38 * s
  let segPad = 2.5 * s
  let colBoxW = segW * 3 + segPad * 2 + 4 * s
  let colBoxH = 29 * s
  let colBoxR = CGRect(x: x, y: cy - colBoxH * 0.5, width: colBoxW, height: colBoxH)
  fillRoundRect(ctx, colBoxR, radius: colBoxH * 0.5, color: Palette.inputBg.alpha(0.9 * alpha))
  strokeRoundRect(ctx, colBoxR, radius: colBoxH * 0.5, color: Palette.rim.alpha(0.8 * alpha), lineWidth: 0.75 * s)
  for cols in 1...3 {
    let bx = colBoxR.minX + segPad + CGFloat(cols - 1) * (segW + 2 * s)
    let br = CGRect(x: bx, y: colBoxR.minY + segPad, width: segW, height: 24 * s)
    let act = (cols == activeCols)
    if act {
      fillRoundRect(ctx, br, radius: br.height * 0.5, color: Palette.accent.alpha(alpha))
    }
    drawText("\(cols)栏", at: CGPoint(x: br.midX, y: br.midY - 6.5 * s), font: makeFont(size: 11 * s, weight: act ? .semibold : .medium), color: (act ? RGBA(0.08, 0.08, 0.10) : Palette.textSecondary).alpha(alpha), alignment: .center)
  }
  x = colBoxR.maxX + 9 * s

  // 2. 左滚箭头
  drawSymbol("chevron.left", in: CGRect(x: x, y: cy - 12 * s, width: 22 * s, height: 24 * s), color: Palette.textSecondary.alpha(0.75 * alpha))
  x += 26 * s

  // 右侧滑块与页码预留
  let pageText = "1-\(min(activeCols, orderedIndices.count))/\(orderedIndices.count)"
  let pageW = 64 * s
  let sliderW = 110 * s
  let rightArrowW = 24 * s
  let rightTotal = rightArrowW + sliderW + pageW + 28 * s
  let trackW = max(120 * s, rect.maxX - 12 * s - rightTotal - x)

  // 3. 中间：同心胶囊全量 App 轨道（无 pin 符号，按品牌色微染）
  let trackH = 32 * s
  let trackR = CGRect(x: x, y: cy - trackH * 0.5, width: trackW, height: trackH)
  fillRoundRect(ctx, trackR, radius: trackH * 0.5, color: Palette.inputBg.alpha(0.76 * alpha))
  strokeRoundRect(ctx, trackR, radius: trackH * 0.5, color: Palette.rim.alpha(0.65 * alpha), lineWidth: 0.75 * s)

  let n = max(1, orderedIndices.count)
  let itemW = trackW / CGFloat(n)
  for (pos, appIdx) in orderedIndices.enumerated() {
    let app = assets.apps[appIdx]
    let ir = CGRect(x: trackR.minX + CGFloat(pos) * itemW, y: trackR.minY, width: itemW, height: trackH)
    let isPrim = (appIdx == activeAppIdx)
    let isVis = visibleIndices.contains(appIdx)
    let isBeingDragged = (dragState?.dragIdx == appIdx)
    let itemA = isBeingDragged ? alpha * 0.24 : alpha

    let pillR = ir.insetBy(dx: 2.5 * s, dy: 2.5 * s)
    if isPrim {
      fillRoundRect(ctx, pillR, radius: pillR.height * 0.5, color: app.tint.alpha(0.24 * itemA))
      strokeRoundRect(ctx, pillR, radius: pillR.height * 0.5, color: app.tint.alpha(0.84 * itemA), lineWidth: 1.05 * s)
    } else if isVis {
      fillRoundRect(ctx, pillR, radius: pillR.height * 0.5, color: app.tint.alpha(0.12 * itemA))
      strokeRoundRect(ctx, pillR, radius: pillR.height * 0.5, color: app.tint.alpha(0.42 * itemA), lineWidth: 0.75 * s)
    }

    let iSz = 18 * s
    let showTitle = itemW >= 62 * s
    let contentStartX = showTitle ? (ir.minX + 10 * s) : (ir.midX - iSz * 0.5)
    drawImage(app.icon, in: CGRect(x: contentStartX, y: ir.midY - iSz * 0.5, width: iSz, height: iSz), cornerRadius: 4.5 * s, ctx: ctx, alpha: itemA)
    if showTitle {
      drawText(
        app.name,
        at: CGPoint(x: contentStartX + iSz + 5 * s, y: ir.midY - 6.8 * s),
        font: makeFont(size: 11 * s, weight: isPrim ? .semibold : .medium),
        color: Palette.textPrimary.alpha((isPrim ? 1.0 : (isVis ? 0.92 : 0.74)) * itemA),
        maxWidth: max(20, ir.width - iSz - 24 * s)
      )
    }
    if isPrim && itemW >= 84 * s {
      fillRoundRect(ctx, CGRect(x: ir.maxX - 13 * s, y: ir.midY - 2.2 * s, width: 4.5 * s, height: 4.5 * s), radius: 2.25 * s, color: app.tint.alpha(itemA))
    }
  }

  // 拖拽插入线与浮动胶囊
  if let ds = dragState {
    let insX = trackR.minX + ds.insertX * trackR.width
    fillRoundRect(ctx, CGRect(x: insX - 1.5 * s, y: trackR.minY + 2 * s, width: 3 * s, height: trackH - 4 * s), radius: 1.5 * s, color: Palette.accent.alpha(alpha))

    let gApp = assets.apps[ds.dragIdx]
    let gw = max(92 * s, itemW * 0.92)
    let gh = 29 * s
    let gx = trackR.minX + ds.ghostX * trackR.width - gw * 0.5
    let gr = CGRect(x: gx, y: trackR.midY - gh * 0.5 - 6 * s, width: gw, height: gh)
    drawGlassPanel(ctx, gr, radius: gh * 0.5, fill: Palette.cardElevated.alpha(alpha), border: gApp.tint.alpha(0.95 * alpha), borderWidth: 1.3 * s, shadowAlpha: 0.45 * alpha, shadowRadius: 10 * s)
    drawImage(gApp.icon, in: CGRect(x: gr.minX + 9 * s, y: gr.midY - 9 * s, width: 18 * s, height: 18 * s), cornerRadius: 4.5 * s, ctx: ctx, alpha: alpha)
    drawText(gApp.name, at: CGPoint(x: gr.minX + 32 * s, y: gr.midY - 6.8 * s), font: makeFont(size: 11 * s, weight: .semibold), color: Palette.textPrimary.alpha(alpha))
  }

  // 4. 右箭头
  var rx = trackR.maxX + 8 * s
  drawSymbol("chevron.right", in: CGRect(x: rx, y: cy - 12 * s, width: 22 * s, height: 24 * s), color: Palette.textPrimary.alpha(0.85 * alpha))
  rx += 28 * s

  // 5. 同心 10pt 细滑块
  let slH = 10 * s
  let slR = CGRect(x: rx, y: cy - slH * 0.5, width: sliderW, height: slH)
  fillRoundRect(ctx, slR, radius: slH * 0.5, color: Palette.inputBg.alpha(0.9 * alpha))
  strokeRoundRect(ctx, slR, radius: slH * 0.5, color: Palette.rim.alpha(0.75 * alpha), lineWidth: 0.75 * s)
  let thumbR = CGRect(x: slR.minX + 2 * s, y: slR.minY + 2 * s, width: max(26 * s, (slR.width - 4 * s) * 0.45), height: slH - 4 * s)
  fillRoundRect(ctx, thumbR, radius: thumbR.height * 0.5, color: Palette.accent.alpha(0.55 * alpha))
  strokeRoundRect(ctx, thumbR, radius: thumbR.height * 0.5, color: Palette.accent.alpha(0.88 * alpha), lineWidth: 0.8 * s)
  rx = slR.maxX + 9 * s

  // 6. 页码胶囊
  let pgH = 22 * s
  let pgR = CGRect(x: rx, y: cy - pgH * 0.5, width: pageW, height: pgH)
  fillRoundRect(ctx, pgR, radius: pgH * 0.5, color: Palette.inputBg.alpha(0.72 * alpha))
  drawText(pageText, at: CGPoint(x: pgR.midX, y: pgR.midY - 6 * s), font: makeFont(size: 10 * s, weight: .medium, mono: true), color: Palette.textSecondary.alpha(alpha), alignment: .center)
}

func drawCursorArrow(_ ctx: CGContext, at pt: CGPoint, scale: CGFloat = 1.0, alpha: CGFloat = 1.0) {
  ctx.saveGState()
  ctx.translateBy(x: pt.x, y: pt.y)
  ctx.scaleBy(x: scale, y: scale)
  let p = CGMutablePath()
  p.move(to: .zero)
  p.addLine(to: CGPoint(x: 0, y: 20))
  p.addLine(to: CGPoint(x: 5.5, y: 15.5))
  p.addLine(to: CGPoint(x: 9.5, y: 23))
  p.addLine(to: CGPoint(x: 12.5, y: 21.5))
  p.addLine(to: CGPoint(x: 8.5, y: 14))
  p.addLine(to: CGPoint(x: 14.5, y: 13.5))
  p.closeSubpath()
  ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 5, color: RGBA(0, 0, 0, 0.5 * alpha).cgColor)
  ctx.addPath(p)
  ctx.setFillColor(RGBA(1, 1, 1, alpha).cgColor)
  ctx.fillPath()
  ctx.addPath(p)
  ctx.setStrokeColor(RGBA(0.08, 0.08, 0.12, alpha).cgColor)
  ctx.setLineWidth(1.4)
  ctx.strokePath()
  ctx.restoreGState()
}

// MARK: - 6 幕场景

func renderScene1Hero(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  let u = easeOutCubic((t - 0.1) / 0.9)
  let breathe = 0.5 + 0.5 * sin(t * 1.6)
  drawGlow(ctx, center: CGPoint(x: 960, y: 390), radius: CGFloat(390 + 40 * breathe), color: Palette.accent.alpha(CGFloat(0.24 * alpha)), colorSpace: assets.colorSpace)

  let iconScale = lerp(0.82, 1.0, u)
  let iconSz: CGFloat = 184 * CGFloat(iconScale)
  let iconRect = CGRect(x: 960 - iconSz * 0.5, y: 235 + (184 - iconSz) * 0.5, width: iconSz, height: iconSz)
  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: 18), blur: 38, color: RGBA(0, 0, 0, CGFloat(0.55 * alpha)).cgColor)
  drawImage(assets.appIcon, in: iconRect, cornerRadius: 42 * CGFloat(iconScale), ctx: ctx, alpha: CGFloat(alpha))
  ctx.restoreGState()

  let titleA = alpha * easeOutCubic((t - 0.35) / 0.7)
  let titleY = lerp(472, 448, easeOutCubic((t - 0.35) / 0.7))
  drawText("MacStage", at: CGPoint(x: 960, y: titleY), font: makeFont(size: 86, weight: .bold, rounded: true), color: Palette.textPrimary.alpha(CGFloat(titleA)), alignment: .center)

  let subA = alpha * easeOutCubic((t - 0.65) / 0.7)
  let subY = lerp(572, 554, easeOutCubic((t - 0.65) / 0.7))
  drawText("纯原生 macOS 桌面与 AI Agent 工作台", at: CGPoint(x: 960, y: subY), font: makeFont(size: 31, weight: .medium), color: Palette.textSecondary.alpha(CGFloat(subA)), alignment: .center)

  let badges = ["SwiftUI + AppKit", "纯本地零服务", "macOS 14+"]
  let bA = alpha * easeOutCubic((t - 1.0) / 0.7)
  let startX: CGFloat = 960 - 210
  for (idx, b) in badges.enumerated() {
    let bx = startX + CGFloat(idx) * 210
    _ = drawPill(
      ctx,
      text: b,
      center: CGPoint(x: bx, y: 642),
      font: makeFont(size: 16, weight: .semibold),
      textColor: Palette.accent.alpha(CGFloat(bA)),
      fill: Palette.accent.alpha(CGFloat(0.14 * bA)),
      border: Palette.accent.alpha(CGFloat(0.45 * bA)),
      padH: 20,
      height: 36
    )
  }
}

func renderScene2ChaosToOrder(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("告别频繁 ⌘Tab，多窗口一屏协同", at: CGPoint(x: 960, y: 86), font: makeFont(size: 46, weight: .bold), color: Palette.textPrimary.alpha(CGFloat(alpha)), alignment: .center)
  drawText("无需手动拖拉对齐，一键将分散窗口收拢至统一舞台", at: CGPoint(x: 960, y: 146), font: makeFont(size: 21, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)), alignment: .center)

  // 外框舞台边界（吸附时渐亮）
  let morph = easeInOutCubic((t - 7.15) / 1.45)
  let stageRect = CGRect(x: 210, y: 212, width: 1500, height: 706)
  if morph > 0.05 {
    drawGlassPanel(ctx, stageRect, radius: 22, fill: Palette.panelBg.alpha(CGFloat(0.55 * morph * alpha)), border: Palette.accent.alpha(CGFloat(0.55 * morph * alpha)), borderWidth: 1.5, shadowAlpha: CGFloat(0.28 * morph * alpha))
  }

  let chaoticRects: [CGRect] = [
    CGRect(x: 240, y: 260, width: 470, height: 310),
    CGRect(x: 560, y: 220, width: 490, height: 325),
    CGRect(x: 910, y: 280, width: 460, height: 300),
    CGRect(x: 1180, y: 240, width: 460, height: 315),
    CGRect(x: 340, y: 500, width: 480, height: 300),
    CGRect(x: 860, y: 515, width: 490, height: 305),
  ]

  var gridRects: [CGRect] = []
  let padX: CGFloat = 28
  let padY: CGFloat = 28
  let gap: CGFloat = 20
  let cw = (stageRect.width - padX * 2 - gap * 2) / 3.0
  let ch = (stageRect.height - padY * 2 - gap) / 2.0
  for row in 0..<2 {
    for col in 0..<3 {
      gridRects.append(CGRect(
        x: stageRect.minX + padX + CGFloat(col) * (cw + gap),
        y: stageRect.minY + padY + CGFloat(row) * (ch + gap),
        width: cw,
        height: ch
      ))
    }
  }

  for (idx, app) in assets.apps.enumerated() {
    let driftX = sin(t * 2.1 + Double(idx) * 1.4) * 14.0 * (1.0 - morph)
    let driftY = cos(t * 1.8 + Double(idx) * 1.1) * 10.0 * (1.0 - morph)
    let r = lerpRect(chaoticRects[idx], gridRects[idx], morph).offsetBy(dx: driftX, dy: driftY)
    drawDemoWindowCard(ctx, app: app, rect: r, highlighted: morph > 0.7 && idx == 0, alpha: CGFloat(alpha), compact: true)
  }

  // 前半段 ⌘Tab 徽章 -> 后半段「统一舞台已就绪」
  if morph < 0.7 {
    let cmdA = alpha * (1.0 - morph / 0.7) * (0.75 + 0.25 * sin(t * 5.0))
    _ = drawPill(ctx, text: "⌘ Tab  切换打断心流…", center: CGPoint(x: 960, y: 560), font: makeFont(size: 20, weight: .bold), textColor: Palette.textPrimary.alpha(CGFloat(cmdA)), fill: Palette.panelBg.alpha(CGFloat(0.92 * cmdA)), border: Palette.urgentAmber.alpha(CGFloat(0.8 * cmdA)), padH: 22, height: 46)
  }
  if morph > 0.75 {
    let readyA = alpha * smoothstep(0.75, 1.0, morph)
    _ = drawPill(ctx, text: "✓ 统一舞台已就绪 · 6 个工作区同屏可控", center: CGPoint(x: 960, y: stageRect.minY - 24), font: makeFont(size: 14, weight: .semibold), textColor: Palette.liveGreen.alpha(CGFloat(readyA)), fill: Palette.panelBg.alpha(CGFloat(0.85 * readyA)), border: Palette.liveGreen.alpha(CGFloat(0.45 * readyA)), padH: 16, height: 30)
  }
}

func renderScene3Spatial(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("01 · 空间模式  Spatial View", at: CGPoint(x: 190, y: 54), font: makeFont(size: 24, weight: .bold), color: Palette.accent.alpha(CGFloat(alpha)))
  drawText("高密度卡片墙 + 居中匀速跑马灯，一览多路任务进展", at: CGPoint(x: 190, y: 90), font: makeFont(size: 20, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  let winR = CGRect(x: 190, y: 140, width: 1540, height: 792)
  drawGlassPanel(ctx, winR, radius: 22, fill: Palette.panelBg.alpha(CGFloat(0.84 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.2, shadowAlpha: CGFloat(0.45 * alpha))

  // 第一行顶栏
  let topR = CGRect(x: winR.minX, y: winR.minY + 4, width: winR.width, height: 50)
  drawStageTopRow(ctx, assets: assets, rect: topR, modeIsStage: false, alpha: CGFloat(alpha))
  fillRoundRect(ctx, CGRect(x: winR.minX + 1, y: topR.maxY + 2, width: winR.width - 2, height: 1), radius: 0, color: Palette.rim.alpha(CGFloat(alpha)))

  // 第二行工具栏：左模式切换 + 居中匀速跑马灯 + 右自动排布
  let bar2Y = topR.maxY + 12
  let leftToggle = CGRect(x: winR.minX + 22, y: bar2Y, width: 176, height: 28)
  fillRoundRect(ctx, leftToggle, radius: 14, color: Palette.cardElevated.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, leftToggle, radius: 14, color: Palette.rim.alpha(CGFloat(alpha)), lineWidth: 0.9)
  fillRoundRect(ctx, CGRect(x: leftToggle.minX + 3, y: leftToggle.minY + 3, width: 88, height: 22), radius: 11, color: Palette.accent.alpha(CGFloat(alpha)))
  drawText("原生会话流", at: CGPoint(x: leftToggle.minX + 47, y: leftToggle.midY - 6.5), font: makeFont(size: 10.5, weight: .semibold), color: RGBA(0.08, 0.08, 0.10).alpha(CGFloat(alpha)), alignment: .center)
  drawText("实景画面", at: CGPoint(x: leftToggle.minX + 132, y: leftToggle.midY - 6.5), font: makeFont(size: 10.5, weight: .medium), color: Palette.textSecondary.alpha(CGFloat(alpha)), alignment: .center)

  // 居中匀速淡入淡出跑马灯
  let tickerR = CGRect(x: winR.minX + 260, y: bar2Y, width: winR.width - 520, height: 28)
  drawAgentTickerStrip(ctx, assets: assets, rect: tickerR, t: t, fontSize: 13.0, scale: 1.0, alpha: CGFloat(alpha))

  let autoBtn = CGRect(x: winR.maxX - 118, y: bar2Y, width: 96, height: 28)
  fillRoundRect(ctx, autoBtn, radius: 14, color: Palette.accent.alpha(CGFloat(alpha)))
  drawText("自动排布", at: CGPoint(x: autoBtn.midX, y: autoBtn.midY - 6.5), font: makeFont(size: 11, weight: .semibold), color: RGBA(0.08, 0.08, 0.10).alpha(CGFloat(alpha)), alignment: .center)

  // 6 张交错浮现卡片
  let padX: CGFloat = 24
  let gapX: CGFloat = 18
  let gapY: CGFloat = 18
  let cw = (winR.width - padX * 2 - gapX * 2) / 3.0
  let ch: CGFloat = 312
  let startY = bar2Y + 42

  for (idx, app) in assets.apps.enumerated() {
    let row = idx / 3
    let col = idx % 3
    let appear = easeOutCubic((t - (10.15 + Double(idx) * 0.12)) / 0.55)
    let dy = CGFloat((1.0 - appear) * 24.0)
    let cardR = CGRect(x: winR.minX + padX + CGFloat(col) * (cw + gapX), y: startY + CGFloat(row) * (ch + gapY) + dy, width: cw, height: ch)
    let highlightPulse = (t > 13.3 && idx == 0)
    drawDemoWindowCard(ctx, app: app, rect: cardR, highlighted: highlightPulse, alpha: CGFloat(alpha * appear))
  }

  if t > 13.3 {
    let hintA = alpha * smoothstep(13.3, 13.8, t)
    _ = drawPill(ctx, text: "单击放大交互 · 双击进入统一舞台", center: CGPoint(x: 960, y: winR.maxY - 24), font: makeFont(size: 13, weight: .semibold), textColor: Palette.accent.alpha(CGFloat(hintA)), fill: Palette.panelBg.alpha(CGFloat(0.92 * hintA)), border: Palette.accent.alpha(CGFloat(0.55 * hintA)), padH: 18, height: 30)
  }
}

func renderScene4UnifiedStage(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("02 · 统一舞台  1 / 2 / 3 栏真实窗口", at: CGPoint(x: 190, y: 54), font: makeFont(size: 24, weight: .bold), color: Palette.accent.alpha(CGFloat(alpha)))
  drawText("严格等宽零重叠并排，直达原生应用内操控", at: CGPoint(x: 190, y: 90), font: makeFont(size: 20, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  let winR = CGRect(x: 190, y: 140, width: 1540, height: 792)
  drawGlassPanel(ctx, winR, radius: 22, fill: Palette.panelBg.alpha(CGFloat(0.86 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.2, shadowAlpha: CGFloat(0.45 * alpha))

  // 顶栏两行
  let topR = CGRect(x: winR.minX, y: winR.minY + 4, width: winR.width, height: 44)
  drawStageTopRow(ctx, assets: assets, rect: topR, modeIsStage: true, alpha: CGFloat(alpha))

  let row2R = CGRect(x: winR.minX, y: topR.maxY + 4, width: winR.width, height: 38)
  fillRoundRect(ctx, CGRect(x: winR.minX + 1, y: row2R.minY - 2, width: winR.width - 2, height: 0.75), radius: 0, color: Palette.rim.alpha(0.6 * CGFloat(alpha)))

  // 第 2 行：纯图标双排按钮 + 额度跑马灯 + 细线 + 动态跑马灯 + 右侧速发条（无「固定」按钮）
  let modeBtnR = CGRect(x: winR.minX + 14, y: row2R.midY - 12, width: 24, height: 24)
  fillRoundRect(ctx, modeBtnR, radius: 12, color: Palette.cardElevated.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, modeBtnR, radius: 12, color: Palette.rim.alpha(CGFloat(alpha)), lineWidth: 0.85)
  drawSymbol("square.grid.2x2", in: modeBtnR, color: Palette.textSecondary.alpha(CGFloat(alpha)))

  drawLiveQuotaMarqueeStrip(ctx, assets: assets, rect: CGRect(x: modeBtnR.maxX + 8, y: row2R.midY - 18, width: 390, height: 36), t: t, scale: 0.95, alpha: CGFloat(alpha))
  fillRoundRect(ctx, CGRect(x: modeBtnR.maxX + 406, y: row2R.midY - 9, width: 1, height: 18), radius: 0.5, color: Palette.rim.alpha(0.5 * CGFloat(alpha)))
  drawAgentTickerStrip(ctx, assets: assets, rect: CGRect(x: modeBtnR.maxX + 416, y: row2R.midY - 14, width: winR.width - 690, height: 28), t: t, fontSize: 12.5, scale: 1.0, alpha: CGFloat(alpha))

  let quickSendR = CGRect(x: winR.maxX - 242, y: row2R.midY - 13, width: 224, height: 26)
  fillRoundRect(ctx, quickSendR, radius: 13, color: Palette.inputBg.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, quickSendR, radius: 13, color: Palette.rim.alpha(0.8 * CGFloat(alpha)), lineWidth: 0.8)
  drawText("发给 Antigravity…", at: CGPoint(x: quickSendR.minX + 12, y: quickSendR.midY - 6.5), font: makeFont(size: 11), color: Palette.textMuted.alpha(CGFloat(alpha)))

  fillRoundRect(ctx, CGRect(x: winR.minX + 1, y: row2R.maxY + 4, width: winR.width - 2, height: 1), radius: 0, color: Palette.rim.alpha(CGFloat(alpha)))

  // 槽位几何：16.0-18.5 1栏+抽屉 -> 18.5-21.0 2栏 -> 21.0-24.0 3栏
  let p12 = easeInOutCubic((t - 18.3) / 0.75)
  let p23 = easeInOutCubic((t - 20.9) / 0.75)
  let activeCols = t < 18.5 ? 1 : (t < 21.1 ? 2 : 3)

  let innerLeft = winR.minX + 16
  let innerRight = winR.maxX - 16
  let slotTop = row2R.maxY + 14
  let bottomBarH: CGFloat = 42
  let bottomBarY = winR.maxY - 14 - bottomBarH
  let slotH = bottomBarY - 12 - slotTop
  let fullW = innerRight - innerLeft
  let drawerW: CGFloat = 250
  let gap: CGFloat = 12

  // 计算不同阶段下的 3 个槽位矩形，再插值
  let c1Rect0 = CGRect(x: innerLeft, y: slotTop, width: fullW - drawerW - gap, height: slotH)
  let drawerRect0 = CGRect(x: innerRight - drawerW, y: slotTop, width: drawerW, height: slotH)

  let col2W = (fullW - gap) * 0.5
  let c2Rect0 = CGRect(x: innerLeft, y: slotTop, width: col2W, height: slotH)
  let c2Rect1 = CGRect(x: innerLeft + col2W + gap, y: slotTop, width: col2W, height: slotH)

  let col3W = (fullW - gap * 2) / 3.0
  let c3Rect0 = CGRect(x: innerLeft, y: slotTop, width: col3W, height: slotH)
  let c3Rect1 = CGRect(x: innerLeft + col3W + gap, y: slotTop, width: col3W, height: slotH)
  let c3Rect2 = CGRect(x: innerLeft + (col3W + gap) * 2, y: slotTop, width: col3W, height: slotH)

  let r0 = lerpRect(lerpRect(c1Rect0, c2Rect0, p12), c3Rect0, p23)
  drawDemoWindowCard(ctx, app: assets.apps[0], rect: r0, highlighted: true, alpha: CGFloat(alpha))

  // 右侧中转篮（1 栏时显示，切 2 栏滑出淡出）
  if p12 < 0.99 {
    let dA = alpha * (1.0 - p12)
    let dr = drawerRect0.offsetBy(dx: CGFloat(p12 * 80), dy: 0)
    drawGlassPanel(ctx, dr, radius: 14, fill: Palette.cardBg.alpha(CGFloat(dA)), border: Palette.rim.alpha(CGFloat(dA)))
    drawText("中转篮 & 剪贴板", at: CGPoint(x: dr.minX + 16, y: dr.minY + 16), font: makeFont(size: 13.5, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(dA)))
    for i in 0..<3 {
      let itemR = CGRect(x: dr.minX + 14, y: dr.minY + 52 + CGFloat(i) * 76, width: dr.width - 28, height: 64)
      fillRoundRect(ctx, itemR, radius: 10, color: Palette.cardElevated.alpha(CGFloat(0.75 * dA)))
      strokeRoundRect(ctx, itemR, radius: 10, color: Palette.rim.alpha(CGFloat(0.7 * dA)), lineWidth: 0.75)
      let labels = ["API 接口草案摘要", "回归检查命令模板", "核心模块结构图"]
      drawText(labels[i], at: CGPoint(x: itemR.minX + 12, y: itemR.minY + 12), font: makeFont(size: 11.5, weight: .medium), color: Palette.textPrimary.alpha(CGFloat(dA)))
      drawText("点击一键投递到当前窗口", at: CGPoint(x: itemR.minX + 12, y: itemR.minY + 34), font: makeFont(size: 10), color: Palette.textSecondary.alpha(CGFloat(dA)))
    }
  }

  // 第 2 栏 Claude
  if p12 > 0.02 {
    let r1 = lerpRect(c2Rect1, c3Rect1, p23)
    drawDemoWindowCard(ctx, app: assets.apps[1], rect: r1, highlighted: false, alpha: CGFloat(alpha * smoothstep(0.02, 0.75, p12)))
  }
  // 第 3 栏 ChatGPT
  if p23 > 0.02 {
    drawDemoWindowCard(ctx, app: assets.apps[2], rect: c3Rect2, highlighted: false, alpha: CGFloat(alpha * smoothstep(0.02, 0.75, p23)))
  }

  // 过渡瞬间轻微磨砂形变脉冲（呼应 transitionVeilPanel）
  let pulse12 = sin(clamp01((t - 18.25) / 0.65) * .pi)
  let pulse23 = sin(clamp01((t - 20.85) / 0.65) * .pi)
  let pulse = max(pulse12, pulse23)
  if pulse > 0.02 {
    fillRoundRect(ctx, CGRect(x: innerLeft, y: slotTop, width: fullW, height: slotH), radius: 14, color: Palette.accent.alpha(CGFloat(0.06 * pulse * alpha)))
  }

  // 等宽标注徽章
  if t >= 19.0 && t < 20.85 {
    let a = alpha * smoothstep(19.0, 19.3, t) * smoothstep(20.85, 20.5, t)
    _ = drawPill(ctx, text: "943pt  |  943pt  ·  严格等宽零重叠", center: CGPoint(x: 960, y: slotTop + 26), font: makeFont(size: 12.5, weight: .semibold, mono: true), textColor: Palette.accent.alpha(CGFloat(a)), fill: Palette.panelBg.alpha(CGFloat(0.92 * a)), border: Palette.accent.alpha(CGFloat(0.65 * a)), padH: 16, height: 28)
  } else if t >= 21.6 {
    let a = alpha * smoothstep(21.6, 22.0, t)
    _ = drawPill(ctx, text: "625pt  |  625pt  |  625pt  ·  3 栏严格等宽零重叠", center: CGPoint(x: 960, y: slotTop + 26), font: makeFont(size: 12.5, weight: .semibold, mono: true), textColor: Palette.liveGreen.alpha(CGFloat(a)), fill: Palette.panelBg.alpha(CGFloat(0.92 * a)), border: Palette.liveGreen.alpha(CGFloat(0.60 * a)), padH: 16, height: 28)
  }

  // 底栏（40pt 样式）
  let visIdx: Set<Int> = activeCols == 1 ? [0] : (activeCols == 2 ? [0, 1] : [0, 1, 2])
  drawBottomControlBar(
    ctx,
    assets: assets,
    rect: CGRect(x: innerLeft, y: bottomBarY, width: fullW, height: bottomBarH),
    activeCols: activeCols,
    orderedIndices: [0, 1, 2, 3, 4, 5],
    activeAppIdx: 0,
    visibleIndices: visIdx,
    scale: 1.0,
    alpha: CGFloat(alpha)
  )
}

func renderScene5DetailsAndDrag(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("03 · 实时状态与自由操控", at: CGPoint(x: 190, y: 58), font: makeFont(size: 24, weight: .bold), color: Palette.accent.alpha(CGFloat(alpha)))
  drawText("双跑马灯统一 28 pt/s 匀速淡入淡出 · 底栏自由拖拽排序", at: CGPoint(x: 190, y: 94), font: makeFont(size: 20, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  // 上特写卡片：顶栏双跑马灯（1.6x 高清放大展示台）
  let topCardR = CGRect(x: 150, y: 175, width: 1620, height: 290)
  drawGlassPanel(ctx, topCardR, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.88 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.42 * alpha))
  drawText("顶栏特写 · 多 Agent 本地实时额度 & 动态跑马灯", at: CGPoint(x: topCardR.minX + 34, y: topCardR.minY + 26), font: makeFont(size: 20, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)))
  _ = drawPill(ctx, text: "无多余固定按钮 · 匀速淡入淡出", center: CGPoint(x: topCardR.maxX - 160, y: topCardR.minY + 38), font: makeFont(size: 12.5, weight: .semibold), textColor: Palette.liveGreen.alpha(CGFloat(alpha)), fill: Palette.liveGreen.alpha(CGFloat(0.14 * alpha)), border: Palette.liveGreen.alpha(CGFloat(0.42 * alpha)), padH: 14, height: 28)

  let headerZoomR = CGRect(x: topCardR.minX + 34, y: topCardR.minY + 92, width: topCardR.width - 68, height: 84)
  fillRoundRect(ctx, headerZoomR, radius: 16, color: Palette.panelBg.alpha(CGFloat(0.95 * alpha)))
  strokeRoundRect(ctx, headerZoomR, radius: 16, color: Palette.rim.alpha(CGFloat(alpha)), lineWidth: 1.0)

  let s1: CGFloat = 1.65
  let iconToggleR = CGRect(x: headerZoomR.minX + 20, y: headerZoomR.midY - 19, width: 38, height: 38)
  fillRoundRect(ctx, iconToggleR, radius: 19, color: Palette.cardElevated.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, iconToggleR, radius: 19, color: Palette.rimBright.alpha(CGFloat(alpha)), lineWidth: 1.0)
  drawSymbol("square.grid.2x2", in: iconToggleR, color: Palette.textSecondary.alpha(CGFloat(alpha)))

  let quotaZoomR = CGRect(x: iconToggleR.maxX + 14, y: headerZoomR.midY - 30, width: 650, height: 60)
  drawLiveQuotaMarqueeStrip(ctx, assets: assets, rect: quotaZoomR, t: t, scale: s1, alpha: CGFloat(alpha))
  fillRoundRect(ctx, CGRect(x: quotaZoomR.maxX + 12, y: headerZoomR.midY - 18, width: 1.2, height: 36), radius: 0.6, color: Palette.rim.alpha(CGFloat(0.7 * alpha)))

  let tickerZoomR = CGRect(x: quotaZoomR.maxX + 26, y: headerZoomR.midY - 22, width: headerZoomR.maxX - quotaZoomR.maxX - 46, height: 44)
  drawAgentTickerStrip(ctx, assets: assets, rect: tickerZoomR, t: t, fontSize: 13.5, scale: 1.45, alpha: CGFloat(alpha))

  drawText("左侧仅保留纯图标切换与多 Agent 实时额度/速度卡（不含 Magpie 杂项）· 右侧分色状态条与左侧严格同步 28 pt/s", at: CGPoint(x: topCardR.minX + 34, y: topCardR.maxY - 46), font: makeFont(size: 14.5), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  // 下特写卡片：40pt 扩大底栏 + 纯图标应用键 + 动画拖拽排序
  let botCardR = CGRect(x: 150, y: 505, width: 1620, height: 382)
  drawGlassPanel(ctx, botCardR, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.88 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.42 * alpha))
  drawText("底栏特写 · 纯图标 macOS 应用启动键 + 全量 App 自由拖拽排序", at: CGPoint(x: botCardR.minX + 34, y: botCardR.minY + 26), font: makeFont(size: 20, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)))

  let zoomBarR = CGRect(x: botCardR.minX + 34, y: botCardR.minY + 128, width: botCardR.width - 68, height: 68)
  let s2: CGFloat = 1.68

  // 拖拽动画时序：25.8s 指针抓起 ChatGPT(index 3) 拖到 index 0，28.4s 松手落位
  let dragStart = 25.8
  let dragEnd = 28.4
  let isDragging = t >= dragStart && t < dragEnd
  let dropped = t >= dragEnd
  let ordered: [Int] = dropped ? [2, 0, 1, 3, 4, 5] : [0, 1, 2, 3, 4, 5]
  var dragState: (dragIdx: Int, ghostX: CGFloat, insertX: CGFloat)? = nil
  if isDragging {
    let p = easeInOutCubic((t - dragStart) / (dragEnd - dragStart))
    let fromX = (3.5 / 6.0)
    let toX = (0.45 / 6.0)
    let gx = lerp(fromX, toX, p)
    let ins = p > 0.35 ? 0.015 : (p > 0.15 ? 1.0 / 6.0 : 2.0 / 6.0)
    dragState = (dragIdx: 2, ghostX: CGFloat(gx), insertX: CGFloat(ins))
  }

  drawBottomControlBar(
    ctx,
    assets: assets,
    rect: zoomBarR,
    activeCols: 3,
    orderedIndices: ordered,
    activeAppIdx: dropped ? 2 : 0,
    visibleIndices: [0, 1, 2],
    dragState: dragState,
    scale: s2,
    alpha: CGFloat(alpha)
  )

  // 左下角纯图标注释标线
  let appsCenterX = zoomBarR.minX + 12 * s2 + 15 * s2
  fillRoundRect(ctx, CGRect(x: appsCenterX - 0.8, y: zoomBarR.minY - 26, width: 1.6, height: 22), radius: 0.8, color: Palette.accent.alpha(CGFloat(alpha)))
  drawText("Apps 启动键（纯图标）", at: CGPoint(x: appsCenterX - 6, y: zoomBarR.minY - 50), font: makeFont(size: 13, weight: .semibold), color: Palette.accent.alpha(CGFloat(alpha)))

  // 动画指针
  if t >= 25.2 && t < 29.4 {
    let curA = alpha * smoothstep(25.2, 25.6, t) * smoothstep(29.4, 29.0, t)
    // 估算轨道左边缘与宽度
    let trackStartApprox = zoomBarR.minX + 345
    let trackWApprox = zoomBarR.width - 790
    let p = isDragging ? easeInOutCubic((t - dragStart) / (dragEnd - dragStart)) : (dropped ? 1.0 : 0.0)
    let cx = trackStartApprox + CGFloat(lerp(3.5 / 6.0, 0.45 / 6.0, p)) * trackWApprox
    let cy = zoomBarR.midY + (isDragging ? 6 : 14)
    drawCursorArrow(ctx, at: CGPoint(x: cx, y: cy), scale: 1.3, alpha: CGFloat(curA))
  }

  drawText(
    dropped ? "✓ ChatGPT 已一键拖拽置顶到第 1 位，无需打开额外菜单" : "支持点击聚焦、同心胶囊悬停反馈，拖动任意 App 图标即时重排舞台顺序",
    at: CGPoint(x: botCardR.minX + 34, y: botCardR.maxY - 54),
    font: makeFont(size: 15, weight: dropped ? .semibold : .regular),
    color: (dropped ? Palette.liveGreen : Palette.textSecondary).alpha(CGFloat(alpha))
  )
}

func drawRotatingShimmerCapsule(
  _ ctx: CGContext,
  rect: CGRect,
  phase: Double,
  lineWidth: CGFloat = 2.6,
  alpha: CGFloat = 1.0,
  colorSpace: CGColorSpace
) {
  guard alpha > 0.005, rect.width > 4, rect.height > 4 else { return }
  let r = rect.height * 0.5
  let outerPath = roundedRectPath(rect, radius: r)
  let innerRect = rect.insetBy(dx: lineWidth, dy: lineWidth)
  let innerPath = roundedRectPath(innerRect, radius: max(1, innerRect.height * 0.5))

  // 外圈柔光光晕
  ctx.saveGState()
  ctx.addPath(outerPath)
  ctx.setStrokeColor(Palette.ribbonPin.alpha(0.26 * alpha).cgColor)
  ctx.setLineWidth(lineWidth + 3.0)
  ctx.strokePath()
  ctx.restoreGState()

  // 胶囊环裁切 + 随时间旋转的渐变流光
  ctx.saveGState()
  ctx.addPath(outerPath)
  ctx.addPath(innerPath)
  ctx.clip(using: .evenOdd)

  let colors = [
    Palette.ribbonPin.alpha(0.24 * alpha).cgColor,
    Palette.ribbonPin.alpha(0.60 * alpha).cgColor,
    Palette.ribbonPin.alpha(0.92 * alpha).cgColor,
    Palette.shimmerPeak.alpha(alpha).cgColor,
    Palette.ribbonPin.alpha(0.92 * alpha).cgColor,
    Palette.ribbonPin.alpha(0.28 * alpha).cgColor,
  ] as CFArray
  let locs: [CGFloat] = [0.0, 0.24, 0.40, 0.50, 0.60, 1.0]
  if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locs) {
    let radius = hypot(rect.width, rect.height) * 0.55
    let dx = CGFloat(cos(phase)) * radius
    let dy = CGFloat(sin(phase)) * radius
    let center = CGPoint(x: rect.midX, y: rect.midY)
    ctx.drawLinearGradient(
      grad,
      start: CGPoint(x: center.x - dx, y: center.y - dy),
      end: CGPoint(x: center.x + dx, y: center.y + dy),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
  }
  ctx.restoreGState()
}

func renderScene6DoubleClickPin(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("04 · 单击选中、双击置顶与冷暖双色光标", at: CGPoint(x: 190, y: 58), font: makeFont(size: 24, weight: .bold), color: Palette.ribbonPin.alpha(CGFloat(alpha)))
  drawText("单击冰蓝光标即时选中 · 双击琥珀暖金 GPU 流光置顶排第 1 位（再双击取消）", at: CGPoint(x: 190, y: 94), font: makeFont(size: 20, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  // 上特写卡片：底栏双击置顶动画
  let topCardR = CGRect(x: 150, y: 162, width: 1620, height: 326)
  drawGlassPanel(ctx, topCardR, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.90 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.42 * alpha))
  drawText("40pt 底栏 App 轨道交互特写", at: CGPoint(x: topCardR.minX + 34, y: topCardR.minY + 26), font: makeFont(size: 20, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)))

  let pinnedPhase = t >= 34.8
  let badgeText = pinnedPhase ? "✓ 已置顶 Claude 到第 1 位（GPU 流光 · 再双击取消）" : "单击 Antigravity · 冰蓝光标即时选中"
  let badgeColor = pinnedPhase ? Palette.ribbonPin : Palette.ribbonSelect
  _ = drawPill(ctx, text: badgeText, center: CGPoint(x: topCardR.maxX - 248, y: topCardR.minY + 38), font: makeFont(size: 13, weight: .semibold), textColor: badgeColor.alpha(CGFloat(alpha)), fill: badgeColor.alpha(CGFloat(0.16 * alpha)), border: badgeColor.alpha(CGFloat(0.58 * alpha)), padH: 16, height: 30)

  // 放大底栏轨道
  let railR = CGRect(x: topCardR.minX + 34, y: topCardR.minY + 114, width: topCardR.width - 68, height: 74)
  drawGlassPanel(ctx, railR, radius: 37, fill: Palette.panelBg.alpha(CGFloat(0.96 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.30 * alpha))

  let colBoxR = CGRect(x: railR.minX + 22, y: railR.midY - 21, width: 174, height: 42)
  fillRoundRect(ctx, colBoxR, radius: 21, color: Palette.inputBg.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, colBoxR, radius: 21, color: Palette.rim.alpha(CGFloat(alpha)), lineWidth: 1.0)
  for cols in 1...3 {
    let br = CGRect(x: colBoxR.minX + 4 + CGFloat(cols - 1) * 56, y: colBoxR.minY + 4, width: 54, height: 34)
    let act = (cols == 2)
    if act { fillRoundRect(ctx, br, radius: 17, color: Palette.accent.alpha(CGFloat(alpha))) }
    drawText("\(cols)栏", at: CGPoint(x: br.midX, y: br.midY - 8), font: makeFont(size: 13.5, weight: act ? .semibold : .medium), color: (act ? RGBA(0.08, 0.08, 0.10) : Palette.textSecondary).alpha(CGFloat(alpha)), alignment: .center)
  }

  let trackR = CGRect(x: colBoxR.maxX + 26, y: railR.minY + 11, width: railR.maxX - colBoxR.maxX - 54, height: 52)
  fillRoundRect(ctx, trackR, radius: 26, color: Palette.inputBg.alpha(CGFloat(0.82 * alpha)))
  strokeRoundRect(ctx, trackR, radius: 26, color: Palette.rim.alpha(CGFloat(0.75 * alpha)), lineWidth: 1.0)

  let swapP = t >= 34.7 ? easeInOutCubic((t - 34.7) / 0.95) : 0.0
  let slotW = (trackR.width - 28) / 6.0
  let slotX: (Int) -> CGFloat = { idx in trackR.minX + 10 + CGFloat(idx) * slotW }
  let agX = lerpCG(slotX(0), slotX(1), swapP)
  let clX = lerpCG(slotX(1), slotX(0), swapP)

  let caps: [(idx: Int, x: CGFloat, name: String, isPinned: Bool, isSelected: Bool)] = [
    (0, agX, "Antigravity", false, true),
    (1, clX, "Claude", pinnedPhase, pinnedPhase),
    (2, slotX(2), "ChatGPT", false, false),
    (3, slotX(3), "微信", false, false),
    (4, slotX(4), "备忘录", false, false),
    (5, slotX(5), "终端", false, false),
  ]

  for c in caps.sorted(by: { (!$0.isPinned && $1.isPinned) }) {
    let cr = CGRect(x: c.x + 4, y: trackR.minY + 6, width: slotW - 10, height: trackR.height - 12)
    if c.isPinned {
      fillRoundRect(ctx, cr, radius: cr.height * 0.5, color: Palette.ribbonPin.alpha(CGFloat(0.28 * alpha)))
      let shimmerPhase = (t - 34.8) * 1.35
      drawRotatingShimmerCapsule(ctx, rect: cr, phase: shimmerPhase, lineWidth: 2.8, alpha: CGFloat(alpha), colorSpace: assets.colorSpace)
      drawSymbol("pin.fill", in: CGRect(x: cr.minX + 12, y: cr.midY - 7.5, width: 14, height: 15), color: Palette.ribbonPin.alpha(CGFloat(alpha)))
      drawImage(assets.apps[c.idx].icon, in: CGRect(x: cr.minX + 31, y: cr.midY - 12, width: 24, height: 24), cornerRadius: 6, ctx: ctx, alpha: CGFloat(alpha))
      drawText(c.name, at: CGPoint(x: cr.minX + 61, y: cr.midY - 8.5), font: makeFont(size: 14.5, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)), maxWidth: cr.width - 78)
      fillRoundRect(ctx, CGRect(x: cr.maxX - 15, y: cr.midY - 3, width: 6, height: 6), radius: 3, color: Palette.ribbonPin.alpha(CGFloat(alpha)))
    } else if c.isSelected {
      fillRoundRect(ctx, cr, radius: cr.height * 0.5, color: Palette.ribbonSelect.alpha(CGFloat(0.22 * alpha)))
      strokeRoundRect(ctx, cr, radius: cr.height * 0.5, color: Palette.ribbonSelect.alpha(CGFloat(0.92 * alpha)), lineWidth: 1.8)
      drawImage(assets.apps[c.idx].icon, in: CGRect(x: cr.minX + 12, y: cr.midY - 12, width: 24, height: 24), cornerRadius: 6, ctx: ctx, alpha: CGFloat(alpha))
      drawText(c.name, at: CGPoint(x: cr.minX + 42, y: cr.midY - 8.5), font: makeFont(size: 14.5, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)), maxWidth: cr.width - 60)
      fillRoundRect(ctx, CGRect(x: cr.maxX - 15, y: cr.midY - 3, width: 6, height: 6), radius: 3, color: Palette.ribbonSelect.alpha(CGFloat(alpha)))
    } else {
      drawImage(assets.apps[c.idx].icon, in: CGRect(x: cr.minX + 12, y: cr.midY - 12, width: 24, height: 24), cornerRadius: 6, ctx: ctx, alpha: CGFloat(0.92 * alpha))
      drawText(c.name, at: CGPoint(x: cr.minX + 42, y: cr.midY - 8.5), font: makeFont(size: 14, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)), maxWidth: cr.width - 48)
    }
  }

  if swapP > 0.25 {
    let divA = CGFloat(alpha * smoothstep(0.25, 0.85, swapP))
    fillRoundRect(ctx, CGRect(x: slotX(1) - 1, y: trackR.minY + 10, width: 3, height: trackR.height - 20), radius: 1.5, color: Palette.ribbonPin.alpha(0.92 * divA))
  }

  if t >= 31.3 && t < 35.6 {
    let curA = alpha * smoothstep(31.3, 31.7, t) * smoothstep(35.6, 35.2, t)
    let moveP = t >= 33.2 ? easeInOutCubic((t - 33.2) / 0.85) : 0.0
    let cx = lerpCG(slotX(0) + slotW * 0.5, slotX(1) + slotW * 0.5, moveP)
    let cy = trackR.midY + 6
    if t >= 32.15 && t < 32.85 {
      let rp = (t - 32.15) / 0.70
      let r = 10 + CGFloat(rp) * 34
      strokeRoundRect(ctx, CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2), radius: r, color: Palette.ribbonSelect.alpha(CGFloat((1 - rp) * 0.9 * alpha)), lineWidth: 2.2)
    }
    for hit in [34.25, 34.50] where t >= hit && t < hit + 0.65 {
      let rp = (t - hit) / 0.65
      let r = 10 + CGFloat(rp) * 38
      strokeRoundRect(ctx, CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2), radius: r, color: Palette.ribbonPin.alpha(CGFloat((1 - rp) * 0.95 * alpha)), lineWidth: 2.6)
    }
    drawCursorArrow(ctx, at: CGPoint(x: cx, y: cy), scale: 1.35, alpha: CGFloat(curA))
  }

  _ = drawPill(ctx, text: "暖金 GPU 流光 = 置顶锁定（常驻左侧第 1 位）", center: CGPoint(x: topCardR.minX + 260, y: topCardR.maxY - 46), font: makeFont(size: 13.5, weight: .semibold), textColor: Palette.ribbonPin.alpha(CGFloat(alpha)), fill: Palette.ribbonPin.alpha(CGFloat(0.14 * alpha)), border: Palette.ribbonPin.alpha(CGFloat(0.45 * alpha)), padH: 16, height: 32)
  _ = drawPill(ctx, text: "冷调冰蓝 = 正常选中（随右侧滚动）", center: CGPoint(x: topCardR.maxX - 245, y: topCardR.maxY - 46), font: makeFont(size: 13.5, weight: .semibold), textColor: Palette.ribbonSelect.alpha(CGFloat(alpha)), fill: Palette.ribbonSelect.alpha(CGFloat(0.14 * alpha)), border: Palette.ribbonSelect.alpha(CGFloat(0.45 * alpha)), padH: 16, height: 32)

  // 下半部分：2 栏舞台实效演示
  let stageBox = CGRect(x: 150, y: 518, width: 1620, height: 392)
  drawGlassPanel(ctx, stageBox, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.84 * alpha)), border: Palette.rim.alpha(CGFloat(alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.36 * alpha))
  drawText("2 栏舞台实效：左侧常驻锁死，右侧自由滚切不移走", at: CGPoint(x: stageBox.minX + 34, y: stageBox.minY + 22), font: makeFont(size: 18, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)))

  let leftWinR = CGRect(x: stageBox.minX + 34, y: stageBox.minY + 64, width: 760, height: 300)
  let rightWinR = CGRect(x: leftWinR.maxX + 32, y: stageBox.minY + 64, width: 760, height: 300)

  let leftIdx = pinnedPhase ? 1 : 0
  drawDemoWindowCard(ctx, app: assets.apps[leftIdx], rect: leftWinR, highlighted: false, alpha: CGFloat(alpha), compact: true)
  strokeRoundRect(ctx, leftWinR, radius: 14, color: (pinnedPhase ? Palette.ribbonPin : Palette.ribbonSelect).alpha(CGFloat(0.85 * alpha)), lineWidth: 2.0)
  _ = drawPill(ctx, text: pinnedPhase ? "已置顶锁定 · 滑动不移走" : "当前焦点", center: CGPoint(x: leftWinR.maxX - 125, y: leftWinR.maxY - 24), font: makeFont(size: 12, weight: .semibold), textColor: (pinnedPhase ? Palette.ribbonPin : Palette.ribbonSelect).alpha(CGFloat(alpha)), fill: Palette.panelBg.alpha(CGFloat(0.92 * alpha)), border: (pinnedPhase ? Palette.ribbonPin : Palette.ribbonSelect).alpha(CGFloat(0.55 * alpha)), padH: 14, height: 26)

  let scrollStep = t < 35.8 ? 0.0 : (t - 35.8) / 1.55
  let rIdx = scrollStep < 1.0 ? (pinnedPhase ? 0 : 1) : (scrollStep < 2.0 ? 2 : 3)
  drawDemoWindowCard(ctx, app: assets.apps[rIdx], rect: rightWinR, highlighted: false, alpha: CGFloat(alpha), compact: true)
  strokeRoundRect(ctx, rightWinR, radius: 14, color: Palette.ribbonSelect.alpha(CGFloat(0.75 * alpha)), lineWidth: 1.6)
  _ = drawPill(ctx, text: "右侧滚动区 · \(assets.apps[rIdx].name)", center: CGPoint(x: rightWinR.maxX - 115, y: rightWinR.maxY - 24), font: makeFont(size: 12, weight: .semibold), textColor: Palette.ribbonSelect.alpha(CGFloat(alpha)), fill: Palette.panelBg.alpha(CGFloat(0.92 * alpha)), border: Palette.ribbonSelect.alpha(CGFloat(0.55 * alpha)), padH: 14, height: 26)
}

func renderScene7DockTakeover(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("05 · 程序坞接管（方案 A · 只读同步零副作用）", at: CGPoint(x: 190, y: 58), font: makeFont(size: 24, weight: .bold), color: Palette.accent.alpha(CGFloat(alpha)))
  drawText("底栏左侧挂载系统 Dock 应用抽屉与未开常用纯图标，开窗后自动让位不重复", at: CGPoint(x: 190, y: 94), font: makeFont(size: 20, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  let popProgress = t >= 40.1 ? easeOutCubic((t - 40.1) / 0.55) : 0.0
  let launchedTerminal = t >= 43.2
  let launchShift = launchedTerminal ? easeInOutCubic((t - 43.2) / 0.45) : 0.0

  if popProgress > 0.02 {
    let popA = CGFloat(alpha * popProgress)
    let popScale = lerpCG(0.92, 1.0, popProgress)
    let basePop = CGRect(x: 150, y: 170, width: 720, height: 530)
    let popR = CGRect(
      x: basePop.minX,
      y: basePop.maxY - basePop.height * popScale,
      width: basePop.width * popScale,
      height: basePop.height * popScale
    )
    drawGlassPanel(ctx, popR, radius: 22, fill: Palette.panelBg.alpha(0.96 * popA), border: Palette.rimBright.alpha(0.9 * popA), borderWidth: 1.2, shadowAlpha: 0.48 * popA)

    drawSymbol("dock.rectangle", in: CGRect(x: popR.minX + 28, y: popR.minY + 26, width: 22, height: 20), color: Palette.accent.alpha(popA))
    drawText("程序坞（10）", at: CGPoint(x: popR.minX + 58, y: popR.minY + 23), font: makeFont(size: 19, weight: .semibold), color: Palette.textPrimary.alpha(popA))
    _ = drawPill(ctx, text: "↻ 同步", center: CGPoint(x: popR.maxX - 58, y: popR.minY + 35), font: makeFont(size: 13, weight: .medium), textColor: Palette.textSecondary.alpha(popA), fill: Palette.inputBg.alpha(popA), border: Palette.rim.alpha(popA), padH: 14, height: 28)

    let tipR = CGRect(x: popR.minX + 28, y: popR.minY + 68, width: popR.width - 56, height: 40)
    fillRoundRect(ctx, tipR, radius: 10, color: Palette.urgentAmber.alpha(0.13 * popA))
    strokeRoundRect(ctx, tipR, radius: 10, color: Palette.urgentAmber.alpha(0.38 * popA), lineWidth: 0.9)
    fillRoundRect(ctx, CGRect(x: tipR.minX + 14, y: tipR.midY - 4, width: 8, height: 8), radius: 4, color: Palette.urgentAmber.alpha(popA))
    drawText("开启系统「自动隐藏程序坞」释放底部空间", at: CGPoint(x: tipR.minX + 30, y: tipR.midY - 8.5), font: makeFont(size: 13.5), color: Palette.textSecondary.alpha(popA))
    _ = drawPill(ctx, text: "去系统设置", center: CGPoint(x: tipR.maxX - 60, y: tipR.midY), font: makeFont(size: 12, weight: .semibold), textColor: Palette.accent.alpha(popA), fill: Palette.accent.alpha(0.18 * popA), border: Palette.accent.alpha(0.5 * popA), padH: 12, height: 26)

    let gridApps: [(String, String, RGBA, Bool)] = [
      ("Safari", "safari.fill", Palette.ribbonSelect, true),
      ("Finder", "face.smiling.fill", Palette.appAG, true),
      ("Notes", "note.text", Palette.appNotes, true),
      ("Terminal", "terminal.fill", Palette.appTerminal, launchedTerminal),
      ("Mail", "envelope.fill", Palette.ribbonSelect, false),
      ("Photos", "photo.on.rectangle", Palette.appClaude, false),
      ("Calendar", "calendar", Palette.alertRed, false),
      ("Music", "music.note", Palette.appClaude, false),
      ("Preview", "doc.text.magnifyingglass", Palette.appAG, false),
      ("Settings", "gearshape.fill", Palette.textSecondary, false),
    ]
    let cellW = (popR.width - 56 - 40) / 5.0
    let cellH: CGFloat = 172
    for (idx, item) in gridApps.enumerated() {
      let col = CGFloat(idx % 5)
      let row = CGFloat(idx / 5)
      let cr = CGRect(x: popR.minX + 28 + col * (cellW + 10), y: popR.minY + 126 + row * (cellH + 14), width: cellW, height: cellH)
      let isTarget = (idx == 3 && launchedTerminal)
      fillRoundRect(ctx, cr, radius: 14, color: (isTarget ? Palette.liveGreen.alpha(0.14 * popA) : Palette.inputBg.alpha(0.66 * popA)))
      strokeRoundRect(ctx, cr, radius: 14, color: (isTarget ? Palette.liveGreen : Palette.rim).alpha(0.7 * popA), lineWidth: isTarget ? 1.5 : 0.8)

      let badgeR = CGRect(x: cr.midX - 28, y: cr.minY + 24, width: 56, height: 56)
      fillRoundRect(ctx, badgeR, radius: 14, color: item.2.alpha(0.24 * popA))
      strokeRoundRect(ctx, badgeR, radius: 14, color: item.2.alpha(0.65 * popA), lineWidth: 1.0)
      drawSymbol(item.1, in: badgeR.insetBy(dx: 12, dy: 12), color: item.2.alpha(popA))

      drawText(item.0, at: CGPoint(x: cr.midX, y: badgeR.maxY + 14), font: makeFont(size: 13.5, weight: .medium), color: Palette.textPrimary.alpha(popA), alignment: .center, maxWidth: cellW - 8)
      if item.3 {
        fillRoundRect(ctx, CGRect(x: cr.midX - 3.5, y: cr.maxY - 20, width: 7, height: 7), radius: 3.5, color: Palette.liveGreen.alpha(popA))
      }
    }
  }

  let rightCard = CGRect(x: 910, y: 170, width: 860, height: 530)
  drawGlassPanel(ctx, rightCard, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.88 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.8 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.38 * alpha))
  drawText("为什么采用「方案 A」只读接管？", at: CGPoint(x: rightCard.minX + 34, y: rightCard.minY + 30), font: makeFont(size: 22, weight: .bold), color: Palette.textPrimary.alpha(CGFloat(alpha)))

  let cards: [(String, String, String, String, RGBA)] = [
    ("doc.text.magnifyingglass", "只读读取 ~/Library/Preferences/com.apple.dock.plist", "自动导入系统 Dock 常用应用并过滤 MacStage 与重复项", "全程只读解析，绝不改动任何系统偏好文件", Palette.accent),
    ("shield.checkered", "绝不强杀或修改系统 Dock（退出零副作用）", "保留系统 ⌘Tab、调度中心与桌面空间稳定性", "设置页可一键跳转开启系统「自动隐藏程序坞」", Palette.liveGreen),
    ("sparkles", "未开常用纯图标 · 开窗后自动让位", "默认展示 4 个未开窗常用 App（可设 仅弹出 / 4 / 6 / 8 个）", "一旦启动开窗立即融入运行轨道，底栏绝不重复占位", Palette.ribbonSelect),
  ]
  for (i, c) in cards.enumerated() {
    let cr = CGRect(x: rightCard.minX + 34, y: rightCard.minY + 92 + CGFloat(i) * 134, width: rightCard.width - 68, height: 114)
    fillRoundRect(ctx, cr, radius: 14, color: Palette.inputBg.alpha(CGFloat(0.86 * alpha)))
    strokeRoundRect(ctx, cr, radius: 14, color: c.4.alpha(CGFloat(0.38 * alpha)), lineWidth: 1.0)
    let ir = CGRect(x: cr.minX + 20, y: cr.midY - 22, width: 44, height: 44)
    fillRoundRect(ctx, ir, radius: 12, color: c.4.alpha(CGFloat(0.18 * alpha)))
    drawSymbol(c.0, in: ir.insetBy(dx: 10, dy: 10), color: c.4.alpha(CGFloat(alpha)))
    drawText(c.1, at: CGPoint(x: ir.maxX + 18, y: cr.minY + 16), font: makeFont(size: 16.5, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)), maxWidth: cr.width - 104)
    drawText(c.2, at: CGPoint(x: ir.maxX + 18, y: cr.minY + 46), font: makeFont(size: 13.5), color: Palette.textSecondary.alpha(CGFloat(alpha)), maxWidth: cr.width - 104)
    drawText(c.3, at: CGPoint(x: ir.maxX + 18, y: cr.minY + 70), font: makeFont(size: 13.5), color: Palette.textSecondary.alpha(CGFloat(alpha)), maxWidth: cr.width - 104)
  }

  let botBar = CGRect(x: 150, y: 760, width: 1620, height: 68)
  drawGlassPanel(ctx, botBar, radius: 34, fill: Palette.panelBg.alpha(CGFloat(0.95 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.1)

  let appsR = CGRect(x: botBar.minX + 18, y: botBar.midY - 21, width: 42, height: 42)
  drawImage(assets.appsLauncherIcon, in: appsR, cornerRadius: 10, ctx: ctx, alpha: CGFloat(alpha))
  let dockR = CGRect(x: appsR.maxX + 12, y: botBar.midY - 21, width: 42, height: 42)
  fillRoundRect(ctx, dockR, radius: 11, color: Palette.cardElevated.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, dockR, radius: 11, color: Palette.accent.alpha(CGFloat(0.9 * alpha)), lineWidth: 1.4)
  drawSymbol("dock.rectangle", in: dockR.insetBy(dx: 9, dy: 10), color: Palette.accent.alpha(CGFloat(alpha)))

  let quickSymbols: [(String, RGBA, Bool)] = [
    ("terminal.fill", Palette.appTerminal, true),
    ("envelope.fill", Palette.ribbonSelect, false),
    ("calendar", Palette.alertRed, false),
    ("music.note", Palette.appClaude, false),
  ]
  var qx = dockR.maxX + 14
  for item in quickSymbols {
    let keepScale: CGFloat = item.2 ? CGFloat(1.0 - launchShift) : 1.0
    if keepScale > 0.05 {
      let sz = 34 * keepScale
      let qr = CGRect(x: qx, y: botBar.midY - sz * 0.5, width: sz, height: sz)
      fillRoundRect(ctx, qr, radius: 9 * keepScale, color: item.1.alpha(CGFloat(0.24 * alpha) * keepScale))
      strokeRoundRect(ctx, qr, radius: 9 * keepScale, color: item.1.alpha(CGFloat(0.65 * alpha) * keepScale), lineWidth: 1.0)
      drawSymbol(item.0, in: qr.insetBy(dx: 7 * keepScale, dy: 7 * keepScale), color: item.1.alpha(CGFloat(alpha) * keepScale))
      qx += (sz + 10 * keepScale)
    }
  }

  fillRoundRect(ctx, CGRect(x: qx + 4, y: botBar.midY - 16, width: 1.2, height: 32), radius: 0.6, color: Palette.rim.alpha(CGFloat(alpha)))
  drawText(
    launchedTerminal ? "✓ Terminal 已开启，自动融入运行轨道、快捷位自动让位" : "运行中窗口轨道（单击冰蓝选中 · 双击暖金流光置顶）",
    at: CGPoint(x: qx + 24, y: botBar.midY - 9),
    font: makeFont(size: 14.5, weight: launchedTerminal ? .semibold : .regular),
    color: (launchedTerminal ? Palette.liveGreen : Palette.textSecondary).alpha(CGFloat(alpha))
  )

  if t >= 39.4 && t < 40.8 {
    let curA = alpha * smoothstep(39.4, 39.7, t) * smoothstep(40.8, 40.4, t)
    drawCursorArrow(ctx, at: CGPoint(x: dockR.midX, y: dockR.midY + 6), scale: 1.35, alpha: CGFloat(curA))
  }
}

func renderScene8PopupSafeZone(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("06 · 看图弹窗上下栏智能避让与背景细节", at: CGPoint(x: 190, y: 58), font: makeFont(size: 24, weight: .bold), color: Palette.liveGreen.alpha(CGFloat(alpha)))
  drawText("先缩尺寸再移位 · 图片撑大二次收敛 · QuickLook 自动降级栏级避让", at: CGPoint(x: 190, y: 94), font: makeFont(size: 20, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  let leftCard = CGRect(x: 150, y: 162, width: 920, height: 742)
  drawGlassPanel(ctx, leftCard, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.90 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.40 * alpha))
  drawText("图片 / 看图子弹窗安全区收敛演示", at: CGPoint(x: leftCard.minX + 32, y: leftCard.minY + 24), font: makeFont(size: 19, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)))

  let simR = CGRect(x: leftCard.minX + 32, y: leftCard.minY + 70, width: leftCard.width - 64, height: 590)
  fillRoundRect(ctx, simR, radius: 16, color: RGBA(0.03, 0.036, 0.055, CGFloat(0.96 * alpha)))
  strokeRoundRect(ctx, simR, radius: 16, color: Palette.rim.alpha(CGFloat(alpha)), lineWidth: 1.0)

  let simTop = CGRect(x: simR.minX + 18, y: simR.minY + 18, width: simR.width - 36, height: 74)
  fillRoundRect(ctx, simTop, radius: 14, color: Palette.cardElevated.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, simTop, radius: 14, color: Palette.rim.alpha(CGFloat(alpha)), lineWidth: 1.0)
  drawText("L3 浮动顶栏（topPanel）", at: CGPoint(x: simTop.midX, y: simTop.midY - 9), font: makeFont(size: 15, weight: .semibold), color: Palette.textSecondary.alpha(CGFloat(alpha)), alignment: .center)

  let simBot = CGRect(x: simR.minX + 18, y: simR.maxY - 70, width: simR.width - 36, height: 52)
  fillRoundRect(ctx, simBot, radius: 26, color: Palette.cardElevated.alpha(CGFloat(alpha)))
  strokeRoundRect(ctx, simBot, radius: 26, color: Palette.rim.alpha(CGFloat(alpha)), lineWidth: 1.0)
  drawText("L3 浮动底栏（ribbonScrollPanel）", at: CGPoint(x: simBot.midX, y: simBot.midY - 9), font: makeFont(size: 15, weight: .semibold), color: Palette.textSecondary.alpha(CGFloat(alpha)), alignment: .center)

  let safeZone = CGRect(x: simR.minX + 18, y: simTop.maxY + 8, width: simR.width - 36, height: simBot.minY - simTop.maxY - 16)
  fillRoundRect(ctx, CGRect(x: safeZone.minX, y: safeZone.minY, width: safeZone.width * 0.49, height: safeZone.height), radius: 12, color: RGBA(1, 1, 1, CGFloat(0.03 * alpha)))
  fillRoundRect(ctx, CGRect(x: safeZone.maxX - safeZone.width * 0.49, y: safeZone.minY, width: safeZone.width * 0.49, height: safeZone.height), radius: 12, color: RGBA(1, 1, 1, CGFloat(0.03 * alpha)))

  let clampP = t >= 47.8 ? easeInOutCubic((t - 47.8) / 0.95) : 0.0
  let pulse2 = (t >= 49.6 && t < 50.8) ? sin(((t - 49.6) / 1.2) * .pi) : 0.0
  let overflowRect = CGRect(x: simR.midX - 240, y: simTop.minY + 12, width: 480, height: simBot.maxY - simTop.minY - 24)
  let safeWinRect = CGRect(x: simR.midX - 230, y: safeZone.minY + 10, width: 460, height: safeZone.height - 20)
  var curPop = lerpRect(overflowRect, safeWinRect, clampP)
  if pulse2 > 0.01 {
    curPop.origin.y -= CGFloat(14 * pulse2)
    curPop.size.height += CGFloat(24 * pulse2)
  }

  strokeRoundRect(ctx, safeZone, radius: 12, color: Palette.liveGreen.alpha(CGFloat(0.45 * alpha)), lineWidth: 1.5)

  let isSafe = clampP > 0.92 && pulse2 < 0.25
  fillRoundRect(ctx, curPop, radius: 14, color: RGBA(0.08, 0.11, 0.16, CGFloat(0.96 * alpha)))
  strokeRoundRect(ctx, curPop, radius: 14, color: (isSafe ? Palette.liveGreen : Palette.alertRed).alpha(CGFloat(alpha)), lineWidth: 2.2)
  fillRoundRect(ctx, CGRect(x: curPop.minX, y: curPop.minY, width: curPop.width, height: 36), radius: 12, color: RGBA(0.14, 0.17, 0.22, CGFloat(alpha)))
  drawTrafficLights(ctx, origin: CGPoint(x: curPop.minX + 16, y: curPop.minY + 13), dotSize: 10, spacing: 6, alpha: CGFloat(alpha))
  drawText("图片与视频预览", at: CGPoint(x: curPop.minX + 76, y: curPop.minY + 10), font: makeFont(size: 13.5, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)))
  let bodyR = CGRect(x: curPop.minX + 22, y: curPop.minY + 48, width: curPop.width - 44, height: max(80, curPop.height - 96))
  fillRoundRect(ctx, bodyR, radius: 10, color: Palette.ribbonSelect.alpha(CGFloat(0.14 * alpha)))
  drawSymbol("photo.artframe", in: CGRect(x: bodyR.midX - 36, y: bodyR.midY - 32, width: 72, height: 64), color: Palette.ribbonSelect.alpha(CGFloat(alpha)))
  _ = drawPill(ctx, text: "安全区：顶栏下沿 +2pt ~ 底栏上沿 -2pt", center: CGPoint(x: curPop.midX, y: curPop.maxY - 24), font: makeFont(size: 12, weight: .semibold), textColor: (isSafe ? Palette.liveGreen : Palette.alertRed).alpha(CGFloat(alpha)), fill: Palette.panelBg.alpha(CGFloat(0.95 * alpha)), border: (isSafe ? Palette.liveGreen : Palette.alertRed).alpha(CGFloat(0.6 * alpha)), padH: 14, height: 26)

  _ = drawPill(
    ctx,
    text: isSafe ? "✓ 已自动收敛至安全区，关闭键与工具栏完整露出" : "修复前：弹窗上下溢出并被顶栏/底栏遮挡",
    center: CGPoint(x: leftCard.midX, y: leftCard.maxY - 32),
    font: makeFont(size: 14, weight: .semibold),
    textColor: (isSafe ? Palette.liveGreen : Palette.alertRed).alpha(CGFloat(alpha)),
    fill: (isSafe ? Palette.liveGreen : Palette.alertRed).alpha(CGFloat(0.14 * alpha)),
    border: (isSafe ? Palette.liveGreen : Palette.alertRed).alpha(CGFloat(0.45 * alpha)),
    padH: 18,
    height: 34
  )

  let rightCard = CGRect(x: 1102, y: 162, width: 668, height: 742)
  drawGlassPanel(ctx, rightCard, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.88 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.8 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.38 * alpha))
  drawText("细节打磨与边界保护", at: CGPoint(x: rightCard.minX + 32, y: rightCard.minY + 26), font: makeFont(size: 20, weight: .bold), color: Palette.textPrimary.alpha(CGFloat(alpha)))

  let details: [(String, String, String, String, RGBA)] = [
    ("arrow.down.right.and.arrow.up.left", "先缩尺寸再移位 + 异步二次收敛", "先调 AX setSize 再 applyFrame，防止过高窗口被系统弹回顶栏", "图片异步加载撑大或翻页切图时自动二次拉回安全区", Palette.liveGreen),
    ("macwindow.on.rectangle", "QuickLook 等不可缩放窗自动避让", "若看图窗拒绝 AX 缩小且位于前台，自动将遮挡栏降至普通层", "关窗或切回安全区后立即恢复 .floating 悬浮层", Palette.ribbonSelect),
    ("rectangle.inset.filled.and.person.filled", "背景窗封底 & 可选上下栏动态背景", "背景窗向下延展覆盖 Dock 底部，杜绝浅色模式透出壁纸", "设置可开「舞台上下栏动态背景」，共享单套解码器省电流畅", Palette.accent),
  ]
  for (i, d) in details.enumerated() {
    let dr = CGRect(x: rightCard.minX + 32, y: rightCard.minY + 86 + CGFloat(i) * 204, width: rightCard.width - 64, height: 184)
    fillRoundRect(ctx, dr, radius: 14, color: Palette.inputBg.alpha(CGFloat(0.85 * alpha)))
    strokeRoundRect(ctx, dr, radius: 14, color: d.4.alpha(CGFloat(0.4 * alpha)), lineWidth: 1.0)
    let ir = CGRect(x: dr.minX + 20, y: dr.minY + 20, width: 38, height: 38)
    fillRoundRect(ctx, ir, radius: 10, color: d.4.alpha(CGFloat(0.18 * alpha)))
    drawSymbol(d.0, in: ir.insetBy(dx: 8, dy: 8), color: d.4.alpha(CGFloat(alpha)))
    drawText(d.1, at: CGPoint(x: ir.maxX + 14, y: dr.minY + 28), font: makeFont(size: 16.5, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)), maxWidth: dr.width - 90)
    drawText(d.2, at: CGPoint(x: dr.minX + 20, y: dr.minY + 80), font: makeFont(size: 14), color: Palette.textSecondary.alpha(CGFloat(alpha)), maxWidth: dr.width - 40)
    drawText(d.3, at: CGPoint(x: dr.minX + 20, y: dr.minY + 110), font: makeFont(size: 14), color: Palette.textSecondary.alpha(CGFloat(alpha)), maxWidth: dr.width - 40)
  }
}

func renderScene9Performance(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  drawText("07 · 轻量化架构与真机性能实测", at: CGPoint(x: 190, y: 58), font: makeFont(size: 24, weight: .bold), color: Palette.liveGreen.alpha(CGFloat(alpha)))
  drawText("真机实测对比：优化前基线 (PID 25053) vs 优化后真·后台闲置态 (PID 45747)", at: CGPoint(x: 190, y: 94), font: makeFont(size: 20, weight: .regular), color: Palette.textSecondary.alpha(CGFloat(alpha)))

  let card = CGRect(x: 150, y: 162, width: 1620, height: 742)
  drawGlassPanel(ctx, card, radius: 22, fill: Palette.cardBg.alpha(CGFloat(0.90 * alpha)), border: Palette.rimBright.alpha(CGFloat(0.85 * alpha)), borderWidth: 1.1, shadowAlpha: CGFloat(0.42 * alpha))

  let items: [(title: String, before: String, after: String, badge: String, bFrac: CGFloat, aFrac: CGFloat)] = [
    ("后台闲置 CPU 占用（top / ps）", "优化前 72.9%（ps ~107%）", "优化后 0.1%–1.7%（ps 0.0%）*", "-98%", 0.84, 0.03),
    ("物理内存占用（RSS / MEM）", "优化前 214 MB", "优化后 75.7 MB", "-64%", 0.88, 0.31),
    ("线程上下文切换（CSW / 秒）", "优化前 ~4,600 / s", "优化后 ~37–165 / s", "-96%~99%", 0.92, 0.04),
    ("背景视频解码器 & 后台跑马灯", "优化前 2 套解码器 · 后台 333 帧", "优化后 1 套共享 · 后台 0 帧", "0 帧空转", 0.86, 0.08),
  ]

  for (i, m) in items.enumerated() {
    let prog = easeOutCubic((t - 52.1 - Double(i) * 0.22) / 0.9)
    let box = CGRect(x: card.minX + 36, y: card.minY + 34 + CGFloat(i) * 142, width: card.width - 72, height: 122)
    fillRoundRect(ctx, box, radius: 14, color: Palette.inputBg.alpha(CGFloat(0.88 * alpha)))
    strokeRoundRect(ctx, box, radius: 14, color: Palette.rim.alpha(CGFloat(0.85 * alpha)), lineWidth: 1.0)

    drawText(m.title, at: CGPoint(x: box.minX + 24, y: box.minY + 16), font: makeFont(size: 18, weight: .semibold), color: Palette.textPrimary.alpha(CGFloat(alpha)))
    _ = drawPill(ctx, text: m.badge, center: CGPoint(x: box.maxX - 84, y: box.minY + 28), font: makeFont(size: 14, weight: .bold, mono: true), textColor: Palette.liveGreen.alpha(CGFloat(alpha)), fill: Palette.liveGreen.alpha(CGFloat(0.16 * alpha)), border: Palette.liveGreen.alpha(CGFloat(0.6 * alpha)), padH: 16, height: 30)

    let barX = box.minX + 24
    let barW: CGFloat = 880
    fillRoundRect(ctx, CGRect(x: barX, y: box.minY + 56, width: barW, height: 14), radius: 7, color: RGBA(1, 1, 1, CGFloat(0.06 * alpha)))
    fillRoundRect(ctx, CGRect(x: barX, y: box.minY + 56, width: max(14, barW * m.bFrac * CGFloat(prog)), height: 14), radius: 7, color: Palette.alertRed.alpha(CGFloat(0.68 * alpha)))
    drawText(m.before, at: CGPoint(x: barX + barW + 24, y: box.minY + 52), font: makeFont(size: 15), color: Palette.textMuted.alpha(CGFloat(alpha)))

    fillRoundRect(ctx, CGRect(x: barX, y: box.minY + 86, width: barW, height: 14), radius: 7, color: RGBA(1, 1, 1, CGFloat(0.06 * alpha)))
    fillRoundRect(ctx, CGRect(x: barX, y: box.minY + 86, width: max(16, barW * m.aFrac * CGFloat(prog)), height: 14), radius: 7, color: Palette.liveGreen.alpha(CGFloat(alpha)))
    drawText(m.after, at: CGPoint(x: barX + barW + 24, y: box.minY + 82), font: makeFont(size: 16, weight: .semibold), color: Palette.liveGreen.alpha(CGFloat(alpha)))
  }

  drawText(
    "* 注：静默期 top CPU 0.1%–1.7%，每 ~8–10s 有一次短暂周期巡检脉冲（28.9%–35.3%）后立即回落 0.1%。",
    at: CGPoint(x: card.minX + 36, y: card.maxY - 122),
    font: makeFont(size: 14),
    color: Palette.textMuted.alpha(CGFloat(alpha))
  )

  let pills = [
    ("✓ 纯逻辑单测 369 passed · 0 failed", Palette.liveGreen),
    ("✓ swift build 0 源码警告", Palette.ribbonSelect),
    ("✓ verify_stage 端到端全绿", Palette.accent),
  ]
  for (i, p) in pills.enumerated() {
    let cx = card.minX + 286 + CGFloat(i) * 524
    _ = drawPill(ctx, text: p.0, center: CGPoint(x: cx, y: card.maxY - 54), font: makeFont(size: 16, weight: .semibold), textColor: Palette.textPrimary.alpha(CGFloat(alpha)), fill: p.1.alpha(CGFloat(0.15 * alpha)), border: p.1.alpha(CGFloat(0.55 * alpha)), padH: 24, height: 44)
  }
}

func renderScene10ThemesAndOutro(_ ctx: CGContext, assets: Assets, t: Double, alpha: Double) {
  let splitOut = t >= 60.4 ? smoothstep(60.4, 61.0, t) : 0.0
  let splitA = alpha * (1.0 - splitOut)

  if splitA > 0.01 {
    drawText("暗夜与晨光双主题 · 全场景一致适配", at: CGPoint(x: 960, y: 78), font: makeFont(size: 40, weight: .bold), color: Palette.textPrimary.alpha(CGFloat(splitA)), alignment: .center)

    let boxR = CGRect(x: 240, y: 170, width: 1440, height: 690)
    let sweep = easeInOutCubic((t - 58.1) / 1.8)
    let splitX = lerp(boxR.minX + boxR.width * 0.65, boxR.minX + boxR.width * 0.35, sweep)

    // 左：Dusk 暗夜
    ctx.saveGState()
    ctx.addPath(roundedRectPath(boxR, radius: 24))
    ctx.clip()
    ctx.clip(to: CGRect(x: boxR.minX, y: boxR.minY, width: splitX - boxR.minX, height: boxR.height))
    fillRoundRect(ctx, boxR, radius: 0, color: RGBA(0.055, 0.065, 0.095, CGFloat(0.95 * splitA)))
    drawStageTopRow(ctx, assets: assets, rect: CGRect(x: boxR.minX, y: boxR.minY + 12, width: boxR.width, height: 48), modeIsStage: true, alpha: CGFloat(splitA))
    drawDemoWindowCard(ctx, app: assets.apps[0], rect: CGRect(x: boxR.minX + 34, y: boxR.minY + 90, width: 650, height: 480), highlighted: true, alpha: CGFloat(splitA))
    drawDemoWindowCard(ctx, app: assets.apps[1], rect: CGRect(x: boxR.minX + 720, y: boxR.minY + 90, width: 650, height: 480), highlighted: false, alpha: CGFloat(splitA))
    _ = drawPill(ctx, text: "Dusk 暗夜", center: CGPoint(x: boxR.minX + 106, y: boxR.maxY - 46), font: makeFont(size: 16, weight: .bold), textColor: Palette.accent.alpha(CGFloat(splitA)), fill: Palette.panelBg.alpha(CGFloat(0.9 * splitA)), border: Palette.accent.alpha(CGFloat(0.6 * splitA)), padH: 18, height: 34)
    ctx.restoreGState()

    // 右：Dawn 晨光
    ctx.saveGState()
    ctx.addPath(roundedRectPath(boxR, radius: 24))
    ctx.clip()
    ctx.clip(to: CGRect(x: splitX, y: boxR.minY, width: boxR.maxX - splitX, height: boxR.height))
    fillRoundRect(ctx, boxR, radius: 0, color: RGBA(0.960, 0.942, 0.905, CGFloat(0.97 * splitA)))
    fillRoundRect(ctx, CGRect(x: boxR.minX + 20, y: boxR.minY + 14, width: boxR.width - 40, height: 46), radius: 16, color: RGBA(1, 1, 1, CGFloat(0.86 * splitA)))
    strokeRoundRect(ctx, CGRect(x: boxR.minX + 20, y: boxR.minY + 14, width: boxR.width - 40, height: 46), radius: 16, color: RGBA(0, 0, 0, CGFloat(0.08 * splitA)), lineWidth: 1.0)
    let dawnCard = CGRect(x: boxR.minX + 720, y: boxR.minY + 90, width: 650, height: 480)
    fillRoundRect(ctx, dawnCard, radius: 14, color: RGBA(1, 1, 1, CGFloat(0.92 * splitA)))
    strokeRoundRect(ctx, dawnCard, radius: 14, color: RGBA(0, 0, 0, CGFloat(0.10 * splitA)), lineWidth: 1.0)
    let dawnCardL = CGRect(x: boxR.minX + 34, y: boxR.minY + 90, width: 650, height: 480)
    fillRoundRect(ctx, dawnCardL, radius: 14, color: RGBA(1, 1, 1, CGFloat(0.92 * splitA)))
    strokeRoundRect(ctx, dawnCardL, radius: 14, color: RGBA(0, 0, 0, CGFloat(0.10 * splitA)), lineWidth: 1.0)
    for card in [dawnCardL, dawnCard] {
      drawTrafficLights(ctx, origin: CGPoint(x: card.minX + 16, y: card.minY + 14), dotSize: 9, spacing: 6, alpha: CGFloat(splitA))
      drawText("Dawn 晨光工作区", at: CGPoint(x: card.minX + 68, y: card.minY + 10), font: makeFont(size: 13.5, weight: .semibold), color: RGBA(0.11, 0.11, 0.13, CGFloat(splitA)))
      fillRoundRect(ctx, CGRect(x: card.minX + 20, y: card.minY + 56, width: 420, height: 14), radius: 7, color: Palette.accentDeep.alpha(CGFloat(0.22 * splitA)))
      fillRoundRect(ctx, CGRect(x: card.minX + 20, y: card.minY + 86, width: 320, height: 12), radius: 6, color: RGBA(0, 0, 0, CGFloat(0.08 * splitA)))
      fillRoundRect(ctx, CGRect(x: card.minX + 20, y: card.minY + 112, width: 510, height: 12), radius: 6, color: RGBA(0, 0, 0, CGFloat(0.08 * splitA)))
    }
    _ = drawPill(ctx, text: "Dawn 晨光", center: CGPoint(x: boxR.maxX - 106, y: boxR.maxY - 46), font: makeFont(size: 16, weight: .bold), textColor: Palette.accentDeep.alpha(CGFloat(splitA)), fill: RGBA(1, 1, 1, CGFloat(0.9 * splitA)), border: Palette.accentDeep.alpha(CGFloat(0.5 * splitA)), padH: 18, height: 34)
    ctx.restoreGState()

    // 中线高光分割线
    fillRoundRect(ctx, CGRect(x: splitX - 1.5, y: boxR.minY, width: 3, height: boxR.height), radius: 1.5, color: Palette.accent.alpha(CGFloat(splitA)))
    strokeRoundRect(ctx, boxR, radius: 24, color: Palette.rimBright.alpha(CGFloat(0.8 * splitA)), lineWidth: 1.2)
  }

  // 60.5s - 64.0s 品牌与隐私安全收尾
  if t >= 60.5 {
    let outroA = alpha * smoothstep(60.5, 61.1, t) * smoothstep(64.0, 63.2, t)
    drawGlow(ctx, center: CGPoint(x: 960, y: 380), radius: 380, color: Palette.accent.alpha(CGFloat(0.26 * outroA)), colorSpace: assets.colorSpace)
    let iconR = CGRect(x: 960 - 74, y: 225, width: 148, height: 148)
    drawImage(assets.appIcon, in: iconR, cornerRadius: 34, ctx: ctx, alpha: CGFloat(outroA))
    drawText("MacStage", at: CGPoint(x: 960, y: 406), font: makeFont(size: 68, weight: .bold, rounded: true), color: Palette.textPrimary.alpha(CGFloat(outroA)), alignment: .center)
    drawText("让桌面成为你的指挥台", at: CGPoint(x: 960, y: 496), font: makeFont(size: 28, weight: .medium), color: Palette.accent.alpha(CGFloat(outroA)), alignment: .center)

    let trust = ["零外部服务器", "零网络端口", "原生窗口借还日志", "369 项单测护航"]
    for (idx, item) in trust.enumerated() {
      let cx: CGFloat = 960 + (CGFloat(idx) - 1.5) * 230
      _ = drawPill(ctx, text: "✓ " + item, center: CGPoint(x: cx, y: 588), font: makeFont(size: 15.5, weight: .semibold), textColor: Palette.textPrimary.alpha(CGFloat(outroA)), fill: Palette.cardElevated.alpha(CGFloat(0.85 * outroA)), border: Palette.rimBright.alpha(CGFloat(0.75 * outroA)), padH: 18, height: 38)
    }
  }
}

// MARK: - 全局字幕与顶/底装饰

func subtitleText(at t: Double) -> (text: String, alpha: Double)? {
  let cues: [(Double, Double, String)] = [
    (0.4, 4.8, "MacStage —— 纯原生 macOS 桌面与 AI Agent 工作台"),
    (5.2, 9.8, "告别频繁切换，把零散窗口一键收拢到同一舞台"),
    (10.2, 15.8, "空间模式：全局卡片墙与居中匀速跑马灯，一览全局进展"),
    (16.2, 23.8, "统一舞台：1 / 2 / 3 栏真实窗口严格等宽、零重叠并排协同"),
    (24.2, 30.8, "实时本地额度、匀速双跑马灯，底栏自由拖排与系统应用直达"),
    (31.2, 38.8, "底栏交互：单击冰蓝选中，双击暖金 GPU 流光置顶排第 1 位"),
    (39.2, 45.8, "程序坞接管（方案 A）：只读同步系统 Dock 常用应用，开窗自动让位"),
    (46.2, 51.8, "看图弹窗严格收敛至上下栏之间，背景封底且可选上下栏动态效果"),
    (52.2, 57.8, "三阶段深度轻量化：后台静默 CPU 0.1%–1.7%，内存降至 75.7 MB"),
    (58.2, 63.6, "Dusk 暗夜与 Dawn 晨光双主题 · 零外传 · 让桌面成为你的指挥台"),
  ]
  for (s, e, text) in cues where t >= s && t <= e {
    return (text, smoothstep(s, s + 0.3, t) * smoothstep(e, e - 0.3, t))
  }
  return nil
}

func renderFrame(_ ctx: CGContext, rawPtr: UnsafeMutablePointer<UInt8>, assets: Assets, frameIndex: Int) {
  memset(rawPtr, 0, W * H * 4)
  ctx.saveGState()
  ctx.translateBy(x: 0, y: CGFloat(H))
  ctx.scaleBy(x: 1, y: -1)

  let prevGC = NSGraphicsContext.current
  NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)

  let t = Double(frameIndex) / Double(FPS)

  // 轻暗底遮罩保证卡片与文字清晰对比，同时透出 bg-dusk.mp4 星空流光
  fillRoundRect(ctx, CGRect(x: 0, y: 0, width: W, height: H), radius: 0, color: Palette.duskBgMask)

  let a1 = sceneAlpha(t, start: 0.0, end: 5.2, fadeIn: 0.4, fadeOut: 0.45)
  let a2 = sceneAlpha(t, start: 4.8, end: 10.2, fadeIn: 0.45, fadeOut: 0.45)
  let a3 = sceneAlpha(t, start: 9.8, end: 16.2, fadeIn: 0.45, fadeOut: 0.45)
  let a4 = sceneAlpha(t, start: 15.8, end: 24.2, fadeIn: 0.45, fadeOut: 0.45)
  let a5 = sceneAlpha(t, start: 23.8, end: 31.2, fadeIn: 0.45, fadeOut: 0.45)
  let a6 = sceneAlpha(t, start: 30.8, end: 39.2, fadeIn: 0.45, fadeOut: 0.45)
  let a7 = sceneAlpha(t, start: 38.8, end: 46.2, fadeIn: 0.45, fadeOut: 0.45)
  let a8 = sceneAlpha(t, start: 45.8, end: 52.2, fadeIn: 0.45, fadeOut: 0.45)
  let a9 = sceneAlpha(t, start: 51.8, end: 58.2, fadeIn: 0.45, fadeOut: 0.45)
  let a10 = sceneAlpha(t, start: 57.8, end: 64.0, fadeIn: 0.45, fadeOut: 0.55)

  if a1 > 0.005 { renderScene1Hero(ctx, assets: assets, t: t, alpha: a1) }
  if a2 > 0.005 { renderScene2ChaosToOrder(ctx, assets: assets, t: t, alpha: a2) }
  if a3 > 0.005 { renderScene3Spatial(ctx, assets: assets, t: t, alpha: a3) }
  if a4 > 0.005 { renderScene4UnifiedStage(ctx, assets: assets, t: t, alpha: a4) }
  if a5 > 0.005 { renderScene5DetailsAndDrag(ctx, assets: assets, t: t, alpha: a5) }
  if a6 > 0.005 { renderScene6DoubleClickPin(ctx, assets: assets, t: t, alpha: a6) }
  if a7 > 0.005 { renderScene7DockTakeover(ctx, assets: assets, t: t, alpha: a7) }
  if a8 > 0.005 { renderScene8PopupSafeZone(ctx, assets: assets, t: t, alpha: a8) }
  if a9 > 0.005 { renderScene9Performance(ctx, assets: assets, t: t, alpha: a9) }
  if a10 > 0.005 { renderScene10ThemesAndOutro(ctx, assets: assets, t: t, alpha: a10) }

  // 右上角轻量演示标识（仅 Scene 3–8 显示）
  let demoTagA = max(max(a3, max(a4, a5)), max(a6, max(a7, a8))) * 0.72
  if demoTagA > 0.02 {
    _ = drawPill(ctx, text: "演示界面 · 脱敏数据", center: CGPoint(x: 1740, y: 74), font: makeFont(size: 12, weight: .medium), textColor: Palette.textSecondary.alpha(CGFloat(demoTagA)), fill: Palette.panelBg.alpha(CGFloat(0.75 * demoTagA)), border: Palette.rim.alpha(CGFloat(demoTagA)), padH: 14, height: 26)
  }

  // 全局底部磨砂字幕胶囊
  if let sub = subtitleText(at: t) {
    _ = drawPill(
      ctx,
      text: sub.text,
      center: CGPoint(x: 960, y: 1004),
      font: makeFont(size: 23, weight: .medium),
      textColor: Palette.textPrimary.alpha(CGFloat(sub.alpha)),
      fill: Palette.panelBg.alpha(CGFloat(0.84 * sub.alpha)),
      border: Palette.rim.alpha(CGFloat(0.9 * sub.alpha)),
      padH: 26,
      height: 46
    )
  }

  // 底部极细进度条
  let prog = CGFloat(clamp01(t / DURATION))
  fillRoundRect(ctx, CGRect(x: 0, y: CGFloat(H) - 3, width: CGFloat(W), height: 3), radius: 0, color: RGBA(1, 1, 1, 0.08))
  fillRoundRect(ctx, CGRect(x: 0, y: CGFloat(H) - 3, width: CGFloat(W) * prog, height: 3), radius: 0, color: Palette.accent.alpha(0.88))

  NSGraphicsContext.current = prevGC
  ctx.restoreGState()

  // Unpremultiply premultiplied-alpha BGRA -> straight BGRA，彻底消除边缘暗边（BGRA 与 RGBA 同尾字节序共用该函数）
  var vBuf = vImage_Buffer(data: rawPtr, height: vImagePixelCount(H), width: vImagePixelCount(W), rowBytes: W * 4)
  vImageUnpremultiplyData_RGBA8888(&vBuf, &vBuf, vImage_Flags(kvImageNoFlags))
}

func savePNG(rawPtr: UnsafeMutablePointer<UInt8>, to path: String) {
  let cs = CGColorSpaceCreateDeviceRGB()
  let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.last.rawValue
  // 注意：为快速调试 PNG，使用 premultiplied 复制到 RGBA（只用于 --keyframe 检查）
  var rgba = [UInt8](repeating: 0, count: W * H * 4)
  for i in stride(from: 0, to: W * H * 4, by: 4) {
    rgba[i]     = rawPtr[i + 2] // R
    rgba[i + 1] = rawPtr[i + 1] // G
    rgba[i + 2] = rawPtr[i]     // B
    rgba[i + 3] = rawPtr[i + 3] // A
  }
  _ = info
  rgba.withUnsafeMutableBytes { buf in
    guard let prov = CGDataProvider(dataInfo: nil, data: buf.baseAddress!, size: W * H * 4, releaseData: { _, _, _ in }),
          let cg = CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4, space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
    let rep = NSBitmapImageRep(cgImage: cg)
    if let data = rep.representation(using: .png, properties: [:]) {
      try? data.write(to: URL(fileURLWithPath: path))
    }
  }
}

// MARK: - 主流程

let _ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

var rootPath = FileManager.default.currentDirectoryPath
var keyframeSec: Double? = nil
var keyframeOut: String? = nil

var i = 1
let args = CommandLine.arguments
while i < args.count {
  switch args[i] {
  case "--root":
    if i + 1 < args.count { rootPath = args[i + 1]; i += 1 }
  case "--keyframe":
    if i + 2 < args.count {
      keyframeSec = Double(args[i + 1])
      keyframeOut = args[i + 2]
      i += 2
    }
  default:
    break
  }
  i += 1
}

let assets = Assets(rootDir: URL(fileURLWithPath: rootPath))
let frameByteCount = W * H * 4
let rawPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: frameByteCount)
defer { rawPtr.deallocate() }

let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
guard let ctx = CGContext(
  data: rawPtr,
  width: W,
  height: H,
  bitsPerComponent: 8,
  bytesPerRow: W * 4,
  space: assets.colorSpace,
  bitmapInfo: bitmapInfo
) else {
  logErr("Failed to create CGContext")
  exit(1)
}

if let kfSec = keyframeSec, let kfPath = keyframeOut {
  let fi = max(0, min(TOTAL_FRAMES - 1, Int((kfSec * Double(FPS)).rounded())))
  autoreleasepool {
    renderFrame(ctx, rawPtr: rawPtr, assets: assets, frameIndex: fi)
    savePNG(rawPtr: rawPtr, to: kfPath)
  }
  logErr("Saved keyframe \(fi) (\(kfSec)s) -> \(kfPath)")
  exit(0)
}

let outFD = FileHandle.standardOutput.fileDescriptor
for frameIndex in 0..<TOTAL_FRAMES {
  autoreleasepool {
    renderFrame(ctx, rawPtr: rawPtr, assets: assets, frameIndex: frameIndex)
  }
  var written = 0
  while written < frameByteCount {
    let n = Darwin.write(outFD, rawPtr.advanced(by: written), frameByteCount - written)
    if n <= 0 {
      logErr("stdout write broken at frame \(frameIndex)")
      exit(1)
    }
    written += n
  }
  if frameIndex % 180 == 0 || frameIndex == TOTAL_FRAMES - 1 {
    logErr("Rendered frame \(frameIndex + 1)/\(TOTAL_FRAMES)")
  }
}
