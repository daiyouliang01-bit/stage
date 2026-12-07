import AppKit
import SwiftUI

/// 待投递的内容：文件路径 / 图片 / 文本三选一（可同时带图片与文件路径）。
struct SendPayload {
  var filePath: String?
  var image: NSImage?
  var text: String?
  var title: String
}

/// 「发往…」选择面板：选目标 Agent / App，附一句话后发送。
/// 中转篮卡片与顶栏下载卡片共用；投递逻辑见 MissionStore.deliverPayloadToEntity。
struct SendToTargetPanel: View {
  @EnvironmentObject var store: MissionStore
  let payload: SendPayload
  var onDone: () -> Void
  var onBack: (() -> Void)? = nil

  @State private var selectedId: String? = nil
  @State private var note: String = ""

  /// 能接收投递的目标：开着窗口的 App/Agent，或可直接跑 CLI 的 Agent。Agent 排前面。
  private var targets: [StageEntity] {
    store.entities
      .filter { $0.windowCount > 0 || $0.hasCliRunner }
      .sorted { a, b in
        if (a.kind == .agent) != (b.kind == .agent) { return a.kind == .agent }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
      }
  }

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let list = targets
    let chosen = list.first(where: { $0.id == selectedId })

    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        if let onBack {
          Button(action: onBack) {
            Image(systemName: "chevron.left")
              .font(.system(size: 11, weight: .semibold))
          }
          .buttonStyle(.plain)
        }
        Image(systemName: "paperplane.fill")
          .font(.system(size: 11))
          .foregroundColor(palette.accent)
        Text("发往…")
          .font(.system(size: 12.5, weight: .semibold))
        Text(payload.title)
          .font(.system(size: 11))
          .foregroundColor(palette.textSecondary)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 0)
      }

      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(list) { ent in
            let selected = ent.id == selectedId
            Button {
              selectedId = ent.id
            } label: {
              HStack(spacing: 8) {
                RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: 18, cornerRadius: 4)
                Text(ent.name)
                  .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                  .foregroundColor(palette.textPrimary)
                  .lineLimit(1)
                Text(ent.kind == .agent ? (ent.windowCount == 0 ? "CLI" : "Agent") : "App")
                  .font(.system(size: 9.5, weight: .medium))
                  .foregroundColor(palette.textMuted)
                  .padding(.horizontal, 5)
                  .padding(.vertical, 1)
                  .background(palette.inputBg, in: Capsule())
                Spacer(minLength: 0)
                if selected {
                  Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(palette.accent)
                }
              }
              .padding(.horizontal, 8)
              .padding(.vertical, 5)
              .contentShape(Rectangle())
              .background(selected ? palette.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
          }
        }
      }
      .frame(height: min(240, CGFloat(max(1, list.count)) * 30 + 4))

      TextField("附带一句话（可选，回车发送）", text: $note, axis: .vertical)
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 11.5))
        .lineLimit(1...4)
        .onSubmit { send(chosen) }

      HStack {
        Spacer()
        Button("取消", action: onDone)
          .keyboardShortcut(.cancelAction)
        Button {
          send(chosen)
        } label: {
          Text(chosen.map { "发送到 \($0.name)" } ?? "先选择目标")
        }
        .buttonStyle(.borderedProminent)
        .disabled(chosen == nil)
      }
      .font(.system(size: 11.5))
    }
    .padding(14)
    .frame(width: 320)
    .onAppear {
      if selectedId == nil {
        let preferred = [store.lastSendTargetId, store.activeEntityId]
        selectedId = preferred.first(where: { id in list.contains(where: { $0.id == id }) }) ?? list.first?.id
      }
    }
  }

  private func send(_ target: StageEntity?) {
    guard let target else { return }
    store.deliverPayloadToEntity(
      entity: target,
      filePath: payload.filePath,
      image: payload.image,
      text: payload.text,
      note: note
    )
    onDone()
  }
}

/// 带弹出式选择面板的「发往…」按钮。
struct SendToButton: View {
  @EnvironmentObject var store: MissionStore
  let payload: SendPayload
  @State private var open = false

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    Button {
      open = true
    } label: {
      Label("发往…", systemImage: "paperplane.fill")
        .font(.system(size: 10, weight: .semibold))
        .foregroundColor(palette.isDark ? Color.black : Color.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(palette.accent, in: Capsule())
    }
    .buttonStyle(.plain)
    .popover(isPresented: $open, arrowEdge: .leading) {
      SendToTargetPanel(payload: payload, onDone: { open = false })
        .environmentObject(store)
    }
  }
}
