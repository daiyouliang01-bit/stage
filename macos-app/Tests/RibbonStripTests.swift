import CoreGraphics
import Foundation

enum RibbonStripTests {
  static func run() {
    test("固定项常驻左侧冻结（滑动不移走），至少留 1 栏可滚动") {
      // 3 栏固定 1 个：d 永远锁定在第 1 位，右侧 2 栏在 [a,b,c,e] 滑动
      let s0 = RibbonStrip.viewport(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["d", "offline"], cap: 3, offset: 0)
      check(s0.frozenIds == ["d"] && s0.scrollableIds == ["a", "b", "c", "e"] && s0.visibleIds == ["d", "a", "b"] && s0.maxOffset == 2, "s0 \(s0)")
      let s2 = RibbonStrip.viewport(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["d", "offline"], cap: 3, offset: 2)
      check(s2.visibleIds == ["d", "c", "e"] && !s2.canScrollRight, "滚到末尾 d 仍锁定在第 1 位 \(s2.visibleIds)")
      check(RibbonStrip.offsetToInclude("d", viewport: s2) == 2, "点冻结列不改变当前滚动偏移")
      check(RibbonStrip.offsetToInclude("a", viewport: s2) == 0, "点左侧滚出项最小回滚")

      // 3 栏固定 2 个：d、b 双双锁定，仅第 3 栏在 [a,c,e] 滑动
      let twoPinned = RibbonStrip.viewport(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["d", "b"], cap: 3, offset: 99)
      check(twoPinned.frozenIds == ["d", "b"] && twoPinned.freeSlots == 1 && twoPinned.offset == 2 && twoPinned.visibleIds == ["d", "b", "e"], "twoPinned \(twoPinned)")

      // 2 栏固定 2 个（总数 5 > 2）：锁定第 1 个 d，留第 2 栏在 [b,a,c,e] 可滚动，避免锁死
      let cap2 = RibbonStrip.viewport(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["d", "b"], cap: 2, offset: 0)
      check(cap2.frozenIds == ["d"] && cap2.visibleIds == ["d", "b"] && cap2.maxOffset == 3, "cap2@0 \(cap2)")
      let cap2Next = RibbonStrip.viewport(allIds: ["a", "b", "c", "d", "e"], pinnedIds: ["d", "b"], cap: 2, offset: 2)
      check(cap2Next.visibleIds == ["d", "c"], "cap2@2 d 仍在第 1 位 \(cap2Next.visibleIds)")
    }

    test("步进、最小滚动包含、滚动条进度映射与固定排序") {
      let ord = ["d", "b", "a", "c", "e"]
      check(RibbonStrip.step(offset: 0, delta: 1, total: 5, cap: 2) == 1, "step +1")
      check(RibbonStrip.step(offset: 0, delta: -1, total: 5, cap: 2) == 0, "step clamp 0")
      check(RibbonStrip.offsetToInclude("b", in: ord, cap: 2, currentOffset: 0) == 0, "已在视口内不动")
      check(RibbonStrip.offsetToInclude("c", in: ord, cap: 2, currentOffset: 0) == 2, "向右最小滚动贴右")
      check(RibbonStrip.offsetToInclude("d", in: ord, cap: 2, currentOffset: 3) == 0, "向左最小滚动贴左")
      check(RibbonStrip.offsetForFraction(0.0, total: 5, cap: 2) == 0, "frac 0")
      check(RibbonStrip.offsetForFraction(0.5, total: 5, cap: 2) == 2, "frac 0.5 -> 2")
      check(RibbonStrip.offsetForFraction(1.0, total: 5, cap: 2) == 3, "frac 1")

      let t1 = RibbonStrip.togglePin("c", in: ["a", "b"])
      check(t1.pinned && t1.next == ["a", "b", "c"], "pin append")
      let t2 = RibbonStrip.togglePin("a", in: t1.next)
      check(!t2.pinned && t2.next == ["b", "c"], "unpin")
      check(RibbonStrip.pinToFirst("c", in: ["a", "b", "c"]) == ["c", "a", "b"], "pinToFirst")
      let tf1 = RibbonStrip.togglePinToFirst("c", in: ["a", "b"])
      check(tf1.pinned && tf1.next == ["c", "a", "b"], "双击置顶插入第 1 位")
      let tf2 = RibbonStrip.togglePinToFirst("c", in: tf1.next)
      check(!tf2.pinned && tf2.next == ["a", "b"], "再次双击首位取消置顶")
      let tf3 = RibbonStrip.togglePinToFirst("b", in: ["a", "b", "a", "c"])
      check(!tf3.pinned && tf3.next == ["a", "c"], "双击非首位已固定项移除并去重")
      check(RibbonStrip.movePin("b", in: ["a", "b", "c"], delta: -1) == ["b", "a", "c"], "movePin left")
      check(RibbonStrip.movePin("b", in: ["a", "b", "c"], delta: 1) == ["a", "c", "b"], "movePin right")
      check(
        RibbonStrip.reconcileBaseOrder(existing: ["a", "b", "c", "d"], aliveIds: ["c", "a", "e", "d"]) == ["a", "c", "d", "e"],
        "激活重排不打乱基础顺序，关闭移除，新开追加末尾"
      )
    }

    test("fitViewport：小屏下优先严格等宽 3 栏，遇超限宽窗自动降为 2 栏等宽并同步重算滚动") {
      let mins: [String: CGFloat] = [
        "claude": 600,
        "ag": 500,
        "flclash": 380,
        "notes": 501,
        "wechat": 424,
        "term": 0,
      ]
      let smallSlot = CGRect(x: 12, y: 46, width: 1416, height: 639)
      let wideSlot = CGRect(x: 1452, y: 46, width: 1896, height: 870)

      // 宽屏始终保 3 栏严格等宽且零重叠
      let all = ["claude", "ag", "flclash", "notes", "wechat", "term"]
      let pinned = ["claude", "ag"]
      let fWide = RibbonStrip.fitViewport(
        allIds: all, pinnedIds: pinned, desiredCap: 3, currentCap: 3, offset: 0,
        slot: wideSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(!fWide.isReduced && fWide.viewport.cap == 3 && fWide.rects.map(\.width) == [628, 628, 628], "宽屏保持 3 栏等宽 628：\(fWide)")

      // 1416pt 屏锁 Claude(600)+AG(500)：因 600 > 468，全程降为 2 栏严格等宽 [705, 705] 并解锁 AG 滚动
      let f0 = RibbonStrip.fitViewport(
        allIds: all, pinnedIds: pinned, desiredCap: 3, currentCap: 3, offset: 0,
        slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(f0.isReduced && f0.viewport.cap == 2 && f0.rects.map(\.width) == [705, 705], "小屏降为 2 栏等宽 705：\(f0)")
      check(f0.viewport.frozenIds == ["claude"], "降为 2 栏后只锁 1 列：\(f0.viewport.frozenIds)")
      check(f0.viewport.visibleIds == ["claude", "ag"], "降栏保留前两项：\(f0.viewport.visibleIds)")
      check(f0.viewport.scrollableIds == ["ag", "flclash", "notes", "wechat", "term"], "可滚动区完整：\(f0.viewport.scrollableIds)")
      check(f0.viewport.maxOffset == 4, "仍可连续滚动到末尾")

      let fFl = RibbonStrip.fitViewport(
        allIds: all, pinnedIds: pinned, desiredCap: 3, currentCap: f0.viewport.cap, offset: 1,
        anchorId: "flclash", slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(fFl.viewport.cap == 2 && fFl.viewport.visibleIds == ["claude", "flclash"] && fFl.rects.map(\.width) == [705, 705], "滚到 flclash：\(fFl)")

      // 点冻结列 claude：保持 flclash 不跳回 0
      let fClickFrozen = RibbonStrip.fitViewport(
        allIds: all, pinnedIds: pinned, desiredCap: 3, currentCap: fFl.viewport.cap, offset: fFl.viewport.offset,
        anchorId: "claude", slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(fClickFrozen.viewport.cap == 2 && fClickFrozen.viewport.visibleIds == ["claude", "flclash"], "点冻结列不跳回：\(fClickFrozen.viewport.visibleIds)")

      // 即使末尾有 term(0)，因 claude=600 > 468，仍严格保持 2 栏等宽 [705, 705]，绝不做 [600, 500, 296] 大小眼
      let fTermWithClaude = RibbonStrip.fitViewport(
        allIds: all, pinnedIds: pinned, desiredCap: 3, currentCap: fFl.viewport.cap, offset: 4,
        anchorId: "term", slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(fTermWithClaude.isReduced && fTermWithClaude.viewport.cap == 2 && fTermWithClaude.rects.map(\.width) == [705, 705], "有 600pt 窗时不破坏等宽：\(fTermWithClaude)")

      // 未锁宽窗的组合：[wechat(424), flclash(380), term(0), claude(600)]
      // 前 3 个均 <= 468 → 3 栏严格等宽 [468, 468, 468]；滚到 claude(600) → 降为 2 栏等宽 [705, 705]；回滚自动恢复 3 栏等宽
      let fitList = ["wechat", "flclash", "term", "claude"]
      let f3 = RibbonStrip.fitViewport(
        allIds: fitList, pinnedIds: ["wechat"], desiredCap: 3, currentCap: 3, offset: 0,
        slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(!f3.isReduced && f3.viewport.cap == 3 && f3.viewport.visibleIds == ["wechat", "flclash", "term"], "适配组合展开 3 栏：\(f3)")
      check(f3.rects.map(\.width) == [468, 468, 468], "3 栏严格等宽 468：\(f3.rects.map(\.width))")

      let fDropTo2 = RibbonStrip.fitViewport(
        allIds: fitList, pinnedIds: ["wechat"], desiredCap: 3, currentCap: 3, offset: 1,
        anchorId: "claude", slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(fDropTo2.isReduced && fDropTo2.viewport.cap == 2 && fDropTo2.viewport.visibleIds == ["wechat", "claude"] && fDropTo2.rects.map(\.width) == [705, 705], "遇到 claude(600) 降 2 栏等宽：\(fDropTo2)")

      let fRecover3 = RibbonStrip.fitViewport(
        allIds: fitList, pinnedIds: ["wechat"], desiredCap: 3, currentCap: 2, offset: 0,
        anchorId: "flclash", slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(!fRecover3.isReduced && fRecover3.viewport.cap == 3 && fRecover3.rects.map(\.width) == [468, 468, 468], "回滚到窄窗组合恢复 3 栏等宽：\(fRecover3)")

      // 开右抽屉 1140pt 降为 2 栏等宽，2 栏超宽时自动降 1 栏
      let drawerSlot = CGRect(x: 12, y: 46, width: 1140, height: 670)
      let fDrawer = RibbonStrip.fitViewport(
        allIds: fitList, pinnedIds: ["wechat"], desiredCap: 3, currentCap: 3, offset: 0,
        anchorId: "wechat", slot: drawerSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(fDrawer.isReduced && fDrawer.viewport.cap == 2 && fDrawer.rects.map(\.width) == [567, 567], "开右抽屉降为 2 栏等宽 567：\(fDrawer)")

      let fOne = RibbonStrip.fitViewport(
        allIds: ["claude", "huge"], pinnedIds: ["claude"], desiredCap: 2, currentCap: 2, offset: 1,
        anchorId: "huge", slot: smallSlot, minWidthForId: { $0 == "huge" ? 850 : 600 }
      )
      check(fOne.isReduced && fOne.viewport.cap == 1 && fOne.rects == [smallSlot], "单栏兜底占满槽位：\(fOne)")

      // 总窗口不足 desiredCap 时不算降栏
      let fTwoOnly = RibbonStrip.fitViewport(
        allIds: ["claude", "ag"], pinnedIds: pinned, desiredCap: 3, currentCap: 3, offset: 0,
        slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(!fTwoOnly.isReduced && fTwoOnly.viewport.cap == 2, "仅有 2 窗不算降栏")

      // 冷启动新学到 wide=600 后重排（anchor=wide），降 2 栏并保留焦点窗在屏
      let fLearned = RibbonStrip.fitViewport(
        allIds: fitList, pinnedIds: ["wechat"], desiredCap: 3, currentCap: 3, offset: 1,
        anchorId: "claude", slot: smallSlot, minWidthForId: { mins[$0] ?? 0 }
      )
      check(fLearned.viewport.cap == 2 && fLearned.viewport.visibleIds == ["wechat", "claude"], "冷启动学到超宽后保住焦点窗：\(fLearned.viewport.visibleIds)")
    }

    test("RibbonStrip.reorder：自由拖排、跨锁定边界、跨 1/2/3 栏不误解固定且永不弹回") {
      // 1) 无固定项：自由前移/后移与边界夹紧
      let r1 = RibbonStrip.reorder(orderedIds: ["a", "b", "c", "d"], pinnedIds: [], fromId: "d", toIndex: 1)
      check(r1.baseOrderIds == ["a", "d", "b", "c"] && r1.pinnedIds.isEmpty, "无固定向前拖 \(r1)")
      let r2 = RibbonStrip.reorder(orderedIds: r1.baseOrderIds, pinnedIds: [], fromId: "a", toIndex: 99)
      check(r2.baseOrderIds == ["d", "b", "c", "a"] && r2.pinnedIds.isEmpty, "无固定向后拖夹紧 \(r2)")

      // 2) 固定区内互换顺序：不增减固定数，保留离线 pinned
      let rPinMove = RibbonStrip.reorder(
        orderedIds: ["d", "b", "e", "a", "c"],
        pinnedIds: ["d", "b", "e", "offline"],
        fromId: "e",
        toIndex: 0
      )
      check(rPinMove.baseOrderIds == ["e", "d", "b", "a", "c"], "固定区内前移 \(rPinMove)")
      check(rPinMove.pinnedIds == ["e", "d", "b", "offline"], "固定区数量与离线项保持 \(rPinMove.pinnedIds)")

      // 3) 未固定拖入固定区自动固定；固定项拖出自动解锁
      let rCrossIn = RibbonStrip.reorder(
        orderedIds: ["d", "b", "a", "c"],
        pinnedIds: ["d", "b", "offline"],
        fromId: "c",
        toIndex: 1
      )
      check(rCrossIn.baseOrderIds == ["d", "c", "b", "a"], "拖入固定区顺序 \(rCrossIn)")
      check(rCrossIn.pinnedIds == ["d", "c", "b", "offline"], "拖入后自动固定 c \(rCrossIn.pinnedIds)")

      let rCrossOut = RibbonStrip.reorder(
        orderedIds: rCrossIn.baseOrderIds,
        pinnedIds: rCrossIn.pinnedIds,
        fromId: "c",
        toIndex: 3
      )
      check(rCrossOut.baseOrderIds == ["d", "b", "a", "c"], "拖出固定区顺序 \(rCrossOut)")
      check(rCrossOut.pinnedIds == ["d", "b", "offline"], "拖出后 c 解锁且保留 offline \(rCrossOut.pinnedIds)")

      // 4) 1 栏(frozenCount=0)与 2 栏溢出固定(pinned=[d,b], frozenCount=1)下拖动不误删固定项
      let rOverflowMoveRest = RibbonStrip.reorder(
        orderedIds: ["d", "b", "a", "c"],
        pinnedIds: ["d", "b"],
        fromId: "c",
        toIndex: 2
      )
      check(rOverflowMoveRest.baseOrderIds == ["d", "b", "c", "a"] && rOverflowMoveRest.pinnedIds == ["d", "b"], "未跨界拖动不误删备用固定 b：\(rOverflowMoveRest)")
      let rOverflowSwapPinned = RibbonStrip.reorder(
        orderedIds: ["d", "b", "c", "a"],
        pinnedIds: ["d", "b"],
        fromId: "b",
        toIndex: 0
      )
      check(rOverflowSwapPinned.baseOrderIds == ["b", "d", "c", "a"] && rOverflowSwapPinned.pinnedIds == ["b", "d"], "备用固定 b 前移不误取消 d：\(rOverflowSwapPinned)")

      // 5) 全排列无回弹不变量：任意栏数 cap ∈ {1,2,3}、任意 (fromIdx, toIdx) 拖动后 orderedIds 严禁弹回
      let base = ["p1", "p2", "u1", "u2", "u3"]
      let pins = ["p1", "p2", "offline"]
      for fromId in base {
        for toIdx in 0..<base.count {
          let res = RibbonStrip.reorder(orderedIds: base, pinnedIds: pins, fromId: fromId, toIndex: toIdx)
          for cap in [1, 2, 3] {
            let vp = RibbonStrip.viewport(allIds: res.baseOrderIds, pinnedIds: res.pinnedIds, cap: cap, offset: 0)
            check(vp.orderedIds == res.baseOrderIds, "cap=\(cap) from=\(fromId) to=\(toIdx) 不应弹回：got \(vp.orderedIds) expect \(res.baseOrderIds)")
          }
        }
      }
    }

    test("ViewMode 旧持久化值迁移兼容（focus -> stage 1 栏，ribbon/stage -> stage）") {
      let s = ViewMode.fromPersisted("spatial")
      let f = ViewMode.fromPersisted("focus")
      let r = ViewMode.fromPersisted("ribbon")
      let st = ViewMode.fromPersisted("stage")
      check(s?.mode == .spatial && s?.preferredColumns == nil, "spatial")
      check(f?.mode == .stage && f?.preferredColumns == 1, "focus -> 1 栏 stage")
      check(r?.mode == .stage && r?.preferredColumns == nil, "ribbon -> stage")
      check(st?.mode == .stage && st?.preferredColumns == nil, "stage")
      check(ViewMode.fromPersisted("unknown") == nil, "unknown")

      let decoder = JSONDecoder()
      let decodedFocus = try? decoder.decode(ViewMode.self, from: Data("\"focus\"".utf8))
      let decodedRibbon = try? decoder.decode(ViewMode.self, from: Data("\"ribbon\"".utf8))
      let decodedInvalid = try? decoder.decode(ViewMode.self, from: Data("\"bad\"".utf8))
      check(decodedFocus == .stage && decodedRibbon == .stage && decodedInvalid == nil, "JSONDecoder compatibility")
    }
  }
}
