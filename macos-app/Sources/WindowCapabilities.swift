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

/// Learned geometric capabilities & Lyapunov-convergent anti-oscillation state (`INV-036/037`).
struct WindowCapabilities: Codable, Equatable, Sendable {
  static let maxUnsettledObservations = 3, defaultSettleTolerance: CGFloat = 6, maxGridStepPx: CGFloat = 32
  static let minPopupWidth: CGFloat = 120, minPopupHeight: CGFloat = 80
  var resizableW = true, resizableH = true
  var minW: CGFloat? = nil, minH: CGFloat? = nil, maxW: CGFloat? = nil, maxH: CGFloat? = nil
  var fixedW: CGFloat? = nil, fixedH: CGFloat? = nil, aspectRatio: CGFloat? = nil
  var gridStepW: CGFloat? = nil, gridStepH: CGFloat? = nil, gridBaseW: CGFloat? = nil, gridBaseH: CGFloat? = nil
  var settleTolerance: CGFloat = defaultSettleTolerance
  var consecutiveMismatches = 0, converged = false, observationCount = 0, accessDenied = false
  private var lastActualW: CGFloat? = nil, lastActualH: CGFloat? = nil, lastRequestedW: CGFloat? = nil, lastRequestedH: CGFloat? = nil

  private static func cleanPos(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } }
  private static func cleanAspect(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 >= 0.05 && $0 <= 20) ? $0 : nil } }
  private static func cleanGridStep(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 >= 2 && $0 <= 64) ? $0 : nil } }
  private static func cleanGridBase(_ v: CGFloat?) -> CGFloat? { v.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil } }
  private static func cleanTol(_ v: CGFloat) -> CGFloat { (v.isFinite && v >= 1) ? min(64, v) : defaultSettleTolerance }
  fileprivate static func positiveMod(_ a: CGFloat, _ step: CGFloat) -> CGFloat {
    guard a.isFinite, step.isFinite, step > 0 else { return 0 }
    let r = a.truncatingRemainder(dividingBy: step), p = r < 0 ? r + step : r
    return (p.isFinite && p < step) ? p : 0
  }
  fileprivate static func clampSpanInside(origin: CGFloat, span: CGFloat, maxEdge: CGFloat) -> CGFloat {
    var s = min(max(0, span), max(0, maxEdge - origin))
    guard s.isFinite, s > 0 else { return 0 }
    for _ in 0..<4 { if origin + s <= maxEdge { return s }; s = s.nextDown; if !s.isFinite || s <= 0 { return 0 } }
    return (origin + s <= maxEdge) ? s : 0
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
      settleTolerance: tol, consecutiveMismatches: cm, converged: converged || cm >= Self.maxUnsettledObservations,
      observationCount: max(0, observationCount), accessDenied: accessDenied
    )
    out.lastActualW = Self.cleanPos(lastActualW); out.lastActualH = Self.cleanPos(lastActualH)
    out.lastRequestedW = Self.cleanPos(lastRequestedW); out.lastRequestedH = Self.cleanPos(lastRequestedH)
    return out
  }

  var effectiveMinWidth: CGFloat { let s = sanitized(); return s.fixedW ?? s.minW ?? 0 }
  var effectiveMinHeight: CGFloat { let s = sanitized(); return s.fixedH ?? s.minH ?? 0 }
  var effectiveToleranceW: CGFloat { let tol = Self.cleanTol(settleTolerance); return Self.cleanGridStep(gridStepW).map { max(tol, $0 * 0.5 + 1) } ?? tol }
  var effectiveToleranceH: CGFloat { let tol = Self.cleanTol(settleTolerance); return Self.cleanGridStep(gridStepH).map { max(tol, $0 * 0.5 + 1) } ?? tol }
  func isSettledFor(current: CGRect, target: CGRect) -> Bool {
    if accessDenied { return true }
    guard StageLayout.isFiniteRect(current), StageLayout.isFiniteRect(target) else { return false }
    let c = current.standardized, t = target.standardized, pTol = Self.cleanTol(settleTolerance)
    return abs(c.minX - t.minX) <= pTol && abs(c.minY - t.minY) <= pTol && abs(c.width - t.width) <= effectiveToleranceW && abs(c.height - t.height) <= effectiveToleranceH
  }
  mutating func resetConvergence() { guard !accessDenied else { return }; consecutiveMismatches = 0; converged = false }
  func fit(in slot: CGRect) -> CGRect { fitWindowInSlot(slot: slot, capabilities: self) }

  /// Lyapunov-convergent feedback observer: guarantees termination in `<= 3` observations (`INV-037`).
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
      if converged && consecutiveMismatches >= Self.maxUnsettledObservations { return .convergedByBound }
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
    if converged && consecutiveMismatches >= Self.maxUnsettledObservations { return .convergedByBound }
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
      if !wMatched { fixedW = aRect.width; resizableW = false; minW = aRect.width; maxW = aRect.width }
      if !hMatched { fixedH = aRect.height; resizableH = false; minH = aRect.height; maxH = aRect.height }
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
        let step = min(maxGridStepPx, max(2, max(gridStep ?? shortfall, shortfall))); gridStep = step; gridBase = positiveMod(actual, step)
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
  if let ar = c.aspectRatio, (c.fixedW == nil || c.fixedH == nil) {
    let targetW = h * ar, scale = max(1, max(w, targetW))
    if abs(w - targetW) > 1e-9 * scale { if w > targetW { w = min(s.width, max(0, targetW)) } else { h = min(s.height, max(0, w / ar)) } }
  } else {
    if c.resizableW && c.fixedW == nil, let step = c.gridStepW { let base = WindowCapabilities.positiveMod(c.gridBaseW ?? 0, step); if w > base { let sn = min(w, base + max(0, floor((w - base) / step + 1e-9)) * step); if sn >= lbW && sn > 0 { w = sn } } }
    if c.resizableH && c.fixedH == nil, let step = c.gridStepH { let base = WindowCapabilities.positiveMod(c.gridBaseH ?? 0, step); if h > base { let sn = min(h, base + max(0, floor((h - base) / step + 1e-9)) * step); if sn >= lbH && sn > 0 { h = sn } } }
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

func classifyWindowRole(isMainCandidate: Bool, hasOwner: Bool, isDialogOrFloating: Bool, isSheet: Bool, rect: CGRect, parentRect: CGRect? = nil) -> WindowRole {
  guard StageLayout.isFiniteRect(rect) else { return .utility }
  let r = rect.standardized; guard r.width > 0, r.height > 0 else { return .utility }
  if isSheet { return .sheet }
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
