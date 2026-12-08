import AppKit
import SwiftUI

struct MissionControlRootView: View {
  @EnvironmentObject var store: MissionStore

  private enum ActiveSheet: String, Identifiable {
    case agentRegistry, dockCustomize, commandPalette, settings, cropEditor
    var id: String { rawValue }
  }

  private var activeSheet: Binding<ActiveSheet?> {
    Binding(
      get: {
        guard store.viewMode == .spatial else { return nil }
        if store.cropEditorEntityId != nil { return .cropEditor }
        if store.agentRegistryOpen { return .agentRegistry }
        if store.dockCustomizeOpen { return .dockCustomize }
        if store.commandPaletteOpen { return .commandPalette }
        return store.settingsOpen ? .settings : nil
      },
      set: { if $0 == nil { if store.cropEditorEntityId != nil { store.closeCropEditor() }; store.openExclusiveModal(nil) } }
    )
  }

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    ZStack {
      if store.viewMode == .stage {
        palette.canvasBottom.ignoresSafeArea()
        PerimeterHandoffPlaceholderView().frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        AmbientNatureBackgroundView(theme: store.theme)
        VStack(spacing: 0) {
          AmbientHeaderView()
          HStack(spacing: 12) {
            SpatialStageView().frame(maxWidth: .infinity, maxHeight: .infinity)
            if store.todosOpen {
              TaskDrawerView().padding(.trailing, 14).padding(.vertical, 6).transition(.move(edge: .trailing).combined(with: .opacity))
            } else if store.activeWorkbenchId != nil {
              CompanionDrawerView().padding(.trailing, 14).padding(.vertical, 6).transition(.move(edge: .trailing).combined(with: .opacity))
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .animation(.spring(response: 0.28, dampingFraction: 0.86), value: store.todosOpen)
          .animation(.spring(response: 0.28, dampingFraction: 0.86), value: store.activeWorkbenchId)
        }
      }
      if let toast = store.toastMessage {
        VStack {
          Spacer()
          Text(toast).font(.system(size: 12, weight: .medium)).foregroundColor(palette.textPrimary)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule()).background(palette.cardElevatedBg, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.accent.opacity(0.45), lineWidth: 1))
            .shadow(radius: 14).padding(.bottom, 76)
        }
        .allowsHitTesting(false)
      }
    }
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
    .sheet(item: activeSheet) { sheet in
      Group {
        switch sheet {
        case .agentRegistry: AgentRegistryModalView()
        case .dockCustomize: DockCustomizeSheet()
        case .commandPalette: CommandPaletteModalView()
        case .settings: QuickSettingsModalView()
        case .cropEditor:
          if let cid = store.cropEditorEntityId, let ent = store.entities.first(where: { $0.id == cid }) { ROICropEditorSheet(entity: ent) }
        }
      }
      .environmentObject(store)
    }
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  static weak var sharedStore: MissionStore?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular); NSApp.activate(ignoringOtherApps: true)
    MainActor.assumeIsolated { Self.sharedStore?.start() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
      for win in NSApp.windows where !(win is NSPanel) && win.identifier?.rawValue != "MacStageMainBackdrop" {
        win.titleVisibility = .hidden; win.titlebarAppearsTransparent = true
        win.styleMask.insert(.fullSizeContentView); win.isMovableByWindowBackground = false
        win.isOpaque = true; win.minSize = NSSize(width: 960, height: 640)
        if win.styleMask.contains(.fullScreen) {
          win.toggleFullScreen(nil)
          if let vis = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame { win.setFrame(vis, display: true) }
        }
      }
    }
  }

  func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { Self.sharedStore?.shutdown() } }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if NSApp.windows.contains(where: { $0.identifier?.rawValue == "MacStageMainBackdrop" && $0.isVisible }) { return false }
    if let mainWin = NSApp.windows.first(where: { !($0 is NSPanel) && $0.identifier?.rawValue != "MacStageMainBackdrop" && $0.frame.width > 400 }) {
      if mainWin.isMiniaturized { mainWin.deminiaturize(nil) }
      else if !mainWin.isVisible { mainWin.alphaValue = 1; mainWin.makeKeyAndOrderFront(nil) }
      MainActor.assumeIsolated { Self.sharedStore?.resumeAfterWindowReopen() }
      NSApp.activate(ignoringOtherApps: true)
      return false
    }
    return true
  }
}

@main
struct MacStageNativeApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
  @StateObject private var store: MissionStore

  @MainActor
  init() {
    let created = MissionStore()
    _store = StateObject(wrappedValue: created)
    AppDelegate.sharedStore = created
  }

  @ViewBuilder
  private func globalCmd(_ title: String, _ action: StageShortcutAction, key: KeyEquivalent) -> some View {
    Button(title) { _ = store.handleStageShortcut(action, fromMenuCommand: true) }
      .keyboardShortcut(key, modifiers: [.control, .option])
      .disabled(!store.globalShortcutsEnabled)
  }

  var body: some Scene {
    WindowGroup {
      MissionControlRootView().environmentObject(store).frame(minWidth: 960, minHeight: 640).onAppear { store.start() }
    }
    .defaultSize(width: 1480, height: 920)
    .commands {
      CommandGroup(after: .toolbar) {
        Button("命令面板") { _ = store.handleStageShortcut(.toggleCommandPalette, fromMenuCommand: true) }.keyboardShortcut("k", modifiers: .command)
        Button("快捷设置") { _ = store.handleStageShortcut(.toggleSettings, fromMenuCommand: true) }.keyboardShortcut(",", modifiers: .command)
        Divider()
        globalCmd("空间模式", .modeSpatial, key: "1")
        globalCmd("舞台：1 栏聚焦", .modeStage1Col, key: "2")
        globalCmd("舞台：2 栏并排", .modeStage2Col, key: "3")
        globalCmd("舞台：3 栏并排", .modeStage3Col, key: "4")
        globalCmd("循环切换外观", .cycleTheme, key: "d")
        Button("舞台切换到下一块屏幕") { store.cycleStageDisplay() }.disabled(store.availableDisplays.count < 2)
        globalCmd("展开/收起中转篮", .toggleRightShelf, key: "s")
        Divider()
        globalCmd("舞台向左滚动", .ribbonLeft, key: .leftArrow)
        globalCmd("舞台向右滚动", .ribbonRight, key: .rightArrow)
        globalCmd("舞台回到前排", .ribbonFront, key: .upArrow)
      }
    }
  }
}
