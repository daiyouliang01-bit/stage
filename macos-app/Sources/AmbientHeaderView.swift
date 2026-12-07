import AppKit
import SwiftUI

struct AmbientHeaderView: View {
  @EnvironmentObject var store: MissionStore

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let activeCount = store.entities.filter { $0.isRunning }.count

    HStack(spacing: 10) {
      if store.viewMode != .spatial {
        StageTrafficLightsView(
          onClose: { store.closeStageWindow() },
          onMinimize: { store.minimizeStageWindow() },
          onZoom: { store.zoomOrExitStage() }
        )
      }

      HStack(alignment: .firstTextBaseline, spacing: 7) {
        Text(store.clockText.isEmpty ? currentHHMM() : store.clockText)
          .font(.system(size: 25, weight: .light, design: .rounded))
          .foregroundColor(palette.textPrimary)

        HStack(spacing: 4) {
          Circle()
            .fill(palette.liveGreen)
            .frame(width: 6.5, height: 6.5)
          Text("\(activeCount) 在线")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(palette.textSecondary)
        }
      }
      .padding(.leading, store.viewMode == .spatial ? 46 : 4)

      // Custom widget cards directly to the right of the top-left Clock & Status area
      PebbleDockView()
        .frame(maxWidth: .infinity, alignment: .leading)

      HStack(spacing: 3) {
        ForEach(ViewMode.allCases, id: \.self) { mode in
          let selected = store.viewMode == mode
          Button {
            store.setViewMode(mode)
          } label: {
            Text(mode.title)
              .font(.system(size: 12, weight: selected ? .semibold : .medium))
              .foregroundColor(selected ? (palette.isDark ? Color.black : Color.white) : palette.textSecondary)
              .padding(.horizontal, 12)
              .padding(.vertical, 5.5)
              .background(Capsule().fill(selected ? palette.accent : Color.clear))
          }
          .buttonStyle(.plain)
        }
      }
      .padding(3)
      .background(.ultraThinMaterial, in: Capsule())
      .background(palette.cardElevatedBg, in: Capsule())
      .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 1))
      .fixedSize()

      HStack(spacing: 5) {
        Button {
          store.toggleWorkbench()
        } label: {
          Label("书签耳", systemImage: "bookmark")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(store.activeWorkbenchId != nil ? palette.accent : palette.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
        }
        .buttonStyle(.plain)

        Button {
          store.setAgentRegistryOpen(true)
        } label: {
          Label("Agent \(store.discoveredAgents.count)", systemImage: "cpu")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(palette.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
        }
        .buttonStyle(.plain)

        Button {
          store.toggleTodosDrawer()
        } label: {
          let pending = store.todos.filter { $0.status != "done" }.count
          Label("\(pending)", systemImage: "checklist")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(store.todosOpen ? palette.accent : palette.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
        }
        .buttonStyle(.plain)

        Menu {
          ForEach(ThemePreference.allCases, id: \.self) { pref in
            Button {
              store.setThemePreference(pref, userInitiated: true)
            } label: {
              HStack {
                Text(pref.title)
                if store.themePreference == pref {
                  Image(systemName: "checkmark")
                }
              }
            }
          }
          Divider()
          Button {
            store.setSyncAppsWithStageTheme(!store.syncAppsWithStageTheme)
          } label: {
            HStack {
              Text("所有 App 跟随 Stage 外观")
              if store.syncAppsWithStageTheme {
                Image(systemName: "checkmark")
              }
            }
          }
        } label: {
          Image(systemName: store.themePreference.icon)
            .font(.system(size: 11.5))
            .foregroundColor(palette.accent)
            .padding(5)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("外观：\(store.themePreference.title)（⌃⌥D 循环切换）")

        Button {
          store.setCommandPaletteOpen(!store.commandPaletteOpen)
        } label: {
          Text("⌘K")
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundColor(store.commandPaletteOpen ? palette.accent : palette.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4.5)
        }
        .buttonStyle(.plain)
        .help("命令面板（⌘K / 全局 ⌃⌥K）")

        Button {
          store.setSettingsOpen(!store.settingsOpen)
        } label: {
          Image(systemName: "gearshape")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundColor(store.settingsOpen ? palette.accent : palette.textSecondary)
            .padding(5)
        }
        .buttonStyle(.plain)
        .help("快捷设置（⌘, / 全局 ⌃⌥,）")
      }
      .padding(.horizontal, 5)
      .padding(.vertical, 2.5)
      .background(.ultraThinMaterial, in: Capsule())
      .background(palette.cardElevatedBg, in: Capsule())
      .overlay(Capsule().strokeBorder(palette.rimBorder, lineWidth: 1))
      .fixedSize()
    }
    .padding(.horizontal, 14)
    .padding(.top, 8)
    .padding(.bottom, 5)
  }

  private func currentHHMM() -> String {
    let df = DateFormatter()
    df.dateFormat = "HH:mm"
    return df.string(from: Date())
  }
}

/// 聚焦 / 连排顶栏复用与空间模式一致的 macOS 红黄绿三点窗口控制键。
private struct StageTrafficLightsView: View {
  let onClose: () -> Void
  let onMinimize: () -> Void
  let onZoom: () -> Void
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 8) {
      lightButton(
        color: Color(red: 1.0, green: 0.373, blue: 0.341),
        symbol: "xmark",
        symbolSize: 6.5,
        helpText: "关闭舞台窗口（归还全部外部窗口，点 Dock 可重开）",
        action: onClose
      )
      lightButton(
        color: Color(red: 0.996, green: 0.737, blue: 0.180),
        symbol: "minus",
        symbolSize: 6.5,
        helpText: "最小化到 Dock（还原时恢复当前模式）",
        action: onMinimize
      )
      lightButton(
        color: Color(red: 0.157, green: 0.784, blue: 0.251),
        symbol: "arrow.up.left.and.arrow.down.right",
        symbolSize: 6.0,
        helpText: "退出舞台，返回空间窗口",
        action: onZoom
      )
    }
    .padding(.leading, 2)
    .fixedSize()
    .onHover { hovering = $0 }
  }

  private func lightButton(
    color: Color,
    symbol: String,
    symbolSize: CGFloat,
    helpText: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      ZStack {
        Circle()
          .fill(color)
          .frame(width: 12, height: 12)
          .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.5))
        if hovering {
          Image(systemName: symbol)
            .font(.system(size: symbolSize, weight: .bold))
            .foregroundColor(Color.black.opacity(0.65))
        }
      }
    }
    .buttonStyle(.plain)
    .help(helpText)
  }
}
