import AppKit
import SwiftUI

struct FloatingHUDComposer: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  var compact: Bool = false
  var shortPlaceholder: Bool = false

  @State private var draftText = ""

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let isPureCli = (entity.kind == .agent && entity.windowCount == 0 && entity.hasCliRunner)
    let keyStyle = store.sendKeyStyle(for: entity.id)
    let axTrusted = store.isAccessibilityAuthorized

    VStack(spacing: 6) {
      if isPureCli, let latest = store.messages(for: entity).last, latest.role == "assistant" {
        HStack(spacing: 8) {
          Circle()
            .fill(latest.status == "streaming" ? palette.accent : palette.liveGreen)
            .frame(width: 6, height: 6)
          Text(latest.text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundColor(palette.textPrimary)
            .lineLimit(2)
          Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(palette.cardElevatedBg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(palette.rimBorder, lineWidth: 1)
        )
      }

      HStack(spacing: 7) {
        RealAppIconView(
          appPath: entity.appPath,
          bundleId: entity.bundleId,
          fallbackName: entity.name,
          size: compact ? 20 : 22,
          cornerRadius: 6
        )

        TextField(
          isPureCli
            ? (shortPlaceholder ? "发给 \(entity.name)…" : "直接向 \(entity.name) CLI 下发指令…")
            : (shortPlaceholder ? "发给 \(entity.name)…" : (compact ? "直发到 \(entity.name) 对话框（无弹窗）…" : "直接向 \(entity.name) 输入消息并\(keyStyle == .pasteOnly ? "填入" : "自动发送")…")),
          text: $draftText
        )
        .textFieldStyle(.plain)
        .font(.system(size: compact ? 11.5 : 12.5))
        .foregroundColor(palette.textPrimary)
        .onSubmit {
          submitDraft()
        }

        if !isPureCli {
          if !axTrusted {
            Button {
              store.requestAccessibilityAuth()
            } label: {
              Text(compact ? "需辅助权限" : "开启自动发送权限")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(palette.isDark ? palette.urgentAmber : Color(red: 0.65, green: 0.35, blue: 0.04))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(palette.urgentAmber.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("开启辅助功能权限以直接填入对应窗口对话框")
          }

          Button {
            store.cycleSendKeyStyle(for: entity.id)
          } label: {
            Text(keyStyle.shortLabel)
              .font(.system(size: 10, weight: .medium, design: .monospaced))
              .foregroundColor(palette.textSecondary)
              .padding(.horizontal, 7)
              .padding(.vertical, 4)
              .background(palette.inputBg, in: Capsule())
          }
          .buttonStyle(.plain)
          .help("切换目标窗口发送快捷键：回车 / ⌘+回车 / 仅填入")
        }

        if isPureCli && entity.isStreaming {
          Button {
            store.cancelAgentRun(entity.id)
          } label: {
            Image(systemName: "stop.fill")
              .font(.system(size: 10, weight: .bold))
              .foregroundColor(.white)
              .padding(6.5)
              .background(Color.red.opacity(0.85), in: Circle())
          }
          .buttonStyle(.plain)
        }

        Button(action: submitDraft) {
          Image(systemName: "paperplane.fill")
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(palette.isDark ? Color.black : Color.white)
            .padding(compact ? 6 : 7.5)
            .background(
              draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? palette.textMuted
                : palette.accent,
              in: Circle()
            )
        }
        .buttonStyle(.plain)
        .disabled(draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
      .padding(.horizontal, compact ? 10 : 12)
      .padding(.vertical, compact ? 6.5 : 8)
      .background(.ultraThinMaterial, in: Capsule())
      .background(palette.cardElevatedBg, in: Capsule())
      .overlay(
        Capsule().strokeBorder(palette.rimHighlight.opacity(0.55), lineWidth: 1)
      )
      .shadow(color: Color.black.opacity(palette.isDark ? 0.42 : 0.14), radius: 14, y: 5)
    }
  }

  private func submitDraft() {
    let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    draftText = ""
    // 发送后立刻让顶栏浮动面板交出输入焦点，确保后续按键注入打进目标真实窗口
    if let panel = NSApp.keyWindow as? NSPanel {
      panel.makeFirstResponder(nil)
      panel.resignKey()
    }
    store.sendMessage(to: entity, text: text)
  }
}
