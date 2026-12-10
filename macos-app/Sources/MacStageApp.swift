import AppKit
import QuartzCore
import SwiftUI

struct MissionControlRootView: View {
  @EnvironmentObject var store: MissionStore
  private enum ActiveSheet: String, Identifiable { case agentRegistry, commandPalette, settings, cropEditor; var id: String { rawValue } }
  @State private var lastPresentedSheet: ActiveSheet? = nil
  private var computedSheet: ActiveSheet? {
    guard store.viewMode == .spatial else { return nil }
    if let cid = store.cropEditorEntityId, store.entities.contains(where: { $0.id == cid }) { return .cropEditor }
    if store.agentRegistryOpen { return .agentRegistry }
    if store.commandPaletteOpen { return .commandPalette }
    if store.settingsOpen { return .settings }
    return nil
  }
  private var activeSheet: Binding<ActiveSheet?> {
    Binding(
      get: { computedSheet },
      set: { next in
        if next == nil {
          let dismissed = lastPresentedSheet ?? computedSheet
          switch dismissed {
          case .cropEditor: if store.cropEditorEntityId != nil { store.closeCropEditor() }
          case .agentRegistry: store.dismissModalIfActive(.agentRegistry)
          case .commandPalette: store.dismissModalIfActive(.commandPalette)
          case .settings: store.dismissModalIfActive(.settings)
          case nil: break
          }
        }
      }
    )
  }
  var body: some View {
    let p = StagePalette(theme: store.theme)
    ZStack {
      if store.viewMode == .stage { p.canvasBottom.ignoresSafeArea(); PerimeterHandoffPlaceholderView().frame(maxWidth: .infinity, maxHeight: .infinity) }
      else {
        AmbientNatureBackgroundView(theme: store.theme)
        VStack(spacing: 0) {
          AmbientHeaderView().frame(maxWidth: .infinity).frame(height: StageLayout.singleRowTopBarHeight)
            .background { if store.stageBarsDynamicBackground { StageBarDynamicBackdropView(theme: store.theme, edge: .top) } else { Rectangle().fill(.ultraThinMaterial).overlay(Rectangle().fill(p.panelBg)) } }
            .overlay(alignment: .bottom) { Rectangle().fill(p.rimBorder.opacity(0.42)).frame(height: 0.5) }
          HStack(spacing: 12) {
            SpatialStageView().frame(maxWidth: .infinity, maxHeight: .infinity)
            if store.todosOpen { TaskDrawerView().padding(.trailing, 14).padding(.vertical, 6).transition(.move(edge: .trailing).combined(with: .opacity)) }
            else if store.activeWorkbenchId != nil { CompanionDrawerView().padding(.trailing, 14).padding(.vertical, 6).transition(.move(edge: .trailing).combined(with: .opacity)) }
          }.frame(maxWidth: .infinity, maxHeight: .infinity).animation(StageMotion.quick, value: store.todosOpen).animation(StageMotion.quick, value: store.activeWorkbenchId)
          RibbonBottomScrollBarView().frame(maxWidth: .infinity).frame(height: StageLayout.ribbonScrollBarHeight)
        }.ignoresSafeArea(.container, edges: .top)
      }
      if store.viewMode == .spatial, let banner = store.activeNotificationBanner, NotificationInbox.shouldPresentBanner(dndEnabled: store.notificationDndEnabled, hasBlockingModal: store.hasBlockingModal) {
        VStack { HStack { Spacer(); NotificationBannerCardView(item: banner, palette: p, onTap: { store.focusNotificationSource(banner) }, onDismiss: { store.dismissActiveNotificationBanner() }, onHoverChanged: { store.setNotificationBannerHovered($0) }) }; Spacer() }
          .padding(.top, StageLayout.singleRowTopBarHeight + 8).padding(.trailing, 12).transition(.move(edge: .top).combined(with: .opacity))
      }
      if store.viewMode == .spatial, let toast = store.toastMessage { VStack { Spacer(); Text(toast).font(.system(size: 12, weight: .medium)).foregroundColor(p.textPrimary).padding(.horizontal, 16).padding(.vertical, 9).stageCapsule(palette: p, material: true, border: p.accent.opacity(0.45)).shadow(radius: 14).padding(.bottom, 64) }.allowsHitTesting(false) }
    }
    .onChange(of: computedSheet) { _, next in lastPresentedSheet = next }
    .onChange(of: store.entities) { _, ents in
      if let cid = store.cropEditorEntityId, !ents.contains(where: { $0.id == cid }) { store.closeCropEditor() }
    }
    .onChange(of: store.hasBlockingModal) { _, _ in store.syncNotificationBannerPanel() }
    .preferredColorScheme(store.theme == .dusk ? .dark : .light).background(SpatialWindowConfigurator())
    .sheet(item: activeSheet) { sheet in
      Group {
        switch sheet {
        case .agentRegistry: AgentRegistryModalView()
        case .commandPalette: CommandPaletteModalView()
        case .settings: QuickSettingsModalView()
        case .cropEditor:
          if let cid = store.cropEditorEntityId, let ent = store.entities.first(where: { $0.id == cid }) {
            ROICropEditorSheet(entity: ent)
          } else {
            VStack(spacing: 10) {
              Text("目标窗口已关闭").font(.system(size: 13, weight: .medium))
              Button("关闭") { store.closeCropEditor() }.buttonStyle(.borderedProminent)
            }.padding(24).onAppear { store.closeCropEditor() }
          }
        }
      }.environmentObject(store)
    }
  }
}

private struct SpatialWindowConfigurator: NSViewRepresentable {
  final class AnchorView: NSView {
    private weak var configuredWindow: NSWindow?
    private var applyScheduled = false
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); scheduleApply() }
    override func layout() { super.layout(); scheduleApply() }
    func scheduleApply() {
      guard window != nil, !applyScheduled else { return }
      applyScheduled = true
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.applyScheduled = false
        self.apply()
      }
    }
    private func apply() {
      guard let win = window else { return }; let firstAttach = configuredWindow !== win
      if !firstAttach && win.titlebarSeparatorStyle == .none && win.titlebarAppearsTransparent && win.titleVisibility == .hidden { return }
      configuredWindow = win
      MainActor.assumeIsolated {
        AppDelegate.configureMainWindow(win)
        if firstAttach, AppDelegate.sharedStore?.viewMode != .stage { AppDelegate.syncMainWindowToVisibleFrame(win) }
      }
    }
  }
  func makeNSView(context: Context) -> AnchorView { AnchorView() }
  func updateNSView(_ nsView: AnchorView, context: Context) { nsView.scheduleApply() }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  static weak var sharedStore: MissionStore?
  @MainActor static func configureMainWindow(_ win: NSWindow) {
    guard !(win is NSPanel), win.identifier?.rawValue != "MacStageMainBackdrop" else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    if win.titleVisibility != .hidden { win.titleVisibility = .hidden }; if !win.titlebarAppearsTransparent { win.titlebarAppearsTransparent = true }
    if win.titlebarSeparatorStyle != .none { win.titlebarSeparatorStyle = .none }; if win.toolbar != nil { win.toolbar = nil }
    if !win.styleMask.contains(.fullSizeContentView) { win.styleMask.insert(.fullSizeContentView) }; if win.isMovableByWindowBackground { win.isMovableByWindowBackground = false }
    if !win.isOpaque { win.isOpaque = true }; if win.animationBehavior != .none { win.animationBehavior = .none }; win.minSize = NSSize(width: 960, height: 640)
    if let closeBtn = win.standardWindowButton(.closeButton), let titlebarView = closeBtn.superview {
      let hideBackdrop: (NSView) -> Void = { sub in
        guard !(sub is NSButton) else { return }; let cls = String(describing: type(of: sub))
        if sub is NSVisualEffectView || cls.contains("Background") || cls.contains("Backdrop") || cls.contains("Decoration") || cls.contains("Separator") || cls.contains("Pocket") || cls.contains("Material") || cls.contains("Glass") { if !sub.isHidden { sub.isHidden = true }; if sub.alphaValue > 0 { sub.alphaValue = 0 } }
      }
      for sub in titlebarView.subviews { hideBackdrop(sub) }
      if let container = titlebarView.superview { container.wantsLayer = true; container.layer?.backgroundColor = NSColor.clear.cgColor; for sub in container.subviews where sub !== titlebarView { hideBackdrop(sub) } }
    }
  }
  @MainActor static func syncMainWindowToVisibleFrame(_ win: NSWindow, screen: NSScreen? = nil) {
    guard !(win is NSPanel), win.identifier?.rawValue != "MacStageMainBackdrop", !win.styleMask.contains(.fullScreen) else { return }
    guard let vis = (screen ?? win.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
    let target = StageLayout.unifiedShellFrame(for: vis)
    if target.width > 0, win.frame != target {
      CATransaction.begin(); CATransaction.setDisableActions(true)
      win.setFrame(target, display: true, animate: false)
      CATransaction.commit()
    }
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true); MainActor.assumeIsolated { Self.sharedStore?.start() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
      MainActor.assumeIsolated {
        guard Self.sharedStore?.viewMode != .stage else { return }
        for win in NSApp.windows where !(win is NSPanel) && win.identifier?.rawValue != "MacStageMainBackdrop" {
          Self.configureMainWindow(win)
          if win.styleMask.contains(.fullScreen) { win.toggleFullScreen(nil) }
          Self.syncMainWindowToVisibleFrame(win)
        }
      }
    }
  }
  func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { Self.sharedStore?.shutdown() } }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if let backdrop = NSApp.windows.first(where: { $0.identifier?.rawValue == "MacStageMainBackdrop" && $0.isVisible }) {
      backdrop.orderFront(nil)
      return false
    }
    if let mainWin = NSApp.windows.first(where: { !($0 is NSPanel) && $0.identifier?.rawValue != "MacStageMainBackdrop" && $0.frame.width > 400 }) {
      CATransaction.begin(); CATransaction.setDisableActions(true)
      MainActor.assumeIsolated { Self.configureMainWindow(mainWin); Self.syncMainWindowToVisibleFrame(mainWin) }
      if mainWin.isMiniaturized { mainWin.deminiaturize(nil) } else if !mainWin.isVisible { mainWin.alphaValue = 1; mainWin.makeKeyAndOrderFront(nil) }
      CATransaction.commit()
      MainActor.assumeIsolated { Self.sharedStore?.resumeAfterWindowReopen() }; NSApp.activate(ignoringOtherApps: true); return false
    }
    return true
  }
}

@main struct MacStageNativeApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate; @StateObject private var store: MissionStore
  @MainActor init() { let c = MissionStore(); _store = StateObject(wrappedValue: c); AppDelegate.sharedStore = c }
  private func cmd(_ t: String, _ a: StageShortcutAction, key: KeyEquivalent) -> some View { Button(t) { _ = store.handleStageShortcut(a, fromMenuCommand: true) }.keyboardShortcut(key, modifiers: [.control, .option]).disabled(!store.globalShortcutsEnabled) }
  var body: some Scene {
    Window("MacStage", id: "main") { MissionControlRootView().environmentObject(store).frame(minWidth: 960, minHeight: 640).onAppear { store.start() } }
      .windowStyle(.hiddenTitleBar).defaultSize(width: 1480, height: 920)
      .commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(after: .toolbar) {
          Button("命令面板") { _ = store.handleStageShortcut(.toggleCommandPalette, fromMenuCommand: true) }.keyboardShortcut("k", modifiers: .command)
          Button("快捷设置") { _ = store.handleStageShortcut(.toggleSettings, fromMenuCommand: true) }.keyboardShortcut(",", modifiers: .command); Divider()
          cmd("空间模式", .modeSpatial, key: "1"); cmd("舞台：1 栏聚焦", .modeStage1Col, key: "2"); cmd("舞台：2 栏并排", .modeStage2Col, key: "3"); cmd("舞台：3 栏并排", .modeStage3Col, key: "4")
          cmd("循环切换外观", .cycleTheme, key: "d"); Button("舞台切换到下一块屏幕") { store.cycleStageDisplay() }.disabled(store.availableDisplays.count < 2)
          cmd("展开/收起中转篮", .toggleRightShelf, key: "s"); Divider()
          cmd("舞台向左滚动", .ribbonLeft, key: .leftArrow); cmd("舞台向右滚动", .ribbonRight, key: .rightArrow); cmd("舞台回到前排", .ribbonFront, key: .upArrow)
        }
      }
  }
}
