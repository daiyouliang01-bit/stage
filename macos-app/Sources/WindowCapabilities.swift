import CoreGraphics
import Foundation

/// OS-probed resizability and size-constraint hints fed into `WindowCapabilities.observeActualFrame`.
struct ResizableHint: Equatable, Sendable {
  var resizableW: Bool? = nil, resizableH: Bool? = nil
  var minW: CGFloat? = nil, minH: CGFloat? = nil, maxW: CGFloat? = nil, maxH: CGFloat? = nil
  var accessDenied: Bool = false
  static let unknown = ResizableHint(), fixed = ResizableHint(resizableW: false, resizableH: false)
  static let accessDeniedHint = ResizableHint(resizableW: false, resizableH: false, accessDenied: true)
  static func resizable(_ w: Bool, _ h: Bool) -> ResizableHint { ResizableHint(resizableW: w, resizableH: h) }
}

enum FrameObservationOutcome: String, Codable, Equatable, Sendable { case settled, updated, convergedByBound }
enum WindowRole: String, Codable, Equatable, Sendable { case main, sheet, popup, utility }

struct AdaptiveColumnPlan: Equatable, Sendable {
  let effectiveCols: Int; let degraded: Bool; let columnSlots: [CGRect]; let fittedRects: [CGRect]
  static let empty = AdaptiveColumnPlan(effectiveCols: 0, degraded: false, columnSlots: [], fittedRects: [])
}

/// Learned geometric capabilities & Lyapunov-convergent anti-oscillation state (`INV-036/037/047/049`).
struct WindowCapabilities: Codable, Equatable, Sendable {
  static let maxUnsettledObservations = 3, defaultSettleTolerance: CGFloat = 6, maxGridStepPx: CGFloat = 32
  static let minPopupWidth: CGFloat = 120, minPopupHeight: CGFloat = 80, maxSaneDimension: CGFloat = 32_768
  var resizableW = true, resizableH = true
  var minW: CGFloat? = nil, minH: CGFloat? = nil, maxW: CGFloat? = nil, maxH: CGFloat? = nil
  var fixedW: CGFloat? = nil, fixedH: CGFloat? = nil, aspectRatio: CGFloat? = nil
  var gridStepW: CGFloat? = nil, gridStepH: CGFloat? = nil, gridBaseW: CGFloat? = nil, gridBaseH: CGFloat? = nil
  var settleTolerance: CGFloat = defaultSettleTolerance
  var consecutiveMismatches = 0, converged = false, observationCount = 0, accessDenied = false
  private var lastActualW: CGFloat? = nil, lastActualH: CGFloat? = nil, lastRequestedW: CGFloat? = nil, lastRequestedH: CGFloat? = nil

  init(
    resizableW: Bool = true, resizableH: Bool = true,
    minW: CGFloat? = nil, minH: CGFloat? = nil, maxW: CGFloat? = nil, maxH: CGFloat? = nil,
    fixedW: CGFloat? = nil, fixedH: CGFloat? = nil, aspectRatio: CGFloat? = nil,
    gridStepW: CGFloat? = nil, gridStepH: CGFloat? = nil, gridBaseW: CGFloat? = nil, gridBaseH: CGFloat? = nil,
    settleTolerance: CGFloat = defaultSettleTolerance,
    consecutiveMismatches: Int = 0, converged: Bool = false, observationCount: Int = 0, accessDenied: Bool = false
  ) {
    self.resizableW = resizableW; self.resizableH = resizableH
    self.minW = minW; self.minH = minH; self.maxW = maxW; self.maxH = maxH
    self.fixedW = fixedW; self.fixedH = fixedH; self.aspectRatio = aspectRatio
    self.gridStepW = gridStepW; self.gridStepH = gridStepH; self.gridBaseW = gridBaseW; self.gridBaseH = gridBaseH
    self.settleTolerance = settleTolerance
    self.consecutiveMismatches = consecutiveMismatches; self.converged = converged
    self.observationCount = observationCount; self.accessDenied = accessDenied
  }

  private enum CodingKeys: String, CodingKey {
    case resizableW, resizableH, minW, minH, maxW, maxH, fixedW, fixedH, aspectRatio
    case gridStepW, gridStepH, gridBaseW, gridBaseH, settleTolerance
    case consecutiveMismatches, converged, observationCount, accessDenied
    case lastActualW, lastActualH, lastRequestedW, lastRequestedH
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    resizableW = try c.decodeIfPresent(Bool.self, forKey: .resizableW) ?? true
    resizableH = try c.decodeIfPresent(Bool.self, forKey: .resizableH) ?? true
    minW = try c.decodeIfPresent(CGFloat.self, forKey: .minW)
    minH = try c.decodeIfPresent(CGFloat.self, forKey: .minH)
    maxW = try c.decodeIfPresent(CGFloat.self, forKey: .maxW)
    maxH = try c.decodeIfPresent(CGFloat.self, forKey: .maxH)
    fixedW = try c.decodeIfPresent(CGFloat.self, forKey: .fixedW)
    fixedH = try c.decodeIfPresent(CGFloat.self, forKey: .fixedH)
    aspectRatio = try c.decodeIfPresent(CGFloat.self, forKey: .aspectRatio)
    gridStepW = try c.decodeIfPresent(CGFloat.self, forKey: .gridStepW)
    gridStepH = try c.decodeIfPresent(CGFloat.self, forKey: .gridStepH)
    gridBaseW = try c.decodeIfPresent(CGFloat.self, forKey: .gridBaseW)
    gridBaseH = try c.decodeIfPresent(CGFloat.self, forKey: .gridBaseH)
    settleTolerance = try c.decodeIfPresent(CGFloat.self, forKey: .settleTolerance) ?? Self.defaultSettleTolerance
    consecutiveMismatches = try c.decodeIfPresent(Int.self, forKey: .consecutiveMismatches) ?? 0
    converged = try c.decodeIfPresent(Bool.self, forKey: .converged) ?? false
    observationCount = try c.decodeIfPresent(Int.self, forKey: .observationCount) ?? 0
    accessDenied = try c.decodeIfPresent(Bool.self, forKey: .accessDenied) ?? false
    lastActualW = try c.decodeIfPresent(CGFloat.self, forKey: .lastActualW)
    lastActualH = try c.decodeIfPresent(CGFloat.self, forKey: .lastActualH)
    lastRequestedW = try c.decodeIfPresent(CGFloat.self, forKey: .lastRequestedW)
    lastRequestedH = try c.decodeIfPresent(CGFloat.self, forKey: .lastRequestedH)
  }

  private static func cleanPos(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } }
  private static func cleanAspect(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 >= 0.05 && $0 <= 20) ? $0 : nil } }
  private static func cleanGridStep(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 >= 2 && $0 <= 64) ? $0 : nil } }
  private static func cleanGridBase(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 >= 0 && $0 <= 4096) ? $0 : nil } }
  private static func cleanTol(_ v: CGFloat) -> CGFloat { (v.isFinite && v >= 1) ? min(64, v) : defaultSettleTolerance }
  fileprivate static func positiveMod(_ a: CGFloat, _ step: CGFloat) -> CGFloat {
    guard a.isFinite, step.isFinite, step > 0 else { return 0 }
    let r = a.truncatingRemainder(dividingBy: step), p = r < 0 ? r + step : r
    return (p.isFinite && p < step) ? p : 0
  }
  fileprivate static func clampSpanInside(origin: CGFloat, span: CGFloat, maxEdge: CGFloat) -> CGFloat {
    guard span.isFinite, span > 0 else { return 0 }
    if (origin + span).isFinite && origin + span <= maxEdge { return span }
    var s = min(max(0, span), max(0, maxEdge - origin))
    guard s.isFinite, s > 0 else { return 0 }
    for _ in 0..<4 { if origin + s <= maxEdge { return s }; s = s.nextDown; if !s.isFinite || s <= 0 { return 0 } }
    return (origin + s <= maxEdge) ? s : 0
  }

  /// Exact zero-epsilon bitwise-idempotent maximum enclosed grid snap (`BUG-088` / `INV-049`).
  fileprivate static func snapGrid(limit: CGFloat, lb: CGFloat, base: CGFloat, step: CGFloat) -> CGFloat {
    guard limit.isFinite, limit > 0, step.isFinite, step >= 2 else { return limit }
    let b = (base.isFinite && base >= 0) ? base : 0
    guard limit >= b else { return limit }
    var k = max(0, floor((limit - b) / step))
    guard k.isFinite else { return limit }
    var upIter = 0
    while (k + 1) > k && (b + (k + 1) * step) <= limit && upIter < 4 { k += 1; upIter += 1 }
    var downIter = 0
    while k > 0 && (b + k * step) > limit && downIter < 4 { k -= 1; downIter += 1 }
    let snapped = b + k * step
    return (snapped.isFinite && snapped <= limit && snapped >= lb && snapped > 0) ? snapped : limit
  }

  /// Strict persistence validation (`INV-047`): rejects NaN/Inf/negative/oversized bounds,
  /// out-of-range aspect/grid/tolerance values, and `accessDenied` records.
  var isPersistentlyValid: Bool {
    if accessDenied { return false }
    let okDim: (CGFloat?) -> Bool = { v in v.map { $0.isFinite && $0 > 0 && $0 <= Self.maxSaneDimension } ?? true }
    guard okDim(minW), okDim(minH), okDim(maxW), okDim(maxH), okDim(fixedW), okDim(fixedH) else { return false }
    if let ar = aspectRatio, !(ar.isFinite && ar >= 0.05 && ar <= 20) { return false }
    if let gs = gridStepW, !(gs.isFinite && gs >= 2 && gs <= 64) { return false }
    if let gs = gridStepH, !(gs.isFinite && gs >= 2 && gs <= 64) { return false }
    if let gb = gridBaseW, !(gb.isFinite && gb >= 0 && gb <= 4096) { return false }
    if let gb = gridBaseH, !(gb.isFinite && gb >= 0 && gb <= 4096) { return false }
    return settleTolerance.isFinite && settleTolerance >= 1 && settleTolerance <= 64
  }

  /// Self-heals stale login/splash window capabilities when a newly materialized main window's live size
  /// contradicts cached `fixedW`/`fixedH`/`minW`/`maxW` bounds (`BUG-101`: e.g. QQ `320x448` login -> `820x580` main).
  /// Preserves genuine fixed-size apps (e.g. Calculator `230x408`) and genuine `minW` apps (e.g. System Settings `740pt`).
  func reconciledWithLiveWindowSize(_ liveSize: CGSize) -> WindowCapabilities {
    guard liveSize.width.isFinite, liveSize.height.isFinite,
          liveSize.width >= StageLayout.minManageableWindowWidth,
          liveSize.height >= StageLayout.minManageableWindowHeight else { return self }
    let tolW = max(24, effectiveToleranceW * 2)
    let tolH = max(24, effectiveToleranceH * 2)
    let contradictsFixedW = fixedW.map { abs(liveSize.width - $0) > tolW } ?? false
    let contradictsFixedH = fixedH.map { abs(liveSize.height - $0) > tolH } ?? false
    let contradictsMinW = minW.map { liveSize.width < $0 - tolW } ?? false
    let contradictsMaxW = maxW.map { liveSize.width > $0 + tolW } ?? false
    let contradictsMinH = minH.map { liveSize.height < $0 - tolH } ?? false
    let contradictsMaxH = maxH.map { liveSize.height > $0 + tolH } ?? false
    if contradictsFixedW || contradictsFixedH || contradictsMinW || contradictsMaxW || contradictsMinH || contradictsMaxH {
      return WindowCapabilities()
    }
    return self
  }

  func sanitized() -> WindowCapabilities {
    let tol = Self.cleanTol(settleTolerance), fw = Self.cleanPos(fixedW), fh = Self.cleanPos(fixedH)
    let (rW, mnW, mxW): (Bool, CGFloat?, CGFloat?) = fw.map { (false, $0, $0) } ?? { let lo = Self.cleanPos(minW), hi = Self.cleanPos(maxW); return (resizableW, lo, (lo != nil && hi != nil && lo! > hi!) ? lo : hi) }()
    let (rH, mnH, mxH): (Bool, CGFloat?, CGFloat?) = fh.map { (false, $0, $0) } ?? { let lo = Self.cleanPos(minH), hi = Self.cleanPos(maxH); return (resizableH, lo, (lo != nil && hi != nil && lo! > hi!) ? lo : hi) }()
    let gsW = Self.cleanGridStep(gridStepW), gsH = Self.cleanGridStep(gridStepH), cm = min(Self.maxUnsettledObservations, max(0, consecutiveMismatches))
    var out = WindowCapabilities(
      resizableW: rW, resizableH: rH, minW: mnW, minH: mnH, maxW: mxW, maxH: mxH, fixedW: fw, fixedH: fh,
      aspectRatio: Self.cleanAspect(aspectRatio), gridStepW: gsW, gridStepH: gsH,
      gridBaseW: gsW != nil ? Self.cleanGridBase(gridBaseW) : nil, gridBaseH: gsH != nil ? Self.cleanGridBase(gridBaseH) : nil,
      settleTolerance: tol, consecutiveMismatches: cm, converged: converged || cm >= Self.maxUnsettledObservations || accessDenied,
      observationCount: max(0, observationCount), accessDenied: accessDenied
    )
    out.lastActualW = Self.cleanPos(lastActualW); out.lastActualH = Self.cleanPos(lastActualH)
    out.lastRequestedW = Self.cleanPos(lastRequestedW); out.lastRequestedH = Self.cleanPos(lastRequestedH)
    return out
  }

  var effectiveMinWidth: CGFloat { let s = sanitized(); return s.fixedW ?? s.minW ?? 0 }
  var effectiveMinHeight: CGFloat { let s = sanitized(); return s.fixedH ?? s.minH ?? 0 }
  /// Covers full single-cell quantization remainder `[0, step)` so terminals never falsely lock `fixedW/H` (`BUG-088`).
  var effectiveToleranceW: CGFloat { let tol = Self.cleanTol(settleTolerance); return Self.cleanGridStep(gridStepW).map { max(tol, $0 + 1) } ?? tol }
  var effectiveToleranceH: CGFloat { let tol = Self.cleanTol(settleTolerance); return Self.cleanGridStep(gridStepH).map { max(tol, $0 + 1) } ?? tol }

  /// Concise Chinese capability badge label (`"固定尺寸"` / `"比例锁定"` / `"网格对齐"` / `"宽窗"`) for bottom-rail hover tooltip (`BUG-090`).
  var constraintBadgeLabel: String? {
    let s = sanitized()
    if s.fixedW != nil || s.fixedH != nil { return "固定尺寸" }
    if s.aspectRatio != nil { return "比例锁定" }
    if s.gridStepW != nil || s.gridStepH != nil { return "网格对齐" }
    if let mw = s.minW, mw > StageLayout.minRibbonColumnWidth { return "宽窗" }
    return nil
  }

  /// Detailed Chinese capability badge with learned dimensions/ratio/grid (`BUG-090`).
  var constraintBadgeText: String? {
    let s = sanitized()
    let px: (CGFloat) -> Int = { v in Int(min(999_999.0, max(0.0, Double(v).rounded()))) }
    if let fw = s.fixedW, let fh = s.fixedH { return "固定尺寸 \(px(fw))×\(px(fh))" }
    if let fw = s.fixedW { return "固定宽 \(px(fw))pt" }
    if let fh = s.fixedH { return "固定高 \(px(fh))pt" }
    if let ar = s.aspectRatio { return "比例锁定 \(Self.formatAspectRatio(ar))" }
    if let gw = s.gridStepW, let gh = s.gridStepH { return "网格对齐 \(px(gw))×\(px(gh))" }
    if let g = s.gridStepW ?? s.gridStepH { return "网格对齐 \(px(g))pt" }
    if let mw = s.minW, mw > StageLayout.minRibbonColumnWidth { return "最小宽 \(px(mw))pt" }
    return nil
  }

  private static func formatAspectRatio(_ ar: CGFloat) -> String {
    let presets: [(CGFloat, String)] = [(16.0 / 9.0, "16:9"), (4.0 / 3.0, "4:3"), (1.0, "1:1"), (9.0 / 16.0, "9:16"), (16.0 / 10.0, "16:10"), (21.0 / 9.0, "21:9")]
    for (v, label) in presets where abs(ar - v) / v <= 0.03 { return label }
    return String(format: "%.2f", Double(ar))
  }

  func isSettledFor(current: CGRect, target: CGRect) -> Bool {
    if accessDenied { return true }
    guard StageLayout.isFiniteRect(current), StageLayout.isFiniteRect(target) else { return false }
    let c = current.standardized, t = target.standardized, pTol = Self.cleanTol(settleTolerance)
    return abs(c.minX - t.minX) <= pTol && abs(c.minY - t.minY) <= pTol && abs(c.width - t.width) <= effectiveToleranceW && abs(c.height - t.height) <= effectiveToleranceH
  }
  mutating func resetConvergence() { guard !accessDenied else { return }; consecutiveMismatches = 0; converged = false }
  func fit(in slot: CGRect) -> CGRect { fitWindowInSlot(slot: slot, capabilities: self) }

  /// Lyapunov-convergent feedback observer: guarantees termination in `<= 3` observations (`INV-037`, `BUG-088`).
  @discardableResult
  mutating func observeActualFrame(requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome {
    self = sanitized(); observationCount &+= 1; let tol = settleTolerance
    if hint.accessDenied {
      accessDenied = true; resizableW = false; resizableH = false
      if StageLayout.isFiniteRect(actual), actual.width > 0, actual.height > 0 {
        let a = actual.standardized
        fixedW = a.width; minW = a.width; maxW = a.width; lastActualW = a.width; fixedH = a.height; minH = a.height; maxH = a.height; lastActualH = a.height
      }
      consecutiveMismatches = 0; converged = true; return .settled
    }
    if let v = Self.cleanPos(hint.minW) { minW = v }; if let v = Self.cleanPos(hint.maxW) { maxW = v }
    if let v = Self.cleanPos(hint.minH) { minH = v }; if let v = Self.cleanPos(hint.maxH) { maxH = v }
    let validActual = StageLayout.isFiniteRect(actual) && actual.width > 0 && actual.height > 0, aRect = validActual ? actual.standardized : .zero
    if hint.resizableW == false { resizableW = false; if validActual { fixedW = aRect.width; minW = aRect.width; maxW = aRect.width } }
    if hint.resizableH == false { resizableH = false; if validActual { fixedH = aRect.height; minH = aRect.height; maxH = aRect.height } }
    if let lo = minW, let hi = maxW, abs(hi - lo) <= tol || lo > hi { let fw = validActual ? min(max(aRect.width, min(lo, hi)), max(lo, hi)) : lo; fixedW = fw; resizableW = false; minW = fw; maxW = fw }
    if let lo = minH, let hi = maxH, abs(hi - lo) <= tol || lo > hi { let fh = validActual ? min(max(aRect.height, min(lo, hi)), max(lo, hi)) : lo; fixedH = fh; resizableH = false; minH = fh; maxH = fh }

    guard validActual, StageLayout.isFiniteRect(requested), requested.width > 0, requested.height > 0 else {
      if converged { return consecutiveMismatches >= Self.maxUnsettledObservations ? .convergedByBound : .settled }
      consecutiveMismatches = min(Self.maxUnsettledObservations, consecutiveMismatches + 1)
      if consecutiveMismatches >= Self.maxUnsettledObservations { converged = true; return .convergedByBound }
      converged = false; return .updated
    }
    let rRect = requested.standardized, effTolW = effectiveToleranceW, effTolH = effectiveToleranceH
    let wMatched = abs(aRect.width - rRect.width) <= effTolW, hMatched = abs(aRect.height - rRect.height) <= effTolH
    if wMatched && hMatched {
      if fixedW == nil, let lo = minW, aRect.width + tol < lo { minW = nil }; if fixedW == nil, let hi = maxW, aRect.width > hi + tol { maxW = nil }
      if fixedH == nil, let lo = minH, aRect.height + tol < lo { minH = nil }; if fixedH == nil, let hi = maxH, aRect.height > hi + tol { maxH = nil }
      lastActualW = aRect.width; lastActualH = aRect.height; lastRequestedW = rRect.width; lastRequestedH = rRect.height
      consecutiveMismatches = 0; converged = true; return .settled
    }
    let sameRequest = (lastRequestedW != nil && lastRequestedH != nil)
      && abs(rRect.width - lastRequestedW!) <= tol && abs(rRect.height - lastRequestedH!) <= tol
    if converged && (consecutiveMismatches >= Self.maxUnsettledObservations || (fixedW != nil && fixedH != nil) || sameRequest) {
      return .convergedByBound
    }
    consecutiveMismatches = min(Self.maxUnsettledObservations, consecutiveMismatches + 1)
    var learnedAspect = false
    if let prevAW = lastActualW, let prevAH = lastActualH, prevAW > 10, prevAH > 10, aRect.width > 10, aRect.height > 10,
       abs(aRect.width - prevAW) > tol, abs(aRect.height - prevAH) > tol {
      let rPrev = prevAW / prevAH, rCurr = aRect.width / aRect.height
      if rPrev.isFinite, rCurr.isFinite, rCurr >= 0.05, rCurr <= 20, abs(rCurr - rPrev) / max(rPrev, 0.05) <= 0.03 {
        aspectRatio = (rPrev + rCurr) * 0.5
        if hint.maxW == nil { maxW = nil }; if hint.maxH == nil { maxH = nil }
        if hint.resizableW != false { fixedW = nil; resizableW = true }; if hint.resizableH != false { fixedH = nil; resizableH = true }
        learnedAspect = true
      }
    }
    if !learnedAspect {
      if !wMatched { Self.learnAxis(actual: aRect.width, requested: rRect.width, effTol: effTolW, tol: tol, minFloor: Self.minPopupWidth, prevActual: lastActualW, prevRequested: lastRequestedW, hasAspect: aspectRatio != nil, resizable: &resizableW, minV: &minW, maxV: &maxW, fixedV: &fixedW, gridStep: &gridStepW, gridBase: &gridBaseW) }
      if !hMatched { Self.learnAxis(actual: aRect.height, requested: rRect.height, effTol: effTolH, tol: tol, minFloor: Self.minPopupHeight, prevActual: lastActualH, prevRequested: lastRequestedH, hasAspect: aspectRatio != nil, resizable: &resizableH, minV: &minH, maxV: &maxH, fixedV: &fixedH, gridStep: &gridStepH, gridBase: &gridBaseH) }
    }
    lastActualW = aRect.width; lastActualH = aRect.height; lastRequestedW = rRect.width; lastRequestedH = rRect.height
    if consecutiveMismatches >= Self.maxUnsettledObservations {
      if !wMatched {
        let sfW = rRect.width - aRect.width
        if gridStepW != nil && resizableW && fixedW == nil && sfW > 0 && sfW <= Self.maxGridStepPx {
          gridStepW = min(Self.maxGridStepPx, max(2, max(gridStepW ?? sfW, sfW)))
        } else {
          fixedW = aRect.width; resizableW = false; minW = aRect.width; maxW = aRect.width
        }
      }
      if !hMatched {
        let sfH = rRect.height - aRect.height
        if gridStepH != nil && resizableH && fixedH == nil && sfH > 0 && sfH <= Self.maxGridStepPx {
          gridStepH = min(Self.maxGridStepPx, max(2, max(gridStepH ?? sfH, sfH)))
        } else {
          fixedH = aRect.height; resizableH = false; minH = aRect.height; maxH = aRect.height
        }
      }
      converged = true; return .convergedByBound
    }
    converged = false; return .updated
  }

  private static func learnAxis(actual: CGFloat, requested: CGFloat, effTol: CGFloat, tol: CGFloat, minFloor: CGFloat, prevActual: CGFloat?, prevRequested: CGFloat?, hasAspect: Bool, resizable: inout Bool, minV: inout CGFloat?, maxV: inout CGFloat?, fixedV: inout CGFloat?, gridStep: inout CGFloat?, gridBase: inout CGFloat?) {
    if actual - requested > effTol {
      let nextMin = max(minV ?? 0, actual); minV = nextMin
      if let hi = maxV, hi <= nextMin + tol { fixedV = nextMin; resizable = false; minV = nextMin; maxV = nextMin }
    } else {
      let shortfall = requested - actual
      let stuck = (prevActual != nil && prevRequested != nil) && abs(actual - prevActual!) <= 1.5 && abs(requested - prevRequested!) > tol
      if stuck && shortfall > maxGridStepPx { fixedV = actual; resizable = false; minV = actual; maxV = actual }
      else if shortfall <= maxGridStepPx && actual >= minFloor && resizable && fixedV == nil {
        let delta = prevActual.map { abs(actual - $0) }
        let candidate = (delta != nil && delta! >= 2 && delta! <= maxGridStepPx) ? max(shortfall, delta!) : shortfall
        let step = min(maxGridStepPx, max(2, max(gridStep ?? candidate, candidate)))
        gridStep = step; gridBase = positiveMod(actual, step)
      } else if !hasAspect {
        maxV = actual; if let lo = minV, lo >= actual - tol { fixedV = actual; resizable = false; minV = actual; maxV = actual }
      }
    }
  }
}

@discardableResult
func observeActualFrame(_ caps: inout WindowCapabilities, requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome {
  caps.observeActualFrame(requested: requested, actual: actual, hint: hint)
}

func fitWindowInSlot(slot: CGRect, capabilities: WindowCapabilities) -> CGRect {
  guard StageLayout.isFiniteRect(slot) else { return .zero }
  let s = slot.standardized; guard s.width > 0, s.height > 0 else { return CGRect(origin: s.origin, size: .zero) }
  let c = capabilities.sanitized()
  let ubW = (c.fixedW ?? c.maxW).map { min($0, s.width) } ?? s.width, ubH = (c.fixedH ?? c.maxH).map { min($0, s.height) } ?? s.height
  let lbW = (c.fixedW ?? c.minW).map { min($0, ubW) } ?? 0, lbH = (c.fixedH ?? c.minH).map { min($0, ubH) } ?? 0
  var w = min(s.width, max(lbW, ubW)), h = min(s.height, max(lbH, ubH))
  if let ar = c.aspectRatio {
    // Fixed-axis-preserving enclosed aspect fit (`BUG-088` / `INV-049`):
    // NEVER mutate an explicitly fixed axis; maximize enclosed area when both axes are free.
    if c.fixedW != nil && c.fixedH == nil {
      h = min(ubH, max(lbH, w / ar))
    } else if c.fixedH != nil && c.fixedW == nil {
      w = min(ubW, max(lbW, h * ar))
    } else if c.fixedW == nil && c.fixedH == nil {
      let targetW = h * ar, scale = max(1, max(w, targetW))
      if abs(w - targetW) > 1e-9 * scale {
        if w > targetW { w = min(s.width, max(0, targetW)) } else { h = min(s.height, max(0, w / ar)) }
      }
    }
  } else {
    if c.resizableW && c.fixedW == nil, let step = c.gridStepW {
      w = WindowCapabilities.snapGrid(limit: w, lb: lbW, base: c.gridBaseW ?? 0, step: step)
    }
    if c.resizableH && c.fixedH == nil, let step = c.gridStepH {
      h = WindowCapabilities.snapGrid(limit: h, lb: lbH, base: c.gridBaseH ?? 0, step: step)
    }
  }
  w = min(s.width, max(0, w)); h = min(s.height, max(0, h))
  let x = max(s.minX, min(s.maxX, s.minX + floor(max(0, (s.width - w) * 0.5))))
  let y = max(s.minY, min(s.maxY, s.minY + floor(max(0, (s.height - h) * 0.5))))
  let out = CGRect(x: x, y: y, width: WindowCapabilities.clampSpanInside(origin: x, span: w, maxEdge: s.maxX), height: WindowCapabilities.clampSpanInside(origin: y, span: h, maxEdge: s.maxY))
  return StageLayout.isFiniteRect(out) ? out : CGRect(origin: s.origin, size: .zero)
}

func planAdaptiveColumns(stageSlot: CGRect, capabilities: [WindowCapabilities], desiredCols: Int, minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth) -> AdaptiveColumnPlan {
  guard StageLayout.isFiniteRect(stageSlot) else { return .empty }
  let slot = stageSlot.standardized, maxCols = min(max(0, desiredCols), capabilities.count)
  guard maxCols > 0, slot.width > 0, slot.height > 0 else { return .empty }
  let minCol = (minColumnWidth.isFinite && minColumnWidth > 0) ? minColumnWidth : StageLayout.minRibbonColumnWidth
  let reqMins = capabilities.prefix(maxCols).map(\.effectiveMinWidth)
  for cols in stride(from: maxCols, through: 1, by: -1) {
    if let colSlots = StageLayout.fitRibbonColumnsZeroOverlap(in: slot, minWidths: Array(reqMins.prefix(cols)), minColumnWidth: minCol) {
      return AdaptiveColumnPlan(effectiveCols: cols, degraded: cols < maxCols, columnSlots: colSlots, fittedRects: zip(colSlots, capabilities.prefix(cols)).map { fitWindowInSlot(slot: $0, capabilities: $1) })
    }
  }
  return AdaptiveColumnPlan(effectiveCols: 1, degraded: maxCols > 1, columnSlots: [slot], fittedRects: [fitWindowInSlot(slot: slot, capabilities: capabilities[0])])
}

/// Classifies non-modal floating toolbars/inspectors/utility palettes (`BUG-089`) so pro software
/// palettes never hijack main document columns or get repeatedly popup-clamped.
func isUtilityPalette(
  subrole: String,
  role: String = "",
  isModal: Bool = false,
  isMain: Bool = false,
  hasTitle: Bool = true,
  size: CGSize = CGSize(width: 240, height: 400)
) -> Bool {
  if isModal { return false }
  if subrole == "AXSheet" || role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog" { return false }
  if subrole == "AXFloatingWindow" || subrole == "AXSystemFloatingWindow" || subrole == "AXInspector"
      || subrole == "AXUtility" || subrole == "AXDrawer" || role == "AXPopover" {
    return true
  }
  if !isMain && !hasTitle && (!size.width.isFinite || !size.height.isFinite
      || size.width < StageLayout.minManageableWindowWidth || size.height < StageLayout.minManageableWindowHeight) {
    return true
  }
  return false
}

func classifyWindowRole(
  isMainCandidate: Bool, hasOwner: Bool, isDialogOrFloating: Bool, isSheet: Bool,
  rect: CGRect, parentRect: CGRect? = nil, isUtilityPalette: Bool = false
) -> WindowRole {
  guard StageLayout.isFiniteRect(rect) else { return .utility }
  let r = rect.standardized; guard r.width > 0, r.height > 0 else { return .utility }
  if isSheet { return .sheet }
  if isUtilityPalette { return .utility }
  if r.width < WindowCapabilities.minPopupWidth || r.height < WindowCapabilities.minPopupHeight { return .utility }
  if isDialogOrFloating { return .popup }
  if hasOwner {
    let hiddenOwner = parentRect.map { !StageLayout.isFiniteRect($0) || $0.standardized.width < WindowCapabilities.minPopupWidth || $0.standardized.height < WindowCapabilities.minPopupHeight } ?? false
    return (isMainCandidate && hiddenOwner) ? .main : .popup
  }
  if isMainCandidate { return .main }
  guard StageLayout.isManageableWindowSize(width: r.width, height: r.height) else { return .utility }
  if let p = parentRect, StageLayout.isFiniteRect(p) { let sp = p.standardized; if sp.width > 0, sp.height > 0, (r.width * r.height) < (sp.width * sp.height) * 0.65 { return .popup } }
  return .main
}

func clampRoleRect(role: WindowRole, rect: CGRect, safeRect: CGRect, stageBounds: CGRect) -> CGRect? {
  (role == .popup || role == .sheet) ? StageLayout.clampPopupRect(rect, into: safeRect, stageBounds: stageBounds) : nil
}

struct CapabilityRegistry: Equatable, Sendable {
  private var byKey: [String: WindowCapabilities] = [:]
  var count: Int { byKey.count }; var isEmpty: Bool { byKey.isEmpty }
  func get(_ key: String) -> WindowCapabilities? { byKey[key] }
  func getOrDefault(_ key: String) -> WindowCapabilities { byKey[key] ?? WindowCapabilities() }
  mutating func set(_ key: String, _ caps: WindowCapabilities) { byKey[key] = caps.sanitized() }
  @discardableResult
  mutating func observe(key: String, requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome {
    var entry = byKey[key] ?? WindowCapabilities(); let outcome = entry.observeActualFrame(requested: requested, actual: actual, hint: hint); byKey[key] = entry; return outcome
  }
  func fit(key: String, in slot: CGRect) -> CGRect { fitWindowInSlot(slot: slot, capabilities: getOrDefault(key)) }
  mutating func remove(_ key: String) { byKey.removeValue(forKey: key) }
  mutating func removeAll() { byKey.removeAll() }
}

// MARK: - Round 3 Persistent Scale-Bucketed Capability Store (`BUG-085` / `INV-047`)

struct PersistedCapabilityRecord: Codable, Equatable, Sendable {
  var key: String
  var scaleMilli: Int
  var capabilities: WindowCapabilities
  var updatedAt: Double
  var confidence: Int
  var ttlSeconds: Double
  var lruSeq: UInt64

  init(
    key: String, scaleMilli: Int, capabilities: WindowCapabilities,
    updatedAt: Double, confidence: Int = 1,
    ttlSeconds: Double = CapabilityStore.defaultTTLSeconds, lruSeq: UInt64 = 0
  ) {
    self.key = key; self.scaleMilli = scaleMilli; self.capabilities = capabilities
    self.updatedAt = updatedAt; self.confidence = confidence
    self.ttlSeconds = ttlSeconds; self.lruSeq = lruSeq
  }

  init(
    capabilities: WindowCapabilities, scaleMilli: Int,
    updatedAt: Double, confidence: Int = 1,
    ttlSeconds: Double = CapabilityStore.defaultTTLSeconds
  ) {
    self.key = ""; self.scaleMilli = scaleMilli; self.capabilities = capabilities
    self.updatedAt = updatedAt; self.confidence = confidence
    self.ttlSeconds = ttlSeconds; self.lruSeq = 0
  }

  private enum CodingKeys: String, CodingKey {
    case key, appKey, scaleMilli, displayScaleMilli, capabilities, updatedAt, confidence, ttlSeconds, lruSeq
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    key = try c.decodeIfPresent(String.self, forKey: .key)
      ?? c.decodeIfPresent(String.self, forKey: .appKey) ?? ""
    scaleMilli = try c.decodeIfPresent(Int.self, forKey: .scaleMilli)
      ?? c.decodeIfPresent(Int.self, forKey: .displayScaleMilli) ?? 0
    capabilities = try c.decode(WindowCapabilities.self, forKey: .capabilities)
    updatedAt = try c.decode(Double.self, forKey: .updatedAt)
    if let i = try? c.decodeIfPresent(Int.self, forKey: .confidence) {
      confidence = i
    } else if let d = try? c.decodeIfPresent(Double.self, forKey: .confidence), d.isFinite {
      confidence = d <= 1.0 && d > 0 ? 1 : Int(min(Double(Int32.max), max(0.0, d.rounded())))
    } else {
      confidence = 1
    }
    ttlSeconds = try c.decodeIfPresent(Double.self, forKey: .ttlSeconds) ?? CapabilityStore.defaultTTLSeconds
    lruSeq = try c.decodeIfPresent(UInt64.self, forKey: .lruSeq) ?? 0
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(key, forKey: .key)
    try c.encode(scaleMilli, forKey: .scaleMilli)
    try c.encode(capabilities, forKey: .capabilities)
    try c.encode(updatedAt, forKey: .updatedAt)
    try c.encode(confidence, forKey: .confidence)
    try c.encode(ttlSeconds, forKey: .ttlSeconds)
    try c.encode(lruSeq, forKey: .lruSeq)
  }

  var isValid: Bool {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    return !trimmed.isEmpty
      && CapabilityStore.isValidScaleMilli(scaleMilli)
      && updatedAt.isFinite && updatedAt >= 0
      && ttlSeconds.isFinite && ttlSeconds > 0
      && confidence >= 0
      && capabilities.isPersistentlyValid
  }

  func isExpired(now: Double, defaultTTL: Double = CapabilityStore.defaultTTLSeconds) -> Bool {
    guard now.isFinite, now >= 0 else { return true }
    let effTTL = (ttlSeconds.isFinite && ttlSeconds > 0) ? ttlSeconds : defaultTTL
    guard effTTL.isFinite, effTTL > 0 else { return false }
    return now < updatedAt || (now - updatedAt) > effTTL
  }
}

typealias CapabilityStoreEntry = PersistedCapabilityRecord

/// Cross-launch persistent stranger-app capability store with `(key, scaleMilli)` isolation,
/// corruption-safe JSON decoding, TTL/clock-skew eviction, deterministic LRU cap, and 1-shot warm hit (`BUG-085` / `INV-047`).
struct CapabilityStore: Codable, Equatable, Sendable {
  static let maxEntries = 256
  static let defaultTTLSeconds: Double = 30 * 86_400
  static let storageKey = "window_capabilities_v3"

  private struct CacheKey: Hashable, Comparable, Sendable {
    let key: String; let scaleMilli: Int
    static func < (lhs: CacheKey, rhs: CacheKey) -> Bool {
      lhs.key != rhs.key ? lhs.key < rhs.key : lhs.scaleMilli < rhs.scaleMilli
    }
  }

  private struct LossyRecord: Decodable {
    let value: PersistedCapabilityRecord?
    init(from decoder: Decoder) { value = try? PersistedCapabilityRecord(from: decoder) }
  }

  private struct Envelope: Encodable {
    let version: Int
    let maxEntries: Int
    let defaultTTLSeconds: Double
    let records: [PersistedCapabilityRecord]
  }

  private struct DecodingEnvelope: Decodable {
    let records: [LossyRecord]?
  }

  let maxEntries: Int
  let defaultTTLSeconds: Double
  private var entries: [CacheKey: PersistedCapabilityRecord] = [:]
  private var nextLruSeq: UInt64 = 1

  static func scaleToMilli(_ backingScaleFactor: CGFloat) -> Int {
    guard backingScaleFactor.isFinite, backingScaleFactor > 0 else { return 1000 }
    let scaled = Double(backingScaleFactor) * 1000.0
    guard scaled.isFinite else { return 8000 }
    return Int(min(8000.0, max(500.0, scaled.rounded())))
  }
  static func isValidScaleMilli(_ scaleMilli: Int) -> Bool { (500...8000).contains(scaleMilli) }

  init(maxEntries: Int = CapabilityStore.maxEntries, defaultTTLSeconds: Double = CapabilityStore.defaultTTLSeconds) {
    self.maxEntries = max(1, maxEntries)
    self.defaultTTLSeconds = (defaultTTLSeconds.isFinite && defaultTTLSeconds > 0) ? defaultTTLSeconds : Self.defaultTTLSeconds
  }

  private enum CodingKeys: String, CodingKey { case version, maxEntries, defaultTTLSeconds, records }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let cap = max(1, (try? c.decodeIfPresent(Int.self, forKey: .maxEntries)) ?? Self.maxEntries)
    let rawTTL = (try? c.decodeIfPresent(Double.self, forKey: .defaultTTLSeconds)) ?? Self.defaultTTLSeconds
    self.init(maxEntries: cap, defaultTTLSeconds: rawTTL)
    if let lossy = try? c.decodeIfPresent([LossyRecord].self, forKey: .records) {
      ingestRawRecords(lossy.compactMap(\.value), now: nil)
    }
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(1, forKey: .version)
    try c.encode(maxEntries, forKey: .maxEntries)
    try c.encode(defaultTTLSeconds, forKey: .defaultTTLSeconds)
    try c.encode(sortedValidRecords(), forKey: .records)
  }

  var count: Int { entries.count }
  var isEmpty: Bool { entries.isEmpty }
  var allRecords: [PersistedCapabilityRecord] { sortedValidRecords() }

  func lookup(key: String, scaleMilli: Int, now: Double) -> WindowCapabilities? {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, Self.isValidScaleMilli(scaleMilli) else { return nil }
    guard let rec = entries[CacheKey(key: trimmed, scaleMilli: scaleMilli)],
          rec.isValid, !rec.isExpired(now: now, defaultTTL: defaultTTLSeconds) else { return nil }
    return rec.capabilities.sanitized()
  }

  /// Warm lookup updating LRU recency on hit and evicting expired records on miss.
  mutating func touchLookup(key: String, scaleMilli: Int, now: Double) -> WindowCapabilities? {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, Self.isValidScaleMilli(scaleMilli) else { return nil }
    let ck = CacheKey(key: trimmed, scaleMilli: scaleMilli)
    guard var rec = entries[ck] else { return nil }
    if !rec.isValid || rec.isExpired(now: now, defaultTTL: defaultTTLSeconds) {
      entries.removeValue(forKey: ck); return nil
    }
    rec.lruSeq = allocLruSeq(); entries[ck] = rec
    return rec.capabilities.sanitized()
  }

  /// 1-shot warm pre-fit before issuing the first AX write (`INV-047b`): zero resize bounce on cache hit.
  func warmFit(key: String, scaleMilli: Int, slot: CGRect, now: Double) -> (rect: CGRect, warmHit: Bool) {
    if let caps = lookup(key: key, scaleMilli: scaleMilli, now: now) {
      return (fitWindowInSlot(slot: slot, capabilities: caps), true)
    }
    return (fitWindowInSlot(slot: slot, capabilities: WindowCapabilities()), false)
  }

  mutating func upsert(
    key: String, scaleMilli: Int, capabilities: WindowCapabilities,
    now: Double, confidence: Int = 1, ttlSeconds: Double? = nil
  ) {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, Self.isValidScaleMilli(scaleMilli), now.isFinite, now >= 0,
          capabilities.isPersistentlyValid else { return }
    let effTTL = ttlSeconds.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? defaultTTLSeconds
    let ck = CacheKey(key: trimmed, scaleMilli: scaleMilli)
    let rec = PersistedCapabilityRecord(
      key: trimmed, scaleMilli: scaleMilli, capabilities: capabilities.sanitized(),
      updatedAt: now, confidence: max(0, confidence), ttlSeconds: effTTL, lruSeq: allocLruSeq()
    )
    entries[ck] = rec
    pruneExpired(now: now)
    enforceLRUCap()
  }

  @discardableResult
  mutating func resetKey(_ key: String) -> Int {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return 0 }
    let before = entries.count
    entries = entries.filter { $0.key.key != trimmed }
    return before - entries.count
  }

  mutating func reset(key: String) { _ = resetKey(key) }

  @discardableResult
  mutating func reset(key: String, scaleMilli: Int) -> Bool {
    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, Self.isValidScaleMilli(scaleMilli) else { return false }
    return entries.removeValue(forKey: CacheKey(key: trimmed, scaleMilli: scaleMilli)) != nil
  }

  mutating func removeAll() { entries.removeAll() }

  func sanitized(now: Double) -> CapabilityStore {
    var clean = CapabilityStore(maxEntries: maxEntries, defaultTTLSeconds: defaultTTLSeconds)
    clean.ingestRawRecords(Array(entries.values), now: now)
    return clean
  }

  func encodeJSON() -> Data? {
    let env = Envelope(version: 1, maxEntries: maxEntries, defaultTTLSeconds: defaultTTLSeconds, records: sortedValidRecords())
    let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
    return try? enc.encode(env)
  }

  static func decodeJSON(
    _ data: Data, now: Double,
    maxEntries: Int = CapabilityStore.maxEntries,
    defaultTTLSeconds: Double = CapabilityStore.defaultTTLSeconds
  ) -> CapabilityStore {
    var store = CapabilityStore(maxEntries: maxEntries, defaultTTLSeconds: defaultTTLSeconds)
    guard !data.isEmpty else { return store }
    let dec = JSONDecoder()
    if let env = try? dec.decode(DecodingEnvelope.self, from: data), let raw = env.records {
      store.ingestRawRecords(raw.compactMap(\.value), now: now)
      return store
    }
    if let arr = try? dec.decode([LossyRecord].self, from: data) {
      store.ingestRawRecords(arr.compactMap(\.value), now: now)
      return store
    }
    if let map = try? dec.decode([String: LossyRecord].self, from: data) {
      store.ingestRawRecords(map.values.compactMap(\.value), now: now)
      return store
    }
    return store
  }

  private mutating func ingestRawRecords(_ rawRecords: [PersistedCapabilityRecord], now: Double?) {
    var maxSeq: UInt64 = 0
    for var rec in rawRecords {
      guard rec.isValid else { continue }
      if let now, rec.isExpired(now: now, defaultTTL: defaultTTLSeconds) { continue }
      rec.key = rec.key.trimmingCharacters(in: .whitespacesAndNewlines)
      rec.capabilities = rec.capabilities.sanitized()
      if rec.lruSeq == 0 { maxSeq &+= 1; rec.lruSeq = maxSeq } else { maxSeq = max(maxSeq, rec.lruSeq) }
      let ck = CacheKey(key: rec.key, scaleMilli: rec.scaleMilli)
      if let existing = entries[ck], existing.updatedAt > rec.updatedAt { continue }
      entries[ck] = rec
    }
    nextLruSeq = max(nextLruSeq, maxSeq &+ 1)
    enforceLRUCap()
  }

  private mutating func allocLruSeq() -> UInt64 { let seq = nextLruSeq; nextLruSeq &+= 1; return seq }

  private mutating func pruneExpired(now: Double) {
    guard now.isFinite, now >= 0 else { return }
    let ttl = defaultTTLSeconds
    entries = entries.filter { $0.value.isValid && !$0.value.isExpired(now: now, defaultTTL: ttl) }
  }

  private mutating func enforceLRUCap() {
    while entries.count > maxEntries {
      guard let victim = entries.min(by: { a, b in
        if a.value.lruSeq != b.value.lruSeq { return a.value.lruSeq < b.value.lruSeq }
        if a.value.updatedAt != b.value.updatedAt { return a.value.updatedAt < b.value.updatedAt }
        return a.key < b.key
      })?.key else { break }
      entries.removeValue(forKey: victim)
    }
  }

  private func sortedValidRecords() -> [PersistedCapabilityRecord] {
    entries.values.filter(\.isValid).sorted {
      $0.key != $1.key ? $0.key < $1.key : $0.scaleMilli < $1.scaleMilli
    }
  }
}

// MARK: - Round 3 External-Launch Auto-Adoption FSM (`BUG-081` / `INV-051a`)

enum AdoptionDecision: Equatable, Sendable {
  case alreadyTiledVisible(entityId: String)
  case adoptNewOrExternalApp(entityId: String?, pid: pid_t, bundleId: String)
  case clampTransientPopup(windowId: Int)
  case ignoreNonManageable
}

struct ForegroundActivationInput: Equatable, Sendable {
  var frontPid: pid_t
  var frontBundleId: String
  var isOwnApp: Bool
  var isRegularActivationPolicy: Bool
  var isTransientSystemOverlay: Bool
  var hasBlockingModal: Bool
  var isInProgrammaticGraceWindow: Bool
  var isWithinAntiThrashCooldown: Bool
  var isOnStageDisplay: Bool
  var belongsToTiledApp: Bool
  var windowRole: WindowRole
  var frontWindowId: Int?
  var matchedEntityId: String?
  var isVisibleInCurrentRibbon: Bool
  var stageActive: Bool = true
  var isNativeFullScreen: Bool = false
  var isUtilityPalette: Bool = false
}

/// Identifies Spotlight/Raycast/IME/menubar/system overlay bundles that must NEVER hijack Stage (`BUG-081`).
func isTransientSystemOverlayBundleId(_ bundleId: String) -> Bool {
  let lower = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  guard !lower.isEmpty else { return false }
  let exact: Set<String> = [
    "com.apple.spotlight", "com.raycast.macos", "com.runningwithcrayons.alfred", "at.obdev.launchbar",
    "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.loginwindow",
    "com.apple.screensaver.engine", "com.apple.usernotificationcenter", "com.apple.dock",
    "com.apple.systemuiserver", "com.apple.windowmanager", "com.apple.textinputmenuagent",
    "com.apple.textinputswitcher", "com.apple.characterpaletteim", "com.apple.emojipicker",
    "com.apple.securityagent", "com.apple.universalaccessauthwarn", "com.apple.coreservices.uiagent",
    "com.apple.quicklook.uiservice",
  ]
  if exact.contains(lower) { return true }
  return lower.contains(".inputmethod.") || lower.hasPrefix("com.apple.inputmethod")
    || lower.contains("notificationcenter") || lower.contains("controlcenter")
    || lower.contains("screensaver")
}

/// Pure deterministic external-launch auto-adoption classifier (`BUG-081` / `INV-051a`).
func classifyForegroundActivation(_ input: ForegroundActivationInput) -> AdoptionDecision {
  if !input.stageActive || input.isOwnApp || !input.isRegularActivationPolicy
      || input.isTransientSystemOverlay || isTransientSystemOverlayBundleId(input.frontBundleId)
      || input.hasBlockingModal || input.isNativeFullScreen || input.isUtilityPalette
      || input.windowRole == .utility {
    return .ignoreNonManageable
  }
  if input.belongsToTiledApp && (input.windowRole == .popup || input.windowRole == .sheet) {
    if let wid = input.frontWindowId, wid > 0 { return .clampTransientPopup(windowId: wid) }
    return .ignoreNonManageable
  }
  let cleanEid: String? = input.matchedEntityId.flatMap {
    let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t
  }
  if let eid = cleanEid, input.isVisibleInCurrentRibbon {
    return .alreadyTiledVisible(entityId: eid)
  }
  if input.isInProgrammaticGraceWindow || input.isWithinAntiThrashCooldown
      || !input.isOnStageDisplay || input.windowRole != .main || input.frontPid <= 0 {
    return .ignoreNonManageable
  }
  return .adoptNewOrExternalApp(entityId: cleanEid, pid: input.frontPid, bundleId: input.frontBundleId)
}

// MARK: - Round 3 Concurrent Per-PID Tiling Wave Planner & Neighbor Pre-Warm (`BUG-086`, `BUG-091`, `INV-048`)

enum TilingWavePlanner {
  /// Groups items by PID so distinct PIDs run concurrently while same-PID windows stay strictly serialized in FIFO order.
  static func groupByPid<T>(_ items: [T], pidOf: (T) -> pid_t) -> [[T]] {
    guard !items.isEmpty else { return [] }
    var pidOrder: [pid_t] = [], byPid: [pid_t: [T]] = [:]
    for item in items {
      let key = pidOf(item) > 0 ? pidOf(item) : 0
      if byPid[key] == nil { pidOrder.append(key) }
      byPid[key, default: []].append(item)
    }
    return pidOrder.compactMap { byPid[$0] }
  }

  /// Schedules items into lockstep parallel waves where every wave has pairwise distinct PIDs and same-PID items keep exact FIFO order.
  static func planWaves<T>(_ items: [T], pidOf: (T) -> pid_t) -> [[T]] {
    guard !items.isEmpty else { return [] }
    var waves: [[T]] = [], nextWaveByPid: [pid_t: Int] = [:], nextZeroWave = 0
    for item in items {
      let pid = pidOf(item), idx: Int
      if pid <= 0 { idx = nextZeroWave; nextZeroWave += 1 }
      else { idx = nextWaveByPid[pid] ?? 0; nextWaveByPid[pid] = idx + 1 }
      while waves.count <= idx { waves.append([]) }
      waves[idx].append(item)
    }
    return waves
  }

  /// Returns all previously visible entity IDs displaced by a Stage slot switch (`BUG-083`), deduplicated in order.
  static func displacedEntityIds(prevVisible: [String], nextVisible: [String]) -> [String] {
    let nextSet = Set(nextVisible)
    var seen: Set<String> = [], out: [String] = []
    for id in prevVisible where !id.isEmpty && !nextSet.contains(id) && seen.insert(id).inserted { out.append(id) }
    return out
  }
}

/// Computes immediately adjacent off-viewport ribbon neighbor IDs (`offset + freeSlots`, `offset - 1`)
/// for predictive background AX pre-warming (`BUG-091`). Always returns `<= 2` unique IDs strictly outside visible slots.
func neighborPrewarmIds(ordered: [String], offset: Int, freeSlots: Int, pinnedCount: Int = 0) -> [String] {
  guard !ordered.isEmpty else { return [] }
  var unique: [String] = [], seen = Set<String>(minimumCapacity: ordered.count)
  for id in ordered where !id.isEmpty && seen.insert(id).inserted { unique.append(id) }
  let pinPrefix = min(max(0, pinnedCount), unique.count)
  let frozen = Array(unique.prefix(pinPrefix))
  let scrollable = Array(unique.dropFirst(pinPrefix))
  let cols = max(1, freeSlots)
  guard scrollable.count > cols else { return [] }
  let maxOff = max(0, scrollable.count - cols)
  let start = max(0, min(maxOff, offset)), end = min(scrollable.count, start + cols)
  var excluded = Set<String>(frozen)
  for id in scrollable[start..<end] { excluded.insert(id) }
  var out: [String] = []
  if end < scrollable.count {
    let rightId = scrollable[end]
    if excluded.insert(rightId).inserted { out.append(rightId) }
  }
  if start > 0 {
    let leftId = scrollable[start - 1]
    if excluded.insert(leftId).inserted { out.append(leftId) }
  }
  return out
}

// MARK: - Round 3 Deterministic Backdrop Z-Order Action (`BUG-083` / `INV-051b`)

struct ZOrderWindowEntry: Equatable, Sendable {
  let windowId: Int
  let bounds: CGRect?
  let isOwnStageWindow: Bool
  init(windowId: Int, bounds: CGRect? = nil, isOwnStageWindow: Bool = false) {
    self.windowId = windowId; self.bounds = bounds; self.isOwnStageWindow = isOwnStageWindow
  }
}

enum BackdropZOrderAction: Equatable, Sendable {
  case noOp
  case anchorBelow(windowId: Int)
  case hoistBackdropThenRaiseTargets(targetWindowIds: [Int])
}

/// Pure deterministic Z-order normalizer fixing the `[Target_C, Displaced_A, Target_B, Backdrop]`
/// sandwich bug and `[Displaced_A, Target_B, Backdrop]` top-leak bug (`BUG-083` / `INV-051b`).
func computeBackdropZOrderAction(
  stack: [ZOrderWindowEntry],
  backdropWindowId: Int,
  targetWindowIds: [Int],
  stageBounds: CGRect?
) -> BackdropZOrderAction {
  var orderedTargets: [Int] = [], targetSet: Set<Int> = []
  for wid in targetWindowIds where wid > 0 && targetSet.insert(wid).inserted { orderedTargets.append(wid) }
  guard backdropWindowId > 0, !orderedTargets.isEmpty else { return .noOp }

  var bdIdx: Int? = nil
  var seenTargets: Set<Int> = []
  var lowestTargetWid: Int? = nil
  var lowestTargetIdx = -1
  var anyTargetBelowBackdrop = false
  var minForeignIdx: Int? = nil
  var anyForeignAboveBackdrop = false

  for (idx, entry) in stack.enumerated() {
    if entry.windowId == backdropWindowId {
      if bdIdx == nil { bdIdx = idx }
      continue
    }
    if entry.isOwnStageWindow { continue }
    if targetSet.contains(entry.windowId) {
      seenTargets.insert(entry.windowId)
      lowestTargetWid = entry.windowId
      lowestTargetIdx = idx
      if bdIdx != nil { anyTargetBelowBackdrop = true }
    } else if StageLayout.isForeignWindowInStage(windowRect: entry.bounds, stageBounds: stageBounds) {
      if minForeignIdx == nil { minForeignIdx = idx }
      if bdIdx == nil { anyForeignAboveBackdrop = true }
    }
  }

  let allTargetsPresent = seenTargets.count == targetSet.count
  guard bdIdx != nil else {
    if allTargetsPresent, let lowest = lowestTargetWid, (minForeignIdx == nil || lowestTargetIdx < minForeignIdx!) {
      return .anchorBelow(windowId: lowest)
    }
    return .hoistBackdropThenRaiseTargets(targetWindowIds: orderedTargets)
  }

  if !anyTargetBelowBackdrop && !anyForeignAboveBackdrop && allTargetsPresent {
    return .noOp
  }
  // Moving ONLY backdrop below `lowestTarget` achieves `[all targets above BD, all foreign below BD]`
  // iff every target is present and every on-stage foreign/displaced window is already below `lowestTarget`.
  if allTargetsPresent, let lowest = lowestTargetWid, (minForeignIdx == nil || lowestTargetIdx < minForeignIdx!) {
    return .anchorBelow(windowId: lowest)
  }
  return .hoistBackdropThenRaiseTargets(targetWindowIds: orderedTargets)
}
