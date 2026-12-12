import CoreGraphics
import Foundation

/// Pure perimeter stage geometry & multi-display resolution (AppKit Y-up unless noted).
struct StageLayout: Equatable {
  static let outerPad: CGFloat = 0, margin: CGFloat = 0, gap: CGFloat = 0, barGap: CGFloat = 0, columnGap: CGFloat = 6, drawerGap: CGFloat = 4
  static let singleRowTopBarHeight: CGFloat = 44, twoRowTopBarHeight: CGFloat = 44, topBarHeight: CGFloat = 44
  static let leftRailWidth: CGFloat = 74, rightDrawerWidth: CGFloat = 266, ribbonScrollBarHeight: CGFloat = 44, ribbonScrollBarGap: CGFloat = 0
  static let minSlotWidth: CGFloat = 360, minSlotHeight: CGFloat = 240, minRibbonColumnWidth: CGFloat = 240, minManageableWindowWidth: CGFloat = 160, minManageableWindowHeight: CGFloat = 110

  static func isManageableWindowSize(width: CGFloat, height: CGFloat) -> Bool { width.isFinite && height.isFinite && width >= minManageableWindowWidth && height >= minManageableWindowHeight }
  static func effectiveTopBarHeight(showQuota: Bool, showMarquee: Bool) -> CGFloat { _ = (showQuota, showMarquee); return topBarHeight }
  static func unifiedShellFrame(for visible: CGRect) -> CGRect { guard isFiniteRect(visible), visible.width > 0, visible.height > 0 else { return .zero }; return visible.standardized }
  var topBar, leftRail, rightDrawer, ribbonScrollBar, stageSlot: CGRect
  var showsLeftRail, showsRightDrawer, showsRibbonScrollBar: Bool

  static func isFiniteRect(_ r: CGRect) -> Bool { !r.isNull && !r.isInfinite && r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite && r.minX.isFinite && r.minY.isFinite && r.maxX.isFinite && r.maxY.isFinite }
  private static func trimSpan(_ origin: CGFloat, _ span: CGFloat, limit: CGFloat, minGap: CGFloat, minStep: CGFloat) -> CGFloat {
    var s = span, k = 0; while s > 0 && limit - (origin + s) < minGap && k < 4 { s = max(0, s - max(minStep, max(s.ulp, max(origin.ulp, (origin + s).ulp)))); k += 1 }
    return (s > 0 && limit - (origin + s) < minGap) ? 0 : s
  }

  static func compute(visible: CGRect, hasRightDrawer: Bool, topBarHeight: CGFloat = StageLayout.topBarHeight) -> StageLayout {
    guard isFiniteRect(visible) else { return StageLayout(topBar: .zero, leftRail: .zero, rightDrawer: .zero, ribbonScrollBar: .zero, stageSlot: .zero, showsLeftRail: false, showsRightDrawer: false, showsRibbonScrollBar: false) }
    let v = visible.standardized, reqTopH = (topBarHeight.isFinite && topBarHeight >= 0) ? topBarHeight : StageLayout.topBarHeight
    let availW = max(0, v.width - outerPad * 2), availH = max(0, v.height - outerPad * 2)
    let topH = min(reqTopH, availH), topBar = CGRect(x: v.minX + outerPad, y: v.maxY - outerPad - topH, width: availW, height: topH)
    let botY = v.minY + outerPad, botH = trimSpan(botY, min(ribbonScrollBarHeight, max(0, topBar.minY - botY)), limit: topBar.minY, minGap: 0, minStep: 0)
    let ribbonScrollBar = CGRect(x: v.minX + outerPad, y: botY, width: availW, height: botH)
    let rawSlotY = ribbonScrollBar.maxY + ribbonScrollBarGap, rawSlotH = max(0, topBar.minY - barGap - rawSlotY)
    let slotY = rawSlotH > 0 ? rawSlotY : min(rawSlotY, topBar.minY), slotH = trimSpan(slotY, rawSlotH, limit: topBar.minY, minGap: barGap, minStep: barGap)
    let canShowDrawer = hasRightDrawer && availW >= rightDrawerWidth + drawerGap, drawerW = canShowDrawer ? rightDrawerWidth : min(rightDrawerWidth, availW)
    let rightDrawer = CGRect(x: v.maxX - outerPad - drawerW, y: slotY, width: drawerW, height: slotH), slotX = v.minX + outerPad
    let rawSlotW = canShowDrawer ? max(0, rightDrawer.minX - drawerGap - slotX) : availW
    let slotW = canShowDrawer ? trimSpan(slotX, rawSlotW, limit: rightDrawer.minX, minGap: drawerGap, minStep: drawerGap * 1e-12) : rawSlotW
    return StageLayout(topBar: topBar, leftRail: .zero, rightDrawer: rightDrawer, ribbonScrollBar: ribbonScrollBar, stageSlot: CGRect(x: slotX, y: slotY, width: slotW, height: slotH), showsLeftRail: false, showsRightDrawer: canShowDrawer, showsRibbonScrollBar: true)
  }

  static func validColumns(_ cols: [CGRect], in slot: CGRect, minGap: CGFloat = 0) -> [CGRect]? {
    guard !cols.isEmpty, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0, minGap.isFinite, minGap >= 0,
          cols.allSatisfy({ isFiniteRect($0) && $0.size.width > 0 && $0.size.height > 0 &&
            $0.minY >= slot.minY && $0.maxY <= slot.maxY }), cols.first!.minX >= slot.minX, cols.last!.maxX <= slot.maxX else { return nil }
    for (a, b) in zip(cols, cols.dropFirst()) { let g = b.minX - a.maxX; if !g.isFinite || g < minGap || b.minX <= a.minX { return nil } }; return cols
  }
  private static func buildColumns(in slot: CGRect, count: Int, colW: CGFloat, minGap: CGFloat) -> [CGRect]? {
    guard count > 0, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0, colW.isFinite, colW > 0, minGap.isFinite, minGap >= 0 else { return nil }
    if count == 1 { return validColumns([CGRect(x: slot.minX, y: slot.minY, width: colW, height: slot.size.height)], in: slot, minGap: minGap) }
    let n = CGFloat(count), used = colW * n; guard used.isFinite, used <= slot.size.width else { return nil }
    let actualGap = max(minGap, floor((slot.size.width - used) / (n - 1))); guard actualGap.isFinite else { return nil }
    var cols: [CGRect] = []; cols.reserveCapacity(count)
    for i in 0..<count {
      let pinned = slot.maxX - colW
      let x = (i == count - 1 && pinned.isFinite && pinned >= slot.minX && pinned + colW <= slot.maxX && pinned - cols[i - 1].maxX >= minGap) ? pinned : (slot.minX + CGFloat(i) * (colW + actualGap))
      cols.append(CGRect(x: x, y: slot.minY, width: colW, height: slot.size.height))
    }
    return validColumns(cols, in: slot, minGap: minGap)
  }
  static func ribbonColumns(in slot: CGRect, count: Int) -> [CGRect] {
    guard count > 0, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0 else { return [] }
    let totalGaps = columnGap * CGFloat(count - 1); guard totalGaps.isFinite, slot.size.width > totalGaps else { return [] }
    let colW = count == 1 ? (floor(slot.size.width) > 0 ? slot.size.width : 0) : floor((slot.size.width - totalGaps) / CGFloat(count))
    guard colW.isFinite, colW > 0 else { return [] }; return buildColumns(in: slot, count: count, colW: colW, minGap: columnGap) ?? []
  }
  static func ribbonColumns(in slot: CGRect, minWidths: [CGFloat], gap: CGFloat = StageLayout.columnGap, minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth) -> [CGRect]? {
    guard !minWidths.isEmpty, isFiniteRect(slot), slot.size.width > 0, slot.size.height > 0, gap.isFinite, gap >= 0, minColumnWidth.isFinite, minColumnWidth >= 0, minWidths.allSatisfy(\.isFinite) else { return nil }
    let n = minWidths.count, reqW = max(max(1, minColumnWidth), minWidths.reduce(CGFloat(0)) { max($0, ceil(max(0, $1))) }), totalGaps = gap * CGFloat(n - 1)
    guard totalGaps.isFinite, slot.size.width >= totalGaps else { return nil }
    let colW = n == 1 ? (floor(slot.size.width) > 0 ? slot.size.width : 0) : floor((slot.size.width - totalGaps) / CGFloat(n))
    guard colW.isFinite, colW >= reqW, colW > 0 else { return nil }; return buildColumns(in: slot, count: n, colW: colW, minGap: gap)
  }
  static func fitRibbonColumnsZeroOverlap(in slot: CGRect, minWidths: [CGFloat], minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth) -> [CGRect]? { ribbonColumns(in: slot, minWidths: minWidths, gap: columnGap, minColumnWidth: minColumnWidth) }
  static func backdropLocalRects(_ rects: [CGRect], in visible: CGRect) -> [CGRect] {
    guard isFiniteRect(visible) else { return [] }; let v = visible.standardized
    return rects.map { let s = isFiniteRect($0) ? $0.standardized : .zero; return CGRect(x: s.minX - v.minX, y: v.maxY - s.maxY, width: s.width, height: s.height) }
  }

  static func clampPopupRect(_ rect: CGRect, into safeRect: CGRect, stageBounds: CGRect) -> CGRect {
    let fb = isFiniteRect(rect) ? rect.standardized : .zero; guard isFiniteRect(safeRect) else { return fb }
    let safe = safeRect.standardized; guard safe.width > 0, safe.height > 0 else { return fb }
    let r = isFiniteRect(rect) ? rect.standardized : CGRect(origin: safe.origin, size: .zero), stage = isFiniteRect(stageBounds) ? stageBounds.standardized : safe
    let tw = min(r.width, safe.width), th = min(r.height, safe.height)
    if !stage.contains(CGPoint(x: r.midX, y: r.midY)) { return CGRect(x: safe.minX + floor(max(0, (safe.width - tw) * 0.5)), y: safe.minY + floor(max(0, (safe.height - th) * 0.5)), width: tw, height: th) }
    return CGRect(x: max(safe.minX, min(max(safe.minX, safe.maxX - tw), r.minX)), y: r.height > safe.height ? safe.minY : max(safe.minY, min(max(safe.minY, safe.maxY - th), r.minY)), width: tw, height: th)
  }

  /// Aspect-preserving media lightbox clamp (`INV-061`): identity in `safeRect`, pure 2D translation when fitting, proportional downscale (`scale < 1`) when larger.
  static func clampMediaLightboxRect(_ rect: CGRect, safeRect: CGRect) -> CGRect {
    let validR = isFiniteRect(rect), fb = validR ? rect.standardized : .zero; guard isFiniteRect(safeRect) else { return fb }
    let safe = safeRect.standardized; guard safe.width > 0, safe.height > 0 else { return validR ? fb : CGRect(origin: safe.origin, size: .zero) }
    guard validR else { return CGRect(origin: safe.origin, size: .zero) }; let r = fb
    if r.width <= 0 || r.height <= 0 { return CGRect(x: max(safe.minX, min(safe.maxX, r.minX)), y: max(safe.minY, min(safe.maxY, r.minY)), width: 0, height: 0) }
    if r.minX >= safe.minX && r.maxX <= safe.maxX && r.minY >= safe.minY && r.maxY <= safe.maxY { return r }
    if r.width <= safe.width && r.height <= safe.height {
      var x = max(safe.minX, min(max(safe.minX, safe.maxX - r.width), r.minX)), y = max(safe.minY, min(max(safe.minY, safe.maxY - r.height), r.minY))
      if x + r.width > safe.maxX && x > safe.minX { x = max(safe.minX, x.nextDown) }; if y + r.height > safe.maxY && y > safe.minY { y = max(safe.minY, y.nextDown) }
      return CGRect(x: x, y: y, width: r.width, height: r.height)
    }
    let scale = min(safe.width / r.width, safe.height / r.height), rawW = r.width * scale, rawH = r.height * scale
    var w = min(safe.width, rawW >= 1 ? floor(rawW) : max(0, rawW)), h = min(safe.height, rawH >= 1 ? floor(rawH) : max(0, rawH))
    var x = max(safe.minX, min(max(safe.minX, safe.maxX - w), safe.minX + floor(max(0, (safe.width - w) * 0.5))))
    var y = max(safe.minY, min(max(safe.minY, safe.maxY - h), safe.minY + floor(max(0, (safe.height - h) * 0.5))))
    if x + w > safe.maxX { if x > safe.minX { x = max(safe.minX, x.nextDown) }; if x + w > safe.maxX { w = max(0, safe.maxX - x) } }
    if y + h > safe.maxY { if y > safe.minY { y = max(safe.minY, y.nextDown) }; if y + h > safe.maxY { h = max(0, safe.maxY - y) } }
    let out = CGRect(x: x, y: y, width: w, height: h); return isFiniteRect(out) ? out : CGRect(origin: safe.origin, size: .zero)
  }

  static func resolveStageDisplayID(available: [StageDisplayDescriptor], preferredKey: String, preferredNameFallback: String = "", pinnedDisplayID: UInt32?, mainWindowDisplayID: UInt32?, activeMainDisplayID: UInt32?) -> UInt32? {
    guard !available.isEmpty else { return nil }
    if let m = matchPreferredDisplay(available: available, preferredKey: preferredKey, preferredNameFallback: preferredNameFallback) { return m.id }
    return [pinnedDisplayID, mainWindowDisplayID, activeMainDisplayID].compactMap { $0 }.first { id in available.contains { $0.id == id } } ?? available.first?.id
  }
  static func matchPreferredDisplay(available: [StageDisplayDescriptor], preferredKey: String, preferredNameFallback: String = "") -> StageDisplayDescriptor? {
    guard !preferredKey.isEmpty, !available.isEmpty else { return nil }
    if let exact = available.first(where: { $0.persistenceKey == preferredKey }) { return exact }
    if preferredKey.hasPrefix("id:"), let rawId = UInt32(preferredKey.dropFirst(3)), let byId = available.first(where: { $0.id == rawId }) { return byId }
    if !preferredNameFallback.isEmpty { let m = available.filter { $0.rawName == preferredNameFallback }; if m.count == 1 { return m[0] } }; return nil
  }
  static func nextStageDisplayID(available: [StageDisplayDescriptor], currentDisplayID: UInt32?) -> UInt32? {
    guard available.count >= 2 else { return nil }; return currentDisplayID.flatMap { c in available.firstIndex { $0.id == c } }.map { available[($0 + 1) % available.count].id } ?? available.first?.id
  }
  static func isForeignWindowInStage(windowRect: CGRect?, stageBounds: CGRect?) -> Bool {
    guard let windowRect, let stageBounds else { return true }; guard isFiniteRect(windowRect), isFiniteRect(stageBounds) else { return false }
    let inter = stageBounds.standardized.intersection(windowRect.standardized); return !inter.isNull && inter.width > 12 && inter.height > 12
  }
  static func isCrossDisplayMove(fromDisplayID: UInt32?, toDisplayID: UInt32?, fromCenter: CGPoint, toCenter: CGPoint) -> Bool {
    if let f = fromDisplayID, let t = toDisplayID { return f != t }
    return fromCenter.x.isFinite && fromCenter.y.isFinite && toCenter.x.isFinite && toCenter.y.isFinite && (abs(fromCenter.x - toCenter.x) > 700 || abs(fromCenter.y - toCenter.y) > 450)
  }
}

struct StageDisplayDescriptor: Equatable, Identifiable {
  let id: UInt32; let name, rawName, hardwareKey: String; let widthPt, heightPt: Int; let isPrimary: Bool
  var persistenceKey: String { hardwareKey.isEmpty ? "id:\(id)" : "hw:\(hardwareKey)" }
  var displayLabel: String { "\(name)（\(isPrimary ? "主屏" : "副屏") · \(widthPt)×\(heightPt)）" }
}

/// Monotonic Z-order transition action for `StageBackdropWindow` (`INV-066` / `BUG-119` / `BUG-120`).
enum BackdropTransitionAction: Equatable, Sendable {
  case keepCurrent
  case anchorBelowWindow(CGWindowID)
  case orderBackSafely
  case deferUntilTargetsRaised
}

/// Pure monotonic backdrop Z-order policy: when any surviving stage target or newly opened
/// pending window exists, NEVER hoist backdrop (`orderFrontRegardless`) before targets are raised.
enum MonotonicBackdropPolicy {
  static func preTileAction(
    entering: Bool,
    backdropVisible: Bool,
    hasSurvivingTargets: Bool,
    hasPendingTargets: Bool,
    mainWindowId: CGWindowID?,
    lowestVisibleTargetId: CGWindowID?
  ) -> BackdropTransitionAction {
    if entering, let mWid = mainWindowId, mWid > 0 {
      return .anchorBelowWindow(mWid)
    }
    if hasSurvivingTargets || hasPendingTargets {
      if backdropVisible { return .keepCurrent }
      if let low = lowestVisibleTargetId, low > 0 { return .anchorBelowWindow(low) }
      return .orderBackSafely
    }
    if let mWid = mainWindowId, mWid > 0 {
      return .anchorBelowWindow(mWid)
    }
    return backdropVisible ? .keepCurrent : .orderBackSafely
  }

  static func reconcileAction(
    backdropVisible: Bool,
    anyTargetBelowBackdrop: Bool,
    anyForeignAboveBackdrop: Bool,
    allTargetsPresent: Bool,
    lowestProtectedWindowId: CGWindowID?,
    allProtectedAboveForeign: Bool
  ) -> BackdropTransitionAction {
    if backdropVisible && !anyTargetBelowBackdrop && !anyForeignAboveBackdrop && allTargetsPresent {
      return .keepCurrent
    }
    if allTargetsPresent, allProtectedAboveForeign, let low = lowestProtectedWindowId, low > 0 {
      return .anchorBelowWindow(low)
    }
    if anyTargetBelowBackdrop || !backdropVisible {
      if let low = lowestProtectedWindowId, low > 0 { return .anchorBelowWindow(low) }
      return .orderBackSafely
    }
    return .deferUntilTargetsRaised
  }

  static func postRaiseAnchorAction(lowestProtectedWindowId: CGWindowID?) -> BackdropTransitionAction {
    if let low = lowestProtectedWindowId, low > 0 {
      return .anchorBelowWindow(low)
    }
    return .orderBackSafely
  }
}

/// Pure per-panel visual state snapshot for zero-redundancy OS mutation diffing (`INV-067` / `BUG-123`).
struct PanelVisualState: Equatable, Sendable {
  var frame: CGRect
  var level: Int
  var alpha: Double
  var ignoresMouseEvents: Bool
  var isVisible: Bool
  var backgroundColorTag: Int

  static func sanitized(
    frame: CGRect,
    level: Int = 0,
    alpha: Double = 1.0,
    ignoresMouseEvents: Bool = false,
    isVisible: Bool = false,
    backgroundColorTag: Int = 0
  ) -> PanelVisualState {
    let safeFrame = StageLayout.isFiniteRect(frame) ? frame.standardized : .zero
    let safeAlpha = alpha.isFinite ? min(1.0, max(0.0, alpha)) : 1.0
    return PanelVisualState(
      frame: safeFrame,
      level: level,
      alpha: safeAlpha,
      ignoresMouseEvents: ignoresMouseEvents,
      isVisible: isVisible,
      backgroundColorTag: backgroundColorTag
    )
  }
}

/// Fine-grained panel diff flags; `needsUpdate == false` guarantees 0 OS calls when `prev == next`.
struct PanelVisualDiff: Equatable, Sendable {
  let frameChanged: Bool
  let levelChanged: Bool
  let alphaChanged: Bool
  let ignoresMouseChanged: Bool
  let visibilityChanged: Bool
  let backgroundChanged: Bool
  var needsUpdate: Bool {
    frameChanged || levelChanged || alphaChanged || ignoresMouseChanged || visibilityChanged || backgroundChanged
  }
  static let noChange = PanelVisualDiff(
    frameChanged: false, levelChanged: false, alphaChanged: false,
    ignoresMouseChanged: false, visibilityChanged: false, backgroundChanged: false
  )
}

/// Pure per-panel diff cache (`INV-067`): returns `needsUpdate == false` whenever `prev == next`.
struct PanelFrameDiffCache<Key: Hashable & Sendable>: Equatable, Sendable {
  private var states: [Key: PanelVisualState] = [:]
  var count: Int { states.count }
  func state(for key: Key) -> PanelVisualState? { states[key] }

  func diff(for key: Key, next: PanelVisualState) -> PanelVisualDiff {
    let cleanNext = PanelVisualState.sanitized(frame: next.frame, level: next.level, alpha: next.alpha, ignoresMouseEvents: next.ignoresMouseEvents, isVisible: next.isVisible, backgroundColorTag: next.backgroundColorTag)
    guard let prev = states[key] else {
      return PanelVisualDiff(
        frameChanged: true, levelChanged: true, alphaChanged: true,
        ignoresMouseChanged: true, visibilityChanged: true, backgroundChanged: true
      )
    }
    if prev == cleanNext { return .noChange }
    return PanelVisualDiff(
      frameChanged: prev.frame != cleanNext.frame,
      levelChanged: prev.level != cleanNext.level,
      alphaChanged: abs(prev.alpha - cleanNext.alpha) > 0.001,
      ignoresMouseChanged: prev.ignoresMouseEvents != cleanNext.ignoresMouseEvents,
      visibilityChanged: prev.isVisible != cleanNext.isVisible,
      backgroundChanged: prev.backgroundColorTag != cleanNext.backgroundColorTag
    )
  }

  @discardableResult
  mutating func commit(_ next: PanelVisualState, for key: Key) -> PanelVisualDiff {
    let cleanNext = PanelVisualState.sanitized(frame: next.frame, level: next.level, alpha: next.alpha, ignoresMouseEvents: next.ignoresMouseEvents, isVisible: next.isVisible, backgroundColorTag: next.backgroundColorTag)
    let d = diff(for: key, next: cleanNext)
    if d.needsUpdate { states[key] = cleanNext }
    return d
  }

  mutating func invalidate(_ key: Key) { states.removeValue(forKey: key) }
  mutating func removeAll() { states.removeAll() }
}

/// Monotonic generation guard ensuring `animateOut(fadeGen)` 0.30s fallback closures NEVER hide a reopened panel (`showGen > fadeGen`, `INV-067`).
/// Uses a non-resetting monotonic `nextSeq` + active-fade tracking so `reset`/`removeAll` can NEVER cause ABA generation reuse.
struct PanelFadeGuard<Key: Hashable & Sendable>: Equatable, Sendable {
  private var generations: [Key: UInt64] = [:]
  private var activeFadeGenerations: [Key: UInt64] = [:]
  private var nextSeq: UInt64 = 1

  func currentGeneration(for key: Key) -> UInt64 { generations[key] ?? 0 }

  private mutating func allocateSequence() -> UInt64 {
    let seq = nextSeq
    nextSeq = seq &+ 1
    if nextSeq == 0 { nextSeq = 1 }
    return seq
  }

  @discardableResult
  mutating func markShown(_ key: Key) -> UInt64 {
    let seq = allocateSequence()
    generations[key] = seq
    activeFadeGenerations.removeValue(forKey: key)
    return seq
  }

  @discardableResult
  mutating func beginFadeOut(_ key: Key) -> UInt64 {
    let seq = allocateSequence()
    generations[key] = seq
    activeFadeGenerations[key] = seq
    return seq
  }

  func canHide(_ key: Key, fadeGeneration: UInt64) -> Bool {
    guard fadeGeneration > 0 else { return false }
    return activeFadeGenerations[key] == fadeGeneration && generations[key] == fadeGeneration
  }

  mutating func reset(_ key: Key) {
    generations.removeValue(forKey: key)
    activeFadeGenerations.removeValue(forKey: key)
  }

  mutating func removeAll() {
    generations.removeAll()
    activeFadeGenerations.removeAll()
  }
}
