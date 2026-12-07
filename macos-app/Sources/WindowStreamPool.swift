import Cocoa
import CoreImage
import CoreMedia
import CoreVideo
import QuartzCore
import ScreenCaptureKit

private final class WeakLayerBox {
  weak var layer: CALayer?
  init(_ layer: CALayer) {
    self.layer = layer
  }
}

@MainActor
final class WindowVideoSinkLayerHost {
  private var sinks: [WeakLayerBox] = []
  private(set) var latestContents: AnyObject?
  private(set) var latestPixelBuffer: CVPixelBuffer?
  private(set) var latestCGImage: CGImage?
  private(set) var latestLogicalSize: CGSize = .zero
  private(set) var usesHardwareSourceRect: Bool = false
  var onFirstFrame: ((CGSize) -> Void)?

  // Thread-safe coalescing slot written from SCStream sample queue with zero @MainActor Task allocations
  private let pendingLock = NSLock()
  nonisolated(unsafe) private var pendingSurface: IOSurfaceRef?
  nonisolated(unsafe) private var pendingPixelBuffer: CVPixelBuffer?
  nonisolated(unsafe) private var pendingLogicalSize: CGSize = .zero
  nonisolated(unsafe) private var hasPendingSurface: Bool = false

  private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

  func attach(layer: CALayer) {
    sinks.removeAll { $0.layer == nil }
    if !sinks.contains(where: { $0.layer === layer }) {
      sinks.append(WeakLayerBox(layer))
    }
    if let contents = latestContents {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.contents = contents
      CATransaction.commit()
    }
  }

  func setUsesHardwareSourceRect(_ active: Bool) {
    usesHardwareSourceRect = active
  }

  nonisolated func enqueuePendingSurface(_ surface: IOSurfaceRef, pixelBuffer: CVPixelBuffer, logicalSize: CGSize) {
    pendingLock.lock()
    pendingSurface = surface
    pendingPixelBuffer = pixelBuffer
    pendingLogicalSize = logicalSize
    hasPendingSurface = true
    pendingLock.unlock()
  }

  var hasPendingFrame: Bool {
    pendingLock.lock()
    let has = hasPendingSurface
    pendingLock.unlock()
    return has
  }

  func flushPendingFrameIfNeeded() -> Bool {
    pendingLock.lock()
    guard hasPendingSurface, let surface = pendingSurface, let pb = pendingPixelBuffer else {
      pendingLock.unlock()
      return false
    }
    let sz = pendingLogicalSize
    hasPendingSurface = false
    pendingSurface = nil
    pendingPixelBuffer = nil
    pendingLock.unlock()

    pushSurfaceWithoutTransaction(surface, pixelBuffer: pb, logicalSize: sz)
    return true
  }

  private func pushSurfaceWithoutTransaction(_ surface: IOSurfaceRef, pixelBuffer: CVPixelBuffer, logicalSize: CGSize) {
    let wasEmpty = (latestContents == nil)
    let obj = surface as AnyObject
    latestContents = obj
    latestPixelBuffer = pixelBuffer
    latestCGImage = nil
    if logicalSize.width > 10 && logicalSize.height > 10 {
      latestLogicalSize = logicalSize
    }
    applyToLayersWithoutTransaction(obj)
    if wasEmpty {
      onFirstFrame?(latestLogicalSize)
    }
  }

  func pushCGImage(_ cg: CGImage, logicalSize: CGSize) {
    let wasEmpty = (latestContents == nil)
    let obj = cg as AnyObject
    latestContents = obj
    latestCGImage = cg
    latestPixelBuffer = nil
    if logicalSize.width > 10 && logicalSize.height > 10 {
      latestLogicalSize = logicalSize
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    applyToLayersWithoutTransaction(obj)
    CATransaction.commit()
    if wasEmpty {
      onFirstFrame?(latestLogicalSize)
    }
  }

  private func applyToLayersWithoutTransaction(_ obj: AnyObject) {
    sinks.removeAll { $0.layer == nil }
    guard !sinks.isEmpty else { return }
    for box in sinks {
      box.layer?.contents = obj
    }
  }

  func snapshotNSImage() -> NSImage? {
    let size = latestLogicalSize.width > 10 ? latestLogicalSize : NSSize(width: 1200, height: 800)
    if let cg = latestCGImage {
      return NSImage(cgImage: cg, size: size)
    }
    if let pb = latestPixelBuffer {
      let ci = CIImage(cvPixelBuffer: pb)
      if let cg = Self.sharedCIContext.createCGImage(ci, from: ci.extent) {
        return NSImage(cgImage: cg, size: size)
      }
    }
    return nil
  }
}

private final class ManagedWindowStream: NSObject, SCStreamOutput, SCStreamDelegate {
  let entityId: String
  let windowId: UInt32
  private let stateLock = NSLock()
  nonisolated(unsafe) private var _windowSize: CGSize
  private(set) var cropROI: CropROI
  private(set) var targetPointSize: CGSize
  private(set) var currentFPS: Int32
  nonisolated(unsafe) private var stream: SCStream?
  nonisolated(unsafe) private var _isStopped = false
  private var firstFrameFallbackTask: Task<Void, Never>?
  var onDidStop: (@Sendable () -> Void)?
  private let sampleQueue: DispatchQueue
  private weak var host: WindowVideoSinkLayerHost?
  private let backingScale: CGFloat

  var isStopped: Bool {
    stateLock.withLock { _isStopped }
  }

  init(
    entityId: String,
    window: SCWindow,
    roi: CropROI,
    targetPointSize: CGSize,
    fps: Int32,
    backingScale: CGFloat,
    host: WindowVideoSinkLayerHost
  ) {
    self.entityId = entityId
    self.windowId = window.windowID
    self._windowSize = window.frame.size
    self.cropROI = roi
    self.targetPointSize = targetPointSize
    self.currentFPS = fps
    self.backingScale = backingScale
    self.host = host
    self.sampleQueue = DispatchQueue(
      label: "macstage.scstream.\(window.windowID)",
      qos: fps >= 30 ? .userInitiated : .utility
    )
    super.init()
  }

  func start(with window: SCWindow) async throws {
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let winSize = window.frame.size
    let (cfg, usesHW) = makeConfig(for: winSize, roi: cropROI, targetPoints: targetPointSize, fps: currentFPS)
    await MainActor.run {
      host?.setUsesHardwareSourceRect(usesHW)
    }
    let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
    try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
    try await scStream.startCapture()
    stateLock.withLock {
      self.stream = scStream
      self._isStopped = false
    }

    firstFrameFallbackTask?.cancel()
    firstFrameFallbackTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 80_000_000)
      guard !Task.isCancelled, let self, !self.isStopped, let host = self.host, host.latestContents == nil else { return }
      if let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
        host.pushCGImage(cg, logicalSize: winSize)
      }
    }
  }

  func updateIfNeeded(window: SCWindow, roi: CropROI, targetPoints: CGSize, targetFPS: Int32) async {
    let (stopped, activeStream, prevSize) = stateLock.withLock { (_isStopped, stream, _windowSize) }
    guard !stopped, let activeStream else { return }

    let nextSize = window.frame.size
    let sizeChanged = abs(nextSize.width - prevSize.width) > 4 || abs(nextSize.height - prevSize.height) > 4
    let ptChanged = abs(targetPoints.width - targetPointSize.width) > 16 || abs(targetPoints.height - targetPointSize.height) > 16
    let roiChanged = roi != cropROI
    guard sizeChanged || ptChanged || roiChanged || targetFPS != currentFPS else { return }

    stateLock.withLock {
      self._windowSize = nextSize
    }
    cropROI = roi
    targetPointSize = targetPoints
    currentFPS = targetFPS
    let (cfg, usesHW) = makeConfig(for: nextSize, roi: roi, targetPoints: targetPoints, fps: targetFPS)
    await MainActor.run {
      host?.setUsesHardwareSourceRect(usesHW)
    }
    try? await activeStream.updateConfiguration(cfg)
  }

  func stop() {
    firstFrameFallbackTask?.cancel()
    firstFrameFallbackTask = nil
    stateLock.lock()
    let active = stream
    stream = nil
    _isStopped = true
    stateLock.unlock()
    if let active {
      Task.detached {
        try? await active.stopCapture()
      }
    }
  }

  private func makeConfig(
    for winSize: CGSize,
    roi rawRoi: CropROI,
    targetPoints: CGSize,
    fps: Int32
  ) -> (SCStreamConfiguration, Bool) {
    let cfg = SCStreamConfiguration()
    let roi = rawRoi.clamped()
    let applyHWSourceRect = (roi != .full)

    let fullBounds = CGRect(origin: .zero, size: winSize)
    var sourceBounds = fullBounds
    if applyHWSourceRect {
      let candidate = CGRect(
        x: roi.x * winSize.width,
        y: roi.y * winSize.height,
        width: roi.width * winSize.width,
        height: roi.height * winSize.height
      )
      let intersected = fullBounds.intersection(candidate)
      if intersected.width >= 100 && intersected.height >= 80 {
        sourceBounds = intersected
        cfg.sourceRect = intersected
      }
    }

    // Pixel-exact 1:1 physical Retina alignment sized to display viewport (no oversampling bloat, no double rescale)
    let srcW = max(120, sourceBounds.width)
    let srcH = max(80, sourceBounds.height)
    let desiredPtW = targetPoints.width > 80 ? min(srcW, targetPoints.width * 1.15) : srcW
    let maxPxW: CGFloat = fps >= 30 ? 2200 : 1280
    let targetPxW = min(maxPxW, max(440, desiredPtW * backingScale))
    let aspect = srcH / srcW

    cfg.width = Int(targetPxW.rounded())
    cfg.height = max(240, Int((targetPxW * aspect).rounded()))
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: max(1, fps))
    cfg.queueDepth = 2
    cfg.pixelFormat = kCVPixelFormatType_32BGRA
    cfg.showsCursor = false
    cfg.scalesToFit = true
    return (cfg, applyHWSourceRect && sourceBounds != fullBounds)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
    guard outputType == .screen,
          let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
          let statusRaw = attachments.first?[.status] as? Int,
          let status = SCFrameStatus(rawValue: statusRaw),
          status == .complete || status == .started,
          let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
          let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() else {
      return
    }

    stateLock.lock()
    let sz = _windowSize
    stateLock.unlock()
    host?.enqueuePendingSurface(surface, pixelBuffer: pixelBuffer, logicalSize: sz)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    stateLock.lock()
    self.stream = nil
    self._isStopped = true
    stateLock.unlock()
    onDidStop?()
  }
}

@MainActor
final class WindowStreamPool {
  private var hostsByEntityId: [String: WindowVideoSinkLayerHost] = [:]
  private var activeStreamsByEntityId: [String: ManagedWindowStream] = [:]
  private var cachedSizes: [String: CGSize] = [:]
  private var isSyncing = false
  private var stopGeneration: Int = 0
  private var flushTask: Task<Void, Never>?
  private var hasHighPriorityStream = false

  var activeStreamCount: Int { activeStreamsByEntityId.count }
  var onFirstFrameForEntity: ((String, CGSize) -> Void)?

  private func ensureFlushLoopRunning() {
    guard flushTask == nil else { return }
    flushTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        guard let self else { break }
        if self.activeStreamsByEntityId.isEmpty {
          self.flushTask = nil
          break
        }
        if self.hostsByEntityId.values.contains(where: \.hasPendingFrame) {
          CATransaction.begin()
          CATransaction.setDisableActions(true)
          for (_, host) in self.hostsByEntityId {
            _ = host.flushPendingFrameIfNeeded()
          }
          CATransaction.commit()
        }

        let intervalNs: UInt64 = self.hasHighPriorityStream ? 33_000_000 : 100_000_000
        try? await Task.sleep(nanoseconds: intervalNs)
      }
    }
  }

  func host(for entityId: String) -> WindowVideoSinkLayerHost {
    if let existing = hostsByEntityId[entityId] {
      return existing
    }
    let created = WindowVideoSinkLayerHost()
    created.onFirstFrame = { [weak self] sz in
      self?.onFirstFrameForEntity?(entityId, sz)
    }
    hostsByEntityId[entityId] = created
    return created
  }

  func stopAll() {
    stopGeneration &+= 1
    flushTask?.cancel()
    flushTask = nil
    hasHighPriorityStream = false
    for (_, stream) in activeStreamsByEntityId {
      stream.stop()
    }
    activeStreamsByEntityId.removeAll()
  }

  func syncStreams(specs: [CaptureTargetSpec]) async -> [String: CGSize] {
    if specs.isEmpty {
      stopAll()
      return cachedSizes
    }
    guard !isSyncing else { return cachedSizes }
    isSyncing = true
    defer { isSyncing = false }
    let gen = stopGeneration

    let backingScale = max(1.0, min(2.0, NSScreen.main?.backingScaleFactor ?? 2.0))

    do {
      let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      guard stopGeneration == gen else { return cachedSizes }
      let windows = shareable.windows.filter { win in
        guard let owning = win.owningApplication else { return false }
        if owning.bundleIdentifier == BundleID.macStage { return false }
        return win.frame.width >= 120 && win.frame.height >= 80 && win.windowLayer == 0
      }

      let cappedSpecs: [CaptureTargetSpec] = {
        let prioritized = specs.sorted { ($0.highPriority ? 1 : 0) > ($1.highPriority ? 1 : 0) }
        return Array(prioritized.prefix(6))
      }()
      hasHighPriorityStream = cappedSpecs.contains { $0.highPriority }
      let desiredIds = Set(cappedSpecs.map(\.entity.id))
      for (eid, stream) in activeStreamsByEntityId where !desiredIds.contains(eid) {
        stream.stop()
        activeStreamsByEntityId.removeValue(forKey: eid)
      }

      var sizes: [String: CGSize] = [:]

      for spec in cappedSpecs {
        guard stopGeneration == gen else { return cachedSizes }
        let ent = spec.entity
        let matchedWindow: SCWindow? = {
          if let wid = ent.windowId {
            if let exact = windows.first(where: { Int($0.windowID) == wid }) {
              return exact
            }
            // 多窗实体精确 windowId 失配时不乱回退同 bundle 最大窗（防误抓其他会话）；仅单窗时允许回退
            let sameBundle = windows.filter { $0.owningApplication?.bundleIdentifier == ent.bundleId }
            return sameBundle.count == 1 ? sameBundle.first : nil
          }
          return windows
            .filter { $0.owningApplication?.bundleIdentifier == ent.bundleId }
            .max { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }
        }()

        guard let win = matchedWindow else {
          if let stale = activeStreamsByEntityId.removeValue(forKey: ent.id) {
            stale.stop()
          }
          continue
        }
        sizes[ent.id] = win.frame.size
        let targetFPS: Int32 = spec.highPriority ? 30 : 8
        let desiredROI = spec.useHardwareCrop ? spec.cropROI : .full

        if let existing = activeStreamsByEntityId[ent.id] {
          if existing.windowId == win.windowID && !existing.isStopped {
            await existing.updateIfNeeded(
              window: win,
              roi: desiredROI,
              targetPoints: spec.targetPointSize,
              targetFPS: targetFPS
            )
            guard stopGeneration == gen else { return cachedSizes }
            continue
          } else {
            existing.stop()
            activeStreamsByEntityId.removeValue(forKey: ent.id)
          }
        }

        let sinkHost = host(for: ent.id)
        let managed = ManagedWindowStream(
          entityId: ent.id,
          window: win,
          roi: desiredROI,
          targetPointSize: spec.targetPointSize,
          fps: targetFPS,
          backingScale: backingScale,
          host: sinkHost
        )
        managed.onDidStop = { [weak self, weak managed] in
          Task { @MainActor [weak self, weak managed] in
            guard let self, let managed else { return }
            if self.activeStreamsByEntityId[ent.id] === managed {
              self.activeStreamsByEntityId.removeValue(forKey: ent.id)
            }
          }
        }
        do {
          try await managed.start(with: win)
          guard stopGeneration == gen else {
            managed.stop()
            return cachedSizes
          }
          activeStreamsByEntityId[ent.id] = managed
        } catch {
          managed.stop()
        }
      }

      if !activeStreamsByEntityId.isEmpty {
        ensureFlushLoopRunning()
      }
      cachedSizes = sizes
      return sizes
    } catch {
      return cachedSizes
    }
  }
}
