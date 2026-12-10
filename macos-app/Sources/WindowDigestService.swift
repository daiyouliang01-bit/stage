import Cocoa
import os
import ScreenCaptureKit
import Vision

private struct DigestSendableBox<T>: @unchecked Sendable { let value: T }

@MainActor
final class WindowDigestService: ObservableObject {
  struct OCRTextBlock: Equatable, Sendable { let text: String; let minX, maxX, midYTop, minYTop, maxYTop: CGFloat }
  @Published var digestsByEntityId: [String: WindowDigestSnapshot] = [:]
  private(set) var lastDebugSummary = "init"
  private var lastHashById: [String: UInt64] = [:], lastOCRAtById: [String: TimeInterval] = [:], backoffUntil: [String: TimeInterval] = [:]
  private var specs: [(entity: StageEntity, roi: CropROI)] = []
  private var loopTask: Task<Void, Never>?, immediateTask: Task<Void, Never>?
  private var isStarted = false, isScanning = false, pendingRefresh = false, wasActive = false, isSystemSuspended = false, warmupCursor: Int?
  private var globalBackoffUntil: TimeInterval = 0
  nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []

  private nonisolated static let ocrMinIntervalSeconds: TimeInterval = 6.0
  private nonisolated static let trailingGlyphRe = try? NSRegularExpression(pattern: "\\s*[日口回品目+]+[,，、\\s]*G[:：]?$")
  private nonisolated static let globalNoise = ["在本次会话中表现如何", "差一般好", "差 一般 好", "按 enter", "shift+enter", "@引用", "/选择操作", "跳过权限确认", "加入队列", "已使用", "自动压缩阈值", "使用限额", "消耗的使用限额", "mcp 工具", "新建会话", "powertools", "任务进度", "子智能体", "后台任务", "press enter", "type a message", "write a message", "send a message", "rate this response", "new chat", "new session", "mcp tools", "background tasks", "auto-compact", "skip permissions", "enter full screen", "exit full screen", "windowsharingsessionbutton"]
  private nonisolated static let exactChrome: Set<String> = ["window", "close", "minimize", "zoom", "full screen", "toolbar", "title bar", "scroll bar", "关闭", "最小化", "缩放", "全屏幕", "工具栏", "标题栏"]
  private nonisolated static let chatNoise: Set<String> = ["发送", "按住说话", "长按鼠标", "语音输入", "长按鼠标 语音输入", "以下为新消息", "以上为历史消息", "引用", "send", "hold to talk", "voice message", "new messages", "unread messages", "reply", "quote", "forward"]
  private nonisolated static let pureSymbols: Set<String> = ["+", "-", "·", "•", "|", ">", "<", "...", "×"]
  private nonisolated static let tsKeywords = ["昨天", "前天", "今天", "星期", "周一", "周二", "周三", "周四", "周五", "周六", "周日", "消息", "刚刚", "上午", "下午", "today", "yesterday", "just now", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", " am", " pm", "am ", "pm ", "ago", "jan ", "feb ", "mar ", "apr ", "may ", "jun ", "jul ", "aug ", "sep ", "oct ", "nov ", "dec "]

  deinit {
    workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
  }

  func start() {
    isStarted = true
    if workspaceObservers.isEmpty {
      let ws = NSWorkspace.shared.notificationCenter
      let suspendNames: [NSNotification.Name] = [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
      let resumeNames: [NSNotification.Name] = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]
      workspaceObservers = suspendNames.map { n in
        ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.isSystemSuspended = true; self?.immediateTask?.cancel(); self?.immediateTask = nil }
        }
      } + resumeNames.map { n in
        ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.isSystemSuspended = false; self?.globalBackoffUntil = 0 }
        }
      }
    }
    syncLoop()
  }

  func stop() {
    isStarted = false; loopTask?.cancel(); loopTask = nil; immediateTask?.cancel(); immediateTask = nil
    workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; workspaceObservers.removeAll()
  }

  func digest(for entityId: String) -> WindowDigestSnapshot? { digestsByEntityId[entityId] }

  func refreshImmediate(for entityId: String) {
    lastHashById.removeValue(forKey: entityId); lastOCRAtById.removeValue(forKey: entityId); backoffUntil.removeValue(forKey: entityId)
    guard isStarted, !isSystemSuspended, !specs.isEmpty else { return }
    let cur = specs
    immediateTask?.cancel()
    immediateTask = Task { [weak self] in await self?.refreshOnce(specs: cur) }
  }

  private func syncLoop() {
    guard isStarted && !specs.isEmpty else { loopTask?.cancel(); loopTask = nil; return }
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { break }
        let active = NSApp.isActive && !self.isSystemSuspended
        if !self.specs.isEmpty, active {
          if !self.wasActive { self.warmupCursor = 0 }
          if let c = self.warmupCursor {
            let b = Array(self.specs.dropFirst(c).prefix(2))
            if !b.isEmpty { await self.refreshOnce(specs: b) }
            self.warmupCursor = (c + 2 < self.specs.count) ? c + 2 : nil
          } else {
            await self.refreshOnce(specs: self.specs)
          }
        }
        self.wasActive = active
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(self.warmupCursor != nil ? 700_000_000 : 2_600_000_000))
      }
    }
  }

  func updateSpecs(_ next: [(entity: StageEntity, roi: CropROI)]) {
    let oldRoi = Dictionary(specs.map { ($0.entity.id, $0.roi) }, uniquingKeysWith: { a, _ in a }), live = Set(next.map(\.entity.id))
    let changed = next.count != specs.count || zip(next, specs).contains { $0.entity.id != $1.entity.id || $0.roi != $1.roi }
    for it in next where oldRoi[it.entity.id] != it.roi {
      lastHashById.removeValue(forKey: it.entity.id); lastOCRAtById.removeValue(forKey: it.entity.id)
    }
    lastHashById = lastHashById.filter { live.contains($0.key) }
    lastOCRAtById = lastOCRAtById.filter { live.contains($0.key) }
    backoffUntil = backoffUntil.filter { live.contains($0.key) }
    for k in Array(digestsByEntityId.keys) where !live.contains(k) { digestsByEntityId.removeValue(forKey: k) }
    specs = next; syncLoop()
    if changed && isStarted && !isSystemSuspended && !next.isEmpty && NSApp.isActive {
      immediateTask?.cancel()
      immediateTask = Task { [weak self] in await self?.refreshOnce(specs: next) }
    }
  }

  nonisolated static func isWeChatEntity(bundleId: String, name: String) -> Bool {
    let bid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); if bid == BundleID.wechat.lowercased() { return true }; if !bid.isEmpty { return false }
    let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return n == "微信" || n == "wechat"
  }
  nonisolated static func sortOCRBlocks(_ blocks: [OCRTextBlock], rowBand: CGFloat = 0.017) -> [OCRTextBlock] {
    guard blocks.count > 1 else { return blocks }; let band = (rowBand.isFinite && rowBand >= 0) ? rowBand : 0.017
    func f(_ v: CGFloat) -> CGFloat { v.isFinite ? v : .greatestFiniteMagnitude }
    func cmp(_ a: OCRTextBlock, _ b: OCRTextBlock, _ y1: Bool) -> Bool {
      let (p1, p2) = y1 ? (f(a.midYTop), f(b.midYTop)) : (f(a.minX), f(b.minX)); if p1 != p2 { return p1 < p2 }
      let (s1, s2) = y1 ? (f(a.minX), f(b.minX)) : (f(a.midYTop), f(b.midYTop)); return s1 != s2 ? s1 < s2 : (f(a.maxX) != f(b.maxX) ? f(a.maxX) < f(b.maxX) : a.text < b.text)
    }
    let yOrd = blocks.sorted { cmp($0, $1, true) }; var out: [OCRTextBlock] = []; out.reserveCapacity(yOrd.count); var i = 0
    while i < yOrd.count { let a = f(yOrd[i].midYTop); var j = i + 1; while j < yOrd.count && abs(f(yOrd[j].midYTop) - a) <= band { j += 1 }; out.append(contentsOf: (j - i == 1) ? [yOrd[i]] : yOrd[i..<j].sorted { cmp($0, $1, false) }); i = j }
    return out
  }
  nonisolated static func isOCRFragment(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines); if s.isEmpty { return true }
    if s.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }) { return false }
    if !s.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { return true }
    let c = s.replacingOccurrences(of: " ", with: ""); return c.count <= 3 && !(["ok", "hi", "yes", "no"].contains(c.lowercased()) || (c.count >= 2 && c.allSatisfy(\.isNumber)))
  }
  nonisolated static func isBoilerplateNoise(_ raw: String, isChat: Bool, isAgent: Bool) -> Bool {
    let l = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if l.isEmpty || exactChrome.contains(l) || globalNoise.contains(where: l.contains) { return true }
    if isAgent && (l.hasPrefix("当前额度") || l.contains("gemini 5h") || l.contains("claude/gpt 5h")) { return true }
    return isChat && (chatNoise.contains(l) || l.hasPrefix("长按鼠标") || (l.count <= 2 && pureSymbols.contains(l)))
  }
  nonisolated static func isChatTimestamp(_ text: String, minX: CGFloat, maxX: CGFloat) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty, t.count <= 26, minX.isFinite, maxX.isFinite, minX > 0.22, maxX < 0.78 else { return false }
    let l = t.lowercased(), dig = l.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) })
    return (dig && (l.contains(":") || l.contains("：") || l.hasSuffix("am") || l.hasSuffix("pm"))) || tsKeywords.contains(where: l.contains)
  }

  private nonisolated static func captureWindowImageWithHardTimeout(window: SCWindow, config: SCStreamConfiguration, timeoutSeconds: Double = 2.2) async -> CGImage? {
    let winBox = DigestSendableBox(value: window), cfgBox = DigestSendableBox(value: config)
    let box: DigestSendableBox<CGImage?> = await withCheckedContinuation { cont in
      let settled = OSAllocatedUnfairLock(initialState: false)
      let finish: @Sendable (CGImage?) -> Void = { img in
        guard settled.withLock({ if $0 { return false }; $0 = true; return true }) else { return }
        cont.resume(returning: DigestSendableBox(value: img))
      }
      Task.detached(priority: .utility) {
        let filter = SCContentFilter(desktopIndependentWindow: winBox.value)
        let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfgBox.value)
        finish(img)
      }
      Task.detached(priority: .utility) {
        try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeoutSeconds) * 1_000_000_000))
        finish(nil)
      }
    }
    return box.value
  }

  private func refreshOnce(specs targetBatch: [(entity: StageEntity, roi: CropROI)]) async {
    guard isStarted, !isSystemSuspended, !targetBatch.isEmpty else { return }
    if ProcessInfo.processInfo.systemUptime < globalBackoffUntil { return }
    if isScanning { pendingRefresh = true; return }
    guard CGPreflightScreenCaptureAccess() else { lastDebugSummary = "no_screen_auth"; return }
    isScanning = true; defer { isScanning = false }
    var batch = targetBatch
    while !Task.isCancelled && isStarted && !isSystemSuspended && !batch.isEmpty {
      pendingRefresh = false
      await performScanBatch(batch)
      guard pendingRefresh, isStarted, !isSystemSuspended, !specs.isEmpty else { break }
      batch = specs
    }
  }

  private func performScanBatch(_ batch: [(entity: StageEntity, roi: CropROI)]) async {
    do {
      let wins = try await LiveWindowCaptureService.sharedShareableContent().windows.filter {
        $0.owningApplication?.bundleIdentifier != BundleID.macStage && $0.frame.width >= 160 && $0.frame.height >= 120 && $0.windowLayer == 0
      }
      guard !Task.isCancelled, isStarted, !isSystemSuspended else { return }
      var notes = ["wins=\(wins.count),specs=\(batch.count)"]
      for (ent, rawRoi) in batch {
        guard !Task.isCancelled, isStarted, !isSystemSuspended else { return }
        guard specs.contains(where: { $0.entity.id == ent.id }) else { continue }
        let now = ProcessInfo.processInfo.systemUptime
        if let bo = backoffUntil[ent.id], bo > now { continue }
        if digestsByEntityId[ent.id] != nil, let lastOCR = lastOCRAtById[ent.id], (now - lastOCR) < Self.ocrMinIntervalSeconds { continue }
        guard let win = SCWindowMatcher.match(entity: ent, in: wins) else { continue }
        let wf = win.frame
        guard wf.width.isFinite, wf.height.isFinite, wf.width >= 160, wf.height >= 120 else { continue }
        let isWC = Self.isWeChatEntity(bundleId: ent.bundleId, name: ent.name)
        let roi = ((isWC && rawRoi == .full) ? (wf.width >= 580 ? CropROI(x: 0.34, y: 0.06, width: 0.66, height: 0.66) : CropROI(x: 0, y: 0.06, width: 1, height: 0.66)) : rawRoi).clamped()
        let full = CGRect(origin: .zero, size: wf.size)
        let clip = full.intersection(CGRect(x: roi.x * wf.width, y: roi.y * wf.height, width: roi.width * wf.width, height: roi.height * wf.height))
        guard clip.width >= 80, clip.height >= 60 else { continue }

        let cfg = SCStreamConfiguration()
        if roi != .full && clip != full { cfg.sourceRect = clip }
        var outW = min(1040.0, max(480.0, clip.width * 1.45))
        var outH = outW * (clip.height / max(1.0, clip.width))
        if outH > 1600.0 { outH = 1600.0; outW = max(240.0, outH * (clip.width / max(1.0, clip.height))) }
        cfg.width = max(240, min(1040, Int(outW.rounded())))
        cfg.height = max(200, min(1600, Int(outH.rounded())))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false

        guard let cgImg = await Self.captureWindowImageWithHardTimeout(window: win, config: cfg, timeoutSeconds: 2.2) else {
          backoffUntil[ent.id] = ProcessInfo.processInfo.systemUptime + 20.0
          continue
        }
        guard !Task.isCancelled, isStarted, !isSystemSuspended, specs.contains(where: { $0.entity.id == ent.id }) else { return }
        backoffUntil.removeValue(forKey: ent.id)
        let prevHash = lastHashById[ent.id], hasOld = digestsByEntityId[ent.id] != nil
        let imgBox = DigestSendableBox(value: cgImg)
        let (h, ext) = await Task.detached(priority: .utility) {
          autoreleasepool {
            let h = Self.samplePixelHash(imgBox.value)
            return (prevHash == h && hasOld) ? (h, nil) : (h, Self.extractDigest(from: imgBox.value, entity: ent))
          }
        }.value
        guard !Task.isCancelled, isStarted, !isSystemSuspended, specs.contains(where: { $0.entity.id == ent.id }) else { return }
        lastHashById[ent.id] = h
        if ext != nil { lastOCRAtById[ent.id] = ProcessInfo.processInfo.systemUptime }
        if let ext, !(digestsByEntityId[ent.id].map { $0.headerTitle == ext.headerTitle && $0.hasVisualMediaHint == ext.hasVisualMediaHint && $0.items == ext.items } ?? false) {
          notes.append("\(ent.name):items=\(ext.items.count)"); digestsByEntityId[ent.id] = ext
        }
      }
      lastDebugSummary = notes.joined(separator: " | ")
    } catch {
      globalBackoffUntil = ProcessInfo.processInfo.systemUptime + (LiveWindowCaptureService.isPermissionDeniedError(error) ? 15.0 : 5.0)
      lastDebugSummary = "scShareErr:\(error.localizedDescription)"
    }
  }

  private nonisolated static func samplePixelHash(_ img: CGImage) -> UInt64 {
    var buf = [UInt8](repeating: 0, count: 16 * 16 * 4)
    let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
      guard let base = ptr.baseAddress,
            let ctx = CGContext(data: base, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      ctx.interpolationQuality = .low; ctx.draw(img, in: CGRect(x: 0, y: 0, width: 16, height: 16)); return true
    }
    guard ok else { return UInt64(img.width * 31 + img.height) }
    var h: UInt64 = 14_695_981_039_346_656_037
    for i in stride(from: 0, to: buf.count, by: 4) { h ^= UInt64((UInt16(buf[i]) + UInt16(buf[i + 1]) + UInt16(buf[i + 2])) / 16); h &*= 1_099_511_628_211 }
    return h
  }

  private nonisolated static func stripGlyph(_ s: String) -> String {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines), p = t.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
    guard p.count == 2, p[0].count == 1 else { return t }; let h = String(p[0]), c = h.unicodeScalars.first?.value ?? 0
    return ((65...90).contains(c) || (97...122).contains(c) || ["品", "口", "回", "日", "目", "+", "•", "·"].contains(h)) ? String(p[1]).trimmingCharacters(in: .whitespacesAndNewlines) : t
  }

  private nonisolated static func compactCopy(_ img: CGImage, maxWidth: Int = 360) -> CGImage? {
    let srcW = img.width, srcH = img.height
    guard srcW > 0, srcH > 0 else { return nil }
    let tw = min(maxWidth, srcW), th = max(1, Int((Double(tw) * Double(srcH) / Double(srcW)).rounded()))
    guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: tw * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    ctx.interpolationQuality = .medium; ctx.draw(img, in: CGRect(x: 0, y: 0, width: tw, height: th))
    return ctx.makeImage()
  }

  private nonisolated static func sampleVariance(in img: CGImage, y0: CGFloat, y1: CGFloat) -> CGImage? {
    guard y1 - y0 >= 0.16 else { return nil }; let w = CGFloat(img.width), h = CGFloat(img.height)
    let crop = CGRect(x: w * 0.1, y: h * max(0, y0 + 0.015), width: w * 0.8, height: h * max(0.08, y1 - y0 - 0.03)).intersection(CGRect(x: 0, y: 0, width: w, height: h))
    guard crop.width >= 60, crop.height >= 60, let sub = img.cropping(to: crop), let ctx = CGContext(data: nil, width: 20, height: 12, bitsPerComponent: 8, bytesPerRow: 80, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.interpolationQuality = .low; ctx.draw(sub, in: CGRect(x: 0, y: 0, width: 20, height: 12)); guard let data = ctx.data else { return nil }
    let ptr = data.assumingMemoryBound(to: UInt8.self); var lo = 255, hi = 0, diffs = 0, prev = -1
    for i in stride(from: 0, to: 960, by: 4) { let l = (Int(ptr[i]) + Int(ptr[i + 1]) + Int(ptr[i + 2])) / 3; lo = min(lo, l); hi = max(hi, l); if prev >= 0 && abs(l - prev) > 18 { diffs += 1 }; prev = l }
    return (hi - lo > 54 && diffs >= 18) ? compactCopy(sub, maxWidth: 360) : nil
  }

  private nonisolated static func extractDigest(from img: CGImage, entity: StageEntity) -> WindowDigestSnapshot {
    let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate; req.recognitionLanguages = ["zh-Hans", "en-US"]; req.usesLanguageCorrection = false; req.minimumTextHeight = 0.015
    let handler = VNImageRequestHandler(cgImage: img, options: [:]); do { try handler.perform([req]) } catch { req.recognitionLevel = .fast; try? handler.perform([req]) }
    struct Row { var text: String; var minX, maxX, yTop, minYTop, maxYTop: CGFloat }
    struct Bubble { var role: DigestLineItem.Role; var text: String; var minYTop, maxYTop: CGFloat }
    let blocks: [OCRTextBlock] = (req.results ?? []).compactMap { o in guard let s = o.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }; let bb = o.boundingBox; return OCRTextBlock(text: s, minX: bb.minX, maxX: bb.maxX, midYTop: 1 - bb.midY, minYTop: 1 - bb.maxY, maxYTop: 1 - bb.minY) }
    var rows: [Row] = []
    for b in sortOCRBlocks(blocks) {
      if let i = rows.indices.last, abs(rows[i].yTop - b.midYTop) <= 0.017, b.minX - rows[i].maxX < 0.09 { let p = rows[i]; rows[i] = Row(text: "\(p.text) \(b.text)", minX: min(p.minX, b.minX), maxX: max(p.maxX, b.maxX), yTop: (p.yTop + b.midYTop) * 0.5, minYTop: min(p.minYTop, b.minYTop), maxYTop: max(p.maxYTop, b.maxYTop)) } else { rows.append(Row(text: b.text, minX: b.minX, maxX: b.maxX, yTop: b.midYTop, minYTop: b.minYTop, maxYTop: b.maxYTop)) }
    }
    let isChat = AppProfile.isSelfDrawnChatApp(bundleId: entity.bundleId, name: entity.name), isAgent = entity.kind == .agent
    var header = entity.windowTitle.isEmpty ? entity.name : entity.windowTitle, items: [DigestLineItem] = []
    func push(_ list: inout [Bubble], _ role: DigestLineItem.Role, _ txt: String, _ r: Row, gap: CGFloat, cap: Int) {
      if (role == .incoming || role == .outgoing), let i = list.indices.last, list[i].role == role, r.minYTop - list[i].maxYTop < gap, list[i].text.count + txt.count <= cap { list[i].text += "\n" + txt; list[i].maxYTop = max(list[i].maxYTop, r.maxYTop) } else { list.append(Bubble(role: role, text: txt, minYTop: r.minYTop, maxYTop: r.maxYTop)) }
    }
    if isChat {
      if let top = rows.first(where: { $0.yTop < 0.14 && $0.minX < 0.65 && $0.text.count >= 2 && !$0.text.allSatisfy({ $0 == "·" || $0 == "-" }) }) {
        var c = stripGlyph(top.text); if let re = trailingGlyphRe { c = re.stringByReplacingMatches(in: c, range: NSRange(c.startIndex..., in: c), withTemplate: "") }
        c = c.trimmingCharacters(in: .whitespacesAndNewlines); if !c.isEmpty && !((4...5).contains(c.count) && (c.contains(":") || c.contains("：")) && c.allSatisfy { $0 == ":" || $0 == "：" || $0.isNumber }) { header = c }
      }
      var groups: [Bubble] = [], prevBot: CGFloat = 0.11, imgIdx = 0, seen: [String: Int] = [:]
      for r in rows where r.yTop >= 0.14 && r.yTop <= 0.89 && !isBoilerplateNoise(r.text, isChat: true, isAgent: false) && !isOCRFragment(r.text) {
        let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { continue }
        push(&groups, Self.isChatTimestamp(t, minX: r.minX, maxX: r.maxX) ? .timestamp : ((r.minX >= 0.34 && (r.maxX >= 0.76 || (r.minX + r.maxX) * 0.5 >= 0.54)) ? .outgoing : .incoming), t, r, gap: 0.036, cap: 240)
      }
      let addImg = { (sub: CGImage) in items.append(DigestLineItem(id: "d-img-\(imgIdx)", role: .incoming, text: "[图片消息]", inlineImage: NSImage(cgImage: sub, size: NSSize(width: max(1, sub.width / 2), height: max(1, sub.height / 2))))); imgIdx += 1 }
      for g in groups.suffix(14) { if let sub = sampleVariance(in: img, y0: prevBot, y1: g.minYTop) { addImg(sub) }; let k = "\(g.role)-\(g.text)", dup = seen[k, default: 0]; seen[k] = dup + 1; items.append(DigestLineItem(id: "d-\(TranscriptIncrementalHelper.stableHashHex(k))-\(dup)", role: g.role, text: g.text)); imgIdx += 1; prevBot = g.maxYTop }
      if prevBot < 0.76, let sub = sampleVariance(in: img, y0: prevBot, y1: 0.94) { addImg(sub) }
    } else if isAgent {
      if let top = rows.first(where: { $0.yTop < 0.12 && $0.text.count >= 2 && !isBoilerplateNoise($0.text, isChat: false, isAgent: true) }) { header = stripGlyph(top.text) }
      let raw = rows.filter { $0.yTop >= 0.08 && $0.yTop <= 0.93 && $0.text.count >= 2 && !isBoilerplateNoise($0.text, isChat: false, isAgent: true) }; var grouped: [Bubble] = []
      for r in raw where !(r.minX > 0.56 && raw.contains { $0.minX < 0.42 && abs($0.yTop - r.yTop) < 0.08 }) {
        let t = stripGlyph(r.text); guard !t.isEmpty else { continue }; let l = t.lowercased()
        let st = l.contains("正在") || l.contains("running") || l.contains("thinking") || l.contains("completed") || t.contains("✓") || l.hasPrefix("用时")
        push(&grouped, st ? .status : (r.minX >= 0.30 && r.maxX >= 0.72 && r.maxX <= 0.96 && t.count <= 120 ? .outgoing : .incoming), t, r, gap: 0.046, cap: 280)
      }
      items = grouped.suffix(12).enumerated().map { DigestLineItem(id: "d-\($1.role)-\(TranscriptIncrementalHelper.stableHashHex($1.text))-\($0)", role: $1.role, text: $1.text) }
    } else {
      if let top = rows.first(where: { $0.yTop >= 0.02 && $0.yTop <= 0.28 && $0.text.count >= 3 && !isBoilerplateNoise($0.text, isChat: false, isAgent: false) }) { header = stripGlyph(top.text) }
      items = rows.filter { $0.yTop > 0.12 && $0.text.count >= 3 && !isBoilerplateNoise($0.text, isChat: false, isAgent: false) }.prefix(2).enumerated().map { DigestLineItem(id: "d-\($0)", role: .body, text: stripGlyph($1.text)) }
    }
    let tw = min(480, max(1, img.width)), th = max(220, Int(Double(tw) * Double(img.height) / Double(max(1, img.width))))
    let thumb = compactCopy(img, maxWidth: 480) ?? img
    return WindowDigestSnapshot(entityId: entity.id, headerTitle: header, items: items, hasVisualMediaHint: (!isChat && !isAgent) || items.count < 2, previewThumbnail: NSImage(cgImage: thumb, size: NSSize(width: tw, height: th)), updatedAt: Date())
  }
}
