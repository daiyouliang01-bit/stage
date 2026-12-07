// MacStage 背景视频离线渲染脚本。
//
// 用 CoreGraphics 逐帧绘制 → CVPixelBuffer → AVAssetWriter 输出 HEVC(hvc1) mp4：
//   macos-app/Resources/bg-dusk.mp4  （暗夜：星云/极光 + 分层星星 + 偶发流星）
//   macos-app/Resources/bg-dawn.mp4  （晨光：暖光 + bokeh + 有景深的叶子/花瓣）
//
// 运行（推荐编译后运行，比解释执行快很多）：
//   swiftc -O scripts/render_background.swift -o /tmp/render_bg && /tmp/render_bg
//   或：swift scripts/render_background.swift
// 参数：[dusk|dawn]... 只渲染指定主题；--verify-only 只做首尾帧一致性校验。
//
// 无缝循环约定：循环时长 T = SECONDS 秒，帧 i 对应 t = i / FPS。
// 所有随时间变化的量只通过 `phase(k, t) = 2π·k·t/T`（k 为整数）或 `t mod T` 进入画面，
// 因此 frame(t) ≡ frame(t + T)，最后一帧的下一帧（t = T）与第 0 帧在数学上一致。
// 脚本在编码前会实际渲染 t=0 与 t=T 两帧并逐像素比较。

import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import VideoToolbox

// MARK: - 全局参数

let W = 2560
let H = 1600
let FPS = 24
let SECONDS = 20
let FRAMES = FPS * SECONDS
let T = Double(SECONDS)
let TAU = 2.0 * Double.pi
let Wd = Double(W)
let Hd = Double(H)

/// 整数分频相位：k 必须是整数，保证周期整除 T。
@inline(__always) func phase(_ k: Int, _ t: Double) -> Double { TAU * Double(k) * t / T }
/// 0..1 的循环进度（周期恰为 T）。
@inline(__always) func loopP(_ t: Double, offset: Double) -> Double {
  let v = (t / T + offset).truncatingRemainder(dividingBy: 1.0)
  return v < 0 ? v + 1 : v
}

@inline(__always) func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
  let u = min(1, max(0, (x - a) / (b - a)))
  return u * u * (3 - 2 * u)
}

struct RNG {
  var s: UInt64
  init(_ seed: UInt64) { s = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
  mutating func next() -> Double {
    s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Double(s >> 11) / Double(UInt64(1) << 53)
  }
  mutating func r(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }
  mutating func i(_ lo: Int, _ hi: Int) -> Int { lo + Int(next() * Double(hi - lo + 1)) % (hi - lo + 1) }
}

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
let ciContext = CIContext(options: [.workingColorSpace: srgb, .outputColorSpace: srgb, .cacheIntermediates: false])

func rgba(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
  CGColor(colorSpace: srgb, components: [r, g, b, a])!
}

/// 新建 y 轴向下（与屏幕一致）的位图上下文。
func makeContext(_ w: Int, _ h: Int) -> CGContext {
  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                      space: srgb, bitmapInfo: bitmapInfo)!
  ctx.translateBy(x: 0, y: CGFloat(h))
  ctx.scaleBy(x: 1, y: -1)
  ctx.interpolationQuality = .high
  ctx.setAllowsAntialiasing(true)
  return ctx
}

func gaussianBlur(_ img: CGImage, sigma: Double) -> CGImage {
  guard sigma > 0.05 else { return img }
  let extent = CGRect(x: 0, y: 0, width: img.width, height: img.height)
  let ci = CIImage(cgImage: img).clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
  return ciContext.createCGImage(ci, from: extent, format: .BGRA8, colorSpace: srgb)!
}

/// 在 y 向下的上下文里把 sprite 以 center 为中心、给定尺寸/旋转/横向翻转缩放画出。
func drawSprite(_ ctx: CGContext, _ img: CGImage, center: CGPoint, size: CGSize,
                rotation: Double = 0, scaleX: Double = 1, alpha: Double) {
  guard alpha > 0.002 else { return }
  ctx.saveGState()
  ctx.translateBy(x: center.x, y: center.y)
  if rotation != 0 { ctx.rotate(by: CGFloat(rotation)) }
  if scaleX != 1 { ctx.scaleBy(x: CGFloat(scaleX), y: 1) }
  ctx.setAlpha(CGFloat(alpha))
  ctx.draw(img, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
  ctx.restoreGState()
}

/// 叠加 ±1 LSB 的静态抖动噪声，抑制暗部/浅色渐变的色带（静态，不影响循环与码率）。
func addDither(_ ctx: CGContext, amplitude: Int = 2, seed: UInt64) {
  guard let data = ctx.data else { return }
  let bpr = ctx.bytesPerRow
  let p = data.bindMemory(to: UInt8.self, capacity: bpr * ctx.height)
  var s = seed | 1
  for y in 0..<ctx.height {
    let row = p + y * bpr
    for x in 0..<ctx.width {
      s ^= s << 13; s ^= s >> 7; s ^= s << 17
      let n = Int(s % UInt64(amplitude * 2 + 1)) - amplitude
      for c in 0..<3 {
        let i = x * 4 + c
        row[i] = UInt8(clamping: Int(row[i]) + n)
      }
    }
  }
}

func radialGlow(_ ctx: CGContext, center: CGPoint, radius: Double, color: (Double, Double, Double), alpha: Double) {
  let g = CGGradient(colorsSpace: srgb,
                     colors: [rgba(color.0, color.1, color.2, alpha),
                              rgba(color.0, color.1, color.2, alpha * 0.45),
                              rgba(color.0, color.1, color.2, 0)] as CFArray,
                     locations: [0, 0.42, 1])!
  ctx.drawRadialGradient(g, startCenter: center, startRadius: 0, endCenter: center,
                         endRadius: CGFloat(radius), options: [])
}

// MARK: - 场景协议

protocol Scene {
  var name: String { get }
  var bitrate: Int { get }
  /// 在 y 向下、尺寸 W×H 的上下文中绘制时刻 t 的画面（必须只依赖 phase/loopP）。
  func draw(_ ctx: CGContext, t: Double)
}

// MARK: - 暗夜 dusk

struct Star {
  var x, y, core, glow: Double
  var warm: Bool
  var spikes: Double  // 0 表示无星芒
  var base, amp: Double
  var k: Int
  var ph: Double
}

struct Meteor {
  var start, duration: Double
  var x0, y0, angle, travel, tail: Double
  var peak: Double
}

final class DuskScene: Scene {
  let name = "dusk"
  let bitrate = 2_600_000
  let base: CGImage
  let nebula: CGImage
  let auroraA: CGImage
  let auroraB: CGImage
  let margin = 140.0
  let glowCool: CGImage
  let glowWarm: CGImage
  let coreCool: CGImage
  let coreWarm: CGImage
  let spike: CGImage
  var stars: [Star] = []
  let meteors: [Meteor]

  init() {
    // --- 静态底：深蓝紫渐变 + 两处氛围光 + 极淡尘埃星 + 抖动 ---
    let b = makeContext(W, H)
    let grad = CGGradient(colorsSpace: srgb,
                          colors: [rgba(0.030, 0.034, 0.068), rgba(0.040, 0.042, 0.082), rgba(0.058, 0.050, 0.100)] as CFArray,
                          locations: [0, 0.55, 1])!
    b.drawLinearGradient(grad, start: .zero, end: CGPoint(x: Wd, y: Hd), options: [])
    radialGlow(b, center: CGPoint(x: Wd * 0.78, y: Hd * 0.16), radius: 1250, color: (0.89, 0.71, 0.48), alpha: 0.075)
    radialGlow(b, center: CGPoint(x: Wd * 0.16, y: Hd * 0.86), radius: 1150, color: (0.30, 0.46, 0.85), alpha: 0.075)
    var rng = RNG(11)
    for _ in 0..<320 {
      let r = rng.r(0.5, 1.15)
      let a = rng.r(0.06, 0.22)
      b.setFillColor(rgba(0.85, 0.88, 1.0, a))
      b.fillEllipse(in: CGRect(x: rng.r(0, Wd) - r, y: rng.r(0, Hd) - r, width: r * 2, height: r * 2))
    }
    addDither(b, seed: 1234)
    base = b.makeImage()!

    // --- 星云：若干柔和色团，大幅模糊（画布比画面大 margin，便于平移不露边） ---
    let nw = W + Int(margin * 2), nh = H + Int(margin * 2)
    let n = makeContext(nw, nh)
    let blobs: [(Double, Double, Double, (Double, Double, Double), Double)] = [
      (0.22, 0.30, 520, (0.42, 0.30, 0.70), 0.10),
      (0.36, 0.20, 420, (0.30, 0.36, 0.78), 0.08),
      (0.50, 0.42, 600, (0.36, 0.26, 0.62), 0.06),
      (0.70, 0.62, 520, (0.24, 0.34, 0.66), 0.06),
      (0.86, 0.80, 460, (0.48, 0.30, 0.58), 0.05),
      (0.12, 0.70, 380, (0.22, 0.40, 0.62), 0.05),
    ]
    for bl in blobs {
      radialGlow(n, center: CGPoint(x: bl.0 * Double(nw), y: bl.1 * Double(nh)), radius: bl.2, color: bl.3, alpha: bl.4)
    }
    nebula = gaussianBlur(n.makeImage()!, sigma: 40)

    // --- 极光光带：两条正弦曲带，粗描边后重度模糊 ---
    func aurora(seed: UInt64, yBase: Double, amp: Double, color: (Double, Double, Double), alpha: Double, width: Double) -> CGImage {
      let c = makeContext(nw, nh)
      var r = RNG(seed)
      let f1 = r.r(1.2, 1.8), f2 = r.r(2.6, 3.4), p1 = r.r(0, TAU), p2 = r.r(0, TAU)
      let path = CGMutablePath()
      var first = true
      for xi in stride(from: -40.0, through: Double(nw) + 40, by: 16) {
        let u = xi / Double(nw)
        let y = yBase * Double(nh) + amp * sin(u * TAU * f1 + p1) + amp * 0.35 * sin(u * TAU * f2 + p2) - u * Double(nh) * 0.18
        if first { path.move(to: CGPoint(x: xi, y: y)); first = false } else { path.addLine(to: CGPoint(x: xi, y: y)) }
      }
      c.addPath(path)
      c.setLineWidth(CGFloat(width))
      c.setLineCap(.round)
      c.setStrokeColor(rgba(color.0, color.1, color.2, alpha))
      c.strokePath()
      c.addPath(path)
      c.setLineWidth(CGFloat(width * 0.35))
      c.setStrokeColor(rgba(min(1, color.0 + 0.15), min(1, color.1 + 0.15), min(1, color.2 + 0.1), alpha * 0.9))
      c.strokePath()
      return gaussianBlur(c.makeImage()!, sigma: width * 0.45)
    }
    auroraA = aurora(seed: 21, yBase: 0.30, amp: 90, color: (0.22, 0.62, 0.58), alpha: 0.075, width: 180)
    auroraB = aurora(seed: 37, yBase: 0.40, amp: 70, color: (0.42, 0.32, 0.72), alpha: 0.070, width: 220)

    // --- 星星 sprite ---
    func glowSprite(_ c: (Double, Double, Double)) -> CGImage {
      let s = makeContext(128, 128)
      let g = CGGradient(colorsSpace: srgb,
                         colors: [rgba(c.0, c.1, c.2, 0.55), rgba(c.0, c.1, c.2, 0.16), rgba(c.0, c.1, c.2, 0.04), rgba(c.0, c.1, c.2, 0)] as CFArray,
                         locations: [0, 0.18, 0.5, 1])!
      s.drawRadialGradient(g, startCenter: CGPoint(x: 64, y: 64), startRadius: 0, endCenter: CGPoint(x: 64, y: 64), endRadius: 64, options: [])
      return s.makeImage()!
    }
    func coreSprite(_ c: (Double, Double, Double)) -> CGImage {
      let s = makeContext(64, 64)
      let g = CGGradient(colorsSpace: srgb,
                         colors: [rgba(1, 1, 1, 1), rgba(c.0, c.1, c.2, 0.9), rgba(c.0, c.1, c.2, 0)] as CFArray,
                         locations: [0, 0.45, 1])!
      s.drawRadialGradient(g, startCenter: CGPoint(x: 32, y: 32), startRadius: 0, endCenter: CGPoint(x: 32, y: 32), endRadius: 32, options: [])
      return s.makeImage()!
    }
    let cool = (0.80, 0.87, 1.0), warm = (0.98, 0.84, 0.62)
    glowCool = glowSprite(cool); glowWarm = glowSprite(warm)
    coreCool = coreSprite(cool); coreWarm = coreSprite(warm)
    let sp = makeContext(256, 256)
    for vertical in [false, true] {
      sp.saveGState()
      let rect = vertical ? CGRect(x: 127, y: 0, width: 2, height: 256) : CGRect(x: 0, y: 127, width: 256, height: 2)
      sp.clip(to: rect)
      let g = CGGradient(colorsSpace: srgb, colors: [rgba(1, 1, 1, 0), rgba(1, 1, 1, 0.9), rgba(1, 1, 1, 0)] as CFArray, locations: [0, 0.5, 1])!
      sp.drawLinearGradient(g, start: vertical ? CGPoint(x: 128, y: 0) : CGPoint(x: 0, y: 128),
                            end: vertical ? CGPoint(x: 128, y: 256) : CGPoint(x: 256, y: 128), options: [])
      sp.restoreGState()
    }
    spike = gaussianBlur(sp.makeImage()!, sigma: 0.8)

    // --- 星星分布：远小暗、近大亮，少数带十字星芒 ---
    var sr = RNG(7)
    for i in 0..<150 {
      let roll = sr.next()
      var s = Star(x: sr.r(0, Wd), y: sr.r(0, Hd), core: 0, glow: 0, warm: sr.next() < 0.22, spikes: 0,
                   base: 0, amp: 0, k: sr.i(1, 5), ph: sr.r(0, TAU))
      if roll < 0.70 {
        s.core = sr.r(2.0, 3.0); s.glow = sr.r(9, 14); s.base = sr.r(0.30, 0.55); s.amp = sr.r(0.25, 0.45)
      } else if roll < 0.95 {
        s.core = sr.r(3.2, 4.4); s.glow = sr.r(20, 30); s.base = sr.r(0.50, 0.70); s.amp = sr.r(0.18, 0.32)
      } else {
        s.core = sr.r(4.6, 5.6); s.glow = sr.r(38, 52); s.base = sr.r(0.62, 0.78); s.amp = sr.r(0.10, 0.18)
        s.spikes = sr.r(44, 70)
      }
      if i == 3 || i == 77 { s.spikes = max(s.spikes, 52); s.core = 5.2; s.glow = 46; s.base = 0.72; s.amp = 0.12 }
      stars.append(s)
    }

    // --- 流星：起止都在 [0, T) 内，按 t mod T 判定 ---
    meteors = [
      Meteor(start: 2.4, duration: 1.30, x0: Wd * 0.62, y0: Hd * 0.06, angle: 0.58, travel: 640, tail: 300, peak: 0.62),
      Meteor(start: 9.2, duration: 1.10, x0: Wd * 0.88, y0: Hd * 0.18, angle: 0.52, travel: 560, tail: 250, peak: 0.50),
      Meteor(start: 15.6, duration: 1.45, x0: Wd * 0.40, y0: Hd * 0.04, angle: 0.62, travel: 700, tail: 330, peak: 0.55),
    ]
  }

  func draw(_ ctx: CGContext, t: Double) {
    // 静态底（整幅图在未翻转坐标系里绘制，保证上下方向正确）
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    ctx.saveGState(); ctx.concatenate(ctx.ctm.inverted()); ctx.draw(base, in: full); ctx.restoreGState()

    // 星云：圆周缓慢漂移（周期 T）+ 呼吸
    func drawLayer(_ img: CGImage, dx: Double, dy: Double, alpha: Double) {
      ctx.saveGState()
      ctx.concatenate(ctx.ctm.inverted())
      ctx.setAlpha(CGFloat(alpha))
      ctx.draw(img, in: CGRect(x: -margin + dx, y: -margin - dy, width: Double(img.width), height: Double(img.height)))
      ctx.restoreGState()
    }
    drawLayer(nebula, dx: 46 * cos(phase(1, t)), dy: 30 * sin(phase(1, t)), alpha: 0.85 + 0.15 * sin(phase(1, t) + 0.7))
    drawLayer(auroraA, dx: 90 * sin(phase(1, t)), dy: 18 * sin(phase(2, t) + 0.4), alpha: 0.70 + 0.30 * sin(phase(1, t) + 1.3))
    drawLayer(auroraB, dx: -80 * sin(phase(1, t) + 0.9), dy: 22 * cos(phase(1, t)), alpha: 0.65 + 0.35 * sin(phase(1, t) + 3.6))

    // 星星
    for s in stars {
      let tw = max(0, min(1, s.base + s.amp * sin(phase(s.k, t) + s.ph)))
      let c = CGPoint(x: s.x, y: s.y)
      drawSprite(ctx, s.warm ? glowWarm : glowCool, center: c, size: CGSize(width: s.glow * 2, height: s.glow * 2), alpha: tw * 0.75)
      drawSprite(ctx, s.warm ? coreWarm : coreCool, center: c, size: CGSize(width: s.core * 2, height: s.core * 2), alpha: tw * 0.85)
      if s.spikes > 0 {
        let len = s.spikes * (0.85 + 0.15 * tw)
        drawSprite(ctx, spike, center: c, size: CGSize(width: len * 2, height: len * 2), alpha: tw * 0.45)
      }
    }

    // 流星（带渐隐尾迹）
    for m in meteors {
      var local = (t - m.start).truncatingRemainder(dividingBy: T)
      if local < 0 { local += T }
      guard local < m.duration else { continue }
      let p = local / m.duration
      let ease = 1 - pow(1 - p, 1.6)
      let alpha = pow(sin(p * .pi), 0.9) * m.peak
      let dir = CGVector(dx: -cos(m.angle), dy: sin(m.angle))
      let head = CGPoint(x: m.x0 + dir.dx * m.travel * ease, y: m.y0 + dir.dy * m.travel * ease)
      let tailLen = m.tail * (0.35 + 0.65 * min(1, p * 2.2))
      let tail = CGPoint(x: head.x - dir.dx * tailLen, y: head.y - dir.dy * tailLen)
      let nx = -dir.dy, ny = dir.dx
      let hw = 1.9
      let poly = CGMutablePath()
      poly.move(to: tail)
      poly.addLine(to: CGPoint(x: head.x + nx * hw, y: head.y + ny * hw))
      poly.addLine(to: CGPoint(x: head.x - nx * hw, y: head.y - ny * hw))
      poly.closeSubpath()
      ctx.saveGState()
      ctx.addPath(poly); ctx.clip()
      let g = CGGradient(colorsSpace: srgb,
                         colors: [rgba(0.95, 0.84, 0.66, 0), rgba(0.96, 0.88, 0.74, alpha * 0.35), rgba(1, 0.97, 0.92, alpha)] as CFArray,
                         locations: [0, 0.7, 1])!
      ctx.drawLinearGradient(g, start: tail, end: head, options: [])
      ctx.restoreGState()
      drawSprite(ctx, glowWarm, center: head, size: CGSize(width: 40, height: 40), alpha: alpha * 0.9)
      drawSprite(ctx, coreWarm, center: head, size: CGSize(width: 7, height: 7), alpha: alpha)
    }
  }
}

// MARK: - 晨光 dawn

struct Bokeh {
  var x, y, r: Double
  var sprite: Int
  var ox, oy: Double
  var ph: Double
  var base, amp: Double
  var k: Int
}

struct Leaf {
  var sprite: CGImage
  var size: Double
  var x0, y0, drift, fall: Double
  var offset: Double     // 循环进度偏移 0..1
  var fullTraverse: Bool // true: 从上方飘入到下方飘出；false: 在画面内淡入淡出
  var alpha: Double
  var swayAmp: Double
  var swayK: Int
  var swayPh: Double
  var rot0: Double
  var turns: Int
  var wobble: Double
  var flipK: Int
  var flipPh: Double
}

final class DawnScene: Scene {
  let name = "dawn"
  let bitrate = 2_800_000
  let base: CGImage
  let rays: CGImage
  var bokehSprites: [CGImage] = []
  var bokeh: [Bokeh] = []
  var leaves: [Leaf] = []

  init() {
    // --- 静态底：暖米色渐变 + 右上暖阳 + 左下淡鼠尾草绿 ---
    let b = makeContext(W, H)
    let grad = CGGradient(colorsSpace: srgb,
                          colors: [rgba(0.975, 0.962, 0.934), rgba(0.958, 0.942, 0.908), rgba(0.930, 0.910, 0.872)] as CFArray,
                          locations: [0, 0.5, 1])!
    b.drawLinearGradient(grad, start: .zero, end: CGPoint(x: Wd, y: Hd), options: [])
    radialGlow(b, center: CGPoint(x: Wd * 0.82, y: Hd * 0.08), radius: 1500, color: (1.0, 0.90, 0.70), alpha: 0.36)
    radialGlow(b, center: CGPoint(x: Wd * 0.14, y: Hd * 0.88), radius: 1200, color: (0.66, 0.76, 0.62), alpha: 0.10)
    addDither(b, seed: 4321)
    base = b.makeImage()!

    // --- 斜射光束：从右上方散开的几道柔光，重度模糊 ---
    let r = makeContext(W, H)
    let origin = CGPoint(x: Wd * 0.92, y: -Hd * 0.15)
    for (ang, wid, a) in [(2.05, 0.05, 0.10), (2.22, 0.035, 0.08), (2.38, 0.06, 0.07), (2.58, 0.03, 0.06)] as [(Double, Double, Double)] {
      let len = 3600.0
      let p = CGMutablePath()
      p.move(to: origin)
      p.addLine(to: CGPoint(x: origin.x + cos(ang - wid) * len, y: origin.y + sin(ang - wid) * len))
      p.addLine(to: CGPoint(x: origin.x + cos(ang + wid) * len, y: origin.y + sin(ang + wid) * len))
      p.closeSubpath()
      r.saveGState(); r.addPath(p); r.clip()
      let g = CGGradient(colorsSpace: srgb, colors: [rgba(1, 0.97, 0.88, a), rgba(1, 0.96, 0.86, a * 0.4), rgba(1, 0.96, 0.86, 0)] as CFArray, locations: [0, 0.45, 1])!
      r.drawRadialGradient(g, startCenter: origin, startRadius: 0, endCenter: origin, endRadius: 2600, options: [])
      r.restoreGState()
    }
    rays = gaussianBlur(r.makeImage()!, sigma: 30)

    // --- bokeh sprite：带微亮边的柔边圆盘 ---
    let bokehColors: [(Double, Double, Double)] = [(1.0, 0.985, 0.95), (1.0, 0.90, 0.70), (0.86, 0.92, 0.80)]
    for c in bokehColors {
      let s = makeContext(256, 256)
      s.setFillColor(rgba(c.0, c.1, c.2, 0.75))
      s.fillEllipse(in: CGRect(x: 28, y: 28, width: 200, height: 200))
      s.setStrokeColor(rgba(min(1, c.0 + 0.05), min(1, c.1 + 0.05), min(1, c.2 + 0.05), 0.9))
      s.setLineWidth(6)
      s.strokeEllipse(in: CGRect(x: 31, y: 31, width: 194, height: 194))
      bokehSprites.append(gaussianBlur(s.makeImage()!, sigma: 6))
    }
    var br = RNG(99)
    for _ in 0..<22 {
      bokeh.append(Bokeh(x: br.r(0, Wd), y: br.r(0, Hd * 0.85), r: br.r(36, 150), sprite: br.i(0, 2),
                         ox: br.r(18, 50), oy: br.r(12, 34), ph: br.r(0, TAU),
                         base: br.r(0.10, 0.22), amp: br.r(0.04, 0.09), k: br.i(1, 2)))
    }

    // --- 叶子 / 花瓣 sprite（每种按景深出 3 档模糊） ---
    func leafImage(_ c: (Double, Double, Double), length: Int, blur: Double) -> CGImage {
      let pad = Int(blur * 3) + 4
      let w = length / 2 + pad * 2, h = length + pad * 2
      let s = makeContext(w, h)
      let cx = Double(w) / 2, top = Double(pad), bot = Double(pad + length)
      let half = Double(length) * 0.24
      let p = CGMutablePath()
      p.move(to: CGPoint(x: cx, y: top))
      p.addCurve(to: CGPoint(x: cx, y: bot), control1: CGPoint(x: cx + half * 1.5, y: top + Double(length) * 0.25), control2: CGPoint(x: cx + half * 0.7, y: bot - Double(length) * 0.18))
      p.addCurve(to: CGPoint(x: cx, y: top), control1: CGPoint(x: cx - half * 0.7, y: bot - Double(length) * 0.18), control2: CGPoint(x: cx - half * 1.5, y: top + Double(length) * 0.25))
      s.addPath(p); s.setFillColor(rgba(c.0, c.1, c.2, 1)); s.fillPath()
      // 叶脉
      s.setStrokeColor(rgba(c.0 * 0.78, c.1 * 0.80, c.2 * 0.75, 0.7))
      s.setLineWidth(max(1, CGFloat(length) / 40))
      s.move(to: CGPoint(x: cx, y: top + 3)); s.addLine(to: CGPoint(x: cx, y: bot + Double(length) * 0.06)); s.strokePath()
      // 受光面
      s.saveGState(); s.addPath(p); s.clip()
      let g = CGGradient(colorsSpace: srgb, colors: [rgba(1, 1, 0.95, 0.28), rgba(1, 1, 0.95, 0)] as CFArray, locations: [0, 1])!
      s.drawLinearGradient(g, start: CGPoint(x: cx - half, y: top), end: CGPoint(x: cx + half, y: bot), options: [])
      s.restoreGState()
      return gaussianBlur(s.makeImage()!, sigma: blur)
    }
    func petalImage(_ c: (Double, Double, Double), length: Int, blur: Double) -> CGImage {
      let pad = Int(blur * 3) + 4
      let w = Int(Double(length) * 0.8) + pad * 2, h = length + pad * 2
      let s = makeContext(w, h)
      let cx = Double(w) / 2, top = Double(pad), bot = Double(pad + length), L = Double(length)
      let p = CGMutablePath()
      // 心形缺口的花瓣
      p.move(to: CGPoint(x: cx, y: top + L * 0.12))
      p.addCurve(to: CGPoint(x: cx, y: bot), control1: CGPoint(x: cx + L * 0.55, y: top - L * 0.08), control2: CGPoint(x: cx + L * 0.30, y: bot - L * 0.20))
      p.addCurve(to: CGPoint(x: cx, y: top + L * 0.12), control1: CGPoint(x: cx - L * 0.30, y: bot - L * 0.20), control2: CGPoint(x: cx - L * 0.55, y: top - L * 0.08))
      s.addPath(p); s.clip()
      let g = CGGradient(colorsSpace: srgb, colors: [rgba(min(1, c.0 + 0.03), min(1, c.1 + 0.08), min(1, c.2 + 0.08), 1), rgba(c.0, c.1, c.2, 1), rgba(c.0 * 0.93, c.1 * 0.82, c.2 * 0.84, 1)] as CFArray, locations: [0, 0.55, 1])!
      s.drawLinearGradient(g, start: CGPoint(x: cx, y: top), end: CGPoint(x: cx, y: bot), options: [])
      return gaussianBlur(s.makeImage()!, sigma: blur)
    }

    enum Kind { case leafGreen, leafOchre, petalPink, petalCream }
    func sprite(_ k: Kind, length: Int, blur: Double) -> CGImage {
      switch k {
      case .leafGreen: return leafImage((0.55, 0.67, 0.46), length: length, blur: blur)
      case .leafOchre: return leafImage((0.80, 0.65, 0.40), length: length, blur: blur)
      case .petalPink: return petalImage((0.94, 0.73, 0.76), length: length, blur: blur)
      case .petalCream: return petalImage((0.97, 0.88, 0.82), length: length, blur: blur)
      }
    }
    // 景深层：(数量, 长度, 模糊, 透明度, 全程穿越, 下落距离)
    let layers: [(Int, Int, Double, Double, Bool, Double)] = [
      (16, 30, 2.4, 0.34, false, 520),    // 远：小、糊、淡、慢
      (12, 48, 1.0, 0.50, false, 900),    // 中
      (9, 78, 0.0, 0.66, true, Hd + 300), // 近：大、清晰
      (2, 190, 11.0, 0.20, true, Hd + 600), // 极近前景：大而失焦
    ]
    let kinds: [Kind] = [.leafGreen, .leafOchre, .petalPink, .petalCream, .leafGreen, .petalPink]
    var lr = RNG(2024)
    var cache: [String: CGImage] = [:]
    for (li, layer) in layers.enumerated() {
      for _ in 0..<layer.0 {
        let kind = kinds[lr.i(0, kinds.count - 1)]
        let key = "\(li)-\(kind)"
        let img = cache[key] ?? sprite(kind, length: layer.1, blur: layer.2)
        cache[key] = img
        let scale = lr.r(0.85, 1.15)
        let isPetal = (kind == .petalPink || kind == .petalCream)
        leaves.append(Leaf(
          sprite: img,
          size: Double(img.height) * scale * (isPetal ? 0.8 : 1),
          x0: lr.r(-0.05, 1.0) * Wd,
          y0: layer.4 ? -300 : lr.r(-0.05, 0.75) * Hd,
          drift: lr.r(60, 220) * (li == 0 ? 0.5 : 1),
          fall: layer.5,
          offset: lr.next(),
          fullTraverse: layer.4,
          alpha: layer.3 * lr.r(0.8, 1.0),
          swayAmp: lr.r(18, 46) * (li == 0 ? 0.5 : (li == 3 ? 1.6 : 1)),
          swayK: lr.i(1, 3),
          swayPh: lr.r(0, TAU),
          rot0: lr.r(0, TAU),
          turns: lr.i(-1, 1),
          wobble: lr.r(0.25, 0.6),
          flipK: lr.i(1, 3),
          flipPh: lr.r(0, TAU)))
      }
    }
  }

  func draw(_ ctx: CGContext, t: Double) {
    let full = CGRect(x: 0, y: 0, width: W, height: H)
    ctx.saveGState(); ctx.concatenate(ctx.ctm.inverted()); ctx.draw(base, in: full); ctx.restoreGState()
    ctx.saveGState(); ctx.concatenate(ctx.ctm.inverted())
    ctx.setAlpha(CGFloat(0.75 + 0.25 * sin(phase(1, t) + 0.4)))
    ctx.draw(rays, in: full)
    ctx.restoreGState()

    for b in bokeh {
      let c = CGPoint(x: b.x + b.ox * cos(phase(1, t) + b.ph), y: b.y + b.oy * sin(phase(1, t) + b.ph))
      let a = b.base + b.amp * sin(phase(b.k, t) + b.ph * 1.7)
      drawSprite(ctx, bokehSprites[b.sprite], center: c, size: CGSize(width: b.r * 2.56, height: b.r * 2.56), alpha: a)
    }

    for l in leaves {
      let p = loopP(t, offset: l.offset)
      let env = l.fullTraverse ? 1.0 : smoothstep(0, 0.22, p) * (1 - smoothstep(0.78, 1, p))
      guard env > 0.001 else { continue }
      let x = l.x0 + l.drift * p + l.swayAmp * sin(phase(l.swayK, t) + l.swayPh)
      let y = l.y0 + l.fall * p
      let rot = l.rot0 + Double(l.turns) * TAU * p + l.wobble * sin(phase(l.swayK, t) + l.swayPh + 1.2)
      let flip = 0.30 + 0.70 * abs(cos(phase(l.flipK, t) + l.flipPh))
      let aspect = Double(l.sprite.width) / Double(l.sprite.height)
      drawSprite(ctx, l.sprite, center: CGPoint(x: x, y: y), size: CGSize(width: l.size * aspect, height: l.size),
                 rotation: rot, scaleX: flip, alpha: l.alpha * env)
    }
  }
}

// MARK: - 校验 & 编码

func renderToBitmap(_ scene: Scene, t: Double) -> [UInt8] {
  let ctx = makeContext(W, H)
  scene.draw(ctx, t: t)
  let ptr = ctx.data!.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * H)
  return Array(UnsafeBufferPointer(start: ptr, count: ctx.bytesPerRow * H))
}

func verifyLoop(_ scene: Scene) -> Bool {
  let a = renderToBitmap(scene, t: 0)
  let b = renderToBitmap(scene, t: Double(FRAMES) / Double(FPS))  // 最后一帧 + 1 = T
  var maxDiff = 0, diffCount = 0
  for i in 0..<a.count {
    let d = abs(Int(a[i]) - Int(b[i]))
    if d > 0 { diffCount += 1; maxDiff = max(maxDiff, d) }
  }
  print("  [\(scene.name)] 无缝校验 frame(0) vs frame(\(FRAMES))：差异字节 \(diffCount)，最大差 \(maxDiff)")
  return maxDiff <= 1
}

func encode(_ scene: Scene, to url: URL) throws {
  try? FileManager.default.removeItem(at: url)
  let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
  writer.shouldOptimizeForNetworkUse = true
  let settings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevc,
    AVVideoWidthKey: W,
    AVVideoHeightKey: H,
    AVVideoColorPropertiesKey: [
      AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
      AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
      AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ],
    AVVideoCompressionPropertiesKey: [
      AVVideoAverageBitRateKey: scene.bitrate,
      AVVideoExpectedSourceFrameRateKey: FPS,
      AVVideoMaxKeyFrameIntervalKey: FPS * 2,
      AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
    ],
  ]
  let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
  input.expectsMediaDataInRealTime = false
  let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: W,
    kCVPixelBufferHeightKey as String: H,
    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
  ])
  writer.add(input)
  guard writer.startWriting() else { throw writer.error ?? NSError(domain: "render", code: 1) }
  writer.startSession(atSourceTime: .zero)

  let started = Date()
  for i in 0..<FRAMES {
    while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
    var pbOut: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pbOut)
    guard let pb = pbOut else { throw NSError(domain: "render", code: 2) }
    CVPixelBufferLockBaseAddress(pb, [])
    let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: W, height: H, bitsPerComponent: 8,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: srgb, bitmapInfo: bitmapInfo)!
    ctx.translateBy(x: 0, y: CGFloat(H)); ctx.scaleBy(x: 1, y: -1)
    ctx.interpolationQuality = .high
    scene.draw(ctx, t: Double(i) / Double(FPS))
    CVPixelBufferUnlockBaseAddress(pb, [])
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    if !adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(FPS))) {
      throw writer.error ?? NSError(domain: "render", code: 3)
    }
    if i % 96 == 0 { print("  [\(scene.name)] 帧 \(i)/\(FRAMES)") }
  }
  input.markAsFinished()
  writer.endSession(atSourceTime: CMTime(value: CMTimeValue(FRAMES), timescale: CMTimeScale(FPS)))
  let sem = DispatchSemaphore(value: 0)
  writer.finishWriting { sem.signal() }
  sem.wait()
  if writer.status != .completed { throw writer.error ?? NSError(domain: "render", code: 4) }
  let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
  print(String(format: "  [%@] 完成 %.1fs，%.2f MB → %@", scene.name, Date().timeIntervalSince(started), Double(size) / 1_048_576, url.path))
}

// MARK: - main

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0])
let cwdRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let root: URL = FileManager.default.fileExists(atPath: cwdRoot.appendingPathComponent("macos-app").path)
  ? cwdRoot : scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let outDir = root.appendingPathComponent("macos-app/Resources")
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let args = Array(CommandLine.arguments.dropFirst())
let verifyOnly = args.contains("--verify-only")
let wanted = Set(args.filter { !$0.hasPrefix("--") })
var ok = true
for make in [{ DuskScene() as Scene }, { DawnScene() as Scene }] {
  let scene = make()
  if !wanted.isEmpty && !wanted.contains(scene.name) { continue }
  print("▸ 渲染 \(scene.name)：\(W)x\(H) @\(FPS)fps × \(SECONDS)s = \(FRAMES) 帧")
  guard verifyLoop(scene) else { print("  ✗ 首尾帧不一致，中止"); ok = false; continue }
  if verifyOnly { continue }
  try encode(scene, to: outDir.appendingPathComponent("bg-\(scene.name).mp4"))
}
exit(ok ? 0 : 1)
