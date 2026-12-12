import SwiftUI
import UniformTypeIdentifiers

enum StageViewMath {
  static func safeFinite(_ value: Double, min lo: Double = 0, max hi: Double = 100_000, fallback: Double = 0) -> Double {
    guard value.isFinite else { return fallback }
    return min(hi, max(lo, value))
  }
  static func safeCGFloat(_ value: CGFloat, min lo: CGFloat = 0, max hi: CGFloat = 100_000, fallback: CGFloat = 0) -> CGFloat {
    guard value.isFinite else { return fallback }
    return min(hi, max(lo, value))
  }
  static func safePreviewPanelSize(imageSize: CGSize, screenVisibleFrame: CGRect, barHeight: CGFloat = 40) -> CGSize {
    let sw = safeCGFloat(screenVisibleFrame.width, min: 360, max: 16_384, fallback: 1440)
    let sh = safeCGFloat(screenVisibleFrame.height, min: 280, max: 16_384, fallback: 900)
    let bar = safeCGFloat(barHeight, min: 0, max: 120, fallback: 40)
    let srcW = (imageSize.width.isFinite && imageSize.width > 1) ? min(16_384, imageSize.width) : 400
    let srcH = (imageSize.height.isFinite && imageSize.height > 1) ? min(16_384, imageSize.height) : 300
    let availW = max(120, sw * 0.8)
    let availH = max(120, sh * 0.8 - bar)
    let rawScale = min(availW / srcW, availH / srcH, 3.0)
    let scale = safeCGFloat(rawScale, min: 0.05, max: 3.0, fallback: 1.0)
    let w = min(sw, max(360, srcW * scale))
    let h = min(sh, max(240, srcH * scale) + bar)
    return CGSize(width: w, height: h)
  }
  /// Strict right-click target hit resolution for bottom ribbon track: NEVER falls back to activeId or ordered.first.
  static func resolveContextTarget(x: Double, width: Double, ordered: [StageEntity]) -> StageEntity? {
    guard !ordered.isEmpty, x.isFinite, width.isFinite, width > 0, x >= 0, x <= width else { return nil }
    let idx = trackIndex(x: x, width: width, count: ordered.count)
    return ordered.indices.contains(idx) ? ordered[idx] : nil
  }
  static func trackIndex(x: Double, width: Double, count: Int) -> Int {
    guard count > 0, x.isFinite, width.isFinite, width > 0 else { return 0 }
    if x <= 0 { return 0 }; if x >= width { return count - 1 }
    let s = floor((x / width) * Double(count))
    return (s.isFinite && s >= 0) ? (s >= Double(count - 1) ? count - 1 : min(count - 1, max(0, Int(s)))) : 0
  }
  struct TopRibbonWidths: Equatable { let controlsWidth, quotaWidth, tickerWidth, composerWidth, horizontalGap: Double; let isCompact: Bool; var usedWidth: Double { controlsWidth + quotaWidth + tickerWidth + composerWidth + horizontalGap } }
  static func marqueeRepeatCount(viewW: Double, cycle: Double) -> Int {
    guard viewW.isFinite, cycle.isFinite, cycle > 0 else { return 1 }
    if viewW <= 0 { return 2 }; let r = viewW / cycle; return r.isFinite ? (r >= 62 ? 64 : min(64, max(2, Int(ceil(r)) + 2))) : 64
  }
  static func topRibbonWidths(totalWidth: Double, hasQuotaChips: Bool, isOneCol: Bool) -> TopRibbonWidths {
    let safeW = (totalWidth.isFinite && totalWidth > 0) ? totalWidth : 0, gap = min(safeW, 24), u0 = max(0, safeW - gap)
    let cB = min(u0, isOneCol ? 152 : 108), u1 = max(0, u0 - cB), qR = hasQuotaChips ? min(480, u1 * 0.35) : 0, u2 = max(0, u1 - qR)
    let tB = min(u2, 132), u3 = max(0, u2 - tB), pB = min(u3, 136), u4 = max(0, u3 - pB), cE = min(isOneCol ? 68 : 48, u4 * 0.25), pE = min(104, u4 * 0.30)
    return TopRibbonWidths(controlsWidth: floor(cB + cE), quotaWidth: floor(qR), tickerWidth: floor(tB + min(828, max(0, u4 - cE - pE))), composerWidth: floor(pB + pE), horizontalGap: floor(gap), isCompact: safeW < 920)
  }
  struct TopBarCenterWidths: Equatable { let quotaWidth, marqueeWidth, dividerWidth: Double; var usedWidth: Double { quotaWidth + marqueeWidth + dividerWidth } }
  static func singleTopBarCenterWidths(availableWidth: Double, showQuota: Bool, showMarquee: Bool, quotaIsEmpty: Bool = false) -> TopBarCenterWidths {
    let safeW = (availableWidth.isFinite && availableWidth > 0) ? availableWidth : 0
    guard showQuota || showMarquee, safeW > 0 else { return TopBarCenterWidths(quotaWidth: 0, marqueeWidth: 0, dividerWidth: 0) }
    if showQuota && showMarquee { let d = min(safeW, 13), rem = max(0, safeW - d), q = quotaIsEmpty ? min(116, rem * 0.35) : min(440, rem * 0.42); return TopBarCenterWidths(quotaWidth: floor(q), marqueeWidth: floor(max(0, rem - q)), dividerWidth: floor(d)) }
    return showQuota ? TopBarCenterWidths(quotaWidth: floor(safeW), marqueeWidth: 0, dividerWidth: 0) : TopBarCenterWidths(quotaWidth: 0, marqueeWidth: floor(safeW), dividerWidth: 0)
  }
  struct Row2Layout: Equatable { let quotaWidth, marqueeWidth, height, horizontalGap: Double; var usedWidth: Double { quotaWidth + marqueeWidth + horizontalGap } }
  static func row2Height(showQuota: Bool, showMarquee: Bool) -> Double { 0 }
  static func row2Widths(totalWidth: Double, showQuota: Bool, showMarquee: Bool) -> Row2Layout { let c = singleTopBarCenterWidths(availableWidth: totalWidth, showQuota: showQuota, showMarquee: showMarquee); return Row2Layout(quotaWidth: c.quotaWidth, marqueeWidth: c.marqueeWidth, height: 0, horizontalGap: c.dividerWidth) }
  static func clampedPercent(_ value: Double) -> Int { value.isFinite ? Int(min(100, max(0, value)).rounded()) : 0 }

  struct TopBarPartition: Equatable, Sendable {
    let totalWidth, padX, clusterGap, leftInfoX, leftInfoWidth, feedX, feedWidth: Double; let quotaRect, marqueeRect: CGRect
    let rightGroupX, rightGroupWidth, contextualActionsWidth, utilityX, utilityWidth, workspaceDockWidth, composerWidth: Double
    let utilityInRightGroup, isCompact: Bool; let tier: Int
    var leftInfoMaxX: Double { leftInfoX + leftInfoWidth }; var feedMaxX: Double { feedX + feedWidth }; var rightGroupMaxX: Double { rightGroupX + rightGroupWidth }
    var modeSwitchX: Double { utilityX }; var modeSwitchWidth: Double { utilityWidth }; var modeSwitchInRightGroup: Bool { utilityInRightGroup }
  }
  static func topBarPartition(totalWidth: Double, isStage: Bool, isOneCol: Bool, showQuota: Bool, showMarquee: Bool, quotaIsEmpty: Bool = false, hasMultiDisplay: Bool = false) -> TopBarPartition {
    let safeW = (totalWidth.isFinite && totalWidth > 0) ? min(totalWidth, 1_000_000) : 0, tier = safeW < 820 ? 0 : (safeW < 1120 ? 1 : (safeW < 1380 ? 2 : 3))
    let padX = min(floor(safeW * 0.04), tier == 0 ? 8 : 10), innerMaxX = max(padX, safeW - padX), innerW = max(0, innerMaxX - padX)
    let clusterGap = min(floor(innerW * 0.05), [6.0, 7.0, 8.0, 8.0][tier]), subGap = [4.0, 5.0, 6.0, 6.0][tier]
    let leftInfoWidth = min(tier < 2 ? 100.0 : 132.0, floor(innerW * 0.30)), leftInfoMaxX = padX + leftInfoWidth
    let desiredUtility = tier == 0 ? 88.0 : 102.0, desiredDock = [178.0, 232.0, 278.0, 332.0][tier] + (hasMultiDisplay ? (tier == 0 ? 22 : 26) : 0)
    let desiredComposer: Double = (isStage && safeW >= 1640.0) ? 220.0 : 0.0
    let desiredCtx: Double = isStage ? (tier == 0 ? (isOneCol ? 76 : 56) : (tier == 1 ? (isOneCol ? 112 : 56) : (tier == 2 ? (isOneCol ? 234 : 124) : (desiredComposer > 0 ? (isOneCol ? desiredComposer + 236 : desiredComposer + 102) : (isOneCol ? 244 : 124))))) : [76.0, 84.0, 206.0, 212.0][tier]
    let rem = max(0, innerMaxX - leftInfoMaxX), utilW = min(desiredUtility, rem), r1 = max(0, rem - utilW)
    let dockGap = (desiredDock > 0 && r1 > subGap) ? subGap : 0, dockW = min(desiredDock, max(0, r1 - dockGap)), r2 = max(0, r1 - dockGap - dockW)
    let ctxGap = (desiredCtx > 0 && r2 >= subGap + 24) ? subGap : 0, ctxW = ctxGap > 0 ? min(desiredCtx, max(0, r2 - ctxGap)) : 0
    let compW = (desiredComposer > 0 && ctxW >= desiredComposer + 48) ? desiredComposer : 0
    let rightW = min(rem, ctxW + ctxGap + utilW + dockGap + dockW), rightX = max(leftInfoMaxX, innerMaxX - rightW), utilX = min(rightX + rightW - utilW, rightX + ctxW + ctxGap)
    let effGap = min(clusterGap, floor(max(0, rightX - leftInfoMaxX) * 0.25)), feedX = min(rightX, leftInfoMaxX + effGap), feedMaxX = max(feedX, rightX - effGap), feedW = max(0, feedMaxX - feedX)
    let c = singleTopBarCenterWidths(availableWidth: feedW, showQuota: showQuota, showMarquee: showMarquee, quotaIsEmpty: quotaIsEmpty), hasQ = showQuota && c.quotaWidth >= 48, hasM = showMarquee && c.marqueeWidth >= 48
    let mX = (hasQ && hasM) ? (feedX + c.quotaWidth + c.dividerWidth) : feedX, mW = hasM ? min(c.marqueeWidth, max(0, feedMaxX - mX)) : 0
    return TopBarPartition(totalWidth: safeW, padX: padX, clusterGap: effGap, leftInfoX: padX, leftInfoWidth: leftInfoWidth, feedX: feedX, feedWidth: feedW, quotaRect: hasQ ? CGRect(x: feedX, y: 5, width: c.quotaWidth, height: 34) : .zero, marqueeRect: mW >= 48 ? CGRect(x: mX, y: 8, width: mW, height: 28) : .zero, rightGroupX: rightX, rightGroupWidth: rightW, contextualActionsWidth: ctxW, utilityX: utilX, utilityWidth: utilW, workspaceDockWidth: dockW, composerWidth: compW, utilityInRightGroup: true, isCompact: tier <= 1, tier: tier)
  }

  struct BottomRailPartition: Equatable, Sendable {
    static let height = Double(StageLayout.ribbonScrollBarHeight), defaultMaxInlineDockApps = 0
    let totalWidth, height, padX, itemSpacing, switcherX, switcherWidth, appTrackX, appTrackWidth: Double
    let maxInlineDockCount: Int; let dockClusterWidth: Double; let showSliderTrack: Bool; let sliderWidth: Double
    let showReturnFrontButton, showScrollNav: Bool; let fixedChromeWidth: Double; var minTrackWidth: Double { appTrackWidth }
  }
  static func bottomRailPartition(barWidth: Double, hasScrollRange: Bool, maxInlineDockApps: Int = 0, availableDockApps: Int = 0) -> BottomRailPartition {
    bottomRailPartition(totalWidth: barWidth, dockEnabled: availableDockApps > 0, maxInlineDockApps: min(maxInlineDockApps, max(0, availableDockApps)), hasScrollRange: hasScrollRange, hasReturnFront: hasScrollRange)
  }
  static func bottomRailPartition(totalWidth: Double, dockEnabled: Bool, maxInlineDockApps: Int, hasScrollRange: Bool, hasReturnFront: Bool) -> BottomRailPartition {
    let safeW = (totalWidth.isFinite && totalWidth > 0) ? min(totalWidth, 1_000_000) : 0
    let swConst = 124.0, dockToggleW = 28.0, stride = 28.0, divGap = 9.0, arrowsW = 44.0, rangeW = 40.0, retW = 26.0
    let padX = min(10.0, floor(safeW * 0.04)), sp = min(8.0, floor(safeW * 0.02)), innerMaxX = max(padX, safeW - padX), innerW = max(0, innerMaxX - padX)
    let reqDock = dockEnabled ? max(0, min(10, maxInlineDockApps)) : 0, inlineZoneW = (reqDock > 0 && safeW >= 1000) ? min((safeW - 1000) * 0.25, Double(reqDock) * stride) : 0
    let maxInline = inlineZoneW > 0 ? min(reqDock, Int(floor(inlineZoneW / stride))) : 0, dockGap = dockEnabled ? min(6.0, sp) : 0, desiredDockW = dockEnabled ? (dockToggleW + inlineZoneW) : 0
    var showSlider = hasScrollRange && safeW >= 660, sliderW = showSlider ? (56 + min(40, max(0, safeW - 660) * 0.10)) : 0, showRet = hasReturnFront && safeW >= 540, showNav = hasScrollRange && safeW >= 460
    func measureRight(_ nav: Bool, _ sl: Bool, _ sw: Double, _ ret: Bool) -> Double { var rw = nav ? (arrowsW + 6 + rangeW + ((sl && sw > 0) ? (6 + sw) : 0)) : 0; if ret { rw += (rw > 0 ? 6 : 0) + retW }; return rw > 0 ? rw + sp : 0 }
    let baseLeft = desiredDockW + (desiredDockW > 0 ? dockGap : 0) + swConst + divGap; var rightW = measureRight(showNav, showSlider, sliderW, showRet)
    if safeW < 660 {
      if showSlider && baseLeft + rightW > innerW { showSlider = false; sliderW = 0; rightW = measureRight(showNav, false, 0, showRet) }
      if showRet && baseLeft + rightW > innerW { showRet = false; rightW = measureRight(showNav, false, 0, false) }
      if showNav && baseLeft + rightW > innerW { showNav = false; rightW = 0 }
    }
    let dockW = min(desiredDockW, innerW), effDockGap = dockW > 0 ? min(dockGap, max(0, innerW - dockW)) : 0, swX = min(innerMaxX, padX + dockW + effDockGap)
    let swW = min(swConst, max(0, innerMaxX - swX)), effDiv = (swW > 0 && max(0, innerMaxX - (swX + swW)) > divGap) ? divGap : 0
    let trackX = min(innerMaxX, swX + swW + effDiv), avail = max(0, innerMaxX - trackX), clampedR = min(rightW, avail)
    if clampedR < rightW { showSlider = false; sliderW = 0; showRet = false; showNav = false }
    let trackW = max(0, avail - clampedR)
    return BottomRailPartition(totalWidth: safeW, height: BottomRailPartition.height, padX: padX, itemSpacing: sp, switcherX: swX, switcherWidth: swW, appTrackX: trackX, appTrackWidth: trackW, maxInlineDockCount: maxInline, dockClusterWidth: dockW, showSliderTrack: showSlider, sliderWidth: sliderW, showReturnFrontButton: showRet, showScrollNav: showNav, fixedChromeWidth: max(0, safeW - trackW))
  }
  static func ribbonPillTooltip(name: String, windowBadge: String?, windowTitle: String, capabilityBadge: String?) -> String {
    let badge = windowBadge?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", title = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    var head = name; if !badge.isEmpty && badge != name { head += " · \(badge)" }; if !title.isEmpty && title != name && title != badge { head += " — \(title)" }
    var lines = [head]; if let c = capabilityBadge?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { lines.append("自适应规格：\(c)") }
    lines.append("单击聚焦 · 双击置顶/进舞台 · 拖动排序 · 右键更多"); return lines.joined(separator: "\n")
  }
  struct GutterFocusSpec: Equatable, Sendable { let hairlineX: Double; let activeRimRect: CGRect? }
  static func activeColumnIndicatorSegment(wells: [CGRect], wellEntityIds: [String], activeEntityId: String, topBarWidth: Double) -> CGRect? {
    let safeW = (topBarWidth.isFinite && topBarWidth > 0) ? topBarWidth : 0
    guard safeW > 0, !activeEntityId.isEmpty, let i = wellEntityIds.firstIndex(of: activeEntityId), wells.indices.contains(i), StageLayout.isFiniteRect(wells[i]), wells[i].width > 0 else { return nil }
    let x0 = max(0, min(safeW, Double(wells[i].minX))), x1 = max(x0, min(safeW, Double(wells[i].maxX))); return (x1 - x0) >= 1 ? CGRect(x: x0, y: 0, width: x1 - x0, height: 2) : nil
  }
  static func gutterFocusSpecs(wells: [CGRect], wellEntityIds: [String], activeEntityId: String, columnGap: Double = Double(StageLayout.columnGap)) -> [GutterFocusSpec] {
    _ = columnGap; guard wells.count >= 2 else { return [] }
    let activeIdx = activeEntityId.isEmpty ? nil : wellEntityIds.firstIndex(of: activeEntityId)
    return (0..<(wells.count - 1)).compactMap { i in
      let l = wells[i], r = wells[i + 1]; guard StageLayout.isFiniteRect(l), StageLayout.isFiniteRect(r) else { return nil }
      let gS = Double(l.maxX), gE = Double(r.minX), gW = gE - gS; guard gW.isFinite, gW > 0 else { return nil }
      let rimW = min(2, max(0, floor(gW * 0.5) - 1)), topY = Double(min(l.minY, r.minY)), h = Double(max(l.height, r.height))
      let rim: CGRect? = (rimW >= 1 && h > 0) ? (activeIdx == i ? CGRect(x: gS, y: topY, width: rimW, height: h) : (activeIdx == i + 1 ? CGRect(x: gE - rimW, y: topY, width: rimW, height: h) : nil)) : nil
      return GutterFocusSpec(hairlineX: gS + floor(gW * 0.5), activeRimRect: rim)
    }
  }
}

struct SpatialStageView: View {
  @EnvironmentObject var store: MissionStore; @Environment(\.accessibilityReduceMotion) private var reduceMotion; @State private var appeared = false
  var body: some View {
    let visible = store.spatialVisibleEntities(), zMap = Dictionary(store.spatialZOrder.enumerated().map { ($0.element, Double($0.offset)) }, uniquingKeysWith: { _, latest in latest })
    GeometryReader { geo in
      let safeGeoW = StageViewMath.safeCGFloat(geo.size.width, min: 1, max: 32_768, fallback: 1400)
      let safeGeoH = StageViewMath.safeCGFloat(geo.size.height, min: 1, max: 32_768, fallback: 800)
      let auto = store.spatialAutoArrange, rects = auto ? store.autoLayoutRects(containerWidth: Double(safeGeoW)) : store.spatialRects
      let ext = visible.reduce(into: (r: 1420.0, b: 800.0)) { a, e in
        if let r = rects[e.id], r.x.isFinite, r.y.isFinite, r.width.isFinite, r.height.isFinite {
          a.r = max(a.r, min(20_000, r.x + r.width + 48))
          a.b = max(a.b, min(20_000, r.y + r.height + 48))
        }
      }
      ScrollView(auto ? [.vertical] : [.horizontal, .vertical], showsIndicators: true) {
        ZStack(alignment: .topLeading) {
          Color.clear.frame(width: auto ? safeGeoW : max(safeGeoW, CGFloat(ext.r)), height: max(max(1, safeGeoH - 24), CGFloat(ext.b)))
          ForEach(Array(visible.enumerated()), id: \.element.id) { idx, ent in SpatialFloatingCard(entity: ent, rect: rects[ent.id] ?? SpatialRect(x: 32, y: 24, width: 450, height: 370), appeared: appeared, appearOrder: Double(idx)).zIndex(zMap[ent.id] ?? 0) }
        }.animation(StageMotion.spring(StageMotion.gentle, reduceMotion: reduceMotion), value: rects).padding(.bottom, 24)
      }.onAppear { store.spatialContainerWidth = Double(safeGeoW); DispatchQueue.main.async { appeared = true } }.onDisappear { appeared = false }.onChange(of: geo.size.width) { _, w in if w.isFinite, w > 0 { store.spatialContainerWidth = Double(w) } }
    }.overlay {
      if let pid = store.spatialPeekEntityId {
        ZStack(alignment: .bottom) { Color.black.opacity(0.38).contentShape(Rectangle()).onTapGesture { store.closeSpatialPeek() }; Text("正在放大 \(store.entities.first(where: { $0.id == pid })?.name ?? "") · 点空白处收回 · 双击卡片进入聚焦").stagePill(fg: .white.opacity(0.92), bg: Color.black.opacity(0.55), size: 11.5, hPad: 14, vPad: 6).padding(.bottom, 18).allowsHitTesting(false) }.transition(.opacity)
      }
    }.animation(.easeOut(duration: 0.18), value: store.spatialPeekEntityId)
  }
}

private struct SpatialFloatingCard: View {
  @EnvironmentObject var store: MissionStore; @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let entity: StageEntity; let rect: SpatialRect; var appeared = true, appearOrder: Double = 0
  @State private var dragStart: CGPoint? = nil; @State private var dragOffset: CGSize = .zero; @State private var resizeStartW: Double? = nil; @State private var resizeDeltaW: Double = 0
  @State private var isInteracting = false
  private let headerH = 30.0, composerH = 34.0
  private func snap(_ v: Double) -> Double { guard v.isFinite else { return 0 }; return (v * 2).rounded() / 2 }
  private func clampW(_ w: Double) -> Double { StageViewMath.safeFinite(w, min: 300, max: 1120, fallback: 450) }
  private func beginInteraction() {
    if !isInteracting { isInteracting = true; store.setCardInteracting(true) }
  }
  private func endInteraction() {
    dragStart = nil; dragOffset = .zero; resizeStartW = nil; resizeDeltaW = 0
    if isInteracting { isInteracting = false; store.setCardInteracting(false) }
  }
  private var tapGesture: some Gesture { TapGesture(count: 2).onEnded { store.enterTrueWindowStage(entity.id) }.exclusively(before: TapGesture(count: 1).onEnded { store.openSpatialPeek(entity.id) }) }
  var body: some View {
    let p = StagePalette(theme: store.theme), isSel = store.activeEntityId == entity.id, isLive = store.isSpatialCardLive(entity.id)
    let rawAspect = store.effectiveROIAspect(for: entity), roiAspect = StageViewMath.safeFinite(rawAspect, min: 0.45, max: 2.45, fallback: 1.5)
    let collapsed = store.spatialCollapsedIds.contains(entity.id)
    let safeRectX = StageViewMath.safeFinite(rect.x, min: 12, max: 16_000, fallback: 32)
    let safeRectY = StageViewMath.safeFinite(rect.y, min: 12, max: 16_000, fallback: 24)
    let safeRectW = clampW(rect.width)
    let safeRectH = StageViewMath.safeFinite(rect.height, min: 160, max: 1200, fallback: 370)
    let vpW = snap(clampW(resizeStartW != nil ? (resizeStartW ?? safeRectW) + resizeDeltaW : safeRectW))
    let vpH = snap(resizeStartW != nil ? min(740, max(190, (vpW / roiAspect).rounded())) : max(160, safeRectH - headerH - composerH))
    let totalH = collapsed ? headerH : snap(vpH + headerH + composerH), shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
    let offX = snap(max(12, safeRectX + (dragOffset.width.isFinite ? dragOffset.width : 0)))
    let offY = snap(max(12, safeRectY + (dragOffset.height.isFinite ? dragOffset.height : 0)))
    VStack(spacing: 0) {
      headerBar(p, isLive: isLive, collapsed: collapsed, w: vpW, h: totalH, safeRectX: safeRectX, safeRectY: safeRectY)
      if !collapsed {
        Divider().overlay(p.rimBorder.opacity(0.75))
        ZStack(alignment: .bottomTrailing) {
          if isLive && entity.windowCount > 0 { ZStack(alignment: .bottomLeading) { LiveWindowSurfaceView(entity: entity, compact: true, cornerRadius: 0).frame(width: vpW, height: vpH); Label("单击放大操作 · 双击进入聚焦", systemImage: "hand.tap.fill").stagePill(fg: .white.opacity(0.92), bg: Color.black.opacity(0.55), size: 9.5, hPad: 8, vPad: 3.5).padding(8).allowsHitTesting(false) } }
          else { EntityCardContentView(entity: entity, hideExpandButton: false) { store.openSpatialPeek(entity.id) }.frame(width: vpW, height: vpH) }
          Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 8.5, weight: .bold)).foregroundColor(.white.opacity(0.88)).padding(5).background(Color.black.opacity(0.55), in: Circle()).overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1)).padding(6).help("拖拽缩放卡片")
            .gesture(DragGesture().onChanged { v in
              guard v.translation.width.isFinite, v.translation.height.isFinite else { return }
              if resizeStartW == nil { beginInteraction(); store.selectEntity(entity.id); resizeStartW = vpW }
              resizeDeltaW = v.translation.width + v.translation.height * 0.45
            }
              .onEnded { v in
                let dw = (v.translation.width.isFinite ? v.translation.width : 0) + (v.translation.height.isFinite ? v.translation.height * 0.45 : 0)
                let ew = clampW((resizeStartW ?? vpW) + dw), eh = min(740, max(190, (ew / roiAspect).rounded()))
                endInteraction()
                store.leaveAutoArrangeForManualEdit()
                store.updateSpatialRect(entity.id, rect: SpatialRect(x: safeRectX, y: safeRectY, width: clampW(eh * roiAspect), height: eh + headerH + composerH), persist: true)
              })
        }.frame(width: vpW, height: vpH).contentShape(Rectangle()).gesture(tapGesture)
        Divider().overlay(p.rimBorder.opacity(0.65)); SpatialCardInlineComposer(entity: entity).frame(width: vpW, height: composerH)
      }
    }.frame(width: vpW, height: totalH).clipShape(shape).stageGlass(palette: p, radius: 20, elevated: isSel).overlay(shape.strokeBorder(isSel ? p.accent.opacity(0.75) : .clear, lineWidth: 1.4))
      .scaleEffect(appeared ? 1 : 0.95).opacity(appeared ? 1 : 0).animation(StageMotion.spring(StageMotion.gentle.delay(min(0.25, appearOrder * 0.02)), reduceMotion: reduceMotion), value: appeared)
      .offset(x: offX, y: offY)
      .onChange(of: collapsed) { _, _ in endInteraction() }
      .onDisappear { endInteraction() }
  }
  private func headerBar(_ p: StagePalette, isLive: Bool, collapsed: Bool, w: Double, h: Double, safeRectX: Double, safeRectY: Double) -> some View {
    HStack(spacing: 6) {
      TrafficLightsView(spacing: 6.5, canClose: entity.windowCount > 0, minimizeSymbol: collapsed ? "plus" : "minus", closeHelp: "关闭窗口", minimizeHelp: collapsed ? "展开" : "收起", zoomHelp: "进入真窗舞台", onClose: { store.closeEntityWindow(entity) }, onMinimize: { store.toggleCollapseEntityCard(entity) }, onZoom: { store.enterTrueWindowStage(entity.id) }).padding(.trailing, 2)
      RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 17, cornerRadius: 4.5)
      Text(entity.name).font(.system(size: 11.5, weight: .semibold)).foregroundColor(p.textPrimary)
      if let badge = entity.windowBadge, !badge.isEmpty { Text(badge).font(.system(size: 9.5, weight: .medium)).foregroundColor(p.accent).lineLimit(1) }
      if entity.isRunning { Circle().fill(entity.isStreaming ? p.accent : p.liveGreen).frame(width: 6, height: 6) }
      if entity.unreadCount > 0 { Text("\(entity.unreadCount)").stagePill(fg: p.onAccent, bg: p.urgentAmber, size: 9, weight: .bold, hPad: 5, vPad: 1) }
      if store.customCropROIs[entity.id] != nil { Button { store.saveCropROI(entityId: entity.id, roi: nil) } label: { HStack(spacing: 2) { Text("自定景框"); Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }.stagePill(fg: p.accent, bg: p.accentSoft, size: 9.5, hPad: 6, vPad: 1.5) }.buttonStyle(.plain) }
      Spacer()
      if entity.windowCount > 0 { StageIconBtn(icon: isLive ? "doc.plaintext" : "sparkles.tv", help: isLive ? "原生会话卡" : "实时桌面画面", palette: p, size: 20, fg: isLive ? p.accent : p.textSecondary, fill: p.inputBg) { store.toggleSingleCardLiveMode(entity.id) } }
      if entity.windowCount > 0 || entity.kind == .desktopApp { StageIconBtn(icon: "crop", help: "微调取景范围", palette: p, size: 20, fill: p.inputBg) { store.openCropEditor(entity.id) } }
      Button { store.enterTrueWindowStage(entity.id) } label: { Label("真窗", systemImage: "macwindow.on.rectangle").stagePill(fg: p.accent, bg: p.accentSoft, size: 9.5, weight: .semibold, hPad: 7, vPad: 3.5) }.buttonStyle(.plain)
    }.padding(.horizontal, 10).frame(width: w, height: headerH).background(p.cardElevatedBg.opacity(0.75)).contentShape(Rectangle()).gesture(tapGesture)
      .gesture(DragGesture(minimumDistance: 6).onChanged { v in
        guard v.translation.width.isFinite, v.translation.height.isFinite else { return }
        if dragStart == nil { beginInteraction(); store.selectEntity(entity.id); dragStart = CGPoint(x: safeRectX, y: safeRectY) }
        dragOffset = v.translation
      }
        .onEnded { v in
          let o = dragStart ?? CGPoint(x: safeRectX, y: safeRectY)
          let dx = v.translation.width.isFinite ? v.translation.width : 0, dy = v.translation.height.isFinite ? v.translation.height : 0
          endInteraction()
          store.leaveAutoArrangeForManualEdit()
          store.updateSpatialRect(entity.id, rect: SpatialRect(x: max(12, o.x + dx), y: max(12, o.y + dy), width: w, height: h), persist: true)
        })
  }
}
private struct SpatialCardInlineComposer: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity
  private var draft: Binding<String> { store.delivery.draft(.init(entity)) }
  var body: some View {
    let p = StagePalette(theme: store.theme), canSend = !store.delivery.isBusy(entity.id) && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    HStack(spacing: 6) {
      TextField("回复 \(entity.name)…", text: draft).textFieldStyle(.plain).font(.system(size: 11.5)).foregroundColor(p.textPrimary).onSubmit { submit() }
      Button(store.sendKeyStyle(for: entity.id).shortLabel) { store.cycleSendKeyStyle(for: entity.id) }.buttonStyle(.plain).stagePill(fg: p.textSecondary, bg: p.inputBg, size: 9.5, design: .monospaced, hPad: 6, vPad: 2.5)
      Button(action: submit) { Image(systemName: "paperplane.fill").font(.system(size: 10, weight: .semibold)).foregroundColor(p.onAccent).padding(5).background(canSend ? p.accent : p.textMuted, in: Circle()) }.buttonStyle(.plain).disabled(!canSend)
    }.padding(.horizontal, 10).frame(maxWidth: .infinity, maxHeight: .infinity).background(p.cardBg.opacity(0.85))
  }
  private func submit() {
    guard !store.delivery.isBusy(entity.id) else { return }
    store.sendMessage(to: entity, text: draft.wrappedValue, autoActivate: false)
  }
}

struct EntityCardContentView: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity; var hideExpandButton = false; let onTap: () -> Void
  var body: some View { EntityCardContentInner(entity: entity, hideExpandButton: hideExpandButton, onTap: onTap, transcriptService: store.transcriptService, appCardService: store.appCardService, digestService: store.digestService) }
}
private struct EntityCardContentInner: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity; let hideExpandButton: Bool; let onTap: () -> Void
  @ObservedObject var transcriptService: SessionTranscriptService; @ObservedObject var appCardService: AppCardService; @ObservedObject var digestService: WindowDigestService
  var body: some View {
    let p = StagePalette(theme: store.theme), sessionSnap = transcriptService.snapshot(for: entity.id), appSnap = appCardService.snapshot(for: entity.id), digest = digestService.digest(for: entity.id)
    let storedMsgs = store.messages(for: entity), isCli = (entity.kind == .agent && entity.windowCount == 0), activeSess = sessionSnap?.availableSessions.first(where: { $0.id == sessionSnap?.activeSessionId }) ?? sessionSnap?.availableSessions.first
    let headerTitle = activeSess?.title ?? appSnap?.headerTitle ?? digest?.headerTitle ?? (isCli ? "\(entity.name) · 本地终端代理" : entity.summary)
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 6) {
        Image(systemName: headerIcon(appSnap, isCli)).font(.system(size: 10.5)).foregroundColor(p.accent)
        if let snap = sessionSnap, snap.availableSessions.count > 1 {
          Menu { ForEach(snap.availableSessions) { s in Button { transcriptService.selectSession(for: entity.id, sessionId: s.id) } label: { HStack { Text(s.title); if s.id == snap.activeSessionId { Image(systemName: "checkmark") } } } } } label: { HStack(spacing: 4) { Text(activeSess?.title ?? entity.windowTitle).font(.system(size: 11, weight: .semibold)).foregroundColor(p.textPrimary).lineLimit(1); Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold)).foregroundColor(p.textSecondary) } }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        } else { Text(headerTitle).font(.system(size: 11, weight: .semibold)).foregroundColor(p.textPrimary).lineLimit(1) }
        Spacer(minLength: 4)
        if let snap = sessionSnap, !snap.turns.isEmpty { Text("\(snap.turns.count) 条").stagePill(fg: p.textMuted, bg: p.inputBg, size: 9.5, design: .monospaced, hPad: 6, vPad: 2) } else if let appSnap, appSnap.flavor == .finder { Text("\(appSnap.files.count) 项").stagePill(fg: p.textMuted, bg: p.inputBg, size: 9.5, design: .monospaced, hPad: 6, vPad: 2) }
        if !hideExpandButton && entity.windowCount > 0 { Button(action: onTap) { HStack(spacing: 3) { Text("真窗操控"); Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .bold)) }.stagePill(fg: p.accent, bg: p.accentSoft, size: 9.5, hPad: 7, vPad: 2.5) }.buttonStyle(.plain) } else if isCli { Text("直连就绪").font(.system(size: 9.5, weight: .medium)).foregroundColor(p.liveGreen) }
      }.padding(.horizontal, 12).padding(.vertical, 7); Divider().overlay(p.rimBorder.opacity(0.6))
      ScrollViewReader { proxy in
        ScrollView(.vertical, showsIndicators: true) { LazyVStack(alignment: .leading, spacing: 9) {
          if let snap = sessionSnap { if !snap.turns.isEmpty { ForEach(snap.turns.suffix(24)) { sessionTurnView($0, p) } } else { emptyBox(activeSess?.title ?? entity.name, "当前选中会话暂无最终回复记录。", p) } }
          else if let appSnap { nativeAppBody(appSnap, p) }
          else if let digest, !digest.items.isEmpty { ForEach(digest.items) { digestRow($0, p) }; if digest.hasVisualMediaHint, let thumb = digest.previewThumbnail { HStack { Spacer(); previewImg(thumb, maxH: 130, p); Spacer() }.padding(.top, 4) } }
          else if !storedMsgs.isEmpty && (entity.windowCount == 0 || entity.kind != .agent) {
            ForEach(storedMsgs.suffix(30)) { m in let mine = (m.role == "user" || m.role == "me"); VStack(alignment: mine ? .trailing : .leading, spacing: 2.5) { HStack(spacing: 5) { Text(mine ? "› \(m.author)" : "‹ \(m.author)").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(mine ? p.accent : p.liveGreen); Text(m.timeLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(p.textMuted) }; bubble(m.text, fg: p.textPrimary, bg: mine ? p.accentSoft : p.inputBg, radius: 10, selectable: true) }.frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading) }
          } else if let thumb = digest?.previewThumbnail { previewImg(thumb, maxH: nil, p) }
          else { emptyBox(entity.windowTitle.isEmpty ? "\(entity.name) 就绪" : entity.windowTitle, entity.windowCount > 0 ? "正在装载内容，或点击右上「真窗操控」。" : "本地终端直连就绪。", p) }
          Color.clear.frame(height: 1).id("bottom-anchor")
        }.padding(11) }.overlay(alignment: .top) { LinearGradient(colors: [p.cardBg, p.cardBg.opacity(0)], startPoint: .top, endPoint: .bottom).frame(height: 14).allowsHitTesting(false) }
          .onAppear { if sessionSnap != nil || digest != nil { proxy.scrollTo("bottom-anchor", anchor: .bottom) } }
          .onChange(of: "\(sessionSnap?.turns.last?.id ?? "")|\(digest?.items.last?.id ?? "")|\(digest?.items.count ?? 0)|\(storedMsgs.count)") { withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo("bottom-anchor", anchor: .bottom) } }
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity).background(p.cardBg)
  }
  private func headerIcon(_ s: AppCardSnapshot?, _ cli: Bool) -> String { guard let s else { return cli ? "terminal.fill" : (entity.kind == .agent ? "sparkles" : "bubble.left.and.bubble.right.fill") }; switch s.flavor { case .finder: return "folder.fill"; case .terminal: return "terminal.fill"; case .systemSettings: return "gearshape.fill"; case .notes: return "note.text"; case .flclash: return "bolt.shield.fill"; case .genericApp: return "macwindow" } }
  private func bubble(_ text: String, fg: Color, bg: Color, radius: CGFloat = 11, selectable: Bool = false) -> some View { let t = Text(text).font(.system(size: 11.5)).foregroundColor(fg).padding(.horizontal, 10).padding(.vertical, 6.5).background(bg, in: RoundedRectangle(cornerRadius: radius, style: .continuous)); return Group { if selectable { t.textSelection(.enabled) } else { t } } }
  private func emptyBox(_ title: String, _ body: String, _ p: StagePalette) -> some View { VStack(alignment: .leading, spacing: 6) { Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(p.textPrimary); Text(body).font(.system(size: 11)).foregroundColor(p.textSecondary) }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(p.inputBg, in: RoundedRectangle(cornerRadius: 10)) }
  private func previewImg(_ img: NSImage, maxW: CGFloat? = nil, maxH: CGFloat?, _ p: StagePalette) -> some View { Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: maxW, maxHeight: maxH).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous)).overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.rimBorder, lineWidth: 1)).contentShape(Rectangle()).highPriorityGesture(TapGesture().onEnded { ImagePreviewPanel.shared.show(img) }).help("点击放大") }
  @ViewBuilder private func nativeAppBody(_ s: AppCardSnapshot, _ p: StagePalette) -> some View {
    switch s.flavor {
    case .finder:
      let home = FileManager.default.homeDirectoryForCurrentUser.path, root = AppPaths.projectRoot, dirs = [("下载", "\(home)/Downloads"), ("桌面", "\(home)/Desktop"), ("文稿", "\(home)/Documents"), ("主目录", home)] + ((root != home && !URL(fileURLWithPath: root).lastPathComponent.isEmpty) ? [(URL(fileURLWithPath: root).lastPathComponent, root)] : [])
      let normSub = (s.subtitle as NSString).expandingTildeInPath
      VStack(alignment: .leading, spacing: 7) {
        ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 5) { ForEach(dirs, id: \.1) { l, path in
          let normPath = URL(fileURLWithPath: path).standardizedFileURL.path
          let cur = appCardService.finderFolderOverrideByEntityId[entity.id].map { URL(fileURLWithPath: $0).standardizedFileURL.path == normPath } ?? (URL(fileURLWithPath: normSub).standardizedFileURL.path == normPath)
          Button(l) { appCardService.setFinderDirectory(path, for: entity.id) }.buttonStyle(.plain).stagePill(fg: cur ? p.accent : p.textSecondary, bg: cur ? p.accentSoft : p.inputBg, size: 10, weight: cur ? .semibold : .medium, hPad: 8, vPad: 3.5)
        } } }
        Text(s.subtitle).font(.system(size: 9.5, design: .monospaced)).foregroundColor(p.textMuted).lineLimit(1)
        if s.files.isEmpty { Text("当前目录为空").font(.system(size: 11)).foregroundColor(p.textSecondary).padding(8) } else { ForEach(s.files.prefix(16)) { f in
          HStack(spacing: 8) { FinderFileIconView(path: f.path, isDirectory: f.isDirectory, size: 18); Text(f.name).font(.system(size: 11, weight: .medium)).foregroundColor(p.textPrimary).lineLimit(1); Spacer(); Text(f.sizeText).font(.system(size: 9.5, design: .monospaced)).foregroundColor(p.textMuted) }.padding(.horizontal, 8).padding(.vertical, 5).background(p.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous)).contentShape(Rectangle()).onDrag { NSItemProvider(object: URL(fileURLWithPath: f.path) as NSURL) }.onTapGesture(count: 2) { if f.isDirectory { appCardService.setFinderDirectory(f.path, for: entity.id) } else { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)]) } }
        } }
      }
    case .terminal: Text(s.monospacedBody ?? "终端待命中…").font(.system(size: 10.5, design: .monospaced)).foregroundColor(p.textPrimary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(9).background(p.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    case .flclash: FlClashCardBodyView(telemetryState: store.telemetryState, palette: p)
    case .systemSettings, .notes, .genericApp:
      VStack(alignment: .leading, spacing: 6) {
        Text(s.subtitle).font(.system(size: 10, weight: .medium)).foregroundColor(p.textMuted)
        if s.items.isEmpty { emptyBox(entity.name, "已就绪，点击右上「真窗操控」进入 \(entity.name) 原生窗口操作。", p) } else { ForEach(Array(s.items.enumerated()), id: \.offset) { _, line in Text(line).font(.system(size: 11)).foregroundColor(p.textPrimary).textSelection(.enabled).padding(.horizontal, 9).padding(.vertical, 5.5).frame(maxWidth: .infinity, alignment: .leading).background(p.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous)) } }
      }
    }
  }
  @ViewBuilder private func sessionTurnView(_ turn: SessionTurn, _ p: StagePalette) -> some View {
    switch turn.role {
    case .user: VStack(alignment: .trailing, spacing: 3) { HStack(spacing: 5) { if !turn.timestampLabel.isEmpty { Text(turn.timestampLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(p.textMuted) }; Text("› \(turn.author)").font(.system(size: 9.5, weight: .semibold, design: .monospaced)).foregroundColor(p.accent) }; bubble(turn.text, fg: p.textPrimary, bg: p.accentSoft, radius: 12, selectable: true) }.frame(maxWidth: .infinity, alignment: .trailing)
    case .assistant:
      VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 6) { Text("‹ \(turn.author)").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(p.liveGreen); if let m = turn.modelLabel, !m.isEmpty { Text(m).stagePill(fg: p.textSecondary, bg: p.cardBg, size: 9, design: .monospaced, hPad: 5, vPad: 1) }; if turn.toolCount > 0 { Text("工具 ×\(turn.toolCount)").stagePill(fg: p.accent, bg: p.accentSoft, size: 9, design: .monospaced, hPad: 5, vPad: 1) }; Spacer(); if !turn.timestampLabel.isEmpty { Text(turn.timestampLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(p.textMuted) } }
        VStack(alignment: .leading, spacing: 6) { ForEach(Array(MarkdownLite.codeBlocks(turn.text).enumerated()), id: \.offset) { _, seg in if seg.isCode { ScrollView(.horizontal, showsIndicators: false) { Text(seg.content).font(.system(size: 10.5, design: .monospaced)).foregroundColor(p.textPrimary).textSelection(.enabled).padding(8) }.frame(maxWidth: .infinity, alignment: .leading).background(p.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous)) } else { Text(MarkdownLite.render(seg.content)).font(.system(size: 11.5)).lineSpacing(3.2).foregroundColor(p.textPrimary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) } } }
      }.padding(9).frame(maxWidth: .infinity, alignment: .leading).background(p.inputBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    case .status: HStack(spacing: 6) { Circle().fill(p.accent).frame(width: 5, height: 5); Text(turn.text).font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundColor(p.accent); if !turn.timestampLabel.isEmpty { Spacer(); Text(turn.timestampLabel).font(.system(size: 9, design: .monospaced)).foregroundColor(p.textMuted) } }.padding(.horizontal, 9).padding(.vertical, 4.5).background(p.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
  }
  @ViewBuilder private func digestRow(_ l: DigestLineItem, _ p: StagePalette) -> some View {
    switch l.role {
    case .timestamp: HStack { Spacer(); Text(l.text).stagePill(fg: p.textMuted, bg: p.inputBg, size: 9.5, design: .monospaced, hPad: 8, vPad: 2); Spacer() }
    case .outgoing: HStack { Spacer(minLength: 36); bubble(l.text, fg: p.textPrimary, bg: p.liveGreen.opacity(p.isDark ? 0.24 : 0.16)) }
    case .incoming: HStack { if let img = l.inlineImage { previewImg(img, maxW: 210, maxH: 110, p) } else { bubble(l.text, fg: p.textPrimary, bg: p.inputBg) }; Spacer(minLength: 36) }
    case .status: HStack(spacing: 6) { Circle().fill(p.accent).frame(width: 5.5, height: 5.5); Text(l.text).font(.system(size: 10.5, weight: .medium, design: .monospaced)).foregroundColor(p.accent).lineLimit(2) }.padding(.horizontal, 9).padding(.vertical, 5).background(p.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    case .header, .body: Text(l.text).font(.system(size: 11.5)).foregroundColor(p.textPrimary).padding(.horizontal, 10).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading).background(p.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
  }
}
private struct FlClashCardBodyView: View {
  @EnvironmentObject var store: MissionStore; @ObservedObject var telemetryState: TelemetryStoreState; let palette: StagePalette
  var body: some View {
    let fc = telemetryState.widgetsTelemetry.flclash, modes = [("rule", "规则模式"), ("global", "全局代理"), ("direct", "直接连接")]
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) { Circle().fill(fc.running ? palette.liveGreen : palette.urgentAmber).frame(width: 7, height: 7); Text(fc.primaryNode).font(.system(size: 12, weight: .semibold)).foregroundColor(palette.textPrimary); Spacer(); if let d = fc.proxyDelayMs { Text("\(d)ms").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundColor(d > 600 ? palette.urgentAmber : palette.liveGreen) } }.padding(9).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
      HStack(spacing: 6) { ForEach(modes, id: \.0) { k, t in StagePillButton(title: t, active: fc.mode.lowercased() == k, palette: palette) { store.selectFlClashMode(k) } } }
      if let grp = fc.groups.first(where: { $0.name == fc.primaryGroup }) ?? fc.groups.first { ForEach(grp.proxies.prefix(10), id: \.self) { px in let sel = (px == grp.selected); Button { store.selectFlClashProxy(groupName: grp.name, proxyName: px) } label: { HStack { Text(px).font(.system(size: 11, weight: sel ? .semibold : .regular)).foregroundColor(sel ? palette.accent : palette.textPrimary).lineLimit(1); Spacer(); if sel { Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundColor(palette.accent) } }.padding(.horizontal, 9).padding(.vertical, 5).background(sel ? palette.accentSoft : palette.inputBg, in: RoundedRectangle(cornerRadius: 8)) }.buttonStyle(.plain) } }
    }
  }
}
enum FinderFileIconCache {
  private static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 256; return c }()
  private static let genericFileIcon: NSImage = {
    let base = NSWorkspace.shared.icon(for: .data)
    return (base.copy() as? NSImage) ?? base
  }()
  private static func cacheKey(for path: String, isDirectory: Bool) -> String {
    let ext = (path as NSString).pathExtension.lowercased()
    if ext == "app" { return "app:\(path)" }
    if isDirectory { return "__dir__" }
    if ext.isEmpty { return "file:\(path)" }
    return "ext:\(ext)"
  }
  static func cachedIcon(for path: String, isDirectory: Bool) -> NSImage? {
    cache.object(forKey: cacheKey(for: path, isDirectory: isDirectory) as NSString)
  }
  static func placeholder(isDirectory: Bool) -> NSImage {
    if isDirectory {
      if let hit = cache.object(forKey: "__dir__") { return hit }
      let img = (NSWorkspace.shared.icon(for: .folder).copy() as? NSImage) ?? NSWorkspace.shared.icon(for: .folder)
      cache.setObject(img, forKey: "__dir__")
      return img
    }
    return genericFileIcon
  }
  static func loadAsync(path: String, isDirectory: Bool) async -> NSImage {
    let key = cacheKey(for: path, isDirectory: isDirectory) as NSString
    if let hit = cache.object(forKey: key) { return hit }
    let resolvedDir: Bool = await Task.detached(priority: .utility) {
      if isDirectory { return true }
      var isDirFlag: ObjCBool = false
      return FileManager.default.fileExists(atPath: path, isDirectory: &isDirFlag) && isDirFlag.boolValue
    }.value
    let resolvedKey = cacheKey(for: path, isDirectory: resolvedDir) as NSString
    if let hit = cache.object(forKey: resolvedKey) { return hit }
    let ext = (path as NSString).pathExtension.lowercased()
    let raw: NSImage = await MainActor.run {
      if ext == "app" { return NSWorkspace.shared.icon(forFile: path) }
      if resolvedDir { return NSWorkspace.shared.icon(for: .folder) }
      if !ext.isEmpty, let ut = UTType(filenameExtension: ext) { return NSWorkspace.shared.icon(for: ut) }
      return NSWorkspace.shared.icon(forFile: path)
    }
    let copy = (raw.copy() as? NSImage) ?? raw
    cache.setObject(copy, forKey: resolvedKey)
    return copy
  }
  @MainActor static func icon(for path: String, isDirectory: Bool) -> NSImage {
    let key = cacheKey(for: path, isDirectory: isDirectory) as NSString
    if let hit = cache.object(forKey: key) { return hit }
    let ext = (path as NSString).pathExtension.lowercased()
    let raw: NSImage
    if ext == "app" { raw = NSWorkspace.shared.icon(forFile: path) }
    else if isDirectory { raw = NSWorkspace.shared.icon(for: .folder) }
    else if !ext.isEmpty, let ut = UTType(filenameExtension: ext) { raw = NSWorkspace.shared.icon(for: ut) }
    else { raw = NSWorkspace.shared.icon(forFile: path) }
    let copy = (raw.copy() as? NSImage) ?? raw
    cache.setObject(copy, forKey: key)
    return copy
  }
}

struct FinderFileIconView: View {
  let path: String; let isDirectory: Bool; var size: CGFloat = 20
  @State private var loaded: (String, NSImage)? = nil
  var body: some View {
    let safeSz = StageViewMath.safeCGFloat(size, min: 8, max: 128, fallback: 20)
    let taskKey = "\(isDirectory ? "d" : "f"):\(path)"
    let img = FinderFileIconCache.cachedIcon(for: path, isDirectory: isDirectory) ?? (loaded?.0 == taskKey ? loaded?.1 : nil) ?? FinderFileIconCache.placeholder(isDirectory: isDirectory)
    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(width: safeSz, height: safeSz)
      .onAppear {
        if loaded?.0 != taskKey, let cached = FinderFileIconCache.cachedIcon(for: path, isDirectory: isDirectory) {
          loaded = (taskKey, cached)
        }
      }
      .task(id: taskKey) {
        if let cached = FinderFileIconCache.cachedIcon(for: path, isDirectory: isDirectory) {
          if loaded?.0 != taskKey { loaded = (taskKey, cached) }
          return
        }
        let fetched = await FinderFileIconCache.loadAsync(path: path, isDirectory: isDirectory)
        if !Task.isCancelled { loaded = (taskKey, fetched) }
      }
  }
}

struct LiveAppQuotaStripView: View {
  @EnvironmentObject var store: MissionStore
  let items: [LiveAppQuotaChipItem]; let layoutMode: QuotaBarLayoutMode; let availableWidth: CGFloat; var height: CGFloat = 34; let palette: StagePalette
  let onSelectEntity, onEditAlias: (String) -> Void; let onRefresh: () -> Void
  private func stripSignature(activeId: String, pinned: Set<String>) -> String {
    var parts: [String] = [layoutMode.rawValue]
    parts.reserveCapacity(items.count + 1)
    for it in items {
      let pct = StageViewMath.clampedPercent(it.primaryWindow.remainingPercent)
      let bal = (it.primaryWindow.label == "余额") ? (it.primaryWindow.display ?? "") : ""
      let secPct = it.secondaryWindow.map { StageViewMath.clampedPercent($0.remainingPercent) } ?? -1
      let spd = it.speed?.compactText ?? ""
      parts.append("\(it.id)|\(it.chipLabel)|\(pct)|\(it.primaryExpired ? 1 : 0)|\(bal)|\(secPct)|\(spd)|\(it.entityId == activeId ? 1 : 0)|\(pinned.contains(it.entityId) ? 1 : 0)")
    }
    return parts.joined(separator: ";")
  }
  var body: some View {
    if items.isEmpty {
      HStack(spacing: 5) {
        Button { store.openCustomQuotasDirectory() } label: { HStack(spacing: 3) { Image(systemName: "plus.circle").font(.system(size: 9.5, weight: .semibold)); Text("接入额度").font(.system(size: 10, weight: .medium)).lineLimit(1) }.foregroundColor(palette.textSecondary) }.buttonStyle(.plain).help("打开 ~/.stage/quotas.d")
        StageIconBtn(icon: "arrow.clockwise", help: "重新读取本机订阅缓存与 quotas.d", palette: palette, size: 17, fill: palette.inputBg, action: onRefresh)
      }.padding(.horizontal, 8).padding(.vertical, 4).stageCapsule(palette: palette, fill: palette.cardElevatedBg.opacity(0.65), border: palette.rimBorder.opacity(0.7), lineWidth: 0.75)
    } else {
      let activeId = store.activeEntityId, pinnedSet = Set(store.ribbonPinnedIds)
      let sig = stripSignature(activeId: activeId, pinned: pinnedSet)
      HorizontalMarqueeView(width: availableWidth, height: height, gap: 24, speed: 28, signature: sig, isSpatialMode: store.viewMode == .spatial, alwaysMarquee: items.count >= 2, pauseOnHover: true) { isPrimary in
        if layoutMode == .twoByTwo { HStack(spacing: 5) { ForEach(Array(stride(from: 0, to: items.count, by: 2)), id: \.self) { i in VStack(alignment: .leading, spacing: 2) { chip(items[i], compact: true, isPrimary: isPrimary, activeId: activeId, pinnedSet: pinnedSet); if i + 1 < items.count { chip(items[i + 1], compact: true, isPrimary: isPrimary, activeId: activeId, pinnedSet: pinnedSet) } } } } }
        else { HStack(spacing: 6) { ForEach(items) { chip($0, compact: false, isPrimary: isPrimary, activeId: activeId, pinnedSet: pinnedSet) } } }
      }
    }
  }
  @ViewBuilder
  private func chip(_ item: LiveAppQuotaChipItem, compact: Bool, isPrimary: Bool, activeId: String, pinnedSet: Set<String>) -> some View {
    let appTint = StageAppColors.color(entityId: item.entityId, name: item.appName, isDark: palette.isDark), qTint = StageAppColors.quotaColor(item.healthLevel, isDark: palette.isDark)
    let isActive = item.entityId == activeId, pct = StageViewMath.clampedPercent(item.primaryWindow.remainingPercent), bal = (item.primaryWindow.label == "余额") ? item.primaryWindow.display : nil, barW: CGFloat = compact ? 18 : 22
    let labelView = HStack(spacing: compact ? 4 : 5) {
      RealAppIconView(appPath: item.appPath, bundleId: item.bundleId, fallbackName: item.appName, size: compact ? 10.5 : 13, cornerRadius: compact ? 2.5 : 3)
      Text(item.chipLabel).font(.system(size: compact ? 9 : 10, weight: .semibold)).foregroundColor(appTint).lineLimit(1)
      if let bal, !bal.isEmpty { Text(bal).font(.system(size: compact ? 8.5 : 10, weight: .bold, design: .monospaced)).monospacedDigit().foregroundColor(palette.liveGreen).lineLimit(1) }
      else {
        ZStack(alignment: .leading) { Capsule().fill(qTint.opacity(0.20)); Capsule().fill(qTint).frame(width: max(compact ? 2 : 2.5, barW * CGFloat(item.primaryExpired ? 0 : Double(pct) / 100))) }.frame(width: barW, height: compact ? 3.5 : 4)
        Text(item.primaryExpired ? "已重置" : "\(QuotaFormat.shortLabel(item.primaryWindow.label)) \(pct)%").font(.system(size: compact ? 8.5 : 10, weight: .bold, design: .monospaced)).monospacedDigit().foregroundColor(qTint).lineLimit(1)
      }
      if !compact, let sec = item.secondaryWindow { Text("\(QuotaFormat.shortLabel(sec.label)) \(StageViewMath.clampedPercent(sec.remainingPercent))%").font(.system(size: 9, weight: .semibold, design: .monospaced)).monospacedDigit().foregroundColor(StageAppColors.quotaColor(QuotaHealthLevel.from(remainingPercent: sec.remainingPercent, isExpired: sec.isExpired(updatedAt: item.updatedAt)), isDark: palette.isDark)).lineLimit(1) }
      if let spd = item.speed { HStack(spacing: 1) { Image(systemName: "bolt.fill").font(.system(size: compact ? 6.5 : 7.5, weight: .bold)); Text(spd.compactText).font(.system(size: compact ? 8 : 9, weight: .semibold, design: .monospaced)).monospacedDigit() }.foregroundColor(StageAppColors.speedColor(TokenSpeedLevel.from(tokensPerSecond: spd.tokensPerSecond), isLive: spd.isLive(), isDark: palette.isDark)).lineLimit(1) }
    }.padding(.horizontal, compact ? 6 : 8).frame(height: compact ? 16.5 : 25).background(Capsule().fill(appTint.opacity(isActive ? (palette.isDark ? 0.22 : 0.15) : (palette.isDark ? 0.13 : 0.09)))).overlay(Capsule().strokeBorder(appTint.opacity(isActive ? 0.88 : 0.56), lineWidth: isActive ? 1.1 : 0.75))
    if isPrimary {
      let isPinned = pinnedSet.contains(item.entityId)
      Button { onSelectEntity(item.entityId) } label: { labelView }
        .buttonStyle(.plain).help("\(item.appName)（\(item.source)）· 点击聚焦").contextMenu {
          if item.entityId.hasPrefix("quota-standalone:") { Button("打开 quotas.d 额度目录") { store.openCustomQuotasDirectory() }; Button("立即刷新本地额度", action: onRefresh) }
          else { Button("置顶到第 1 位") { store.pinRibbonEntityToFront(item.entityId) }; Button(isPinned ? "取消固定" : "固定并常驻左侧") { store.togglePinRibbonEntity(item.entityId) }; Divider(); Button("标注窗口名…") { onEditAlias(item.entityId) }; Button("立即刷新本机直读额度", action: onRefresh) }
        }
    } else {
      labelView
    }
  }
}

private struct QuitConfirmTarget: Identifiable {
  let id: String
  let entity: StageEntity
  let sameProcessWindowCount: Int
}

struct RibbonBottomScrollBarView: View {
  @EnvironmentObject var store: MissionStore
  @State private var dockPopoverOpen = false; @State private var aliasTarget: StageEntity? = nil; @State private var aliasDraft = ""
  @State private var pendingQuitTarget: QuitConfirmTarget? = nil
  @State private var dockPopoverToken = UUID(); @State private var aliasPopoverToken = UUID(); @State private var quitPopoverToken = UUID(); @State private var contextMenuToken = UUID()
  /// Single-pass windowed ribbon resolution (`BUG-126`): delegates to MissionStore's canonical cached snapshot (including slotReservations).
  private func resolveRibbonState() -> (vp: RibbonStrip.Viewport, ordered: [StageEntity]) {
    let snap = store.ribbonDisplaySnapshot()
    return (snap.viewport, snap.ordered)
  }
  var body: some View {
    let p = StagePalette(theme: store.theme), ribbon = resolveRibbonState(), vp = ribbon.vp, ordered = ribbon.ordered
    let total = ordered.count, isSpatial = store.viewMode == .spatial, isReduced = !isSpatial && store.ribbonEffectiveColumns < min(store.ribbonMaxColumns, total)
    GeometryReader { geo in
      let safeGeoW = StageViewMath.safeCGFloat(geo.size.width, min: 0, max: 32_768, fallback: 0)
      let safeGeoH = StageViewMath.safeCGFloat(geo.size.height, min: 1, max: 512, fallback: StageLayout.ribbonScrollBarHeight)
      let rail = StageViewMath.bottomRailPartition(totalWidth: Double(safeGeoW), dockEnabled: store.dockLauncherEnabled, maxInlineDockApps: store.dockLauncherInlineCount, hasScrollRange: vp.maxOffset > 0, hasReturnFront: vp.offset > 0)
      HStack(spacing: CGFloat(rail.itemSpacing)) {
        if store.dockLauncherEnabled {
          let needDockSets = dockPopoverOpen || rail.maxInlineDockCount > 0
          let runningBids = needDockSets ? Set(ordered.map { $0.bundleId.lowercased() }.filter { !$0.isEmpty }) : Set<String>()
          let runningPaths = needDockSets ? Set(ordered.compactMap(\.appPath).filter { !$0.isEmpty }) : Set<String>()
          let activeBids = needDockSets ? store.runningAppBundleIds : Set<String>()
          let inlineApps = rail.maxInlineDockCount > 0 ? Array(store.dockLauncherApps.filter { !((!$0.bundleId.isEmpty && runningBids.contains($0.bundleId.lowercased())) || runningPaths.contains($0.appPath)) }.prefix(rail.maxInlineDockCount)) : []
          HStack(spacing: 4) {
            RailHoverButton(palette: p, active: dockPopoverOpen, action: { store.refreshSystemDockStatus(); if store.dockLauncherApps.isEmpty { store.importAppsFromSystemDock(showFeedback: false) }; dockPopoverOpen.toggle() }) {
              Image(systemName: "dock.rectangle").font(.system(size: 13.5, weight: .semibold)).foregroundColor(dockPopoverOpen ? p.accent : p.textSecondary)
            }.help("程序坞常用 App（\(store.dockLauncherApps.count)）· 右键打开应用程序或同步").contextMenu {
              Button("打开系统应用程序（Apps）") { store.openMacApplicationsLauncher() }; Button("在访达中打开 /Applications") { store.openApplicationsFolderInFinder() }; Divider()
              Button("从系统程序坞重新同步") { store.importAppsFromSystemDock(showFeedback: true) }; Button("打开系统「桌面与程序坞」设置…") { store.openSystemDockSettings() }; Divider(); Button("隐藏底栏程序坞启动区") { store.setDockLauncherEnabled(false) }
            }.popover(isPresented: $dockPopoverOpen, arrowEdge: .top) { dockPopover(p, activeBids: activeBids, runningPaths: runningPaths) }
            ForEach(inlineApps) { item in InlineDockAppButton(item: item, isRunningNoWin: !item.bundleId.isEmpty && activeBids.contains(item.bundleId.lowercased()), palette: p, onLaunch: { store.launchOrFocusDockApp(item) }, onRemove: { store.removeDockLauncherApp(id: item.id) }, onSync: { store.importAppsFromSystemDock(showFeedback: true) }) }
          }
        }
        unifiedModeSwitcher(p: p, isSpatial: isSpatial, isReduced: isReduced)
        Rectangle().fill(p.rimBorder.opacity(0.6)).frame(width: 0.75, height: 22)
        ribbonAppTrack(ordered: ordered, vp: vp, isSpatial: isSpatial, p: p)
        if rail.showScrollNav {
          HStack(spacing: 4) { RailArrowButton(systemName: "chevron.left", enabled: vp.canScrollLeft, palette: p, help: "向左滚动未固定栏（⌃⌥←）") { store.scrollRibbon(delta: -1) }; RailArrowButton(systemName: "chevron.right", enabled: vp.canScrollRight, palette: p, help: "向右滚动未固定栏（⌃⌥→）") { store.scrollRibbon(delta: 1) } }
          RibbonSliderCluster(vp: vp, total: vp.orderedIds.count, currentOffset: store.ribbonOffset, palette: p, showSliderTrack: rail.showSliderTrack, sliderWidth: CGFloat(rail.sliderWidth), showReturnFrontButton: rail.showReturnFrontButton, spacing: 6, onSetOffset: { store.setRibbonOffset($0, focusEdge: $1) }, onReturnFront: { store.scrollRibbonToFront() })
        } else if rail.showReturnFrontButton && vp.offset > 0 {
          Button { store.scrollRibbonToFront() } label: { Image(systemName: "arrow.uturn.left").font(.system(size: 10.5, weight: .semibold)).foregroundColor(p.accent).frame(width: 26, height: 26).background(p.accentSoft, in: Circle()) }.buttonStyle(.plain).help("一键回到前排（⌃⌥↑）")
        }
      }.padding(.horizontal, CGFloat(rail.padX)).frame(width: safeGeoW, height: safeGeoH, alignment: .leading).clipped()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background { if store.stageBarsDynamicBackground { StageBarDynamicBackdropView(theme: store.theme, edge: .bottom) } else { Rectangle().fill(.ultraThinMaterial).overlay(Rectangle().fill(p.panelBg)) } }
    .overlay(alignment: .top) { Rectangle().fill(p.rimBorder).frame(height: 0.75) }
    .onChange(of: dockPopoverOpen) { _, open in
      if open { store.registerTransientPopover(dockPopoverToken) } else { store.unregisterTransientPopover(dockPopoverToken) }
    }
    .onChange(of: aliasTarget?.id) { _, id in
      if id != nil { store.registerTransientPopover(aliasPopoverToken) } else { store.unregisterTransientPopover(aliasPopoverToken) }
    }
    .onChange(of: pendingQuitTarget?.id) { _, id in
      if id != nil { store.registerTransientPopover(quitPopoverToken) } else { store.unregisterTransientPopover(quitPopoverToken) }
    }
    .onChange(of: store.entities) { _, ents in
      if let t = aliasTarget, !ents.contains(where: { $0.id == t.id }) { aliasTarget = nil }
      if let q = pendingQuitTarget, !ents.contains(where: { $0.id == q.entity.id }) { pendingQuitTarget = nil }
    }
    .onDisappear {
      dockPopoverOpen = false; aliasTarget = nil; pendingQuitTarget = nil
      store.unregisterTransientPopover(dockPopoverToken)
      store.unregisterTransientPopover(aliasPopoverToken)
      store.unregisterTransientPopover(quitPopoverToken)
      store.unregisterTransientPopover(contextMenuToken)
    }
    .popover(item: $aliasTarget, arrowEdge: .top) { t in StageAliasPopover(name: t.name, draft: $aliasDraft, onCancel: { aliasTarget = nil }) { store.setWindowAlias(t.id, alias: aliasDraft); aliasTarget = nil }.preferredColorScheme(store.theme == .dusk ? .dark : .light) }
    .popover(item: $pendingQuitTarget, arrowEdge: .top) { req in quitConfirmPopover(req, palette: p) }
  }
  private func ribbonAppTrack(ordered: [StageEntity], vp: RibbonStrip.Viewport, isSpatial: Bool, p: StagePalette) -> some View {
    RibbonAppTrackView(
      ordered: ordered, vp: vp, activeId: store.activeEntityId, pinnedSet: Set(store.ribbonPinnedIds), isSpatial: isSpatial, palette: p,
      detachedSet: isSpatial ? [] : Set(ordered.filter { store.isStageWindowDetached($0) }.map(\.id)),
      onDetach: { window, point in
        guard store.latestWindow(for: window) != nil, !store.isStageWindowDetached(window) else { return }
        store.detachStageWindow(window.id, at: point)
      },
      capabilityBadge: { store.capabilityBadge(for: $0) },
      sameProcessWindowCount: { store.sameProcessWindowCount(for: $0) },
      onReorder: { store.reorderRibbonEntity(id: $0, toIndex: $1) },
      onFocus: { id in
        if isSpatial {
          if ordered.first(where: { $0.id == id })?.windowCount ?? 0 > 0 { store.openSpatialPeek(id) } else { store.selectEntity(id) }
        } else {
          store.focusRibbonEntity(id)
        }
      },
      onDoubleTap: { id in
        if isSpatial { store.enterStageAndFocus(id, columns: store.ribbonMaxColumns) } else { store.togglePinToFrontRibbonEntity(id) }
      },
      onTogglePin: { store.togglePinRibbonEntity($0) },
      onPinToFront: { store.pinRibbonEntityToFront($0) },
      onReturnWindow: { _ = store.returnSingleBorrowedWindow($0) },
      onResetCapability: { store.resetWindowCapabilities(for: $0) },
      onCloseWindow: { store.closeEntityWindow($0) },
      onEditAlias: { ent in aliasDraft = store.windowAliases[ent.id] ?? ent.windowBadge ?? ""; aliasTarget = ent },
      onRequestQuitApp: { target, winCount in pendingQuitTarget = QuitConfirmTarget(id: target.id, entity: target, sameProcessWindowCount: max(1, winCount)) },
      onContextMenuOpenChanged: { open in
        if open { store.registerTransientPopover(contextMenuToken) } else { store.unregisterTransientPopover(contextMenuToken) }
      }
    )
  }
  private func quitConfirmPopover(_ req: QuitConfirmTarget, palette p: StagePalette) -> some View {
    let ent = req.entity
    let winLabel = ent.windowBadge ?? (ent.windowTitle.isEmpty ? ent.name : ent.windowTitle)
    let isMulti = req.sameProcessWindowCount > 1
    return VStack(alignment: .leading, spacing: 11) {
      HStack(spacing: 9) {
        RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: 28, cornerRadius: 7)
        VStack(alignment: .leading, spacing: 2) {
          Text(isMulti ? "确认退出「\(ent.name)」全部 \(req.sameProcessWindowCount) 个窗口？" : "确认退出「\(ent.name)」？")
            .font(.system(size: 13, weight: .semibold)).foregroundColor(p.textPrimary)
          Text("当前右键目标：\(winLabel) · PID \(ent.pid)").font(.system(size: 10.5, design: .monospaced)).foregroundColor(p.textSecondary).lineLimit(1).truncationMode(.middle)
        }
      }
      Text(isMulti
        ? "退出整个 App 将关闭该进程下的全部 \(req.sameProcessWindowCount) 个窗口（包括其他标签/工作窗口）。如只需关闭当前窗口，请点「仅关闭此窗口」。"
        : "将向该应用发送退出请求，未保存的内容可能会丢失。")
        .font(.system(size: 11)).foregroundColor(p.textSecondary).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 8) {
        Button("取消") { pendingQuitTarget = nil }.keyboardShortcut(.cancelAction)
        Spacer()
        if ent.windowCount > 0 {
          Button("仅关闭此窗口") {
            pendingQuitTarget = nil
            store.closeEntityWindow(ent)
          }
        }
        Button(role: .destructive) {
          pendingQuitTarget = nil
          store.quitEntityApp(ent)
        } label: {
          Text(isMulti ? "退出全部 \(req.sameProcessWindowCount) 窗" : "确认退出")
        }.buttonStyle(.borderedProminent).tint(p.dangerRed)
      }.controlSize(.small)
    }.padding(14).frame(width: 348).stageGlass(palette: p, radius: 18, elevated: true).preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
  private func unifiedModeSwitcher(p: StagePalette, isSpatial: Bool, isReduced: Bool) -> some View {
    HStack(spacing: 2) {
      Button { store.selectUnifiedMode(.spatial) } label: { Image(systemName: "square.grid.2x2").font(.system(size: 11.5, weight: isSpatial ? .semibold : .medium)).foregroundColor(isSpatial ? p.onAccent : p.textSecondary).frame(width: 28, height: 26).background(Capsule().fill(isSpatial ? p.accent : .clear)) }.buttonStyle(.plain).help("空间视图（⌃⌥1）")
      ForEach([1, 2, 3], id: \.self) { cols in
        let active = !isSpatial && store.ribbonMaxColumns == cols
        Button((active && isReduced) ? "\(cols)→\(store.ribbonEffectiveColumns)" : "\(cols)") { store.setRibbonMaxColumns(cols) }
          .font(.system(size: 11.5, weight: active ? .semibold : .medium)).monospacedDigit().foregroundColor(active ? p.onAccent : p.textSecondary)
          .frame(minWidth: 26, maxWidth: (active && isReduced) ? 38 : 26, minHeight: 26, maxHeight: 26).background(Capsule().fill(active ? p.accent : .clear)).buttonStyle(.plain)
          .help((active && isReduced) ? "当前显示 \(store.ribbonEffectiveColumns) 栏" : (cols == 1 ? "舞台 1 栏聚焦（⌃⌥2）" : "舞台 \(cols) 栏并排（⌃⌥\(cols + 1)）"))
      }
    }.padding(2.5).stageCapsule(palette: p, fill: p.inputBg.opacity(0.90), material: true, border: p.rimBorder, lineWidth: 0.75).animation(StageMotion.quick, value: store.unifiedWorkspaceMode).fixedSize()
  }
  private func dockPopover(_ p: StagePalette, activeBids: Set<String>, runningPaths: Set<String>) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text("程序坞（\(store.dockLauncherApps.count)）").font(.system(size: 13, weight: .semibold)).foregroundColor(p.textPrimary); Spacer()
        StagePillButton(title: "应用程序", icon: "square.grid.3x3", active: false, palette: p) { dockPopoverOpen = false; store.openMacApplicationsLauncher() }
        StagePillButton(title: "同步", icon: "arrow.clockwise", active: false, palette: p) { store.importAppsFromSystemDock(showFeedback: true) }
      }
      if !store.systemDockAutoHidden { HStack(spacing: 8) { Circle().fill(p.urgentAmber).frame(width: 6, height: 6); Text("开启系统「自动隐藏程序坞」可释放底部空间").font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(1); Spacer(minLength: 4); StagePillButton(title: "去设置", active: false, palette: p) { dockPopoverOpen = false; store.openSystemDockSettings() } }.padding(.horizontal, 9).padding(.vertical, 6).background(p.urgentAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous)) }
      if store.dockLauncherApps.isEmpty { VStack(spacing: 6) { Text("暂未读取到系统程序坞应用").font(.system(size: 11.5)).foregroundColor(p.textMuted); Button("立即导入") { store.importAppsFromSystemDock(showFeedback: true) }.buttonStyle(.bordered).controlSize(.small) }.frame(maxWidth: .infinity).padding(.vertical, 18) }
      else {
        ScrollView { LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 8) { ForEach(store.dockLauncherApps) { item in
          let running = (!item.bundleId.isEmpty && activeBids.contains(item.bundleId.lowercased())) || runningPaths.contains(item.appPath)
          Button { dockPopoverOpen = false; store.launchOrFocusDockApp(item) } label: { VStack(spacing: 4) { RealAppIconView(appPath: item.appPath, bundleId: item.bundleId.isEmpty ? nil : item.bundleId, fallbackName: item.name, size: 32, cornerRadius: 7.5); Text(item.name).font(.system(size: 10, weight: .medium)).foregroundColor(p.textPrimary).lineLimit(1); Circle().fill(running ? p.liveGreen : .clear).frame(width: 4.5, height: 4.5) }.padding(.vertical, 5).padding(.horizontal, 4).frame(maxWidth: .infinity).background(p.inputBg.opacity(0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous)) }
            .buttonStyle(.plain).contextMenu { Button("打开「\(item.name)」") { dockPopoverOpen = false; store.launchOrFocusDockApp(item) }; Button("从常用列表移除") { store.removeDockLauncherApp(id: item.id) } }
        } } }.frame(maxHeight: 280)
      }
    }.padding(12).frame(width: 396).stageGlass(palette: p, radius: 22, elevated: true).preferredColorScheme(store.theme == .dusk ? .dark : .light)
  }
}

private struct RailHoverButton<Content: View>: View {
  let palette: StagePalette; let active: Bool; let action: () -> Void; @ViewBuilder let content: () -> Content; @State private var hovered = false
  var body: some View { Button(action: action) { content().frame(width: 28, height: 28).background((active || hovered) ? palette.cardElevatedBg : palette.inputBg.opacity(0.75), in: RoundedRectangle(cornerRadius: 9, style: .continuous)).overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(active ? palette.accent.opacity(0.82) : palette.rimBorder.opacity(hovered ? 0.95 : 0.65), lineWidth: active ? 1 : 0.75)).scaleEffect(hovered ? 1.05 : 1).animation(.easeOut(duration: 0.14), value: hovered) }.buttonStyle(.plain).fixedSize().onHover { hovered = $0 } }
}
private struct InlineDockAppButton: View {
  let item: SystemDockAppItem; let isRunningNoWin: Bool; let palette: StagePalette; let onLaunch, onRemove, onSync: () -> Void; @State private var hovered = false
  var body: some View { Button(action: onLaunch) { ZStack(alignment: .bottom) { RealAppIconView(appPath: item.appPath, bundleId: item.bundleId.isEmpty ? nil : item.bundleId, fallbackName: item.name, size: 20, cornerRadius: 5).frame(width: 24, height: 24).background(hovered ? palette.cardElevatedBg : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous)).scaleEffect(hovered ? 1.12 : 1).animation(.easeOut(duration: 0.12), value: hovered); if isRunningNoWin { Circle().fill(palette.liveGreen).frame(width: 3.5, height: 3.5).offset(y: 1.5) } } }.buttonStyle(.plain).fixedSize().onHover { hovered = $0 }.help("启动 \(item.name)").contextMenu { Button("打开「\(item.name)」", action: onLaunch); Button("从底栏移除", action: onRemove); Divider(); Button("从系统程序坞重新同步", action: onSync) } }
}
private struct RailArrowButton: View {
  let systemName: String; let enabled: Bool; let palette: StagePalette; let help: String; let action: () -> Void; @State private var hovered = false
  var body: some View { Button(action: action) { Image(systemName: systemName).font(.system(size: 10, weight: .semibold)).foregroundColor(enabled ? palette.textPrimary : palette.textMuted.opacity(0.38)).frame(width: 20, height: 26).background(Circle().fill(hovered && enabled ? palette.cardElevatedBg : .clear)) }.buttonStyle(.plain).disabled(!enabled).onHover { hovered = $0 }.help(help) }
}

private struct RibbonAppTrackView: View {
  let ordered: [StageEntity]; let vp: RibbonStrip.Viewport; let activeId: String; let pinnedSet: Set<String>; let isSpatial: Bool; let palette: StagePalette
  let detachedSet: Set<String>; let onDetach: (StageEntity, CGPoint) -> Void
  let capabilityBadge: (StageEntity) -> String?; let sameProcessWindowCount: (StageEntity) -> Int
  let onReorder: (String, Int) -> Void; let onFocus, onDoubleTap, onTogglePin, onPinToFront, onReturnWindow: (String) -> Void
  let onResetCapability, onCloseWindow, onEditAlias: (StageEntity) -> Void
  let onRequestQuitApp: (StageEntity, Int) -> Void
  let onContextMenuOpenChanged: (Bool) -> Void
  @State private var optimisticActiveId: String? = nil; @State private var optimisticClearTask: Task<Void, Never>? = nil
  var body: some View {
    let total = ordered.count, visibleSet = Set(vp.visibleIds), frozenSet = Set(vp.frozenIds), effActive = optimisticActiveId ?? activeId
    let idToIndex = Dictionary(ordered.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    GeometryReader { geo in
      let trackW = StageViewMath.safeCGFloat(geo.size.width, min: 1, max: 32_768, fallback: 1), segW = trackW / CGFloat(max(1, total))
      ZStack(alignment: .leading) {
        Capsule().fill(palette.inputBg.opacity(palette.isDark ? 0.72 : 0.82)).overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.60), lineWidth: 0.75)).frame(height: 36)
        if total == 0 { Text("暂无可展示窗口").font(.system(size: 11.5)).foregroundColor(palette.textMuted).frame(maxWidth: .infinity, maxHeight: 36) }
        else {
          RibbonTrackInteractionLayer(
            ordered: ordered, idToIndex: idToIndex, visibleSet: visibleSet, pinnedSet: pinnedSet, activeId: effActive, isSpatial: isSpatial, trackW: trackW, segW: segW, palette: palette,
            detachedSet: detachedSet, onDetach: onDetach, capabilityBadge: capabilityBadge, sameProcessWindowCount: sameProcessWindowCount, onReorder: onReorder,
            onFocus: { tapped in optimisticActiveId = tapped; optimisticClearTask?.cancel(); optimisticClearTask = Task { @MainActor in try? await Task.sleep(nanoseconds: 450_000_000); if !Task.isCancelled { optimisticActiveId = nil } }; onFocus(tapped) },
            onDoubleTap: onDoubleTap, onTogglePin: onTogglePin, onPinToFront: onPinToFront, onReturnWindow: onReturnWindow,
            onResetCapability: onResetCapability, onCloseWindow: onCloseWindow, onEditAlias: onEditAlias, onRequestQuitApp: onRequestQuitApp,
            onContextMenuOpenChanged: onContextMenuOpenChanged
          ) { draggingId in
            RibbonTrackPillsRow(ordered: ordered, idToIndex: idToIndex, visibleSet: visibleSet, pinnedSet: pinnedSet, frozenSet: frozenSet, detachedSet: detachedSet, frozenCount: vp.frozenCount, activeId: effActive, draggingId: draggingId, segW: segW, palette: palette)
          }
        }
      }.frame(height: 36)
    }.frame(height: 36)
      .onChange(of: activeId) { _, _ in optimisticActiveId = nil; optimisticClearTask?.cancel(); optimisticClearTask = nil }
      .onDisappear { optimisticClearTask?.cancel(); optimisticClearTask = nil }
  }
}

private struct RibbonTrackPillsRow: View {
  let ordered: [StageEntity]; let idToIndex: [String: Int]; let visibleSet, pinnedSet, frozenSet, detachedSet: Set<String>
  let frozenCount: Int; let activeId: String; let draggingId: String?; let segW: CGFloat; let palette: StagePalette
  var body: some View {
    let total = ordered.count, pinTint = palette.ribbonPinTint, selectTint = palette.ribbonSelectTint, activeIdx = idToIndex[activeId], activeIsPinned = !activeId.isEmpty && pinnedSet.contains(activeId), activeTint = activeIsPinned ? pinTint : selectTint
    ZStack(alignment: .leading) {
      // BUG-100: Liquid spring-gliding glass focus capsule along the bottom rail track.
      if let activeIdx, segW > 4 {
        let topA: Double = activeIsPinned ? (palette.isDark ? 0.34 : 0.22) : (palette.isDark ? 0.26 : 0.18), botA: Double = activeIsPinned ? (palette.isDark ? 0.14 : 0.08) : (palette.isDark ? 0.10 : 0.06)
        Capsule().fill(LinearGradient(colors: [activeTint.opacity(topA), activeTint.opacity(botA)], startPoint: .top, endPoint: .bottom))
          .overlay(Capsule().strokeBorder(LinearGradient(colors: [palette.rimHighlight, activeTint.opacity(palette.isDark ? 0.42 : 0.30)], startPoint: .top, endPoint: .bottom), lineWidth: 0.9))
          .padding(.vertical, 2.5).padding(.horizontal, 2).frame(width: segW, height: 36).shadow(color: activeTint.opacity(palette.isDark ? 0.24 : 0.15), radius: 6, y: 1)
          .opacity(draggingId == activeId ? 0.25 : 1).offset(x: CGFloat(activeIdx) * segW)
          .animation(.spring(response: 0.32, dampingFraction: 0.82), value: activeIdx).animation(.easeOut(duration: 0.20), value: activeIsPinned)
      }
      HStack(spacing: 0) { ForEach(Array(ordered.enumerated()), id: \.element.id) { idx, ent in
        let inVp = visibleSet.contains(ent.id), isPrimary = ent.id == activeId, isPinned = pinnedSet.contains(ent.id), isFrozen = frozenSet.contains(ent.id), nextVis = (idx + 1 < total) && visibleSet.contains(ordered[idx + 1].id)
        HStack(spacing: 5.5) {
          if isPinned && segW >= 54 { Image(systemName: isFrozen ? "pin.fill" : "pin").font(.system(size: 8.5, weight: .bold)).foregroundColor(isFrozen ? pinTint : pinTint.opacity(0.75)).rotationEffect(.degrees(-25)) }
          RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: 20, cornerRadius: 5).overlay(alignment: .topTrailing) { if isPinned && segW < 54 { Circle().fill(pinTint).frame(width: 5.5, height: 5.5).offset(x: 1.5, y: -1.5) } }.shadow(color: Color.black.opacity(0.18), radius: 1.5, y: 0.5).scaleEffect(isPrimary ? 1.04 : 1).animation(StageMotion.quick, value: isPrimary)
            .overlay(alignment: .bottomTrailing) {
              if detachedSet.contains(ent.id) {
                Image(systemName: "arrow.up.right.circle.fill").font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(palette.textSecondary, palette.panelBg).offset(x: 2, y: 2)
              }
            }
          if segW >= 60 { Text(ent.windowBadge ?? ent.name).font(.system(size: 12, weight: (isPrimary || isPinned) ? .semibold : (inVp ? .medium : .regular))).foregroundColor(palette.textPrimary.opacity(isPrimary ? 1 : (isPinned ? 0.96 : (inVp ? 0.90 : 0.78)))).lineLimit(1) }
          if isPrimary && segW >= 82 { Circle().fill(isPinned ? pinTint : selectTint).frame(width: 5, height: 5).transition(.scale.combined(with: .opacity)) }
        }.padding(.horizontal, 7).frame(width: segW, height: 36).background { pillBg(isPinned: isPinned, isPrimary: isPrimary, isFrozen: isFrozen, inVp: inVp) }.opacity(draggingId == ent.id ? 0.25 : 1)
          .overlay(alignment: .leading) { if idx == frozenCount && frozenCount > 0 { RoundedRectangle(cornerRadius: 1).fill(pinTint.opacity(0.65)).frame(width: 1.5, height: 18) } }
          .overlay(alignment: .trailing) { if idx < total - 1 && (idx + 1) != frozenCount && !inVp && !nextVis { Rectangle().fill(palette.rimBorder.opacity(0.28)).frame(width: 0.5, height: 14) } }
      } }.frame(height: 36)
    }.frame(height: 36).allowsHitTesting(false)
  }
  @ViewBuilder private func pillBg(isPinned: Bool, isPrimary: Bool, isFrozen: Bool, inVp: Bool) -> some View {
    if isPrimary { if isPinned { PinShimmerBorderView(tint: palette.ribbonPinTint, lineWidth: 1.35, cornerRadius: nil, isPrimary: true, isDark: palette.isDark, animated: true).padding(.vertical, 2.5).padding(.horizontal, 2).allowsHitTesting(false) } }
    else if isPinned || inVp {
      let tint = isPinned ? palette.ribbonPinTint : palette.ribbonSelectTint, fillA = isPinned ? (palette.isDark ? (isFrozen ? 0.18 : 0.12) : (isFrozen ? 0.13 : 0.08)) : (palette.isDark ? 0.10 : 0.07)
      Capsule().fill(tint.opacity(fillA)).overlay(Capsule().strokeBorder(isPinned ? tint.opacity(isFrozen ? 0.28 : 0.38) : palette.rimBorder.opacity(0.32), lineWidth: 0.7))
        .overlay { if isPinned && isFrozen { PinShimmerBorderView(tint: tint, lineWidth: 1.2, cornerRadius: nil, isPrimary: false, isDark: palette.isDark, animated: false).allowsHitTesting(false) } }.padding(.vertical, 2.5).padding(.horizontal, 2)
    }
  }
}

/// Captures right-click / Control+click directly at exact hit coordinates and snapshots the target StageEntity
/// into a native NSMenu, eliminating hover-loss fallback to activeId/ordered.first on non-activating NSPanels.
private struct RibbonRightClickMenuOverlay: NSViewRepresentable {
  let ordered: [StageEntity]
  let pinnedSet: Set<String>
  let sameProcessWindowCount: (StageEntity) -> Int
  let onPinToFront: (String) -> Void
  let onTogglePin: (String) -> Void
  let onEditAlias: (StageEntity) -> Void
  let onResetCapability: (StageEntity) -> Void
  let onReturnWindow: (String) -> Void
  let onCloseWindow: (StageEntity) -> Void
  let onRequestQuitApp: (StageEntity, Int) -> Void
  let onMenuOpenChanged: (Bool) -> Void

  func makeNSView(context: Context) -> RibbonRightClickMenuNSView {
    let v = RibbonRightClickMenuNSView()
    updateNSView(v, context: context)
    return v
  }
  func updateNSView(_ v: RibbonRightClickMenuNSView, context: Context) {
    v.ordered = ordered
    v.pinnedSet = pinnedSet
    v.sameProcessWindowCount = sameProcessWindowCount
    v.onPinToFront = onPinToFront
    v.onTogglePin = onTogglePin
    v.onEditAlias = onEditAlias
    v.onResetCapability = onResetCapability
    v.onReturnWindow = onReturnWindow
    v.onCloseWindow = onCloseWindow
    v.onRequestQuitApp = onRequestQuitApp
    v.onMenuOpenChanged = onMenuOpenChanged
  }
}

private final class RibbonRightClickMenuNSView: NSView {
  private final class ActionBox: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func invoke(_ sender: Any?) { run() }
  }
  var ordered: [StageEntity] = []
  var pinnedSet: Set<String> = []
  var sameProcessWindowCount: (StageEntity) -> Int = { max(1, $0.windowCount) }
  var onPinToFront: (String) -> Void = { _ in }
  var onTogglePin: (String) -> Void = { _ in }
  var onEditAlias: (StageEntity) -> Void = { _ in }
  var onResetCapability: (StageEntity) -> Void = { _ in }
  var onReturnWindow: (String) -> Void = { _ in }
  var onCloseWindow: (StageEntity) -> Void = { _ in }
  var onRequestQuitApp: (StageEntity, Int) -> Void = { _, _ in }
  var onMenuOpenChanged: (Bool) -> Void = { _ in }
  private var retainedActions: [ActionBox] = []
  private var menuGeneration: UInt64 = 0

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor
  }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  override var isOpaque: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard bounds.contains(local), let ev = NSApp?.currentEvent else { return nil }
    let isContextClick = ev.type == .rightMouseDown || ev.type == .rightMouseUp || (ev.type == .leftMouseDown && ev.modifierFlags.contains(.control))
    return isContextClick ? self : nil
  }
  override func mouseDown(with event: NSEvent) {
    if event.modifierFlags.contains(.control) {
      presentMenu(for: event)
    } else {
      super.mouseDown(with: event)
    }
  }
  override func rightMouseDown(with event: NSEvent) {
    presentMenu(for: event)
  }
  override func menu(for event: NSEvent) -> NSMenu? { nil }

  private func presentMenu(for event: NSEvent) {
    let pt = convert(event.locationInWindow, from: nil)
    guard bounds.width.isFinite, bounds.width > 0 else { return }
    guard let target = StageViewMath.resolveContextTarget(x: Double(pt.x), width: Double(bounds.width), ordered: ordered) else { return }
    let isPinned = pinnedSet.contains(target.id)
    let winCount = max(1, sameProcessWindowCount(target))

    let menu = NSMenu(title: target.name)
    menu.autoenablesItems = false
    retainedActions.removeAll(keepingCapacity: true)

    func addItem(_ title: String, symbol: String? = nil, enabled: Bool = true, action: (() -> Void)? = nil) {
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      item.isEnabled = enabled
      if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) { item.image = img }
      if let action {
        let box = ActionBox(action)
        retainedActions.append(box)
        item.target = box
        item.action = #selector(ActionBox.invoke(_:))
      }
      menu.addItem(item)
    }

    var header = target.name
    if let badge = target.windowBadge?.trimmingCharacters(in: .whitespacesAndNewlines), !badge.isEmpty, badge != target.name {
      header += " · \(badge)"
    } else if !target.windowTitle.isEmpty, target.windowTitle != target.name {
      header += " · \(String(target.windowTitle.prefix(24)))"
    }
    if winCount > 1 { header += "（共 \(winCount) 窗）" }
    addItem(header, enabled: false)
    menu.addItem(.separator())

    addItem("置顶到第 1 位", symbol: "arrow.up.to.line") { [onPinToFront] in onPinToFront(target.id) }
    addItem(isPinned ? "取消置顶" : "固定常驻左侧", symbol: isPinned ? "pin.slash" : "pin") { [onTogglePin] in onTogglePin(target.id) }
    addItem("设置别名…", symbol: "tag") { [onEditAlias] in onEditAlias(target) }
    menu.addItem(.separator())
    addItem("重置自适应尺寸", symbol: "arrow.counterclockwise") { [onResetCapability] in onResetCapability(target) }
    addItem("归还此窗口", symbol: "arrow.uturn.backward") { [onReturnWindow] in onReturnWindow(target.id) }
    menu.addItem(.separator())
    addItem("关闭此窗口", symbol: "xmark.square", enabled: target.windowCount > 0) { [onCloseWindow] in onCloseWindow(target) }
    let quitTitle = winCount > 1 ? "退出「\(target.name)」全部 \(winCount) 个窗口…" : "退出「\(target.name)」…"
    addItem(quitTitle, symbol: "power") { [onRequestQuitApp] in onRequestQuitApp(target, winCount) }

    menuGeneration &+= 1
    let gen = menuGeneration
    onMenuOpenChanged(true)
    NSMenu.popUpContextMenu(menu, with: event, for: self)
    onMenuOpenChanged(false)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
      guard let self, self.menuGeneration == gen else { return }
      self.retainedActions.removeAll(keepingCapacity: false)
    }
  }
}

private struct RibbonTrackInteractionLayer<Pills: View>: View {
  let ordered: [StageEntity]; let idToIndex: [String: Int]; let visibleSet, pinnedSet: Set<String>; let activeId: String; let isSpatial: Bool; let trackW, segW: CGFloat; let palette: StagePalette
  let detachedSet: Set<String>; let onDetach: (StageEntity, CGPoint) -> Void
  let capabilityBadge: (StageEntity) -> String?; let sameProcessWindowCount: (StageEntity) -> Int
  let onReorder: (String, Int) -> Void; let onFocus, onDoubleTap, onTogglePin, onPinToFront, onReturnWindow: (String) -> Void
  let onResetCapability, onCloseWindow, onEditAlias: (StageEntity) -> Void
  let onRequestQuitApp: (StageEntity, Int) -> Void
  let onContextMenuOpenChanged: (Bool) -> Void
  let pills: (String?) -> Pills
  @State private var hoveredIdx: Int?
  @State private var drag: RailDrag?
  @GestureState private var tracking = false
  @State private var lastTap: (source: RailDrag, time: Date)?

  private func sourceWindow(_ source: RailDrag) -> StageEntity? {
    guard let index = idToIndex[source.id], ordered.indices.contains(index) else { return nil }
    let window = ordered[index]
    return source.matches(id: window.id, pid: window.pid, windowID: window.windowId, spatial: isSpatial) ? window : nil
  }

  private func move(_ event: DragGesture.Value) {
    if drag == nil {
      guard let source = StageViewMath.resolveContextTarget(x: event.startLocation.x, width: trackW, ordered: ordered) else { return }
      drag = RailDrag(id: source.id, pid: source.pid, windowID: source.windowId, spatial: isSpatial)
    }
    drag?.update(at: event.location, start: event.startLocation, width: trackW, barHeight: StageLayout.ribbonScrollBarHeight)
    if hoveredIdx != nil { hoveredIdx = nil }
  }

  private func release(_ event: DragGesture.Value) {
    defer { drag = nil }
    guard var source = drag, let window = sourceWindow(source) else { lastTap = nil; return }
    source.update(at: event.location, start: event.startLocation, width: trackW, barHeight: StageLayout.ribbonScrollBarHeight)
    if source.intent != .tap { lastTap = nil }
    switch source.intent {
    case .tap:
      let now = Date()
      if let previous = lastTap, previous.source.matches(id: window.id, pid: window.pid, windowID: window.windowId, spatial: isSpatial),
         now.timeIntervalSince(previous.time) <= max(0.28, min(0.45, NSEvent.doubleClickInterval)) {
        lastTap = nil
        onDoubleTap(source.id)
      } else {
        lastTap = (source, now)
        onFocus(source.id)
      }
    case .reorder:
      let target = StageViewMath.trackIndex(x: source.x, width: trackW, count: ordered.count)
      if idToIndex[source.id] != target { onReorder(source.id, target) }
    case .detach:
      guard !detachedSet.contains(source.id) else { return }
      let point = NSApp.currentEvent.flatMap { e in e.window?.convertPoint(toScreen: e.locationInWindow) } ?? NSEvent.mouseLocation
      if point.x.isFinite && point.y.isFinite { onDetach(window, point) }
    case .cancel: break
    }
  }

  var body: some View {
    let total = ordered.count, dragX = drag?.x ?? 0, dragActive = drag?.intent == .detach || drag?.intent == .reorder
    let ghost = dragActive ? drag.flatMap(sourceWindow) : nil
    let dropIdx = StageViewMath.trackIndex(x: dragX, width: trackW, count: total)
    let insertLineX: CGFloat? = ghost.flatMap { idToIndex[$0.id] }.flatMap { from in
      guard drag?.intent == .reorder, total > 1 else { return nil }
      return max(1.5, min(trackW - 1.5, CGFloat(dropIdx > from ? dropIdx + 1 : dropIdx) * segW))
    }
    let hoveredEnt = hoveredIdx.flatMap { ordered.indices.contains($0) ? ordered[$0] : nil }
    let helpText = hoveredEnt.map { ent in
      let tip = StageViewMath.ribbonPillTooltip(name: ent.name, windowBadge: ent.windowBadge, windowTitle: ent.windowTitle, capabilityBadge: capabilityBadge(ent))
      if isSpatial { return tip }
      return tip + (detachedSet.contains(ent.id) ? "\n已释放 · 单击重新接管" : "\n拖出底栏并松开，释放此窗口")
    } ?? (isSpatial ? "单击预览窗口 · 双击进入舞台 · 拖动排序 · 右键更多" : "单击聚焦 · 双击置顶到第 1 位 · 栏内拖动排序 · 拖出释放 · 右键更多")
    ZStack(alignment: .leading) {
      if !dragActive, let hIdx = hoveredIdx, ordered.indices.contains(hIdx) {
        let ent = ordered[hIdx]
        if !visibleSet.contains(ent.id) && !pinnedSet.contains(ent.id) && ent.id != activeId { Capsule().fill(palette.cardElevatedBg.opacity(0.75)).overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.6), lineWidth: 0.65)).padding(.vertical, 2.5).padding(.horizontal, 2).frame(width: segW, height: 36).offset(x: CGFloat(hIdx) * segW).animation(.easeOut(duration: 0.10), value: hIdx).allowsHitTesting(false) }
      }
      pills(ghost?.id)
      if let insertLineX { RoundedRectangle(cornerRadius: 1.25).fill(palette.accent).frame(width: 2.5, height: 30).offset(x: insertLineX - 1.25).allowsHitTesting(false) }
      if let ghost {
        let releasing = drag?.intent == .detach, width = min(trackW, max(116, min(segW, 156)))
        let label = detachedSet.contains(ghost.id) ? "已释放" : "松开释放"
        HStack(spacing: 5) {
          RealAppIconView(appPath: ghost.appPath, bundleId: ghost.bundleId, fallbackName: ghost.name, size: 20, cornerRadius: 5)
          Text(releasing ? label : (ghost.windowBadge ?? ghost.name))
            .font(.system(size: 11.5, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
        }.padding(.horizontal, 10).frame(width: width, height: 30)
          .stageCapsule(palette: palette, material: true, border: releasing ? palette.urgentAmber : palette.ribbonSelectTint, lineWidth: 1.1)
          .shadow(color: Color.black.opacity(0.24), radius: 6, y: 2)
          .offset(x: min(max(0, dragX - width/2), trackW - width)).allowsHitTesting(false)
      }
    }.frame(height: 36).contentShape(Rectangle()).help(helpText)
    .onContinuousHover { phase in
      if case .active(let loc) = phase, !dragActive, total > 0 { let idx = StageViewMath.trackIndex(x: Double(loc.x), width: Double(trackW), count: total); if hoveredIdx != idx { hoveredIdx = idx } } else if hoveredIdx != nil { hoveredIdx = nil }
    }.gesture(DragGesture(minimumDistance: 0)
      .updating($tracking) { _, active, _ in active = true }
      .onChanged(move)
      .onEnded(release))
    .onChange(of: tracking) { _, active in if !active { drag = nil } }
    .overlay {
      RibbonRightClickMenuOverlay(
        ordered: ordered, pinnedSet: pinnedSet, sameProcessWindowCount: sameProcessWindowCount,
        onPinToFront: onPinToFront, onTogglePin: onTogglePin, onEditAlias: onEditAlias,
        onResetCapability: onResetCapability, onReturnWindow: onReturnWindow,
        onCloseWindow: onCloseWindow, onRequestQuitApp: onRequestQuitApp,
        onMenuOpenChanged: onContextMenuOpenChanged
      )
    }
    .onDisappear { hoveredIdx = nil; drag = nil; lastTap = nil }
  }
}

private struct RibbonSliderCluster: View {
  let vp: RibbonStrip.Viewport; let total, currentOffset: Int; let palette: StagePalette; let showSliderTrack: Bool; let sliderWidth: CGFloat; let showReturnFrontButton: Bool; let spacing: CGFloat; let onSetOffset: (Int, Int) -> Void; let onReturnFront: () -> Void
  @State private var dragFrac: CGFloat? = nil; @State private var dragGrab: CGFloat? = nil; @State private var debounceTask: Task<Void, Never>? = nil; @State private var lastScheduled: Int? = nil; @State private var lastCommittedOffset: Int? = nil
  private func resetDrag() {
    debounceTask?.cancel(); debounceTask = nil
    dragFrac = nil; dragGrab = nil; lastScheduled = nil; lastCommittedOffset = nil
  }
  var body: some View {
    let scrollTotal = vp.scrollableIds.count, visScroll = min(scrollTotal, max(0, vp.freeSlots)), previewOff = dragFrac.map { RibbonStrip.offsetForFraction(Double($0), maxOffset: vp.maxOffset) } ?? vp.offset
    let rangeText = total <= vp.cap ? "\(total)" : "\(previewOff + 1)-\(min(scrollTotal, previewOff + max(1, visScroll)))/\(scrollTotal)"
    HStack(spacing: spacing) {
      if showSliderTrack && sliderWidth >= 48 && vp.maxOffset > 0 {
        GeometryReader { sGeo in
          let safeW = StageViewMath.safeCGFloat(sGeo.size.width, min: 1, max: 4096, fallback: 48)
          let innerW = max(1, safeW - 4), thumbW = max(22, min(innerW, innerW * (scrollTotal > 0 ? CGFloat(max(1, visScroll)) / CGFloat(scrollTotal) : 1))), travelW = max(0, innerW - thumbW), thumbX = (dragFrac ?? (CGFloat(vp.offset) / CGFloat(vp.maxOffset))) * travelW
          ZStack(alignment: .leading) {
            Capsule().fill(palette.inputBg.opacity(0.86)).overlay(Capsule().strokeBorder(palette.rimBorder.opacity(0.68), lineWidth: 0.75))
            Capsule().fill(palette.accent.opacity(dragFrac != nil ? 0.68 : 0.46)).overlay(Capsule().strokeBorder(palette.accent.opacity(dragFrac != nil ? 0.95 : 0.78), lineWidth: 0.85)).frame(width: thumbW, height: 6).offset(x: 2 + thumbX).animation(dragFrac == nil ? StageMotion.quick : nil, value: thumbX)
          }.frame(height: 10).frame(height: 36).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
              guard travelW > 0, v.location.x.isFinite, v.startLocation.x.isFinite else { return }
              let grab = dragGrab ?? ((v.startLocation.x >= thumbX && v.startLocation.x <= thumbX + thumbW) ? (v.startLocation.x - thumbX) : (thumbW * 0.5))
              dragGrab = grab; let frac = max(0, min(travelW, v.location.x - grab)) / travelW; dragFrac = frac; scheduleCommit(RibbonStrip.offsetForFraction(Double(frac), maxOffset: vp.maxOffset))
            }.onEnded { v in
              let grab = dragGrab ?? (thumbW * 0.5); let prevOff = lastCommittedOffset ?? currentOffset; defer { resetDrag() }; guard travelW > 0, v.location.x.isFinite else { return }
              let target = RibbonStrip.offsetForFraction(Double(max(0, min(travelW, v.location.x - grab)) / travelW), maxOffset: vp.maxOffset); onSetOffset(target, target - prevOff)
            }).help("拖动滑块快速切换可视窗口区间")
        }.frame(width: StageViewMath.safeCGFloat(sliderWidth, min: 1, max: 2048, fallback: 56), height: 36)
      }
      Text(rangeText).font(.system(size: 10, weight: .medium, design: .monospaced)).monospacedDigit().foregroundColor(palette.textSecondary).padding(.horizontal, 6).frame(height: 22).background(palette.inputBg.opacity(0.65), in: Capsule()).fixedSize()
      if showReturnFrontButton && vp.offset > 0 { Button(action: onReturnFront) { Image(systemName: "arrow.uturn.left").font(.system(size: 10, weight: .semibold)).foregroundColor(palette.accent).frame(width: 24, height: 22).background(palette.accentSoft, in: Capsule()) }.buttonStyle(.plain).fixedSize().help("一键回到前排（⌃⌥↑）") }
    }
    .onChange(of: vp.maxOffset == 0) { _, empty in if empty { resetDrag() } }
    .onChange(of: showSliderTrack) { _, shown in if !shown { resetDrag() } }
    .onDisappear { resetDrag() }
  }
  private func scheduleCommit(_ target: Int) {
    guard target != lastScheduled else { return }
    let baseOff = lastCommittedOffset ?? currentOffset
    lastScheduled = target; debounceTask?.cancel()
    debounceTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !Task.isCancelled, baseOff != target else { return }
      lastCommittedOffset = target
      onSetOffset(target, target - baseOff)
    }
  }
}

struct PerimeterHandoffPlaceholderView: View {
  @EnvironmentObject var store: MissionStore
  var body: some View { Text("正在将选中的应用窗口调度到统一舞台…").font(.system(size: 12)).foregroundColor(StagePalette(theme: store.theme).textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
}
struct FocusClipboardShelfView: View {
  @EnvironmentObject var store: MissionStore; @ObservedObject var shelf: ClipboardShelfService; let targetEntity: StageEntity
  var body: some View {
    let p = StagePalette(theme: store.theme), pinned = shelf.pinnedItems, history = shelf.historyItems
    DrawerShell(palette: p, width: 266, cornerRadius: 0, title: "中转篮 & 剪贴板", icon: "tray.2.fill") { StageIconBtn(icon: "doc.viewfinder", help: "采集当前访达选中文件到中转篮", palette: p, size: 22, fg: p.accent, fill: p.accentSoft) { store.fetchFinderSelectionToShelf() } } content: {
      ScrollView { LazyVStack(alignment: .leading, spacing: 10) {
        Text("跨窗中转暂存篮 (\(pinned.count))").font(.system(size: 10.5, weight: .semibold)).foregroundColor(p.textSecondary)
        if pinned.isEmpty { hint("暂无暂存项；点右上「采集访达」或固定下方历史项后跨窗投递。", p) } else { ForEach(pinned) { shelfCard($0, p) } }
        Divider().overlay(p.rimBorder).padding(.vertical, 2)
        HStack { Text("最近黏贴历史 (\(history.count))").font(.system(size: 10.5, weight: .semibold)).foregroundColor(p.textSecondary); Spacer(); if !history.isEmpty { Button("清空") { shelf.clearHistory() }.font(.system(size: 10)).foregroundColor(p.textMuted).buttonStyle(.plain) } }
        if history.isEmpty { hint("在本机任意位置复制图片、文件或文本，此处会自动记录。", p) } else { ForEach(history) { shelfCard($0, p) } }
      }.padding(11) }
      AppQuotaCardView(entity: targetEntity).padding(.horizontal, 10).padding(.bottom, 10)
    }
  }
  private func hint(_ t: String, _ p: StagePalette) -> some View { Text(t).font(.system(size: 10.5)).foregroundColor(p.textMuted).padding(9).frame(maxWidth: .infinity, alignment: .leading).background(p.inputBg, in: RoundedRectangle(cornerRadius: 10)) }
  private func shelfCard(_ e: ShelfEntry, _ p: StagePalette) -> some View {
    let validFileURL = e.filePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if let img = e.image { Image(nsImage: img).resizable().aspectRatio(contentMode: .fill).frame(width: 34, height: 34).clipShape(RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle()).highPriorityGesture(TapGesture().onEnded { ImagePreviewPanel.shared.show(img, fileURL: validFileURL) }).help("点击放大") }
        else { Image(systemName: e.kind == .file ? "doc.fill" : "text.alignleft").font(.system(size: 14)).foregroundColor(p.accent).frame(width: 34, height: 34).background(p.accentSoft, in: RoundedRectangle(cornerRadius: 7)) }
        VStack(alignment: .leading, spacing: 2) { Text(e.title).font(.system(size: 11.5, weight: .medium)).foregroundColor(p.textPrimary).lineLimit(1); Text("\(e.subtitle) · \(e.timestamp)").font(.system(size: 9.5)).foregroundColor(p.textMuted).lineLimit(1) }; Spacer()
      }
      HStack(spacing: 6) { SendToButton(payload: SendPayload(filePath: e.filePath, image: e.image, text: e.textPayload, title: e.title)); Spacer(); StageIconBtn(icon: e.isPinned ? "pin.slash" : "pin", help: e.isPinned ? "移出暂存篮" : "固定到中转篮", palette: p, size: 20, fg: e.isPinned ? p.accent : p.textSecondary, fill: .clear) { shelf.togglePin(e.id) }; StageIconBtn(icon: "xmark", help: "移除", palette: p, size: 18, fg: p.textMuted, fill: .clear) { shelf.remove(e.id) } }
    }.padding(8).background(p.inputBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous)).onDrag { validFileURL.map { NSItemProvider(object: $0 as NSURL) } ?? NSItemProvider(object: (e.textPayload ?? e.title) as NSString) }
  }
}
struct PinShimmerBorderView: NSViewRepresentable {
  let tint: Color; let lineWidth: CGFloat; let cornerRadius: CGFloat?; let isPrimary, isDark, animated: Bool
  func makeNSView(context: Context) -> PinShimmerBorderNSView { let v = PinShimmerBorderNSView(); updateNSView(v, context: context); return v }
  func updateNSView(_ v: PinShimmerBorderNSView, context: Context) { v.configure(tint: NSColor(tint), lineWidth: lineWidth, cornerRadius: cornerRadius, isPrimary: isPrimary, isDark: isDark, animated: animated) }
  static func dismantleNSView(_ v: PinShimmerBorderNSView, coordinator: ()) { v.tearDown() }
}
final class PinShimmerBorderNSView: NSView {
  private struct ConfigKey: Equatable { let r, g, b, a, lineWidth: CGFloat; let cornerRadius: CGFloat?; let isPrimary, isDark: Bool }
  private let conicLayer = CAGradientLayer(), maskLayer = CAShapeLayer()
  private var lineWidth: CGFloat = 1.4, customCornerRadius: CGFloat? = nil, didSweep = false, lastKey: ConfigKey? = nil
  init() { super.init(frame: .zero); wantsLayer = true; layer?.masksToBounds = false; conicLayer.type = .conic; conicLayer.startPoint = CGPoint(x: 0.5, y: 0.5); conicLayer.endPoint = CGPoint(x: 1, y: 0.5); conicLayer.locations = [0, 0.25, 0.44, 0.50, 0.56, 0.75, 1]; layer?.addSublayer(conicLayer); maskLayer.fillColor = nil; maskLayer.strokeColor = NSColor.white.cgColor; layer?.mask = maskLayer }
  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }; func tearDown() { conicLayer.removeAllAnimations() }
  func configure(tint: NSColor, lineWidth: CGFloat, cornerRadius: CGFloat?, isPrimary: Bool, isDark: Bool, animated: Bool) {
    let safeLW = StageViewMath.safeCGFloat(lineWidth, min: 0.5, max: 12, fallback: 1.4)
    let safeCR = cornerRadius.flatMap { ($0.isFinite && $0 >= 0) ? min(512, $0) : nil }
    let b = tint.usingColorSpace(.sRGB) ?? tint
    var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0, a: CGFloat = 1
    b.getRed(&r, green: &g, blue: &bl, alpha: &a)
    let key = ConfigKey(r: r, g: g, b: bl, a: a, lineWidth: safeLW, cornerRadius: safeCR, isPrimary: isPrimary, isDark: isDark)
    if key != lastKey {
      lastKey = key
      self.lineWidth = safeLW
      self.customCornerRadius = safeCR
      let lo = b.withAlphaComponent(isDark ? 0.24 : 0.28).cgColor
      let md = b.withAlphaComponent(isDark ? 0.52 : 0.58).cgColor
      let hi = NSColor(srgbRed: 1, green: 0.96, blue: 0.84, alpha: isPrimary ? 0.96 : 0.80).cgColor
      conicLayer.colors = [lo, md, hi, hi, md, lo, lo]
      needsLayout = true
    }
    if animated && !didSweep {
      didSweep = true
      let anim = CABasicAnimation(keyPath: "transform.rotation.z")
      anim.fromValue = 0.0; anim.toValue = Double.pi * 2.0; anim.duration = 1.25; anim.repeatCount = 1
      anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
      conicLayer.add(anim, forKey: "pinTransientSweep")
    } else if !animated {
      didSweep = false
    }
  }
  override func layout() {
    super.layout()
    guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 1, bounds.height > 1 else {
      maskLayer.path = nil
      return
    }
    CATransaction.begin(); CATransaction.setDisableActions(true)
    let r = bounds.insetBy(dx: lineWidth * 0.5, dy: lineWidth * 0.5)
    let validR = r.width > 1 && r.height > 1 && r.origin.x.isFinite && r.origin.y.isFinite
    let cr = validR ? max(0, min(customCornerRadius ?? (r.height * 0.5), min(r.width, r.height) * 0.5)) : 0
    let s = max(2, ceil(hypot(bounds.width, bounds.height)) + 8)
    maskLayer.frame = bounds; maskLayer.lineWidth = lineWidth
    maskLayer.path = validR ? CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil) : nil
    conicLayer.bounds = CGRect(x: 0, y: 0, width: s, height: s)
    conicLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    CATransaction.commit()
  }
}
