import Cocoa
import CoreImage
import CoreMedia
import CoreVideo
import os
import QuartzCore
import ScreenCaptureKit

enum SCWindowMatcher {
  static func match(entity: StageEntity, in windows: [SCWindow]) -> SCWindow? {
    if let wid = entity.windowId {
      if let exact = windows.first(where: { Int($0.windowID) == wid }) { return exact }
      let same = windows.filter { $0.owningApplication?.bundleIdentifier == entity.bundleId }
      return same.count == 1 ? same.first : nil
    }
    return windows.filter { $0.owningApplication?.bundleIdentifier == entity.bundleId }
      .max { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }
  }
}

private final class WeakLayerBox { weak var layer: CALayer?; init(_ layer: CALayer) { self.layer = layer } }

@MainActor
final class WindowVideoSinkLayerHost {
  private var sinks: [WeakLayerBox] = []
  private(set) var latestContents: AnyObject?, latestPixelBuffer: CVPixelBuffer?, latestCGImage: CGImage?
  private(set) var latestLogicalSize: CGSize = .zero, usesHardwareSourceRect = false
  var onFirstFrame: ((CGSize) -> Void)?
  nonisolated(unsafe) var onFrameEnqueued: (@Sendable () -> Void)?
  private let pendingLock = NSLock()
  nonisolated(unsafe) private var pendingSurface: IOSurfaceRef?, pendingPixelBuffer: CVPixelBuffer?
  nonisolated(unsafe) private var pendingLogicalSize: CGSize = .zero, hasPendingSurface = false
  private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

  func attach(layer: CALayer) {
    sinks.removeAll { $0.layer == nil }
    if !sinks.contains(where: { $0.layer === layer }) { sinks.append(WeakLayerBox(layer)) }
    if let c = latestContents, layer.contents as AnyObject? !== c {
      CATransaction.begin(); CATransaction.setDisableActions(true); layer.contents = c; CATransaction.commit()
    }
  }
  func setUsesHardwareSourceRect(_ active: Bool) { usesHardwareSourceRect = active }
  nonisolated func enqueuePendingSurface(_ surface: IOSurfaceRef, pixelBuffer: CVPixelBuffer, logicalSize: CGSize) {
    pendingLock.lock(); pendingSurface = surface; pendingPixelBuffer = pixelBuffer; pendingLogicalSize = logicalSize; hasPendingSurface = true; pendingLock.unlock()
    onFrameEnqueued?()
  }
  func flushPendingFrameIfNeeded() -> Bool {
    pendingLock.lock()
    guard hasPendingSurface, let surface = pendingSurface, let pb = pendingPixelBuffer else { pendingLock.unlock(); return false }
    let sz = pendingLogicalSize; hasPendingSurface = false; pendingSurface = nil; pendingPixelBuffer = nil; pendingLock.unlock()
    deliver(surface as AnyObject, pixelBuffer: pb, cgImage: nil, logicalSize: sz, wrap: false); return true
  }
  func pushCGImage(_ cg: CGImage, logicalSize: CGSize) { deliver(cg as AnyObject, pixelBuffer: nil, cgImage: cg, logicalSize: logicalSize, wrap: true) }

  private func deliver(_ obj: AnyObject, pixelBuffer: CVPixelBuffer?, cgImage: CGImage?, logicalSize: CGSize, wrap: Bool) {
    let wasEmpty = (latestContents == nil)
    latestContents = obj; latestPixelBuffer = pixelBuffer; latestCGImage = cgImage
    if logicalSize.width > 10 && logicalSize.height > 10 { latestLogicalSize = logicalSize }
    if wrap { CATransaction.begin(); CATransaction.setDisableActions(true) }
    sinks.removeAll { $0.layer == nil }
    for box in sinks { box.layer?.contents = obj }
    if wrap { CATransaction.commit() }
    if wasEmpty { onFirstFrame?(latestLogicalSize) }
  }

  func releaseBuffers() {
    pendingLock.lock(); hasPendingSurface = false; pendingSurface = nil; pendingPixelBuffer = nil; pendingLock.unlock()
    latestContents = nil; latestPixelBuffer = nil; latestCGImage = nil
    sinks.removeAll { $0.layer == nil }; for box in sinks { box.layer?.contents = nil }
  }

  func snapshotNSImage() -> NSImage? {
    let size = latestLogicalSize.width > 10 ? latestLogicalSize : NSSize(width: 1200, height: 800)
    if let cg = latestCGImage { return NSImage(cgImage: cg, size: size) }
    if let pb = latestPixelBuffer {
      let ci = CIImage(cvPixelBuffer: pb)
      if let cg = Self.sharedCIContext.createCGImage(ci, from: ci.extent) { return NSImage(cgImage: cg, size: size) }
    }
    return nil
  }
}

private final class ManagedWindowStream: NSObject, SCStreamOutput, SCStreamDelegate {
  let entityId: String, windowId: UInt32
  private let stateLock = NSLock(), sampleQueue: DispatchQueue, backingScale: CGFloat
  private weak var host: WindowVideoSinkLayerHost?
  nonisolated(unsafe) private var _windowSize: CGSize, stream: SCStream?, _isStopped = false
  private(set) var cropROI: CropROI, targetPointSize: CGSize, currentFPS: Int32
  private var firstFrameFallbackTask: Task<Void, Never>?
  var onDidStop: (@Sendable () -> Void)?
  var isStopped: Bool { stateLock.withLock { _isStopped } }

  init(entityId: String, window: SCWindow, roi: CropROI, targetPointSize: CGSize, fps: Int32, backingScale: CGFloat, host: WindowVideoSinkLayerHost) {
    self.entityId = entityId; self.windowId = window.windowID; self._windowSize = window.frame.size
    self.cropROI = roi; self.targetPointSize = targetPointSize; self.currentFPS = fps; self.backingScale = backingScale; self.host = host
    self.sampleQueue = DispatchQueue(label: "macstage.scstream.\(window.windowID)", qos: fps >= 30 ? .userInitiated : .utility)
    super.init()
  }

  func start(with window: SCWindow) async throws {
    let filter = SCContentFilter(desktopIndependentWindow: window), winSize = window.frame.size
    let (cfg, usesHW) = makeConfig(for: winSize, roi: cropROI, targetPoints: targetPointSize, fps: currentFPS)
    await MainActor.run { host?.setUsesHardwareSourceRect(usesHW) }
    let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
    try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
    try await scStream.startCapture()
    stateLock.withLock { self.stream = scStream; self._isStopped = false }
    firstFrameFallbackTask?.cancel()
    firstFrameFallbackTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 80_000_000)
      guard !Task.isCancelled, let self, !self.isStopped, let host = self.host, host.latestContents == nil,
            let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return }
      host.pushCGImage(cg, logicalSize: winSize)
    }
  }

  func updateIfNeeded(window: SCWindow, roi: CropROI, targetPoints: CGSize, targetFPS: Int32) async {
    let (stopped, active, prevSize) = stateLock.withLock { (_isStopped, stream, _windowSize) }; let next = window.frame.size
    guard !stopped, let active, abs(next.width - prevSize.width) > 4 || abs(next.height - prevSize.height) > 4
          || abs(targetPoints.width - targetPointSize.width) > 16 || abs(targetPoints.height - targetPointSize.height) > 16
          || roi != cropROI || targetFPS != currentFPS else { return }
    stateLock.withLock { self._windowSize = next }
    cropROI = roi; targetPointSize = targetPoints; currentFPS = targetFPS
    let (cfg, usesHW) = makeConfig(for: next, roi: roi, targetPoints: targetPoints, fps: targetFPS)
    await MainActor.run { host?.setUsesHardwareSourceRect(usesHW) }
    try? await active.updateConfiguration(cfg)
  }

  func stop() {
    firstFrameFallbackTask?.cancel(); firstFrameFallbackTask = nil
    let active = stateLock.withLock { () -> SCStream? in let s = stream; stream = nil; _isStopped = true; return s }
    if let active { Task.detached { try? await active.stopCapture() } }
  }

  private func makeConfig(for winSize: CGSize, roi rawRoi: CropROI, targetPoints: CGSize, fps: Int32) -> (SCStreamConfiguration, Bool) {
    let cfg = SCStreamConfiguration(), roi = rawRoi.clamped(), full = CGRect(origin: .zero, size: winSize); var src = full
    if roi != .full {
      let inter = full.intersection(CGRect(x: roi.x * winSize.width, y: roi.y * winSize.height, width: roi.width * winSize.width, height: roi.height * winSize.height))
      if inter.width >= 100 && inter.height >= 80 { src = inter; cfg.sourceRect = inter }
    }
    let srcW = max(120, src.width), srcH = max(80, src.height)
    let targetPxW = min(fps >= 30 ? 2200.0 : 1280.0, max(440.0, (targetPoints.width > 80 ? min(srcW, targetPoints.width * 1.15) : srcW) * backingScale))
    cfg.width = Int(targetPxW.rounded()); cfg.height = max(240, Int((targetPxW * (srcH / srcW)).rounded()))
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: max(1, fps))
    cfg.queueDepth = 2; cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false; cfg.scalesToFit = true
    return (cfg, roi != .full && src != full)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
    guard outputType == .screen,
          let att = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
          let raw = att.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw), status == .complete || status == .started,
          let pb = CMSampleBufferGetImageBuffer(sampleBuffer), let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
    host?.enqueuePendingSurface(surface, pixelBuffer: pb, logicalSize: stateLock.withLock { _windowSize })
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) { stateLock.withLock { self.stream = nil; self._isStopped = true }; onDidStop?() }
}

@MainActor
final class WindowStreamPool {
  private var hostsByEntityId: [String: WindowVideoSinkLayerHost] = [:], activeStreamsByEntityId: [String: ManagedWindowStream] = [:]
  private var cachedSizes: [String: CGSize] = [:], isSyncing = false, stopGeneration = 0
  private let flushScheduledLock = OSAllocatedUnfairLock(initialState: false)
  var activeStreamCount: Int { activeStreamsByEntityId.count }
  var retainedHostCount: Int { hostsByEntityId.count }
  var onFirstFrameForEntity: ((String, CGSize) -> Void)?

  /// Event-driven coalesced flush (PERF-008): 0 idle wakeups on static windows.
  nonisolated func requestCoalescedFlush() {
    guard flushScheduledLock.withLock({ if $0 { return false }; $0 = true; return true }) else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.flushScheduledLock.withLock { $0 = false }
      guard !self.hostsByEntityId.isEmpty else { return }
      CATransaction.begin(); CATransaction.setDisableActions(true)
      for host in self.hostsByEntityId.values { _ = host.flushPendingFrameIfNeeded() }
      CATransaction.commit()
    }
  }

  func host(for entityId: String) -> WindowVideoSinkLayerHost {
    if let existing = hostsByEntityId[entityId] { return existing }
    let created = WindowVideoSinkLayerHost()
    created.onFirstFrame = { [weak self] sz in self?.onFirstFrameForEntity?(entityId, sz) }
    created.onFrameEnqueued = { [weak self] in self?.requestCoalescedFlush() }
    hostsByEntityId[entityId] = created; return created
  }
  func pruneHosts(keeping activeEntityIds: Set<String>) {
    for eid in Array(hostsByEntityId.keys) where !activeEntityIds.contains(eid) {
      hostsByEntityId.removeValue(forKey: eid)?.releaseBuffers(); cachedSizes.removeValue(forKey: eid)
    }
  }
  func stopAll() {
    stopGeneration &+= 1
    for stream in activeStreamsByEntityId.values { stream.stop() }
    activeStreamsByEntityId.removeAll(); pruneHosts(keeping: [])
  }

  func syncStreams(specs: [CaptureTargetSpec]) async -> [String: CGSize] {
    if specs.isEmpty { stopAll(); return cachedSizes }
    guard !isSyncing else { return cachedSizes }
    isSyncing = true; defer { isSyncing = false }
    let gen = stopGeneration, backingScale = max(1.0, min(2.0, NSScreen.main?.backingScaleFactor ?? 2.0))
    do {
      let shareable = try await LiveWindowCaptureService.sharedShareableContent()
      guard stopGeneration == gen else { return cachedSizes }
      let windows = shareable.windows.filter { $0.owningApplication != nil && $0.owningApplication?.bundleIdentifier != BundleID.macStage && $0.frame.width >= 120 && $0.frame.height >= 80 && $0.windowLayer == 0 }
      let capped = Array(specs.sorted { ($0.highPriority ? 1 : 0) > ($1.highPriority ? 1 : 0) }.prefix(6))
      let desiredIds = Set(capped.map(\.entity.id))
      for (eid, s) in activeStreamsByEntityId where !desiredIds.contains(eid) { s.stop(); activeStreamsByEntityId.removeValue(forKey: eid) }
      pruneHosts(keeping: desiredIds)

      var sizes: [String: CGSize] = [:]
      for spec in capped {
        guard stopGeneration == gen else { return cachedSizes }
        let ent = spec.entity
        guard let win = SCWindowMatcher.match(entity: ent, in: windows) else { activeStreamsByEntityId.removeValue(forKey: ent.id)?.stop(); continue }
        sizes[ent.id] = win.frame.size
        let fps: Int32 = spec.highPriority ? 30 : 8, roi = spec.useHardwareCrop ? spec.cropROI : .full
        if let existing = activeStreamsByEntityId[ent.id] {
          if existing.windowId == win.windowID && !existing.isStopped {
            await existing.updateIfNeeded(window: win, roi: roi, targetPoints: spec.targetPointSize, targetFPS: fps)
            guard stopGeneration == gen else { return cachedSizes }
            continue
          }
          existing.stop(); activeStreamsByEntityId.removeValue(forKey: ent.id)
        }
        let managed = ManagedWindowStream(entityId: ent.id, window: win, roi: roi, targetPointSize: spec.targetPointSize, fps: fps, backingScale: backingScale, host: host(for: ent.id))
        managed.onDidStop = { [weak self, weak managed] in
          Task { @MainActor [weak self, weak managed] in
            if let self, let managed, self.activeStreamsByEntityId[ent.id] === managed { self.activeStreamsByEntityId.removeValue(forKey: ent.id) }
          }
        }
        do { try await managed.start(with: win); guard stopGeneration == gen else { managed.stop(); return cachedSizes }; activeStreamsByEntityId[ent.id] = managed }
        catch { managed.stop() }
      }
      cachedSizes = sizes; return sizes
    } catch { return cachedSizes }
  }
}
