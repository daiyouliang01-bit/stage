import AppKit
import Cocoa
import SwiftUI

struct StageDisplayPickerMenu<TriggerLabel: View>: View {
  @ObservedObject var store: MissionStore; var includeCycleAction = false; var hideIndicator = false; @ViewBuilder let label: (StageDisplayDescriptor?) -> TriggerLabel
  var body: some View {
    let matched = store.preferredStageDisplayMatch()
    let m = Menu {
      Button { store.setStageDisplayPreference(nil) } label: { HStack { Text("跟随空间主窗"); if store.stageDisplayPreferenceKey.isEmpty { Image(systemName: "checkmark") } } }
      if !store.availableDisplays.isEmpty { Divider(); ForEach(store.availableDisplays) { d in Button { store.setStageDisplayPreference(d) } label: { HStack { Text(d.displayLabel + (store.stageDisplayPreferenceKey.isEmpty && d.id == store.activeStageDisplayID ? " · 当前" : "")); if matched?.id == d.id { Image(systemName: "checkmark") } } } } }
      if includeCycleAction { Divider(); Button { store.cycleStageDisplay() } label: { Label("切换到下一块屏幕", systemImage: "arrow.triangle.2.circlepath") } }
    } label: { label(matched) }.menuStyle(.borderlessButton).fixedSize()
    if hideIndicator { m.menuIndicator(.hidden) } else { m }
  }
}
struct QuotaRingView: View {
  let fraction: Double; let color: Color; var diameter: CGFloat = 30, lineWidth: CGFloat = 3; var dashed = false; var centerText: String? = nil; var centerColor: Color = .primary
  var body: some View {
    let clamped = fraction.isFinite ? max(0.015, min(1, fraction)) : 0.015
    let safeDia: CGFloat = (diameter.isFinite && diameter > 0) ? min(512, diameter) : 30
    let safeLW: CGFloat = (lineWidth.isFinite && lineWidth > 0) ? min(safeDia * 0.45, lineWidth) : 3
    ZStack {
      Circle().stroke(Color.primary.opacity(0.11), lineWidth: safeLW)
      if dashed { Circle().stroke(color, style: StrokeStyle(lineWidth: max(2, safeLW - 1), dash: [3, 3])) } else { Circle().trim(from: 0, to: clamped).stroke(color, style: StrokeStyle(lineWidth: safeLW, lineCap: .round)).rotationEffect(.degrees(-90)) }
      if let centerText { Text(centerText).font(.system(size: dashed ? 9 : 9.5, weight: dashed ? .semibold : .bold, design: .rounded)).monospacedDigit().foregroundColor(centerColor) }
    }.frame(width: safeDia, height: safeDia)
  }
}
struct StageAliasPopover: View {
  let name: String; @Binding var draft: String; let onCancel, onSave: () -> Void
  var body: some View { VStack(alignment: .leading, spacing: 10) { Text("为「\(name)」设置窗口别名（如账号名）").font(.system(size: 12.5, weight: .semibold)); TextField("例如：工作号 / 主力号 / Flow", text: $draft).textFieldStyle(.roundedBorder).frame(width: 220).onSubmit(onSave); HStack { Spacer(); Button("取消", action: onCancel); Button("保存", action: onSave).buttonStyle(.borderedProminent) } }.padding(14) }
}
struct TrafficLightsView: View {
  var spacing: CGFloat = 8; var canClose = true; var minimizeSymbol = "minus"; var closeHelp, minimizeHelp, zoomHelp: String; let onClose, onMinimize, onZoom: () -> Void; @State private var hovering = false
  var body: some View { HStack(spacing: spacing) { light(Color(red: 1, green: 0.373, blue: 0.341), "xmark", 6.5, canClose, closeHelp, onClose); light(Color(red: 0.996, green: 0.737, blue: 0.180), minimizeSymbol, 6.5, true, minimizeHelp, onMinimize); light(Color(red: 0.157, green: 0.784, blue: 0.251), "arrow.up.left.and.arrow.down.right", 6, true, zoomHelp, onZoom) }.fixedSize().onHover { hovering = $0 } }
  private func light(_ c: Color, _ s: String, _ sz: CGFloat, _ en: Bool, _ h: String, _ a: @escaping () -> Void) -> some View { Button(action: a) { ZStack { Circle().fill(en ? c : Color.gray.opacity(0.35)).overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5)); if hovering && en { Image(systemName: s).font(.system(size: sz, weight: .bold)).foregroundColor(Color.black.opacity(0.62)) } }.frame(width: 12, height: 12).contentShape(Circle()) }.buttonStyle(.plain).disabled(!en).help(h) }
}
struct ROICropEditorSheet: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity
  var body: some View { ROICropEditorContent(entity: entity, captureService: store.captureService) }
}
private struct ROICropEditorContent: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity; @ObservedObject var captureService: LiveWindowCaptureService
  @State private var roi: CropROI = .full; @State private var dragOrigin: CGPoint? = nil; @State private var resizeSize: CGSize? = nil
  private static let presets: [(String, CropROI)] = [("整窗全景", .full), ("居中主区", .centerFocus), ("右侧主区", .assistantMain), ("右侧对话区", .wechatChat), ("右半栏", .ideSession)]
  var body: some View {
    let p = StagePalette(theme: store.theme)
    ModalShell(title: "微调「\(entity.name)」空间卡片智能取景框", subtitle: "拖拽选框内部移动，拖动右下角手柄缩放", palette: p, width: 760, height: 555) {
      HStack(spacing: 8) { RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 22, cornerRadius: 6); Button("取消") { store.closeCropEditor() } }
    } content: {
      HStack(spacing: 7) { Text("快速预设：").font(.system(size: 11.5, weight: .medium)).foregroundColor(p.textSecondary); ForEach(Self.presets, id: \.0) { l, pr in StagePillButton(title: l, active: roi == pr, palette: p) { dragOrigin = nil; resizeSize = nil; roi = pr } }; Spacer() }
      ZStack {
        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.86))
        if let img = captureService.snapshotNSImage(for: entity.id) { cropCanvas(img: img, p: p).padding(10) }
        else if !captureService.isAuthorized {
          VStack(spacing: 10) {
            Image(systemName: "lock.shield").font(.system(size: 22)).foregroundColor(p.urgentAmber)
            Text("需要「录屏与系统录音」权限以预览并裁剪实时画面").font(.system(size: 12)).foregroundColor(.white.opacity(0.85))
            StagePillButton(title: "前往开启权限", icon: "camera.viewfinder", active: true, palette: p) { store.requestScreenCaptureAuth() }
          }
        } else { VStack(spacing: 8) { ProgressView(); Text("正在同步整窗全景画面…").font(.system(size: 12)).foregroundColor(.white.opacity(0.75)) } }
      }.frame(height: 390)
      HStack {
        Button("重置为系统自动判断") { store.saveCropROI(entityId: entity.id, roi: nil); store.closeCropEditor() }; Spacer()
        Text(String(format: "X %.0f%% · Y %.0f%% · 宽 %.0f%% · 高 %.0f%%", roi.x * 100, roi.y * 100, roi.width * 100, roi.height * 100)).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary)
        Button("保存并应用到空间卡片") { store.saveCropROI(entityId: entity.id, roi: roi); store.closeCropEditor() }.buttonStyle(.borderedProminent)
      }
    }.onAppear { dragOrigin = nil; resizeSize = nil; roi = store.effectiveCropROI(for: entity) }
      .onChange(of: entity.id) { _, _ in dragOrigin = nil; resizeSize = nil; roi = store.effectiveCropROI(for: entity) }
      .onDisappear { dragOrigin = nil; resizeSize = nil }
      .onKeyPress(.escape) { store.closeCropEditor(); return .handled }
  }
  private func cropCanvas(img: NSImage, p: StagePalette) -> some View {
    let rawW = (img.size.width.isFinite && img.size.width > 0) ? img.size.width : 1200
    let rawH = (img.size.height.isFinite && img.size.height > 0) ? img.size.height : 800
    let rawAspect = rawW / max(1, rawH)
    let aspect: CGFloat = rawAspect.isFinite ? min(5.0, max(0.2, rawAspect)) : 1.5
    return GeometryReader { g in
      let w: CGFloat = (g.size.width.isFinite && g.size.width > 1) ? g.size.width : 1
      let h: CGFloat = (g.size.height.isFinite && g.size.height > 1) ? g.size.height : 1
      let fit = (w / h > aspect) ? CGSize(width: max(1, h * aspect), height: h) : CGSize(width: w, height: max(1, w / aspect))
      let clampedRoi = roi.clamped()
      let bx = clampedRoi.x * fit.width, by = clampedRoi.y * fit.height, bw = max(16, clampedRoi.width * fit.width), bh = max(16, clampedRoi.height * fit.height)
      ZStack(alignment: .topLeading) {
        Image(nsImage: img).resizable().interpolation(.high).frame(width: fit.width, height: fit.height)
        Color.black.opacity(0.48).frame(width: fit.width, height: fit.height).mask(ZStack(alignment: .topLeading) { Rectangle().fill(.white); Rectangle().fill(.black).frame(width: bw, height: bh).offset(x: bx, y: by) }.compositingGroup().luminanceToAlpha()).allowsHitTesting(false)
        ZStack(alignment: .bottomTrailing) {
          RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(p.accent, lineWidth: 2).background(Color.white.opacity(0.03)).contentShape(Rectangle())
            .gesture(DragGesture().onChanged { v in
              guard v.translation.width.isFinite, v.translation.height.isFinite else { return }
              let b = dragOrigin ?? CGPoint(x: clampedRoi.x, y: clampedRoi.y); dragOrigin = b
              roi = CropROI(x: b.x + v.translation.width / max(1, fit.width), y: b.y + v.translation.height / max(1, fit.height), width: clampedRoi.width, height: clampedRoi.height).clamped()
            }.onEnded { _ in dragOrigin = nil })
          Circle().fill(p.accent).frame(width: 14, height: 14).overlay(Circle().strokeBorder(.black, lineWidth: 1.5)).offset(x: 6, y: 6)
            .gesture(DragGesture().onChanged { v in
              guard v.translation.width.isFinite, v.translation.height.isFinite else { return }
              let b = resizeSize ?? CGSize(width: clampedRoi.width, height: clampedRoi.height); resizeSize = b
              roi = CropROI(x: clampedRoi.x, y: clampedRoi.y, width: min(1 - clampedRoi.x, max(0.18, b.width + v.translation.width / max(1, fit.width))), height: min(1 - clampedRoi.y, max(0.18, b.height + v.translation.height / max(1, fit.height)))).clamped()
            }.onEnded { _ in resizeSize = nil })
        }.frame(width: bw, height: bh).offset(x: bx, y: by)
      }.offset(x: (w - fit.width) * 0.5, y: (h - fit.height) * 0.5)
    }
  }
}

struct SendPayload { var filePath: String?; var image: NSImage?; var text: String?; var title: String }
struct SendToTargetPanel: View {
  @EnvironmentObject var store: MissionStore; let payload: SendPayload; var onDone: () -> Void; var onBack: (() -> Void)? = nil
  @State private var selectedId: String? = nil
  private func note(for entity: StageEntity) -> Binding<String> {
    store.delivery.draft(.init(entity), attachment: payload.filePath ?? payload.text ?? payload.title)
  }
  var body: some View {
    let p = StagePalette(theme: store.theme), list = store.entities.filter { $0.windowCount > 0 || $0.hasCliRunner }.sorted { ($0.kind == .agent) != ($1.kind == .agent) ? ($0.kind == .agent) : ($0.name.localizedStandardCompare($1.name) == .orderedAscending) }, chosen = list.first(where: { $0.id == selectedId })
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        if let onBack { Button(action: onBack) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)) }.buttonStyle(.plain) }
        Image(systemName: "paperplane.fill").font(.system(size: 11)).foregroundColor(p.accent); Text("发往…").font(.system(size: 12.5, weight: .semibold)); Text(payload.title).font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(1).truncationMode(.middle); Spacer(minLength: 0)
      }
      if list.isEmpty {
        Text("当前没有可接收投递的活跃应用或 Agent").font(.system(size: 11.5)).foregroundColor(p.textMuted).frame(maxWidth: .infinity).padding(.vertical, 24)
      } else {
        ScrollView { LazyVStack(spacing: 4) { ForEach(list) { ent in
          let sel = ent.id == selectedId
          Button { selectedId = ent.id } label: {
            HStack(spacing: 8) {
              RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: 18, cornerRadius: 4)
              Text(ent.name).font(.system(size: 11.5, weight: sel ? .semibold : .regular)).foregroundColor(p.textPrimary).lineLimit(1)
              Text(ent.kind == .agent ? (ent.windowCount == 0 ? "CLI" : "Agent") : "App").stagePill(fg: p.textMuted, bg: p.inputBg, size: 9.5, hPad: 5, vPad: 1)
              Spacer(minLength: 0); if sel { Image(systemName: "checkmark.circle.fill").foregroundColor(p.accent) }
            }.padding(.horizontal, 8).padding(.vertical, 5).contentShape(Rectangle()).background(sel ? p.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
          }.buttonStyle(.plain)
        } } }.frame(height: min(240, CGFloat(max(1, list.count)) * 30 + 4))
      }
      TextField("附带一句话（可选，回车发送）", text: chosen.map { note(for: $0) } ?? .constant(""), axis: .vertical).textFieldStyle(.roundedBorder).font(.system(size: 11.5)).lineLimit(1...4).onSubmit { if chosen != nil { send(chosen) } }
      HStack { Spacer(); Button("取消", action: onDone).keyboardShortcut(.cancelAction); Button(chosen.map { "发送到 \($0.name)" } ?? "先选择目标") { send(chosen) }.buttonStyle(.borderedProminent).disabled(chosen == nil || chosen.map { store.delivery.isBusy($0.id) } == true) }.font(.system(size: 11.5))
    }.padding(14).frame(width: 320).onAppear { if selectedId == nil { selectedId = [store.lastSendTargetId, store.activeEntityId].first(where: { id in list.contains(where: { $0.id == id }) }) ?? list.first?.id } }
  }
  private func send(_ t: StageEntity?) {
    guard let t, !store.delivery.isBusy(t.id) else { return }
    store.deliverPayloadToEntity(entity: t, filePath: payload.filePath, image: payload.image, text: payload.text, note: note(for: t).wrappedValue)
    onDone()
  }
}
struct SendToButton: View {
  @EnvironmentObject var store: MissionStore; let payload: SendPayload; @State private var open = false; @State private var popoverToken = UUID()
  var body: some View {
    let p = StagePalette(theme: store.theme)
    Button { open = true } label: { Label("发往…", systemImage: "paperplane.fill").stagePill(fg: p.onAccent, bg: p.accent, size: 10, weight: .semibold, hPad: 8, vPad: 3.5) }
      .buttonStyle(.plain)
      .onChange(of: open) { _, isOpen in
        if isOpen { store.registerTransientPopover(popoverToken) } else { store.unregisterTransientPopover(popoverToken) }
      }
      .onDisappear { open = false; store.unregisterTransientPopover(popoverToken) }
      .popover(isPresented: $open, arrowEdge: .leading) {
        SendToTargetPanel(payload: payload, onDone: { open = false }).environmentObject(store).preferredColorScheme(store.theme == .dusk ? .dark : .light)
      }
  }
}
struct FloatingHUDComposer: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity; var compact: Bool = false; var shortPlaceholder: Bool = false; var onDidSend: (() -> Void)? = nil
  private var draftText: Binding<String> { store.delivery.draft(.init(entity)) }
  var body: some View {
    let p = StagePalette(theme: store.theme), isPureCli = (entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner), keyStyle = store.sendKeyStyle(for: entity.id), canSend = !store.delivery.isBusy(entity.id) && !draftText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let ph = shortPlaceholder ? "发给 \(entity.name)…" : (isPureCli ? "直接向 \(entity.name) CLI 下发指令…" : (compact ? "直发到 \(entity.name) 对话框…" : "向 \(entity.name) 输入并\(keyStyle == .pasteOnly ? "填入" : "发送")…"))
    VStack(spacing: 6) {
      if !shortPlaceholder, isPureCli, let latest = store.messages(for: entity).last, latest.role == "assistant" { HStack(spacing: 8) { Circle().fill(latest.status == "streaming" ? p.accent : p.liveGreen).frame(width: 6, height: 6); Text(latest.text).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textPrimary).lineLimit(2); Spacer() }.padding(.horizontal, 12).padding(.vertical, 7).stageSurface(palette: p, radius: 14, fill: p.cardElevatedBg, material: true) }
      HStack(spacing: 7) {
        RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: compact ? 20 : 22, cornerRadius: 6)
        TextField(ph, text: draftText).textFieldStyle(.plain).font(.system(size: compact ? 11.5 : 12.5)).foregroundColor(p.textPrimary).onSubmit { submitDraft() }
        if !isPureCli {
          if !store.isAccessibilityAuthorized { Button { store.requestAccessibilityAuth() } label: {
            if shortPlaceholder { Image(systemName: "accessibility").accessibilityLabel("开启自动发送权限") }
            else { Text(compact ? "需辅助权限" : "开启自动发送权限") }
          }.help("开启辅助功能权限以自动发送").buttonStyle(.plain).stagePill(fg: p.urgentAmber, bg: p.urgentAmber.opacity(0.16), size: 10, weight: .semibold, hPad: 7, vPad: 3.5) }
          Button(keyStyle.shortLabel) { store.cycleSendKeyStyle(for: entity.id) }.buttonStyle(.plain).stagePill(fg: p.textSecondary, bg: p.inputBg, size: 10, design: .monospaced, hPad: 7, vPad: 4).help("切换发送快捷键")
        }
        if isPureCli && entity.isStreaming { Button { store.cancelAgentRun(entity.id) } label: { Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold)).foregroundColor(.white).padding(6.5).background(p.dangerRed, in: Circle()) }.buttonStyle(.plain) }
        Button(action: submitDraft) { Image(systemName: "paperplane.fill").font(.system(size: 11, weight: .semibold)).foregroundColor(p.onAccent).padding(compact ? 6 : 7.5).background(canSend ? p.accent : p.textMuted, in: Circle()) }.buttonStyle(.plain).disabled(!canSend)
      }.padding(.horizontal, compact ? 10 : 12).padding(.vertical, shortPlaceholder ? 3 : (compact ? 6 : 8)).stageCapsule(palette: p, fill: p.cardElevatedBg, material: true, border: p.rimHighlight.opacity(0.55))
    }
  }
  private func submitDraft() {
    guard !store.delivery.isBusy(entity.id), store.sendMessage(to: entity, text: draftText.wrappedValue) else { return }
    // A dispatched shortcut is not a receipt. Keep the text available even if the panel closes.
    if let onDidSend { onDidSend() }
    else if let panel = NSApp.keyWindow as? NSPanel { panel.makeFirstResponder(nil); panel.resignKey() }
  }
}
@MainActor final class ImagePreviewPanel: NSObject, NSWindowDelegate {
  static let shared = ImagePreviewPanel(); private var panel: NSPanel?
  func show(_ image: NSImage, fileURL: URL? = nil) {
    close()
    let rawScreen = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let screen = (rawScreen.origin.x.isFinite && rawScreen.origin.y.isFinite && rawScreen.width.isFinite && rawScreen.height.isFinite && rawScreen.width >= 320 && rawScreen.height >= 240) ? rawScreen : NSRect(x: 0, y: 0, width: 1440, height: 900)
    let barH: CGFloat = 40
    let sz = StageViewMath.safePreviewPanelSize(imageSize: image.size, screenVisibleFrame: screen, barHeight: barH)
    let p = PreviewNSPanel(contentRect: NSRect(x: screen.midX - sz.width / 2, y: screen.midY - sz.height / 2, width: sz.width, height: sz.height), styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
    p.titlebarAppearsTransparent = true; p.titleVisibility = .hidden; p.isMovableByWindowBackground = true; p.level = .modalPanel; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; p.delegate = self; p.onCancel = { [weak self] in self?.close() }
    p.contentView = NSHostingView(rootView: ImagePreviewContent(image: image, fileURL: fileURL) { [weak self] in self?.close() }); p.orderFrontRegardless(); p.makeKey(); panel = p
  }
  func close() {
    let t = panel as? PreviewNSPanel
    let w = panel
    panel = nil
    t?.onCancel = nil
    w?.delegate = nil
    w?.contentView = nil
    w?.orderOut(nil)
  }
  func windowWillClose(_ notification: Notification) { close() }
  static func openExternally(_ image: NSImage, fileURL: URL?) {
    if let fileURL, !fileURL.path.isEmpty, FileManager.default.fileExists(atPath: fileURL.path) {
      NSWorkspace.shared.open(fileURL)
      return
    }
    guard let tiff = image.tiffRepresentation else { return }
    Task.detached(priority: .userInitiated) {
      guard let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
      let fm = FileManager.default
      let dir = fm.temporaryDirectory.appendingPathComponent("MacStagePreview", isDirectory: true)
      try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
      // Prune stale preview PNGs (> 8 files or > 1h old) so /tmp never grows unbounded.
      if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) {
        let cutoff = Date().addingTimeInterval(-3600)
        let sorted = entries.sorted { a, b in
          let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          return da > db
        }
        for (idx, u) in sorted.enumerated() {
          let mdate = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
          if idx >= 8 || mdate < cutoff { try? fm.removeItem(at: u) }
        }
      }
      let url = dir.appendingPathComponent("MacStage-preview-\(UUID().uuidString.prefix(8)).png")
      if (try? png.write(to: url, options: .atomic)) != nil {
        _ = await MainActor.run { NSWorkspace.shared.open(url) }
      }
    }
  }
}
private final class PreviewNSPanel: NSPanel { var onCancel: (() -> Void)?; override var canBecomeKey: Bool { true }; override func cancelOperation(_ sender: Any?) { onCancel?() } }
private struct ImagePreviewContent: View {
  let image: NSImage; let fileURL: URL?; let onClose: () -> Void
  var body: some View {
    VStack(spacing: 0) {
      Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black.opacity(0.88)).onTapGesture(count: 2) { ImagePreviewPanel.openExternally(image, fileURL: fileURL) }
      HStack(spacing: 8) { Text(fileURL == nil ? "双击用「预览」打开 · Esc 关闭" : "双击打开原文件 · Esc 关闭").font(.system(size: 11)).foregroundColor(.secondary); Spacer(); Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }; Button(fileURL == nil ? "用预览打开" : "打开原文件") { ImagePreviewPanel.openExternally(image, fileURL: fileURL) }; Button("关闭", action: onClose).keyboardShortcut(.cancelAction) }.controlSize(.small).padding(.horizontal, 12).frame(height: 40)
    }
  }
}
