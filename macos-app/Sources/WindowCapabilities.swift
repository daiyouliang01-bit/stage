import CoreGraphics
import Foundation

struct ResizableHint: Equatable, Sendable {
  var resizableW: Bool? = nil, resizableH: Bool? = nil, minW: CGFloat? = nil, minH: CGFloat? = nil, maxW: CGFloat? = nil, maxH: CGFloat? = nil, accessDenied: Bool = false
  static let unknown = ResizableHint(), fixed = ResizableHint(resizableW: false, resizableH: false), accessDeniedHint = ResizableHint(resizableW: false, resizableH: false, accessDenied: true)
  static func resizable(_ w: Bool, _ h: Bool) -> ResizableHint { ResizableHint(resizableW: w, resizableH: h) }
}
enum FrameObservationOutcome: String, Codable, Equatable, Sendable { case settled, updated, convergedByBound }
enum WindowRole: String, Codable, Equatable, Sendable { case main, sheet, popup, utility }
enum WindowClass: String, Codable, Equatable, Sendable {
  case adaptiveMain, fixedConstraintMain, mediaLightbox, transientMenuOrPopover, systemOverlayOrNotification
  var legacyRole: WindowRole { switch self { case .adaptiveMain, .fixedConstraintMain: return .main; case .mediaLightbox: return .popup; case .transientMenuOrPopover, .systemOverlayOrNotification: return .utility } }
  var isManageableMain: Bool { self == .adaptiveMain || self == .fixedConstraintMain }
}
enum PreAXVerdict: Equatable, Sendable { case rejectSystemOverlay, rejectTransientMenu, candidateMediaLightbox, needsAXOrMain }
struct AdaptiveColumnPlan: Equatable, Sendable {
  let effectiveCols: Int; let degraded: Bool; let columnSlots, fittedRects: [CGRect]
  static let empty = AdaptiveColumnPlan(effectiveCols: 0, degraded: false, columnSlots: [], fittedRects: [])
}

/// Learned geometric capabilities & Lyapunov-convergent anti-oscillation state (`INV-036/037/047/049`).
struct WindowCapabilities: Codable, Equatable, Sendable {
  static let maxUnsettledObservations = 3, defaultSettleTolerance: CGFloat = 6, maxGridStepPx: CGFloat = 32, minPopupWidth: CGFloat = 120, minPopupHeight: CGFloat = 80, maxSaneDimension: CGFloat = 32_768
  var resizableW = true, resizableH = true
  var minW: CGFloat? = nil, minH: CGFloat? = nil, maxW: CGFloat? = nil, maxH: CGFloat? = nil, fixedW: CGFloat? = nil, fixedH: CGFloat? = nil, aspectRatio: CGFloat? = nil
  var gridStepW: CGFloat? = nil, gridStepH: CGFloat? = nil, gridBaseW: CGFloat? = nil, gridBaseH: CGFloat? = nil
  var settleTolerance: CGFloat = defaultSettleTolerance, consecutiveMismatches = 0, converged = false, observationCount = 0, accessDenied = false
  private var lastActualW: CGFloat? = nil, lastActualH: CGFloat? = nil, lastRequestedW: CGFloat? = nil, lastRequestedH: CGFloat? = nil

  init(resizableW: Bool = true, resizableH: Bool = true, minW: CGFloat? = nil, minH: CGFloat? = nil, maxW: CGFloat? = nil, maxH: CGFloat? = nil, fixedW: CGFloat? = nil, fixedH: CGFloat? = nil, aspectRatio: CGFloat? = nil, gridStepW: CGFloat? = nil, gridStepH: CGFloat? = nil, gridBaseW: CGFloat? = nil, gridBaseH: CGFloat? = nil, settleTolerance: CGFloat = defaultSettleTolerance, consecutiveMismatches: Int = 0, converged: Bool = false, observationCount: Int = 0, accessDenied: Bool = false) {
    (self.resizableW, self.resizableH, self.minW, self.minH, self.maxW, self.maxH) = (resizableW, resizableH, minW, minH, maxW, maxH)
    (self.fixedW, self.fixedH, self.aspectRatio, self.gridStepW, self.gridStepH, self.gridBaseW, self.gridBaseH) = (fixedW, fixedH, aspectRatio, gridStepW, gridStepH, gridBaseW, gridBaseH)
    (self.settleTolerance, self.consecutiveMismatches, self.converged, self.observationCount, self.accessDenied) = (settleTolerance, consecutiveMismatches, converged, observationCount, accessDenied)
  }
  private enum CodingKeys: String, CodingKey { case resizableW, resizableH, minW, minH, maxW, maxH, fixedW, fixedH, aspectRatio, gridStepW, gridStepH, gridBaseW, gridBaseH, settleTolerance, consecutiveMismatches, converged, observationCount, accessDenied, lastActualW, lastActualH, lastRequestedW, lastRequestedH }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self); func cg(_ k: CodingKeys) throws -> CGFloat? { try c.decodeIfPresent(CGFloat.self, forKey: k) }
    resizableW = try c.decodeIfPresent(Bool.self, forKey: .resizableW) ?? true; resizableH = try c.decodeIfPresent(Bool.self, forKey: .resizableH) ?? true
    (minW, minH, maxW, maxH, fixedW, fixedH) = (try cg(.minW), try cg(.minH), try cg(.maxW), try cg(.maxH), try cg(.fixedW), try cg(.fixedH))
    (aspectRatio, gridStepW, gridStepH, gridBaseW, gridBaseH) = (try cg(.aspectRatio), try cg(.gridStepW), try cg(.gridStepH), try cg(.gridBaseW), try cg(.gridBaseH))
    settleTolerance = try cg(.settleTolerance) ?? Self.defaultSettleTolerance; consecutiveMismatches = try c.decodeIfPresent(Int.self, forKey: .consecutiveMismatches) ?? 0
    converged = try c.decodeIfPresent(Bool.self, forKey: .converged) ?? false; observationCount = try c.decodeIfPresent(Int.self, forKey: .observationCount) ?? 0; accessDenied = try c.decodeIfPresent(Bool.self, forKey: .accessDenied) ?? false
    (lastActualW, lastActualH, lastRequestedW, lastRequestedH) = (try cg(.lastActualW), try cg(.lastActualH), try cg(.lastRequestedW), try cg(.lastRequestedH))
  }

  private static func clean(_ v: CGFloat?, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat? { v.flatMap { ($0.isFinite && $0 >= lo && $0 <= hi) ? $0 : nil } }
  private static func cleanPos(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } }
  private static func cleanTol(_ v: CGFloat) -> CGFloat { (v.isFinite && v >= 1) ? min(64, v) : defaultSettleTolerance }
  private static func cleanAxis(_ fx: CGFloat?, _ mn: CGFloat?, _ mx: CGFloat?, _ res: Bool) -> (Bool, CGFloat?, CGFloat?, CGFloat?) {
    if let f = cleanPos(fx) { return (false, f, f, f) }; let lo = cleanPos(mn), hi = cleanPos(mx); return (res, lo, (lo != nil && hi != nil && lo! > hi!) ? lo : hi, nil)
  }
  fileprivate static func positiveMod(_ a: CGFloat, _ step: CGFloat) -> CGFloat { guard a.isFinite, step.isFinite, step > 0 else { return 0 }; let r = a.truncatingRemainder(dividingBy: step), p = r < 0 ? r + step : r; return (p.isFinite && p < step) ? p : 0 }
  fileprivate static func clampSpanInside(origin: CGFloat, span: CGFloat, maxEdge: CGFloat) -> CGFloat {
    guard span.isFinite, span > 0 else { return 0 }; if (origin + span).isFinite && origin + span <= maxEdge { return span }
    var s = min(max(0, span), max(0, maxEdge - origin)); guard s.isFinite, s > 0 else { return 0 }
    for _ in 0..<4 { if origin + s <= maxEdge { return s }; s = s.nextDown; if !s.isFinite || s <= 0 { return 0 } }; return (origin + s <= maxEdge) ? s : 0
  }
  fileprivate static func snapGrid(limit: CGFloat, lb: CGFloat, base: CGFloat, step: CGFloat) -> CGFloat {
    guard limit.isFinite, limit > 0, step.isFinite, step >= 2 else { return limit }
    let b = (base.isFinite && base >= 0) ? base : 0; guard limit >= b else { return limit }
    var k = max(0, floor((limit - b) / step)); guard k.isFinite else { return limit }
    var up = 0; while (k + 1) > k && (b + (k + 1) * step) <= limit && up < 4 { k += 1; up += 1 }
    var dn = 0; while k > 0 && (b + k * step) > limit && dn < 4 { k -= 1; dn += 1 }
    let snapped = b + k * step; return (snapped.isFinite && snapped <= limit && snapped >= lb && snapped > 0) ? snapped : limit
  }

  var isPersistentlyValid: Bool {
    guard !accessDenied, settleTolerance.isFinite, settleTolerance >= 1, settleTolerance <= 64 else { return false }
    let ok: (CGFloat?, CGFloat, CGFloat, Bool) -> Bool = { v, lo, hi, s in v.map { $0.isFinite && (s ? $0 > lo : $0 >= lo) && $0 <= hi } ?? true }
    return [minW, minH, maxW, maxH, fixedW, fixedH].allSatisfy { ok($0, 0, Self.maxSaneDimension, true) } && ok(aspectRatio, 0.05, 20, false) && ok(gridStepW, 2, 64, false) && ok(gridStepH, 2, 64, false) && ok(gridBaseW, 0, 4096, false) && ok(gridBaseH, 0, 4096, false)
  }
  // A resizable window's old upper bound can be the height of a *different*
  // screen or a previous animation frame. Re-probe on a fresh placement, while
  // keeping fixed axes, minima, aspect and terminal grid constraints intact.
  func recheckingResizableLimits() -> WindowCapabilities {
    var caps = self
    if resizableW && fixedW == nil { caps.maxW = nil }
    if resizableH && fixedH == nil { caps.maxH = nil }
    guard maxW != caps.maxW || maxH != caps.maxH else { return self }
    caps.converged = false
    caps.consecutiveMismatches = 0
    caps.lastRequestedW = nil
    caps.lastRequestedH = nil
    caps.lastActualW = nil
    caps.lastActualH = nil
    return caps
  }

  // AX can acknowledge a resize before the application has drawn its final frame.
  // The caller only defers the first read, never the bounded settle pass itself.
  func pendingGrowth(target: CGSize, actual: CGSize) -> Bool {
    (resizableW && fixedW == nil && target.width - actual.width > effectiveToleranceW) ||
    (resizableH && fixedH == nil && target.height - actual.height > effectiveToleranceH)
  }

  func reconciledWithLiveWindowSize(_ liveSize: CGSize) -> WindowCapabilities {
    guard liveSize.width.isFinite, liveSize.height.isFinite, liveSize.width >= StageLayout.minManageableWindowWidth, liveSize.height >= StageLayout.minManageableWindowHeight else { return self }
    if accessDenied { return WindowCapabilities() }
    func bad(_ live: CGFloat, _ fx: CGFloat?, _ mn: CGFloat?, _ mx: CGFloat?, _ tol: CGFloat) -> Bool { (fx.map { abs(live - $0) > tol } ?? false) || (mn.map { live < $0 - tol } ?? false) || (mx.map { live > $0 + tol } ?? false) }
    let badAR = aspectRatio.map { c in let r = liveSize.width / liveSize.height; return !r.isFinite || abs(r - c) / max(c, 0.05) > 0.15 } ?? false
    return (bad(liveSize.width, fixedW, minW, maxW, max(24, effectiveToleranceW * 2)) || bad(liveSize.height, fixedH, minH, maxH, max(24, effectiveToleranceH * 2)) || badAR) ? WindowCapabilities() : self
  }
  func sanitized() -> WindowCapabilities {
    let (rW, mnW, mxW, fw) = Self.cleanAxis(fixedW, minW, maxW, resizableW), (rH, mnH, mxH, fh) = Self.cleanAxis(fixedH, minH, maxH, resizableH)
    let gsW = Self.clean(gridStepW, 2, 64), gsH = Self.clean(gridStepH, 2, 64), cm = min(Self.maxUnsettledObservations, max(0, consecutiveMismatches))
    var out = WindowCapabilities(resizableW: rW, resizableH: rH, minW: mnW, minH: mnH, maxW: mxW, maxH: mxH, fixedW: fw, fixedH: fh, aspectRatio: Self.clean(aspectRatio, 0.05, 20), gridStepW: gsW, gridStepH: gsH, gridBaseW: gsW != nil ? Self.clean(gridBaseW, 0, 4096) : nil, gridBaseH: gsH != nil ? Self.clean(gridBaseH, 0, 4096) : nil, settleTolerance: Self.cleanTol(settleTolerance), consecutiveMismatches: cm, converged: converged || cm >= Self.maxUnsettledObservations || accessDenied, observationCount: max(0, observationCount), accessDenied: accessDenied)
    (out.lastActualW, out.lastActualH, out.lastRequestedW, out.lastRequestedH) = (Self.cleanPos(lastActualW), Self.cleanPos(lastActualH), Self.cleanPos(lastRequestedW), Self.cleanPos(lastRequestedH)); return out
  }

  var effectiveMinWidth: CGFloat { let s = sanitized(); return s.fixedW ?? s.minW ?? 0 }
  var effectiveMinHeight: CGFloat { let s = sanitized(); return s.fixedH ?? s.minH ?? 0 }
  var effectiveToleranceW: CGFloat { let t = Self.cleanTol(settleTolerance); return Self.clean(gridStepW, 2, 64).map { max(t, $0 + 1) } ?? t }
  var effectiveToleranceH: CGFloat { let t = Self.cleanTol(settleTolerance); return Self.clean(gridStepH, 2, 64).map { max(t, $0 + 1) } ?? t }
  var hasFixedOrAspectOrWideMin: Bool { let s = sanitized(); return !s.resizableW || !s.resizableH || s.fixedW != nil || s.fixedH != nil || s.aspectRatio != nil || (s.minW.map { $0 > StageLayout.minRibbonColumnWidth } ?? false) }
  var constraintBadgeLabel: String? { let s = sanitized(); if s.fixedW != nil || s.fixedH != nil { return "固定尺寸" }; if s.aspectRatio != nil { return "比例锁定" }; if s.gridStepW != nil || s.gridStepH != nil { return "网格对齐" }; return (s.minW.map { $0 > StageLayout.minRibbonColumnWidth } ?? false) ? "宽窗" : nil }
  var constraintBadgeText: String? {
    let s = sanitized(), px: (CGFloat) -> Int = { Int(min(999_999.0, max(0.0, Double($0).rounded()))) }
    if let fw = s.fixedW, let fh = s.fixedH { return "固定尺寸 \(px(fw))×\(px(fh))" }; if let fw = s.fixedW { return "固定宽 \(px(fw))pt" }; if let fh = s.fixedH { return "固定高 \(px(fh))pt" }
    if let ar = s.aspectRatio { let ps: [(CGFloat, String)] = [(16 / 9, "16:9"), (4 / 3, "4:3"), (1, "1:1"), (9 / 16, "9:16"), (16 / 10, "16:10"), (21 / 9, "21:9")]; return "比例锁定 \(ps.first { abs(ar - $0.0) / $0.0 <= 0.03 }?.1 ?? String(format: "%.2f", Double(ar)))" }
    if let gw = s.gridStepW, let gh = s.gridStepH { return "网格对齐 \(px(gw))×\(px(gh))" }; if let g = s.gridStepW ?? s.gridStepH { return "网格对齐 \(px(g))pt" }
    return s.minW.flatMap { $0 > StageLayout.minRibbonColumnWidth ? "最小宽 \(px($0))pt" : nil }
  }
  func isSettledFor(current: CGRect, target: CGRect) -> Bool {
    if accessDenied { return true }; guard StageLayout.isFiniteRect(current), StageLayout.isFiniteRect(target) else { return false }
    let c = current.standardized, t = target.standardized, pTol = Self.cleanTol(settleTolerance)
    return abs(c.minX - t.minX) <= pTol && abs(c.minY - t.minY) <= pTol && abs(c.width - t.width) <= effectiveToleranceW && abs(c.height - t.height) <= effectiveToleranceH
  }
  func fit(in slot: CGRect) -> CGRect { fitWindowInSlot(slot: slot, capabilities: self) }

  @discardableResult
  mutating func observeActualFrame(requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome {
    self = sanitized(); observationCount &+= 1; let tol = settleTolerance
    let validAct = StageLayout.isFiniteRect(actual) && actual.width > 0 && actual.height > 0, aRect = validAct ? actual.standardized : .zero
    if hint.accessDenied {
      accessDenied = true; resizableW = false; resizableH = false
      if validAct { (fixedW, minW, maxW, lastActualW) = (aRect.width, aRect.width, aRect.width, aRect.width); (fixedH, minH, maxH, lastActualH) = (aRect.height, aRect.height, aRect.height, aRect.height) }
      consecutiveMismatches = 0; converged = true; return .settled
    }
    func applyHint(_ hMn: CGFloat?, _ hMx: CGFloat?, _ hRes: Bool?, _ act: CGFloat, _ res: inout Bool, _ mn: inout CGFloat?, _ mx: inout CGFloat?, _ fx: inout CGFloat?) {
      if let v = Self.cleanPos(hMn) { mn = v }; if let v = Self.cleanPos(hMx) { mx = v }; if hRes == false { res = false; if validAct { (fx, mn, mx) = (act, act, act) } }
      if let lo = mn, let hi = mx, abs(hi - lo) <= tol || lo > hi { let f = validAct ? min(max(act, min(lo, hi)), max(lo, hi)) : lo; (fx, res, mn, mx) = (f, false, f, f) }
    }
    applyHint(hint.minW, hint.maxW, hint.resizableW, aRect.width, &resizableW, &minW, &maxW, &fixedW); applyHint(hint.minH, hint.maxH, hint.resizableH, aRect.height, &resizableH, &minH, &maxH, &fixedH)
    guard validAct, StageLayout.isFiniteRect(requested), requested.width > 0, requested.height > 0 else {
      if converged { return consecutiveMismatches >= Self.maxUnsettledObservations ? .convergedByBound : .settled }
      consecutiveMismatches = min(Self.maxUnsettledObservations, consecutiveMismatches + 1); converged = consecutiveMismatches >= Self.maxUnsettledObservations; return converged ? .convergedByBound : .updated
    }
    let rRect = requested.standardized, effTolW = effectiveToleranceW, effTolH = effectiveToleranceH, wOk = abs(aRect.width - rRect.width) <= effTolW, hOk = abs(aRect.height - rRect.height) <= effTolH
    if wOk && hOk {
      if fixedW == nil { if let lo = minW, aRect.width + tol < lo { minW = nil }; if let hi = maxW, aRect.width > hi + tol { maxW = nil } }
      if fixedH == nil { if let lo = minH, aRect.height + tol < lo { minH = nil }; if let hi = maxH, aRect.height > hi + tol { maxH = nil } }
      (lastActualW, lastActualH, lastRequestedW, lastRequestedH) = (aRect.width, aRect.height, rRect.width, rRect.height); consecutiveMismatches = 0; converged = true; return .settled
    }
    let sameReq = lastRequestedW.map { abs(rRect.width - $0) <= tol } == true && lastRequestedH.map { abs(rRect.height - $0) <= tol } == true
    if converged && (consecutiveMismatches >= Self.maxUnsettledObservations || (fixedW != nil && fixedH != nil) || sameReq) { return .convergedByBound }
    consecutiveMismatches = min(Self.maxUnsettledObservations, consecutiveMismatches + 1); var learnedAR = false
    if let pW = lastActualW, let pH = lastActualH, pW > 10, pH > 10, aRect.width > 10, aRect.height > 10, abs(aRect.width - pW) > tol, abs(aRect.height - pH) > tol {
      let rP = pW / pH, rC = aRect.width / aRect.height
      if rP.isFinite, rC.isFinite, rC >= 0.05, rC <= 20, abs(rC - rP) / max(rP, 0.05) <= 0.03 {
        aspectRatio = (rP + rC) * 0.5; if hint.maxW == nil { maxW = nil }; if hint.maxH == nil { maxH = nil }
        if hint.resizableW != false { fixedW = nil; resizableW = true }; if hint.resizableH != false { fixedH = nil; resizableH = true }; learnedAR = true
      }
    }
    if !learnedAR {
      if !wOk { Self.learnAxis(aRect.width, rRect.width, effTolW, tol, Self.minPopupWidth, lastActualW, lastRequestedW, aspectRatio != nil, &resizableW, &minW, &maxW, &fixedW, &gridStepW, &gridBaseW) }
      if !hOk { Self.learnAxis(aRect.height, rRect.height, effTolH, tol, Self.minPopupHeight, lastActualH, lastRequestedH, aspectRatio != nil, &resizableH, &minH, &maxH, &fixedH, &gridStepH, &gridBaseH) }
    }
    (lastActualW, lastActualH, lastRequestedW, lastRequestedH) = (aRect.width, aRect.height, rRect.width, rRect.height)
    if consecutiveMismatches >= Self.maxUnsettledObservations {
      func bound(_ ok: Bool, _ req: CGFloat, _ act: CGFloat, _ res: inout Bool, _ mn: inout CGFloat?, _ mx: inout CGFloat?, _ fx: inout CGFloat?, _ gs: inout CGFloat?) {
        guard !ok else { return }; let sf = req - act
        if gs != nil && res && fx == nil && sf > 0 && sf <= Self.maxGridStepPx { gs = min(Self.maxGridStepPx, max(2, max(gs ?? sf, sf))) } else { (fx, res, mn, mx) = (act, false, act, act) }
      }
      bound(wOk, rRect.width, aRect.width, &resizableW, &minW, &maxW, &fixedW, &gridStepW); bound(hOk, rRect.height, aRect.height, &resizableH, &minH, &maxH, &fixedH, &gridStepH); converged = true; return .convergedByBound
    }
    converged = false; return .updated
  }
  private static func learnAxis(_ act: CGFloat, _ req: CGFloat, _ effTol: CGFloat, _ tol: CGFloat, _ floorMin: CGFloat, _ prevAct: CGFloat?, _ prevReq: CGFloat?, _ hasAR: Bool, _ res: inout Bool, _ mn: inout CGFloat?, _ mx: inout CGFloat?, _ fx: inout CGFloat?, _ gs: inout CGFloat?, _ gb: inout CGFloat?) {
    if act - req > effTol { let nextMin = max(mn ?? 0, act); mn = nextMin; if let hi = mx, hi <= nextMin + tol { (fx, res, mn, mx) = (nextMin, false, nextMin, nextMin) }; return }
    let sf = req - act, stuck = prevAct.map { abs(act - $0) <= 1.5 } == true && prevReq.map { abs(req - $0) > tol } == true
    if stuck && sf > maxGridStepPx { (fx, res, mn, mx) = (act, false, act, act) }
    else if sf <= maxGridStepPx && act >= floorMin && res && fx == nil {
      let d = prevAct.map { abs(act - $0) }, cand = (d != nil && d! >= 2 && d! <= maxGridStepPx) ? max(sf, d!) : sf, step = min(maxGridStepPx, max(2, max(gs ?? cand, cand))); gs = step; gb = positiveMod(act, step)
    } else if !hasAR { mx = act; if let lo = mn, lo >= act - tol { (fx, res, mn, mx) = (act, false, act, act) } }
  }
}
@discardableResult func observeActualFrame(_ caps: inout WindowCapabilities, requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome { caps.observeActualFrame(requested: requested, actual: actual, hint: hint) }

func fitWindowInSlot(slot: CGRect, capabilities: WindowCapabilities) -> CGRect {
  guard StageLayout.isFiniteRect(slot) else { return .zero }; let s = slot.standardized; guard s.width > 0, s.height > 0 else { return CGRect(origin: s.origin, size: .zero) }
  let c = capabilities.sanitized(), ubW = (c.fixedW ?? c.maxW).map { min($0, s.width) } ?? s.width, ubH = (c.fixedH ?? c.maxH).map { min($0, s.height) } ?? s.height
  let lbW = (c.fixedW ?? c.minW).map { min($0, ubW) } ?? 0, lbH = (c.fixedH ?? c.minH).map { min($0, ubH) } ?? 0; var w = min(s.width, max(lbW, ubW)), h = min(s.height, max(lbH, ubH))
  if let ar = c.aspectRatio {
    if c.fixedW != nil && c.fixedH == nil { h = min(ubH, max(lbH, w / ar)) }
    else if c.fixedH != nil && c.fixedW == nil { w = min(ubW, max(lbW, h * ar)) }
    else if c.fixedW == nil && c.fixedH == nil { let tw = h * ar, sc = max(1, max(w, tw)); if abs(w - tw) > 1e-9 * sc { if w > tw { w = min(s.width, max(0, tw)) } else { h = min(s.height, max(0, w / ar)) } } }
  } else {
    if c.resizableW && c.fixedW == nil, let step = c.gridStepW { w = WindowCapabilities.snapGrid(limit: w, lb: lbW, base: c.gridBaseW ?? 0, step: step) }
    if c.resizableH && c.fixedH == nil, let step = c.gridStepH { h = WindowCapabilities.snapGrid(limit: h, lb: lbH, base: c.gridBaseH ?? 0, step: step) }
  }
  w = min(s.width, max(0, w)); h = min(s.height, max(0, h))
  let x = max(s.minX, min(s.maxX, s.minX + floor(max(0, (s.width - w) * 0.5)))), y = max(s.minY, min(s.maxY, s.minY + floor(max(0, (s.height - h) * 0.5))))
  let out = CGRect(x: x, y: y, width: WindowCapabilities.clampSpanInside(origin: x, span: w, maxEdge: s.maxX), height: WindowCapabilities.clampSpanInside(origin: y, span: h, maxEdge: s.maxY))
  return StageLayout.isFiniteRect(out) ? out : CGRect(origin: s.origin, size: .zero)
}
func planAdaptiveColumns(stageSlot: CGRect, capabilities: [WindowCapabilities], desiredCols: Int, minColumnWidth: CGFloat = StageLayout.minRibbonColumnWidth) -> AdaptiveColumnPlan {
  guard StageLayout.isFiniteRect(stageSlot) else { return .empty }
  let slot = stageSlot.standardized, maxCols = min(max(0, desiredCols), capabilities.count); guard maxCols > 0, slot.width > 0, slot.height > 0 else { return .empty }
  let minCol = (minColumnWidth.isFinite && minColumnWidth > 0) ? minColumnWidth : StageLayout.minRibbonColumnWidth, reqMins = capabilities.prefix(maxCols).map(\.effectiveMinWidth)
  for cols in stride(from: maxCols, through: 1, by: -1) {
    if let colSlots = StageLayout.fitRibbonColumnsZeroOverlap(in: slot, minWidths: Array(reqMins.prefix(cols)), minColumnWidth: minCol) {
      return AdaptiveColumnPlan(effectiveCols: cols, degraded: cols < maxCols, columnSlots: colSlots, fittedRects: zip(colSlots, capabilities.prefix(cols)).map { fitWindowInSlot(slot: $0, capabilities: $1) })
    }
  }
  return AdaptiveColumnPlan(effectiveCols: 1, degraded: maxCols > 1, columnSlots: [slot], fittedRects: [fitWindowInSlot(slot: slot, capabilities: capabilities[0])])
}

// MARK: - 5-Class Smart Window Classifier & O(1) Pre-AX Filter (`INV-038/060/062`)

private let transientOverlayBundles: Set<String> = [
  "com.apple.spotlight", "com.raycast.macos", "com.runningwithcrayons.alfred", "at.obdev.launchbar", "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.loginwindow",
  "com.apple.screensaver.engine", "com.apple.usernotificationcenter", "com.apple.dock", "com.apple.systemuiserver", "com.apple.windowmanager", "com.apple.textinputmenuagent", "com.apple.textinputswitcher",
  "com.apple.characterpaletteim", "com.apple.emojipicker", "com.apple.securityagent", "com.apple.universalaccessauthwarn", "com.apple.coreservices.uiagent", "com.apple.quicklook.uiservice",
  "com.apple.screencaptureui", "com.apple.siri", "com.apple.siri.launcher", "com.apple.cursoruiviewservice", "com.apple.appkit.xpc.openandsavepanelservice", "com.apple.safariplatformsupport.helper", "com.apple.autofillpanelservice", "com.apple.cuaservice",
]
private let overlaySubstrings = [".inputmethod.", "notificationcenter", "controlcenter", "screensaver", "screencapture", "textinput", "cursoruiviewservice", "openandsavepanelservice", "safariplatformsupport.helper", "autofillpanelservice"]
private let mediaPreviewKeywords = ["图片查看", "视频播放", "图片预览", "媒体预览", "视频查看", "查看图片", "quick look", "image preview", "media viewer", "picture in picture", "画中画", "photo viewer", "video player"]
private let mediaFileExts = [".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic", ".mp4", ".mov", ".mkv", ".webm"]
private let chatOrBrowserHosts = ["wechat", "xinwechat", "tencent.qq", "lark", "feishu", "dingtalk", "slack", "discord", "telegram", "chrome", "safari", "firefox", "edgemac", "brave", "thebrowser", "vivaldi", "opera", "whatsapp", "mobilesms", "wework", "wxwork"]

func isTransientSystemOverlayBundleId(_ bundleId: String) -> Bool {
  let l = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); guard !l.isEmpty else { return false }
  return transientOverlayBundles.contains(l) || l.hasPrefix("com.apple.inputmethod") || l.hasPrefix("com.apple.siri.") || overlaySubstrings.contains { l.contains($0) }
}
func isQuickLookOrPiP(bundleId: String = "", ownerName: String = "", title: String = "") -> Bool {
  let s = "\(bundleId.lowercased())|\(ownerName.lowercased())|\(title.lowercased())"
  return ["quicklook", "quick look", "pipagent", "pictureinpicture", "picture in picture", "pipview", "画中画"].contains { s.contains($0) }
}
func isMediaPreviewTitle(_ title: String, bundleId: String = "", ownerName: String = "") -> Bool {
  let t = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); guard !t.isEmpty else { return false }
  if mediaPreviewKeywords.contains(where: { t.contains($0) }) { return true }
  let host = "\(bundleId.lowercased()) \(ownerName.lowercased())"
  return chatOrBrowserHosts.contains(where: { host.contains($0) }) && mediaFileExts.contains(where: { t.hasSuffix($0) })
}
func preAXClassify(layer: Int, alpha: Double, sharingState: Int = 1, bounds: CGRect, title: String, ownerName: String = "", bundleId: String = "", isOwnApp: Bool = false, isRegularApp: Bool = true, isOnscreen: Bool = true, hasMainSibling: Bool = false) -> PreAXVerdict {
  guard !isOwnApp, StageLayout.isFiniteRect(bounds), alpha.isFinite, alpha > 0.01, sharingState != 0 else { return .rejectSystemOverlay }
  let r = bounds.standardized; guard r.width > 0, r.height > 0 else { return .rejectSystemOverlay }; let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
  if isQuickLookOrPiP(bundleId: bundleId, ownerName: ownerName, title: trimmed) { return (r.width >= WindowCapabilities.minPopupWidth && r.height >= WindowCapabilities.minPopupHeight) ? .candidateMediaLightbox : .rejectTransientMenu }
  if layer != 0 || !isRegularApp || isTransientSystemOverlayBundleId(bundleId) { return .rejectSystemOverlay }
  if r.width < WindowCapabilities.minPopupWidth || r.height < WindowCapabilities.minPopupHeight { return .rejectTransientMenu }
  if trimmed.isEmpty && (!isOnscreen || r.height < 64 || r.width < 90 || (r.height < 220 && (r.width / r.height) > 5.0)) { return .rejectTransientMenu }
  return (hasMainSibling && isMediaPreviewTitle(trimmed, bundleId: bundleId, ownerName: ownerName)) ? .candidateMediaLightbox : .needsAXOrMain
}
func isUtilityPalette(subrole: String, role: String = "", isModal: Bool = false, isMain: Bool = false, hasTitle: Bool = true, size: CGSize = CGSize(width: 240, height: 400)) -> Bool {
  if isModal || subrole == "AXSheet" || role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog" { return false }
  if ["AXFloatingWindow", "AXSystemFloatingWindow", "AXInspector", "AXUtility", "AXDrawer"].contains(subrole) || role == "AXPopover" { return true }
  return !isMain && !hasTitle && !StageLayout.isManageableWindowSize(width: size.width, height: size.height)
}
func classifyWindowClass(role: String, subrole: String, title: String = "", rect: CGRect, isModal: Bool = false, isMain: Bool = false, hasParentWindow: Bool = false, hasCloseButton: Bool = false, hasZoomButton: Bool = false, hasMinimizeButton: Bool = false, hasFullScreenButton: Bool = false, sizeSettable: Bool = true, hasMainSibling: Bool = false, bundleId: String = "", ownerName: String = "", isRegularApp: Bool = true, layer: Int = 0, capabilities: WindowCapabilities? = nil) -> WindowClass {
  guard StageLayout.isFiniteRect(rect) else { return .systemOverlayOrNotification }; let r = rect.standardized; guard r.width > 0, r.height > 0 else { return .systemOverlayOrNotification }
  let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines), qlPip = isQuickLookOrPiP(bundleId: bundleId, ownerName: ownerName, title: trimmed)
  if !qlPip && (layer != 0 || !isRegularApp || isTransientSystemOverlayBundleId(bundleId)) { return .systemOverlayOrNotification }
  if r.width < WindowCapabilities.minPopupWidth || r.height < WindowCapabilities.minPopupHeight || ["AXMenu", "AXPopover", "AXHelpTag", "AXMenuBar", "AXMenuItem", "AXScrollArea"].contains(role) { return .transientMenuOrPopover }
  if qlPip { return .mediaLightbox }
  let isSheet = (subrole == "AXSheet" || role == "AXSheet"), hasAnyBtn = hasCloseButton || hasZoomButton || hasMinimizeButton || hasFullScreenButton
  if isUtilityPalette(subrole: subrole, role: role, isModal: isModal, isMain: isMain, hasTitle: !trimmed.isEmpty, size: r.size) || (trimmed.isEmpty && r.height < 220 && (r.width / r.height) > 5.0) { return .transientMenuOrPopover }
  if !isModal && !isSheet && !hasAnyBtn && ((!isMain && subrole != "AXStandardWindow") || (hasParentWindow && !isMediaPreviewTitle(trimmed, bundleId: bundleId, ownerName: ownerName))) { return .transientMenuOrPopover }
  if (hasMainSibling && isMediaPreviewTitle(trimmed, bundleId: bundleId, ownerName: ownerName)) || ((hasMainSibling || hasParentWindow) && hasCloseButton && !hasMinimizeButton && !hasZoomButton) { return .mediaLightbox }
  if isModal || isSheet || subrole == "AXDialog" || subrole == "AXSystemDialog" || (hasParentWindow && subrole != "AXStandardWindow") { return .mediaLightbox }
  if !StageLayout.isManageableWindowSize(width: r.width, height: r.height) { return hasCloseButton ? .mediaLightbox : .transientMenuOrPopover }
  let constrained = !sizeSettable || (hasAnyBtn && !hasZoomButton && !hasFullScreenButton) || (capabilities?.hasFixedOrAspectOrWideMin == true)
  return constrained ? .fixedConstraintMain : .adaptiveMain
}
func classifyWindowRole(isMainCandidate: Bool, hasOwner: Bool, isDialogOrFloating: Bool, isSheet: Bool, rect: CGRect, parentRect: CGRect? = nil, isUtilityPalette: Bool = false) -> WindowRole {
  guard StageLayout.isFiniteRect(rect) else { return .utility }; let r = rect.standardized; guard r.width > 0, r.height > 0 else { return .utility }
  if isSheet { return .sheet }; if isUtilityPalette || r.width < WindowCapabilities.minPopupWidth || r.height < WindowCapabilities.minPopupHeight { return .utility }; if isDialogOrFloating { return .popup }
  if hasOwner { let hid = parentRect.map { !StageLayout.isFiniteRect($0) || $0.standardized.width < WindowCapabilities.minPopupWidth || $0.standardized.height < WindowCapabilities.minPopupHeight } ?? false; return (isMainCandidate && hid) ? .main : .popup }
  if isMainCandidate { return .main }; guard StageLayout.isManageableWindowSize(width: r.width, height: r.height) else { return .utility }
  if let p = parentRect, StageLayout.isFiniteRect(p) { let sp = p.standardized; if sp.width > 0, sp.height > 0, (r.width * r.height) < (sp.width * sp.height) * 0.65 { return .popup } }; return .main
}
func clampRoleRect(role: WindowRole, rect: CGRect, safeRect: CGRect, stageBounds: CGRect) -> CGRect? { (role == .popup || role == .sheet) ? StageLayout.clampPopupRect(rect, into: safeRect, stageBounds: stageBounds) : nil }

struct CapabilityRegistry: Equatable, Sendable {
  static let defaultMaxEntries = 256
  private var byKey: [String: WindowCapabilities] = [:]
  private var lruByKey: [String: UInt64] = [:]
  private var nextSeq: UInt64 = 1
  let maxEntries: Int
  init(maxEntries: Int = CapabilityRegistry.defaultMaxEntries) { self.maxEntries = max(1, maxEntries) }
  static func == (lhs: CapabilityRegistry, rhs: CapabilityRegistry) -> Bool { lhs.byKey == rhs.byKey }
  var count: Int { byKey.count }; var isEmpty: Bool { byKey.isEmpty }
  func get(_ key: String) -> WindowCapabilities? { byKey[key] }; func getOrDefault(_ key: String) -> WindowCapabilities { byKey[key] ?? WindowCapabilities() }
  private mutating func touch(_ key: String) {
    if nextSeq == UInt64.max {
      let ordered = lruByKey.sorted { $0.value < $1.value }.map(\.key)
      lruByKey.removeAll(keepingCapacity: true)
      var seq: UInt64 = 1
      for k in ordered { lruByKey[k] = seq; seq &+= 1 }
      nextSeq = seq
    }
    lruByKey[key] = nextSeq; nextSeq &+= 1
  }
  private mutating func enforceCap() {
    guard byKey.count > maxEntries else { return }
    let dropCount = byKey.count - maxEntries
    let victims = byKey.keys.sorted { (lruByKey[$0] ?? 0) < (lruByKey[$1] ?? 0) }.prefix(dropCount)
    for k in victims { byKey.removeValue(forKey: k); lruByKey.removeValue(forKey: k) }
  }
  mutating func set(_ key: String, _ caps: WindowCapabilities) { byKey[key] = caps.sanitized(); touch(key); enforceCap() }
  @discardableResult mutating func observe(key: String, requested: CGRect, actual: CGRect, hint: ResizableHint = .unknown) -> FrameObservationOutcome { var e = byKey[key] ?? WindowCapabilities(); let o = e.observeActualFrame(requested: requested, actual: actual, hint: hint); byKey[key] = e; touch(key); enforceCap(); return o }
  func fit(key: String, in slot: CGRect) -> CGRect { fitWindowInSlot(slot: slot, capabilities: getOrDefault(key)) }
  mutating func remove(_ key: String) { byKey.removeValue(forKey: key); lruByKey.removeValue(forKey: key) }
  mutating func removeAll() { byKey.removeAll(); lruByKey.removeAll(); nextSeq = 1 }
}

// MARK: - Persistent Scale-Bucketed Capability Store (`BUG-085` / `INV-047`)

struct PersistedCapabilityRecord: Codable, Equatable, Sendable {
  var key: String; var scaleMilli: Int; var capabilities: WindowCapabilities; var updatedAt: Double; var confidence: Int; var ttlSeconds: Double; var lruSeq: UInt64
  init(key: String, scaleMilli: Int, capabilities: WindowCapabilities, updatedAt: Double, confidence: Int = 1, ttlSeconds: Double = CapabilityStore.defaultTTLSeconds, lruSeq: UInt64 = 0) { (self.key, self.scaleMilli, self.capabilities, self.updatedAt, self.confidence, self.ttlSeconds, self.lruSeq) = (key, scaleMilli, capabilities, updatedAt, confidence, ttlSeconds, lruSeq) }
  private enum CodingKeys: String, CodingKey { case key, scaleMilli, capabilities, updatedAt, confidence, ttlSeconds, lruSeq }
  private enum LegacyKeys: String, CodingKey { case appKey, displayScaleMilli }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self), leg = try? decoder.container(keyedBy: LegacyKeys.self)
    key = try c.decodeIfPresent(String.self, forKey: .key) ?? (try? leg?.decodeIfPresent(String.self, forKey: .appKey)) ?? ""
    scaleMilli = try c.decodeIfPresent(Int.self, forKey: .scaleMilli) ?? (try? leg?.decodeIfPresent(Int.self, forKey: .displayScaleMilli)) ?? 0
    capabilities = try c.decode(WindowCapabilities.self, forKey: .capabilities); updatedAt = try c.decode(Double.self, forKey: .updatedAt)
    if let i = try? c.decodeIfPresent(Int.self, forKey: .confidence) { confidence = i }
    else if let d = try? c.decodeIfPresent(Double.self, forKey: .confidence), d.isFinite { confidence = (d <= 1 && d > 0) ? 1 : Int(min(Double(Int32.max), max(0, d.rounded()))) } else { confidence = 1 }
    ttlSeconds = try c.decodeIfPresent(Double.self, forKey: .ttlSeconds) ?? CapabilityStore.defaultTTLSeconds; lruSeq = try c.decodeIfPresent(UInt64.self, forKey: .lruSeq) ?? 0
  }
  var isValid: Bool { !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && CapabilityStore.isValidScaleMilli(scaleMilli) && updatedAt.isFinite && updatedAt >= 0 && ttlSeconds.isFinite && ttlSeconds > 0 && confidence >= 0 && capabilities.isPersistentlyValid }
  func isExpired(now: Double, defaultTTL: Double = CapabilityStore.defaultTTLSeconds) -> Bool { guard now.isFinite, now >= 0 else { return true }; let ttl = (ttlSeconds.isFinite && ttlSeconds > 0) ? ttlSeconds : defaultTTL; return (ttl.isFinite && ttl > 0) ? (now < updatedAt || (now - updatedAt) > ttl) : false }
}

struct CapabilityStore: Codable, Equatable, Sendable {
  static let maxEntries = 256, defaultTTLSeconds: Double = 30 * 86_400, storageKey = "window_capabilities_v3", clockRollbackGraceSeconds: Double = 300
  private struct CacheKey: Hashable, Comparable, Sendable { let key: String; let scaleMilli: Int; static func < (l: Self, r: Self) -> Bool { l.key != r.key ? l.key < r.key : l.scaleMilli < r.scaleMilli } }
  private struct LossyRecord: Decodable { let value: PersistedCapabilityRecord?; init(from d: Decoder) { value = try? PersistedCapabilityRecord(from: d) } }
  private struct RecordsBox: Decodable { let records: [LossyRecord]? }
  let maxEntries: Int; let defaultTTLSeconds: Double; private var entries: [CacheKey: PersistedCapabilityRecord] = [:]; private var nextLruSeq: UInt64 = 1
  static func isPersistableAppKey(_ key: String) -> Bool {
    let t = key.trimmingCharacters(in: .whitespacesAndNewlines), l = t.lowercased()
    guard !t.isEmpty else { return false }
    if l.contains("#win-") || l.contains("#pid-") || l.hasPrefix("unknown.") || l.hasPrefix("app-unknown-") || l == "unknown" { return false }
    return true
  }
  static func scaleToMilli(_ s: CGFloat) -> Int { guard s.isFinite, s > 0 else { return 1000 }; let v = Double(s) * 1000; return v.isFinite ? Int(min(8000, max(500, v.rounded()))) : 8000 }
  static func isValidScaleMilli(_ scaleMilli: Int) -> Bool { (500...8000).contains(scaleMilli) }
  init(maxEntries: Int = CapabilityStore.maxEntries, defaultTTLSeconds: Double = CapabilityStore.defaultTTLSeconds) { self.maxEntries = max(1, maxEntries); self.defaultTTLSeconds = (defaultTTLSeconds.isFinite && defaultTTLSeconds > 0) ? defaultTTLSeconds : Self.defaultTTLSeconds }
  private enum CodingKeys: String, CodingKey { case version, maxEntries, defaultTTLSeconds, records }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(maxEntries: max(1, (try? c.decodeIfPresent(Int.self, forKey: .maxEntries)) ?? Self.maxEntries), defaultTTLSeconds: (try? c.decodeIfPresent(Double.self, forKey: .defaultTTLSeconds)) ?? Self.defaultTTLSeconds)
    if let lossy = try? c.decodeIfPresent([LossyRecord].self, forKey: .records) { ingestRawRecords(lossy.compactMap(\.value), now: nil) }
  }
  func encode(to encoder: Encoder) throws { var c = encoder.container(keyedBy: CodingKeys.self); try c.encode(1, forKey: .version); try c.encode(maxEntries, forKey: .maxEntries); try c.encode(defaultTTLSeconds, forKey: .defaultTTLSeconds); try c.encode(allRecords, forKey: .records) }
  var count: Int { entries.count }; var isEmpty: Bool { entries.isEmpty }
  var allRecords: [PersistedCapabilityRecord] { entries.values.filter(\.isValid).sorted { $0.key != $1.key ? $0.key < $1.key : $0.scaleMilli < $1.scaleMilli } }
  func lookup(key: String, scaleMilli: Int, now: Double) -> WindowCapabilities? { let t = key.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty, Self.isValidScaleMilli(scaleMilli), let rec = entries[CacheKey(key: t, scaleMilli: scaleMilli)], rec.isValid, !rec.isExpired(now: now, defaultTTL: defaultTTLSeconds) else { return nil }; return rec.capabilities.sanitized() }
  func warmFit(key: String, scaleMilli: Int, slot: CGRect, now: Double) -> (rect: CGRect, warmHit: Bool) { lookup(key: key, scaleMilli: scaleMilli, now: now).map { (fitWindowInSlot(slot: slot, capabilities: $0), true) } ?? (fitWindowInSlot(slot: slot, capabilities: WindowCapabilities()), false) }
  @discardableResult mutating func upsert(key: String, scaleMilli: Int, capabilities: WindowCapabilities, now: Double, confidence: Int = 1, ttlSeconds: Double? = nil) -> Bool {
    let t = key.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty, Self.isValidScaleMilli(scaleMilli), now.isFinite, now >= 0, capabilities.isPersistentlyValid else { return false }
    let effTTL = ttlSeconds.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? defaultTTLSeconds, cleanCaps = capabilities.sanitized(), ck = CacheKey(key: t, scaleMilli: scaleMilli)
    let cleanConf = max(0, confidence)
    let semanticallyUnchanged: Bool
    if let existing = entries[ck], existing.capabilities == cleanCaps, existing.confidence == cleanConf, abs(existing.ttlSeconds - effTTL) < 1e-6, now >= existing.updatedAt, (now - existing.updatedAt) < min(effTTL * 0.25, 3600) {
      semanticallyUnchanged = true
    } else {
      semanticallyUnchanged = false
    }
    if nextLruSeq >= UInt64.max - 1024 { compactLruSequences() }
    let seq = nextLruSeq; nextLruSeq &+= 1
    let storedUpdatedAt = semanticallyUnchanged ? (entries[ck]?.updatedAt ?? now) : now
    entries[ck] = PersistedCapabilityRecord(key: t, scaleMilli: scaleMilli, capabilities: cleanCaps, updatedAt: storedUpdatedAt, confidence: cleanConf, ttlSeconds: effTTL, lruSeq: seq)
    let ttl = defaultTTLSeconds, beforeCount = entries.count
    entries = entries.filter { _, rec in
      guard rec.isValid else { return false }
      let eff = (rec.ttlSeconds.isFinite && rec.ttlSeconds > 0) ? rec.ttlSeconds : ttl
      if now >= rec.updatedAt { return (now - rec.updatedAt) <= eff }
      // Tolerate minor NTP clock rollback (<= 5 min) without wiping persisted capabilities on write.
      return (rec.updatedAt - now) <= Self.clockRollbackGraceSeconds
    }
    enforceLRUCap()
    return !semanticallyUnchanged || entries.count != beforeCount
  }
  @discardableResult mutating func pruneEphemeralKeys() -> Int {
    let before = entries.count
    entries = entries.filter { Self.isPersistableAppKey($0.key.key) }
    return before - entries.count
  }
  @discardableResult mutating func resetKey(_ key: String) -> Int { let t = key.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return 0 }; let before = entries.count; entries = entries.filter { $0.key.key != t }; return before - entries.count }
  mutating func reset(key: String) { _ = resetKey(key) }
  @discardableResult mutating func reset(key: String, scaleMilli: Int) -> Bool { let t = key.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty, Self.isValidScaleMilli(scaleMilli) else { return false }; return entries.removeValue(forKey: CacheKey(key: t, scaleMilli: scaleMilli)) != nil }
  mutating func removeAll() { entries.removeAll(); nextLruSeq = 1 }
  func encodeJSON() -> Data? { let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]; return try? enc.encode(self) }
  static func decodeJSON(_ data: Data, now: Double, maxEntries: Int = CapabilityStore.maxEntries, defaultTTLSeconds: Double = CapabilityStore.defaultTTLSeconds) -> CapabilityStore {
    var store = CapabilityStore(maxEntries: maxEntries, defaultTTLSeconds: defaultTTLSeconds); guard !data.isEmpty else { return store }
    let dec = JSONDecoder(), raw = (try? dec.decode(RecordsBox.self, from: data))?.records ?? (try? dec.decode([LossyRecord].self, from: data)) ?? (try? dec.decode([String: LossyRecord].self, from: data)).map { Array($0.values) }
    if let raw { store.ingestRawRecords(raw.compactMap(\.value), now: now) }; return store
  }
  private mutating func compactLruSequences() {
    let ordered = entries.sorted { a, b in
      if a.value.lruSeq != b.value.lruSeq { return a.value.lruSeq < b.value.lruSeq }
      if a.value.updatedAt != b.value.updatedAt { return a.value.updatedAt < b.value.updatedAt }
      return a.key < b.key
    }
    var seq: UInt64 = 1
    for (k, var rec) in ordered { rec.lruSeq = seq; entries[k] = rec; seq &+= 1 }
    nextLruSeq = seq
  }
  private mutating func ingestRawRecords(_ rawRecords: [PersistedCapabilityRecord], now: Double?) {
    let hardIngestCap = max(maxEntries * 8, 2048)
    let bounded = rawRecords.count > hardIngestCap ? Array(rawRecords.suffix(hardIngestCap)) : rawRecords
    var maxSeq: UInt64 = 0, needsCompact = false
    for var rec in bounded where rec.isValid && (now.map { !rec.isExpired(now: $0, defaultTTL: defaultTTLSeconds) } ?? true) {
      rec.key = rec.key.trimmingCharacters(in: .whitespacesAndNewlines); rec.capabilities = rec.capabilities.sanitized()
      if rec.lruSeq == 0 || rec.lruSeq >= UInt64.max - 1024 {
        if rec.lruSeq >= UInt64.max - 1024 { needsCompact = true }
        maxSeq = maxSeq < UInt64.max - 1024 ? (maxSeq &+ 1) : maxSeq
        rec.lruSeq = maxSeq
      } else {
        maxSeq = max(maxSeq, rec.lruSeq)
      }
      let ck = CacheKey(key: rec.key, scaleMilli: rec.scaleMilli); if let ex = entries[ck], ex.updatedAt > rec.updatedAt { continue }; entries[ck] = rec
    }
    if needsCompact || maxSeq >= UInt64.max - 1024 { compactLruSequences() } else { nextLruSeq = max(nextLruSeq, maxSeq &+ 1) }
    enforceLRUCap()
  }
  private mutating func enforceLRUCap() {
    guard entries.count > maxEntries else { return }
    let dropCount = entries.count - maxEntries
    let victims = entries.sorted { a, b in
      a.value.lruSeq != b.value.lruSeq ? a.value.lruSeq < b.value.lruSeq : (a.value.updatedAt != b.value.updatedAt ? a.value.updatedAt < b.value.updatedAt : a.key < b.key)
    }.prefix(dropCount)
    for (k, _) in victims { entries.removeValue(forKey: k) }
  }
}

// MARK: - Auto-Adoption FSM, TilingWavePlanner & Z-Order (`INV-048/051/060/063`)

enum AdoptionDecision: Equatable, Sendable { case alreadyTiledVisible(entityId: String), adoptNewOrExternalApp(entityId: String?, pid: pid_t, bundleId: String), clampTransientPopup(windowId: Int), ignoreNonManageable }
struct ForegroundActivationInput: Equatable, Sendable {
  var frontPid: pid_t; var frontBundleId: String; var isOwnApp, isRegularActivationPolicy, isTransientSystemOverlay, hasBlockingModal: Bool
  var isInProgrammaticGraceWindow, isWithinAntiThrashCooldown, isOnStageDisplay, belongsToTiledApp: Bool
  var windowRole: WindowRole; var frontWindowId: Int?; var matchedEntityId: String?; var isVisibleInCurrentRibbon: Bool
  var stageActive: Bool = true, isNativeFullScreen: Bool = false, isUtilityPalette: Bool = false, windowClass: WindowClass? = nil
}
func classifyForegroundActivation(_ input: ForegroundActivationInput) -> AdoptionDecision {
  if let wc = input.windowClass, !wc.isManageableMain { return .ignoreNonManageable }
  if !input.stageActive || input.isOwnApp || !input.isRegularActivationPolicy || input.isTransientSystemOverlay || isTransientSystemOverlayBundleId(input.frontBundleId) || input.hasBlockingModal || input.isNativeFullScreen || input.isUtilityPalette || input.windowRole == .utility { return .ignoreNonManageable }
  if input.belongsToTiledApp && (input.windowRole == .popup || input.windowRole == .sheet) { return (input.frontWindowId.map { $0 > 0 } == true) ? .clampTransientPopup(windowId: input.frontWindowId!) : .ignoreNonManageable }
  let cleanEid = input.matchedEntityId.flatMap { let t = $0.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
  if let eid = cleanEid, input.isVisibleInCurrentRibbon { return .alreadyTiledVisible(entityId: eid) }
  if input.isInProgrammaticGraceWindow || input.isWithinAntiThrashCooldown || !input.isOnStageDisplay || input.windowRole != .main || input.frontPid <= 0 { return .ignoreNonManageable }
  return .adoptNewOrExternalApp(entityId: cleanEid, pid: input.frontPid, bundleId: input.frontBundleId)
}

enum TilingWavePlanner {
  static func groupByPid<T>(_ items: [T], pidOf: (T) -> pid_t) -> [[T]] { var order: [pid_t] = [], byPid: [pid_t: [T]] = [:]; for x in items { let k = pidOf(x) > 0 ? pidOf(x) : 0; if byPid[k] == nil { order.append(k) }; byPid[k, default: []].append(x) }; return order.compactMap { byPid[$0] } }
  static func planWaves<T>(_ items: [T], pidOf: (T) -> pid_t) -> [[T]] {
    var waves: [[T]] = [], nextByPid: [pid_t: Int] = [:], nextZero = 0
    for x in items { let pid = pidOf(x), idx = pid <= 0 ? { defer { nextZero += 1 }; return nextZero }() : { let i = nextByPid[pid] ?? 0; nextByPid[pid] = i + 1; return i }(); while waves.count <= idx { waves.append([]) }; waves[idx].append(x) }
    return waves
  }
  static func displacedEntityIds(prevVisible: [String], nextVisible: [String]) -> [String] { let nextSet = Set(nextVisible); var seen: Set<String> = []; return prevVisible.filter { !$0.isEmpty && !nextSet.contains($0) && seen.insert($0).inserted } }
}
func neighborPrewarmIds(ordered: [String], offset: Int, freeSlots: Int, pinnedCount: Int = 0) -> [String] { RibbonStrip.neighborPrewarmIds(ordered: ordered.filter { !$0.isEmpty }, offset: offset, freeSlots: max(1, freeSlots), pinnedCount: pinnedCount) }

struct ZOrderWindowEntry: Equatable, Sendable {
  let windowId: Int; let bounds: CGRect?; let isOwnStageWindow, isHostedLightbox: Bool
  init(windowId: Int, bounds: CGRect? = nil, isOwnStageWindow: Bool = false, isHostedLightbox: Bool = false) { (self.windowId, self.bounds, self.isOwnStageWindow, self.isHostedLightbox) = (windowId, bounds, isOwnStageWindow, isHostedLightbox) }
}
enum BackdropZOrderAction: Equatable, Sendable { case noOp, anchorBelow(windowId: Int), hoistBackdropThenRaiseTargets(targetWindowIds: [Int]) }
func computeBackdropZOrderAction(stack: [ZOrderWindowEntry], backdropWindowId: Int, targetWindowIds: [Int], stageBounds: CGRect?) -> BackdropZOrderAction {
  var ordered: [Int] = [], targetSet: Set<Int> = []; for wid in targetWindowIds where wid > 0 && targetSet.insert(wid).inserted { ordered.append(wid) }
  guard backdropWindowId > 0, !ordered.isEmpty else { return .noOp }
  var bdIdx: Int?, seen: Set<Int> = [], hosted: [Int] = [], hostedSet: Set<Int> = [], lowestWid: Int?, lowestIdx = -1, anyTargetBelow = false, minForeignIdx: Int?, anyForeignAbove = false
  for (i, e) in stack.enumerated() {
    if e.windowId == backdropWindowId { if bdIdx == nil { bdIdx = i }; continue }; if e.isOwnStageWindow { continue }
    if targetSet.contains(e.windowId) { seen.insert(e.windowId); lowestWid = e.windowId; lowestIdx = i; if bdIdx != nil { anyTargetBelow = true } }
    else if e.isHostedLightbox { if e.windowId > 0 && hostedSet.insert(e.windowId).inserted { hosted.append(e.windowId) }; lowestWid = e.windowId; lowestIdx = i; if bdIdx != nil { anyTargetBelow = true } }
    else if StageLayout.isForeignWindowInStage(windowRect: e.bounds, stageBounds: stageBounds) { if minForeignIdx == nil { minForeignIdx = i }; if bdIdx == nil { anyForeignAbove = true } }
  }
  let allPresent = seen.count == targetSet.count
  if bdIdx != nil && !anyTargetBelow && !anyForeignAbove && allPresent { return .noOp }
  if allPresent, let low = lowestWid, (minForeignIdx == nil || lowestIdx < minForeignIdx!) { return .anchorBelow(windowId: low) }
  return .hoistBackdropThenRaiseTargets(targetWindowIds: hosted + ordered)
}

// MARK: - Round 6 Single-Flight Coalescer, Shared Snapshot Cache Policy & Slot Reservation (`BUG-119/121/124/127`)

enum CoalesceDecision<Event: Equatable & Sendable>: Equatable, Sendable {
  case executeNow(Event)
  case deferUntil(deadline: Double)
}

/// Single-flight burst coalescer with latest-event retention, NaN/Inf safety & NTP clock-rollback recovery (`BUG-124`).
struct ActivationCoalescer<Event: Equatable & Sendable>: Equatable, Sendable {
  static var defaultWindowSeconds: Double { 0.024 }
  static var maxWindowSeconds: Double { 60.0 }

  let windowSeconds: Double
  private(set) var lastExecutedAt: Double? = nil
  private(set) var pendingEvent: Event? = nil
  private(set) var pendingSince: Double? = nil
  private(set) var executedCount: Int = 0
  private(set) var coalescedCount: Int = 0

  init(windowSeconds: Double = ActivationCoalescer.defaultWindowSeconds) {
    if windowSeconds.isFinite && windowSeconds > 0 {
      self.windowSeconds = min(windowSeconds, Self.maxWindowSeconds)
    } else if windowSeconds == 0 {
      self.windowSeconds = 0
    } else {
      self.windowSeconds = Self.defaultWindowSeconds
    }
  }

  var hasPending: Bool { pendingEvent != nil }

  private func isWindowElapsed(since last: Double, now: Double) -> Bool {
    if (now - last) >= windowSeconds { return true }
    let dl = last + windowSeconds
    return dl.isFinite && now >= dl
  }

  mutating func submit(_ event: Event, now: Double) -> CoalesceDecision<Event> {
    guard now.isFinite else {
      if pendingEvent != nil { coalescedCount &+= 1 }
      pendingEvent = nil
      pendingSince = nil
      executedCount &+= 1
      return .executeNow(event)
    }
    if let last = lastExecutedAt, now < last {
      lastExecutedAt = nil
      pendingSince = nil
    }
    if let ps = pendingSince, now < ps { pendingSince = now }
    if windowSeconds == 0 || lastExecutedAt == nil || isWindowElapsed(since: lastExecutedAt!, now: now) {
      if pendingEvent != nil { coalescedCount &+= 1 }
      lastExecutedAt = now
      pendingEvent = nil
      pendingSince = nil
      executedCount &+= 1
      return .executeNow(event)
    }
    if pendingEvent != nil { coalescedCount &+= 1 }
    pendingEvent = event
    if pendingSince == nil { pendingSince = now }
    let rawDeadline = lastExecutedAt! + windowSeconds
    let safeDeadline = rawDeadline.isFinite ? max(now, rawDeadline) : now
    return .deferUntil(deadline: safeDeadline)
  }

  mutating func flushIfDue(now: Double) -> Event? {
    guard let ev = pendingEvent else { return nil }
    guard now.isFinite else {
      pendingEvent = nil
      pendingSince = nil
      executedCount &+= 1
      return ev
    }
    if let last = lastExecutedAt, now >= last, !isWindowElapsed(since: last, now: now) { return nil }
    lastExecutedAt = now
    pendingEvent = nil
    pendingSince = nil
    executedCount &+= 1
    return ev
  }

  func remainingDelay(now: Double) -> Double? {
    guard pendingEvent != nil else { return nil }
    guard now.isFinite, let last = lastExecutedAt, now >= last else { return 0 }
    if isWindowElapsed(since: last, now: now) { return 0 }
    let dl = last + windowSeconds
    return dl.isFinite ? max(0, dl - now) : 0
  }

  mutating func flushNow(now: Double) -> Event? {
    guard let ev = pendingEvent else { return nil }
    if now.isFinite { lastExecutedAt = now }
    pendingEvent = nil
    pendingSince = nil
    executedCount &+= 1
    return ev
  }

  mutating func reset() {
    lastExecutedAt = nil
    pendingEvent = nil
    pendingSince = nil
  }
}

/// Short-TTL window snapshot cache policy with mandatory post-write invalidation & clock-rollback protection (`BUG-127`).
struct SnapshotCachePolicy: Equatable, Sendable {
  static let defaultTTLSeconds: Double = 0.024
  static let maxTTLSeconds: Double = 1.0

  let ttlSeconds: Double
  private(set) var cachedAt: Double? = nil
  private(set) var generation: UInt64 = 0
  private(set) var hitCount: Int = 0
  private(set) var missCount: Int = 0

  init(ttlSeconds: Double = SnapshotCachePolicy.defaultTTLSeconds) {
    if ttlSeconds.isFinite && ttlSeconds > 0 {
      self.ttlSeconds = min(ttlSeconds, Self.maxTTLSeconds)
    } else {
      self.ttlSeconds = Self.defaultTTLSeconds
    }
  }

  func isValid(now: Double) -> Bool {
    guard let at = cachedAt, now.isFinite, at.isFinite else { return false }
    if now < at { return false }
    let expiry = at + ttlSeconds
    if expiry.isFinite && now >= expiry { return false }
    return (now - at) < ttlSeconds
  }

  mutating func shouldReuse(now: Double) -> Bool {
    if isValid(now: now) {
      hitCount &+= 1
      return true
    }
    if let at = cachedAt, !now.isFinite || now < at { cachedAt = nil }
    missCount &+= 1
    return false
  }

  mutating func recordCapture(now: Double) {
    guard now.isFinite else {
      cachedAt = nil
      generation &+= 1
      return
    }
    cachedAt = now
    generation &+= 1
  }

  mutating func invalidate() {
    cachedAt = nil
    generation &+= 1
  }
}

/// Reserved stage slot protecting cold-launching / splash->main / Cmd+N windows from premature eviction (`BUG-119`, `BUG-121`).
struct SlotReservation: Equatable, Sendable {
  let key: String
  var entityId: String?
  let bundleId: String
  var pid: pid_t
  let slotIndex: Int
  let reservedAt: Double
  let ttlSeconds: Double
  var boundWindowId: Int? = nil

  func isExpired(now: Double) -> Bool {
    guard now.isFinite, reservedAt.isFinite, ttlSeconds.isFinite, ttlSeconds > 0 else { return true }
    if now < reservedAt { return true }
    let expiry = reservedAt + ttlSeconds
    return (now - reservedAt) >= ttlSeconds || (expiry.isFinite && now >= expiry)
  }
}

struct SlotReservationStore: Equatable, Sendable {
  static let defaultTTLSeconds: Double = 3.0
  static let maxTTLSeconds: Double = 30.0
  static let maxReservations: Int = 16

  let defaultTTLSeconds: Double
  let maxReservations: Int
  private(set) var reservations: [String: SlotReservation] = [:]

  init(defaultTTLSeconds: Double = SlotReservationStore.defaultTTLSeconds, maxReservations: Int = SlotReservationStore.maxReservations) {
    self.defaultTTLSeconds = (defaultTTLSeconds.isFinite && defaultTTLSeconds > 0) ? min(defaultTTLSeconds, Self.maxTTLSeconds) : Self.defaultTTLSeconds
    self.maxReservations = max(1, maxReservations)
  }

  var count: Int { reservations.count }
  var isEmpty: Bool { reservations.isEmpty }

  private static func canonicalKey(entityId: String?, bundleId: String, pid: pid_t) -> String? {
    if let eid = entityId?.trimmingCharacters(in: .whitespacesAndNewlines), !eid.isEmpty { return "eid:\(eid)" }
    let bid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !bid.isEmpty && !bid.hasPrefix("unknown.") { return "bid:\(bid)" }
    return pid > 0 ? "pid:\(pid)" : nil
  }

  private static func matches(_ r: SlotReservation, entityId: String?, bundleId: String, pid: pid_t) -> Bool {
    let cleanEid = entityId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasQueryEid = (cleanEid?.isEmpty == false)
    let hasRecEid = (r.entityId?.isEmpty == false)
    if hasQueryEid && hasRecEid { return r.entityId == cleanEid }
    if hasQueryEid, r.entityId == cleanEid { return true }
    if pid > 0 && r.pid > 0 { return r.pid == pid }
    let bid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !bid.isEmpty && !bid.hasPrefix("unknown.") && !r.bundleId.isEmpty && r.bundleId.lowercased() == bid { return true }
    return false
  }

  @discardableResult
  mutating func pruneExpired(now: Double) -> Int {
    let before = reservations.count
    reservations = reservations.filter { !$0.value.isExpired(now: now) }
    return before - reservations.count
  }

  @discardableResult
  mutating func reserve(entityId: String?, bundleId: String, pid: pid_t = 0, slotIndex: Int, now: Double, ttlSeconds: Double? = nil) -> SlotReservation? {
    _ = pruneExpired(now: now)
    guard now.isFinite else { return nil }
    let trimmedEid = entityId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanEid = (trimmedEid?.isEmpty == false) ? trimmedEid : nil
    let cleanBid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
    let safePid: pid_t = pid > 0 ? pid : 0
    guard let key = Self.canonicalKey(entityId: cleanEid, bundleId: cleanBid, pid: safePid) else { return nil }
    let effTTL: Double
    if let t = ttlSeconds, t.isFinite, t > 0 { effTTL = min(t, Self.maxTTLSeconds) } else { effTTL = defaultTTLSeconds }
    let res = SlotReservation(key: key, entityId: cleanEid, bundleId: cleanBid, pid: safePid, slotIndex: max(0, slotIndex), reservedAt: now, ttlSeconds: effTTL, boundWindowId: reservations[key]?.boundWindowId)
    reservations[key] = res
    while reservations.count > maxReservations {
      guard let victim = reservations.min(by: { a, b in
        if a.value.reservedAt != b.value.reservedAt { return a.value.reservedAt < b.value.reservedAt }
        return a.key < b.key
      })?.key else { break }
      reservations.removeValue(forKey: victim)
    }
    return res
  }

  @discardableResult
  mutating func bindWindow(entityId: String?, bundleId: String = "", pid: pid_t = 0, windowId: Int, now: Double) -> SlotReservation? {
    _ = pruneExpired(now: now)
    guard windowId > 0, now.isFinite else { return nil }
    let directKey = Self.canonicalKey(entityId: entityId, bundleId: bundleId, pid: pid)
    let matchedKey: String?
    if let dk = directKey, let directRec = reservations[dk], Self.matches(directRec, entityId: entityId, bundleId: bundleId, pid: pid) {
      matchedKey = dk
    } else {
      matchedKey = reservations.first(where: { Self.matches($0.value, entityId: entityId, bundleId: bundleId, pid: pid) })?.key
    }
    guard let k = matchedKey, var rec = reservations[k] else { return nil }
    rec.boundWindowId = windowId
    if rec.entityId == nil, let eid = entityId?.trimmingCharacters(in: .whitespacesAndNewlines), !eid.isEmpty { rec.entityId = eid }
    if rec.pid <= 0, pid > 0 { rec.pid = pid }
    reservations[k] = rec
    return rec
  }

  @discardableResult
  mutating func release(entityId: String?, bundleId: String = "", pid: pid_t = 0) -> Int {
    let before = reservations.count
    reservations = reservations.filter { !Self.matches($0.value, entityId: entityId, bundleId: bundleId, pid: pid) }
    return before - reservations.count
  }

  func isReserved(entityId: String, bundleId: String = "", pid: pid_t = 0, now: Double) -> Bool {
    reservations.values.contains { !$0.isExpired(now: now) && Self.matches($0, entityId: entityId, bundleId: bundleId, pid: pid) }
  }

  func reservedSlotIndex(entityId: String, bundleId: String = "", pid: pid_t = 0, now: Double) -> Int? {
    reservations.values.first { !$0.isExpired(now: now) && Self.matches($0, entityId: entityId, bundleId: bundleId, pid: pid) }?.slotIndex
  }

  func reservedEntityIds(now: Double) -> Set<String> {
    var out: Set<String> = []
    for r in reservations.values where !r.isExpired(now: now) {
      if let eid = r.entityId, !eid.isEmpty { out.insert(eid) }
    }
    return out
  }

  mutating func removeAll() { reservations.removeAll() }
}
