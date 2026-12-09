import CoreGraphics
import Foundation

/// Frozen-column + scrollable ribbon strip logic (PaperWM style, O(N)).
enum RibbonStrip {
  struct Viewport: Equatable {
    let orderedIds, frozenIds, scrollableIds, visibleIds: [String]; let pinnedCount, frozenCount, freeSlots, offset, maxOffset, cap: Int
    var canScrollLeft: Bool { offset > 0 }; var canScrollRight: Bool { offset < maxOffset }
  }
  struct FittedViewport: Equatable { let viewport: Viewport; let rects: [CGRect]; let desiredCap: Int; var isReduced: Bool { viewport.cap < min(desiredCap, viewport.orderedIds.count) } }
  struct ReorderResult: Equatable { let baseOrderIds, pinnedIds: [String] }

  private static func deduped(_ ids: [String]) -> [String] { var s = Set<String>(minimumCapacity: ids.count); return ids.filter { s.insert($0).inserted } }
  static func reconcileBaseOrder(existing: [String], aliveIds: [String]) -> [String] { let u = deduped(aliveIds), set = Set(u); return deduped(existing.filter { set.contains($0) } + u) }

  static func viewport(allIds: [String], pinnedIds: [String], cap: Int, offset: Int) -> Viewport {
    let cCap = max(1, cap), uAll = deduped(allIds), allSet = Set(uAll), alivePin = deduped(pinnedIds).filter { allSet.contains($0) }, pinSet = Set(alivePin)
    let rest = uAll.filter { !pinSet.contains($0) }, ord = alivePin + rest
    if ord.count <= cCap { return Viewport(orderedIds: ord, frozenIds: alivePin, scrollableIds: rest, visibleIds: ord, pinnedCount: alivePin.count, frozenCount: alivePin.count, freeSlots: max(0, cCap - alivePin.count), offset: 0, maxOffset: 0, cap: cCap) }
    let frzCnt = min(alivePin.count, max(0, cCap - 1)), frz = Array(ord.prefix(frzCnt)), scr = Array(ord.dropFirst(frzCnt))
    let free = max(1, cCap - frzCnt), maxOff = max(0, scr.count - free), off = max(0, min(maxOff, offset)), end = min(scr.count, off + free)
    return Viewport(orderedIds: ord, frozenIds: frz, scrollableIds: scr, visibleIds: off < end ? frz + scr[off..<end] : frz, pinnedCount: alivePin.count, frozenCount: frzCnt, freeSlots: free, offset: off, maxOffset: maxOff, cap: cCap)
  }

  private static func clampedStep(_ offset: Int, _ delta: Int, _ maxOffset: Int) -> Int {
    delta > 0 && offset > maxOffset - delta ? maxOffset : (delta < 0 && offset < -delta ? 0 : max(0, min(maxOffset, offset + delta)))
  }
  static func step(offset: Int, delta: Int, total: Int, cap: Int) -> Int { clampedStep(offset, delta, total > max(1, cap) ? total - max(1, cap) : 0) }
  static func step(in vp: Viewport, delta: Int) -> Int { clampedStep(vp.offset, delta, vp.maxOffset) }

  static func offsetToInclude(_ id: String, in ordered: [String], cap: Int, currentOffset: Int) -> Int {
    let cCap = max(1, cap), maxOff = max(0, ordered.count - cCap), cur = max(0, min(maxOff, currentOffset))
    guard let idx = ordered.firstIndex(of: id) else { return cur }
    return (idx >= cur && idx < cur + cCap) ? cur : (idx < cur ? idx : max(0, min(maxOff, idx - cCap + 1)))
  }
  static func offsetToInclude(_ id: String, viewport vp: Viewport) -> Int { vp.frozenIds.contains(id) ? vp.offset : offsetToInclude(id, in: vp.scrollableIds, cap: max(1, vp.freeSlots), currentOffset: vp.offset) }

  static func offsetForFraction(_ fraction: Double, total: Int, cap: Int) -> Int { offsetForFraction(fraction, maxOffset: max(0, total - max(1, cap))) }
  static func offsetForFraction(_ fraction: Double, maxOffset: Int) -> Int {
    guard maxOffset > 0, fraction.isFinite, fraction > 0 else { return 0 }; if fraction >= 1 { return maxOffset }
    let scaled = (fraction * Double(maxOffset)).rounded()
    return (!scaled.isFinite || scaled <= 0) ? 0 : (scaled >= Double(maxOffset) ? maxOffset : Int(scaled))
  }

  private static func toggle(_ id: String, in pinnedIds: [String], front: Bool) -> (next: [String], pinned: Bool) {
    var next = deduped(pinnedIds); if let i = next.firstIndex(of: id) { next.remove(at: i); return (next, false) }
    if front { next.insert(id, at: 0) } else { next.append(id) }; return (next, true)
  }
  static func togglePin(_ id: String, in pinnedIds: [String]) -> (next: [String], pinned: Bool) { toggle(id, in: pinnedIds, front: false) }
  static func togglePinToFirst(_ id: String, in pinnedIds: [String]) -> (next: [String], pinned: Bool) { toggle(id, in: pinnedIds, front: true) }
  static func pinToFirst(_ id: String, in pinnedIds: [String]) -> [String] { [id] + deduped(pinnedIds).filter { $0 != id } }

  static func reorder(orderedIds: [String], pinnedIds: [String], fromId: String, toIndex: Int) -> ReorderResult {
    let uniqueOrder = deduped(orderedIds), orderSet = Set(uniqueOrder), uniquePinned = deduped(pinnedIds)
    let alivePinned = uniquePinned.filter { orderSet.contains($0) }, offlinePinned = uniquePinned.filter { !orderSet.contains($0) }
    let pinSet = Set(alivePinned), norm = alivePinned + uniqueOrder.filter { !pinSet.contains($0) }, pinCount = alivePinned.count
    guard let fromIdx = norm.firstIndex(of: fromId), !norm.isEmpty else { return ReorderResult(baseOrderIds: norm, pinnedIds: alivePinned + offlinePinned) }
    let target = max(0, min(norm.count - 1, toIndex)); guard target != fromIdx else { return ReorderResult(baseOrderIds: norm, pinnedIds: alivePinned + offlinePinned) }
    var next = norm; next.remove(at: fromIdx); next.insert(fromId, at: target)
    let wasPin = pinSet.contains(fromId), nextPin = wasPin && target >= pinCount ? max(0, pinCount - 1) : (!wasPin && target < pinCount ? min(next.count, pinCount + 1) : pinCount)
    return ReorderResult(baseOrderIds: next, pinnedIds: Array(next.prefix(nextPin)) + offlinePinned)
  }

  static func movePin(_ id: String, in pinnedIds: [String], delta: Int) -> [String] {
    var next = deduped(pinnedIds); guard let i = next.firstIndex(of: id), delta != 0 else { return next }
    let t = max(0, min(next.count - 1, i + delta)); if t != i { next.remove(at: i); next.insert(id, at: t) }; return next
  }

  static func fitViewport(allIds: [String], pinnedIds: [String], desiredCap: Int, currentCap: Int? = nil, offset: Int, anchorId: String? = nil, slot: CGRect, minWidthForId: (String) -> CGFloat) -> FittedViewport {
    let uAll = deduped(allIds), cDes = max(1, desiredCap)
    if uAll.isEmpty { return FittedViewport(viewport: Viewport(orderedIds: [], frozenIds: [], scrollableIds: [], visibleIds: [], pinnedCount: 0, frozenCount: 0, freeSlots: 0, offset: 0, maxOffset: 0, cap: cDes), rects: [], desiredCap: cDes) }
    let stdSlot = StageLayout.isFiniteRect(slot) ? slot.standardized : .zero
    guard stdSlot.width > 0, stdSlot.height > 0 else { return FittedViewport(viewport: viewport(allIds: uAll, pinnedIds: pinnedIds, cap: cDes, offset: offset), rects: [], desiredCap: cDes) }
    let allSet = Set(uAll), baseVp = viewport(allIds: uAll, pinnedIds: pinnedIds, cap: max(1, min(cDes, currentCap ?? cDes)), offset: offset), anchor = anchorId.flatMap { allSet.contains($0) ? $0 : nil }
    for c in stride(from: min(cDes, uAll.count), through: 1, by: -1) {
      let cand: Viewport
      if c == baseVp.cap { cand = viewport(allIds: uAll, pinnedIds: pinnedIds, cap: c, offset: anchor.map { offsetToInclude($0, viewport: baseVp) } ?? baseVp.offset) }
      else {
        let probe = viewport(allIds: uAll, pinnedIds: pinnedIds, cap: c, offset: 0), sSet = Set(probe.scrollableIds)
        let key = anchor.flatMap { sSet.contains($0) ? $0 : nil } ?? baseVp.visibleIds.first { sSet.contains($0) }
        cand = viewport(allIds: uAll, pinnedIds: pinnedIds, cap: c, offset: key.map { offsetToInclude($0, viewport: probe) } ?? 0)
      }
      if c == 1 { return FittedViewport(viewport: cand, rects: [stdSlot], desiredCap: cDes) }
      if let rects = StageLayout.fitRibbonColumnsZeroOverlap(in: stdSlot, minWidths: cand.visibleIds.map(minWidthForId)) { return FittedViewport(viewport: cand, rects: rects, desiredCap: cDes) }
    }
    return FittedViewport(viewport: viewport(allIds: uAll, pinnedIds: pinnedIds, cap: 1, offset: 0), rects: [stdSlot], desiredCap: cDes)
  }

  static func neighborPrewarmIds(viewport vp: Viewport) -> [String] {
    guard !vp.scrollableIds.isEmpty, vp.freeSlots > 0, vp.offset >= 0 else { return [] }
    let vis = Set(vp.visibleIds); var out: [String] = []
    let (nextIdx, ovf) = vp.offset.addingReportingOverflow(vp.freeSlots)
    for idx in [ovf ? -1 : nextIdx, vp.offset - 1] where idx >= 0 && idx < vp.scrollableIds.count {
      let id = vp.scrollableIds[idx]; if !id.isEmpty && !vis.contains(id) && !out.contains(id) { out.append(id) }
    }
    return out
  }
  static func neighborPrewarmIds(ordered: [String], offset: Int, freeSlots: Int, pinnedCount: Int) -> [String] {
    let u = deduped(ordered); guard !u.isEmpty, freeSlots > 0 else { return [] }
    let cFree = min(freeSlots, u.count), cPin = max(0, min(pinnedCount, u.count)), tot = cPin + cFree, frz = u.count <= tot ? cPin : min(cPin, max(0, tot - 1))
    return neighborPrewarmIds(viewport: viewport(allIds: u, pinnedIds: Array(u.prefix(cPin)), cap: max(1, min(u.count, frz + cFree)), offset: offset))
  }
}
