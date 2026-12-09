import Cocoa
import Darwin
import Foundation
import ScreenCaptureKit

// 开发构建专用调试接口（-D MACSTAGE_DEBUG_HARNESS）：保留全部 12 个 /tmp/macstage-* 触发文件 + Round 3 扩展触发器与遥测导出（BUG-094）。
#if MACSTAGE_DEBUG_HARNESS
extension MissionStore {
  private nonisolated static let debugTriggerRank: [String: Int] = Dictionary(uniqueKeysWithValues: [
    "macstage-switch-stage", "macstage-switch-focus", "macstage-switch-ribbon", "macstage-switch-spatial",
    "macstage-ribbon-reorder", "macstage-set-ribbon-cols", "macstage-ribbon-pin", "macstage-ribbon-scroll",
    "macstage-toggle-ribbon", "macstage-select-entity", "macstage-spatial-peek",
    "macstage-reset-cap", "macstage-return-one", "macstage-dump-request",
  ].enumerated().map { ($0.element, $0.offset) })

  func startDebugCommandWatcher() {
    ipcWatcherTask?.cancel()
    ipcWatcherTask = Task { [weak self] in
      let stream = AsyncStream<[(String, String)]> { cont in
        let q = DispatchQueue(label: "macstage.debug.trigger", qos: .utility)
        let emit: @Sendable () -> Void = { let b = Self.drainDebugTriggersSync(); if !b.isEmpty { cont.yield(b) } }
        q.async(execute: emit)
        let fd = open("/tmp", O_EVTONLY)
        let fsSource: DispatchSourceFileSystemObject? = fd >= 0 ? {
          let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: q)
          s.setEventHandler(handler: emit); s.setCancelHandler { close(fd) }; s.resume(); return s
        }() : nil
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .milliseconds(1200)); timer.setEventHandler(handler: emit); timer.resume()
        cont.onTermination = { _ in timer.cancel(); fsSource?.cancel() }
      }
      for await batch in stream {
        guard !Task.isCancelled, let self else { break }
        for (name, arg) in batch { self.handleDebugCommand(name: name, rawArg: arg) }
      }
    }
  }

  private nonisolated static func drainDebugTriggersSync() -> [(String, String)] {
    guard let dir = opendir("/tmp") else { return [] }
    defer { closedir(dir) }
    var matched: [(rank: Int, name: String)] = []
    while let entry = readdir(dir) {
      let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) } }
      if let rank = debugTriggerRank[name] { matched.append((rank, name)) }
    }
    guard !matched.isEmpty else { return [] }
    return matched.sorted { $0.rank < $1.rank }.map { item in
      let path = "/tmp/\(item.name)", content = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
      try? FileManager.default.removeItem(atPath: path)
      return (item.name, content)
    }
  }

  private func handleDebugCommand(name: String, rawArg: String) {
    let arg = rawArg.trimmingCharacters(in: .whitespacesAndNewlines)
    switch name {
    case "macstage-switch-stage": setViewMode(.stage)
    case "macstage-switch-focus": setRibbonMaxColumns(1); setViewMode(.stage)
    case "macstage-switch-ribbon": if ribbonMaxColumns < 2 { setRibbonMaxColumns(2) }; setViewMode(.stage)
    case "macstage-switch-spatial": setViewMode(.spatial)
    case "macstage-ribbon-reorder":
      let p = arg.split(separator: ":", maxSplits: 1); if p.count == 2, let i = Int(p[1]) { reorderRibbonEntity(id: String(p[0]), toIndex: i) }
    case "macstage-set-ribbon-cols": if let c = Int(arg) { setRibbonMaxColumns(c) }
    case "macstage-ribbon-pin":
      if arg == "clear" { clearPinnedRibbonEntities() }
      else if arg.hasPrefix("first:") { let id = String(arg.dropFirst(6)); if !id.isEmpty { pinRibbonEntityToFront(id) } }
      else if !arg.isEmpty { togglePinRibbonEntity(arg) }
    case "macstage-ribbon-scroll":
      if arg == "front" { scrollRibbonToFront() }
      else if arg.hasPrefix("offset:"), let off = Int(arg.dropFirst(7)) { setRibbonOffset(off) }
      else if let delta = Int(arg) { scrollRibbon(delta: delta, silentAtEdge: true) }
    case "macstage-toggle-ribbon": if !arg.isEmpty { focusRibbonEntity(arg) }
    case "macstage-select-entity": if !arg.isEmpty { selectEntity(arg) }
    case "macstage-spatial-peek": if arg == "close" { closeSpatialPeek() } else if !arg.isEmpty { openSpatialPeek(arg) }
    case "macstage-reset-cap":
      if arg.isEmpty {
        if !activeEntityId.isEmpty { resetCapability(for: activeEntityId) }
      } else {
        resetCapability(for: arg)
      }
    case "macstage-return-one":
      if !arg.isEmpty { _ = returnSingleBorrowedWindow(arg) }
    case "macstage-dump-request": exportSelfVerificationSnapshot(includeImage: !rawArg.contains("lite"))
    default: break
    }
  }

  func exportSelfVerificationSnapshot(includeImage: Bool = true) {
    var spatialReport: [[String: Any]] = [], transcriptSummary: [String: Int] = [:]
    for ent in spatialVisibleEntities() {
      let rect = spatialRects[ent.id], roi = effectiveCropROI(for: ent), winSize = captureService.windowSizesByEntityId[ent.id]
      let digest = digestService.digest(for: ent.id), snap = transcriptService.snapshot(for: ent.id), appSnap = appCardService.snapshot(for: ent.id)
      let txCount = snap?.turns.count ?? 0; if txCount > 0 { transcriptSummary[ent.id] = txCount }
      let headerTitle = snap?.availableSessions.first(where: { $0.id == snap?.activeSessionId })?.title ?? appSnap?.headerTitle ?? digest?.headerTitle ?? ""
      let roiDict: [String: Double] = ["x": roi.x, "y": roi.y, "width": roi.width, "height": roi.height]
      let appItems = appSnap.map { max($0.files.count, $0.items.count) + ($0.monospacedBody != nil ? 1 : 0) } ?? 0
      let inc = digest?.items.filter { $0.role == .incoming }.count ?? 0, out = digest?.items.filter { $0.role == .outgoing }.count ?? 0
      let cardEntry: [String: Any] = [
        "id": ent.id, "name": ent.name, "windowCount": ent.windowCount, "headerTitle": headerTitle, "roi": roiDict,
        "roiAspect": effectiveROIAspect(for: ent), "winWidth": Double(winSize?.width ?? 0), "winHeight": Double(winSize?.height ?? 0),
        "cardWidth": rect?.width ?? 0, "cardHeight": rect?.height ?? 0,
        "hasLiveFrame": captureService.layerHost(for: ent.id).latestContents != nil,
        "isLiveMode": isSpatialCardLive(ent.id), "transcriptTurnCount": txCount,
        "appCardFlavor": appSnap?.flavor.rawValue ?? "", "appCardItemsCount": appItems,
        "digestLineCount": digest?.items.count ?? 0, "incomingCount": inc, "outgoingCount": out,
      ]
      spatialReport.append(cardEntry)
    }

    let winDbg = tilingEngine.currentMainWindowDebugState()
    let parkedDbg = tilingEngine.tiledEntityId.flatMap { tilingEngine.parkedWindowScreenRects[$0] }.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? ""
    var onScreenDebug: [[String: Any]] = [], foreignAboveBackdrop: [[String: Any]] = []
    let stageQ = perimeterStage.activeStageQuartzBounds
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
      let tiledSet = Set(tilingEngine.tiledWindowIds)
      let stageEntityIds = Set(ribbonDisplayedIds).union([tilingEngine.tiledEntityId].compactMap { $0 })
      let stagePids = Set(entities.filter { stageEntityIds.contains($0.id) }.map(\.pid))
      var seenBackdropL0 = false
      for info in list {
        let owner = (info[kCGWindowOwnerName as String] as? String) ?? "", wid = (info[kCGWindowNumber as String] as? Int) ?? 0
        let layer = (info[kCGWindowLayer as String] as? Int) ?? 0, ownerPid = (info[kCGWindowOwnerPID as String] as? Int) ?? 0
        let b = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let bx = (b["X"] as? Double) ?? 0, by = (b["Y"] as? Double) ?? 0, bwD = (b["Width"] as? Double) ?? 0, bhD = (b["Height"] as? Double) ?? 0
        let bw = Int(bwD), bh = Int(bhD)
        if owner == "MacStage" || tiledSet.contains(wid) {
          onScreenDebug.append(["owner": owner, "wid": wid, "layer": layer, "x": Int(bx), "y": Int(by), "width": bw, "height": bh])
          if owner == "MacStage" && layer == 0 && bw > 600 { seenBackdropL0 = true }; continue
        }
        if perimeterStage.isActive && !seenBackdropL0 && layer == 0 && bw >= 60 && bh >= 20
            && !owner.localizedCaseInsensitiveContains("QuickLook")
            && !(stagePids.contains(ownerPid) && (bw < Int(StageLayout.minManageableWindowWidth) || bh < Int(StageLayout.minManageableWindowHeight)))
            && StageLayout.isForeignWindowInStage(windowRect: CGRect(x: bx, y: by, width: bwD, height: bhD), stageBounds: stageQ) {
          foreignAboveBackdrop.append(["owner": owner, "wid": wid, "x": Int(bx), "y": Int(by), "width": bw, "height": bh])
        }
      }
    }

    let vp = ribbonViewport(), slotQ = perimeterStage.lastStageSlotQuartzRect
    let windowed = ribbonWindowedEntities()
    let knownMinW = Dictionary(windowed.compactMap { let w = tilingEngine.knownMinWidth(for: $0); return w > 0 ? ($0.id, Int(w.rounded())) : nil }, uniquingKeysWith: { a, _ in a })
    let capBadges = Dictionary(windowed.compactMap { e in capabilityBadge(for: e).map { (e.id, $0) } }, uniquingKeysWith: { a, _ in a })
    let barWidthPt: Double = {
      if let b = perimeterStage.activeStageQuartzBounds, b.width > 0 { return Double(b.width) }
      if let w = tilingEngine.mainMacStageWindow()?.frame.width, w > 0 { return Double(w) }
      return Double((NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.width ?? 1440)
    }()
    let topPart = StageViewMath.topBarPartition(
      totalWidth: barWidthPt,
      isStage: viewMode == .stage,
      isOneCol: ribbonMaxColumns == 1,
      showQuota: showQuotaStrip,
      showMarquee: showActivityMarquee,
      quotaIsEmpty: runningDirectQuotaChips().isEmpty,
      hasMultiDisplay: availableDisplays.count > 1
    )
    let topBarOverflow = (topPart.rightGroupMaxX > topPart.totalWidth + 0.5)
      || (topPart.leftInfoMaxX > topPart.rightGroupX + 0.5)
    let stateObj: [String: Any] = [
      "timestampMs": Date().timeIntervalSince1970 * 1000.0, "clockText": clockText, "viewMode": viewMode.rawValue,
      "activeEntityId": activeEntityId, "perimeterStageActive": perimeterStage.isActive, "spatialPeekEntityId": spatialPeekEntityId ?? "",
      "parkedWindowScreenRects": tilingEngine.parkedWindowScreenRects.mapValues { [$0.minX, $0.minY, $0.width, $0.height] },
      "focusRailOrder": frozenFocusOrderIds, "ribbonIds": ribbonIds, "ribbonBaseOrderIds": ribbonBaseOrderIds, "ribbonPinnedIds": ribbonPinnedIds,
      "ribbonOrderedIds": vp.orderedIds, "ribbonFrozenIds": vp.frozenIds, "ribbonScrollableIds": vp.scrollableIds,
      "ribbonOffset": ribbonOffset, "ribbonDisplayedIds": ribbonDisplayedIds, "ribbonMaxColumns": ribbonMaxColumns, "ribbonEffectiveColumns": ribbonEffectiveColumns,
      "activeJournalCount": tilingEngine.activeJournalCount, "knownMinWidths": knownMinW,
      "verifiedMinWidthsByBundleId": tilingEngine.verifiedMinWidthByBundleId.mapValues { Int($0.rounded()) },
      "stageSlotQuartz": [Int(slotQ.minX.rounded()), Int(slotQ.minY.rounded()), Int(slotQ.width.rounded()), Int(slotQ.height.rounded())],
      "tiledWindowIds": tilingEngine.tiledWindowIds, "lastTileTiming": tilingEngine.lastTileTimingReport,
      "columnGap": Int(StageLayout.columnGap), "columnGapPt": Int(StageLayout.columnGap),
      "drawerGap": Int(StageLayout.drawerGap), "drawerGapPt": Int(StageLayout.drawerGap),
      "outerPad": Int(StageLayout.outerPad), "barGap": Int(StageLayout.barGap),
      "lastSwitchLatencyMs": tilingEngine.lastSwitchLatencyMs,
      "autoAdoptedCount": perimeterStage.autoAdoptedCount, "adoptionCount": perimeterStage.autoAdoptedCount,
      "persistedCapabilityCount": tilingEngine.persistedCapabilityCount,
      "activeColumnIndex": perimeterStage.activeColumnIndex ?? -1,
      "lastAdoptedEntityId": perimeterStage.lastAdoptedEntityId ?? "",
      "topBarModeSwitchInRightGroup": topPart.modeSwitchInRightGroup,
      "topBarHasHorizontalOverflow": topBarOverflow,
      "capabilityBadgesByEntityId": capBadges,
      "onScreenGeometry": onScreenDebug, "foreignWindowsAboveBackdrop": foreignAboveBackdrop,
      "transcriptTurnsByEntity": transcriptSummary, "spatialDisplayStyle": spatialDisplayStyle.rawValue,
      "digestDebugSummary": digestService.lastDebugSummary, "activeStreamCount": captureService.streamPool.activeStreamCount,
      "curtainDockedEntityId": tilingEngine.tiledEntityId ?? "", "curtainParkedRect": parkedDbg,
      "mainWindowLevel": winDbg.level, "ignoresMouseEvents": winDbg.ignoresMouse,
      "theme": theme.rawValue, "themePreference": themePreference.rawValue,
      "syncAppsWithStageTheme": syncAppsWithStageTheme, "globalShortcutsEnabled": globalShortcutsEnabled,
      "quotaAccountsCount": quotaAccounts.filter(\.hasQuotaData).count, "directQuotaCount": directQuotaAccounts.filter(\.hasQuotaData).count,
      "directQuotaSources": Array(Set(directQuotaAccounts.map(\.source))).sorted(), "runningQuotaChipCount": runningDirectQuotaChips().count,
      "tokenSpeedByProvider": tokenSpeedByProvider.mapValues { Int($0.tokensPerSecond.rounded()) },
      "quotaBarLayoutMode": quotaBarLayoutMode.rawValue, "quotaAllowAggregatorFallback": quotaAllowAggregatorFallback,
      "customQuotaDropCount": customQuotaDropCount, "quotaProviderBindingsCount": quotaProviderBindings.count,
      "hasNativeScreenAccess": captureService.hasNativeScreenAccess, "isAccessibilityAuthorized": isAccessibilityAuthorized,
      "magpieOnline": widgetsTelemetry.magpie.online, "magpieTodayRequests": widgetsTelemetry.magpie.todayRequests,
      "magpieRateLimitedCount": widgetsTelemetry.magpie.rateLimitedCount, "magpieQuotasCount": widgetsTelemetry.magpie.quotas.count,
      "magpieRoutesCount": widgetsTelemetry.magpie.routes.count, "flclashRunning": widgetsTelemetry.flclash.running,
      "flclashPrimaryGroup": widgetsTelemetry.flclash.primaryGroup, "flclashPrimaryNode": widgetsTelemetry.flclash.primaryNode,
      "flclashProxyDelayMs": widgetsTelemetry.flclash.proxyDelayMs ?? -1,
      "systemCpuPercent": widgetsTelemetry.systemPulse.cpuPercent, "systemUsedMemGB": widgetsTelemetry.systemPulse.usedMemoryGB,
      "spatialCards": spatialReport,
    ]
    let stateData = try? JSONSerialization.data(withJSONObject: stateObj, options: [.prettyPrinted])
    let stateURL = URL(fileURLWithPath: "/tmp/macstage-verify-state.json"), imgURL = URL(fileURLWithPath: "/tmp/macstage-ui-verify.jpg")
    try? FileManager.default.removeItem(at: imgURL); try? FileManager.default.removeItem(at: stateURL)
    if !includeImage { if let stateData { try? stateData.write(to: stateURL) }; return }
    if perimeterStage.isActive {
      if let comp = perimeterStage.snapshotPerimeterStageComposite(tiledWindowIds: tilingEngine.tiledWindowIds) { Self.writeJPG(comp, to: imgURL, quality: 0.88) }
      if let stateData { try? stateData.write(to: stateURL) }; return
    }
    if CGPreflightScreenCaptureAccess() {
      Task {
        var wrote = false
        do {
          let shareable = try await LiveWindowCaptureService.sharedShareableContent(maxAgeSeconds: 0.2)
          if let mainWin = tilingEngine.mainMacStageWindow(), let selfWin = shareable.windows.first(where: { $0.windowID == UInt32(mainWin.windowNumber) }) {
            let cfg = SCStreamConfiguration(); cfg.width = Int(selfWin.frame.width * 2); cfg.height = Int(selfWin.frame.height * 2)
            cfg.scalesToFit = true; cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false
            let cg = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: selfWin), configuration: cfg)
            if let jpg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.88]) { try jpg.write(to: imgURL); wrote = true }
          }
        } catch { try? "\(Date()): \(error.localizedDescription)\n".write(to: URL(fileURLWithPath: "/tmp/macstage-dump-error.txt"), atomically: true, encoding: .utf8) }
        if !wrote { await MainActor.run { if let win = tilingEngine.mainMacStageWindow() { Self.fallbackCacheDisplayJPG(win: win, to: imgURL) } } }
        if let stateData { try? stateData.write(to: stateURL) }
      }
      return
    }
    if let win = tilingEngine.mainMacStageWindow() { Self.fallbackCacheDisplayJPG(win: win, to: imgURL) }
    if let stateData { try? stateData.write(to: stateURL) }
  }

  private static func writeJPG(_ img: NSImage, to url: URL, quality: Double) {
    if let tiff = img.tiffRepresentation, let jpg = NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [.compressionFactor: quality]) { try? jpg.write(to: url) }
  }
  private static func fallbackCacheDisplayJPG(win: NSWindow, to url: URL) {
    guard let cv = win.contentView, let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) else { return }
    cv.cacheDisplay(in: cv.bounds, to: rep)
    let img = NSImage(size: cv.bounds.size); img.addRepresentation(rep); writeJPG(img, to: url, quality: 0.86)
  }
}
#endif
