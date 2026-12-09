import CoreGraphics
import Foundation

/// Frozen-column + scrollable ribbon strip logic (PaperWM style, O(N)).
enum RibbonStrip {
  struct Viewport: Equatable {
    let orderedIds, frozenIds, scrollableIds, visibleIds: [String]
    let pinnedCount, frozenCount, freeSlots, offset, maxOffset, cap: Int
    var canScrollLeft: Bool { offset > 0 }
    var canScrollRight: Bool { offset < maxOffset }
  }

  struct FittedViewport: Equatable {
    let viewport: Viewport; let rects: [CGRect]; let desiredCap: Int
    var isReduced: Bool { viewport.cap < min(desiredCap, viewport.orderedIds.count) }
  }

  struct ReorderResult: Equatable { let baseOrderIds, pinnedIds: [String] }

  private static func deduped(_ ids: [String]) -> [String] {
    var seen = Set<String>(minimumCapacity: ids.count)
    return ids.filter { seen.insert($0).inserted }
  }

  static func reconcileBaseOrder(existing: [String], aliveIds: [String]) -> [String] {
    let uniqueAlive = deduped(aliveIds), aliveSet = Set(uniqueAlive)
    var keptSet = Set<String>(minimumCapacity: uniqueAlive.count), kept: [String] = []
    for id in existing where aliveSet.contains(id) && keptSet.insert(id).inserted { kept.append(id) }
    for id in uniqueAlive where keptSet.insert(id).inserted { kept.append(id) }
    return kept
  }

  static func viewport(allIds: [String], pinnedIds: [String], cap: Int, offset: Int) -> Viewport {
    let clampedCap = max(1, cap)
    let uniqueAll = deduped(allIds), allSet = Set(uniqueAll)
    let alivePinned = deduped(pinnedIds).filter { allSet.contains($0) }, pinnedSet = Set(alivePinned)
    let rest = uniqueAll.filter { !pinnedSet.contains($0) }, ordered = alivePinned + rest
    if ordered.count <= clampedCap {
      return Viewport(orderedIds: ordered, frozenIds: alivePinned, scrollableIds: rest, visibleIds: ordered,
                      pinnedCount: alivePinned.count, frozenCount: alivePinned.count,
                      freeSlots: max(0, clampedCap - alivePinned.count), offset: 0, maxOffset: 0, cap: clampedCap)
    }
    let frozenCount = min(alivePinned.count, max(0, clampedCap - 1))
    let frozen = Array(ordered.prefix(frozenCount)), scrollable = Array(ordered.dropFirst(frozenCount))
    let freeSlots = max(1, clampedCap - frozenCount), maxOffset = max(0, scrollable.count - freeSlots)
    let clampedOffset = max(0, min(maxOffset, offset)), end = min(scrollable.count, clampedOffset + freeSlots)
    return Viewport(orderedIds: ordered, frozenIds: frozen, scrollableIds: scrollable,
                    visibleIds: clampedOffset < end ? frozen + scrollable[clampedOffset..<end] : frozen,
                    pinnedCount: alivePinned.count, frozenCount: frozenCount, freeSlots: freeSlots,
                    offset: clampedOffset, maxOffset: maxOffset, cap: clampedCap)
  }

  private static func clampedStep(offset: Int, delta: Int, maxOffset: Int) -> Int {
    if delta > 0 && offset > maxOffset - delta { return maxOffset }
    if delta < 0 && offset < -delta { return 0 }
    return max(0, min(maxOffset, offset + delta))
  }

  static func step(offset: Int, delta: Int, total: Int, cap: Int) -> Int {
    clampedStep(offset: offset, delta: delta, maxOffset: total > max(1, cap) ? total - max(1, cap) : 0)
  }
  static func step(in vp: Viewport, delta: Int) -> Int { clampedStep(offset: vp.offset, delta: delta, maxOffset: vp.maxOffset) }

  static func offsetToInclude(_ id: String, in ordered: [String], cap: Int, currentOffset: Int) -> Int {
    let clampedCap = max(1, cap), maxOffset = max(0, ordered.count - clampedCap), cur = max(0, min(maxOffset, currentOffset))
    guard let idx = ordered.firstIndex(of: id) else { return cur }
    return (idx >= cur && idx < cur + clampedCap) ? cur : (idx < cur ? idx : max(0, min(maxOffset, idx - clampedCap + 1)))
  }
  static func offsetToInclude(_ id: String, viewport vp: Viewport) -> Int {
    vp.frozenIds.contains(id) ? vp.offset : offsetToInclude(id, in: vp.scrollableIds, cap: max(1, vp.freeSlots), currentOffset: vp.offset)
  }

  static func offsetForFraction(_ fraction: Double, total: Int, cap: Int) -> Int {
    offsetForFraction(fraction, maxOffset: max(0, total - max(1, cap)))
  }
  static func offsetForFraction(_ fraction: Double, maxOffset: Int) -> Int {
    guard maxOffset > 0, fraction.isFinite, fraction > 0 else { return 0 }
    if fraction >= 1 { return maxOffset }
    let scaled = (fraction * Double(maxOffset)).rounded()
    return (!scaled.isFinite || scaled <= 0) ? 0 : (scaled >= Double(maxOffset) ? maxOffset : Int(scaled))
  }

  private static func toggle(_ id: String, in pinnedIds: [String], front: Bool) -> (next: [String], pinned: Bool) {
    var next = deduped(pinnedIds)
    if let idx = next.firstIndex(of: id) { next.remove(at: idx); return (next, false) }
    if front { next.insert(id, at: 0) } else { next.append(id) }
    return (next, true)
  }

  static func togglePin(_ id: String, in pinnedIds: [String]) -> (next: [String], pinned: Bool) { toggle(id, in: pinnedIds, front: false) }
  static func togglePinToFirst(_ id: String, in pinnedIds: [String]) -> (next: [String], pinned: Bool) { toggle(id, in: pinnedIds, front: true) }
  static func pinToFirst(_ id: String, in pinnedIds: [String]) -> [String] { [id] + deduped(pinnedIds).filter { $0 != id } }

  static func reorder(orderedIds: [String], pinnedIds: [String], fromId: String, toIndex: Int) -> ReorderResult {
    let uniqueOrder = deduped(orderedIds), orderSet = Set(uniqueOrder), uniquePinned = deduped(pinnedIds)
    let alivePinned = uniquePinned.filter { orderSet.contains($0) }, offlinePinned = uniquePinned.filter { !orderSet.contains($0) }
    let alivePinnedSet = Set(alivePinned), normalized = alivePinned + uniqueOrder.filter { !alivePinnedSet.contains($0) }
    let pinCount = alivePinned.count
    guard let fromIdx = normalized.firstIndex(of: fromId), !normalized.isEmpty else {
      return ReorderResult(baseOrderIds: normalized, pinnedIds: alivePinned + offlinePinned)
    }
    let target = max(0, min(normalized.count - 1, toIndex))
    guard target != fromIdx else { return ReorderResult(baseOrderIds: normalized, pinnedIds: alivePinned + offlinePinned) }
    var nextOrder = normalized
    nextOrder.remove(at: fromIdx); nextOrder.insert(fromId, at: target)
    let wasPinned = alivePinnedSet.contains(fromId)
    let nextPinCount = wasPinned && target >= pinCount ? max(0, pinCount - 1) : (!wasPinned && target < pinCount ? min(nextOrder.count, pinCount + 1) : pinCount)
    return ReorderResult(baseOrderIds: nextOrder, pinnedIds: Array(nextOrder.prefix(nextPinCount)) + offlinePinned)
  }

  static func movePin(_ id: String, in pinnedIds: [String], delta: Int) -> [String] {
    var next = deduped(pinnedIds)
    guard let idx = next.firstIndex(of: id), delta != 0 else { return next }
    let target = max(0, min(next.count - 1, idx + delta))
    guard target != idx else { return next }
    next.remove(at: idx); next.insert(id, at: target)
    return next
  }

  static func fitViewport(
    allIds: [String], pinnedIds: [String], desiredCap: Int, currentCap: Int? = nil,
    offset: Int, anchorId: String? = nil, slot: CGRect, minWidthForId: (String) -> CGFloat
  ) -> FittedViewport {
    let uniqueAll = deduped(allIds), clampedDesired = max(1, desiredCap)
    if uniqueAll.isEmpty {
      let empty = Viewport(orderedIds: [], frozenIds: [], scrollableIds: [], visibleIds: [],
                           pinnedCount: 0, frozenCount: 0, freeSlots: 0, offset: 0, maxOffset: 0, cap: clampedDesired)
      return FittedViewport(viewport: empty, rects: [], desiredCap: clampedDesired)
    }
    let stdSlot = StageLayout.isFiniteRect(slot) ? slot.standardized : .zero
    guard stdSlot.width > 0, stdSlot.height > 0 else {
      return FittedViewport(viewport: viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: clampedDesired, offset: offset), rects: [], desiredCap: clampedDesired)
    }
    let allSet = Set(uniqueAll)
    let baseVp = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: max(1, min(clampedDesired, currentCap ?? clampedDesired)), offset: offset)
    let validAnchor = anchorId.flatMap { allSet.contains($0) ? $0 : nil }
    for c in stride(from: min(clampedDesired, uniqueAll.count), through: 1, by: -1) {
      let cand: Viewport
      if c == baseVp.cap {
        cand = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: c, offset: validAnchor.map { offsetToInclude($0, viewport: baseVp) } ?? baseVp.offset)
      } else {
        let probe = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: c, offset: 0), scrollSet = Set(probe.scrollableIds)
        let key = validAnchor.flatMap { scrollSet.contains($0) ? $0 : nil } ?? baseVp.visibleIds.first(where: { scrollSet.contains($0) })
        cand = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: c, offset: key.map { offsetToInclude($0, viewport: probe) } ?? 0)
      }
      if c == 1 { return FittedViewport(viewport: cand, rects: [stdSlot], desiredCap: clampedDesired) }
      if let rects = StageLayout.fitRibbonColumnsZeroOverlap(in: stdSlot, minWidths: cand.visibleIds.map(minWidthForId)) {
        return FittedViewport(viewport: cand, rects: rects, desiredCap: clampedDesired)
      }
    }
    return FittedViewport(viewport: viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: 1, offset: 0), rects: [stdSlot], desiredCap: clampedDesired)
  }

  /// Predictive off-viewport adjacent neighbor IDs (`[offset + freeSlots, offset - 1]`, deduplicated & strictly outside `visibleIds`, `BUG-091`).
  static func neighborPrewarmIds(viewport vp: Viewport) -> [String] {
    guard !vp.scrollableIds.isEmpty, vp.freeSlots > 0, vp.offset >= 0 else { return [] }
    let visibleSet = Set(vp.visibleIds)
    var out: [String] = []
    let (nextIdx, nextOverflow) = vp.offset.addingReportingOverflow(vp.freeSlots)
    if !nextOverflow && nextIdx >= 0 && nextIdx < vp.scrollableIds.count {
      let id = vp.scrollableIds[nextIdx]
      if !id.isEmpty && !visibleSet.contains(id) { out.append(id) }
    }
    if vp.offset > 0 {
      let prevIdx = vp.offset - 1
      if prevIdx < vp.scrollableIds.count {
        let id = vp.scrollableIds[prevIdx]
        if !id.isEmpty && !visibleSet.contains(id) && !out.contains(id) { out.append(id) }
      }
    }
    return out
  }

  static func neighborPrewarmIds(ordered: [String], offset: Int, freeSlots: Int, pinnedCount: Int) -> [String] {
    let unique = deduped(ordered)
    guard !unique.isEmpty, freeSlots > 0 else { return [] }
    let clampedFree = min(freeSlots, unique.count)
    let clampedPinned = max(0, min(pinnedCount, unique.count))
    let totalDesired = clampedPinned + clampedFree
    let frozenCount = unique.count <= totalDesired ? clampedPinned : min(clampedPinned, max(0, totalDesired - 1))
    let cap = max(1, min(unique.count, frozenCount + clampedFree))
    let vp = viewport(allIds: unique, pinnedIds: Array(unique.prefix(clampedPinned)), cap: cap, offset: offset)
    return neighborPrewarmIds(viewport: vp)
  }
}
