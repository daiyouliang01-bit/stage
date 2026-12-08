import CoreGraphics
import Foundation

/// 环绕舞台（聚焦 / 连排）的纯几何计算，不触碰任何窗口，便于单测（macos-app/Tests/StageLayoutTests.swift）。
///
/// 坐标系：AppKit 屏幕坐标（原点在主屏左下角、y 向上），输入为 `NSScreen.visibleFrame`。
/// 网格：12pt 外边距 / 10pt 内间距；顶栏高 102，右抽屉宽 266，统一底栏高 40。
struct StageLayout: Equatable {
  static let margin: CGFloat = 12
  static let gap: CGFloat = 10
  static let topBarHeight: CGFloat = 102
  static let leftRailWidth: CGFloat = 74
  static let rightDrawerWidth: CGFloat = 266
  static let ribbonScrollBarHeight: CGFloat = 40
  static let ribbonScrollBarGap: CGFloat = 8
  static let minSlotWidth: CGFloat = 360
  static let minSlotHeight: CGFloat = 240
  /// 连排单列最小可用宽度（与 WindowTilingEngine.tileRealWindows 最低槽宽下限保持唯一权威一致）
  static let minRibbonColumnWidth: CGFloat = 240
  /// 可管理真实桌面窗口的最小尺寸门槛（与 SystemService / AXWindowGateway / WindowTilingEngine 对齐，排除翻译气泡等瞬态小窗）
  static let minManageableWindowWidth: CGFloat = 220
  static let minManageableWindowHeight: CGFloat = 150

  var topBar: CGRect
  var leftRail: CGRect
  var rightDrawer: CGRect
  /// 统一舞台底部 40pt 单层控制与自由拖拽底栏区域
  var ribbonScrollBar: CGRect
  /// 放置真实 App 窗口的整块区域（1/2/3 栏按列切分）
  var stageSlot: CGRect
  var showsLeftRail: Bool
  var showsRightDrawer: Bool
  var showsRibbonScrollBar: Bool

  static func compute(visible: CGRect, hasRightDrawer: Bool) -> StageLayout {
    let rightWidth: CGFloat = hasRightDrawer ? rightDrawerWidth : 0

    let topBar = CGRect(
      x: visible.minX + margin,
      y: visible.maxY - margin - topBarHeight,
      width: visible.width - margin * 2,
      height: topBarHeight
    )
    let ribbonScrollBar = CGRect(
      x: visible.minX + margin,
      y: visible.minY + margin,
      width: visible.width - margin * 2,
      height: ribbonScrollBarHeight
    )
    let slotY = ribbonScrollBar.maxY + ribbonScrollBarGap
    let slotH = max(minSlotHeight, topBar.minY - gap - slotY)

    let rightDrawer = CGRect(x: visible.maxX - margin - rightDrawerWidth, y: slotY, width: rightDrawerWidth, height: slotH)

    let slotX = visible.minX + margin
    let slotMaxX = visible.maxX - margin - (rightWidth > 0 ? rightWidth + gap : 0)
    let stageSlot = CGRect(x: slotX, y: slotY, width: max(minSlotWidth, slotMaxX - slotX), height: slotH)

    return StageLayout(
      topBar: topBar,
      leftRail: .zero,
      rightDrawer: rightDrawer,
      ribbonScrollBar: ribbonScrollBar,
      stageSlot: stageSlot,
      showsLeftRail: false,
      showsRightDrawer: hasRightDrawer,
      showsRibbonScrollBar: true
    )
  }

  /// 连排：把槽位等宽切成 `count` 列，列间距 `gap`，宽度向下取整避免重叠。
  static func ribbonColumns(in slot: CGRect, count: Int) -> [CGRect] {
    guard count > 0 else { return [] }
    let n = CGFloat(count)
    let colW = floor((slot.width - gap * (n - 1)) / n)
    return (0..<count).map { idx in
      CGRect(x: slot.minX + CGFloat(idx) * (colW + gap), y: slot.minY, width: colW, height: slot.height)
    }
  }

  /// 连排：严格等宽零重叠分列（`minWidths` 最大值不能超过等宽单列上限）。
  /// 排不下或单列宽低于 `minColumnWidth` 时返回 nil，绝不把连排做成不等宽「大小眼」或重叠。
  static func ribbonColumns(
    in slot: CGRect,
    minWidths: [CGFloat],
    gap: CGFloat = StageLayout.gap,
    minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth
  ) -> [CGRect]? {
    let n = minWidths.count
    guard n > 0 else { return [] }
    let requiredW = max(max(1, minColumnWidth), minWidths.map { ceil($0) }.max() ?? 0)
    let colW = floor((slot.width - gap * CGFloat(n - 1)) / CGFloat(n))
    guard colW >= requiredW else { return nil }
    return (0..<n).map { idx in
      CGRect(x: slot.minX + CGFloat(idx) * (colW + gap), y: slot.minY, width: colW, height: slot.height)
    }
  }

  /// 连排（严格等宽、严格零重叠自适应）：
  /// 1) 优先按标准 `gap`（10pt）做严格等宽分列；
  /// 2) 标准间距差几 pt 时，按紧缩间距（4pt / 0pt）做等宽贴边分列；
  /// 3) 若仍有任何 App 的系统最小宽度超过 `slot.width / n`，返回 `nil` 交由上层自动降栏。
  static func fitRibbonColumnsZeroOverlap(
    in slot: CGRect,
    minWidths: [CGFloat],
    minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth
  ) -> [CGRect]? {
    if let exact = ribbonColumns(in: slot, minWidths: minWidths, gap: gap, minColumnWidth: minColumnWidth) {
      return exact
    }
    let n = minWidths.count
    guard n > 0 else { return [] }
    if n == 1 {
      return [slot]
    }
    for tightGap in [CGFloat(4), CGFloat(0)] {
      guard let tightCols = ribbonColumns(
        in: slot,
        minWidths: minWidths,
        gap: tightGap,
        minColumnWidth: minColumnWidth
      ), let colW = tightCols.first?.width else { continue }
      let used = colW * CGFloat(n)
      guard used <= slot.width else { continue }
      let actualGap = max(0, floor((slot.width - used) / CGFloat(n - 1)))
      return (0..<n).map { idx in
        if idx == n - 1 {
          return CGRect(x: max(slot.minX, slot.maxX - colW), y: slot.minY, width: colW, height: slot.height)
        }
        return CGRect(x: slot.minX + CGFloat(idx) * (colW + actualGap), y: slot.minY, width: colW, height: slot.height)
      }
    }
    return nil
  }

  /// 把 AppKit 屏幕坐标的槽位换算成背景窗内 SwiftUI 坐标（原点左上、y 向下），用于绘制槽位底板。
  static func backdropLocalRects(_ rects: [CGRect], in visible: CGRect) -> [CGRect] {
    rects.map { r in
      CGRect(x: r.minX - visible.minX, y: visible.maxY - r.maxY, width: r.width, height: r.height)
    }
  }

  /// 将看图/子弹窗矩形（Quartz 坐标，原点左上、y 向下）安全收敛到上下两栏之间的 `safeRect` 内。
  static func clampPopupRect(
    _ rect: CGRect,
    into safeRect: CGRect,
    stageBounds: CGRect
  ) -> CGRect {
    guard safeRect.width > 120, safeRect.height > 120 else { return rect }
    let targetW = min(rect.width, safeRect.width)
    let targetH = min(rect.height, safeRect.height)
    let center = CGPoint(x: rect.midX, y: rect.midY)
    if !stageBounds.contains(center) {
      let x = safeRect.minX + floor(max(0, (safeRect.width - targetW) * 0.5))
      let y = safeRect.minY + floor(max(0, (safeRect.height - targetH) * 0.5))
      return CGRect(x: x, y: y, width: targetW, height: targetH)
    }
    let minX = safeRect.minX
    let maxX = max(minX, safeRect.maxX - targetW)
    let minY = safeRect.minY
    let maxY = max(minY, safeRect.maxY - targetH)
    let x = max(minX, min(maxX, rect.minX))
    let y: CGFloat = (rect.height > safeRect.height)
      ? safeRect.minY
      : max(minY, min(maxY, rect.minY))
    return CGRect(x: x, y: y, width: targetW, height: targetH)
  }
}
