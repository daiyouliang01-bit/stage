import AppKit
import SwiftUI

struct AmbientHeaderView: View {
  @EnvironmentObject var store: MissionStore

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let activeCount = store.entities.filter(\.isRunning).count

    HStack(spacing: 10) {
      if store.viewMode != .spatial {
        TrafficLightsView(
          closeHelp: "关闭舞台窗口（归还全部外部窗口，点 Dock 可重开）",
          minimizeHelp: "最小化到 Dock（还原时恢复当前模式）",
          zoomHelp: "退出舞台，返回空间窗口",
          onClose: { store.closeStageWindow() },
          onMinimize: { store.minimizeStageWindow() },
          onZoom: { store.zoomOrExitStage() }
        ).padding(.leading, 2)
      }

      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Text(store.clockText.isEmpty ? store.nowHHMM() : store.clockText)
          .font(.system(size: 25, weight: .light, design: .rounded)).foregroundColor(palette.textPrimary)
        HStack(spacing: 4) {
          Circle().fill(palette.liveGreen).frame(width: 6.5, height: 6.5)
          Text("\(activeCount) 在线").font(.system(size: 11, weight: .medium)).foregroundColor(palette.textSecondary)
        }
      }
      .padding(.leading, store.viewMode == .spatial ? 46 : 4)

      PebbleDockView().frame(maxWidth: .infinity, alignment: .leading)

      HStack(spacing: 3) {
        ForEach(ViewMode.allCases, id: \.self) { mode in
          let selected = store.viewMode == mode
          Button(mode.title) { store.setViewMode(mode) }
            .buttonStyle(.plain)
            .stagePill(fg: selected ? palette.onAccent : palette.textSecondary, bg: selected ? palette.accent : .clear, size: 12, weight: selected ? .semibold : .medium, hPad: 12, vPad: 5.5)
        }
      }
      .padding(3).stageCapsule(palette: palette, material: true).fixedSize()

      HStack(spacing: 5) {
        actionLabel("书签耳", "bookmark", store.activeWorkbenchId != nil, palette) { store.toggleWorkbench() }
        actionLabel("Agent \(store.discoveredAgents.count)", "cpu", false, palette) { store.setAgentRegistryOpen(true) }
        actionLabel("\(store.todos.filter { $0.status != "done" }.count)", "checklist", store.todosOpen, palette) { store.toggleTodosDrawer() }

        if store.availableDisplays.count > 1 {
          StageDisplayPickerMenu(store: store, includeCycleAction: true, hideIndicator: true) { matched in
            Image(systemName: "display.2").font(.system(size: 11.5))
              .foregroundColor(store.stageDisplayPreferenceKey.isEmpty ? palette.textPrimary : palette.accent)
              .padding(5)
              .help(matched.map { "舞台显示屏幕：\($0.name)" } ?? (store.stageDisplayPreferenceKey.isEmpty ? "舞台屏幕：跟随空间主窗" : "舞台偏好屏幕未连接，已自动回退"))
          }
        }

        Menu {
          ForEach(ThemePreference.allCases, id: \.self) { pref in
            Button { store.setThemePreference(pref, userInitiated: true) } label: {
              HStack { Text(pref.title); if store.themePreference == pref { Image(systemName: "checkmark") } }
            }
          }
          Divider()
          Button { store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme) } label: {
            HStack { Text("所有 App 跟随 Stage 外观"); if store.syncAppsWithStageTheme { Image(systemName: "checkmark") } }
          }
        } label: {
          Image(systemName: store.themePreference.icon).font(.system(size: 11.5)).foregroundColor(palette.accent).padding(5)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("外观：\(store.themePreference.title)（⌃⌥D 循环切换）")

        Button { store.setCommandPaletteOpen(!store.commandPaletteOpen) } label: {
          Text("⌘K").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundColor(store.commandPaletteOpen ? palette.accent : palette.textSecondary)
            .padding(.horizontal, 6).padding(.vertical, 4.5)
        }.buttonStyle(.plain).help("命令面板（⌘K / 全局 ⌃⌥K）")

        Button { store.setSettingsOpen(!store.settingsOpen) } label: {
          Image(systemName: "gearshape").font(.system(size: 11.5, weight: .medium))
            .foregroundColor(store.settingsOpen ? palette.accent : palette.textSecondary).padding(5)
        }.buttonStyle(.plain).help("快捷设置（⌘, / 全局 ⌃⌥,）")
      }
      .padding(.horizontal, 5).padding(.vertical, 2.5).stageCapsule(palette: palette, material: true).fixedSize()
    }
    .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 5)
  }

  private func actionLabel(_ title: String, _ icon: String, _ active: Bool, _ palette: StagePalette, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label(title, systemImage: icon).font(.system(size: 11, weight: .medium))
        .foregroundColor(active ? palette.accent : palette.textPrimary).padding(.horizontal, 8).padding(.vertical, 5.5)
    }.buttonStyle(.plain)
  }
}
