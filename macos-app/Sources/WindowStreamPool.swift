import Cocoa
import CoreImage
import CoreMedia
import CoreVideo
import os
import QuartzCore
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

struct CaptureTargetSpec: Equatable { let entity: StageEntity; let highPriority: Bool; let cropROI: CropROI; var targetPointSize: CGSize = .zero; var useHardwareCrop = false }
private final class WeakLayerBox { weak var layer: CALayer?; init(_ layer: CALayer) { self.layer = layer } }

enum SCWindowMatcher {
  static func match(entity: StageEntity, in windows: [SCWindow]) -> SCWindow? {
    if let wid = entity.windowId { if let exact = windows.first(where: { Int($0.windowID) == wid }) { return exact }; let same = windows.filter { $0.owningApplication?.bundleIdentifier == entity.bundleId }; return same.count == 1 ? same.first : nil }
    return windows.filter { $0.owningApplication?.bundleIdentifier == entity.bundleId }.max { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }
  }
}

@MainActor
final class WindowVideoSinkLayerHost {
  private var sinks: [WeakLayerBox] = []; private let pendingLock = NSLock()
  private(set) var latestContents: AnyObject?, latestPixelBuffer: CVPixelBuffer?, latestCGImage: CGImage?, latestLogicalSize: CGSize = .zero, usesHardwareSourceRect = false
  var onFirstFrame: ((CGSize) -> Void)?; nonisolated(unsafe) var onFrameEnqueued: (@Sendable () -> Void)?
  nonisolated(unsafe) private var pendingSurface: IOSurfaceRef?, pendingPixelBuffer: CVPixelBuffer?, pendingLogicalSize: CGSize = .zero, hasPendingSurface = false
  private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

  func attach(layer: CALayer) { sinks.removeAll { $0.layer == nil }; if !sinks.contains(where: { $0.layer === layer }) { sinks.append(WeakLayerBox(layer)) }; if let c = latestContents, layer.contents as AnyObject? !== c { CATransaction.begin(); CATransaction.setDisableActions(true); layer.contents = c; CATransaction.commit() } }
  func setUsesHardwareSourceRect(_ active: Bool) { usesHardwareSourceRect = active }
  nonisolated func enqueuePendingSurface(_ surface: IOSurfaceRef, pixelBuffer: CVPixelBuffer, logicalSize: CGSize) { pendingLock.withLock { pendingSurface = surface; pendingPixelBuffer = pixelBuffer; pendingLogicalSize = logicalSize; hasPendingSurface = true }; onFrameEnqueued?() }
  func flushPendingFrameIfNeeded() -> Bool {
    guard let (s, pb, sz) = pendingLock.withLock({ () -> (IOSurfaceRef, CVPixelBuffer, CGSize)? in guard hasPendingSurface, let s = pendingSurface, let pb = pendingPixelBuffer else { return nil }; let o = (s, pb, pendingLogicalSize); hasPendingSurface = false; pendingSurface = nil; pendingPixelBuffer = nil; return o }) else { return false }
    deliver(s as AnyObject, pb, nil, sz, wrap: false); return true
  }
  func pushCGImage(_ cg: CGImage, logicalSize: CGSize) { deliver(cg as AnyObject, nil, cg, logicalSize, wrap: true) }
  private func deliver(_ obj: AnyObject, _ pb: CVPixelBuffer?, _ cg: CGImage?, _ sz: CGSize, wrap: Bool) {
    let first = latestContents == nil; latestContents = obj; latestPixelBuffer = pb; latestCGImage = cg; if sz.width > 10 && sz.height > 10 { latestLogicalSize = sz }
    if wrap { CATransaction.begin(); CATransaction.setDisableActions(true) }; sinks.removeAll { $0.layer == nil }; sinks.forEach { $0.layer?.contents = obj }; if wrap { CATransaction.commit() }
    if first { onFirstFrame?(latestLogicalSize) }
  }
  func releaseBuffers() { pendingLock.withLock { hasPendingSurface = false; pendingSurface = nil; pendingPixelBuffer = nil }; latestContents = nil; latestPixelBuffer = nil; latestCGImage = nil; sinks.removeAll { $0.layer == nil }; sinks.forEach { $0.layer?.contents = nil } }
  func snapshotNSImage() -> NSImage? {
    let sz = latestLogicalSize.width > 10 ? latestLogicalSize : NSSize(width: 1200, height: 800)
    if let cg = latestCGImage { return NSImage(cgImage: cg, size: sz) }
    return latestPixelBuffer.flatMap { let ci = CIImage(cvPixelBuffer: $0); return Self.sharedCIContext.createCGImage(ci, from: ci.extent).map { NSImage(cgImage: $0, size: sz) } }
  }
}

private final class ManagedWindowStream: NSObject, SCStreamOutput, SCStreamDelegate {
  let entityId: String, windowId: UInt32; private let stateLock = NSLock(), sampleQueue: DispatchQueue, backingScale: CGFloat; private weak var host: WindowVideoSinkLayerHost?
  nonisolated(unsafe) private var _windowSize: CGSize, stream: SCStream?, _isStopped = false
  private(set) var cropROI: CropROI, targetPointSize: CGSize, currentFPS: Int32; private var fallbackTask: Task<Void, Never>?
  var onDidStop: (@Sendable () -> Void)?; var isStopped: Bool { stateLock.withLock { _isStopped } }
  init(entityId: String, window: SCWindow, roi: CropROI, targetPointSize: CGSize, fps: Int32, backingScale: CGFloat, host: WindowVideoSinkLayerHost) {
    self.entityId = entityId; self.windowId = window.windowID; self._windowSize = window.frame.size; self.cropROI = roi; self.targetPointSize = targetPointSize; self.currentFPS = fps; self.backingScale = backingScale; self.host = host
    self.sampleQueue = DispatchQueue(label: "macstage.scstream.\(window.windowID)", qos: fps >= 30 ? .userInitiated : .utility); super.init()
  }
  func start(with win: SCWindow) async throws {
    let filter = SCContentFilter(desktopIndependentWindow: win), sz = win.frame.size, (cfg, hw) = makeConfig(sz, cropROI, targetPointSize, currentFPS)
    await MainActor.run { host?.setUsesHardwareSourceRect(hw) }
    let s = SCStream(filter: filter, configuration: cfg, delegate: self); try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue); try await s.startCapture()
    stateLock.withLock { stream = s; _isStopped = false }; fallbackTask?.cancel()
    fallbackTask = Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 80_000_000); guard !Task.isCancelled, let self, !self.isStopped, let h = self.host, h.latestContents == nil, let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return }; h.pushCGImage(cg, logicalSize: sz) }
  }
  func updateIfNeeded(win: SCWindow, roi: CropROI, pts: CGSize, fps: Int32) async {
    let (stopped, active, prev) = stateLock.withLock { (_isStopped, stream, _windowSize) }; let next = win.frame.size
    guard !stopped, let active, abs(next.width - prev.width) > 4 || abs(next.height - prev.height) > 4 || abs(pts.width - targetPointSize.width) > 16 || abs(pts.height - targetPointSize.height) > 16 || roi != cropROI || fps != currentFPS else { return }
    stateLock.withLock { _windowSize = next }; cropROI = roi; targetPointSize = pts; currentFPS = fps
    let (cfg, hw) = makeConfig(next, roi, pts, fps); await MainActor.run { host?.setUsesHardwareSourceRect(hw) }; try? await active.updateConfiguration(cfg)
  }
  func stop() { fallbackTask?.cancel(); fallbackTask = nil; if let s = stateLock.withLock({ () -> SCStream? in let a = stream; stream = nil; _isStopped = true; return a }) { Task.detached { try? await s.stopCapture() } } }
  private func makeConfig(_ sz: CGSize, _ rawRoi: CropROI, _ pts: CGSize, _ fps: Int32) -> (SCStreamConfiguration, Bool) {
    let cfg = SCStreamConfiguration(), roi = rawRoi.clamped(), full = CGRect(origin: .zero, size: sz); var src = full
    if roi != .full { let inter = full.intersection(CGRect(x: roi.x * sz.width, y: roi.y * sz.height, width: roi.width * sz.width, height: roi.height * sz.height)); if inter.width >= 100 && inter.height >= 80 { src = inter; cfg.sourceRect = inter } }
    let w = max(120, src.width), h = max(80, src.height), pxW = min(fps >= 30 ? 2200 : 1280, max(440, (pts.width > 80 ? min(w, pts.width * 1.15) : w) * backingScale))
    cfg.width = Int(pxW.rounded()); cfg.height = max(240, Int((pxW * (h / w)).rounded())); cfg.minimumFrameInterval = CMTime(value: 1, timescale: max(1, fps)); cfg.queueDepth = 2; cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.showsCursor = false; cfg.scalesToFit = true; return (cfg, roi != .full && src != full)
  }
  func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen, let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]], let raw = att.first?[.status] as? Int, let st = SCFrameStatus(rawValue: raw), st == .complete || st == .started, let pb = CMSampleBufferGetImageBuffer(sb), let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
    host?.enqueuePendingSurface(surf, pixelBuffer: pb, logicalSize: stateLock.withLock { _windowSize })
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) { stateLock.withLock { self.stream = nil; self._isStopped = true }; onDidStop?() }
}

@MainActor
final class WindowStreamPool {
  private var hostsById: [String: WindowVideoSinkLayerHost] = [:], streamsById: [String: ManagedWindowStream] = [:], cachedSizes: [String: CGSize] = [:], lastSyncedSpecs: [CaptureTargetSpec] = [], isSyncing = false, stopGen = 0
  private let flushLock = OSAllocatedUnfairLock(initialState: false)
  var activeStreamCount: Int { streamsById.count }; var retainedHostCount: Int { hostsById.count }; var onFirstFrameForEntity: ((String, CGSize) -> Void)?
  nonisolated func requestCoalescedFlush() {
    guard flushLock.withLock({ if $0 { return false }; $0 = true; return true }) else { return }
    DispatchQueue.main.async { [weak self] in guard let self else { return }; self.flushLock.withLock { $0 = false }; guard !self.hostsById.isEmpty else { return }; CATransaction.begin(); CATransaction.setDisableActions(true); self.hostsById.values.forEach { _ = $0.flushPendingFrameIfNeeded() }; CATransaction.commit() }
  }
  func host(for entityId: String) -> WindowVideoSinkLayerHost {
    if let ex = hostsById[entityId] { return ex }
    let h = WindowVideoSinkLayerHost(); h.onFirstFrame = { [weak self] sz in self?.onFirstFrameForEntity?(entityId, sz) }; h.onFrameEnqueued = { [weak self] in self?.requestCoalescedFlush() }; hostsById[entityId] = h; return h
  }
  func pruneHosts(keeping activeEntityIds: Set<String>) { for eid in Array(hostsById.keys) where !activeEntityIds.contains(eid) { hostsById.removeValue(forKey: eid)?.releaseBuffers(); cachedSizes.removeValue(forKey: eid) } }
  func stopAll() { stopGen &+= 1; lastSyncedSpecs.removeAll(); streamsById.values.forEach { $0.stop() }; streamsById.removeAll(); pruneHosts(keeping: []) }
  func syncStreams(specs: [CaptureTargetSpec]) async -> [String: CGSize] {
    if specs.isEmpty { stopAll(); return cachedSizes }
    let capped = Array(specs.sorted { ($0.highPriority ? 1 : 0) > ($1.highPriority ? 1 : 0) }.prefix(6))
    if capped == lastSyncedSpecs, capped.allSatisfy({ streamsById[$0.entity.id].map { !$0.isStopped } ?? false }) { return cachedSizes }
    guard !isSyncing else { return cachedSizes }; isSyncing = true; defer { isSyncing = false }
    let gen = stopGen, scale = max(1, min(2, NSScreen.main?.backingScaleFactor ?? 2))
    do {
      let wins = try await LiveWindowCaptureService.sharedShareableContent().windows.filter { $0.owningApplication != nil && $0.owningApplication?.bundleIdentifier != BundleID.macStage && $0.frame.width >= 120 && $0.frame.height >= 80 && $0.windowLayer == 0 }
      guard stopGen == gen else { return cachedSizes }; let desiredIds = Set(capped.map(\.entity.id))
      for (eid, s) in streamsById where !desiredIds.contains(eid) { s.stop(); streamsById.removeValue(forKey: eid) }; pruneHosts(keeping: desiredIds); var sizes: [String: CGSize] = [:]
      for spec in capped {
        guard stopGen == gen else { return cachedSizes }; let ent = spec.entity
        guard let win = SCWindowMatcher.match(entity: ent, in: wins) else { streamsById.removeValue(forKey: ent.id)?.stop(); continue }
        sizes[ent.id] = win.frame.size; let fps: Int32 = spec.highPriority ? 30 : 8, roi = spec.useHardwareCrop ? spec.cropROI : .full
        if let ex = streamsById[ent.id] {
          if ex.windowId == win.windowID && !ex.isStopped { await ex.updateIfNeeded(win: win, roi: roi, pts: spec.targetPointSize, fps: fps); guard stopGen == gen else { return cachedSizes }; continue }
          ex.stop(); streamsById.removeValue(forKey: ent.id)
        }
        let m = ManagedWindowStream(entityId: ent.id, window: win, roi: roi, targetPointSize: spec.targetPointSize, fps: fps, backingScale: scale, host: host(for: ent.id))
        m.onDidStop = { [weak self, weak m] in Task { @MainActor [weak self, weak m] in if let self, let m, self.streamsById[ent.id] === m { self.streamsById.removeValue(forKey: ent.id); self.lastSyncedSpecs.removeAll() } } }
        do { try await m.start(with: win); guard stopGen == gen else { m.stop(); return cachedSizes }; streamsById[ent.id] = m } catch { m.stop() }
      }
      lastSyncedSpecs = capped; cachedSizes = sizes; return sizes
    } catch { return cachedSizes }
  }
}

private actor ShareableContentCache {
  static let shared = ShareableContentCache(); private var cached: SCShareableContent?, fetchedAt: CFAbsoluteTime = 0, inFlight: Task<SCShareableContent, Error>?
  func get(maxAge: TimeInterval) async throws -> SCShareableContent {
    if let cached, maxAge > 0, CFAbsoluteTimeGetCurrent() - fetchedAt <= maxAge { return cached }; if let inFlight { return try await inFlight.value }
    let t = Task { try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) }; inFlight = t; defer { inFlight = nil }; let c = try await t.value; cached = c; fetchedAt = CFAbsoluteTimeGetCurrent(); return c
  }
}
@MainActor
final class LiveWindowCaptureService: ObservableObject {
  @Published var windowSizesByEntityId: [String: CGSize] = [:]; @Published var isAuthorized = CGPreflightScreenCaptureAccess(); @Published var frameTickVersion = 0
  var hasNativeScreenAccess: Bool { isAuthorized }; var isPausedForInteraction = false; let streamPool = WindowStreamPool()
  private var targetSpecs: [CaptureTargetSpec] = [], loopTask: Task<Void, Never>?, isStarted = false, isCapturing = false; nonisolated(unsafe) private var activeObservers: [NSObjectProtocol] = []
  deinit { activeObservers.forEach { NotificationCenter.default.removeObserver($0) } }
  nonisolated static func sharedShareableContent(maxAgeSeconds: TimeInterval = 1.0) async throws -> SCShareableContent { try await ShareableContentCache.shared.get(maxAge: maxAgeSeconds) }
  func start() {
    isStarted = true; streamPool.onFirstFrameForEntity = { [weak self] eid, sz in guard let self else { return }; if sz.width > 10 && sz.height > 10 { self.windowSizesByEntityId[eid] = sz }; self.isAuthorized = true; self.frameTickVersion &+= 1 }
    if activeObservers.isEmpty { let nc = NotificationCenter.default; activeObservers = [nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { guard let self, !self.targetSpecs.isEmpty, !self.isPausedForInteraction else { return }; Task { [weak self] in await self?.syncTick() } } }, nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { if let self, !self.targetSpecs.contains(where: \.highPriority) { self.streamPool.stopAll() } } }] }
    syncLoop()
  }
  func stop() { isStarted = false; loopTask?.cancel(); loopTask = nil; activeObservers.forEach { NotificationCenter.default.removeObserver($0) }; activeObservers.removeAll(); streamPool.stopAll() }
  private func syncLoop() { guard isStarted && !targetSpecs.isEmpty else { loopTask?.cancel(); loopTask = nil; return }; guard loopTask == nil else { return }; loopTask = Task { [weak self] in while !Task.isCancelled { if let self, !self.isPausedForInteraction { await self.syncTick() }; try? await Task.sleep(nanoseconds: StageActivity.sleepNanos(1_100_000_000)) } } }
  func updateSpecs(_ specs: [CaptureTargetSpec]) {
    guard specs != targetSpecs else { return }; targetSpecs = specs; syncLoop()
    if specs.isEmpty { if streamPool.activeStreamCount > 0 || streamPool.retainedHostCount > 0 { streamPool.stopAll() }; return }
    if isAuthorized && !isPausedForInteraction && (NSApp.isActive || specs.contains(where: \.highPriority)) { Task { [weak self] in await self?.syncTick() } }
  }
  func layerHost(for entityId: String) -> WindowVideoSinkLayerHost { streamPool.host(for: entityId) }
  func snapshotNSImage(for entityId: String) -> NSImage? { streamPool.host(for: entityId).snapshotNSImage() }
  func captureImmediate(for entityId: String) async { if isAuthorized { await syncTick() } }
  func triggerNativeScreenPermissionPrompt() async -> Bool { let ok = updateAuth(CGPreflightScreenCaptureAccess() ? true : CGRequestScreenCaptureAccess()); if ok { await syncTick() }; return ok }
  private func updateAuth(_ granted: Bool) -> Bool { if isAuthorized != granted { isAuthorized = granted }; return granted }
  private func syncTick() async {
    let specs = targetSpecs; if specs.isEmpty || (!NSApp.isActive && !specs.contains(where: \.highPriority)) { if streamPool.activeStreamCount > 0 || (specs.isEmpty && streamPool.retainedHostCount > 0) { streamPool.stopAll() }; return }
    guard !isCapturing else { return }; isCapturing = true; defer { isCapturing = false }; guard updateAuth(CGPreflightScreenCaptureAccess()) else { streamPool.stopAll(); return }
    var changed = false; for (k, s) in await streamPool.syncStreams(specs: specs) where windowSizesByEntityId[k] != s { windowSizesByEntityId[k] = s; changed = true }; if changed { frameTickVersion &+= 1 }
  }
  nonisolated static func computeExactROIRect(roi rawRoi: CropROI) -> CGRect { let r = rawRoi.clamped(), nx = min(1, max(0, r.x)), nw = min(1 - nx, max(0.15, r.width)), ny = min(1, max(0, r.y)), nh = min(1 - ny, max(0.15, r.height)); return CGRect(x: nx, y: min(1 - nh, max(0, 1 - ny - nh)), width: nw, height: nh) }
}
struct IOSurfaceLayerNSView: NSViewRepresentable {
  let host: WindowVideoSinkLayerHost; let contentsGravity: CALayerContentsGravity; let contentsRect: CGRect
  func makeNSView(context: Context) -> LayerHostNSView { let v = LayerHostNSView(); v.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect); host.attach(layer: v.layer ?? CALayer()); return v }
  func updateNSView(_ v: LayerHostNSView, context: Context) { v.configure(host: host, gravity: contentsGravity, contentsRect: contentsRect); if let l = v.layer { host.attach(layer: l) } }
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
    lastGravity = targetGravity; lastRect = targetContentsRect; lastScale = sc; lastContents = c; CATransaction.begin(); CATransaction.setDisableActions(true); l.contentsGravity = targetGravity; l.contentsRect = targetContentsRect; l.contentsScale = sc; if let c { l.contents = c }; CATransaction.commit()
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
    let p = StagePalette(theme: store.theme), auth = captureService.isAuthorized, host = captureService.layerHost(for: entity.id), shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    let hasFrame = entity.windowCount > 0 && (captureService.windowSizesByEntityId[entity.id] != nil || host.latestContents != nil), roi = (overrideROI ?? store.effectiveCropROI(for: entity)).clamped()
    let uv = ((overrideROI == nil && host.usesHardwareSourceRect) || roi == .full) ? CGRect(x: 0, y: 0, width: 1, height: 1) : LiveWindowCaptureService.computeExactROIRect(roi: roi)
    ZStack {
      shape.fill(p.isDark ? Color(red: 0.055, green: 0.062, blue: 0.085) : Color.black.opacity(0.04))
      if hasFrame && auth { IOSurfaceLayerNSView(host: host, contentsGravity: .resize, contentsRect: uv).clipShape(shape) } else {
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
    it.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { raw, _ in guard let t = (raw as? String) ?? (raw as? Data).flatMap({ String(data: $0, encoding: .utf8) }), !t.isEmpty else { return }; let isFile = t.hasPrefix("/") && FileManager.default.fileExists(atPath: t); Task { @MainActor in store.deliverPayloadToEntity(entity: entity, filePath: isFile ? t : nil, image: nil, text: isFile ? nil : t) } }; return true
  }
}
