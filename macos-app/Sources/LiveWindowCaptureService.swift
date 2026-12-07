import Cocoa
import ScreenCaptureKit

struct CaptureTargetSpec: Equatable {
  let entity: StageEntity
  let highPriority: Bool
  let cropROI: CropROI
  var targetPointSize: CGSize = .zero
  var useHardwareCrop: Bool = false
}

@MainActor
final class LiveWindowCaptureService: ObservableObject {
  @Published var windowSizesByEntityId: [String: CGSize] = [:]
  @Published var isAuthorized: Bool = CGPreflightScreenCaptureAccess()
  @Published var hasNativeScreenAccess: Bool = CGPreflightScreenCaptureAccess()
  @Published var frameTickVersion: Int = 0

  var isPausedForInteraction: Bool = false

  let streamPool = WindowStreamPool()

  private var iconCache: [String: NSImage] = [:]
  private var missingIconKeys: Set<String> = []
  private var targetSpecs: [CaptureTargetSpec] = []
  private var loopTask: Task<Void, Never>?
  private var activeObservers: [NSObjectProtocol] = []
  private var isCapturing = false

  func start() {
    streamPool.onFirstFrameForEntity = { [weak self] eid, sz in
      guard let self else { return }
      if sz.width > 10 && sz.height > 10 {
        self.windowSizesByEntityId[eid] = sz
      }
      self.isAuthorized = true
      self.frameTickVersion &+= 1
    }
    if activeObservers.isEmpty {
      let become = NotificationCenter.default.addObserver(
        forName: NSApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, !self.targetSpecs.isEmpty, !self.isPausedForInteraction else { return }
          Task { [weak self] in
            guard let self else { return }
            await self.syncAndCaptureTick(specs: self.targetSpecs)
          }
        }
      }
      let resign = NotificationCenter.default.addObserver(
        forName: NSApplication.didResignActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          // 未开启高优裁剪预览时，切到后台立即停掉所有 SCStream 释放 GPU/WindowServer 占用
          if !self.targetSpecs.contains(where: \.highPriority) {
            self.streamPool.stopAll()
          }
        }
      }
      activeObservers = [become, resign]
    }
    guard loopTask == nil else { return }
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        if let self, !self.isPausedForInteraction {
          await self.syncAndCaptureTick(specs: self.targetSpecs)
        }
        try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_100_000_000))
      }
    }
  }

  func stop() {
    loopTask?.cancel()
    loopTask = nil
    for obs in activeObservers {
      NotificationCenter.default.removeObserver(obs)
    }
    activeObservers.removeAll()
    streamPool.stopAll()
  }

  func updateSpecs(_ specs: [CaptureTargetSpec]) {
    guard specs != targetSpecs else { return }
    self.targetSpecs = specs
    if specs.isEmpty {
      if streamPool.activeStreamCount > 0 {
        streamPool.stopAll()
      }
      return
    }
    if hasNativeScreenAccess && !isPausedForInteraction && (NSApp.isActive || specs.contains(where: \.highPriority)) {
      Task { [weak self] in
        guard let self else { return }
        await self.syncAndCaptureTick(specs: self.targetSpecs)
      }
    }
  }

  func layerHost(for entityId: String) -> WindowVideoSinkLayerHost {
    streamPool.host(for: entityId)
  }

  func snapshotNSImage(for entityId: String) -> NSImage? {
    streamPool.host(for: entityId).snapshotNSImage()
  }

  func refreshAuthorizationFlag() {
    let trusted = CGPreflightScreenCaptureAccess()
    hasNativeScreenAccess = trusted
    isAuthorized = trusted
    if trusted {
      Task {
        await syncAndCaptureTick(specs: targetSpecs)
      }
    } else {
      streamPool.stopAll()
    }
  }

  func triggerNativeScreenPermissionPrompt() async -> Bool {
    if CGPreflightScreenCaptureAccess() {
      hasNativeScreenAccess = true
      isAuthorized = true
      await syncAndCaptureTick(specs: targetSpecs)
      return true
    }
    let granted = CGRequestScreenCaptureAccess()
    hasNativeScreenAccess = granted
    isAuthorized = granted
    if granted {
      await syncAndCaptureTick(specs: targetSpecs)
    }
    return granted
  }

  func captureImmediate(for entityId: String) async {
    // Native SCStream delivers live frames automatically at 24/60fps without spawning external screencapture processes
    if hasNativeScreenAccess {
      await syncAndCaptureTick(specs: targetSpecs)
    }
  }

  func icon(for appPath: String?, bundleId: String?) -> NSImage? {
    let key = appPath ?? bundleId ?? ""
    if key.isEmpty { return nil }
    if let cached = iconCache[key] { return cached }
    if missingIconKeys.contains(key) { return nil }

    if let path = appPath, FileManager.default.fileExists(atPath: path) {
      let img = NSWorkspace.shared.icon(forFile: path)
      img.size = NSSize(width: 64, height: 64)
      iconCache[key] = img
      return img
    }

    if let bid = bundleId,
       let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
      let img = NSWorkspace.shared.icon(forFile: url.path)
      img.size = NSSize(width: 64, height: 64)
      iconCache[key] = img
      return img
    }
    if missingIconKeys.count < 256 {
      missingIconKeys.insert(key)
    }
    return nil
  }

  private func syncAndCaptureTick(specs: [CaptureTargetSpec]) async {
    if specs.isEmpty {
      if streamPool.activeStreamCount > 0 {
        streamPool.stopAll()
      }
      return
    }
    if !NSApp.isActive && !specs.contains(where: \.highPriority) {
      if streamPool.activeStreamCount > 0 {
        streamPool.stopAll()
      }
      return
    }
    guard !isCapturing else { return }
    isCapturing = true
    defer { isCapturing = false }

    let nativePreflight = CGPreflightScreenCaptureAccess()
    if nativePreflight != hasNativeScreenAccess {
      hasNativeScreenAccess = nativePreflight
    }
    if nativePreflight != isAuthorized {
      isAuthorized = nativePreflight
    }

    // Strict gate: never call SCShareableContent or external screencapture when unauthorized
    guard nativePreflight else {
      streamPool.stopAll()
      return
    }

    let sizes = await streamPool.syncStreams(specs: specs)
    if !sizes.isEmpty {
      var changed = false
      for (k, s) in sizes {
        if windowSizesByEntityId[k] != s {
          windowSizesByEntityId[k] = s
          changed = true
        }
      }
      if changed {
        frameTickVersion &+= 1
      }
    }
  }

  // Exact lossless 1:1 normalized UV mapping for CALayer.contentsRect (bottom-left origin, zero secondary text clipping)
  nonisolated static func computeExactROIRect(roi rawRoi: CropROI) -> CGRect {
    let roi = rawRoi.clamped()
    let nx = min(1.0, max(0.0, roi.x))
    let nw = min(1.0 - nx, max(0.15, roi.width))
    let nyTop = min(1.0, max(0.0, roi.y))
    let nh = min(1.0 - nyTop, max(0.15, roi.height))
    let layerY = min(1.0 - nh, max(0.0, 1.0 - nyTop - nh))
    return CGRect(x: nx, y: layerY, width: nw, height: nh)
  }
}
