import AppKit
import SwiftUI

struct MissionControlRootView: View {
  @EnvironmentObject var store: MissionStore

  var body: some View {
    let palette = StagePalette(theme: store.theme)

    ZStack {
      if store.viewMode == .stage {
        // 统一舞台模式下主窗口会立即隐藏，只保留轻量静态占位，彻底停止背景视频解码与重复 SwiftUI 重绘
        palette.canvasBottom.ignoresSafeArea()
        PerimeterHandoffPlaceholderView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        AmbientNatureBackgroundView(theme: store.theme)

        VStack(spacing: 0) {
          AmbientHeaderView()

          // Main content + non-occluding side-by-side right drawers
          HStack(spacing: 12) {
            SpatialStageView()
              .frame(maxWidth: .infinity, maxHeight: .infinity)

            if store.todosOpen {
              TaskDrawerView()
                .padding(.trailing, 14)
                .padding(.vertical, 6)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else if store.activeWorkbenchId != nil {
              CompanionDrawerView()
                .padding(.trailing, 14)
                .padding(.vertical, 6)
                .transition(.move(edge: .trailing).combined(with: .opacity))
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
          Text(toast)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(palette.textPrimary)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .background(palette.cardElevatedBg, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.accent.opacity(0.45), lineWidth: 1))
            .shadow(radius: 14)
            .padding(.bottom, 76)
        }
        .allowsHitTesting(false)
      }
    }
    .preferredColorScheme(store.theme == .dusk ? .dark : .light)
    .sheet(isPresented: Binding(
      get: { store.viewMode == .spatial && store.agentRegistryOpen },
      set: { store.agentRegistryOpen = $0 }
    )) {
      AgentRegistryModalView().environmentObject(store)
    }
    .sheet(isPresented: Binding(
      get: { store.viewMode == .spatial && store.dockCustomizeOpen },
      set: { store.dockCustomizeOpen = $0 }
    )) {
      DockCustomizeSheet().environmentObject(store)
    }
    .sheet(isPresented: Binding(
      get: { store.viewMode == .spatial && store.commandPaletteOpen },
      set: { store.commandPaletteOpen = $0 }
    )) {
      CommandPaletteModalView().environmentObject(store)
    }
    .sheet(isPresented: Binding(
      get: { store.viewMode == .spatial && store.settingsOpen },
      set: { store.settingsOpen = $0 }
    )) {
      QuickSettingsModalView().environmentObject(store)
    }
    .sheet(
      isPresented: Binding(
        get: { store.viewMode == .spatial && store.cropEditorEntityId != nil },
        set: { if !$0 { store.closeCropEditor() } }
      )
    ) {
      if let cid = store.cropEditorEntityId,
         let ent = store.entities.first(where: { $0.id == cid }) {
        ROICropEditorSheet(entity: ent).environmentObject(store)
      }
    }
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  static weak var sharedStore: MissionStore?

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    MainActor.assumeIsolated {
      Self.sharedStore?.start()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
      for win in NSApp.windows where !(win is NSPanel) && win.identifier?.rawValue != "MacStageMainBackdrop" {
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.styleMask.insert(.fullSizeContentView)
        win.isMovableByWindowBackground = false
        win.isOpaque = true
        win.minSize = NSSize(width: 960, height: 640)
        // Ensure MacStage stays in a shared desktop Space so .floating curtain passthrough works seamlessly
        if win.styleMask.contains(.fullScreen) {
          win.toggleFullScreen(nil)
          if let vis = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            win.setFrame(vis, display: true)
          }
        }
      }
    }
  }

  func applicationWillTerminate(_ notification: Notification) {
    MainActor.assumeIsolated {
      Self.sharedStore?.shutdown()
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // Perimeter Stage mode hides mainWindow while floating HUD panels and real OS windows stay active
    false
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if NSApp.windows.contains(where: { $0.identifier?.rawValue == "MacStageMainBackdrop" && $0.isVisible }) {
      return false
    }
    if let mainWin = NSApp.windows.first(where: {
      !($0 is NSPanel) && $0.identifier?.rawValue != "MacStageMainBackdrop" && $0.frame.width > 400
    }) {
      if mainWin.isMiniaturized {
        mainWin.deminiaturize(nil)
      } else if !mainWin.isVisible {
        mainWin.alphaValue = 1
        mainWin.makeKeyAndOrderFront(nil)
      }
      MainActor.assumeIsolated {
        Self.sharedStore?.resumeAfterWindowReopen()
      }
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

  var body: some Scene {
    WindowGroup {
      MissionControlRootView()
        .environmentObject(store)
        .frame(minWidth: 960, minHeight: 640)
        .onAppear { store.start() }
    }
    .defaultSize(width: 1480, height: 920)
    .commands {
      CommandGroup(after: .toolbar) {
        Button("命令面板") {
          store.setCommandPaletteOpen(!store.commandPaletteOpen)
        }
        .keyboardShortcut("k", modifiers: .command)

        Button("快捷设置") {
          store.setSettingsOpen(!store.settingsOpen)
        }
        .keyboardShortcut(",", modifiers: .command)

        Divider()

        Button("空间模式") {
          store.setViewMode(.spatial)
        }
        .keyboardShortcut("1", modifiers: [.control, .option])

        Button("舞台：1 栏聚焦") {
          store.setRibbonMaxColumns(1)
          store.setViewMode(.stage)
        }
        .keyboardShortcut("2", modifiers: [.control, .option])

        Button("舞台：2 栏并排") {
          store.setRibbonMaxColumns(2)
          store.setViewMode(.stage)
        }
        .keyboardShortcut("3", modifiers: [.control, .option])

        Button("舞台：3 栏并排") {
          store.setRibbonMaxColumns(3)
          store.setViewMode(.stage)
        }
        .keyboardShortcut("4", modifiers: [.control, .option])

        Button("循环切换外观") {
          store.cycleThemePreference()
        }
        .keyboardShortcut("d", modifiers: [.control, .option])

        Button("展开/收起中转篮") {
          if store.viewMode == .stage && store.ribbonMaxColumns == 1 {
            store.toggleFocusRightShelf()
          }
        }
        .keyboardShortcut("s", modifiers: [.control, .option])

        Divider()

        Button("舞台向左滚动") {
          if store.viewMode == .stage { store.scrollRibbon(delta: -1) }
        }
        .keyboardShortcut(.leftArrow, modifiers: [.control, .option])

        Button("舞台向右滚动") {
          if store.viewMode == .stage { store.scrollRibbon(delta: 1) }
        }
        .keyboardShortcut(.rightArrow, modifiers: [.control, .option])

        Button("舞台回到前排") {
          if store.viewMode == .stage { store.scrollRibbonToFront() }
        }
        .keyboardShortcut(.upArrow, modifiers: [.control, .option])
      }
    }
  }
}
