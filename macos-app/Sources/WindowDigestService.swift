import Cocoa
import Foundation
import ScreenCaptureKit
import Vision

@MainActor
final class WindowDigestService: ObservableObject {
  struct OCRTextBlock: Equatable, Sendable { let text: String; let minX, maxX, midYTop, minYTop, maxYTop: CGFloat }

  @Published var digestsByEntityId: [String: WindowDigestSnapshot] = [:]
  private(set) var lastDebugSummary = "init"

  private var lastHashByEntityId: [String: UInt64] = [:], timeoutBackoffUntil: [String: Date] = [:]
  private var specs: [(entity: StageEntity, roi: CropROI)] = [], loopTask: Task<Void, Never>?
  private var isScanning = false, wasActive = false, warmupCursor: Int?
  private static let warmupBatchSize = 2
  private nonisolated static let trailingGlyphRegex = try? NSRegularExpression(pattern: "\\s*[日口回品目+]+[,，、\\s]*G[:：]?$")

  func start() {
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { break }
        let active = NSApp.isActive
        if !self.specs.isEmpty, active {
          if !self.wasActive { self.warmupCursor = 0 }
          if let cur = self.warmupCursor {
            let batch = Array(self.specs.dropFirst(cur).prefix(Self.warmupBatchSize))
            if !batch.isEmpty { await self.refreshOnce(specs: batch) }
            let next = cur + Self.warmupBatchSize; self.warmupCursor = next < self.specs.count ? next : nil
          } else { await self.refreshOnce(specs: self.specs) }
        }
        self.wasActive = active
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(self.warmupCursor != nil ? 600_000_000 : 2_200_000_000))
      }
    }
  }

  func stop() { loopTask?.cancel(); loopTask = nil }

  func updateSpecs(_ next: [(entity: StageEntity, roi: CropROI)]) {
    let oldRoi = Dictionary(specs.map { ($0.entity.id, $0.roi) }, uniquingKeysWith: { a, _ in a })
    let changed = next.count != specs.count || zip(next, specs).contains { $0.entity.id != $1.entity.id || $0.roi != $1.roi }
    let live = Set(next.map(\.entity.id))
    for item in next where oldRoi[item.entity.id] != item.roi { lastHashByEntityId.removeValue(forKey: item.entity.id) }
    lastHashByEntityId = lastHashByEntityId.filter { live.contains($0.key) }
    timeoutBackoffUntil = timeoutBackoffUntil.filter { live.contains($0.key) }
    for k in digestsByEntityId.keys where !live.contains(k) { digestsByEntityId.removeValue(forKey: k) }
    specs = next
    if changed && !next.isEmpty && NSApp.isActive { Task { await refreshOnce(specs: next) } }
  }

  func refreshImmediate(for entityId: String) {
    lastHashByEntityId.removeValue(forKey: entityId)
    guard !specs.isEmpty else { return }
    let cur = specs; Task { await refreshOnce(specs: cur) }
  }

  func digest(for entityId: String) -> WindowDigestSnapshot? { digestsByEntityId[entityId] }

  /// Exact WeChat bundle-ID predicate preventing WeCom / DevTools false positives (`BUG-058` / `INV-042b`).
  nonisolated static func isWeChatEntity(bundleId: String, name: String) -> Bool {
    let bid = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if bid == BundleID.wechat.lowercased() { return true }
    if !bid.isEmpty { return false }
    let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return n == "微信" || n == "wechat"
  }

  private func refreshOnce(specs: [(entity: StageEntity, roi: CropROI)]) async {
    guard !isScanning, !specs.isEmpty else { lastDebugSummary = "skip(scanning=\(isScanning),specs=\(specs.count))"; return }
    guard CGPreflightScreenCaptureAccess() else { lastDebugSummary = "no_screen_auth"; return }
    isScanning = true; defer { isScanning = false }
    do {
      let shareable = try await LiveWindowCaptureService.sharedShareableContent()
      let windows = shareable.windows.filter { $0.owningApplication?.bundleIdentifier != BundleID.macStage && $0.frame.width >= 160 && $0.frame.height >= 120 && $0.windowLayer == 0 }
      var notes = ["wins=\(windows.count),specs=\(specs.count)"]; let now = Date()
      for (ent, rawRoi) in specs {
        if let backoff = timeoutBackoffUntil[ent.id], backoff > now { notes.append("\(ent.name):backoff"); continue }
        guard let win = SCWindowMatcher.match(entity: ent, in: windows) else { notes.append("\(ent.name):nomatch"); continue }
        let isWeChat = Self.isWeChatEntity(bundleId: ent.bundleId, name: ent.name)
        let roi = ((isWeChat && rawRoi == .full) ? (win.frame.width >= 580 ? CropROI(x: 0.34, y: 0.06, width: 0.66, height: 0.66) : CropROI(x: 0.0, y: 0.06, width: 1.0, height: 0.66)) : rawRoi).clamped()
        let full = CGRect(origin: .zero, size: win.frame.size)
        let clip = full.intersection(CGRect(x: roi.x * win.frame.width, y: roi.y * win.frame.height, width: roi.width * win.frame.width, height: roi.height * win.frame.height))
        guard clip.width >= 80, clip.height >= 60 else { notes.append("\(ent.name):small"); continue }
        let cfg = SCStreamConfiguration()
        if roi != .full && clip != full { cfg.sourceRect = clip }
        let outW = min(1040, max(480, Int(clip.width * 1.45)))
        cfg.width = outW; cfg.height = max(260, Int(Double(outW) * Double(clip.height / max(1, clip.width))))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false

        let cgImg: CGImage
        do {
          lastDebugSummary = "capturing:\(ent.name)"
          cgImg = try await captureWithTimeout(filter: SCContentFilter(desktopIndependentWindow: win), cfg: cfg, timeoutNs: 2_200_000_000)
          timeoutBackoffUntil.removeValue(forKey: ent.id)
        } catch {
          timeoutBackoffUntil[ent.id] = Date().addingTimeInterval(20.0); notes.append("\(ent.name):capErr(\(error.localizedDescription))"); continue
        }

        let prevHash = lastHashByEntityId[ent.id], hasExisting = digestsByEntityId[ent.id] != nil
        let (frameHash, extracted) = await Task.detached(priority: .utility) { () -> (UInt64, WindowDigestSnapshot?) in
          autoreleasepool {
            let hash = Self.samplePixelHash(cgImg)
            return (prevHash == hash && hasExisting) ? (hash, nil) : (hash, Self.extractStructuredDigest(from: cgImg, entity: ent))
          }
        }.value
        lastHashByEntityId[ent.id] = frameHash
        guard let extracted else { notes.append("\(ent.name):cached"); continue }
        if let prev = digestsByEntityId[ent.id], prev.headerTitle == extracted.headerTitle, prev.hasVisualMediaHint == extracted.hasVisualMediaHint, prev.items == extracted.items {
          notes.append("\(ent.name):same"); continue
        }
        notes.append("\(ent.name):items=\(extracted.items.count),img=\(cgImg.width)x\(cgImg.height)")
        digestsByEntityId[ent.id] = extracted
      }
      lastDebugSummary = notes.joined(separator: " | ")
    } catch { lastDebugSummary = "scShareErr:\(error.localizedDescription)" }
  }

  private func captureWithTimeout(filter: SCContentFilter, cfg: SCStreamConfiguration, timeoutNs: UInt64) async throws -> CGImage {
    try await withThrowingTaskGroup(of: CGImage.self) { group in
      group.addTask(priority: .utility) { try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) }
      group.addTask(priority: .utility) { try await Task.sleep(nanoseconds: timeoutNs); throw NSError(domain: "MacStageDigest", code: -1001, userInfo: [NSLocalizedDescriptionKey: "capture timeout"]) }
      defer { group.cancelAll() }
      guard let first = try await group.next() else { throw NSError(domain: "MacStageDigest", code: -1002, userInfo: [NSLocalizedDescriptionKey: "capture cancelled"]) }
      return first
    }
  }

  /// Strict-weak-ordering-safe OCR block row clustering & sorting (`BUG-035`).
  nonisolated static func sortOCRBlocks(_ blocks: [OCRTextBlock], rowBand: CGFloat = 0.017) -> [OCRTextBlock] {
    guard blocks.count > 1 else { return blocks }
    let band = (rowBand.isFinite && rowBand >= 0) ? rowBand : 0.017
    @inline(__always) func f(_ v: CGFloat) -> CGFloat { v.isFinite ? v : .greatestFiniteMagnitude }
    func cmp(_ a: OCRTextBlock, _ b: OCRTextBlock, yFirst: Bool) -> Bool {
      let (p1, p2) = yFirst ? (f(a.midYTop), f(b.midYTop)) : (f(a.minX), f(b.minX))
      if p1 != p2 { return p1 < p2 }
      let (s1, s2) = yFirst ? (f(a.minX), f(b.minX)) : (f(a.midYTop), f(b.midYTop))
      if s1 != s2 { return s1 < s2 }
      return f(a.maxX) != f(b.maxX) ? f(a.maxX) < f(b.maxX) : a.text < b.text
    }
    let yOrdered = blocks.sorted { cmp($0, $1, yFirst: true) }
    var out: [OCRTextBlock] = []; out.reserveCapacity(yOrdered.count); var i = 0
    while i < yOrdered.count {
      let anchorY = f(yOrdered[i].midYTop); var j = i + 1
      while j < yOrdered.count && abs(f(yOrdered[j].midYTop) - anchorY) <= band { j += 1 }
      out.append(contentsOf: (j - i == 1) ? [yOrdered[i]] : yOrdered[i..<j].sorted { cmp($0, $1, yFirst: false) })
      i = j
    }
    return out
  }

  private nonisolated static func sampleRGBA(_ img: CGImage, w: Int, h: Int) -> [UInt8]? {
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.interpolationQuality = .low; ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.data.map { Array(UnsafeBufferPointer(start: $0.assumingMemoryBound(to: UInt8.self), count: w * h * 4)) }
  }

  private nonisolated static func samplePixelHash(_ cgImage: CGImage) -> UInt64 {
    guard let bytes = sampleRGBA(cgImage, w: 16, h: 16) else { return UInt64(cgImage.width * 31 + cgImage.height) }
    var h: UInt64 = 14_695_981_039_346_656_037
    for idx in stride(from: 0, to: bytes.count, by: 4) { h ^= UInt64((UInt16(bytes[idx]) + UInt16(bytes[idx + 1]) + UInt16(bytes[idx + 2])) / 12); h &*= 1_099_511_628_211 }
    return h
  }

  nonisolated static func isOCRFragment(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines); if s.isEmpty { return true }
    if s.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }) { return false }
    if !s.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { return true }
    let compact = s.replacingOccurrences(of: " ", with: "")
    if compact.count <= 3 { return !(["ok", "hi", "yes", "no"].contains(compact.lowercased()) || (compact.count >= 2 && compact.allSatisfy(\.isNumber))) }
    return false
  }

  private nonisolated static let globalNoise = [
    "在本次会话中表现如何", "差一般好", "差 一般 好", "按 enter", "shift+enter", "@引用", "/选择操作", "跳过权限确认",
    "加入队列", "已使用", "自动压缩阈值", "使用限额", "消耗的使用限额", "mcp 工具", "新建会话", "powertools", "任务进度", "子智能体", "后台任务",
    "press enter", "type a message", "write a message", "send a message", "rate this response", "new chat", "new session",
    "mcp tools", "background tasks", "auto-compact", "skip permissions", "enter full screen", "exit full screen", "windowsharingsessionbutton",
  ]
  private nonisolated static let exactChromeNoise: Set<String> = [
    "window", "close", "minimize", "zoom", "full screen", "toolbar", "title bar", "scroll bar",
    "关闭", "最小化", "缩放", "全屏幕", "工具栏", "标题栏",
  ]
  private nonisolated static let chatNoise: Set<String> = [
    "发送", "按住说话", "长按鼠标", "语音输入", "长按鼠标 语音输入", "以下为新消息", "以上为历史消息", "引用",
    "send", "hold to talk", "voice message", "new messages", "unread messages", "reply", "quote", "forward",
  ]
  private nonisolated static let pureSymbols: Set<String> = ["+", "-", "·", "•", "|", ">", "<", "...", "×"]
  private nonisolated static let timestampKeywords = [
    "昨天", "前天", "今天", "星期", "周一", "周二", "周三", "周四", "周五", "周六", "周日", "消息", "刚刚", "上午", "下午",
    "today", "yesterday", "just now", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    " am", " pm", "am ", "pm ", "ago",
    "jan ", "feb ", "mar ", "apr ", "may ", "jun ", "jul ", "aug ", "sep ", "oct ", "nov ", "dec ",
  ]

  nonisolated static func isBoilerplateNoise(_ raw: String, isChat: Bool, isAgent: Bool) -> Bool {
    let l = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if l.isEmpty || exactChromeNoise.contains(l) || globalNoise.contains(where: l.contains) { return true }
    if isAgent && (l.hasPrefix("当前额度") || l.contains("gemini 5h") || l.contains("claude/gpt 5h")) { return true }
    return isChat && (chatNoise.contains(l) || l.hasPrefix("长按鼠标") || (l.count <= 2 && pureSymbols.contains(l)))
  }

  /// Bilingual EN/CJK centered chat timestamp classifier (`BUG-073`).
  nonisolated static func isChatTimestamp(_ text: String, minX: CGFloat, maxX: CGFloat) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, t.count <= 26, minX.isFinite, maxX.isFinite, minX > 0.22, maxX < 0.78 else { return false }
    let l = t.lowercased()
    if l.contains(":") || l.contains("：") {
      if l.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) { return true }
    }
    if timestampKeywords.contains(where: { l.contains($0) }) { return true }
    if l.hasSuffix("am") || l.hasSuffix("pm"), l.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) { return true }
    return false
  }

  private nonisolated static func stripLeadingIconGlyph(_ text: String) -> String {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let p = t.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
    guard p.count == 2, p[0].count == 1 else { return t }
    let h = String(p[0]), ch = h.unicodeScalars.first?.value ?? 0
    return ((ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122) || ["品", "口", "回", "日", "目", "+", "•", "·"].contains(h))
      ? String(p[1]).trimmingCharacters(in: .whitespacesAndNewlines) : t
  }

  private nonisolated static func isClockTimeString(_ s: String) -> Bool {
    let c = Array(s); guard c.count == 4 || c.count == 5 else { return false }
    let colon = c.count - 3; guard c[colon] == ":" || c[colon] == "：" else { return false }
    return c.indices.allSatisfy { i in i == colon || (c[i].unicodeScalars.count == 1 && { let v = c[i].unicodeScalars.first!.value; return (v >= 0x30 && v <= 0x39) || (v >= 0xFF10 && v <= 0xFF19) }()) }
  }

  private nonisolated static func sampleVisualVariance(in cgImage: CGImage, yTopStart: CGFloat, yTopEnd: CGFloat) -> CGImage? {
    let hNorm = yTopEnd - yTopStart; guard hNorm >= 0.16 else { return nil }
    let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
    let crop = CGRect(x: w * 0.10, y: h * max(0, yTopStart + 0.015), width: w * 0.80, height: h * max(0.08, hNorm - 0.03)).intersection(CGRect(x: 0, y: 0, width: w, height: h))
    guard crop.width >= 60, crop.height >= 60, let sub = cgImage.cropping(to: crop), let bytes = sampleRGBA(sub, w: 20, h: 12) else { return nil }
    var minL = 255, maxL = 0, diffs = 0, prevL = -1
    for i in stride(from: 0, to: bytes.count, by: 4) {
      let lum = (Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])) / 3
      minL = min(minL, lum); maxL = max(maxL, lum); if prevL >= 0 && abs(lum - prevL) > 18 { diffs += 1 }; prevL = lum
    }
    return ((maxL - minL) > 54 && diffs >= 18) ? sub : nil
  }

  private nonisolated static func extractStructuredDigest(from cgImage: CGImage, entity: StageEntity) -> WindowDigestSnapshot {
    let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate; req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false; req.minimumTextHeight = 0.015
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    do { try handler.perform([req]) } catch { req.recognitionLevel = .fast; try? handler.perform([req]) }

    struct Row { var text: String; var minX, maxX, yTop, minYTop, maxYTop: CGFloat }
    let rawBlocks: [OCRTextBlock] = (req.results ?? []).compactMap { obs in
      guard let s = obs.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
      let bb = obs.boundingBox
      return OCRTextBlock(text: s, minX: bb.minX, maxX: bb.maxX, midYTop: 1 - bb.midY, minYTop: 1 - bb.maxY, maxYTop: 1 - bb.minY)
    }
    var rows: [Row] = []
    for b in sortOCRBlocks(rawBlocks) {
      if let i = rows.indices.last, abs(rows[i].yTop - b.midYTop) <= 0.017, b.minX - rows[i].maxX < 0.09 {
        let p = rows[i]
        rows[i] = Row(text: "\(p.text) \(b.text)", minX: min(p.minX, b.minX), maxX: max(p.maxX, b.maxX), yTop: (p.yTop + b.midYTop) * 0.5, minYTop: min(p.minYTop, b.minYTop), maxYTop: max(p.maxYTop, b.maxYTop))
      } else { rows.append(Row(text: b.text, minX: b.minX, maxX: b.maxX, yTop: b.midYTop, minYTop: b.minYTop, maxYTop: b.maxYTop)) }
    }

    let isChat = AppProfile.isSelfDrawnChatApp(bundleId: entity.bundleId, name: entity.name), isAgent = (entity.kind == .agent)
    let fallback = entity.windowTitle.isEmpty ? entity.name : entity.windowTitle
    var header = fallback, items: [DigestLineItem] = []

    struct Bubble { var role: DigestLineItem.Role; var text: String; var minYTop, maxYTop: CGFloat }
    func push(_ list: inout [Bubble], _ role: DigestLineItem.Role, _ text: String, _ r: Row, gap: CGFloat, cap: Int) {
      if (role == .incoming || role == .outgoing), let i = list.indices.last, list[i].role == role, r.minYTop - list[i].maxYTop < gap, list[i].text.count + text.count <= cap {
        list[i].text += "\n" + text; list[i].maxYTop = max(list[i].maxYTop, r.maxYTop)
      } else { list.append(Bubble(role: role, text: text, minYTop: r.minYTop, maxYTop: r.maxYTop)) }
    }

    if isChat {
      if let top = rows.first(where: { $0.yTop < 0.14 && $0.minX < 0.65 && $0.text.count >= 2 && !$0.text.allSatisfy({ $0 == "·" || $0 == "-" }) }) {
        var c = stripLeadingIconGlyph(top.text)
        if let re = trailingGlyphRegex { c = re.stringByReplacingMatches(in: c, range: NSRange(c.startIndex..., in: c), withTemplate: "") }
        c = c.trimmingCharacters(in: .whitespacesAndNewlines)
        header = (c.isEmpty || isClockTimeString(c)) ? fallback : c
      }
      var groups: [Bubble] = []
      for r in rows where r.yTop >= 0.14 && r.yTop <= 0.89 && !isBoilerplateNoise(r.text, isChat: true, isAgent: false) && !isOCRFragment(r.text) {
        let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { continue }
        let role: DigestLineItem.Role = Self.isChatTimestamp(t, minX: r.minX, maxX: r.maxX)
          ? .timestamp : ((r.minX >= 0.34 && (r.maxX >= 0.76 || (r.minX + r.maxX) * 0.5 >= 0.54)) ? .outgoing : .incoming)
        push(&groups, role, t, r, gap: 0.036, cap: 240)
      }
      var prevBottom: CGFloat = 0.11, imgIdx = 0, seen: [String: Int] = [:]
      for g in groups.suffix(14) {
        if let sub = sampleVisualVariance(in: cgImage, yTopStart: prevBottom, yTopEnd: g.minYTop) {
          items.append(DigestLineItem(id: "d-img-\(imgIdx)", role: .incoming, text: "[图片消息]", inlineImage: NSImage(cgImage: sub, size: NSSize(width: sub.width / 2, height: sub.height / 2)))); imgIdx += 1
        }
        let key = "\(g.role)-\(g.text)", dup = seen[key, default: 0]; seen[key] = dup + 1
        items.append(DigestLineItem(id: "d-\(TranscriptIncrementalHelper.stableHashHex(key))-\(dup)", role: g.role, text: g.text))
        imgIdx += 1; prevBottom = g.maxYTop
      }
      if prevBottom < 0.76, let sub = sampleVisualVariance(in: cgImage, yTopStart: prevBottom, yTopEnd: 0.94) {
        items.append(DigestLineItem(id: "d-img-\(imgIdx)", role: .incoming, text: "[图片消息]", inlineImage: NSImage(cgImage: sub, size: NSSize(width: sub.width / 2, height: sub.height / 2))))
      }
    } else if isAgent {
      if let top = rows.first(where: { $0.yTop < 0.12 && $0.text.count >= 2 && !isBoilerplateNoise($0.text, isChat: false, isAgent: true) }) { header = stripLeadingIconGlyph(top.text) }
      let raw = rows.filter { $0.yTop >= 0.08 && $0.yTop <= 0.93 && $0.text.count >= 2 && !isBoilerplateNoise($0.text, isChat: false, isAgent: true) }
      var grouped: [Bubble] = []
      for r in raw where !(r.minX > 0.56 && raw.contains { $0.minX < 0.42 && abs($0.yTop - r.yTop) < 0.08 }) {
        let t = stripLeadingIconGlyph(r.text); guard !t.isEmpty else { continue }
        let l = t.lowercased()
        let status = l.contains("正在") || l.contains("running") || l.contains("thinking") || l.contains("completed") || t.contains("✓") || l.hasPrefix("用时")
        let user = !status && r.minX >= 0.30 && r.maxX >= 0.72 && r.maxX <= 0.96 && t.count <= 120
        push(&grouped, status ? .status : (user ? .outgoing : .incoming), t, r, gap: 0.046, cap: 280)
      }
      for (idx, g) in grouped.suffix(12).enumerated() { items.append(DigestLineItem(id: "d-\(g.role)-\(TranscriptIncrementalHelper.stableHashHex(g.text))-\(idx)", role: g.role, text: g.text)) }
    } else {
      if let top = rows.first(where: { $0.yTop >= 0.02 && $0.yTop <= 0.28 && $0.text.count >= 3 && !isBoilerplateNoise($0.text, isChat: false, isAgent: false) }) { header = stripLeadingIconGlyph(top.text) }
      for (idx, r) in rows.filter({ $0.yTop > 0.12 && $0.text.count >= 3 && !isBoilerplateNoise($0.text, isChat: false, isAgent: false) }).prefix(2).enumerated() {
        items.append(DigestLineItem(id: "d-\(idx)", role: .body, text: stripLeadingIconGlyph(r.text)))
      }
    }

    let tw = min(480, max(1, cgImage.width)), th = max(220, Int(Double(tw) * Double(cgImage.height) / Double(max(1, cgImage.width))))
    let thumbCG: CGImage = {
      guard cgImage.width > 480, let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: tw * 4, space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return cgImage }
      ctx.interpolationQuality = .medium; ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: tw, height: th)); return ctx.makeImage() ?? cgImage
    }()
    return WindowDigestSnapshot(entityId: entity.id, headerTitle: header, items: items, hasVisualMediaHint: (!isChat && !isAgent) || items.count < 2,
                                previewThumbnail: NSImage(cgImage: thumbCG, size: NSSize(width: tw, height: th)), updatedAt: Date())
  }
}
