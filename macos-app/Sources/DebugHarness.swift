import Cocoa
import Darwin
import Foundation
import ScreenCaptureKit

#if MACSTAGE_DEBUG_HARNESS
extension MissionStore {
  private nonisolated static let debugCommandTable: [(name: String, run: @MainActor @Sendable (MissionStore, String, String) -> Void)] = [
    ("macstage-switch-stage", { s, _, _ in s.setViewMode(.stage) }),
    ("macstage-switch-focus", { s, _, _ in s.setRibbonMaxColumns(1); s.setViewMode(.stage) }),
    ("macstage-switch-ribbon", { s, _, _ in if s.ribbonMaxColumns < 2 { s.setRibbonMaxColumns(2) }; s.setViewMode(.stage) }),
    ("macstage-switch-spatial", { s, _, _ in s.setViewMode(.spatial) }),
    ("macstage-ribbon-reorder", { s, a, _ in let p = a.split(separator: ":", maxSplits: 1); if p.count == 2, let i = Int(p[1]) { s.reorderRibbonEntity(id: String(p[0]), toIndex: i) } }),
    ("macstage-set-ribbon-cols", { s, a, _ in if let c = Int(a) { s.setRibbonMaxColumns(c) } }),
    ("macstage-ribbon-pin", { s, a, _ in if a == "clear" { s.clearPinnedRibbonEntities() } else if a.hasPrefix("first:") { let id = String(a.dropFirst(6)); if !id.isEmpty { s.pinRibbonEntityToFront(id) } } else if !a.isEmpty { s.togglePinRibbonEntity(a) } }),
    ("macstage-ribbon-scroll", { s, a, _ in if a == "front" { s.scrollRibbonToFront() } else if a.hasPrefix("offset:"), let o = Int(a.dropFirst(7)) { s.setRibbonOffset(o) } else if let d = Int(a) { s.scrollRibbon(delta: d, silentAtEdge: true) } }),
    ("macstage-toggle-ribbon", { s, a, _ in if !a.isEmpty { s.focusRibbonEntity(a) } }),
    ("macstage-select-entity", { s, a, _ in if !a.isEmpty { s.selectEntity(a) } }),
    ("macstage-spatial-peek", { s, a, _ in if a == "close" { s.closeSpatialPeek() } else if !a.isEmpty { s.openSpatialPeek(a) } }),
    ("macstage-reset-cap", { s, a, _ in let id = a.isEmpty ? s.activeEntityId : a; if !id.isEmpty { s.resetCapability(for: id) } }),
    ("macstage-return-one", { s, a, _ in if !a.isEmpty { _ = s.returnSingleBorrowedWindow(a) } }),
    ("macstage-dump-request", { s, _, raw in s.exportSelfVerificationSnapshot(includeImage: !raw.contains("lite")) }),
  ]
  private nonisolated static let debugTriggerRank = Dictionary(uniqueKeysWithValues: debugCommandTable.enumerated().map { ($0.element.name, $0.offset) })
  private nonisolated static let debugCommandByName = Dictionary(uniqueKeysWithValues: debugCommandTable.map { ($0.name, $0.run) })

  private final class TriggerScanState: @unchecked Sendable {
    var pendingWork: DispatchWorkItem?
    var lastScanAt: TimeInterval = 0
  }

  func startDebugCommandWatcher() {
    ipcWatcherTask?.cancel()
    ipcWatcherTask = Task { [weak self] in
      let stream = AsyncStream<[(String, String)]> { cont in
        let q = DispatchQueue(label: "macstage.debug.trigger", qos: .utility)
        let state = TriggerScanState()
        let scanNow: @Sendable () -> Void = {
          state.lastScanAt = ProcessInfo.processInfo.systemUptime
          let b = Self.drainDebugTriggersSync()
          if !b.isEmpty { cont.yield(b) }
        }
        let scheduleScan: @Sendable () -> Void = {
          let now = ProcessInfo.processInfo.systemUptime
          if now - state.lastScanAt >= 0.12 {
            state.pendingWork?.cancel(); state.pendingWork = nil
            scanNow()
          } else if state.pendingWork == nil {
            let work = DispatchWorkItem { state.pendingWork = nil; scanNow() }
            state.pendingWork = work
            q.asyncAfter(deadline: .now() + 0.12, execute: work)
          }
        }
        q.async(execute: scanNow)
        let fd = open("/tmp", O_EVTONLY)
        let fs: DispatchSourceFileSystemObject? = fd >= 0 ? {
          let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: q)
          s.setEventHandler(handler: scheduleScan)
          s.setCancelHandler { close(fd) }
          s.resume()
          return s
        }() : nil
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .milliseconds(1200))
        timer.setEventHandler(handler: scanNow)
        timer.resume()
        cont.onTermination = { _ in q.async { state.pendingWork?.cancel(); state.pendingWork = nil }; timer.cancel(); fs?.cancel() }
      }
      for await batch in stream {
        guard !Task.isCancelled, let self, !self.hasShutDown else { break }
        for (n, r) in batch { Self.debugCommandByName[n]?(self, r.trimmingCharacters(in: .whitespacesAndNewlines), r) }
      }
    }
  }
  private nonisolated static func readCappedTriggerFile(path: String, maxBytes: Int = 65_536) -> String {
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { return "" }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return "" }
    let toRead = min(maxBytes, max(0, Int(st.st_size)))
    guard toRead > 0 else { return "" }
    var buf = [UInt8](repeating: 0, count: toRead)
    let n = read(fd, &buf, toRead)
    guard n > 0 else { return "" }
    return String(decoding: buf[0..<n], as: UTF8.self)
  }
  private nonisolated static func drainDebugTriggersSync() -> [(String, String)] {
    guard let dir = opendir("/tmp") else { return [] }; defer { closedir(dir) }; var matched: [(rank: Int, name: String)] = []
    while let e = readdir(dir) {
      let name = withUnsafePointer(to: &e.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) } }
      if let rank = debugTriggerRank[name] { matched.append((rank, name)) }
    }
    return matched.sorted { $0.rank < $1.rank }.map {
      let p = "/tmp/\($0.name)", c = readCappedTriggerFile(path: p)
      try? FileManager.default.removeItem(atPath: p)
      return ($0.name, c)
    }
  }

  func exportSelfVerificationSnapshot(includeImage: Bool = true) {
    var spatialReport: [[String: Any]] = [], transcriptSummary: [String: Int] = [:]
    for ent in spatialVisibleEntities() {
      let rect = spatialRects[ent.id], roi = effectiveCropROI(for: ent), winSz = captureService.windowSizesByEntityId[ent.id]
      let digest = digestService.digest(for: ent.id), snap = transcriptService.snapshot(for: ent.id), appSnap = appCardService.snapshot(for: ent.id)
      let txCount = snap?.turns.count ?? 0; if txCount > 0 { transcriptSummary[ent.id] = txCount }
      let hdr = snap?.availableSessions.first(where: { $0.id == snap?.activeSessionId })?.title ?? appSnap?.headerTitle ?? digest?.headerTitle ?? ""
      let roiDict: [String: Double] = ["x": roi.x, "y": roi.y, "width": roi.width, "height": roi.height]
      let appItems = appSnap.map { max($0.files.count, $0.items.count) + ($0.monospacedBody != nil ? 1 : 0) } ?? 0
      let card: [String: Any] = [
        "id": ent.id, "name": ent.name, "windowCount": ent.windowCount, "headerTitle": hdr, "roi": roiDict, "roiAspect": effectiveROIAspect(for: ent),
        "winWidth": Double(winSz?.width ?? 0), "winHeight": Double(winSz?.height ?? 0), "cardWidth": rect?.width ?? 0, "cardHeight": rect?.height ?? 0,
        "hasLiveFrame": captureService.existingLayerHost(for: ent.id)?.latestContents != nil, "isLiveMode": isSpatialCardLive(ent.id), "transcriptTurnCount": txCount,
        "appCardFlavor": appSnap?.flavor.rawValue ?? "", "appCardItemsCount": appItems, "digestLineCount": digest?.items.count ?? 0,
        "incomingCount": digest?.items.filter { $0.role == .incoming }.count ?? 0, "outgoingCount": digest?.items.filter { $0.role == .outgoing }.count ?? 0,
      ]
      spatialReport.append(card)
    }
    let winDbg = tilingEngine.currentMainWindowDebugState(), stageQ = perimeterStage.activeStageQuartzBounds
    let parkedDbg = tilingEngine.tiledEntityId.flatMap { tilingEngine.parkedWindowScreenRects[$0] }.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height))" } ?? ""
    var onScreenDebug: [[String: Any]] = [], foreignAboveBackdrop: [[String: Any]] = [], seenBackdropL0 = false
    let tiledSet = Set(tilingEngine.tiledWindowIds), stageIds = Set(ribbonDisplayedIds).union([tilingEngine.tiledEntityId].compactMap { $0 })
    let stagePids = Set(entities.filter { stageIds.contains($0.id) }.map { pid_t($0.pid) })
    for w in CGWindowSnapshot.captureOnScreen(layerZeroOnly: false) {
      let wid = Int(w.wid), bw = Int(w.bounds.width), bh = Int(w.bounds.height)
      if w.ownerName == "MacStage" || tiledSet.contains(wid) {
        onScreenDebug.append(["owner": w.ownerName, "wid": wid, "layer": w.layer, "x": Int(w.bounds.minX), "y": Int(w.bounds.minY), "width": bw, "height": bh])
        if w.ownerName == "MacStage" && w.layer == 0 && bw > 600 { seenBackdropL0 = true }; continue
      }
      if perimeterStage.isActive && !seenBackdropL0 && w.layer == 0 && bw >= 60 && bh >= 20 && !w.ownerName.localizedCaseInsensitiveContains("QuickLook") && !(stagePids.contains(w.pid) && (bw < Int(StageLayout.minManageableWindowWidth) || bh < Int(StageLayout.minManageableWindowHeight))) && StageLayout.isForeignWindowInStage(windowRect: w.bounds, stageBounds: stageQ) {
        foreignAboveBackdrop.append(["owner": w.ownerName, "wid": wid, "x": Int(w.bounds.minX), "y": Int(w.bounds.minY), "width": bw, "height": bh])
      }
    }
    let vp = ribbonViewport(), slotQ = perimeterStage.lastStageSlotQuartzRect, windowed = ribbonWindowedEntities()
    let knownMinW = Dictionary(windowed.compactMap { let w = tilingEngine.knownMinWidth(for: $0); return w > 0 ? ($0.id, Int(w.rounded())) : nil }, uniquingKeysWith: { a, _ in a })
    let capBadges = Dictionary(windowed.compactMap { e in capabilityBadge(for: e).map { (e.id, $0) } }, uniquingKeysWith: { a, _ in a })
    let stageW: CGFloat? = stageQ.flatMap { $0.width > 0 ? $0.width : nil }
    let winW: CGFloat? = tilingEngine.mainMacStageWindow().flatMap { $0.frame.width > 0 ? $0.frame.width : nil }
    let scrW: CGFloat? = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.width
    let barWidthPt = Double(stageW ?? winW ?? scrW ?? 1440)
    let topPart = StageViewMath.topBarPartition(totalWidth: barWidthPt, isStage: viewMode == .stage, isOneCol: ribbonMaxColumns == 1, showQuota: showQuotaStrip, showMarquee: showActivityMarquee, quotaIsEmpty: runningDirectQuotaChips().isEmpty, hasMultiDisplay: availableDisplays.count > 1)
    let stateObj: [String: Any] = [
      "timestampMs": Date().timeIntervalSince1970 * 1000.0, "clockText": "", "viewMode": viewMode.rawValue, "activeEntityId": activeEntityId, "perimeterStageActive": perimeterStage.isActive, "spatialPeekEntityId": spatialPeekEntityId ?? "",
      "parkedWindowScreenRects": tilingEngine.parkedWindowScreenRects.mapValues { [$0.minX, $0.minY, $0.width, $0.height] }, "focusRailOrder": frozenFocusOrderIds, "ribbonIds": ribbonIds, "ribbonBaseOrderIds": ribbonBaseOrderIds, "ribbonPinnedIds": ribbonPinnedIds,
      "ribbonOrderedIds": vp.orderedIds, "ribbonFrozenIds": vp.frozenIds, "ribbonScrollableIds": vp.scrollableIds, "ribbonOffset": ribbonOffset, "ribbonDisplayedIds": ribbonDisplayedIds, "ribbonMaxColumns": ribbonMaxColumns, "ribbonEffectiveColumns": ribbonEffectiveColumns,
      "activeJournalCount": tilingEngine.activeJournalCount, "knownMinWidths": knownMinW, "verifiedMinWidthsByBundleId": [String: Int](), "stageSlotQuartz": [Int(slotQ.minX.rounded()), Int(slotQ.minY.rounded()), Int(slotQ.width.rounded()), Int(slotQ.height.rounded())],
      "tiledWindowIds": tilingEngine.tiledWindowIds, "lastTileTiming": tilingEngine.lastTileTimingReport, "columnGap": Int(StageLayout.columnGap), "columnGapPt": Int(StageLayout.columnGap), "drawerGap": Int(StageLayout.drawerGap), "drawerGapPt": Int(StageLayout.drawerGap),
      "outerPad": Int(StageLayout.outerPad), "barGap": Int(StageLayout.barGap), "lastSwitchLatencyMs": tilingEngine.lastSwitchLatencyMs, "autoAdoptedCount": perimeterStage.autoAdoptedCount, "adoptionCount": perimeterStage.autoAdoptedCount,
      "persistedCapabilityCount": tilingEngine.persistedCapabilityCount, "activeColumnIndex": perimeterStage.activeColumnIndex ?? -1, "lastAdoptedEntityId": perimeterStage.lastAdoptedEntityId ?? "", "topBarModeSwitchInRightGroup": topPart.modeSwitchInRightGroup,
      "topBarHasHorizontalOverflow": (topPart.rightGroupMaxX > topPart.totalWidth + 0.5) || (topPart.leftInfoMaxX > topPart.rightGroupX + 0.5), "capabilityBadgesByEntityId": capBadges, "onScreenGeometry": onScreenDebug, "foreignWindowsAboveBackdrop": foreignAboveBackdrop,
      "transcriptTurnsByEntity": transcriptSummary, "spatialDisplayStyle": spatialDisplayStyle.rawValue, "digestDebugSummary": digestService.lastDebugSummary, "activeStreamCount": captureService.streamPool.activeStreamCount, "curtainDockedEntityId": tilingEngine.tiledEntityId ?? "", "curtainParkedRect": parkedDbg,
      "mainWindowLevel": winDbg.level, "ignoresMouseEvents": winDbg.ignoresMouse, "theme": theme.rawValue, "themePreference": themePreference.rawValue, "syncAppsWithStageTheme": syncAppsWithStageTheme, "globalShortcutsEnabled": globalShortcutsEnabled,
      "quotaAccountsCount": quotaAccounts.filter(\.hasQuotaData).count, "directQuotaCount": directQuotaAccounts.filter(\.hasQuotaData).count, "directQuotaSources": Array(Set(directQuotaAccounts.map(\.source))).sorted(), "runningQuotaChipCount": runningDirectQuotaChips().count,
      "tokenSpeedByProvider": tokenSpeedByProvider.mapValues { Int($0.tokensPerSecond.rounded()) }, "quotaBarLayoutMode": quotaBarLayoutMode.rawValue, "quotaAllowAggregatorFallback": quotaAllowAggregatorFallback, "customQuotaDropCount": customQuotaDropCount, "quotaProviderBindingsCount": quotaProviderBindings.count,
      "hasNativeScreenAccess": captureService.hasNativeScreenAccess, "isAccessibilityAuthorized": isAccessibilityAuthorized, "magpieOnline": widgetsTelemetry.magpie.online, "magpieTodayRequests": widgetsTelemetry.magpie.todayRequests, "magpieRateLimitedCount": widgetsTelemetry.magpie.rateLimitedCount,
      "magpieQuotasCount": widgetsTelemetry.magpie.quotas.count, "magpieRoutesCount": widgetsTelemetry.magpie.routes.count, "flclashRunning": widgetsTelemetry.flclash.running, "flclashPrimaryGroup": widgetsTelemetry.flclash.primaryGroup, "flclashPrimaryNode": widgetsTelemetry.flclash.primaryNode,
      "flclashProxyDelayMs": widgetsTelemetry.flclash.proxyDelayMs ?? -1, "systemCpuPercent": widgetsTelemetry.systemPulse.cpuPercent, "systemUsedMemGB": widgetsTelemetry.systemPulse.usedMemoryGB, "spatialCards": spatialReport,
    ]
    let stateData = try? JSONSerialization.data(withJSONObject: stateObj, options: [.prettyPrinted])
    let stateURL = URL(fileURLWithPath: "/tmp/macstage-verify-state.json"), imgURL = URL(fileURLWithPath: "/tmp/macstage-ui-verify.jpg")
    try? FileManager.default.removeItem(at: imgURL); try? FileManager.default.removeItem(at: stateURL)
    let flushState = { if let stateData { try? stateData.write(to: stateURL) } }
    if !includeImage { flushState(); return }
    if perimeterStage.isActive {
      if let comp = perimeterStage.snapshotPerimeterStageComposite(tiledWindowIds: tilingEngine.tiledWindowIds) { Self.writeJPG(comp, to: imgURL, quality: 0.88) }
      flushState(); return
    }
    if CGPreflightScreenCaptureAccess() {
      Task { [weak self] in
        var wrote = false
        do {
          let shareable = try await LiveWindowCaptureService.sharedShareableContent(maxAgeSeconds: 0.2)
          guard let self, !self.hasShutDown else { return }
          if let mainWin = self.tilingEngine.mainMacStageWindow(), let selfWin = shareable.windows.first(where: { $0.windowID == UInt32(mainWin.windowNumber) }) {
            let fw = selfWin.frame.width.isFinite ? selfWin.frame.width : 1440
            let fh = selfWin.frame.height.isFinite ? selfWin.frame.height : 900
            let cfg = SCStreamConfiguration()
            cfg.width = max(1, min(4096, Int((fw * 2).rounded())))
            cfg.height = max(1, min(4096, Int((fh * 2).rounded())))
            cfg.scalesToFit = true; cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false
            let cg = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: selfWin), configuration: cfg)
            if let jpg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.88]) { try jpg.write(to: imgURL); wrote = true }
          }
        } catch { try? "\(Date()): \(error.localizedDescription)\n".write(to: URL(fileURLWithPath: "/tmp/macstage-dump-error.txt"), atomically: true, encoding: .utf8) }
        if !wrote {
          await MainActor.run { [weak self] in
            guard let self, !self.hasShutDown else { return }
            if let win = self.tilingEngine.mainMacStageWindow() { Self.fallbackCacheDisplayJPG(win: win, to: imgURL) }
          }
        }
        flushState()
      }
      return
    }
    if let win = tilingEngine.mainMacStageWindow() { Self.fallbackCacheDisplayJPG(win: win, to: imgURL) }; flushState()
  }
  private static func writeJPG(_ img: NSImage, to url: URL, quality: Double) { if let t = img.tiffRepresentation, let j = NSBitmapImageRep(data: t)?.representation(using: .jpeg, properties: [.compressionFactor: quality]) { try? j.write(to: url) } }
  private static func fallbackCacheDisplayJPG(win: NSWindow, to url: URL) {
    guard let cv = win.contentView, let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) else { return }
    cv.cacheDisplay(in: cv.bounds, to: rep); let img = NSImage(size: cv.bounds.size); img.addRepresentation(rep); writeJPG(img, to: url, quality: 0.86)
  }
}
#endif
