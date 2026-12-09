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
    ZStack {
      Circle().stroke(Color.primary.opacity(0.11), lineWidth: lineWidth)
      if dashed { Circle().stroke(color, style: StrokeStyle(lineWidth: max(2, lineWidth - 1), dash: [3, 3])) } else { Circle().trim(from: 0, to: clamped).stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)).rotationEffect(.degrees(-90)) }
      if let centerText { Text(centerText).font(.system(size: dashed ? 9 : 9.5, weight: dashed ? .semibold : .bold, design: .rounded)).monospacedDigit().foregroundColor(centerColor) }
    }.frame(width: diameter, height: diameter)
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
      HStack(spacing: 7) { Text("快速预设：").font(.system(size: 11.5, weight: .medium)).foregroundColor(p.textSecondary); ForEach(Self.presets, id: \.0) { l, pr in StagePillButton(title: l, active: roi == pr, palette: p) { roi = pr } }; Spacer() }
      ZStack {
        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black.opacity(0.86))
        if let img = captureService.snapshotNSImage(for: entity.id) { cropCanvas(img: img, p: p).padding(10) }
        else { VStack(spacing: 8) { ProgressView(); Text("正在同步整窗全景画面…").font(.system(size: 12)).foregroundColor(.white.opacity(0.75)) } }
      }.frame(height: 390)
      HStack {
        Button("重置为系统自动判断") { store.saveCropROI(entityId: entity.id, roi: nil); store.closeCropEditor() }; Spacer()
        Text(String(format: "X %.0f%% · Y %.0f%% · 宽 %.0f%% · 高 %.0f%%", roi.x * 100, roi.y * 100, roi.width * 100, roi.height * 100)).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary)
        Button("保存并应用到空间卡片") { store.saveCropROI(entityId: entity.id, roi: roi); store.closeCropEditor() }.buttonStyle(.borderedProminent)
      }
    }.onAppear { roi = store.effectiveCropROI(for: entity) }
  }
  private func cropCanvas(img: NSImage, p: StagePalette) -> some View {
    let aspect = max(0.5, img.size.width / max(1, img.size.height))
    return GeometryReader { g in
      let w = max(1, g.size.width), h = max(1, g.size.height), fit = (w / h > aspect) ? CGSize(width: h * aspect, height: h) : CGSize(width: w, height: w / aspect)
      let bx = roi.x * fit.width, by = roi.y * fit.height, bw = roi.width * fit.width, bh = roi.height * fit.height
      ZStack(alignment: .topLeading) {
        Image(nsImage: img).resizable().interpolation(.high).frame(width: fit.width, height: fit.height)
        Color.black.opacity(0.48).frame(width: fit.width, height: fit.height).mask(ZStack(alignment: .topLeading) { Rectangle().fill(.white); Rectangle().fill(.black).frame(width: bw, height: bh).offset(x: bx, y: by) }.compositingGroup().luminanceToAlpha()).allowsHitTesting(false)
        ZStack(alignment: .bottomTrailing) {
          RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(p.accent, lineWidth: 2).background(Color.white.opacity(0.03)).contentShape(Rectangle())
            .gesture(DragGesture().onChanged { v in let b = dragOrigin ?? CGPoint(x: roi.x, y: roi.y); dragOrigin = b; roi = CropROI(x: b.x + v.translation.width / max(1, fit.width), y: b.y + v.translation.height / max(1, fit.height), width: roi.width, height: roi.height).clamped() }.onEnded { _ in dragOrigin = nil })
          Circle().fill(p.accent).frame(width: 14, height: 14).overlay(Circle().strokeBorder(.black, lineWidth: 1.5)).offset(x: 6, y: 6)
            .gesture(DragGesture().onChanged { v in let b = resizeSize ?? CGSize(width: roi.width, height: roi.height); resizeSize = b; roi = CropROI(x: roi.x, y: roi.y, width: min(1 - roi.x, max(0.18, b.width + v.translation.width / max(1, fit.width))), height: min(1 - roi.y, max(0.18, b.height + v.translation.height / max(1, fit.height)))).clamped() }.onEnded { _ in resizeSize = nil })
        }.frame(width: bw, height: bh).offset(x: bx, y: by)
      }.offset(x: (w - fit.width) * 0.5, y: (h - fit.height) * 0.5)
    }
  }
}

struct SendPayload { var filePath: String?; var image: NSImage?; var text: String?; var title: String }
struct SendToTargetPanel: View {
  @EnvironmentObject var store: MissionStore; let payload: SendPayload; var onDone: () -> Void; var onBack: (() -> Void)? = nil
  @State private var selectedId: String? = nil; @State private var note = ""
  var body: some View {
    let p = StagePalette(theme: store.theme)
    let list = store.entities.filter { $0.windowCount > 0 || $0.hasCliRunner }.sorted { ($0.kind == .agent) != ($1.kind == .agent) ? ($0.kind == .agent) : ($0.name.localizedStandardCompare($1.name) == .orderedAscending) }
    let chosen = list.first(where: { $0.id == selectedId })
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        if let onBack { Button(action: onBack) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)) }.buttonStyle(.plain) }
        Image(systemName: "paperplane.fill").font(.system(size: 11)).foregroundColor(p.accent); Text("发往…").font(.system(size: 12.5, weight: .semibold))
        Text(payload.title).font(.system(size: 11)).foregroundColor(p.textSecondary).lineLimit(1).truncationMode(.middle); Spacer(minLength: 0)
      }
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
      TextField("附带一句话（可选，回车发送）", text: $note, axis: .vertical).textFieldStyle(.roundedBorder).font(.system(size: 11.5)).lineLimit(1...4).onSubmit { send(chosen) }
      HStack { Spacer(); Button("取消", action: onDone).keyboardShortcut(.cancelAction); Button(chosen.map { "发送到 \($0.name)" } ?? "先选择目标") { send(chosen) }.buttonStyle(.borderedProminent).disabled(chosen == nil) }.font(.system(size: 11.5))
    }.padding(14).frame(width: 320).onAppear { if selectedId == nil { selectedId = [store.lastSendTargetId, store.activeEntityId].first(where: { id in list.contains(where: { $0.id == id }) }) ?? list.first?.id } }
  }
  private func send(_ t: StageEntity?) { guard let t else { return }; store.deliverPayloadToEntity(entity: t, filePath: payload.filePath, image: payload.image, text: payload.text, note: note); onDone() }
}
struct SendToButton: View {
  @EnvironmentObject var store: MissionStore; let payload: SendPayload; @State private var open = false
  var body: some View {
    let p = StagePalette(theme: store.theme)
    Button { open = true } label: { Label("发往…", systemImage: "paperplane.fill").stagePill(fg: p.onAccent, bg: p.accent, size: 10, weight: .semibold, hPad: 8, vPad: 3.5) }
      .buttonStyle(.plain).popover(isPresented: $open, arrowEdge: .leading) { SendToTargetPanel(payload: payload, onDone: { open = false }).environmentObject(store) }
  }
}

struct FloatingHUDComposer: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity; var compact: Bool = false; var shortPlaceholder: Bool = false
  @State private var draftText = ""
  var body: some View {
    let p = StagePalette(theme: store.theme), isPureCli = (entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner)
    let keyStyle = store.sendKeyStyle(for: entity.id), canSend = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    VStack(spacing: 6) {
      if isPureCli, let latest = store.messages(for: entity).last, latest.role == "assistant" {
        HStack(spacing: 8) { Circle().fill(latest.status == "streaming" ? p.accent : p.liveGreen).frame(width: 6, height: 6); Text(latest.text).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textPrimary).lineLimit(2); Spacer() }
          .padding(.horizontal, 12).padding(.vertical, 7).stageSurface(palette: p, radius: 14, fill: p.cardElevatedBg, material: true)
      }
      HStack(spacing: 7) {
        RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: compact ? 20 : 22, cornerRadius: 6)
        TextField(shortPlaceholder ? "发给 \(entity.name)…" : (isPureCli ? "直接向 \(entity.name) CLI 下发指令…" : (compact ? "直发到 \(entity.name) 对话框…" : "向 \(entity.name) 输入并\(keyStyle == .pasteOnly ? "填入" : "发送")…")), text: $draftText)
          .textFieldStyle(.plain).font(.system(size: compact ? 11.5 : 12.5)).foregroundColor(p.textPrimary).onSubmit { submitDraft() }
        if !isPureCli {
          if !store.isAccessibilityAuthorized { Button(compact ? "需辅助权限" : "开启自动发送权限") { store.requestAccessibilityAuth() }.buttonStyle(.plain).stagePill(fg: p.urgentAmber, bg: p.urgentAmber.opacity(0.16), size: 10, weight: .semibold, hPad: 7, vPad: 3.5) }
          Button(keyStyle.shortLabel) { store.cycleSendKeyStyle(for: entity.id) }.buttonStyle(.plain).stagePill(fg: p.textSecondary, bg: p.inputBg, size: 10, design: .monospaced, hPad: 7, vPad: 4).help("切换发送快捷键")
        }
        if isPureCli && entity.isStreaming { Button { store.cancelAgentRun(entity.id) } label: { Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold)).foregroundColor(.white).padding(6.5).background(p.dangerRed, in: Circle()) }.buttonStyle(.plain) }
        Button(action: submitDraft) { Image(systemName: "paperplane.fill").font(.system(size: 11, weight: .semibold)).foregroundColor(p.onAccent).padding(compact ? 6 : 7.5).background(canSend ? p.accent : p.textMuted, in: Circle()) }.buttonStyle(.plain).disabled(!canSend)
      }.padding(.horizontal, compact ? 10 : 12).padding(.vertical, compact ? 6 : 8).stageCapsule(palette: p, fill: p.cardElevatedBg, material: true, border: p.rimHighlight.opacity(0.55))
    }
  }
  private func submitDraft() {
    let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines); guard !text.isEmpty else { return }
    draftText = ""; if let panel = NSApp.keyWindow as? NSPanel { panel.makeFirstResponder(nil); panel.resignKey() }; store.sendMessage(to: entity, text: text)
  }
}

@MainActor final class ImagePreviewPanel: NSObject, NSWindowDelegate {
  static let shared = ImagePreviewPanel(); private var panel: NSPanel?
  func show(_ image: NSImage, fileURL: URL? = nil) {
    close()
    let screen = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let src = (image.size.width > 1 && image.size.height > 1) ? image.size : CGSize(width: 400, height: 300), barH: CGFloat = 40
    let scale = min(screen.width * 0.8 / src.width, (screen.height * 0.8 - barH) / src.height, 3), w = max(360, src.width * scale), h = max(240, src.height * scale) + barH
    let p = PreviewNSPanel(contentRect: NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h), styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
    p.titlebarAppearsTransparent = true; p.titleVisibility = .hidden; p.isMovableByWindowBackground = true; p.level = .modalPanel; p.isReleasedWhenClosed = false; p.hidesOnDeactivate = false
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; p.delegate = self; p.onCancel = { [weak self] in self?.close() }
    p.contentView = NSHostingView(rootView: ImagePreviewContent(image: image, fileURL: fileURL) { [weak self] in self?.close() }); p.orderFrontRegardless(); p.makeKey(); panel = p
  }
  func close() { let t = panel; panel = nil; t?.delegate = nil; t?.contentView = nil; t?.orderOut(nil) }
  func windowWillClose(_ notification: Notification) { close() }
  static func openExternally(_ image: NSImage, fileURL: URL?) {
    if let fileURL { NSWorkspace.shared.open(fileURL); return }
    guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacStage-预览-\(Int(Date().timeIntervalSince1970)).png"); if (try? png.write(to: url)) != nil { NSWorkspace.shared.open(url) }
  }
}
private final class PreviewNSPanel: NSPanel { var onCancel: (() -> Void)?; override var canBecomeKey: Bool { true }; override func cancelOperation(_ sender: Any?) { onCancel?() } }
private struct ImagePreviewContent: View {
  let image: NSImage; let fileURL: URL?; let onClose: () -> Void
  var body: some View {
    VStack(spacing: 0) {
      Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black.opacity(0.88)).onTapGesture(count: 2) { ImagePreviewPanel.openExternally(image, fileURL: fileURL) }
      HStack(spacing: 8) {
        Text(fileURL == nil ? "双击用「预览」打开 · Esc 关闭" : "双击打开原文件 · Esc 关闭").font(.system(size: 11)).foregroundColor(.secondary); Spacer()
        Button("复制") { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) }
        Button(fileURL == nil ? "用预览打开" : "打开原文件") { ImagePreviewPanel.openExternally(image, fileURL: fileURL) }
        Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
      }.controlSize(.small).padding(.horizontal, 12).frame(height: 40)
    }
  }
}
