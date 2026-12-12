import Cocoa
import CoreImage
import CoreMedia
import CoreVideo
import os
import QuartzCore
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

struct CaptureTargetSpec: Equatable {
  let entity: StageEntity
  let highPriority: Bool
  let cropROI: CropROI
  var targetPointSize: CGSize = .zero
  var useHardwareCrop = false
  static func == (l: Self, r: Self) -> Bool {
    l.entity.id == r.entity.id
      && l.entity.pid == r.entity.pid
      && l.entity.bundleId == r.entity.bundleId
      && l.entity.windowId == r.entity.windowId
      && l.entity.windowCount == r.entity.windowCount
      && l.highPriority == r.highPriority
      && l.cropROI == r.cropROI
      && l.targetPointSize == r.targetPointSize
      && l.useHardwareCrop == r.useHardwareCrop
  }
}

private final class WeakLayerBox { weak var layer: CALayer?; init(_ layer: CALayer) { self.layer = layer } }
private struct UncheckedSendableBox<T>: @unchecked Sendable { let value: T }

private func runWithHardTimeout<T>(seconds: Double, operation: @escaping @Sendable () async throws -> UncheckedSendableBox<T>) async throws -> T {
  let box: UncheckedSendableBox<T> = try await withCheckedThrowingContinuation { cont in
    let settled = OSAllocatedUnfairLock(initialState: false)
    let finish: @Sendable (Result<UncheckedSendableBox<T>, Error>) -> Void = { result in
      guard settled.withLock({ if $0 { return false }; $0 = true; return true }) else { return }
      cont.resume(with: result)
    }
    let work = Task.detached(priority: .utility) {
      do { finish(.success(try await operation())) } catch { finish(.failure(error)) }
    }
    Task.detached(priority: .utility) {
      try? await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
      work.cancel()
      finish(.failure(CancellationError()))
    }
  }
  return box.value
}

enum SCWindowMatcher {
  static func match(entity: StageEntity, in windows: [SCWindow]) -> SCWindow? {
    let targetPid = entity.pid > 0 ? pid_t(entity.pid) : nil
    if let wid = entity.windowId {
      if let pid = targetPid, let exact = windows.first(where: { Int($0.windowID) == wid && $0.owningApplication?.processID == pid }) { return exact }
      if let exact = windows.first(where: { Int($0.windowID) == wid && (targetPid == nil || $0.owningApplication?.bundleIdentifier == entity.bundleId) }) { return exact }
      if let pid = targetPid {
        let samePid = windows.filter { $0.owningApplication?.processID == pid }
        return samePid.count == 1 ? samePid.first : nil
      }
      let same = windows.filter { $0.owningApplication?.bundleIdentifier == entity.bundleId }
      return same.count == 1 ? same.first : nil
    }
    if let pid = targetPid {
      let samePid = windows.filter { $0.owningApplication?.processID == pid }
      if let best = samePid.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }) { return best }
      return nil
    }
    return windows.filter { $0.owningApplication?.bundleIdentifier == entity.bundleId }.max { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }
  }
}

@MainActor
final class WindowVideoSinkLayerHost {
  private var sinks: [WeakLayerBox] = []; private let pendingLock = NSLock()
  private(set) var latestContents: AnyObject?, latestPixelBuffer: CVPixelBuffer?, latestCGImage: CGImage?, latestLogicalSize: CGSize = .zero, usesHardwareSourceRect = false
  var onFirstFrame: ((CGSize) -> Void)?; nonisolated(unsafe) var onFrameEnqueued: (@Sendable () -> Void)?
  nonisolated(unsafe) private var pendingSurface: IOSurfaceRef?, pendingPixelBuffer: CVPixelBuffer?, pendingLogicalSize: CGSize = .zero, hasPendingSurface = false
  nonisolated(unsafe) private var pendingGeneration: UInt64 = 0
  private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

  static func clearCIContextCaches() { sharedCIContext.clearCaches() }

  func attach(layer: CALayer) {
    sinks.removeAll { $0.layer == nil }
    if !sinks.contains(where: { $0.layer === layer }) { sinks.append(WeakLayerBox(layer)) }
    if layer.contents as AnyObject? !== latestContents {
      CATransaction.begin(); CATransaction.setDisableActions(true); layer.contents = latestContents; CATransaction.commit()
    }
  }
  func detach(layer: CALayer) {
    sinks.removeAll { $0.layer == nil || $0.layer === layer }
    CATransaction.begin(); CATransaction.setDisableActions(true); layer.contents = nil; CATransaction.commit()
  }
  func setUsesHardwareSourceRect(_ active: Bool) { usesHardwareSourceRect = active }
  nonisolated func currentGeneration() -> UInt64 { pendingLock.withLock { pendingGeneration } }
  nonisolated func enqueuePendingSurface(_ surface: IOSurfaceRef, pixelBuffer: CVPixelBuffer, logicalSize: CGSize, expectedGeneration: UInt64? = nil) {
    let accepted = pendingLock.withLock { () -> Bool in
      if let exp = expectedGeneration, exp != pendingGeneration { return false }
      pendingSurface = surface; pendingPixelBuffer = pixelBuffer; pendingLogicalSize = logicalSize; hasPendingSurface = true
      return true
    }
    if accepted { onFrameEnqueued?() }
  }
  func flushPendingFrameIfNeeded() -> Bool {
    guard let (s, pb, sz) = pendingLock.withLock({ () -> (IOSurfaceRef, CVPixelBuffer, CGSize)? in
      guard hasPendingSurface, let s = pendingSurface, let pb = pendingPixelBuffer else { return nil }
      let o = (s, pb, pendingLogicalSize); hasPendingSurface = false; pendingSurface = nil; pendingPixelBuffer = nil; return o
    }) else { return false }
    deliver(s as AnyObject, pb, nil, sz, wrap: false); return true
  }
  func pushCGImage(_ cg: CGImage, logicalSize: CGSize) { deliver(cg as AnyObject, nil, cg, logicalSize, wrap: true) }
  private func deliver(_ obj: AnyObject, _ pb: CVPixelBuffer?, _ cg: CGImage?, _ sz: CGSize, wrap: Bool) {
    let first = latestContents == nil; latestContents = obj; latestPixelBuffer = pb; latestCGImage = cg
    if sz.width.isFinite && sz.height.isFinite && sz.width > 10 && sz.height > 10 { latestLogicalSize = sz }
    if wrap { CATransaction.begin(); CATransaction.setDisableActions(true) }
    sinks.removeAll { $0.layer == nil }; sinks.forEach { $0.layer?.contents = obj }
    if wrap { CATransaction.commit() }
    if first { onFirstFrame?(latestLogicalSize) }
  }
  func releaseBuffers() {
    pendingLock.withLock { pendingGeneration &+= 1; hasPendingSurface = false; pendingSurface = nil; pendingPixelBuffer = nil }
    latestContents = nil; latestPixelBuffer = nil; latestCGImage = nil
    CATransaction.begin(); CATransaction.setDisableActions(true)
    sinks.removeAll { $0.layer == nil }; sinks.forEach { $0.layer?.contents = nil }
    CATransaction.commit()
  }
  func snapshotNSImage() -> NSImage? {
    let sz = (latestLogicalSize.width.isFinite && latestLogicalSize.height.isFinite && latestLogicalSize.width > 10 && latestLogicalSize.height > 10) ? latestLogicalSize : NSSize(width: 1200, height: 800)
    if let cg = latestCGImage { return NSImage(cgImage: cg, size: sz) }
    return latestPixelBuffer.flatMap { let ci = CIImage(cvPixelBuffer: $0); return Self.sharedCIContext.createCGImage(ci, from: ci.extent).map { NSImage(cgImage: $0, size: sz) } }
  }
}

enum StreamCallback {
  static func belongsToCurrentStream(_ incoming: AnyObject, _ current: AnyObject?, accepting: Bool) -> Bool {
    accepting && current === incoming
  }
}

private final class ManagedWindowStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private enum Phase { case idle, starting, running, stopping, stopped }
  private struct State {
    var phase: Phase = .idle
    var generation: UInt64 = 0
    var windowSize: CGSize
    var cropROI: CropROI
    var targetPointSize: CGSize
    var currentFPS: Int32
    var stream: SCStream?
    var fallbackTask: Task<Void, Never>?
    var hostGen: UInt64
  }

  let entityId: String, windowId: UInt32
  private let stateLock = NSLock(), sampleQueue: DispatchQueue, backingScale: CGFloat
  private weak var host: WindowVideoSinkLayerHost?
  private var state: State
  var onDidStop: (@Sendable (Error?) -> Void)?
  var isStopped: Bool { stateLock.withLock { state.phase == .stopping || state.phase == .stopped } }

  init(entityId: String, window: SCWindow, roi: CropROI, targetPointSize: CGSize, fps: Int32, backingScale: CGFloat, host: WindowVideoSinkLayerHost) {
    self.entityId = entityId; self.windowId = window.windowID; self.backingScale = backingScale; self.host = host
    let safeSize = (window.frame.size.width.isFinite && window.frame.size.height.isFinite && window.frame.size.width > 0 && window.frame.size.height > 0) ? window.frame.size : CGSize(width: 1200, height: 800)
    self.state = State(windowSize: safeSize, cropROI: roi, targetPointSize: targetPointSize, currentFPS: fps, hostGen: host.currentGeneration())
    self.sampleQueue = DispatchQueue(label: "macstage.scstream.\(window.windowID)", qos: fps >= 30 ? .userInitiated : .utility)
    super.init()
  }

  private func isGenerationLive(_ gen: UInt64) -> Bool {
    stateLock.withLock { (state.phase == .starting || state.phase == .running) && state.generation == gen }
  }

  func start(with win: SCWindow) async throws {
    let startInfo: (gen: UInt64, roi: CropROI, pts: CGSize, fps: Int32)? = stateLock.withLock {
      guard state.phase == .idle else { return nil }
      state.phase = .starting; state.generation &+= 1
      return (state.generation, state.cropROI, state.targetPointSize, state.currentFPS)
    }
    guard let info = startInfo else { throw CancellationError() }
    let sz = (win.frame.size.width.isFinite && win.frame.size.height.isFinite && win.frame.size.width > 0 && win.frame.size.height > 0) ? win.frame.size : CGSize(width: 1200, height: 800)
    let filter = SCContentFilter(desktopIndependentWindow: win)
    let (cfg, hw) = makeConfig(sz, info.roi, info.pts, info.fps)
    await MainActor.run { host?.setUsesHardwareSourceRect(hw) }
    guard isGenerationLive(info.gen) else { throw CancellationError() }

    let s = SCStream(filter: filter, configuration: cfg, delegate: self)
    do {
      try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
    } catch {
      stateLock.withLock { state.phase = .stopped; state.stream = nil }
      throw error
    }
    let registered = stateLock.withLock { () -> Bool in
      guard state.phase == .starting && state.generation == info.gen else { return false }
      state.stream = s; state.windowSize = sz
      return true
    }
    guard registered else {
      try? s.removeStreamOutput(self, type: .screen)
      throw CancellationError()
    }

    let boxS = UncheckedSendableBox(value: s)
    do {
      try await runWithHardTimeout(seconds: 3.0) {
        try await boxS.value.startCapture()
        return UncheckedSendableBox(value: ())
      }
    } catch {
      try? s.removeStreamOutput(self, type: .screen)
      let shouldStop = stateLock.withLock { () -> Bool in
        let had = state.stream === s
        if had { state.stream = nil }
        state.phase = .stopped
        state.generation &+= 1
        return had
      }
      if shouldStop {
        _ = try? await runWithHardTimeout(seconds: 1.5) {
          try await boxS.value.stopCapture()
          return UncheckedSendableBox(value: ())
        }
      }
      throw error
    }

    let promoted = stateLock.withLock { () -> Bool in
      guard state.phase == .starting && state.generation == info.gen && state.stream === s else { return false }
      state.phase = .running
      return true
    }
    guard promoted else {
      try? s.removeStreamOutput(self, type: .screen)
      _ = try? await runWithHardTimeout(seconds: 1.5) {
        try await boxS.value.stopCapture()
        return UncheckedSendableBox(value: ())
      }
      stateLock.withLock { if state.stream === s { state.stream = nil }; state.phase = .stopped }
      throw CancellationError()
    }

    let boxFilter = UncheckedSendableBox(value: filter), boxCfg = UncheckedSendableBox(value: cfg)
    let fb = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !Task.isCancelled, let self, self.isGenerationLive(info.gen), let h = self.host, h.latestContents == nil else { return }
      guard let cg = try? await runWithHardTimeout(seconds: 1.8, operation: {
        let img = try await SCScreenshotManager.captureImage(contentFilter: boxFilter.value, configuration: boxCfg.value)
        return UncheckedSendableBox(value: img)
      }) else { return }
      guard !Task.isCancelled, self.isGenerationLive(info.gen), let h2 = self.host, h2.latestContents == nil else { return }
      h2.pushCGImage(cg, logicalSize: sz)
    }
    let oldFb: Task<Void, Never>? = stateLock.withLock {
      if state.phase == .running && state.generation == info.gen {
        let prev = state.fallbackTask; state.fallbackTask = fb; return prev
      }
      fb.cancel(); return nil
    }
    oldFb?.cancel()
  }

  func updateIfNeeded(win: SCWindow, roi: CropROI, pts: CGSize, fps: Int32) async {
    let next = win.frame.size
    guard next.width.isFinite && next.height.isFinite && next.width > 0 && next.height > 0 else { return }
    let updateCtx: (SCStream, UInt64)? = stateLock.withLock {
      guard state.phase == .running, let active = state.stream else { return nil }
      let prev = state.windowSize, prevPts = state.targetPointSize
      let changed = abs(next.width - prev.width) > 4 || abs(next.height - prev.height) > 4
        || abs(pts.width - prevPts.width) > 16 || abs(pts.height - prevPts.height) > 16
        || roi != state.cropROI || fps != state.currentFPS
      guard changed else { return nil }
      state.windowSize = next; state.cropROI = roi; state.targetPointSize = pts; state.currentFPS = fps
      return (active, state.generation)
    }
    guard let (active, gen) = updateCtx else { return }
    let (cfg, hw) = makeConfig(next, roi, pts, fps)
    await MainActor.run { host?.setUsesHardwareSourceRect(hw) }
    guard isGenerationLive(gen) else { return }
    let boxActive = UncheckedSendableBox(value: active), boxCfg = UncheckedSendableBox(value: cfg)
    _ = try? await runWithHardTimeout(seconds: 2.0) {
      try await boxActive.value.updateConfiguration(boxCfg.value)
      return UncheckedSendableBox(value: ())
    }
  }

  @discardableResult
  func stop() -> Task<Void, Never>? {
    let (streamToStop, fbToCancel): (SCStream?, Task<Void, Never>?) = stateLock.withLock {
      if state.phase == .stopped { return (nil, nil) }
      let s = state.stream, fb = state.fallbackTask
      state.stream = nil; state.fallbackTask = nil; state.generation &+= 1; state.phase = .stopping
      return (s, fb)
    }
    fbToCancel?.cancel()
    guard let s = streamToStop else {
      stateLock.withLock { state.phase = .stopped }
      return nil
    }
    try? s.removeStreamOutput(self, type: .screen)
    let boxS = UncheckedSendableBox(value: s)
    return Task.detached(priority: .utility) { [weak self] in
      _ = try? await runWithHardTimeout(seconds: 2.0) {
        try await boxS.value.stopCapture()
        return UncheckedSendableBox(value: ())
      }
      guard let self else { return }
      self.stateLock.withLock { self.state.phase = .stopped }
    }
  }

  private func makeConfig(_ sz: CGSize, _ rawRoi: CropROI, _ pts: CGSize, _ fps: Int32) -> (SCStreamConfiguration, Bool) {
    let cfg = SCStreamConfiguration(), roi = rawRoi.clamped()
    let safeSz = (sz.width.isFinite && sz.height.isFinite && sz.width > 0 && sz.height > 0) ? sz : CGSize(width: 1200, height: 800)
    let full = CGRect(origin: .zero, size: safeSz); var src = full
    if roi != .full {
      let inter = full.intersection(CGRect(x: roi.x * safeSz.width, y: roi.y * safeSz.height, width: roi.width * safeSz.width, height: roi.height * safeSz.height))
      if inter.width >= 100 && inter.height >= 80 { src = inter; cfg.sourceRect = inter }
    }
    let w = max(120.0, src.width), h = max(80.0, src.height)
    let maxDim: CGFloat = fps >= 30 ? 2200 : 1280
    let desiredW = (pts.width.isFinite && pts.width > 80) ? min(w, pts.width * 1.15) : w
    var pxW = min(maxDim, max(440, desiredW * backingScale))
    var pxH = pxW * (h / w)
    if pxH > maxDim { pxH = maxDim; pxW = max(120, pxH * (w / h)) }
    cfg.width = max(120, min(Int(maxDim), Int(pxW.rounded())))
    cfg.height = max(120, min(Int(maxDim), Int(pxH.rounded())))
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: max(1, fps))
    cfg.queueDepth = 4; cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false; cfg.scalesToFit = true
    return (cfg, roi != .full && src != full)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen else { return }
    let meta: (CGSize, UInt64)? = stateLock.withLock {
      guard StreamCallback.belongsToCurrentStream(stream, state.stream, accepting: state.phase == .running || state.phase == .starting) else { return nil }
      return (state.windowSize, state.hostGen)
    }
    guard let (winSize, hostGen) = meta,
          let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
          let raw = att.first?[.status] as? Int, let st = SCFrameStatus(rawValue: raw), st == .complete || st == .started,
          let pb = CMSampleBufferGetImageBuffer(sb),
          let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
    host?.enqueuePendingSurface(surf, pixelBuffer: pb, logicalSize: winSize, expectedGeneration: hostGen)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    let stopped: (accepted: Bool, fallback: Task<Void, Never>?) = stateLock.withLock {
      guard StreamCallback.belongsToCurrentStream(stream, state.stream, accepting: state.phase == .running || state.phase == .starting)
      else { return (false, nil) }
      let f = state.fallbackTask; state.stream = nil; state.fallbackTask = nil; state.generation &+= 1; state.phase = .stopped
      return (true, f)
    }
    guard stopped.accepted else { return }
    stopped.fallback?.cancel()
    try? stream.removeStreamOutput(self, type: .screen)
    onDidStop?(error)
  }
}

@MainActor
final class WindowStreamPool {
  enum SyncStatus { case ok([String: CGSize]), permissionDenied([String: CGSize]), failed([String: CGSize]) }

  private var hostsById: [String: WindowVideoSinkLayerHost] = [:], streamsById: [String: ManagedWindowStream] = [:], cachedSizes: [String: CGSize] = [:]
  private var lastSyncedSpecs: [CaptureTargetSpec] = [], pendingSpecs: [CaptureTargetSpec]?
  private var stoppingByWindowId: [UInt32: Task<Void, Never>] = [:], failureBackoffById: [String: (count: Int, until: TimeInterval)] = [:]
  private var isSyncing = false, stopGen: UInt64 = 0
  private let flushLock = OSAllocatedUnfairLock(initialState: false)
  var activeStreamCount: Int { streamsById.count }; var retainedHostCount: Int { hostsById.count }; var onFirstFrameForEntity: ((String, CGSize) -> Void)?

  nonisolated func requestCoalescedFlush() {
    guard flushLock.withLock({ if $0 { return false }; $0 = true; return true }) else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }; self.flushLock.withLock { $0 = false }; guard !self.hostsById.isEmpty else { return }
      CATransaction.begin(); CATransaction.setDisableActions(true); self.hostsById.values.forEach { _ = $0.flushPendingFrameIfNeeded() }; CATransaction.commit()
    }
  }
  func existingHost(for entityId: String) -> WindowVideoSinkLayerHost? { hostsById[entityId] }
  func host(for entityId: String) -> WindowVideoSinkLayerHost {
    if let ex = hostsById[entityId] { return ex }
    let h = WindowVideoSinkLayerHost()
    h.onFirstFrame = { [weak self] sz in self?.failureBackoffById.removeValue(forKey: entityId); self?.onFirstFrameForEntity?(entityId, sz) }
    h.onFrameEnqueued = { [weak self] in self?.requestCoalescedFlush() }
    hostsById[entityId] = h; return h
  }
  func pruneHosts(keeping activeEntityIds: Set<String>) {
    for eid in Array(hostsById.keys) where !activeEntityIds.contains(eid) {
      hostsById.removeValue(forKey: eid)?.releaseBuffers(); cachedSizes.removeValue(forKey: eid); failureBackoffById.removeValue(forKey: eid)
    }
  }
  private func stopStreamTracked(_ m: ManagedWindowStream) {
    let wid = m.windowId
    if let task = m.stop() {
      stoppingByWindowId[wid] = task
      Task { @MainActor [weak self] in
        await task.value
        if self?.stoppingByWindowId[wid] == task { self?.stoppingByWindowId.removeValue(forKey: wid) }
      }
    }
  }
  private func recordFailure(for entityId: String) {
    let prev = failureBackoffById[entityId]?.count ?? 0
    let delay = min(30.0, pow(2.0, Double(min(4, prev))) * 2.0)
    failureBackoffById[entityId] = (prev + 1, ProcessInfo.processInfo.systemUptime + delay)
  }
  func stopAll() {
    stopGen &+= 1; lastSyncedSpecs.removeAll(); pendingSpecs = nil; failureBackoffById.removeAll()
    for s in streamsById.values { stopStreamTracked(s) }
    streamsById.removeAll(); pruneHosts(keeping: []); WindowVideoSinkLayerHost.clearCIContextCaches()
  }
  func syncStreams(specs: [CaptureTargetSpec]) async -> [String: CGSize] {
    switch await syncStreamsWithStatus(specs: specs) {
    case .ok(let s), .permissionDenied(let s), .failed(let s): return s
    }
  }
  func syncStreamsWithStatus(specs: [CaptureTargetSpec]) async -> SyncStatus {
    if specs.isEmpty { stopAll(); return .ok(cachedSizes) }
    if isSyncing { pendingSpecs = specs; return .ok(cachedSizes) }
    isSyncing = true; defer { isSyncing = false }
    var currentSpecs = specs
    var lastStatus: SyncStatus = .ok(cachedSizes)
    while true {
      pendingSpecs = nil
      lastStatus = await performSingleSync(specs: currentSpecs)
      guard let queued = pendingSpecs else { break }
      if queued.isEmpty { pendingSpecs = nil; stopAll(); return .ok(cachedSizes) }
      currentSpecs = queued
    }
    return lastStatus
  }
  private func performSingleSync(specs: [CaptureTargetSpec]) async -> SyncStatus {
    let capped = Array(specs.sorted { ($0.highPriority ? 1 : 0) > ($1.highPriority ? 1 : 0) }.prefix(6))
    let now = ProcessInfo.processInfo.systemUptime
    let allSatisfied = capped.allSatisfy { spec in
      if let s = streamsById[spec.entity.id], !s.isStopped { return true }
      if let bo = failureBackoffById[spec.entity.id], now < bo.until { return true }
      return false
    }
    if capped == lastSyncedSpecs, allSatisfied { return .ok(cachedSizes) }
    let gen = stopGen, scale = max(1, min(2, NSScreen.main?.backingScaleFactor ?? 2))
    do {
      let wins = try await LiveWindowCaptureService.sharedShareableContent().windows.filter {
        $0.owningApplication != nil && $0.owningApplication?.bundleIdentifier != BundleID.macStage
          && $0.frame.width >= 120 && $0.frame.height >= 80 && $0.windowLayer == 0
      }
      guard stopGen == gen else { return .ok(cachedSizes) }
      let desiredIds = Set(capped.map(\.entity.id))
      for (eid, s) in Array(streamsById) where !desiredIds.contains(eid) {
        stopStreamTracked(s); streamsById.removeValue(forKey: eid)
      }
      pruneHosts(keeping: desiredIds)
      var sizes: [String: CGSize] = [:]
      for spec in capped {
        guard stopGen == gen else { return .ok(cachedSizes) }
        let ent = spec.entity
        guard let win = SCWindowMatcher.match(entity: ent, in: wins) else {
          if let old = streamsById.removeValue(forKey: ent.id) { stopStreamTracked(old); hostsById[ent.id]?.releaseBuffers() }
          recordFailure(for: ent.id); continue
        }
        sizes[ent.id] = win.frame.size
        let fps: Int32 = spec.highPriority ? 30 : 8, roi = spec.useHardwareCrop ? spec.cropROI : .full
        if let ex = streamsById[ent.id] {
          if ex.windowId == win.windowID && !ex.isStopped {
            await ex.updateIfNeeded(win: win, roi: roi, pts: spec.targetPointSize, fps: fps)
            guard stopGen == gen else { return .ok(cachedSizes) }
            continue
          }
          stopStreamTracked(ex); streamsById.removeValue(forKey: ent.id)
        }
        if let bo = failureBackoffById[ent.id], ProcessInfo.processInfo.systemUptime < bo.until { continue }
        if let pendingStop = stoppingByWindowId[win.windowID] {
          await pendingStop.value
          guard stopGen == gen else { return .ok(cachedSizes) }
        }
        let targetHost = host(for: ent.id)
        let m = ManagedWindowStream(entityId: ent.id, window: win, roi: roi, targetPointSize: spec.targetPointSize, fps: fps, backingScale: scale, host: targetHost)
        m.onDidStop = { [weak self, weak m] err in
          Task { await LiveWindowCaptureService.invalidateShareableContentCache() }
          Task { @MainActor [weak self, weak m] in
            guard let self, let m else { return }
            if self.streamsById[ent.id] === m {
              self.streamsById.removeValue(forKey: ent.id)
              self.hostsById[ent.id]?.releaseBuffers()
              self.lastSyncedSpecs.removeAll()
              self.recordFailure(for: ent.id)
            }
            if let err, LiveWindowCaptureService.isPermissionDeniedError(err) {
              self.stopAll()
            }
          }
        }
        do {
          try await m.start(with: win)
          guard stopGen == gen else { stopStreamTracked(m); return .ok(cachedSizes) }
          streamsById[ent.id] = m
          failureBackoffById.removeValue(forKey: ent.id)
        } catch {
          stopStreamTracked(m)
          if LiveWindowCaptureService.isPermissionDeniedError(error) {
            stopAll()
            return .permissionDenied(cachedSizes)
          }
          recordFailure(for: ent.id)
          Task { await LiveWindowCaptureService.invalidateShareableContentCache() }
        }
      }
      lastSyncedSpecs = capped; cachedSizes = sizes; return .ok(sizes)
    } catch {
      if LiveWindowCaptureService.isPermissionDeniedError(error) {
        stopAll()
        return .permissionDenied(cachedSizes)
      }
      return .failed(cachedSizes)
    }
  }
}

private actor ShareableContentCache {
  static let shared = ShareableContentCache()
  private var cached: UncheckedSendableBox<SCShareableContent>?, fetchedAt: TimeInterval = 0
  private var inFlight: Task<UncheckedSendableBox<SCShareableContent>, Error>?

  func invalidate() { cached = nil; fetchedAt = 0 }

  func get(maxAge: TimeInterval) async throws -> SCShareableContent {
    let now = ProcessInfo.processInfo.systemUptime
    if let cached, maxAge > 0, now - fetchedAt <= maxAge { return cached.value }
    if let inFlight { return try await inFlight.value.value }
    let t = Task<UncheckedSendableBox<SCShareableContent>, Error> {
      let c = try await runWithHardTimeout(seconds: 3.0) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return UncheckedSendableBox(value: content)
      }
      return UncheckedSendableBox(value: c)
    }
    inFlight = t; defer { inFlight = nil }
    let c = try await t.value
    cached = c; fetchedAt = ProcessInfo.processInfo.systemUptime
    return c.value
  }
}

@MainActor
final class LiveWindowCaptureService: ObservableObject {
  @Published var windowSizesByEntityId: [String: CGSize] = [:]
  @Published var isAuthorized = CGPreflightScreenCaptureAccess()
  @Published var frameTickVersion = 0
  var hasNativeScreenAccess: Bool { isAuthorized }; var isPausedForInteraction = false; let streamPool = WindowStreamPool()
  private var targetSpecs: [CaptureTargetSpec] = [], loopTask: Task<Void, Never>?, resignStopTask: Task<Void, Never>?
  private var isStarted = false, isCapturing = false, pendingTick = false, isSystemSuspended = false, authBackoffUntil: TimeInterval = 0
  nonisolated(unsafe) private var activeObservers: [NSObjectProtocol] = [], workspaceObservers: [NSObjectProtocol] = []

  deinit {
    activeObservers.forEach { NotificationCenter.default.removeObserver($0) }
    workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
  }

  nonisolated static func sharedShareableContent(maxAgeSeconds: TimeInterval = 1.0) async throws -> SCShareableContent {
    try await ShareableContentCache.shared.get(maxAge: maxAgeSeconds)
  }
  nonisolated static func invalidateShareableContentCache() async { await ShareableContentCache.shared.invalidate() }
  nonisolated static func isPermissionDeniedError(_ error: Error) -> Bool {
    let ns = error as NSError
    return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.userDeclined.rawValue
  }

  func start() {
    isStarted = true
    streamPool.onFirstFrameForEntity = { [weak self] eid, sz in
      guard let self else { return }
      if sz.width.isFinite && sz.height.isFinite && sz.width > 10 && sz.height > 10 { self.windowSizesByEntityId[eid] = sz }
      self.isAuthorized = true; self.authBackoffUntil = 0; self.frameTickVersion &+= 1
    }
    if activeObservers.isEmpty {
      let nc = NotificationCenter.default
      activeObservers = [
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.resignStopTask?.cancel(); self.resignStopTask = nil
            guard !self.isSystemSuspended, !self.targetSpecs.isEmpty, !self.isPausedForInteraction else { return }
            Task { [weak self] in await self?.syncTick() }
          }
        },
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.scheduleResignStopIfNeeded()
          }
        },
      ]
    }
    if workspaceObservers.isEmpty {
      let ws = NSWorkspace.shared.notificationCenter
      let suspendNames: [NSNotification.Name] = [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
      let resumeNames: [NSNotification.Name] = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]
      workspaceObservers = suspendNames.map { n in
        ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.isSystemSuspended = true; self.resignStopTask?.cancel(); self.resignStopTask = nil
            self.streamPool.stopAll()
          }
        }
      } + resumeNames.map { n in
        ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self else { return }
            self.isSystemSuspended = false
            Task { [weak self] in
              await LiveWindowCaptureService.invalidateShareableContentCache()
              guard let self, !self.isSystemSuspended, !self.targetSpecs.isEmpty, !self.isPausedForInteraction else { return }
              await self.syncTick()
            }
          }
        }
      } + [
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { _ in
          Task { await LiveWindowCaptureService.invalidateShareableContentCache() }
        },
      ]
    }
    syncLoop()
  }

  func stop() {
    isStarted = false; loopTask?.cancel(); loopTask = nil; resignStopTask?.cancel(); resignStopTask = nil
    activeObservers.forEach { NotificationCenter.default.removeObserver($0) }; activeObservers.removeAll()
    workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; workspaceObservers.removeAll()
    streamPool.stopAll()
  }

  private func scheduleResignStopIfNeeded() {
    guard !targetSpecs.contains(where: \.highPriority) else { return }
    resignStopTask?.cancel()
    resignStopTask = Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 2_500_000_000)
      guard !Task.isCancelled, let self else { return }
      self.resignStopTask = nil
      if self.isSystemSuspended || (!NSApp.isActive && !self.targetSpecs.contains(where: \.highPriority)) {
        self.streamPool.stopAll()
      }
    }
  }

  private func syncLoop() {
    guard isStarted && !targetSpecs.isEmpty else { loopTask?.cancel(); loopTask = nil; return }
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self, !self.isPausedForInteraction, !self.isSystemSuspended { await self.syncTick() }
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_100_000_000))
      }
    }
  }

  func updateSpecs(_ specs: [CaptureTargetSpec]) {
    guard specs != targetSpecs else { return }
    targetSpecs = specs
    let liveIds = Set(specs.map(\.entity.id))
    if liveIds.isEmpty {
      if !windowSizesByEntityId.isEmpty { windowSizesByEntityId.removeAll() }
    } else if windowSizesByEntityId.count > max(liveIds.count, 32) {
      windowSizesByEntityId = windowSizesByEntityId.filter { liveIds.contains($0.key) }
    }
    syncLoop()
    if specs.isEmpty {
      resignStopTask?.cancel(); resignStopTask = nil
      if streamPool.activeStreamCount > 0 || streamPool.retainedHostCount > 0 { streamPool.stopAll() }
      return
    }
    if isAuthorized && !isPausedForInteraction && !isSystemSuspended && (NSApp.isActive || specs.contains(where: \.highPriority)) {
      Task { [weak self] in await self?.syncTick() }
    }
  }

  func existingLayerHost(for entityId: String) -> WindowVideoSinkLayerHost? { streamPool.existingHost(for: entityId) }
  func layerHost(for entityId: String) -> WindowVideoSinkLayerHost { streamPool.host(for: entityId) }
  func snapshotNSImage(for entityId: String) -> NSImage? { streamPool.existingHost(for: entityId)?.snapshotNSImage() }
  func captureImmediate(for entityId: String) async { if isAuthorized && !isSystemSuspended { await syncTick() } }
  func triggerNativeScreenPermissionPrompt() async -> Bool {
    authBackoffUntil = 0
    let ok = updateAuth(CGPreflightScreenCaptureAccess() ? true : CGRequestScreenCaptureAccess())
    if ok && !isSystemSuspended { await syncTick() }
    return ok
  }
  private func updateAuth(_ granted: Bool) -> Bool { if isAuthorized != granted { isAuthorized = granted }; return granted }

  private func syncTick() async {
    let specs = targetSpecs
    if isSystemSuspended || specs.isEmpty || (!NSApp.isActive && !specs.contains(where: \.highPriority)) {
      if isSystemSuspended || specs.isEmpty {
        if streamPool.activeStreamCount > 0 || (specs.isEmpty && streamPool.retainedHostCount > 0) { streamPool.stopAll() }
      } else if streamPool.activeStreamCount > 0, resignStopTask == nil {
        scheduleResignStopIfNeeded()
      }
      return
    }
    if ProcessInfo.processInfo.systemUptime < authBackoffUntil { return }
    if isCapturing { pendingTick = true; return }
    isCapturing = true; defer { isCapturing = false }
    while !Task.isCancelled {
      pendingTick = false
      let curSpecs = targetSpecs
      guard !isSystemSuspended, !curSpecs.isEmpty, (NSApp.isActive || curSpecs.contains(where: \.highPriority)) else {
        if isSystemSuspended || curSpecs.isEmpty { streamPool.stopAll() }
        break
      }
      guard updateAuth(CGPreflightScreenCaptureAccess()) else { streamPool.stopAll(); break }
      let status = await streamPool.syncStreamsWithStatus(specs: curSpecs)
      switch status {
      case .ok(let sizes):
        var changed = false
        for (k, s) in sizes where windowSizesByEntityId[k] != s { windowSizesByEntityId[k] = s; changed = true }
        if changed { frameTickVersion &+= 1 }
      case .permissionDenied:
        _ = updateAuth(false)
        authBackoffUntil = ProcessInfo.processInfo.systemUptime + 15.0
        streamPool.stopAll()
        return
      case .failed:
        break
      }
      if !pendingTick { break }
    }
  }

  nonisolated static func computeExactROIRect(roi rawRoi: CropROI) -> CGRect {
    let r = rawRoi.clamped(), nx = min(1, max(0, r.x)), nw = min(1 - nx, max(0.15, r.width)), ny = min(1, max(0, r.y)), nh = min(1 - ny, max(0.15, r.height))
    return CGRect(x: nx, y: min(1 - nh, max(0, 1 - ny - nh)), width: nw, height: nh)
  }
}

struct IOSurfaceLayerNSView: NSViewRepresentable {
  let host: WindowVideoSinkLayerHost; let contentsGravity: CALayerContentsGravity; let contentsRect: CGRect
  func makeNSView(context: Context) -> LayerHostNSView {
    let v = LayerHostNSView(); v.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect)
    if let l = v.layer { host.attach(layer: l) }
    return v
  }
  func updateNSView(_ v: LayerHostNSView, context: Context) {
    v.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect)
    if let l = v.layer { host.attach(layer: l) }
  }
  static func dismantleNSView(_ v: LayerHostNSView, coordinator: ()) {
    if let l = v.layer { v.videoHost?.detach(layer: l) }
    v.videoHost = nil
  }
}

final class LayerHostNSView: NSView {
  weak var videoHost: WindowVideoSinkLayerHost?; var targetGravity: CALayerContentsGravity = .resizeAspect, targetContentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
  private var lastGravity: CALayerContentsGravity?, lastRect: CGRect?, lastScale: CGFloat = 0; private weak var lastContents: AnyObject?
  override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }; required init?(coder: NSCoder) { super.init(coder: coder); wantsLayer = true }
  override var wantsUpdateLayer: Bool { true }
  override func makeBackingLayer() -> CALayer { let l = CALayer(); l.masksToBounds = true; l.magnificationFilter = .linear; l.minificationFilter = .linear; return l }
  func configure(host: WindowVideoSinkLayerHost, gravity: CALayerContentsGravity, contentsRect: CGRect) { videoHost = host; targetGravity = gravity; targetContentsRect = contentsRect; wantsLayer = true; applyProps() }
  override func layout() { super.layout(); applyProps() }; override func updateLayer() { applyProps() }
  private func applyProps() {
    guard let l = layer else { return }; let sc = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2, c = videoHost?.latestContents
    guard lastGravity != targetGravity || lastRect != targetContentsRect || lastScale != sc || lastContents !== c else { return }
    lastGravity = targetGravity; lastRect = targetContentsRect; lastScale = sc; lastContents = c
    CATransaction.begin(); CATransaction.setDisableActions(true); l.contentsGravity = targetGravity; l.contentsRect = targetContentsRect; l.contentsScale = sc; l.contents = c; CATransaction.commit()
  }
}

struct LiveWindowSurfaceView: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity; var overrideROI: CropROI? = nil; var compact = false; var cornerRadius: CGFloat = 18
  var body: some View { LiveWindowSurfaceContent(captureService: store.captureService, entity: entity, overrideROI: overrideROI, compact: compact, cornerRadius: cornerRadius) }
}

private struct LiveWindowSurfaceContent: View {
  @EnvironmentObject var store: MissionStore; @ObservedObject var captureService: LiveWindowCaptureService
  let entity: StageEntity; let overrideROI: CropROI?; let compact: Bool; let cornerRadius: CGFloat; @State private var isDropTargeted = false
  var body: some View {
    let p = StagePalette(theme: store.theme), auth = captureService.isAuthorized, existingHost = captureService.existingLayerHost(for: entity.id), shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let hasFrame = entity.windowCount > 0 && (captureService.windowSizesByEntityId[entity.id] != nil || existingHost?.latestContents != nil), roi = (overrideROI ?? store.effectiveCropROI(for: entity)).clamped()
    let uv = ((overrideROI == nil && (existingHost?.usesHardwareSourceRect ?? false)) || roi == .full) ? CGRect(x: 0, y: 0, width: 1, height: 1) : LiveWindowCaptureService.computeExactROIRect(roi: roi)
    ZStack {
      shape.fill(p.isDark ? Color(red: 0.055, green: 0.062, blue: 0.085) : Color.black.opacity(0.04))
      if hasFrame && auth { IOSurfaceLayerNSView(host: existingHost ?? captureService.layerHost(for: entity.id), contentsGravity: .resize, contentsRect: uv).clipShape(shape) } else {
        VStack(spacing: 8) {
          RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: compact ? 32 : 42, cornerRadius: 10)
          Text(!auth ? "请在「系统设置 → 录屏与系统录音」打开 MacStage 开关，随后点「重载生效」" : (entity.windowCount > 0 ? "正在同步实时视频流…" : "当前无可见桌面窗口")).font(.system(size: 11.5, weight: auth ? .regular : .medium)).foregroundColor(p.textSecondary).multilineTextAlignment(.center)
          if !auth { HStack(spacing: 8) { pillBtn("开启实时取景授权", "camera.viewfinder", p.accent, p.isDark ? .black : .white) { store.requestScreenCaptureAuth() }; pillBtn("已开启？重载生效", "arrow.clockwise", p.inputBg, p.textPrimary) { store.relaunchApp() } } } else { Button("切到外部原窗口") { store.explicitActivateEntityApp(entity) }.font(.system(size: 11, weight: .medium)).buttonStyle(.plain).foregroundColor(p.accent) }
        }.padding(16)
      }
      if isDropTargeted { shape.strokeBorder(p.accent, style: StrokeStyle(lineWidth: 2.2, dash: [6, 4])).background(p.accent.opacity(0.16)).overlay(Label(entity.kind == .agent ? "松开以向 \(entity.name) 发送路径/文件" : "松开以直接向 \(entity.name) 发送图片/文件", systemImage: "tray.and.arrow.down.fill").font(.system(size: 12, weight: .semibold)).foregroundColor(p.textPrimary).padding(.horizontal, 14).padding(.vertical, 7).background(p.cardElevatedBg, in: Capsule())) }
    }.clipShape(shape).overlay(shape.strokeBorder(p.rimBorder, lineWidth: 1)).onDrop(of: [.fileURL, .text], isTargeted: $isDropTargeted) { handleDrop($0) }
  }
  private func pillBtn(_ title: String, _ icon: String, _ bg: Color, _ fg: Color, action: @escaping () -> Void) -> some View { Button(action: action) { Label(title, systemImage: icon).font(.system(size: 11, weight: .semibold)).foregroundColor(fg).padding(.horizontal, 11).padding(.vertical, 5).background(bg, in: Capsule()) }.buttonStyle(.plain) }
  private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
    if let it = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) { it.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { raw, _ in if let p = ((raw as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? (raw as? URL) ?? (raw as? String).flatMap(URL.init(string:)))?.path { Task { @MainActor in store.deliverPayloadToEntity(entity: entity, filePath: p, image: nil, text: nil) } } }; return true }
    guard let it = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }) else { return false }
    it.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { raw, _ in guard let t = (raw as? String) ?? (raw as? Data).flatMap({ String(data: $0, encoding: .utf8) }), !t.isEmpty else { return }; let isFile = t.hasPrefix("/") && !t.hasPrefix("/Volumes/") && FileManager.default.fileExists(atPath: t); Task { @MainActor in store.deliverPayloadToEntity(entity: entity, filePath: isFile ? t : nil, image: nil, text: isFile ? nil : t) } }; return true
  }
}
