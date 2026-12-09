// Stage (MacStage) Round 4 52s 1080p Product Feature Showcase Renderer
// 1920x1080 @ 30fps (1,560 frames), straight BGRA piped to ffmpeg H.264 + AAC stereo.
//
// Build:
//   SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swiftc -O -target arm64-apple-macosx14.0 \
//     scripts/render_promo_r4.swift -o /tmp/render_promo_r4 \
//     -framework AppKit -framework CoreGraphics -framework CoreText -framework Foundation

import AppKit
import CoreGraphics
import CoreText
import Foundation

let W = 1920
let H = 1080
let FPS = 30
let DURATION: Double = 52.0
let TOTAL_FRAMES = Int(DURATION * Double(FPS)) // 1560

@inline(__always) func clamp01(_ x: Double) -> Double { min(1.0, max(0.0, x)) }
@inline(__always) func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
@inline(__always) func lerpCG(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat { a + (b - a) * CGFloat(t) }
@inline(__always) func easeOutCubic(_ x: Double) -> Double { let u = 1.0 - clamp01(x); return 1.0 - u * u * u }
@inline(__always) func easeInOutCubic(_ x: Double) -> Double {
  let u = clamp01(x)
  return u < 0.5 ? 4.0 * u * u * u : 1.0 - pow(-2.0 * u + 2.0, 3.0) / 2.0
}
@inline(__always) func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
  if abs(e1 - e0) < 1e-6 { return x >= e0 ? 1.0 : 0.0 }
  let u = clamp01((x - e0) / (e1 - e0))
  return u * u * (3.0 - 2.0 * u)
}
@inline(__always) func actAlpha(_ t: Double, start: Double, end: Double, fi: Double = 0.42, fo: Double = 0.42) -> Double {
  guard t >= start && t <= end else { return 0 }
  let a = fi > 0 ? smoothstep(start, start + fi, t) : 1.0
  let b = fo > 0 ? smoothstep(end, end - fo, t) : 1.0
  return a * b
}

struct RGBA {
  let r, g, b, a: CGFloat
  init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) { self.r = r; self.g = g; self.b = b; self.a = a }
  func alpha(_ m: CGFloat) -> RGBA { RGBA(r, g, b, a * m) }
  var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
  var ns: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

// Verified Round 4 Liquid Glass Dusk WCAG 2.1 AA/AAA Palette
enum Pal {
  static let canvasTop = RGBA(0.043, 0.051, 0.075, 1)      // #0B0D13
  static let canvasBot = RGBA(0.063, 0.074, 0.106, 1)      // #10131B
  static let panelBg = RGBA(0.078, 0.088, 0.122, 0.88)
  static let cardBg = RGBA(0.102, 0.114, 0.154, 0.88)
  static let cardElev = RGBA(0.124, 0.137, 0.182, 0.94)
  static let rim = RGBA(1, 1, 1, 0.14)
  static let rimHi = RGBA(1, 1, 1, 0.30)
  static let textPri = RGBA(0.969, 0.965, 0.953, 1)        // #F7F6F3
  static let textSec = RGBA(0.745, 0.761, 0.808, 1)        // #BEC2CE
  static let textMuted = RGBA(0.569, 0.592, 0.651, 1)      // #9197A6
  static let accent = RGBA(0.925, 0.757, 0.510, 1)         // #ECC182
  static let onAccent = RGBA(0.067, 0.059, 0.047, 1)       // #110F0C
  static let green = RGBA(0.286, 0.855, 0.569, 1)          // #49DA91
  static let amber = RGBA(0.976, 0.690, 0.302, 1)          // #F9B04D
  static let cyan = RGBA(0.376, 0.804, 1.000, 1)           // #60CDFF
  static let danger = RGBA(0.980, 0.443, 0.420, 1)         // #FA716B
  static let violet = RGBA(0.690, 0.580, 1.000, 1)
}

final class MediaBank {
  let appIcon: NSImage
  let img01: CGImage
  let img02: CGImage
  let img03: CGImage
  let img04: CGImage
  let adoptFrames: [CGImage]
  let heroFrames: [CGImage]
  let dawnTopCrop: CGImage
  let duskTopCrop: CGImage
  let botRailCrop: CGImage
  let cs = CGColorSpaceCreateDeviceRGB()

  init(root: URL, framesDir: URL) {
    let iconURL = root.appendingPathComponent("macos-app/Resources/AppIcon.icns")
    self.appIcon = NSImage(contentsOf: iconURL) ?? NSImage(size: NSSize(width: 128, height: 128))
    self.img01 = Self.loadCG(root.appendingPathComponent("docs/images/01-stage-1col-focus.jpg"))
    self.img02 = Self.loadCG(root.appendingPathComponent("docs/images/02-stage-multi-col.jpg"))
    self.img03 = Self.loadCG(root.appendingPathComponent("docs/images/03-dual-theme-and-topbar.jpg"))
    self.img04 = Self.loadCG(root.appendingPathComponent("docs/images/04-spatial-wall.jpg"))
    self.adoptFrames = Self.loadSeq(framesDir.appendingPathComponent("adopt"))
    self.heroFrames = Self.loadSeq(framesDir.appendingPathComponent("hero"))

    // Exact crops from 1600x875 images (44pt out of 1050pt -> ~37px out of 875px)
    let barH = Int(round(Double(img02.height) * (44.0 / 1050.0)))
    self.dawnTopCrop = img02.cropping(to: CGRect(x: 0, y: 0, width: img02.width, height: barH)) ?? img02
    self.duskTopCrop = img04.cropping(to: CGRect(x: 0, y: 0, width: img04.width, height: barH)) ?? img04
    self.botRailCrop = img02.cropping(to: CGRect(x: 0, y: img02.height - barH, width: img02.width, height: barH)) ?? img02
  }

  private static func loadCG(_ url: URL) -> CGImage {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
      fatalError("Failed to load image: \(url.path)")
    }
    return cg
  }

  private static func loadSeq(_ dir: URL) -> [CGImage] {
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
      .filter { $0.pathExtension.lowercased() == "png" }
      .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
    return files.map(loadCG)
  }
}

// MARK: - CoreGraphics / AppKit Drawing Primitives (Y-down flipped)

func rrPath(_ rect: CGRect, r: CGFloat) -> CGPath {
  let rad = min(r, min(rect.width, rect.height) * 0.5)
  return CGPath(roundedRect: rect, cornerWidth: rad, cornerHeight: rad, transform: nil)
}

func fillRR(_ ctx: CGContext, _ rect: CGRect, r: CGFloat, color: RGBA) {
  guard rect.width > 0.5, rect.height > 0.5, color.a > 0.002 else { return }
  ctx.saveGState(); ctx.addPath(rrPath(rect, r: r)); ctx.setFillColor(color.cg); ctx.fillPath(); ctx.restoreGState()
}

func strokeRR(_ ctx: CGContext, _ rect: CGRect, r: CGFloat, color: RGBA, lw: CGFloat = 1.0) {
  guard rect.width > 0.5, rect.height > 0.5, color.a > 0.002 else { return }
  ctx.saveGState()
  ctx.addPath(rrPath(rect.insetBy(dx: lw * 0.5, dy: lw * 0.5), r: max(0, r - lw * 0.5)))
  ctx.setStrokeColor(color.cg); ctx.setLineWidth(lw); ctx.strokePath()
  ctx.restoreGState()
}

func drawGlassCard(_ ctx: CGContext, _ rect: CGRect, r: CGFloat = 20, fill: RGBA = Pal.cardBg, border: RGBA = Pal.rim, lw: CGFloat = 1.0, shadow: CGFloat = 0.34, alpha: Double = 1.0) {
  let a = CGFloat(clamp01(alpha)); guard a > 0.005 else { return }
  ctx.saveGState()
  if shadow > 0.01 { ctx.setShadow(offset: CGSize(width: 0, height: 14), blur: 32, color: RGBA(0, 0, 0, shadow * a).cg) }
  ctx.addPath(rrPath(rect, r: r)); ctx.setFillColor(fill.alpha(a).cg); ctx.fillPath()
  ctx.restoreGState()

  // Top 1pt specular refraction highlight (Liquid Glass signature)
  ctx.saveGState()
  ctx.addPath(rrPath(rect, r: r)); ctx.clip()
  fillRR(ctx, CGRect(x: rect.minX + r * 0.6, y: rect.minY + 0.5, width: max(0, rect.width - r * 1.2), height: 1.2), r: 0.6, color: Pal.rimHi.alpha(a))
  ctx.restoreGState()
  strokeRR(ctx, rect, r: r, color: border.alpha(a), lw: lw)
}

func drawRadialGlow(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: RGBA, cs: CGColorSpace) {
  guard color.a > 0.002, radius > 1 else { return }
  let cols = [color.cg, color.alpha(0.32).cg, color.alpha(0).cg] as CFArray
  let locs: [CGFloat] = [0, 0.48, 1]
  guard let g = CGGradient(colorsSpace: cs, colors: cols, locations: locs) else { return }
  ctx.saveGState()
  ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
  ctx.restoreGState()
}

func drawCGFlipped(_ ctx: CGContext, _ cg: CGImage, in rect: CGRect, radius: CGFloat = 0, alpha: Double = 1.0) {
  let a = CGFloat(clamp01(alpha)); guard a > 0.005 else { return }
  ctx.saveGState()
  ctx.setAlpha(a)
  ctx.interpolationQuality = .high
  if radius > 0 { ctx.addPath(rrPath(rect, r: radius)); ctx.clip() }
  // Context is Y-down flipped; CGContext.draw draws image upside-down unless locally un-flipped
  ctx.translateBy(x: rect.minX, y: rect.maxY)
  ctx.scaleBy(x: 1, y: -1)
  ctx.draw(cg, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
  ctx.restoreGState()
}

func makeFont(_ size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false) -> NSFont {
  if mono { return NSFont.monospacedSystemFont(ofSize: size, weight: weight) }
  return NSFont.systemFont(ofSize: size, weight: weight)
}

func measureText(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false) -> CGSize {
  let attrs: [NSAttributedString.Key: Any] = [.font: makeFont(size, weight: weight, mono: mono)]
  return (text as NSString).size(withAttributes: attrs)
}

func drawText(_ text: String, at pt: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular, color: RGBA, align: NSTextAlignment = .left, maxWidth: CGFloat = 1800, mono: Bool = false, wrap: Bool = false) {
  guard color.a > 0.005 else { return }
  let para = NSMutableParagraphStyle(); para.alignment = align; para.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
  if wrap { para.lineSpacing = 4 }
  let attrs: [NSAttributedString.Key: Any] = [.font: makeFont(size, weight: weight, mono: mono), .foregroundColor: color.ns, .paragraphStyle: para]
  let sz = (text as NSString).boundingRect(with: NSSize(width: maxWidth, height: wrap ? 400 : size * 1.5), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs).size
  let x: CGFloat = align == .center ? (pt.x - maxWidth * 0.5) : (align == .right ? (pt.x - maxWidth) : pt.x)
  (text as NSString).draw(in: NSRect(x: x, y: pt.y, width: maxWidth, height: wrap ? max(sz.height + 10, size * 2.8) : (sz.height + 6)), withAttributes: attrs)
}

func drawSymbol(_ name: String, in rect: CGRect, color: RGBA, weight: NSFont.Weight = .semibold) {
  guard color.a > 0.005 else { return }
  let cfg = NSImage.SymbolConfiguration(pointSize: min(rect.width, rect.height) * 0.82, weight: weight)
  guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
  let tinted = NSImage(size: sym.size, flipped: false) { r in
    sym.draw(in: r)
    color.ns.set()
    r.fill(using: .sourceAtop)
    return true
  }
  let s = sym.size
  let scale = min(rect.width / max(1, s.width), rect.height / max(1, s.height))
  let dw = s.width * scale, dh = s.height * scale
  let dst = NSRect(x: rect.midX - dw * 0.5, y: rect.midY - dh * 0.5, width: dw, height: dh)
  tinted.draw(in: dst, from: .zero, operation: .sourceOver, fraction: color.a, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
}

func drawPill(_ ctx: CGContext, text: String, icon: String? = nil, center: CGPoint, height: CGFloat = 38, fontSize: CGFloat = 15, fg: RGBA = Pal.textPri, fill: RGBA = Pal.cardElev, border: RGBA = Pal.rim, dotColor: RGBA? = nil, alpha: Double = 1.0) -> CGRect {
  let a = CGFloat(clamp01(alpha)); guard a > 0.005 else { return .zero }
  let tSz = measureText(text, size: fontSize, weight: .medium)
  let leadW: CGFloat = icon != nil ? 24 : (dotColor != nil ? 16 : 0)
  let w = ceil(tSz.width + leadW + 34)
  let rect = CGRect(x: center.x - w * 0.5, y: center.y - height * 0.5, width: w, height: height)
  drawGlassCard(ctx, rect, r: height * 0.5, fill: fill, border: border, lw: 1.0, shadow: 0.22, alpha: alpha)
  var tx = rect.minX + 17
  if let icon {
    drawSymbol(icon, in: CGRect(x: tx, y: rect.midY - 8.5, width: 17, height: 17), color: fg.alpha(a), weight: .semibold)
    tx += 24
  } else if let dotColor {
    fillRR(ctx, CGRect(x: tx, y: rect.midY - 4, width: 8, height: 8), r: 4, color: dotColor.alpha(a))
    tx += 16
  }
  drawText(text, at: CGPoint(x: tx, y: rect.midY - tSz.height * 0.52), size: fontSize, weight: .medium, color: fg.alpha(a))
  return rect
}

func drawActHeader(_ ctx: CGContext, eyebrow: String, title: String, subtitle: String, accent: RGBA, alpha: Double, slideY: CGFloat = 0) {
  let a = CGFloat(clamp01(alpha)); guard a > 0.005 else { return }
  let y0: CGFloat = 34 + slideY
  _ = drawPill(ctx, text: eyebrow, center: CGPoint(x: CGFloat(W) * 0.5, y: y0 + 16), height: 30, fontSize: 13, fg: accent, fill: Pal.cardBg, border: accent.alpha(0.38), dotColor: accent, alpha: alpha)
  drawText(title, at: CGPoint(x: CGFloat(W) * 0.5, y: y0 + 38), size: 38, weight: .bold, color: Pal.textPri.alpha(a), align: .center, maxWidth: 1640)
  drawText(subtitle, at: CGPoint(x: CGFloat(W) * 0.5, y: y0 + 88), size: 17, weight: .regular, color: Pal.textSec.alpha(a), align: .center, maxWidth: 1600)
}

func drawScreenBezel(_ ctx: CGContext, _ cg: CGImage, frame: CGRect, alpha: Double, borderColor: RGBA = Pal.rimHi, zoom: CGFloat = 1.0) {
  let a = CGFloat(clamp01(alpha)); guard a > 0.005 else { return }
  let outer = frame.insetBy(dx: -4, dy: -4)
  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: 22), blur: 52, color: RGBA(0, 0, 0, 0.55 * a).cg)
  fillRR(ctx, outer, r: 22, color: RGBA(0.05, 0.06, 0.09, 0.96 * a))
  ctx.restoreGState()

  ctx.saveGState()
  ctx.addPath(rrPath(frame, r: 18)); ctx.clip()
  let dw = frame.width * zoom, dh = frame.height * zoom
  let zoomedRect = CGRect(x: frame.midX - dw * 0.5, y: frame.midY - dh * 0.5, width: dw, height: dh)
  drawCGFlipped(ctx, cg, in: zoomedRect, radius: 0, alpha: alpha)
  ctx.restoreGState()

  // Specular Liquid Glass bezel stroke
  strokeRR(ctx, outer, r: 22, color: borderColor.alpha(0.55 * a), lw: 1.2)
  ctx.saveGState()
  ctx.addPath(rrPath(outer, r: 22)); ctx.clip()
  fillRR(ctx, CGRect(x: outer.minX + 24, y: outer.minY + 0.5, width: outer.width - 48, height: 1.2), r: 0.6, color: RGBA(1, 1, 1, 0.35 * a))
  ctx.restoreGState()
}

// MARK: - Ambient Dusk Liquid Glass Background

func drawAmbientCanvas(_ ctx: CGContext, t: Double, cs: CGColorSpace) {
  let cols = [Pal.canvasTop.cg, Pal.canvasBot.cg] as CFArray
  let locs: [CGFloat] = [0, 1]
  if let grad = CGGradient(colorsSpace: cs, colors: cols, locations: locs) {
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: CGFloat(H)), options: [])
  }
  let cx1 = CGFloat(W) * (0.22 + 0.06 * sin(t * 0.24))
  let cy1 = CGFloat(H) * (0.24 + 0.05 * cos(t * 0.19))
  drawRadialGlow(ctx, center: CGPoint(x: cx1, y: cy1), radius: 640, color: Pal.accent.alpha(0.10), cs: cs)

  let cx2 = CGFloat(W) * (0.78 + 0.05 * cos(t * 0.21))
  let cy2 = CGFloat(H) * (0.72 + 0.06 * sin(t * 0.17))
  drawRadialGlow(ctx, center: CGPoint(x: cx2, y: cy2), radius: 680, color: Pal.cyan.alpha(0.09), cs: cs)

  let cx3 = CGFloat(W) * (0.50 + 0.08 * sin(t * 0.14 + 1.2))
  let cy3 = CGFloat(H) * (0.14 + 0.04 * cos(t * 0.23))
  drawRadialGlow(ctx, center: CGPoint(x: cx3, y: cy3), radius: 520, color: Pal.green.alpha(0.055), cs: cs)
}

// MARK: - 8-Act Choreography

func renderFrame(_ ctx: CGContext, t: Double, bank: MediaBank) {
  drawAmbientCanvas(ctx, t: t, cs: bank.cs)

  // ACT 1: Opening Title (0.0 – 5.5s)
  let a1 = actAlpha(t, start: 0.0, end: 5.5, fi: 0.65, fo: 0.55)
  if a1 > 0.002 {
    let p = easeOutCubic(clamp01(t / 1.1))
    let iconSize: CGFloat = 148 * CGFloat(lerp(0.84, 1.0, p))
    let iconCenter = CGPoint(x: CGFloat(W) * 0.5, y: 318)
    drawRadialGlow(ctx, center: iconCenter, radius: 260, color: Pal.accent.alpha(0.24 * CGFloat(a1)), cs: bank.cs)
    drawRadialGlow(ctx, center: CGPoint(x: iconCenter.x + 40, y: iconCenter.y + 20), radius: 200, color: Pal.cyan.alpha(0.14 * CGFloat(a1)), cs: bank.cs)

    let iconRect = NSRect(x: iconCenter.x - iconSize * 0.5, y: iconCenter.y - iconSize * 0.5, width: iconSize, height: iconSize)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 18), blur: 36, color: RGBA(0, 0, 0, 0.5 * CGFloat(a1)).cg)
    bank.appIcon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: CGFloat(a1), respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    ctx.restoreGState()

    let titleP = easeOutCubic(clamp01((t - 0.35) / 0.85))
    let subP = easeOutCubic(clamp01((t - 0.70) / 0.85))
    drawText("Stage（MacStage）", at: CGPoint(x: CGFloat(W) * 0.5, y: 430 + CGFloat(1 - titleP) * 24), size: 68, weight: .bold, color: Pal.textPri.alpha(CGFloat(a1 * titleP)), align: .center)
    drawText("纯原生 macOS & Windows 桌面与 AI Agent 统一工作台", at: CGPoint(x: CGFloat(W) * 0.5, y: 522 + CGFloat(1 - subP) * 18), size: 28, weight: .medium, color: Pal.textSec.alpha(CGFloat(a1 * subP)), align: .center)
    drawText("把散落在屏幕各处的真实桌面应用与 AI Agent 收进同一个零重叠舞台", at: CGPoint(x: CGFloat(W) * 0.5, y: 572 + CGFloat(1 - subP) * 14), size: 20, weight: .regular, color: Pal.textMuted.alpha(CGFloat(a1 * subP)), align: .center)

    let pills: [(String, String, RGBA)] = [
      ("Apple Liquid Glass", "sparkles", Pal.accent),
      ("44pt 对称零漂移", "rectangle.split.3x1", Pal.cyan),
      ("99/99 Z3 形式化证明", "checkmark.seal.fill", Pal.green),
      ("100% 本地开源", "lock.shield.fill", Pal.violet),
    ]
    let totalSpan: CGFloat = 1160
    let startX = (CGFloat(W) - totalSpan) * 0.5 + 145
    for (idx, item) in pills.enumerated() {
      let pp = easeOutCubic(clamp01((t - (1.15 + Double(idx) * 0.16)) / 0.6))
      let cx = startX + CGFloat(idx) * 290
      let cy: CGFloat = 672 + CGFloat(1 - pp) * 18
      _ = drawPill(ctx, text: item.0, icon: item.1, center: CGPoint(x: cx, y: cy), height: 44, fontSize: 16, fg: item.2, fill: Pal.cardBg, border: item.2.alpha(0.36), alpha: a1 * pp)
    }
  }

  // ACT 2: Clutter -> 1-Col Focus + Right Shelf (5.5 – 11.5s)
  let a2 = actAlpha(t, start: 5.5, end: 11.5)
  if a2 > 0.002 {
    let lt = t - 5.5
    let headerP = easeOutCubic(clamp01(lt / 0.65))
    drawActHeader(ctx, eyebrow: "01 · 告别窗口重叠，一键聚焦", title: "1 栏真窗聚焦 + 右侧常驻中转篮", subtitle: "直接调度真实原生系统窗口 · 0pt 外缘贴边 · 4pt 中转篮呼吸缝 · 跨 App 一键投递", accent: Pal.accent, alpha: a2 * headerP, slideY: CGFloat(1 - headerP) * 16)

    let stageRect = CGRect(x: 240, y: 174, width: 1440, height: 788)
    // First 1.6s: chaotic overlapping mock windows smoothly snap into the unified stage frame
    if lt < 1.85 {
      let snap = easeInOutCubic(clamp01((lt - 0.35) / 1.15))
      let clutterAlpha = a2 * (1.0 - smoothstep(1.30, 1.80, lt))
      let mocks: [(CGRect, String, RGBA)] = [
        (CGRect(x: 300, y: 210, width: 680, height: 480), "Browser · 窗口层叠遮挡", Pal.cyan),
        (CGRect(x: 780, y: 260, width: 620, height: 450), "IDE · 反复 ⌘Tab 切焦", Pal.violet),
        (CGRect(x: 470, y: 410, width: 600, height: 400), "IM / 文档 · 互相压盖", Pal.amber),
        (CGRect(x: 1020, y: 370, width: 540, height: 420), "AI Agent · 进度分散难盯", Pal.green),
      ]
      for (r0, lbl, col) in mocks {
        let cur = CGRect(
          x: lerpCG(r0.minX, stageRect.minX + 60, snap),
          y: lerpCG(r0.minY, stageRect.minY + 40, snap),
          width: lerpCG(r0.width, stageRect.width - 120, snap),
          height: lerpCG(r0.height, stageRect.height - 80, snap)
        )
        drawGlassCard(ctx, cur, r: 16, fill: Pal.cardElev, border: col.alpha(0.45), lw: 1.2, alpha: clutterAlpha)
        drawText(lbl, at: CGPoint(x: cur.minX + 24, y: cur.minY + 18), size: 17, weight: .semibold, color: col.alpha(CGFloat(clutterAlpha)))
      }
    }

    let revealP = easeOutCubic(clamp01((lt - 1.15) / 0.85))
    if revealP > 0.002 {
      let zoom = CGFloat(lerp(0.97, 1.015, clamp01((lt - 1.15) / 4.8)))
      drawScreenBezel(ctx, bank.img01, frame: stageRect, alpha: a2 * revealP, borderColor: Pal.accent, zoom: zoom)
      let p2 = easeOutCubic(clamp01((lt - 2.1) / 0.6))
      _ = drawPill(ctx, text: "0pt 外缘贴边 · 真实原生 App 操作", icon: "macwindow", center: CGPoint(x: 560, y: 1012), fg: Pal.textPri, fill: Pal.cardElev, border: Pal.accent.alpha(0.4), alpha: a2 * p2)
      _ = drawPill(ctx, text: "4pt 抽屉缝 · 右侧常驻中转篮 & 剪贴板", icon: "tray.2.fill", center: CGPoint(x: 1010, y: 1012), fg: Pal.accent, fill: Pal.cardElev, border: Pal.accent.alpha(0.45), alpha: a2 * p2)
      _ = drawPill(ctx, text: "顶栏集成 [访达 | 下载]", icon: "folder.fill", center: CGPoint(x: 1390, y: 1012), fg: Pal.cyan, fill: Pal.cardElev, border: Pal.cyan.alpha(0.4), alpha: a2 * p2)
    }
  }

  // ACT 3: True 3-Col Equal Width & 6pt Breathing Gutters (11.5 – 18.5s)
  let a3 = actAlpha(t, start: 11.5, end: 18.5)
  if a3 > 0.002 {
    let lt = t - 11.5
    let hp = easeOutCubic(clamp01(lt / 0.6))
    drawActHeader(ctx, eyebrow: "02 · 严格等宽多栏 · 无边缘彩线", title: "真 3 栏零重叠真窗 · 双 6pt 呼吸列缝", subtitle: "文本编辑 · 脚本编辑器 · 固定尺寸「计算器」自动居中不挤压 · GPU 原生柔和聚光灯", accent: Pal.cyan, alpha: a3 * hp, slideY: CGFloat(1 - hp) * 16)

    let stageRect = CGRect(x: 240, y: 174, width: 1440, height: 788)
    let zoom = CGFloat(lerp(1.0, 1.022, clamp01(lt / 7.0)))
    drawScreenBezel(ctx, bank.img02, frame: stageRect, alpha: a3, borderColor: Pal.cyan, zoom: zoom)

    // Subtle glowing hairline markers pointing out the exact 2 breathing gutters (1/3 and 2/3 of stageRect)
    let gAlpha = a3 * smoothstep(1.2, 1.9, lt) * (1.0 - 0.25 * smoothstep(5.5, 6.8, lt))
    if gAlpha > 0.01 {
      for frac in [1.0 / 3.0, 2.0 / 3.0] {
        let gx = stageRect.minX + stageRect.width * CGFloat(frac)
        fillRR(ctx, CGRect(x: gx - 2, y: stageRect.minY + 38, width: 4, height: stageRect.height - 76), r: 2, color: Pal.cyan.alpha(0.48 * CGFloat(gAlpha)))
        _ = drawPill(ctx, text: "6pt 呼吸列缝", center: CGPoint(x: gx, y: 613), height: 30, fontSize: 13, fg: Pal.cyan, fill: Pal.panelBg, border: Pal.cyan.alpha(0.55), alpha: gAlpha)
      }
      // Highlight badge over Column 3 fixed-size centered Calculator
      let calcP = easeOutCubic(clamp01((lt - 2.3) / 0.6))
      let c3x = stageRect.minX + stageRect.width * (5.0 / 6.0)
      _ = drawPill(ctx, text: "固定尺寸 230×408 优雅居中", icon: "viewfinder", center: CGPoint(x: c3x, y: stageRect.maxY - 82), height: 34, fontSize: 14, fg: Pal.accent, fill: Pal.panelBg, border: Pal.accent.alpha(0.6), alpha: a3 * calcP)
    }

    let bp = easeOutCubic(clamp01((lt - 0.8) / 0.6))
    _ = drawPill(ctx, text: "彻底取消紧贴 App 的彩色硬框线", icon: "sparkles", center: CGPoint(x: 565, y: 1012), fg: Pal.textPri, fill: Pal.cardElev, border: Pal.rim, alpha: a3 * bp)
    _ = drawPill(ctx, text: "超宽最小宽窗口自动降栏零重叠", icon: "rectangle.split.2x1", center: CGPoint(x: 985, y: 1012), fg: Pal.cyan, fill: Pal.cardElev, border: Pal.cyan.alpha(0.45), alpha: a3 * bp)
    _ = drawPill(ctx, text: "顶栏 GPU RadialGradient 环境柔光", icon: "sun.max.fill", center: CGPoint(x: 1385, y: 1012), fg: Pal.accent, fill: Pal.cardElev, border: Pal.accent.alpha(0.45), alpha: a3 * bp)
  }

  // ACT 4: Live Cold-Launch Stranger App Auto-Adoption (18.5 – 25.5s)
  let a4 = actAlpha(t, start: 18.5, end: 25.5)
  if a4 > 0.002 {
    let lt = t - 18.5
    let hp = easeOutCubic(clamp01(lt / 0.6))
    drawActHeader(ctx, eyebrow: "03 · 陌生 App 零配置自适应", title: "新开 App 0.69s 自动接管 · 登录窗替换自愈", subtitle: "外部冷启动自动编入舞台槽位，绝不压盖中转篮 · QQ/微信/Electron 登录窗→主窗自动识别修复", accent: Pal.green, alpha: a4 * hp, slideY: CGFloat(1 - hp) * 16)

    let stageRect = CGRect(x: 240, y: 174, width: 1440, height: 788)
    // Play all 24 real live auto-adopt frames smoothly across 1.0s..5.8s
    let idx: Int
    if bank.adoptFrames.isEmpty {
      idx = 0
    } else if lt < 1.0 {
      idx = 0
    } else if lt >= 5.6 {
      idx = bank.adoptFrames.count - 1
    } else {
      let prog = (lt - 1.0) / 4.6
      idx = min(bank.adoptFrames.count - 1, max(0, Int(prog * Double(bank.adoptFrames.count))))
    }
    let frameCG = bank.adoptFrames.isEmpty ? bank.img01 : bank.adoptFrames[idx]
    drawScreenBezel(ctx, frameCG, frame: stageRect, alpha: a4, borderColor: Pal.green)

    // Live animated 3-step adoption status bar below
    let s1 = lt >= 0.4, s2 = lt >= 2.0, s3 = lt >= 3.2
    _ = drawPill(ctx, text: "① 外部冷启动计算器", icon: "arrow.up.right.square", center: CGPoint(x: 520, y: 1012), fg: s1 ? Pal.accent : Pal.textMuted, fill: Pal.cardElev, border: (s1 ? Pal.accent : Pal.rim).alpha(0.55), alpha: a4)
    _ = drawPill(ctx, text: "② Auto-Adoption FSM 实时接管", icon: "bolt.fill", center: CGPoint(x: 940, y: 1012), fg: s2 ? Pal.cyan : Pal.textMuted, fill: Pal.cardElev, border: (s2 ? Pal.cyan : Pal.rim).alpha(0.55), alpha: a4)
    _ = drawPill(ctx, text: "③ 居中落槽 · 中转篮零遮挡", icon: "checkmark.circle.fill", center: CGPoint(x: 1385, y: 1012), fg: s3 ? Pal.green : Pal.textMuted, fill: Pal.cardElev, border: (s3 ? Pal.green : Pal.rim).alpha(0.60), alpha: a4)
  }

  // ACT 5: Unified 44pt <-> 44pt Liquid Glass Chrome Showcase (25.5 – 33.5s)
  let a5 = actAlpha(t, start: 25.5, end: 33.5)
  if a5 > 0.002 {
    let lt = t - 25.5
    let hp = easeOutCubic(clamp01(lt / 0.6))
    drawActHeader(ctx, eyebrow: "04 · Apple Liquid Glass 对称双栏", title: "44pt 顶栏 [访达 | 下载] · 44pt 合并底栏 [空间 | 1 | 2 | 3]", subtitle: "Dawn / Dusk 36 项 WCAG AA/AAA 色板（主字 ≥14.7:1）· 轨道占宽 75%–87% · 右键安全「退出 App」", accent: Pal.accent, alpha: a5 * hp, slideY: CGFloat(1 - hp) * 16)

    let topFocus = smoothstep(0.0, 0.7, lt) * (1.0 - 0.35 * smoothstep(3.8, 4.4, lt))
    let botFocus = smoothstep(3.4, 4.2, lt)

    // Upper Liquid Glass Card: Top Bar (Dawn + Dusk)
    let cTop = CGRect(x: 96, y: 184, width: 1728, height: 374)
    drawGlassCard(ctx, cTop, r: 22, fill: Pal.panelBg, border: Pal.accent.alpha(0.38 * CGFloat(topFocus + 0.35)), lw: 1.2, alpha: a5)
    drawText("统一 44pt Liquid Glass 顶栏 · Dawn 晨光 & Dusk 暗夜双主题", at: CGPoint(x: cTop.minX + 32, y: cTop.minY + 24), size: 22, weight: .semibold, color: Pal.textPri.alpha(CGFloat(a5)))
    _ = drawPill(ctx, text: "WCAG 2.1 AA/AAA · 652 组对比度全绿", icon: "checkmark.seal.fill", center: CGPoint(x: cTop.maxX - 205, y: cTop.minY + 37), height: 32, fontSize: 13, fg: Pal.green, fill: Pal.cardElev, border: Pal.green.alpha(0.45), alpha: a5)

    let barRect1 = CGRect(x: cTop.minX + 32, y: cTop.minY + 74, width: 1664, height: 48)
    let barRect2 = CGRect(x: cTop.minX + 32, y: cTop.minY + 138, width: 1664, height: 48)
    drawCGFlipped(ctx, bank.dawnTopCrop, in: barRect1, radius: 10, alpha: a5)
    strokeRR(ctx, barRect1, r: 10, color: Pal.rimHi.alpha(0.45 * CGFloat(a5)), lw: 1)
    drawCGFlipped(ctx, bank.duskTopCrop, in: barRect2, radius: 10, alpha: a5)
    strokeRR(ctx, barRect2, r: 10, color: Pal.rimHi.alpha(0.45 * CGFloat(a5)), lw: 1)

    // Animated spotlight callout box over [访达 | 下载] on the magnified top bars (approx x fraction 0.764..0.822)
    let utilX = barRect1.minX + barRect1.width * 0.764
    let utilW = barRect1.width * 0.056
    let pulse = 0.65 + 0.35 * sin(lt * 5.0)
    strokeRR(ctx, CGRect(x: utilX - 4, y: barRect1.minY - 4, width: utilW + 8, height: (barRect2.maxY - barRect1.minY) + 8), r: 12, color: Pal.accent.alpha(CGFloat(a5 * topFocus * pulse)), lw: 2.2)

    // 3 Top-bar highlight sub-cards
    let topFeatures: [(String, String, String, RGBA)] = [
      ("folder.fill", "右置 [访达 | 下载] 目录胶囊", "左键直开访达/最近下载弹窗 · realpath 符号链接防逃逸", Pal.accent),
      ("chart.bar.fill", "4 档额度与跑马灯自由开关", "双开 / 仅额度 / 仅动态 / 双关极简 · 支持 quotas.d 通用扩展", Pal.cyan),
      ("sparkles", "GPU 原生环境光斑", "零离屏高斯模糊 · 活动列柔和跟随 · 极低后台能耗", Pal.green),
    ]
    for (i, f) in topFeatures.enumerated() {
      let fx = cTop.minX + 32 + CGFloat(i) * 564
      let fr = CGRect(x: fx, y: cTop.minY + 214, width: 536, height: 132)
      drawGlassCard(ctx, fr, r: 16, fill: Pal.cardBg, border: f.3.alpha(0.32), alpha: a5)
      drawSymbol(f.0, in: CGRect(x: fr.minX + 20, y: fr.minY + 22, width: 24, height: 24), color: f.3.alpha(CGFloat(a5)))
      drawText(f.1, at: CGPoint(x: fr.minX + 54, y: fr.minY + 22), size: 18, weight: .semibold, color: Pal.textPri.alpha(CGFloat(a5)))
      drawText(f.2, at: CGPoint(x: fr.minX + 20, y: fr.minY + 60), size: 14.5, weight: .regular, color: Pal.textSec.alpha(CGFloat(a5)), maxWidth: 496, wrap: true)
    }

    // Lower Liquid Glass Card: Widened 44pt Unified Bottom Rail
    let cBot = CGRect(x: 96, y: 584, width: 1728, height: 432)
    drawGlassCard(ctx, cBot, r: 22, fill: Pal.panelBg, border: Pal.cyan.alpha(0.40 * CGFloat(max(0.35, botFocus))), lw: 1.2, alpha: a5)
    drawText("对称 44pt 全宽合并底栏 · 空间与舞台双模式常驻", at: CGPoint(x: cBot.minX + 32, y: cBot.minY + 24), size: 22, weight: .semibold, color: Pal.textPri.alpha(CGFloat(a5)))
    _ = drawPill(ctx, text: "严格单调加宽 · 占宽 75%–87%", icon: "arrow.left.and.right", center: CGPoint(x: cBot.maxX - 180, y: cBot.minY + 37), height: 32, fontSize: 13, fg: Pal.cyan, fill: Pal.cardElev, border: Pal.cyan.alpha(0.45), alpha: a5)

    let botRect = CGRect(x: cBot.minX + 32, y: cBot.minY + 76, width: 1664, height: 52)
    drawCGFlipped(ctx, bank.botRailCrop, in: botRect, radius: 10, alpha: a5)
    strokeRR(ctx, botRect, r: 10, color: Pal.rimHi.alpha(0.45 * CGFloat(a5)), lw: 1)

    // Spotlight on [⊞ | 1 | 2 | 3] switcher (left x fraction 0.022..0.088)
    let swX = botRect.minX + botRect.width * 0.021
    let swW = botRect.width * 0.068
    strokeRR(ctx, CGRect(x: swX - 4, y: botRect.minY - 4, width: swW + 8, height: botRect.height + 8), r: 12, color: Pal.cyan.alpha(CGFloat(a5 * max(0.3, botFocus) * pulse)), lw: 2.2)

    let botFeatures: [(String, String, String, RGBA)] = [
      ("square.grid.2x2.fill", "合并四态切换 [空间 | 1 | 2 | 3]", "空间用图案一键直达 · 从空间切任意列数一步到位、保留原列数记忆", Pal.cyan),
      ("rectangle.grid.1x2.fill", "加宽严格单调 App 轨道", "默认释放内联程序坞空位并自动隐藏无效滑块 · 窗口胶囊更宽更易点击", Pal.accent),
      ("power", "右键安全「退出 App」", "自身 PID 防误杀守卫 · 自动先释放借还账本再优雅退出目标应用", Pal.danger),
    ]
    for (i, f) in botFeatures.enumerated() {
      let fx = cBot.minX + 32 + CGFloat(i) * 564
      let fr = CGRect(x: fx, y: cBot.minY + 158, width: 536, height: 146)
      drawGlassCard(ctx, fr, r: 16, fill: Pal.cardBg, border: f.3.alpha(0.34), alpha: a5)
      drawSymbol(f.0, in: CGRect(x: fr.minX + 20, y: fr.minY + 22, width: 24, height: 24), color: f.3.alpha(CGFloat(a5)))
      drawText(f.1, at: CGPoint(x: fr.minX + 54, y: fr.minY + 22), size: 18, weight: .semibold, color: Pal.textPri.alpha(CGFloat(a5)))
      drawText(f.2, at: CGPoint(x: fr.minX + 20, y: fr.minY + 60), size: 14.5, weight: .regular, color: Pal.textSec.alpha(CGFloat(a5)), maxWidth: 496, wrap: true)
    }
    drawText("顶栏 44pt  ↔  底栏 44pt  ·  全 8 档 Windows DPI（100%–300%）精确整数物理像素", at: CGPoint(x: CGFloat(W) * 0.5, y: cBot.maxY - 58), size: 16, weight: .medium, color: Pal.textSecondaryColorOrAccent(), align: .center)
  }

  // ACT 6: 0.0pt Zero-Drift Spatial <-> Stage Transition (33.5 – 41.0s)
  let a6 = actAlpha(t, start: 33.5, end: 41.0)
  if a6 > 0.002 {
    let lt = t - 33.5
    let hp = easeOutCubic(clamp01(lt / 0.6))
    drawActHeader(ctx, eyebrow: "05 · 空间墙与舞台无缝一体", title: "空间 ↔ 1 / 2 / 3 栏切换 · 0.0pt 零漂移锁定", subtitle: "整体外壳与上下 44pt 双栏像素级纹丝不动 · 仅中央工作区在真实多栏窗口与空间卡片墙之间流畅切换", accent: Pal.cyan, alpha: a6 * hp, slideY: CGFloat(1 - hp) * 16)

    let stageRect = CGRect(x: 240, y: 174, width: 1440, height: 788)
    // Cycle cleanly through: Dawn 1-col (0..1.3) -> Dawn 2-col (1.3..2.6) -> Dawn 3-col (2.6..3.9) -> Dusk 3-col (3.9..5.1) -> Dusk Spatial Wall (5.1..7.5)
    let hero2 = bank.heroFrames.count > 12 ? bank.heroFrames[12] : bank.img01
    let heroDusk3 = bank.heroFrames.count > 32 ? bank.heroFrames[32] : bank.img02
    let stages: [(CGImage, String, String)] = [
      (bank.img01, "舞台 · 1 栏聚焦", "1"),
      (hero2, "舞台 · 2 栏并排", "2"),
      (bank.img02, "舞台 · 3 栏等宽", "3"),
      (heroDusk3, "Dusk 暗夜 · 3 栏", "3"),
      (bank.img04, "Dusk 暗夜 · 空间卡片墙", "空间"),
    ]
    let segTimes = [0.0, 1.35, 2.70, 4.05, 5.20, 7.60]
    var curIdx = 0
    for i in 0..<stages.count { if lt >= segTimes[i] { curIdx = i } }
    drawScreenBezel(ctx, stages[curIdx].0, frame: stageRect, alpha: a6, borderColor: curIdx == 4 ? Pal.accent : Pal.cyan)

    // Precision cyan 44pt height brackets flanking BOTH the top 44pt bar (stageRect.minY..+barPx) & bottom 44pt rail (-barPx..maxY)
    let barPx = stageRect.height * (44.0 / 1050.0)
    let guideCol = Pal.cyan.alpha(0.75 * CGFloat(a6))
    for (by0, by1) in [(stageRect.minY, stageRect.minY + barPx), (stageRect.maxY - barPx, stageRect.maxY)] {
      let midY = (by0 + by1) * 0.5
      // Left bracket + label
      fillRR(ctx, CGRect(x: stageRect.minX - 24, y: by0, width: 12, height: 2), r: 1, color: guideCol)
      fillRR(ctx, CGRect(x: stageRect.minX - 24, y: by0, width: 2, height: barPx), r: 1, color: guideCol)
      fillRR(ctx, CGRect(x: stageRect.minX - 24, y: by1 - 2, width: 12, height: 2), r: 1, color: guideCol)
      drawText("44pt", at: CGPoint(x: stageRect.minX - 70, y: midY - 8), size: 13, weight: .semibold, color: Pal.cyan.alpha(CGFloat(a6)), mono: true)
      // Right bracket + label
      fillRR(ctx, CGRect(x: stageRect.maxX + 12, y: by0, width: 12, height: 2), r: 1, color: guideCol)
      fillRR(ctx, CGRect(x: stageRect.maxX + 22, y: by0, width: 2, height: barPx), r: 1, color: guideCol)
      fillRR(ctx, CGRect(x: stageRect.maxX + 12, y: by1 - 2, width: 12, height: 2), r: 1, color: guideCol)
      drawText("44pt", at: CGPoint(x: stageRect.maxX + 32, y: midY - 8), size: 13, weight: .semibold, color: Pal.cyan.alpha(CGFloat(a6)), mono: true)
    }

    _ = drawPill(ctx, text: "当前状态：\(stages[curIdx].1)", icon: curIdx == 4 ? "square.grid.2x2.fill" : "rectangle.split.3x1.fill", center: CGPoint(x: 615, y: 1012), fg: curIdx == 4 ? Pal.accent : Pal.cyan, fill: Pal.cardElev, border: (curIdx == 4 ? Pal.accent : Pal.cyan).alpha(0.55), alpha: a6)
    _ = drawPill(ctx, text: "外壳与上下栏位移：ΔX = 0.0pt · ΔY = 0.0pt · 零缩放回弹", icon: "lock.fill", center: CGPoint(x: 1185, y: 1012), fg: Pal.green, fill: Pal.cardElev, border: Pal.green.alpha(0.50), alpha: a6)
  }

  // ACT 7: 100x Performance, -50.5% Slimming & Z3 Formal Verification Bento (41.0 – 47.0s)
  let a7 = actAlpha(t, start: 41.0, end: 47.0)
  if a7 > 0.002 {
    let lt = t - 41.0
    let hp = easeOutCubic(clamp01(lt / 0.6))
    drawActHeader(ctx, eyebrow: "06 · 极致工程质量与跨平台内核", title: "100× 丝滑内核 · 代码瘦身过半 · 形式化机器证明", subtitle: "每一处修复漏洞皆为收缩属性测试 · 每一条关键几何与状态机不变量皆经 Z3 / BMC 证明", accent: Pal.green, alpha: a7 * hp, slideY: CGFloat(1 - hp) * 16)

    let countP = easeOutCubic(clamp01((lt - 0.35) / 1.45))
    let cards: [(String, String, String, String, String, RGBA, Double)] = [
      ("checkmark.seal.fill", "\(Int(round(99 * countP))) / 99 PROVED", "Z3 / BMC 形式化证明", "覆盖布局零重叠、44pt 8 档 DPI、652 对 WCAG sRGB 对比度与外壳零漂移（0 未解反例 · 63/63 源码合规）", "formal/verify_invariants.py --require-zero-counterexamples -> EXIT 0", Pal.green, 1.0),
      ("shield.lefthalf.filled", "\(Int(round(122 * countP))) PBTs + 407", "收缩属性测试 + 单元测试", "全覆盖 BUG-001 至 BUG-110，随机化多轮收缩验证 29,825+ 次检查，编译严格零警告", "Swift -warnings-as-errors · Rust RUSTFLAGS=\"-D warnings\"", Pal.cyan, 1.0),
      ("bolt.fill", "-\(String(format: "%.1f", 50.5 * countP))% LOC", "无损删减一半 Swift 核心源码", "15,228 → 7,541 LOC（53 → 41 文件）；批量 AX IPC 单窗 7–8→1、有界 128 异步图标缓存、空闲零唤醒", "热切 21–35ms · 后台静默 CPU 0.1%–1.4% · 0 句柄泄漏", Pal.accent, 0.92),
      ("desktopcomputer", "macOS + Windows", "双端纯原生 + Rust 共享核心", "macOS SwiftUI + AppKit 与 Windows 10/11 Rust + Win32/DWM 共享 core/，GitHub Actions 双端真机 CI 全绿", "Core 50/50 · Win 30/30 · Self-Test 22/22 · C11 ABI 0 警告", Pal.violet, 1.0),
    ]

    for (i, c) in cards.enumerated() {
      let col = i % 2, row = i / 2
      let stagger = easeOutCubic(clamp01((lt - (0.20 + Double(i) * 0.14)) / 0.65))
      let rx = 140 + CGFloat(col) * 836
      let ry = 200 + CGFloat(row) * 392 + CGFloat(1 - stagger) * 24
      let rect = CGRect(x: rx, y: ry, width: 804, height: 360)
      drawGlassCard(ctx, rect, r: 24, fill: Pal.cardBg, border: c.5.alpha(0.42), lw: 1.2, alpha: a7 * stagger)
      drawRadialGlow(ctx, center: CGPoint(x: rect.minX + 110, y: rect.minY + 84), radius: 180, color: c.5.alpha(0.14 * CGFloat(a7 * stagger)), cs: bank.cs)

      drawSymbol(c.0, in: CGRect(x: rect.minX + 36, y: rect.minY + 34, width: 34, height: 34), color: c.5.alpha(CGFloat(a7 * stagger)))
      drawText(c.1, at: CGPoint(x: rect.minX + 86, y: rect.minY + 24), size: 46, weight: .bold, color: c.5.alpha(CGFloat(a7 * stagger)))
      drawText(c.2, at: CGPoint(x: rect.minX + 36, y: rect.minY + 96), size: 24, weight: .semibold, color: Pal.textPri.alpha(CGFloat(a7 * stagger)))
      drawText(c.3, at: CGPoint(x: rect.minX + 36, y: rect.minY + 142), size: 17, weight: .regular, color: Pal.textSec.alpha(CGFloat(a7 * stagger)), maxWidth: 732, wrap: true)

      // Animated progress meter
      let meterRect = CGRect(x: rect.minX + 36, y: rect.maxY - 102, width: 732, height: 8)
      fillRR(ctx, meterRect, r: 4, color: RGBA(1, 1, 1, 0.08 * CGFloat(a7 * stagger)))
      fillRR(ctx, CGRect(x: meterRect.minX, y: meterRect.minY, width: meterRect.width * CGFloat(c.6 * countP), height: 8), r: 4, color: c.5.alpha(CGFloat(a7 * stagger)))

      // Monospace evidence bar
      let codeRect = CGRect(x: rect.minX + 36, y: rect.maxY - 72, width: 732, height: 42)
      fillRR(ctx, codeRect, r: 10, color: RGBA(0.03, 0.04, 0.06, 0.72 * CGFloat(a7 * stagger)))
      strokeRR(ctx, codeRect, r: 10, color: Pal.rim.alpha(CGFloat(a7 * stagger)), lw: 0.8)
      drawText(c.4, at: CGPoint(x: codeRect.minX + 16, y: codeRect.minY + 12), size: 13.5, weight: .medium, color: Pal.textSec.alpha(CGFloat(a7 * stagger)), maxWidth: 700, mono: true)
    }
  }

  // ACT 8: Closing Hero Slate (47.0 – 52.0s)
  let a8 = actAlpha(t, start: 47.0, end: 52.0, fi: 0.65, fo: 0.95)
  if a8 > 0.002 {
    let lt = t - 47.0
    let p = easeOutCubic(clamp01(lt / 0.9))
    let center = CGPoint(x: CGFloat(W) * 0.5, y: 340)
    drawRadialGlow(ctx, center: center, radius: 340, color: Pal.accent.alpha(0.24 * CGFloat(a8)), cs: bank.cs)
    drawRadialGlow(ctx, center: CGPoint(x: center.x - 90, y: center.y + 40), radius: 240, color: Pal.cyan.alpha(0.14 * CGFloat(a8)), cs: bank.cs)

    let sz: CGFloat = 144
    bank.appIcon.draw(in: NSRect(x: center.x - sz * 0.5, y: center.y - sz * 0.5, width: sz, height: sz), from: .zero, operation: .sourceOver, fraction: CGFloat(a8), respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])

    drawText("Stage（MacStage）", at: CGPoint(x: CGFloat(W) * 0.5, y: 446 + CGFloat(1 - p) * 18), size: 62, weight: .bold, color: Pal.textPri.alpha(CGFloat(a8)), align: .center)
    drawText("零重叠 · 零漂移 · 100% 本地原生的桌面与 AI 工作台", at: CGPoint(x: CGFloat(W) * 0.5, y: 534 + CGFloat(1 - p) * 14), size: 26, weight: .medium, color: Pal.textSec.alpha(CGFloat(a8)), align: .center)

    _ = drawPill(ctx, text: "github.com/daiyouliang01-bit/stage", icon: "chevron.left.forwardslash.chevron.right", center: CGPoint(x: CGFloat(W) * 0.5, y: 634), height: 50, fontSize: 20, fg: Pal.accent, fill: Pal.cardElev, border: Pal.accent.alpha(0.55), alpha: a8)
    _ = drawPill(ctx, text: "macOS 14+ (SwiftUI + AppKit)", icon: "laptopcomputer", center: CGPoint(x: CGFloat(W) * 0.5 - 230, y: 716), height: 40, fontSize: 15, fg: Pal.textPri, fill: Pal.cardBg, border: Pal.rim, alpha: a8)
    _ = drawPill(ctx, text: "Windows 10/11 (Rust + Win32/DWM)", icon: "desktopcomputer", center: CGPoint(x: CGFloat(W) * 0.5 + 230, y: 716), height: 40, fontSize: 15, fg: Pal.cyan, fill: Pal.cardBg, border: Pal.cyan.alpha(0.4), alpha: a8)
  }
}

extension Pal {
  static func textSecondaryColorOrAccent() -> RGBA { Pal.accent }
}

// MARK: - Main Entrypoint

let args = CommandLine.arguments
var rootPath = "."
var framesPath = "/tmp/stage-promo-r4-frames"
var keyframeTime: Double? = nil
var keyframeOut: String? = nil

var i = 1
while i < args.count {
  if args[i] == "--root", i + 1 < args.count { rootPath = args[i + 1]; i += 2 }
  else if args[i] == "--frames", i + 1 < args.count { framesPath = args[i + 1]; i += 2 }
  else if args[i] == "--keyframe", i + 2 < args.count { keyframeTime = Double(args[i + 1]); keyframeOut = args[i + 2]; i += 3 }
  else { i += 1 }
}

let bank = MediaBank(root: URL(fileURLWithPath: rootPath), framesDir: URL(fileURLWithPath: framesPath))
let bytesPerRow = W * 4
let frameBytes = bytesPerRow * H
let buf = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
defer { buf.deallocate() }

guard let ctx = CGContext(
  data: buf, width: W, height: H, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
  space: bank.cs, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
) else { fatalError("Failed to create CGContext") }

// Flip context once to top-left Y-down for consistent AppKit + CoreGraphics drawing
ctx.translateBy(x: 0, y: CGFloat(H))
ctx.scaleBy(x: 1, y: -1)

func drawAt(_ t: Double) {
  autoreleasepool {
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    renderFrame(ctx, t: t, bank: bank)
    NSGraphicsContext.restoreGraphicsState()
  }
}

if let kt = keyframeTime, let ko = keyframeOut {
  drawAt(kt)
  if let cg = ctx.makeImage(), let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: ko) as CFURL, "public.png" as CFString, 1, nil) {
    CGImageDestinationAddImage(dst, cg, nil)
    CGImageDestinationFinalize(dst)
  }
  exit(0)
}

let stdoutFD = STDOUT_FILENO
for f in 0..<TOTAL_FRAMES {
  let t = Double(f) / Double(FPS)
  drawAt(t)
  var written = 0
  while written < frameBytes {
    let n = Darwin.write(stdoutFD, buf.advanced(by: written), frameBytes - written)
    if n <= 0 { exit(1) }
    written += n
  }
}
