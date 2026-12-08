import CoreGraphics
import Foundation

/// 全量可滚动连排条（Excel 冻结列 + PaperWM 风格纯逻辑，可单测）：
/// - 展示全部存活的带窗口 App；
/// - 自定义固定的 `pinnedIds` **真正锁定在左侧常驻**（`frozenIds`），滑动/按键/拖动滚动条时**不会被滚动走**；
/// - 为保证总能滚动浏览其余 App，当总窗口数 > `cap` 时最多冻结 `cap - 1` 列（如 3 栏最多锁 2 列、2 栏锁 1 列），
///   其余 `freeSlots = cap - frozenCount` 列在 `scrollableIds` 上连续滑动。
enum RibbonStrip {
  struct Viewport: Equatable {
    /// 完整展示序：已固定项（按设定顺序）+ 其余未固定项
    let orderedIds: [String]
    /// 真正锁定在左侧、滚动时不移走的列
    let frozenIds: [String]
    /// 右侧参与滚动的列（含超出 cap-1 的备用固定项 + 全部未固定项）
    let scrollableIds: [String]
    /// 当前屏幕实际视口切片：`frozenIds + scrollableIds[offset ..< offset + freeSlots]`
    let visibleIds: [String]
    /// 存活的已固定项总数（含锁定与备用）
    let pinnedCount: Int
    /// 当前实际常驻锁定的列数（`frozenIds.count`）
    let frozenCount: Int
    /// 可滚动槽位数（`cap - frozenCount`）
    let freeSlots: Int
    /// 在 `scrollableIds` 上的 0-based 偏移
    let offset: Int
    /// 最大偏移 `max(0, scrollableIds.count - freeSlots)`
    let maxOffset: Int
    let cap: Int

    var canScrollLeft: Bool { offset > 0 }
    var canScrollRight: Bool { offset < maxOffset }
  }

  /// 结合屏幕宽度与已知窗口最小宽度自动匹配不重叠的连排视口与槽位矩形。
  struct FittedViewport: Equatable {
    let viewport: Viewport
    let rects: [CGRect]
    let desiredCap: Int
    /// 仅当因屏宽/最小宽被迫少于 `min(desiredCap, orderedIds.count)` 时为 true（总窗数本身不足 desiredCap 不算降栏）
    var isReduced: Bool {
      viewport.cap < min(desiredCap, viewport.orderedIds.count)
    }
  }

  /// 保持连排基础顺序稳定：已存在的窗口绝对不因点击/置顶重排，仅移除已关闭窗口、将新开窗口追加到末尾。
  static func reconcileBaseOrder(existing: [String], aliveIds: [String]) -> [String] {
    var uniqueAlive: [String] = []
    var aliveSet = Set<String>()
    for id in aliveIds where aliveSet.insert(id).inserted {
      uniqueAlive.append(id)
    }
    var kept: [String] = []
    var keptSet = Set<String>()
    for id in existing where aliveSet.contains(id) && keptSet.insert(id).inserted {
      kept.append(id)
    }
    for id in uniqueAlive where keptSet.insert(id).inserted {
      kept.append(id)
    }
    return kept
  }

  static func viewport(
    allIds: [String],
    pinnedIds: [String],
    cap: Int,
    offset: Int
  ) -> Viewport {
    let clampedCap = max(1, cap)
    var uniqueAll: [String] = []
    var allSet = Set<String>()
    for id in allIds where allSet.insert(id).inserted {
      uniqueAll.append(id)
    }

    var alivePinned: [String] = []
    var pinnedSet = Set<String>()
    for id in pinnedIds where allSet.contains(id) && pinnedSet.insert(id).inserted {
      alivePinned.append(id)
    }

    let rest = uniqueAll.filter { !pinnedSet.contains($0) }
    let ordered = alivePinned + rest

    if ordered.count <= clampedCap {
      let frozen = alivePinned
      let scrollable = rest
      return Viewport(
        orderedIds: ordered,
        frozenIds: frozen,
        scrollableIds: scrollable,
        visibleIds: ordered,
        pinnedCount: alivePinned.count,
        frozenCount: frozen.count,
        freeSlots: max(0, clampedCap - frozen.count),
        offset: 0,
        maxOffset: 0,
        cap: clampedCap
      )
    }

    // 总窗口数 > cap：冻结左侧最多 cap - 1 个固定项，确保右侧至少留 1 栏可滚动浏览全部窗口
    let frozenCount = min(alivePinned.count, max(0, clampedCap - 1))
    let frozen = Array(ordered.prefix(frozenCount))
    let scrollable = Array(ordered.dropFirst(frozenCount))
    let freeSlots = max(1, clampedCap - frozenCount)
    let maxOffset = max(0, scrollable.count - freeSlots)
    let clampedOffset = max(0, min(maxOffset, offset))
    let end = min(scrollable.count, clampedOffset + freeSlots)
    let scrollingVisible = clampedOffset < end ? Array(scrollable[clampedOffset..<end]) : []
    return Viewport(
      orderedIds: ordered,
      frozenIds: frozen,
      scrollableIds: scrollable,
      visibleIds: frozen + scrollingVisible,
      pinnedCount: alivePinned.count,
      frozenCount: frozenCount,
      freeSlots: freeSlots,
      offset: clampedOffset,
      maxOffset: maxOffset,
      cap: clampedCap
    )
  }

  static func step(offset: Int, delta: Int, total: Int, cap: Int) -> Int {
    let maxOffset = max(0, total - max(1, cap))
    return max(0, min(maxOffset, offset + delta))
  }

  static func step(in vp: Viewport, delta: Int) -> Int {
    max(0, min(vp.maxOffset, vp.offset + delta))
  }

  /// 最小滚动量：目标已在冻结区或当前滚动视口内则保持 `offset`；在左侧则贴左端；在右侧则贴右端。
  static func offsetToInclude(_ id: String, in ordered: [String], cap: Int, currentOffset: Int) -> Int {
    let clampedCap = max(1, cap)
    let maxOffset = max(0, ordered.count - clampedCap)
    let cur = max(0, min(maxOffset, currentOffset))
    guard let idx = ordered.firstIndex(of: id) else { return cur }
    if idx >= cur && idx < cur + clampedCap { return cur }
    if idx < cur { return idx }
    return max(0, min(maxOffset, idx - clampedCap + 1))
  }

  static func offsetToInclude(_ id: String, viewport vp: Viewport) -> Int {
    if vp.frozenIds.contains(id) { return vp.offset }
    return offsetToInclude(id, in: vp.scrollableIds, cap: max(1, vp.freeSlots), currentOffset: vp.offset)
  }

  /// 底部滚动条拖动进度 `0...1` → 最近的离散列偏移 `0...maxOffset`。
  static func offsetForFraction(_ fraction: Double, total: Int, cap: Int) -> Int {
    let maxOffset = max(0, total - max(1, cap))
    return offsetForFraction(fraction, maxOffset: maxOffset)
  }

  static func offsetForFraction(_ fraction: Double, maxOffset: Int) -> Int {
    guard maxOffset > 0 else { return 0 }
    let clamped = max(0.0, min(1.0, fraction))
    return max(0, min(maxOffset, Int((clamped * Double(maxOffset)).rounded())))
  }

  static func togglePin(_ id: String, in pinnedIds: [String]) -> (next: [String], pinned: Bool) {
    var next: [String] = []
    for item in pinnedIds where !next.contains(item) {
      next.append(item)
    }
    if let idx = next.firstIndex(of: id) {
      next.remove(at: idx)
      return (next, false)
    }
    next.append(id)
    return (next, true)
  }

  static func pinToFirst(_ id: String, in pinnedIds: [String]) -> [String] {
    var next = [id]
    for item in pinnedIds where item != id && !next.contains(item) {
      next.append(item)
    }
    return next
  }

  /// 双击置顶切换：未固定时置顶插到第 1 位；已固定时取消固定。
  static func togglePinToFirst(_ id: String, in pinnedIds: [String]) -> (next: [String], pinned: Bool) {
    var deduped: [String] = []
    for item in pinnedIds where !deduped.contains(item) {
      deduped.append(item)
    }
    if let idx = deduped.firstIndex(of: id) {
      deduped.remove(at: idx)
      return (deduped, false)
    }
    deduped.insert(id, at: 0)
    return (deduped, true)
  }

  struct ReorderResult: Equatable {
    let baseOrderIds: [String]
    let pinnedIds: [String]
  }

  /// 自由拖拽重排舞台顺序；跨过全部存活固定项前排与滚动区边界时自动维护锁定列表，保证对任意栏数 cap >= 1 永不弹回。
  static func reorder(
    orderedIds: [String],
    pinnedIds: [String],
    fromId: String,
    toIndex: Int
  ) -> ReorderResult {
    var uniqueOrder: [String] = []
    var seenOrder: Set<String> = []
    for id in orderedIds where seenOrder.insert(id).inserted {
      uniqueOrder.append(id)
    }
    var uniquePinned: [String] = []
    var seenPinned: Set<String> = []
    for id in pinnedIds where seenPinned.insert(id).inserted {
      uniquePinned.append(id)
    }
    let offlinePinned = uniquePinned.filter { !seenOrder.contains($0) }

    // 与 viewport() 的「存活固定项前置 + 其余保持相对顺序」对齐，消除跨栏数时的边界错位
    let alivePinned = uniqueOrder.filter { seenPinned.contains($0) }
    let rest = uniqueOrder.filter { !seenPinned.contains($0) }
    let normalizedOrder = alivePinned + rest
    let alivePinnedCount = alivePinned.count

    guard let fromIndex = normalizedOrder.firstIndex(of: fromId), !normalizedOrder.isEmpty else {
      return ReorderResult(baseOrderIds: normalizedOrder, pinnedIds: uniquePinned)
    }
    let clampedTarget = max(0, min(normalizedOrder.count - 1, toIndex))
    guard clampedTarget != fromIndex else {
      return ReorderResult(baseOrderIds: normalizedOrder, pinnedIds: uniquePinned)
    }

    let wasPinned = seenPinned.contains(fromId)

    var nextOrder = normalizedOrder
    nextOrder.remove(at: fromIndex)
    nextOrder.insert(fromId, at: clampedTarget)

    let nextPinnedCount: Int
    if wasPinned && clampedTarget >= alivePinnedCount {
      nextPinnedCount = max(0, alivePinnedCount - 1)
    } else if !wasPinned && clampedTarget < alivePinnedCount {
      nextPinnedCount = min(nextOrder.count, alivePinnedCount + 1)
    } else {
      nextPinnedCount = alivePinnedCount
    }

    let nextPinned = Array(nextOrder.prefix(nextPinnedCount)) + offlinePinned
    return ReorderResult(baseOrderIds: nextOrder, pinnedIds: nextPinned)
  }

  static func movePin(_ id: String, in pinnedIds: [String], delta: Int) -> [String] {
    var next: [String] = []
    for item in pinnedIds where !next.contains(item) {
      next.append(item)
    }
    guard let idx = next.firstIndex(of: id), delta != 0 else { return next }
    let target = max(0, min(next.count - 1, idx + delta))
    guard target != idx else { return next }
    next.remove(at: idx)
    next.insert(id, at: target)
    return next
  }

  /// 从 `min(desiredCap, uniqueAll.count)` 向下尝试找到严格零重叠的连排视口；
  /// 自动降栏或恢复栏数时同步重算 `frozenCount` 与 `offset`，尽量保留目标锚点窗口在屏上且保证始终可滚动。
  static func fitViewport(
    allIds: [String],
    pinnedIds: [String],
    desiredCap: Int,
    currentCap: Int? = nil,
    offset: Int,
    anchorId: String? = nil,
    slot: CGRect,
    minWidthForId: (String) -> CGFloat
  ) -> FittedViewport {
    var uniqueAll: [String] = []
    var allSet = Set<String>()
    for id in allIds where allSet.insert(id).inserted {
      uniqueAll.append(id)
    }
    let clampedDesired = max(1, desiredCap)
    if uniqueAll.isEmpty {
      let emptyVp = Viewport(
        orderedIds: [],
        frozenIds: [],
        scrollableIds: [],
        visibleIds: [],
        pinnedCount: 0,
        frozenCount: 0,
        freeSlots: 0,
        offset: 0,
        maxOffset: 0,
        cap: clampedDesired
      )
      return FittedViewport(viewport: emptyVp, rects: [], desiredCap: clampedDesired)
    }
    if slot.width <= 0 {
      let vp = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: clampedDesired, offset: offset)
      return FittedViewport(viewport: vp, rects: [], desiredCap: clampedDesired)
    }

    let baseCap = max(1, min(clampedDesired, currentCap ?? clampedDesired))
    let baseVp = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: baseCap, offset: offset)
    let validAnchor = anchorId.flatMap { allSet.contains($0) ? $0 : nil }
    let maxCandidate = min(clampedDesired, uniqueAll.count)

    for c in stride(from: maxCandidate, through: 1, by: -1) {
      let cand: Viewport
      if c == baseVp.cap {
        let candOffset = validAnchor.map { offsetToInclude($0, viewport: baseVp) } ?? baseVp.offset
        cand = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: c, offset: candOffset)
      } else {
        let probe = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: c, offset: 0)
        let key: String? = {
          if let a = validAnchor, probe.scrollableIds.contains(a) {
            return a
          }
          if let firstScrollVis = baseVp.visibleIds.first(where: { probe.scrollableIds.contains($0) }) {
            return firstScrollVis
          }
          return nil
        }()
        let candOffset = key.map { offsetToInclude($0, viewport: probe) } ?? 0
        cand = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: c, offset: candOffset)
      }

      if c == 1 {
        return FittedViewport(viewport: cand, rects: [slot], desiredCap: clampedDesired)
      }
      let mins = cand.visibleIds.map(minWidthForId)
      if let rects = StageLayout.fitRibbonColumnsZeroOverlap(in: slot, minWidths: mins) {
        return FittedViewport(viewport: cand, rects: rects, desiredCap: clampedDesired)
      }
    }

    let fallbackVp = viewport(allIds: uniqueAll, pinnedIds: pinnedIds, cap: 1, offset: 0)
    return FittedViewport(viewport: fallbackVp, rects: [slot], desiredCap: clampedDesired)
  }
}
