import Cocoa
import Foundation
import ScreenCaptureKit
import Vision

@MainActor
final class WindowDigestService: ObservableObject {
  @Published var digestsByEntityId: [String: WindowDigestSnapshot] = [:]
  private(set) var lastDebugSummary: String = "init"

  private var lastHashByEntityId: [String: UInt64] = [:]
  private var timeoutBackoffUntil: [String: Date] = [:]
  private var specs: [(entity: StageEntity, roi: CropROI)] = []
  private var loopTask: Task<Void, Never>?
  private var isScanning = false
  /// 刚回到前台时分批识别的游标（nil = 正常整批），避免所有卡片同一时刻截图 + OCR 造成 CPU 尖峰
  private var warmupCursor: Int?
  private var wasActive = false
  private static let warmupBatchSize = 2

  func start() {
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { break }
        // MacStage 不在前台时看不到空间卡片，暂停 OCR（微信窗口有动态元素时会持续识别，耗电）
        let active = NSApp.isActive
        if !self.specs.isEmpty, active {
          if !self.wasActive { self.warmupCursor = 0 }
          if let cur = self.warmupCursor {
            // 回到前台后每 0.6s 只处理 2 张卡片，轮完一遍再恢复整批
            let batch = Array(self.specs.dropFirst(cur).prefix(Self.warmupBatchSize))
            if !batch.isEmpty { await self.refreshOnce(specs: batch) }
            let next = cur + Self.warmupBatchSize
            self.warmupCursor = next < self.specs.count ? next : nil
          } else {
            await self.refreshOnce(specs: self.specs)
          }
        }
        self.wasActive = active
        let sleepNs: UInt64 = self.warmupCursor != nil ? 600_000_000 : 2_200_000_000
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(sleepNs))
      }
    }
  }

  func stop() {
    loopTask?.cancel()
    loopTask = nil
  }

  func updateSpecs(_ next: [(entity: StageEntity, roi: CropROI)]) {
    let oldRoiById = Dictionary(specs.map { ($0.entity.id, $0.roi) }, uniquingKeysWith: { a, _ in a })
    let changed = next.count != specs.count
      || zip(next, specs).contains { $0.entity.id != $1.entity.id || $0.roi != $1.roi }
    let liveIds = Set(next.map(\.entity.id))

    for item in next where oldRoiById[item.entity.id] != item.roi {
      lastHashByEntityId.removeValue(forKey: item.entity.id)
    }
    lastHashByEntityId = lastHashByEntityId.filter { liveIds.contains($0.key) }
    timeoutBackoffUntil = timeoutBackoffUntil.filter { liveIds.contains($0.key) }
    let staleDigestKeys = digestsByEntityId.keys.filter { !liveIds.contains($0) }
    if !staleDigestKeys.isEmpty {
      for k in staleDigestKeys {
        digestsByEntityId.removeValue(forKey: k)
      }
    }

    specs = next
    if changed && !next.isEmpty && NSApp.isActive {
      Task {
        await refreshOnce(specs: next)
      }
    }
  }

  func refreshImmediate(for entityId: String) {
    lastHashByEntityId.removeValue(forKey: entityId)
    let currentSpecs = specs
    guard !currentSpecs.isEmpty else { return }
    Task {
      await refreshOnce(specs: currentSpecs)
    }
  }

  func digest(for entityId: String) -> WindowDigestSnapshot? {
    digestsByEntityId[entityId]
  }

  private func refreshOnce(specs: [(entity: StageEntity, roi: CropROI)]) async {
    guard !isScanning, !specs.isEmpty else {
      lastDebugSummary = "skip(scanning=\(isScanning),specs=\(specs.count))"
      return
    }
    guard CGPreflightScreenCaptureAccess() else {
      lastDebugSummary = "no_screen_auth"
      return
    }
    isScanning = true
    defer { isScanning = false }

    do {
      let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      let windows = shareable.windows.filter { win in
        guard let owner = win.owningApplication else { return false }
        if owner.bundleIdentifier == BundleID.macStage { return false }
        return win.frame.width >= 160 && win.frame.height >= 120 && win.windowLayer == 0
      }

      var notes: [String] = ["wins=\(windows.count),specs=\(specs.count)"]
      let now = Date()
      for (ent, rawRoi) in specs {
        if let backoff = timeoutBackoffUntil[ent.id], backoff > now {
          notes.append("\(ent.name):backoff")
          continue
        }
        let matchedWin: SCWindow? = {
          if let wid = ent.windowId, let exact = windows.first(where: { Int($0.windowID) == wid }) {
            return exact
          }
          let bundleWins = windows.filter { $0.owningApplication?.bundleIdentifier == ent.bundleId }
          if ent.windowId != nil && bundleWins.count > 1 {
            return nil
          }
          return bundleWins.max { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }
        }()
        guard let win = matchedWin else {
          notes.append("\(ent.name):nomatch")
          continue
        }

        let isWeChatLike = ent.bundleId.lowercased().contains("xinwechat") || ent.name.contains("微信")
        let effectiveRoi: CropROI = {
          if isWeChatLike && rawRoi == .full {
            // Cut off bottom composer bar (y > 0.72) on both wide (with contact list) and narrow single-column WeChat windows
            return win.frame.width >= 580
              ? CropROI(x: 0.34, y: 0.06, width: 0.66, height: 0.66)
              : CropROI(x: 0.0, y: 0.06, width: 1.0, height: 0.66)
          }
          return rawRoi
        }()
        let roi = effectiveRoi.clamped()
        let fullBounds = CGRect(origin: .zero, size: win.frame.size)
        let rawSource = CGRect(
          x: roi.x * win.frame.width,
          y: roi.y * win.frame.height,
          width: roi.width * win.frame.width,
          height: roi.height * win.frame.height
        )
        let clippedSource = fullBounds.intersection(rawSource)
        guard clippedSource.width >= 80, clippedSource.height >= 60 else {
          notes.append("\(ent.name):small")
          continue
        }

        let filter = SCContentFilter(desktopIndependentWindow: win)
        let cfg = SCStreamConfiguration()
        if roi != .full && clippedSource != fullBounds {
          cfg.sourceRect = clippedSource
        }
        let outW = min(1040, max(480, Int(clippedSource.width * 1.45)))
        let aspect = clippedSource.height / max(1, clippedSource.width)
        cfg.width = outW
        cfg.height = max(260, Int(Double(outW) * Double(aspect)))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false

        let cgImg: CGImage
        do {
          lastDebugSummary = "capturing:\(ent.name)"
          cgImg = try await captureWithTimeout(contentFilter: filter, configuration: cfg, timeoutNs: 2_200_000_000)
          timeoutBackoffUntil.removeValue(forKey: ent.id)
        } catch {
          timeoutBackoffUntil[ent.id] = Date().addingTimeInterval(20.0)
          notes.append("\(ent.name):capErr(\(error.localizedDescription))")
          continue
        }

        let entityId = ent.id
        let entityName = ent.name
        let entityBundle = ent.bundleId
        let entityKind = ent.kind
        let fallbackTitle = ent.windowTitle
        let prevHash = lastHashByEntityId[entityId]
        let hasExisting = digestsByEntityId[entityId] != nil

        let (frameHash, extracted) = await Task.detached(priority: .utility) { () -> (UInt64, WindowDigestSnapshot?) in
          // 协作线程池没有随 RunLoop 排空的自动释放池；Vision / CoreGraphics 的临时 ObjC 对象
          // 不显式排空会在连续识别多张卡片时叠加成内存峰值
          autoreleasepool {
            let hash = Self.samplePixelHash(cgImg)
            if prevHash == hash && hasExisting {
              return (hash, nil)
            }
            let snap = Self.extractStructuredDigest(
              from: cgImg,
              entityId: entityId,
              name: entityName,
              bundleId: entityBundle,
              kind: entityKind,
              fallbackTitle: fallbackTitle
            )
            return (hash, snap)
          }
        }.value

        lastHashByEntityId[entityId] = frameHash
        guard let extracted else {
          notes.append("\(ent.name):cached")
          continue
        }

        if let prev = digestsByEntityId[entityId],
           prev.headerTitle == extracted.headerTitle,
           prev.hasVisualMediaHint == extracted.hasVisualMediaHint,
           prev.items == extracted.items {
          notes.append("\(ent.name):same")
          continue
        }

        notes.append("\(ent.name):items=\(extracted.items.count),img=\(cgImg.width)x\(cgImg.height)")
        digestsByEntityId[entityId] = extracted
      }
      lastDebugSummary = notes.joined(separator: " | ")
    } catch {
      lastDebugSummary = "scShareErr:\(error.localizedDescription)"
    }
  }

  private final class CaptureTimeoutRaceState: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false
    private var tasks: [Task<Void, Never>] = []
    private let continuation: CheckedContinuation<CGImage, Error>

    init(continuation: CheckedContinuation<CGImage, Error>) {
      self.continuation = continuation
    }

    func register(_ task: Task<Void, Never>) {
      var shouldCancel = false
      lock.lock()
      if didResume {
        shouldCancel = true
      } else {
        tasks.append(task)
      }
      lock.unlock()
      if shouldCancel {
        task.cancel()
      }
    }

    func finish(_ result: Result<CGImage, Error>) {
      let tasksToCancel: [Task<Void, Never>]
      lock.lock()
      guard !didResume else {
        lock.unlock()
        return
      }
      didResume = true
      tasksToCancel = tasks
      tasks.removeAll()
      lock.unlock()

      for task in tasksToCancel {
        task.cancel()
      }
      continuation.resume(with: result)
    }
  }

  private func captureWithTimeout(
    contentFilter: SCContentFilter,
    configuration: SCStreamConfiguration,
    timeoutNs: UInt64
  ) async throws -> CGImage {
    try await withCheckedThrowingContinuation { continuation in
      let state = CaptureTimeoutRaceState(continuation: continuation)

      let captureTask = Task.detached(priority: .utility) {
        do {
          let img = try await SCScreenshotManager.captureImage(contentFilter: contentFilter, configuration: configuration)
          state.finish(.success(img))
        } catch {
          state.finish(.failure(error))
        }
      }
      state.register(captureTask)

      let timeoutTask = Task.detached(priority: .utility) {
        try? await Task.sleep(nanoseconds: timeoutNs)
        guard !Task.isCancelled else { return }
        state.finish(.failure(NSError(domain: "MacStageDigest", code: -1001, userInfo: [NSLocalizedDescriptionKey: "capture timeout"])))
      }
      state.register(timeoutTask)
    }
  }

  private nonisolated static func samplePixelHash(_ cgImage: CGImage) -> UInt64 {
    guard let ctx = CGContext(
      data: nil,
      width: 16,
      height: 16,
      bitsPerComponent: 8,
      bytesPerRow: 16 * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
      return UInt64(cgImage.width * 31 + cgImage.height)
    }
    ctx.interpolationQuality = .low
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 16, height: 16))
    guard let ptr = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return 0 }
    var h: UInt64 = 14695981039346656037
    for idx in stride(from: 0, to: 16 * 16 * 4, by: 4) {
      let lum = UInt64((UInt16(ptr[idx]) + UInt16(ptr[idx + 1]) + UInt16(ptr[idx + 2])) / 12)
      h ^= lum
      h = h &* 1099511628211
    }
    return h
  }

  /// OCR 误识别产生的碎片（头像、表情、图标被识别成 “sO”“m4”“》”“Gs”）。
  /// 规则：只含标点/符号，或不含中文且去掉空格后 ≤ 3 个字符（保留 ok/hi/yes/no 和两位以上数字）。
  nonisolated static func isOCRFragment(_ raw: String) -> Bool {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty { return true }
    let hasCJK = s.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
    if hasCJK { return false }
    if !s.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { return true }
    let compact = s.replacingOccurrences(of: " ", with: "")
    if compact.count <= 3 {
      if ["ok", "hi", "yes", "no"].contains(compact.lowercased()) { return false }
      if compact.count >= 2 && compact.allSatisfy({ $0.isNumber }) { return false }
      return true
    }
    return false
  }

  private nonisolated static func isBoilerplateNoise(_ rawText: String, isChatApp: Bool, isAgent: Bool) -> Bool {
    let lower = rawText.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    if lower.isEmpty { return true }

    let globalNoise = [
      "在本次会话中表现如何",
      "差一般好",
      "差 一般 好",
      "按 enter",
      "shift+enter",
      "@引用",
      "/选择操作",
      "跳过权限确认",
      "加入队列",
      "已使用",
      "自动压缩阈值",
      "使用限额",
      "消耗的使用限额",
      "mcp 工具",
      "新建会话",
      "powertools",
      "任务进度",
      "子智能体",
      "后台任务"
    ]
    if globalNoise.contains(where: { lower.contains($0) }) { return true }

    if isAgent {
      if lower.hasPrefix("当前额度") || lower.contains("gemini 5h") || lower.contains("claude/gpt 5h") {
        return true
      }
    }

    if isChatApp {
      let chatExactNoise = Set(["发送", "按住说话", "长按鼠标", "语音输入", "长按鼠标 语音输入", "以下为新消息", "以上为历史消息", "引用"])
      if chatExactNoise.contains(lower) || lower.hasPrefix("长按鼠标") {
        return true
      }
      if lower.count <= 2 {
        let pureSymbols = Set(["+", "-", "·", "•", "|", ">", "<", "...", "×"])
        if pureSymbols.contains(lower) { return true }
      }
    }
    return false
  }

  private nonisolated static func stripLeadingIconGlyph(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
    guard parts.count == 2 else { return trimmed }
    let head = String(parts[0])
    if head.count == 1 {
      let ch = head.unicodeScalars.first?.value ?? 0
      let isAsciiLetter = (ch >= 65 && ch <= 90) || (ch >= 97 && ch <= 122)
      let iconSymbols = Set(["品", "口", "回", "日", "目", "+", "•", "·"])
      if isAsciiLetter || iconSymbols.contains(head) {
        return String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return trimmed
  }

  private nonisolated static func sampleVisualVariance(in cgImage: CGImage, yTopStart: CGFloat, yTopEnd: CGFloat) -> CGImage? {
    let heightNorm = yTopEnd - yTopStart
    guard heightNorm >= 0.16 else { return nil }
    let imgW = CGFloat(cgImage.width)
    let imgH = CGFloat(cgImage.height)
    let cropRect = CGRect(
      x: imgW * 0.10,
      y: imgH * max(0.0, yTopStart + 0.015),
      width: imgW * 0.80,
      height: imgH * max(0.08, heightNorm - 0.03)
    ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
    guard cropRect.width >= 60, cropRect.height >= 60, let sub = cgImage.cropping(to: cropRect) else {
      return nil
    }

    guard let ctx = CGContext(
      data: nil,
      width: 20,
      height: 12,
      bitsPerComponent: 8,
      bytesPerRow: 20 * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.interpolationQuality = .low
    ctx.draw(sub, in: CGRect(x: 0, y: 0, width: 20, height: 12))
    guard let ptr = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }

    var minL: Int = 255
    var maxL: Int = 0
    var diffCount = 0
    var prevL = -1
    for idx in stride(from: 0, to: 20 * 12 * 4, by: 4) {
      let lum = (Int(ptr[idx]) + Int(ptr[idx + 1]) + Int(ptr[idx + 2])) / 3
      minL = min(minL, lum)
      maxL = max(maxL, lum)
      if prevL >= 0 && abs(lum - prevL) > 18 {
        diffCount += 1
      }
      prevL = lum
    }
    // Flat background chat viewport has very low contrast spread; embedded photo/card has high contrast & edges
    guard (maxL - minL) > 54 && diffCount >= 18 else { return nil }
    return sub
  }

  private nonisolated static func extractStructuredDigest(
    from cgImage: CGImage,
    entityId: String,
    name: String,
    bundleId: String,
    kind: StageEntity.Kind,
    fallbackTitle: String
  ) -> WindowDigestSnapshot {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false
    req.minimumTextHeight = 0.015

    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    do {
      try handler.perform([req])
    } catch {
      req.recognitionLevel = .fast
      try? handler.perform([req])
    }

    struct TextBlock {
      let text: String
      let minX: CGFloat
      let maxX: CGFloat
      let midYTop: CGFloat
      let minYTop: CGFloat
      let maxYTop: CGFloat
    }

    let rawObs = req.results ?? []
    var blocks: [TextBlock] = []
    for obs in rawObs {
      guard let top = obs.topCandidates(1).first else { continue }
      let str = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
      if str.isEmpty { continue }
      let bb = obs.boundingBox
      blocks.append(
        TextBlock(
          text: str,
          minX: bb.minX,
          maxX: bb.maxX,
          midYTop: 1.0 - bb.midY,
          minYTop: 1.0 - bb.maxY,
          maxYTop: 1.0 - bb.minY
        )
      )
    }

    blocks.sort { a, b in
      if abs(a.midYTop - b.midYTop) > 0.017 { return a.midYTop < b.midYTop }
      return a.minX < b.minX
    }

    struct MergedRow {
      var text: String
      var minX: CGFloat
      var maxX: CGFloat
      var yTop: CGFloat
      var minYTop: CGFloat
      var maxYTop: CGFloat
    }

    // Group horizontally adjacent blocks on the same row strictly (< 0.09 gap prevents left/right column bleed)
    var mergedRows: [MergedRow] = []
    for blk in blocks {
      if let lastIdx = mergedRows.indices.last,
         abs(mergedRows[lastIdx].yTop - blk.midYTop) <= 0.017,
         blk.minX - mergedRows[lastIdx].maxX < 0.09 {
        let prev = mergedRows[lastIdx]
        mergedRows[lastIdx] = MergedRow(
          text: "\(prev.text) \(blk.text)",
          minX: min(prev.minX, blk.minX),
          maxX: max(prev.maxX, blk.maxX),
          yTop: (prev.yTop + blk.midYTop) * 0.5,
          minYTop: min(prev.minYTop, blk.minYTop),
          maxYTop: max(prev.maxYTop, blk.maxYTop)
        )
        continue
      }
      mergedRows.append(
        MergedRow(
          text: blk.text,
          minX: blk.minX,
          maxX: blk.maxX,
          yTop: blk.midYTop,
          minYTop: blk.minYTop,
          maxYTop: blk.maxYTop
        )
      )
    }

    let isChatApp = AppProfile.isSelfDrawnChatApp(bundleId: bundleId, name: name)
    let isAgent = (kind == .agent)

    var headerTitle = fallbackTitle.isEmpty ? name : fallbackTitle
    var items: [DigestLineItem] = []

    if isChatApp {
      if let topHeader = mergedRows.first(where: {
        $0.yTop < 0.14 && $0.minX < 0.65 && $0.text.count >= 2 && !$0.text.allSatisfy({ $0 == "·" || $0 == "-" })
      }) {
        var cleanHeader = stripLeadingIconGlyph(topHeader.text)
        cleanHeader = cleanHeader.replacingOccurrences(of: "\\s*[日口回品目+]+[,，、\\s]*G[:：]?$", with: "", options: .regularExpression)
        headerTitle = cleanHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        // 顶部只识别到时间（如 “02:35”）时不是会话名，退回窗口标题
        if headerTitle.range(of: "^[0-9０-９]{1,2}[:：][0-9０-９]{2}$", options: .regularExpression) != nil {
          headerTitle = fallbackTitle.isEmpty ? name : fallbackTitle
        }
      }
      let rawBody = mergedRows.filter {
        $0.yTop >= 0.14 && $0.yTop <= 0.89
          && !isBoilerplateNoise($0.text, isChatApp: true, isAgent: false)
          && !Self.isOCRFragment($0.text)
      }

      enum BubbleSide: Equatable { case timestamp, outgoing, incoming }
      struct BubbleGroup {
        var side: BubbleSide
        var text: String
        var minYTop: CGFloat
        var maxYTop: CGFloat
      }

      var groups: [BubbleGroup] = []
      for row in rawBody {
        let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }

        let side: BubbleSide
        let midX = (row.minX + row.maxX) * 0.5
        if trimmed.count <= 18 && row.minX > 0.28 && row.maxX < 0.72 &&
           (trimmed.contains(":") || trimmed.contains("昨天") || trimmed.contains("星期") || trimmed.contains("消息")) {
          side = .timestamp
        } else if row.minX >= 0.34 && (row.maxX >= 0.76 || midX >= 0.54) {
          side = .outgoing
        } else {
          side = .incoming
        }

        if side != .timestamp,
           let lastIdx = groups.indices.last,
           groups[lastIdx].side == side,
           row.minYTop - groups[lastIdx].maxYTop < 0.036,
           groups[lastIdx].text.count + trimmed.count <= 240 {
          groups[lastIdx].text += "\n" + trimmed
          groups[lastIdx].maxYTop = max(groups[lastIdx].maxYTop, row.maxYTop)
        } else {
          groups.append(BubbleGroup(side: side, text: trimmed, minYTop: row.minYTop, maxYTop: row.maxYTop))
        }
      }

      var prevBottom: CGFloat = 0.11
      var itemIdx = 0
      var seenKeys: [String: Int] = [:]
      for grp in groups.suffix(14) {
        if let mediaSub = sampleVisualVariance(in: cgImage, yTopStart: prevBottom, yTopEnd: grp.minYTop) {
          let nsThumb = NSImage(cgImage: mediaSub, size: NSSize(width: mediaSub.width / 2, height: mediaSub.height / 2))
          items.append(DigestLineItem(id: "d-img-\(itemIdx)", role: .incoming, text: "[图片消息]", inlineImage: nsThumb))
          itemIdx += 1
        }
        let mappedRole: DigestLineItem.Role = {
          switch grp.side {
          case .timestamp: return .timestamp
          case .outgoing: return .outgoing
          case .incoming: return .incoming
          }
        }()
        // id 按内容而不是按位置：新消息进来时旧气泡 id 不变，SwiftUI 不会把内容错配到别的行
        let key = "\(mappedRole)-\(grp.text)"
        let dup = seenKeys[key, default: 0]
        seenKeys[key] = dup + 1
        items.append(DigestLineItem(id: "d-\(key.hashValue)-\(dup)", role: mappedRole, text: grp.text))
        itemIdx += 1
        prevBottom = grp.maxYTop
      }
      if prevBottom < 0.76, let tailMedia = sampleVisualVariance(in: cgImage, yTopStart: prevBottom, yTopEnd: 0.94) {
        let nsThumb = NSImage(cgImage: tailMedia, size: NSSize(width: tailMedia.width / 2, height: tailMedia.height / 2))
        items.append(DigestLineItem(id: "d-img-\(itemIdx)", role: .incoming, text: "[图片消息]", inlineImage: nsThumb))
      }
    } else if isAgent {
      if let topHeader = mergedRows.first(where: { $0.yTop < 0.12 && $0.text.count >= 2 && !isBoilerplateNoise($0.text, isChatApp: false, isAgent: true) }) {
        headerTitle = stripLeadingIconGlyph(topHeader.text)
      }
      let rawContentRows = mergedRows.filter { row in
        row.yTop >= 0.08 && row.yTop <= 0.93 && row.text.count >= 2 && !isBoilerplateNoise(row.text, isChatApp: false, isAgent: true)
      }
      // Drop floating right-column overlays whenever a main column row occupies the same vertical band
      let contentRows = rawContentRows.filter { row in
        if row.minX > 0.56 {
          let hasMainSibling = rawContentRows.contains { other in
            other.minX < 0.42 && abs(other.yTop - row.yTop) < 0.08
          }
          if hasMainSibling { return false }
        }
        return true
      }

      struct AgentGroup {
        var role: DigestLineItem.Role
        var text: String
        var maxYTop: CGFloat
      }
      var grouped: [AgentGroup] = []
      for row in contentRows {
        let t = stripLeadingIconGlyph(row.text)
        if t.isEmpty { continue }
        let lower = t.lowercased()
        let isStatusLine = lower.contains("正在") || lower.contains("running") || lower.contains("thinking") || lower.contains("completed") || t.contains("✓") || lower.hasPrefix("用时")
        let isUserBubble = !isStatusLine && (row.minX >= 0.30 && row.maxX >= 0.72 && row.maxX <= 0.96 && t.count <= 120)
        let role: DigestLineItem.Role = isStatusLine ? .status : (isUserBubble ? .outgoing : .incoming)

        if (role == .incoming || role == .outgoing),
           let lastIdx = grouped.indices.last,
           grouped[lastIdx].role == role,
           row.minYTop - grouped[lastIdx].maxYTop < 0.046,
           grouped[lastIdx].text.count + t.count <= 280 {
          grouped[lastIdx].text += "\n" + t
          grouped[lastIdx].maxYTop = max(grouped[lastIdx].maxYTop, row.maxYTop)
        } else {
          grouped.append(AgentGroup(role: role, text: t, maxYTop: row.maxYTop))
        }
      }
      for (idx, grp) in grouped.suffix(12).enumerated() {
        items.append(DigestLineItem(id: "d-\(grp.role)-\(grp.text.hashValue)-\(idx)", role: grp.role, text: grp.text))
      }
    } else {
      if let topHeader = mergedRows.first(where: { $0.yTop >= 0.02 && $0.yTop <= 0.28 && $0.text.count >= 3 && !isBoilerplateNoise($0.text, isChatApp: false, isAgent: false) }) {
        headerTitle = stripLeadingIconGlyph(topHeader.text)
      }
      let contentRows = mergedRows.filter { $0.yTop > 0.12 && $0.text.count >= 3 && !isBoilerplateNoise($0.text, isChatApp: false, isAgent: false) }
      for (idx, row) in contentRows.prefix(2).enumerated() {
        items.append(DigestLineItem(id: "d-\(idx)", role: .body, text: stripLeadingIconGlyph(row.text)))
      }
    }

    let thumbWidth = min(480, max(1, cgImage.width))
    let thumbHeight = max(220, Int(Double(thumbWidth) * Double(cgImage.height) / Double(max(1, cgImage.width))))
    let downsampledCG: CGImage = {
      guard cgImage.width > 480,
            let ctx = CGContext(
              data: nil,
              width: thumbWidth,
              height: thumbHeight,
              bitsPerComponent: 8,
              bytesPerRow: thumbWidth * 4,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else {
        return cgImage
      }
      ctx.interpolationQuality = .medium
      ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight))
      return ctx.makeImage() ?? cgImage
    }()
    let thumbImage = NSImage(cgImage: downsampledCG, size: NSSize(width: thumbWidth, height: thumbHeight))

    return WindowDigestSnapshot(
      entityId: entityId,
      headerTitle: headerTitle,
      items: items,
      hasVisualMediaHint: (!isChatApp && !isAgent) || items.count < 2,
      previewThumbnail: thumbImage,
      updatedAt: Date()
    )
  }
}
