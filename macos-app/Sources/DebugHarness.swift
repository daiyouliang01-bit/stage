import Cocoa
import Foundation
import ScreenCaptureKit

// 开发构建专用的调试接口（./scripts/build.sh 默认带 -D MACSTAGE_DEBUG_HARNESS，--release 不带）。
//
// 1) /tmp 触发文件：每 200ms 轮询一次，存在即执行并删除。
//    switch-stage | switch-focus | switch-ribbon | switch-spatial    切换模式
//    select-entity      内容为实体 ID，等同点击该 App
//    spatial-peek       内容为实体 ID 时等同单击空间卡片放大；内容为 close 时收回
//    toggle-ribbon      内容为实体 ID，滚动包含该实体并聚焦
//    ribbon-scroll      内容为 front / offset:<n> / <delta>
//    ribbon-pin         内容为 clear / first:<id> / <id>
//    ribbon-reorder     内容为 <entityId>:<toIndex>
//    set-ribbon-cols    内容为 1、2 或 3
//    dump-request       导出 /tmp/macstage-verify-state.json（含 WindowServer 层级）与 /tmp/macstage-ui-verify.jpg；内容含 lite 时只导出 JSON
// 2) 自检导出不得使用整屏采集（会触发 TCC 弹窗），见 docs/decisions/0002-no-display-capture.md。
//
// 发布构建中以上全部不存在，避免本机任意进程通过 /tmp 文件操控 MacStage。

#if MACSTAGE_DEBUG_HARNESS
extension MissionStore {
  func startDebugCommandWatcher() {
    ipcWatcherTask?.cancel()
    ipcWatcherTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self {
          if FileManager.default.fileExists(atPath: "/tmp/macstage-switch-stage") {
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-switch-stage")
            self.setViewMode(.stage)
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-switch-focus") {
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-switch-focus")
            self.setRibbonMaxColumns(1)
            self.setViewMode(.stage)
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-switch-ribbon") {
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-switch-ribbon")
            if self.ribbonMaxColumns < 2 {
              self.setRibbonMaxColumns(2)
            }
            self.setViewMode(.stage)
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-switch-spatial") {
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-switch-spatial")
            self.setViewMode(.spatial)
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-ribbon-reorder") {
            let raw = (try? String(contentsOfFile: "/tmp/macstage-ribbon-reorder", encoding: .utf8))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-ribbon-reorder")
            let parts = raw.split(separator: ":", maxSplits: 1)
            if parts.count == 2, let idx = Int(parts[1]) {
              self.reorderRibbonEntity(id: String(parts[0]), toIndex: idx)
            }
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-set-ribbon-cols") {
            let raw = (try? String(contentsOfFile: "/tmp/macstage-set-ribbon-cols", encoding: .utf8))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-set-ribbon-cols")
            if let cols = Int(raw) {
              self.setRibbonMaxColumns(cols)
            }
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-ribbon-pin") {
            let raw = (try? String(contentsOfFile: "/tmp/macstage-ribbon-pin", encoding: .utf8))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-ribbon-pin")
            if raw == "clear" {
              self.clearPinnedRibbonEntities()
            } else if raw.hasPrefix("first:") {
              let eid = String(raw.dropFirst("first:".count))
              if !eid.isEmpty { self.pinRibbonEntityToFront(eid) }
            } else if !raw.isEmpty {
              self.togglePinRibbonEntity(raw)
            }
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-ribbon-scroll") {
            let raw = (try? String(contentsOfFile: "/tmp/macstage-ribbon-scroll", encoding: .utf8))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-ribbon-scroll")
            if raw == "front" {
              self.scrollRibbonToFront()
            } else if raw.hasPrefix("offset:"), let off = Int(raw.dropFirst("offset:".count)) {
              self.setRibbonOffset(off)
            } else if let delta = Int(raw) {
              self.scrollRibbon(delta: delta, silentAtEdge: true)
            }
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-toggle-ribbon") {
            let eid = (try? String(contentsOfFile: "/tmp/macstage-toggle-ribbon", encoding: .utf8))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-toggle-ribbon")
            if !eid.isEmpty { self.focusRibbonEntity(eid) }
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-select-entity") {
            let eid = (try? String(contentsOfFile: "/tmp/macstage-select-entity", encoding: .utf8))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-select-entity")
            if !eid.isEmpty {
              self.selectEntity(eid)
            }
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-spatial-peek") {
            let arg = (try? String(contentsOfFile: "/tmp/macstage-spatial-peek", encoding: .utf8))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-spatial-peek")
            if arg == "close" { self.closeSpatialPeek() } else if !arg.isEmpty { self.openSpatialPeek(arg) }
          }
          if FileManager.default.fileExists(atPath: "/tmp/macstage-dump-request") {
            let mode = (try? String(contentsOfFile: "/tmp/macstage-dump-request", encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(atPath: "/tmp/macstage-dump-request")
            self.exportSelfVerificationSnapshot(includeImage: !mode.contains("lite"))
          }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
      }
    }
  }

  // MARK: - Zero-Popup Self-Verification Exporter
  func exportSelfVerificationSnapshot(includeImage: Bool = true) {
    var spatialReport: [[String: Any]] = []
    var transcriptSummary: [String: Int] = [:]
    for ent in spatialVisibleEntities() {
      let rect = spatialRects[ent.id]
      let roi = effectiveCropROI(for: ent)
      let winSize = captureService.windowSizesByEntityId[ent.id]
      let digest = digestService.digest(for: ent.id)
      let snap = transcriptService.snapshot(for: ent.id)
      let incomingCount = digest?.items.filter { $0.role == .incoming }.count ?? 0
      let outgoingCount = digest?.items.filter { $0.role == .outgoing }.count ?? 0
      let appSnap = appCardService.snapshot(for: ent.id)
      let appItemsCount = appSnap.map { max($0.files.count, $0.items.count) + ($0.monospacedBody != nil ? 1 : 0) } ?? 0
      let txCount = snap?.turns.count ?? 0
      if txCount > 0 { transcriptSummary[ent.id] = txCount }
      spatialReport.append([
        "id": ent.id,
        "name": ent.name,
        "windowCount": ent.windowCount,
        "headerTitle": snap?.availableSessions.first(where: { $0.id == snap?.activeSessionId })?.title ?? appSnap?.headerTitle ?? digest?.headerTitle ?? "",
        "roi": ["x": roi.x, "y": roi.y, "width": roi.width, "height": roi.height],
        "roiAspect": effectiveROIAspect(for: ent),
        "winWidth": Double(winSize?.width ?? 0),
        "winHeight": Double(winSize?.height ?? 0),
        "cardWidth": rect?.width ?? 0,
        "cardHeight": rect?.height ?? 0,
        "hasLiveFrame": (captureService.layerHost(for: ent.id).latestContents != nil),
        "isLiveMode": isSpatialCardLive(ent.id),
        "transcriptTurnCount": txCount,
        "appCardFlavor": appSnap?.flavor.rawValue ?? "",
        "appCardItemsCount": appItemsCount,
        "digestLineCount": digest?.items.count ?? 0,
        "incomingCount": incomingCount,
        "outgoingCount": outgoingCount,
      ])
    }

    let winDbg = tilingEngine.currentMainWindowDebugState()
    let parkedDbg: String = {
      if let did = tilingEngine.tiledEntityId,
         let pr = tilingEngine.parkedWindowScreenRects[did] {
        return "\(Int(pr.minX)),\(Int(pr.minY)),\(Int(pr.width))x\(Int(pr.height))"
      }
      return ""
    }()
    var onScreenWindowsDebug: [[String: Any]] = []
    var foreignAboveBackdrop: [[String: Any]] = []
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
      let tiledSet = Set(tilingEngine.tiledWindowIds)
      let stagePids = Set(tiledWindowEntitiesForDebug().map(\.pid))
      var seenBackdropL0 = false
      for info in list {
        let owner = (info[kCGWindowOwnerName as String] as? String) ?? ""
        let wid = (info[kCGWindowNumber as String] as? Int) ?? 0
        let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
        let ownerPid = (info[kCGWindowOwnerPID as String] as? Int) ?? 0
        let b = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let bw = Int((b["Width"] as? Double) ?? 0)
        let bh = Int((b["Height"] as? Double) ?? 0)
        if owner == "MacStage" || tiledSet.contains(wid) {
          onScreenWindowsDebug.append([
            "owner": owner,
            "wid": wid,
            "layer": layer,
            "x": Int((b["X"] as? Double) ?? 0),
            "y": Int((b["Y"] as? Double) ?? 0),
            "width": bw,
            "height": bh,
          ])
          if owner == "MacStage" && layer == 0 && bw > 600 {
            seenBackdropL0 = true
          }
          continue
        }
        if perimeterStage.isActive && !seenBackdropL0 && layer == 0 {
          let isQuickLook = owner.localizedCaseInsensitiveContains("QuickLook")
          let isTiledBubble = stagePids.contains(ownerPid) &&
            (bw < Int(StageLayout.minManageableWindowWidth) || bh < Int(StageLayout.minManageableWindowHeight))
          if !isQuickLook && !isTiledBubble && bw >= 60 && bh >= 20 {
            foreignAboveBackdrop.append([
              "owner": owner,
              "wid": wid,
              "x": Int((b["X"] as? Double) ?? 0),
              "y": Int((b["Y"] as? Double) ?? 0),
              "width": bw,
              "height": bh,
            ])
          }
        }
      }
    }

    let stateObj: [String: Any] = [
      "timestampMs": Date().timeIntervalSince1970 * 1000.0,
      "clockText": clockText,
      "viewMode": viewMode.rawValue,
      "activeEntityId": activeEntityId,
      "perimeterStageActive": perimeterStage.isActive,
      "spatialPeekEntityId": spatialPeekEntityId ?? "",
      "parkedWindowScreenRects": tilingEngine.parkedWindowScreenRects.mapValues { [$0.minX, $0.minY, $0.width, $0.height] },
      "focusRailOrder": frozenFocusOrderIds,
      "ribbonIds": ribbonIds,
      "ribbonBaseOrderIds": ribbonBaseOrderIds,
      "ribbonPinnedIds": ribbonPinnedIds,
      "ribbonOrderedIds": ribbonViewport().orderedIds,
      "ribbonFrozenIds": ribbonViewport().frozenIds,
      "ribbonScrollableIds": ribbonViewport().scrollableIds,
      "ribbonOffset": ribbonOffset,
      "ribbonDisplayedIds": ribbonDisplayedIds,
      "ribbonMaxColumns": ribbonMaxColumns,
      "ribbonEffectiveColumns": ribbonEffectiveColumns,
      "activeJournalCount": tilingEngine.activeJournalCount,
      "knownMinWidths": Dictionary(
        ribbonWindowedEntities().compactMap { ent -> (String, Int)? in
          let w = tilingEngine.knownMinWidth(for: ent)
          return w > 0 ? (ent.id, Int(w.rounded())) : nil
        },
        uniquingKeysWith: { a, _ in a }
      ),
      "verifiedMinWidthsByBundleId": tilingEngine.verifiedMinWidthByBundleId.mapValues { Int($0.rounded()) },
      "stageSlotQuartz": [
        Int(perimeterStage.lastStageSlotQuartzRect.minX.rounded()),
        Int(perimeterStage.lastStageSlotQuartzRect.minY.rounded()),
        Int(perimeterStage.lastStageSlotQuartzRect.width.rounded()),
        Int(perimeterStage.lastStageSlotQuartzRect.height.rounded()),
      ],
      "tiledWindowIds": tilingEngine.tiledWindowIds,
      "lastTileTiming": tilingEngine.lastTileTimingReport,
      "onScreenGeometry": onScreenWindowsDebug,
      "foreignWindowsAboveBackdrop": foreignAboveBackdrop,
      "transcriptTurnsByEntity": transcriptSummary,
      "spatialDisplayStyle": spatialDisplayStyle.rawValue,
      "digestDebugSummary": digestService.lastDebugSummary,
      "activeStreamCount": captureService.streamPool.activeStreamCount,
      "curtainDockedEntityId": tilingEngine.tiledEntityId ?? "",
      "curtainParkedRect": parkedDbg,
      "mainWindowLevel": winDbg.level,
      "ignoresMouseEvents": winDbg.ignoresMouse,
      "theme": theme.rawValue,
      "themePreference": themePreference.rawValue,
      "syncAppsWithStageTheme": syncAppsWithStageTheme,
      "globalShortcutsEnabled": globalShortcutsEnabled,
      "quotaAccountsCount": quotaAccounts.filter(\.hasQuotaData).count,
      "directQuotaCount": directQuotaAccounts.filter(\.hasQuotaData).count,
      "directQuotaSources": Array(Set(directQuotaAccounts.map(\.source))).sorted(),
      "runningQuotaChipCount": runningDirectQuotaChips().count,
      "tokenSpeedByProvider": tokenSpeedByProvider.mapValues { Int($0.tokensPerSecond.rounded()) },
      "quotaBarLayoutMode": quotaBarLayoutMode.rawValue,
      "quotaAllowAggregatorFallback": quotaAllowAggregatorFallback,
      "customQuotaDropCount": customQuotaDropCount,
      "quotaProviderBindingsCount": quotaProviderBindings.count,
      "hasNativeScreenAccess": captureService.hasNativeScreenAccess,
      "isAccessibilityAuthorized": isAccessibilityAuthorized,
      "magpieOnline": widgetsTelemetry.magpie.online,
      "magpieTodayRequests": widgetsTelemetry.magpie.todayRequests,
      "magpieRateLimitedCount": widgetsTelemetry.magpie.rateLimitedCount,
      "magpieQuotasCount": widgetsTelemetry.magpie.quotas.count,
      "magpieRoutesCount": widgetsTelemetry.magpie.routes.count,
      "flclashRunning": widgetsTelemetry.flclash.running,
      "flclashPrimaryGroup": widgetsTelemetry.flclash.primaryGroup,
      "flclashPrimaryNode": widgetsTelemetry.flclash.primaryNode,
      "flclashProxyDelayMs": widgetsTelemetry.flclash.proxyDelayMs ?? -1,
      "systemCpuPercent": widgetsTelemetry.systemPulse.cpuPercent,
      "systemUsedMemGB": widgetsTelemetry.systemPulse.usedMemoryGB,
      "spatialCards": spatialReport,
    ]
    let stateData = try? JSONSerialization.data(withJSONObject: stateObj, options: [.prettyPrinted])
    let stateURL = URL(fileURLWithPath: "/tmp/macstage-verify-state.json")
    let imgURL = URL(fileURLWithPath: "/tmp/macstage-ui-verify.jpg")
    try? FileManager.default.removeItem(at: imgURL)
    try? FileManager.default.removeItem(at: stateURL)

    // lite 模式：只写状态，不做主线程合成截图（测延迟时避免干扰主线程）
    if !includeImage {
      if let stateData { try? stateData.write(to: stateURL) }
      return
    }
    // Never call SCContentFilter(display:) during verification (triggers system Screen & Audio TCC prompts after re-sign);
    // in Perimeter mode, composite all MacStage panels + OS slot geometry via cacheDisplay, and in Spatial capture selfWin directly.
    if perimeterStage.isActive {
      if let comp = perimeterStage.snapshotPerimeterStageComposite(tiledWindowIds: tilingEngine.tiledWindowIds),
         let tiff = comp.tiffRepresentation,
         let bitmap = NSBitmapImageRep(data: tiff),
         let jpg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.88]) {
        try? jpg.write(to: imgURL)
      }
      if let stateData {
        try? stateData.write(to: stateURL)
      }
      return
    }

    if CGPreflightScreenCaptureAccess() {
      Task {
        var wroteImg = false
        do {
          let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
          if let mainWin = tilingEngine.mainMacStageWindow() {
            let targetWinNumber = UInt32(mainWin.windowNumber)
            if let selfWin = shareable.windows.first(where: { $0.windowID == targetWinNumber }) {
              let filter = SCContentFilter(desktopIndependentWindow: selfWin)
              let cfg = SCStreamConfiguration()
              cfg.width = Int(selfWin.frame.width * 2.0)
              cfg.height = Int(selfWin.frame.height * 2.0)
              cfg.scalesToFit = true
              cfg.pixelFormat = kCVPixelFormatType_32BGRA
              cfg.showsCursor = false
              let cgImg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
              let rep = NSBitmapImageRep(cgImage: cgImg)
              if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88]) {
                try jpg.write(to: imgURL)
                wroteImg = true
              }
            }
          }
        } catch {
          try? "\(Date()): \(error.localizedDescription)\n".write(
            to: URL(fileURLWithPath: "/tmp/macstage-dump-error.txt"),
            atomically: true,
            encoding: .utf8
          )
        }
        if !wroteImg {
          await MainActor.run {
            if let win = tilingEngine.mainMacStageWindow() {
              Self.fallbackCacheDisplayJPG(win: win)
            }
          }
        }
        if let stateData {
          try? stateData.write(to: stateURL)
        }
      }
      return
    }

    if let win = tilingEngine.mainMacStageWindow() {
      Self.fallbackCacheDisplayJPG(win: win)
    }
    if let stateData {
      try? stateData.write(to: stateURL)
    }
  }

  private func tiledWindowEntitiesForDebug() -> [StageEntity] {
    let ids = Set(ribbonDisplayedIds).union([tilingEngine.tiledEntityId].compactMap { $0 })
    return entities.filter { ids.contains($0.id) }
  }

  private static func fallbackCacheDisplayJPG(win: NSWindow) {
    guard let contentView = win.contentView else { return }
    let bounds = contentView.bounds
    if let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) {
      contentView.cacheDisplay(in: bounds, to: rep)
      let img = NSImage(size: bounds.size)
      img.addRepresentation(rep)
      if let tiff = img.tiffRepresentation,
         let bitmap = NSBitmapImageRep(data: tiff),
         let jpg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.86]) {
        try? jpg.write(to: URL(fileURLWithPath: "/tmp/macstage-ui-verify.jpg"))
      }
    }
  }
}
#endif
