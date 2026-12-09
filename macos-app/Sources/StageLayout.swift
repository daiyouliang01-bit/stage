import CoreGraphics
import Foundation

/// Pure perimeter stage geometry & multi-display resolution (AppKit Y-up unless noted).
struct StageLayout: Equatable {
  static let outerPad: CGFloat = 0, margin: CGFloat = 0, gap: CGFloat = 0, barGap: CGFloat = 0
  static let columnGap: CGFloat = 6, drawerGap: CGFloat = 4
  static let singleRowTopBarHeight: CGFloat = 44, twoRowTopBarHeight: CGFloat = 44, topBarHeight: CGFloat = 44
  static let leftRailWidth: CGFloat = 74, rightDrawerWidth: CGFloat = 266
  static let ribbonScrollBarHeight: CGFloat = 40, ribbonScrollBarGap: CGFloat = 0
  static let minSlotWidth: CGFloat = 360, minSlotHeight: CGFloat = 240, minRibbonColumnWidth: CGFloat = 240
  static let minManageableWindowWidth: CGFloat = 160, minManageableWindowHeight: CGFloat = 110

  static func isManageableWindowSize(width: CGFloat, height: CGFloat) -> Bool {
    width.isFinite && height.isFinite && width >= minManageableWindowWidth && height >= minManageableWindowHeight
  }

  static func effectiveTopBarHeight(showQuota: Bool, showMarquee: Bool) -> CGFloat {
    _ = (showQuota, showMarquee); return topBarHeight
  }

  var topBar, leftRail, rightDrawer, ribbonScrollBar, stageSlot: CGRect
  var showsLeftRail, showsRightDrawer, showsRibbonScrollBar: Bool

  static func isFiniteRect(_ r: CGRect) -> Bool {
    !r.isNull && !r.isInfinite
      && r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite
      && r.minX.isFinite && r.minY.isFinite && r.maxX.isFinite && r.maxY.isFinite
  }

  static func compute(visible: CGRect, hasRightDrawer: Bool, topBarHeight: CGFloat = StageLayout.topBarHeight) -> StageLayout {
    guard isFiniteRect(visible) else {
      return StageLayout(topBar: .zero, leftRail: .zero, rightDrawer: .zero, ribbonScrollBar: .zero, stageSlot: .zero,
                         showsLeftRail: false, showsRightDrawer: false, showsRibbonScrollBar: false)
    }
    let v = visible.standardized
    let reqTopH = (topBarHeight.isFinite && topBarHeight >= 0) ? topBarHeight : StageLayout.topBarHeight
    let availW = max(0, v.width - outerPad * 2), availH = max(0, v.height - outerPad * 2)
    let ribbonScrollBar = CGRect(x: v.minX + outerPad, y: v.minY + outerPad, width: availW, height: min(ribbonScrollBarHeight, availH))
    let topH = min(reqTopH, max(0, v.maxY - outerPad - ribbonScrollBar.maxY))
    let topBar = CGRect(x: v.minX + outerPad, y: v.maxY - outerPad - topH, width: availW, height: topH)
    let rawSlotY = ribbonScrollBar.maxY + ribbonScrollBarGap
    var slotH = max(0, topBar.minY - barGap - rawSlotY)
    let slotY = slotH > 0 ? rawSlotY : min(rawSlotY, topBar.minY)
    var vStep = 0
    while slotH > 0 && topBar.minY - (slotY + slotH) < barGap && vStep < 4 {
      slotH = max(0, slotH - max(barGap, max(slotH.ulp, max(slotY.ulp, (slotY + slotH).ulp)))); vStep += 1
    }
    let canShowDrawer = hasRightDrawer && availW >= rightDrawerWidth + drawerGap
    let drawerW = canShowDrawer ? rightDrawerWidth : min(rightDrawerWidth, availW)
    let rightDrawer = CGRect(x: v.maxX - outerPad - drawerW, y: slotY, width: drawerW, height: slotH)
    let slotX = v.minX + outerPad
    var slotW = canShowDrawer ? max(0, rightDrawer.minX - drawerGap - slotX) : availW
    var hStep = 0
    while canShowDrawer && slotW > 0 && rightDrawer.minX - (slotX + slotW) < drawerGap && hStep < 4 {
      slotW = max(0, slotW - max(drawerGap * 1e-12, max(slotW.ulp, max(slotX.ulp, (slotX + slotW).ulp)))); hStep += 1
    }
    if canShowDrawer && slotW > 0 && rightDrawer.minX - (slotX + slotW) < drawerGap { slotW = 0 }
    return StageLayout(topBar: topBar, leftRail: .zero, rightDrawer: rightDrawer, ribbonScrollBar: ribbonScrollBar,
                       stageSlot: CGRect(x: slotX, y: slotY, width: slotW, height: slotH),
                       showsLeftRail: false, showsRightDrawer: canShowDrawer, showsRibbonScrollBar: true)
  }

  static func validColumns(_ cols: [CGRect], in slot: CGRect, minGap: CGFloat = 0) -> [CGRect]? {
    guard !cols.isEmpty, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0,
          minGap.isFinite, minGap >= 0,
          cols.allSatisfy({ isFiniteRect($0) && $0.size.width > 0 && $0.size.height > 0 }),
          cols.first!.minX >= slot.minX, cols.last!.maxX <= slot.maxX else { return nil }
    for (a, b) in zip(cols, cols.dropFirst()) {
      let g = b.minX - a.maxX
      if !g.isFinite || g < minGap || b.minX <= a.minX { return nil }
    }
    return cols
  }

  private static func buildColumns(in slot: CGRect, count: Int, colW: CGFloat, minGap: CGFloat) -> [CGRect]? {
    guard count > 0, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0,
          colW.isFinite, colW > 0, minGap.isFinite, minGap >= 0 else { return nil }
    if count == 1 {
      return validColumns([CGRect(x: slot.minX, y: slot.minY, width: colW, height: slot.size.height)], in: slot, minGap: minGap)
    }
    let n = CGFloat(count), used = colW * n
    guard used.isFinite, used <= slot.size.width else { return nil }
    let actualGap = max(minGap, floor((slot.size.width - used) / (n - 1)))
    guard actualGap.isFinite else { return nil }
    var cols: [CGRect] = []
    cols.reserveCapacity(count)
    for i in 0..<count {
      let x: CGFloat
      if i == count - 1 {
        let pinned = slot.maxX - colW
        let prevMaxX = cols[i - 1].maxX
        if pinned.isFinite && pinned >= slot.minX && pinned + colW <= slot.maxX && pinned - prevMaxX >= minGap {
          x = pinned
        } else {
          x = slot.minX + CGFloat(i) * (colW + actualGap)
        }
      } else {
        x = slot.minX + CGFloat(i) * (colW + actualGap)
      }
      cols.append(CGRect(x: x, y: slot.minY, width: colW, height: slot.size.height))
    }
    return validColumns(cols, in: slot, minGap: minGap)
  }

  static func ribbonColumns(in slot: CGRect, count: Int) -> [CGRect] {
    guard count > 0, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0 else { return [] }
    let totalGaps = columnGap * CGFloat(count - 1)
    guard totalGaps.isFinite, slot.size.width > totalGaps else { return [] }
    let colW = count == 1 ? (floor(slot.size.width) > 0 ? slot.size.width : 0) : floor((slot.size.width - totalGaps) / CGFloat(count))
    guard colW.isFinite, colW > 0 else { return [] }
    return buildColumns(in: slot, count: count, colW: colW, minGap: columnGap) ?? []
  }

  static func ribbonColumns(in slot: CGRect, minWidths: [CGFloat], gap: CGFloat = StageLayout.columnGap, minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth) -> [CGRect]? {
    guard !minWidths.isEmpty, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0,
          gap.isFinite, gap >= 0, minColumnWidth.isFinite, minColumnWidth >= 0, minWidths.allSatisfy(\.isFinite) else { return nil }
    let n = minWidths.count, reqW = max(max(1, minColumnWidth), minWidths.reduce(CGFloat(0)) { max($0, ceil(max(0, $1))) })
    let totalGaps = gap * CGFloat(n - 1)
    guard totalGaps.isFinite, slot.size.width >= totalGaps else { return nil }
    let colW = n == 1 ? (floor(slot.size.width) > 0 ? slot.size.width : 0) : floor((slot.size.width - totalGaps) / CGFloat(n))
    guard colW.isFinite, colW >= reqW, colW > 0 else { return nil }
    return buildColumns(in: slot, count: n, colW: colW, minGap: gap)
  }

  static func fitRibbonColumnsZeroOverlap(in slot: CGRect, minWidths: [CGFloat], minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth) -> [CGRect]? {
    ribbonColumns(in: slot, minWidths: minWidths, gap: columnGap, minColumnWidth: minColumnWidth)
  }

  static func backdropLocalRects(_ rects: [CGRect], in visible: CGRect) -> [CGRect] {
    guard isFiniteRect(visible) else { return [] }
    let v = visible.standardized
    return rects.map { let s = isFiniteRect($0) ? $0.standardized : .zero; return CGRect(x: s.minX - v.minX, y: v.maxY - s.maxY, width: s.width, height: s.height) }
  }

  static func clampPopupRect(_ rect: CGRect, into safeRect: CGRect, stageBounds: CGRect) -> CGRect {
    let fallback = isFiniteRect(rect) ? rect.standardized : .zero
    guard isFiniteRect(safeRect) else { return fallback }
    let safe = safeRect.standardized
    guard safe.width > 0, safe.height > 0 else { return fallback }
    let r = isFiniteRect(rect) ? rect.standardized : CGRect(origin: safe.origin, size: .zero)
    let stage = isFiniteRect(stageBounds) ? stageBounds.standardized : safe
    let tw = min(r.width, safe.width), th = min(r.height, safe.height)
    if !stage.contains(CGPoint(x: r.midX, y: r.midY)) {
      return CGRect(x: safe.minX + floor(max(0, (safe.width - tw) * 0.5)), y: safe.minY + floor(max(0, (safe.height - th) * 0.5)), width: tw, height: th)
    }
    let x = max(safe.minX, min(max(safe.minX, safe.maxX - tw), r.minX))
    let y = r.height > safe.height ? safe.minY : max(safe.minY, min(max(safe.minY, safe.maxY - th), r.minY))
    return CGRect(x: x, y: y, width: tw, height: th)
  }

  static func resolveStageDisplayID(
    available: [StageDisplayDescriptor], preferredKey: String, preferredNameFallback: String = "",
    pinnedDisplayID: UInt32?, mainWindowDisplayID: UInt32?, activeMainDisplayID: UInt32?
  ) -> UInt32? {
    guard !available.isEmpty else { return nil }
    if let m = matchPreferredDisplay(available: available, preferredKey: preferredKey, preferredNameFallback: preferredNameFallback) { return m.id }
    for cid in [pinnedDisplayID, mainWindowDisplayID, activeMainDisplayID] {
      if let id = cid, available.contains(where: { $0.id == id }) { return id }
    }
    return available.first?.id
  }

  static func matchPreferredDisplay(available: [StageDisplayDescriptor], preferredKey: String, preferredNameFallback: String = "") -> StageDisplayDescriptor? {
    guard !preferredKey.isEmpty, !available.isEmpty else { return nil }
    if let exact = available.first(where: { $0.persistenceKey == preferredKey }) { return exact }
    if preferredKey.hasPrefix("id:"), let rawId = UInt32(preferredKey.dropFirst(3)), let byId = available.first(where: { $0.id == rawId }) { return byId }
    if !preferredNameFallback.isEmpty {
      let matches = available.filter { $0.rawName == preferredNameFallback }
      if matches.count == 1 { return matches[0] }
    }
    return nil
  }

  static func nextStageDisplayID(available: [StageDisplayDescriptor], currentDisplayID: UInt32?) -> UInt32? {
    guard available.count >= 2 else { return nil }
    if let cur = currentDisplayID, let idx = available.firstIndex(where: { $0.id == cur }) { return available[(idx + 1) % available.count].id }
    return available.first?.id
  }

  static func isForeignWindowInStage(windowRect: CGRect?, stageBounds: CGRect?) -> Bool {
    guard let windowRect, let stageBounds else { return true }
    guard isFiniteRect(windowRect), isFiniteRect(stageBounds) else { return false }
    let inter = stageBounds.standardized.intersection(windowRect.standardized)
    return !inter.isNull && inter.width > 12 && inter.height > 12
  }

  static func isCrossDisplayMove(fromDisplayID: UInt32?, toDisplayID: UInt32?, fromCenter: CGPoint, toCenter: CGPoint) -> Bool {
    if let f = fromDisplayID, let t = toDisplayID { return f != t }
    guard fromCenter.x.isFinite, fromCenter.y.isFinite, toCenter.x.isFinite, toCenter.y.isFinite else { return false }
    return abs(fromCenter.x - toCenter.x) > 700 || abs(fromCenter.y - toCenter.y) > 450
  }
}

struct StageDisplayDescriptor: Equatable, Identifiable {
  let id: UInt32; let name, rawName, hardwareKey: String; let widthPt, heightPt: Int; let isPrimary: Bool
  var persistenceKey: String { hardwareKey.isEmpty ? "id:\(id)" : "hw:\(hardwareKey)" }
  var displayLabel: String { "\(name)（\(isPrimary ? "主屏" : "副屏") · \(widthPt)×\(heightPt)）" }
}
