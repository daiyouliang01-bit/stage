import CoreGraphics

enum StageLayoutTests {
  // 1920x1050 的副屏 visibleFrame（x 从 1440 开始，模拟双屏）
  static let visible = CGRect(x: 1440, y: 0, width: 1920, height: 1050)

  static func run() {
    test("统一舞台（有右侧抽屉）：无左栏、底部 40pt 单层底栏、顶栏/右抽屉/槽位按 12/10 网格排列") {
      let l = StageLayout.compute(visible: visible, hasRightDrawer: true)
      check(l.topBar == CGRect(x: 1452, y: 936, width: 1896, height: 102), "topBar \(l.topBar)")
      check(!l.showsLeftRail && l.leftRail == .zero, "无左栏 \(l.leftRail)")
      check(l.rightDrawer == CGRect(x: 3082, y: 60, width: 266, height: 866), "rightDrawer \(l.rightDrawer)")
      check(l.showsRibbonScrollBar && l.ribbonScrollBar == CGRect(x: 1452, y: 12, width: 1896, height: 40), "bottomBar \(l.ribbonScrollBar)")
      check(l.stageSlot.minX == 1452, "槽位无左栏紧贴左 12pt 外边距")
      check(l.stageSlot.minY == l.ribbonScrollBar.maxY + 8, "槽位与 40pt 底栏间距 8")
      check(l.rightDrawer.minX - l.stageSlot.maxX == 10, "槽位与右抽屉间距 10")
      check(l.topBar.minY - l.stageSlot.maxY == 10, "槽位与顶栏间距 10")
    }

    test("统一舞台（无右侧抽屉）：槽位铺满宽度并保留 40pt 单层底栏") {
      let l = StageLayout.compute(visible: visible, hasRightDrawer: false)
      check(!l.showsLeftRail && !l.showsRightDrawer && l.showsRibbonScrollBar, "flags")
      check(l.ribbonScrollBar == CGRect(x: 1452, y: 12, width: 1896, height: 40), "scrollBar \(l.ribbonScrollBar)")
      check(l.stageSlot.minY == l.ribbonScrollBar.maxY + 8, "槽位与底滚动条间距 8")
      check(l.stageSlot.minX == 1452 && l.stageSlot.width == 1896, "slot \(l.stageSlot)")
      check(l.topBar.minY - l.stageSlot.maxY == 10, "槽位与顶栏间距 10")
    }

    test("连排切列：等宽、间距 10、不重叠不越界") {
      let slot = CGRect(x: 0, y: 0, width: 1416, height: 673)
      for n in [2, 3] {
        let cols = StageLayout.ribbonColumns(in: slot, count: n)
        check(cols.count == n, "count \(n)")
        check(Set(cols.map(\.width)).count == 1, "等宽 \(n)")
        for (a, b) in zip(cols, cols.dropFirst()) { check(b.minX - a.maxX == 10, "间距 \(n)") }
        check(cols.last!.maxX <= slot.maxX, "不越界 \(n)")
      }
      check(StageLayout.ribbonColumns(in: slot, count: 2).map(\.width) == [703, 703], "2 栏宽 703（与真机一致）")
      check(StageLayout.ribbonColumns(in: slot, count: 0).isEmpty, "0 列")
    }

    test("连排严格等宽分列：满足最小宽要求时全部等宽，任一窗超限则返回 nil") {
      let slot = CGRect(x: 100, y: 0, width: 1300, height: 700)
      let eq = StageLayout.ribbonColumns(in: slot, minWidths: [0, 0, 0])!
      check(eq.map(\.width) == StageLayout.ribbonColumns(in: slot, count: 3).map(\.width), "无约束时与等分一致 \(eq.map(\.width))")
      let fit400 = StageLayout.ribbonColumns(in: slot, minWidths: [0, 400, 0])!
      check(fit400.map(\.width) == [426, 426, 426], "全部严格等宽 426：\(fit400.map(\.width))")
      for (a, b) in zip(fit400, fit400.dropFirst()) { check(b.minX - a.maxX == 10, "间距 10") }
      check(fit400.last!.maxX <= slot.maxX, "不越界")
      // 700 > 426：严格等宽下绝不做 [..., 700, ...] 大小眼，返回 nil
      check(StageLayout.ribbonColumns(in: slot, minWidths: [0, 700, 0]) == nil, "超过等分宽时返回 nil")
      check(StageLayout.ribbonColumns(in: slot, minWidths: [645, 645])!.map(\.width) == [645, 645], "2 栏刚好等宽放下")
      let drawerSlot = CGRect(x: 12, y: 46, width: 1140, height: 670)
      check(StageLayout.ribbonColumns(in: drawerSlot, minWidths: [600, 500, 0]) == nil, "开右抽屉 1140pt 放不下 3 栏")
    }

    test("连排严格等宽且零重叠自适应：满足等宽条件时返回严格等宽列，超限返回 nil 触发降栏") {
      let wide = CGRect(x: 1452, y: 46, width: 1896, height: 870)
      let pWide = StageLayout.fitRibbonColumnsZeroOverlap(in: wide, minWidths: [600, 500, 501])!
      check(pWide.map(\.width) == [625, 625, 625], "宽屏 3 栏严格等宽 625：\(pWide.map(\.width))")
      for (a, b) in zip(pWide, pWide.dropFirst()) { check(b.minX - a.maxX == 10, "宽屏间距 10") }

      let small = CGRect(x: 12, y: 46, width: 1416, height: 670)
      // 微信(424) + FlClash(380) + 终端(0)：max=424 <= 465，3 栏严格等宽 [465, 465, 465]
      let pEqual3 = StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [424, 380, 0])!
      check(pEqual3.map(\.width) == [465, 465, 465], "1416 屏微信+FlClash+终端严格 3 栏等宽：\(pEqual3.map(\.width))")
      for (a, b) in zip(pEqual3, pEqual3.dropFirst()) { check(b.minX - a.maxX == 10, "标准 10pt 间距") }

      // Claude(600) + AG(500) + 终端(0)：600 > 472，不能等宽，返回 nil 降为 2 栏等宽，不再排成 [600, 500, 296]
      check(StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [600, 500, 0]) == nil, "有窗超过 472pt 时禁止大小眼，返回 nil")

      // 紧缩间距（gap=4pt）：(1416-8)/3 = 469 >= 468，仍严格等宽贴边零重叠
      let pTight = StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [468, 468, 468])!
      check(pTight.map(\.width) == [469, 469, 469], "紧缩间距严格等宽 469：\(pTight.map(\.width))")
      check(pTight[0].minX == small.minX && pTight[2].maxX == small.maxX, "紧缩首尾贴边")
      check(pTight[1].minX >= pTight[0].maxX && pTight[2].minX >= pTight[1].maxX, "紧缩后互不重叠")

      // 零间距极限（gap=0pt）：1416/3 = 472 >= 470，严格等宽贴边
      let pZeroGap = StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [470, 470, 470])!
      check(pZeroGap.map(\.width) == [472, 472, 472], "零间距极限等宽 472：\(pZeroGap.map(\.width))")
      check(pZeroGap[1].minX >= pZeroGap[0].maxX && pZeroGap[2].minX >= pZeroGap[1].maxX, "零间距互不重叠")

      // 超过 472pt：绝不等宽强塞，返回 nil
      check(StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [473, 300, 300]) == nil, "超过 472pt 返回 nil")

      // 2 栏 1416pt：Claude(600) + 备忘录(501) -> [703, 703]
      let pTwo = StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [600, 501])!
      check(pTwo.map(\.width) == [703, 703], "2 栏等宽 703：\(pTwo.map(\.width))")

      // 开右抽屉 1140pt：Claude(600) > 1140/2(570) 返回 nil；[500, 500] 得 [565, 565]
      let drawerSlot = CGRect(x: 12, y: 46, width: 1140, height: 670)
      check(StageLayout.fitRibbonColumnsZeroOverlap(in: drawerSlot, minWidths: [600, 500]) == nil, "右抽屉 1140pt 放不下 600pt 2 栏等宽")
      let pDrawer2 = StageLayout.fitRibbonColumnsZeroOverlap(in: drawerSlot, minWidths: [500, 500])!
      check(pDrawer2.map(\.width) == [565, 565], "右抽屉 2 栏等宽 565：\(pDrawer2.map(\.width))")
    }

    test("槽位底板坐标翻转到背景窗左上角原点") {
      let r = StageLayout.backdropLocalRects([CGRect(x: 1452, y: 12, width: 100, height: 200)], in: visible)
      check(r == [CGRect(x: 12, y: 838, width: 100, height: 200)], "\(r)")

      // 背景窗向下延伸覆盖底部 Dock 区域（minY=0, maxY=visible.maxY）时，槽位顶边相对坐标仍严格一致
      let bdExtended = CGRect(x: visible.minX, y: 0, width: visible.width, height: visible.maxY)
      let rExt = StageLayout.backdropLocalRects([CGRect(x: 1452, y: 12, width: 100, height: 200)], in: bdExtended)
      check(rExt == r, "覆盖 Dock 区域后槽位顶边坐标应完全一致：\(rExt) vs \(r)")
    }

    test("看图弹窗安全区收敛：顶/底/离屏/超高均不遮挡上下两栏") {
      let stage = CGRect(x: 0, y: 30, width: 1440, height: 870)
      let safe = CGRect(x: 12, y: 156, width: 1416, height: 621) // y: 156..777

      // 1) 已在安全区内：保持原样
      let inside = CGRect(x: 320, y: 210, width: 700, height: 480)
      check(StageLayout.clampPopupRect(inside, into: safe, stageBounds: stage) == inside, "安全区内不挪动")

      // 2) 顶边被顶栏遮挡（y=38）：下推到 safe.minY(156)
      let topHit = CGRect(x: 300, y: 38, width: 700, height: 500)
      let rTop = StageLayout.clampPopupRect(topHit, into: safe, stageBounds: stage)
      check(rTop == CGRect(x: 300, y: 156, width: 700, height: 500), "顶边越界下推：\(rTop)")

      // 3) 底边被底栏遮挡（maxY=860 > 777）：上推使底边对齐 safe.maxY
      let botHit = CGRect(x: 300, y: 360, width: 700, height: 500)
      let rBot = StageLayout.clampPopupRect(botHit, into: safe, stageBounds: stage)
      check(rBot == CGRect(x: 300, y: 277, width: 700, height: 500), "底边越界上推：\(rBot)")

      // 4) 超高图窗（height=840 > 621）：压缩高度至 621 并卡在 156..777
      let tall = CGRect(x: 200, y: 30, width: 900, height: 840)
      let rTall = StageLayout.clampPopupRect(tall, into: safe, stageBounds: stage)
      check(rTall.minY >= safe.minY && rTall.maxY <= safe.maxY && rTall.height == safe.height, "超高窗压缩不盖上下栏：\(rTall)")

      // 5) 离屏窗口（在另一显示器 x=1600）：拉回当前屏安全区居中
      let offscreen = CGRect(x: 1600, y: 100, width: 800, height: 500)
      let rOff = StageLayout.clampPopupRect(offscreen, into: safe, stageBounds: stage)
      check(safe.contains(rOff), "离屏窗拉回安全区：\(rOff)")
    }
  }
}
