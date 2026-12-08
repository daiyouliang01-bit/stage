import Cocoa
import ScreenCaptureKit

struct CaptureTargetSpec: Equatable {
  let entity: StageEntity; let highPriority: Bool; let cropROI: CropROI
  var targetPointSize: CGSize = .zero; var useHardwareCrop: Bool = false
}

/// Shared 1s TTL coalescing cache for SCShareableContent (PERF-008).
private actor ShareableContentCache {
  static let shared = ShareableContentCache()
  private var cached: SCShareableContent?, fetchedAt: CFAbsoluteTime = 0, inFlight: Task<SCShareableContent, Error>?

  func get(maxAge: TimeInterval) async throws -> SCShareableContent {
    if let cached, maxAge > 0, CFAbsoluteTimeGetCurrent() - fetchedAt <= maxAge { return cached }
    if let inFlight { return try await inFlight.value }
    let task = Task { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }
    inFlight = task; defer { inFlight = nil }
    let content = try await task.value
    cached = content; fetchedAt = CFAbsoluteTimeGetCurrent()
    return content
  }
}

@MainActor
final class LiveWindowCaptureService: ObservableObject {
  @Published var windowSizesByEntityId: [String: CGSize] = [:]
  @Published var isAuthorized = CGPreflightScreenCaptureAccess()
  @Published var hasNativeScreenAccess = CGPreflightScreenCaptureAccess()
  @Published var frameTickVersion = 0

  var isPausedForInteraction = false
  let streamPool = WindowStreamPool()
  private var targetSpecs: [CaptureTargetSpec] = [], loopTask: Task<Void, Never>?, isCapturing = false
  nonisolated(unsafe) private var activeObservers: [NSObjectProtocol] = []

  deinit { for obs in activeObservers { NotificationCenter.default.removeObserver(obs) } }

  nonisolated static func sharedShareableContent(maxAgeSeconds: TimeInterval = 1.0) async throws -> SCShareableContent {
    try await ShareableContentCache.shared.get(maxAge: maxAgeSeconds)
  }

  func start() {
    streamPool.onFirstFrameForEntity = { [weak self] eid, sz in
      guard let self else { return }
      if sz.width > 10 && sz.height > 10 { self.windowSizesByEntityId[eid] = sz }
      self.isAuthorized = true; self.frameTickVersion &+= 1
    }
    if activeObservers.isEmpty {
      let nc = NotificationCenter.default
      activeObservers = [
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated {
            guard let self, !self.targetSpecs.isEmpty, !self.isPausedForInteraction else { return }
            Task { [weak self] in await self?.syncCurrentSpecs() }
          }
        },
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { if let self, !self.targetSpecs.contains(where: \.highPriority) { self.streamPool.stopAll() } }
        },
      ]
    }
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self, !self.isPausedForInteraction { await self.syncAndCaptureTick(specs: self.targetSpecs) }
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_100_000_000))
      }
    }
  }

  func stop() {
    loopTask?.cancel(); loopTask = nil
    for obs in activeObservers { NotificationCenter.default.removeObserver(obs) }
    activeObservers.removeAll(); streamPool.stopAll()
  }

  func updateSpecs(_ specs: [CaptureTargetSpec]) {
    guard specs != targetSpecs else { return }
    targetSpecs = specs
    if specs.isEmpty {
      if streamPool.activeStreamCount > 0 || streamPool.retainedHostCount > 0 { streamPool.stopAll() }
      return
    }
    if hasNativeScreenAccess && !isPausedForInteraction && (NSApp.isActive || specs.contains(where: \.highPriority)) {
      Task { [weak self] in await self?.syncCurrentSpecs() }
    }
  }

  func layerHost(for entityId: String) -> WindowVideoSinkLayerHost { streamPool.host(for: entityId) }
  func snapshotNSImage(for entityId: String) -> NSImage? { streamPool.host(for: entityId).snapshotNSImage() }
  func icon(for appPath: String?, bundleId: String?) -> NSImage? { AppIconCache.icon(for: appPath, bundleId: bundleId) }
  func captureImmediate(for entityId: String) async { if hasNativeScreenAccess { await syncCurrentSpecs() } }
  func refreshAuthorizationFlag() {
    if updateAuth(CGPreflightScreenCaptureAccess()) { Task { await syncCurrentSpecs() } } else { streamPool.stopAll() }
  }
  func triggerNativeScreenPermissionPrompt() async -> Bool {
    let granted = updateAuth(CGPreflightScreenCaptureAccess() ? true : CGRequestScreenCaptureAccess())
    if granted { await syncCurrentSpecs() }
    return granted
  }
  private func updateAuth(_ granted: Bool) -> Bool {
    if hasNativeScreenAccess != granted { hasNativeScreenAccess = granted }
    if isAuthorized != granted { isAuthorized = granted }
    return granted
  }
  private func syncCurrentSpecs() async { await syncAndCaptureTick(specs: targetSpecs) }
  private func syncAndCaptureTick(specs: [CaptureTargetSpec]) async {
    if specs.isEmpty || (!NSApp.isActive && !specs.contains(where: \.highPriority)) {
      if streamPool.activeStreamCount > 0 || (specs.isEmpty && streamPool.retainedHostCount > 0) { streamPool.stopAll() }
      return
    }
    guard !isCapturing else { return }
    isCapturing = true; defer { isCapturing = false }
    guard updateAuth(CGPreflightScreenCaptureAccess()) else { streamPool.stopAll(); return }
    let sizes = await streamPool.syncStreams(specs: specs)
    var changed = false
    for (k, s) in sizes where windowSizesByEntityId[k] != s { windowSizesByEntityId[k] = s; changed = true }
    if changed { frameTickVersion &+= 1 }
  }
  nonisolated static func computeExactROIRect(roi rawRoi: CropROI) -> CGRect {
    let roi = rawRoi.clamped()
    let nx = min(1.0, max(0.0, roi.x)), nw = min(1.0 - nx, max(0.15, roi.width))
    let nyTop = min(1.0, max(0.0, roi.y)), nh = min(1.0 - nyTop, max(0.15, roi.height))
    return CGRect(x: nx, y: min(1.0 - nh, max(0.0, 1.0 - nyTop - nh)), width: nw, height: nh)
  }
}
