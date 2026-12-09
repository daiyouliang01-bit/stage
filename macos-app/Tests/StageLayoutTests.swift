import CoreGraphics

enum StageLayoutTests {
  // 1920x1050 的副屏 visibleFrame（x 从 1440 开始，模拟双屏）
  static let visible = CGRect(x: 1440, y: 0, width: 1920, height: 1050)

  static func run() {
    test("统一舞台（有右侧抽屉）：无左栏、底部 44pt 单层底栏、外缘 0pt 贴边、4pt 抽屉缝与统一单层 44pt 顶栏") {
      let l = StageLayout.compute(visible: visible, hasRightDrawer: true)
      check(StageLayout.outerPad == 0 && StageLayout.margin == 0 && StageLayout.gap == 0 && StageLayout.barGap == 0 && StageLayout.ribbonScrollBarGap == 0 && StageLayout.ribbonScrollBarHeight == 44, "外缘与上下栏零缝隙及 44pt 对称常量")
      check(StageLayout.columnGap == 6 && StageLayout.drawerGap == 4, "Round 3 栏缝 6pt 与抽屉缝 4pt 常量")
      check(l.topBar == CGRect(x: 1440, y: 1006, width: 1920, height: 44), "topBar \(l.topBar)")
      check(!l.showsLeftRail && l.leftRail == .zero, "无左栏 \(l.leftRail)")
      check(l.rightDrawer == CGRect(x: 3094, y: 44, width: 266, height: 962), "rightDrawer \(l.rightDrawer)")
      check(l.showsRibbonScrollBar && l.ribbonScrollBar == CGRect(x: 1440, y: 0, width: 1920, height: 44), "bottomBar \(l.ribbonScrollBar)")
      check(l.stageSlot.minX == 1440, "槽位无左栏紧贴屏幕左边缘 0pt")
      check(l.stageSlot.minY == l.ribbonScrollBar.maxY, "槽位紧贴 44pt 底栏（0pt 缝隙）")
      check(l.rightDrawer.minX - l.stageSlot.maxX == StageLayout.drawerGap, "槽位与右抽屉保持 4pt 视觉呼吸缝：\(l.rightDrawer.minX - l.stageSlot.maxX)")
      check(l.rightDrawer.maxX == visible.maxX, "右抽屉右缘紧贴屏幕右边缘 0pt")
      check(l.topBar.minY - l.stageSlot.maxY == 0, "槽位紧贴顶栏（0pt 缝隙）")

      // Unified single 44pt top bar (#116 / INV-044: all 4 (showQuota, showMarquee) states render exact 44pt, always giving Stage full vertical height!)
      for (sq, sm) in [(true, true), (true, false), (false, true), (false, false)] {
        check(StageLayout.effectiveTopBarHeight(showQuota: sq, showMarquee: sm) == 44, "unified single 44pt (\(sq),\(sm))")
        let s = StageLayout.compute(visible: visible, hasRightDrawer: true, topBarHeight: StageLayout.effectiveTopBarHeight(showQuota: sq, showMarquee: sm))
        check(s.topBar == CGRect(x: 1440, y: 1006, width: 1920, height: 44), "unified topBar \(s.topBar)")
        check(s.stageSlot.height == 962, "统一单层 44pt 顶/底栏恒定释放全高 962pt 舞台空间")
      }
    }

    test("统一舞台（无右侧抽屉）：槽位零缝隙铺满宽度并保留 44pt 单层底栏") {
      let l = StageLayout.compute(visible: visible, hasRightDrawer: false)
      check(!l.showsLeftRail && !l.showsRightDrawer && l.showsRibbonScrollBar, "flags")
      check(l.ribbonScrollBar == CGRect(x: 1440, y: 0, width: 1920, height: 44), "scrollBar \(l.ribbonScrollBar)")
      check(l.stageSlot.minY == l.ribbonScrollBar.maxY, "槽位紧贴底滚动条（0pt 缝隙）")
      check(l.stageSlot.minX == 1440 && l.stageSlot.width == 1920, "slot \(l.stageSlot)")
      let deg = StageLayout.compute(visible: CGRect(x: 0, y: 0, width: 800, height: 60), hasRightDrawer: false)
      check(l.topBar.minY - l.stageSlot.maxY == 0 && deg.topBar.height == 44 && deg.ribbonScrollBar.height == 16 && deg.stageSlot.height == 0, "槽位紧贴顶栏（0pt 缝隙）且退化高度先分顶栏")
    }

    test("连排切列：等宽、外缘 0pt 贴边、严守 >=6pt 栏缝、不重叠不越界") {
      let slot = CGRect(x: 0, y: 0, width: 1416, height: 673)
      for n in [2, 3] {
        let cols = StageLayout.ribbonColumns(in: slot, count: n)
        check(cols.count == n, "count \(n)")
        check(Set(cols.map(\.width)).count == 1, "等宽 \(n)")
        check(cols.first!.minX == slot.minX && cols.last!.maxX == slot.maxX, "外缘 0pt 贴边 \(n)")
        for (a, b) in zip(cols, cols.dropFirst()) { check(b.minX - a.maxX >= StageLayout.columnGap, "栏缝 >=6pt \(n)") }
        check(cols.last!.maxX <= slot.maxX, "不越界 \(n)")
      }
      check(StageLayout.ribbonColumns(in: slot, count: 2).map(\.width) == [705, 705], "2 栏 6pt 栏缝等宽 705")
      check(StageLayout.ribbonColumns(in: slot, count: 3).map(\.width) == [468, 468, 468], "3 栏 6pt 栏缝等宽 468")
      check(StageLayout.ribbonColumns(in: slot, count: 0).isEmpty, "0 列")
    }

    test("连排严格等宽分列：满足最小宽与 6pt 栏缝要求时全部等宽，任一窗超限则返回 nil") {
      let slot = CGRect(x: 100, y: 0, width: 1300, height: 700)
      let eq = StageLayout.ribbonColumns(in: slot, minWidths: [0, 0, 0])!
      check(eq.map(\.width) == StageLayout.ribbonColumns(in: slot, count: 3).map(\.width), "无约束时与等分一致 \(eq.map(\.width))")
      let fit400 = StageLayout.ribbonColumns(in: slot, minWidths: [0, 400, 0])!
      check(fit400.map(\.width) == [429, 429, 429], "全部严格等宽 429：\(fit400.map(\.width))")
      for (a, b) in zip(fit400, fit400.dropFirst()) { check(b.minX - a.maxX >= StageLayout.columnGap, "栏缝 >= 6pt") }
      check(fit400.first!.minX == slot.minX && fit400.last!.maxX == slot.maxX, "外缘 0pt 贴边")
      // 700 > 429：严格等宽下绝不做 [..., 700, ...] 大小眼，返回 nil
      check(StageLayout.ribbonColumns(in: slot, minWidths: [0, 700, 0]) == nil, "超过等分宽时返回 nil")
      check(StageLayout.ribbonColumns(in: slot, minWidths: [647, 647])!.map(\.width) == [647, 647], "2 栏 6pt 栏缝刚好等宽放下")
      check(StageLayout.ribbonColumns(in: slot, minWidths: [650, 650]) == nil, "2 栏 [650,650] 放不下 6pt 栏缝禁止塌缩返回 nil")
      let drawerSlot = CGRect(x: 0, y: 40, width: 1140, height: 670)
      check(StageLayout.ribbonColumns(in: drawerSlot, minWidths: [600, 500, 0]) == nil, "开右抽屉 1140pt 放不下 3 栏")
    }

    test("连排严格等宽且 6pt 栏缝自适应：禁止 [4,0] 塌缩，超限返回 nil 触发降栏") {
      let wide = CGRect(x: 1440, y: 40, width: 1896, height: 870)
      let pWide = StageLayout.fitRibbonColumnsZeroOverlap(in: wide, minWidths: [600, 500, 501])!
      check(pWide.map(\.width) == [628, 628, 628], "宽屏 3 栏 6pt 栏缝等宽 628：\(pWide.map(\.width))")
      for (a, b) in zip(pWide, pWide.dropFirst()) { check(b.minX - a.maxX >= StageLayout.columnGap, "宽屏 6pt 栏缝") }

      let small = CGRect(x: 0, y: 40, width: 1416, height: 670)
      // 微信(424) + FlClash(380) + 终端(0)：max=424 <= 468，3 栏严格等宽 [468, 468, 468]
      let pEqual3 = StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [424, 380, 0])!
      check(pEqual3.map(\.width) == [468, 468, 468], "1416 屏微信+FlClash+终端严格 3 栏等宽 468：\(pEqual3.map(\.width))")
      for (a, b) in zip(pEqual3, pEqual3.dropFirst()) { check(b.minX - a.maxX >= StageLayout.columnGap, "6pt 栏缝间距") }

      // Claude(600) + AG(500) + 终端(0)：600 > 468，不能等宽，返回 nil 降为 2 栏等宽
      check(StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [600, 500, 0]) == nil, "有窗超过 468pt 时禁止大小眼，返回 nil")

      // 临界 468pt：(1416 - 12)/3 = 468 >= 468，严格等宽贴边且 6pt 栏缝
      let pTight = StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [468, 468, 468])!
      check(pTight.map(\.width) == [468, 468, 468], "临界宽度严格等宽 468：\(pTight.map(\.width))")
      check(pTight[0].minX == small.minX && pTight[2].maxX == small.maxX, "首尾贴边")
      check(pTight[1].minX - pTight[0].maxX == 6 && pTight[2].minX - pTight[1].maxX == 6, "精确 6pt 栏缝")

      // 禁止 [4,0] 缝隙塌缩（#143 反例）：[470,470,470] in 1416 及 [600,600] in 1204 均必须返回 nil
      check(StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [470, 470, 470]) == nil, "470pt 超出 6pt 栏缝上限，禁止塌缩到 4pt/0pt")
      check(StageLayout.fitRibbonColumnsZeroOverlap(in: CGRect(x: 0, y: 40, width: 1204, height: 670), minWidths: [600, 600]) == nil, "#143 反例：1204 放 [600,600] 禁止塌缩到 4pt")

      // 2 栏 1416pt：Claude(600) + 备忘录(501) -> [705, 705]
      let pTwo = StageLayout.fitRibbonColumnsZeroOverlap(in: small, minWidths: [600, 501])!
      check(pTwo.map(\.width) == [705, 705], "2 栏等宽 705：\(pTwo.map(\.width))")
      check(pTwo[1].minX - pTwo[0].maxX == 6, "2 栏精确 6pt 栏缝")

      // 开右抽屉 1140pt：Claude(600) > (1140-6)/2(567) 返回 nil；[500, 500] 得 [567, 567]
      let drawerSlot = CGRect(x: 0, y: 40, width: 1140, height: 670)
      check(StageLayout.fitRibbonColumnsZeroOverlap(in: drawerSlot, minWidths: [600, 500]) == nil, "右抽屉 1140pt 放不下 600pt 2 栏等宽")
      let pDrawer2 = StageLayout.fitRibbonColumnsZeroOverlap(in: drawerSlot, minWidths: [500, 500])!
      check(pDrawer2.map(\.width) == [567, 567], "右抽屉 2 栏等宽 567：\(pDrawer2.map(\.width))")
      check(pDrawer2[1].minX - pDrawer2[0].maxX == 6, "右抽屉 2 栏精确 6pt 栏缝")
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

    test("多屏舞台解析：随主窗切换、激活锁定与硬件偏好回退") {
      let primary = StageDisplayDescriptor(
        id: 1, name: "Built-in Retina Display", rawName: "Built-in Retina Display",
        hardwareKey: "1552:41000:101", widthPt: 1440, heightPt: 900, isPrimary: true
      )
      let external = StageDisplayDescriptor(
        id: 2, name: "Studio Display", rawName: "Studio Display",
        hardwareKey: "1552:44000:202", widthPt: 2560, heightPt: 1440, isPrimary: false
      )
      let available = [primary, external]

      // 1) 自动模式 + 退出清除了 pinnedDisplayID：主窗拖到副屏后再次进舞台应落在副屏
      let followExt = StageLayout.resolveStageDisplayID(
        available: available, preferredKey: "", pinnedDisplayID: nil,
        mainWindowDisplayID: 2, activeMainDisplayID: 1
      )
      check(followExt == 2, "退出清 pinned 后拖到副屏应选副屏 2，实得 \(String(describing: followExt))")

      // 2) 舞台激活中 pinnedDisplayID 已锁在副屏 2：即使切回主屏活跃 App 仍保持在副屏
      let lockedActive = StageLayout.resolveStageDisplayID(
        available: available, preferredKey: "", pinnedDisplayID: 2,
        mainWindowDisplayID: 1, activeMainDisplayID: 1
      )
      check(lockedActive == 2, "激活期应锁在 pinned 2，实得 \(String(describing: lockedActive))")

      // 3) 硬件序列号偏好在 CGDirectDisplayID 漂移后仍精准命中
      let renumberedExt = StageDisplayDescriptor(
        id: 99, name: "Studio Display", rawName: "Studio Display",
        hardwareKey: "1552:44000:202", widthPt: 2560, heightPt: 1440, isPrimary: false
      )
      let byHw = StageLayout.resolveStageDisplayID(
        available: [primary, renumberedExt],
        preferredKey: external.persistenceKey,
        preferredNameFallback: external.rawName,
        pinnedDisplayID: 1,
        mainWindowDisplayID: 1,
        activeMainDisplayID: 1
      )
      check(byHw == 99, "硬件序列号应匹配重编号后的 99，实得 \(String(describing: byHw))")

      // 4) 无序列号时仅在名称唯一时回退；两台同款屏幕重名时绝不串屏
      let noSerialExt = StageDisplayDescriptor(
        id: 55, name: "DELL U2723QE", rawName: "DELL U2723QE",
        hardwareKey: "", widthPt: 2560, heightPt: 1440, isPrimary: false
      )
      let byUniqueName = StageLayout.resolveStageDisplayID(
        available: [primary, noSerialExt],
        preferredKey: "id:2",
        preferredNameFallback: "DELL U2723QE",
        pinnedDisplayID: nil, mainWindowDisplayID: 1, activeMainDisplayID: 1
      )
      check(byUniqueName == 55, "唯一名称应匹配 55，实得 \(String(describing: byUniqueName))")

      let dupA = StageDisplayDescriptor(
        id: 60, name: "DELL U2723QE #1", rawName: "DELL U2723QE",
        hardwareKey: "", widthPt: 2560, heightPt: 1440, isPrimary: false
      )
      let dupB = StageDisplayDescriptor(
        id: 61, name: "DELL U2723QE #2", rawName: "DELL U2723QE",
        hardwareKey: "", widthPt: 2560, heightPt: 1440, isPrimary: false
      )
      let dupNoMatch = StageLayout.matchPreferredDisplay(
        available: [primary, dupA, dupB],
        preferredKey: "id:2",
        preferredNameFallback: "DELL U2723QE"
      )
      check(dupNoMatch == nil, "同名多屏无序号时不应盲目回退匹配")

      // 5) 偏好外接屏断开时优雅回退主窗/首屏，matchPreferredDisplay 返回 nil（UI 显示未连接）
      let disconnectedMatch = StageLayout.matchPreferredDisplay(
        available: [primary],
        preferredKey: external.persistenceKey,
        preferredNameFallback: external.rawName
      )
      check(disconnectedMatch == nil, "外接屏断开时 matchPreferredDisplay 应返回 nil")
      let fallbackPrimary = StageLayout.resolveStageDisplayID(
        available: [primary],
        preferredKey: external.persistenceKey,
        preferredNameFallback: external.rawName,
        pinnedDisplayID: nil, mainWindowDisplayID: 1, activeMainDisplayID: 1
      )
      check(fallbackPrimary == 1, "断开时应优雅回退到主屏 1，实得 \(String(describing: fallbackPrimary))")

      // 6) 外接屏重连后即使传入 pinnedDisplayID=1 也自动恢复到偏好屏
      let reconnected = StageLayout.resolveStageDisplayID(
        available: [primary, external],
        preferredKey: external.persistenceKey,
        preferredNameFallback: external.rawName,
        pinnedDisplayID: 1, mainWindowDisplayID: nil, activeMainDisplayID: nil
      )
      check(reconnected == 2, "外接屏重连应切回偏好屏 2，实得 \(String(describing: reconnected))")
    }

    test("多屏循环切换、跨屏窗口过滤与跨屏移动判定") {
      let s1 = StageDisplayDescriptor(id: 10, name: "主屏", rawName: "主屏", hardwareKey: "", widthPt: 1440, heightPt: 900, isPrimary: true)
      let s2 = StageDisplayDescriptor(id: 20, name: "副屏", rawName: "副屏", hardwareKey: "", widthPt: 2560, heightPt: 1440, isPrimary: false)
      let s3 = StageDisplayDescriptor(id: 30, name: "竖屏", rawName: "竖屏", hardwareKey: "", widthPt: 1080, heightPt: 1920, isPrimary: false)
      check(StageLayout.nextStageDisplayID(available: [s1], currentDisplayID: 10) == nil, "单屏无下一屏")
      check(StageLayout.nextStageDisplayID(available: [s1, s2, s3], currentDisplayID: 10) == 20, "10 -> 20")
      check(StageLayout.nextStageDisplayID(available: [s1, s2, s3], currentDisplayID: 30) == 10, "30 -> 10 循环")

      let stage = CGRect(x: 1440, y: 0, width: 2560, height: 1440)
      let onOtherScreen = CGRect(x: 100, y: 80, width: 900, height: 700)
      let edgeShadow = CGRect(x: 440, y: 80, width: 1002, height: 700) // 与舞台仅 2pt 阴影搭边
      let insideStage = CGRect(x: 1600, y: 120, width: 800, height: 600)
      check(!StageLayout.isForeignWindowInStage(windowRect: onOtherScreen, stageBounds: stage), "主屏普通窗口不应干扰副屏舞台")
      check(!StageLayout.isForeignWindowInStage(windowRect: edgeShadow, stageBounds: stage), "2pt 边缘阴影不应干扰舞台")
      check(StageLayout.isForeignWindowInStage(windowRect: insideStage, stageBounds: stage), "舞台内窗口正常判定")
      check(StageLayout.isForeignWindowInStage(windowRect: nil, stageBounds: stage), "缺失几何信息保守保留")

      check(StageLayout.isCrossDisplayMove(fromDisplayID: 1, toDisplayID: 2, fromCenter: CGPoint(x: 1435, y: 400), toCenter: CGPoint(x: 1445, y: 400)), "不同 displayID 相距 10pt 也应判定跨屏")
      check(!StageLayout.isCrossDisplayMove(fromDisplayID: 1, toDisplayID: 1, fromCenter: CGPoint(x: 100, y: 400), toCenter: CGPoint(x: 1300, y: 400)), "同屏超宽移动不算跨屏")
      check(StageLayout.isCrossDisplayMove(fromDisplayID: nil, toDisplayID: nil, fromCenter: CGPoint(x: 500, y: -300), toCenter: CGPoint(x: 500, y: 400)), "上下双屏离屏回退判定跨屏")
    }
  }
}
