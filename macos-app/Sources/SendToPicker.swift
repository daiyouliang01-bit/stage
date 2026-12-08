import AppKit
import SwiftUI

struct SendPayload {
  var filePath: String?
  var image: NSImage?
  var text: String?
  var title: String
}

struct SendToTargetPanel: View {
  @EnvironmentObject var store: MissionStore
  let payload: SendPayload
  var onDone: () -> Void
  var onBack: (() -> Void)? = nil
  @State private var selectedId: String? = nil; @State private var note = ""

  private var targets: [StageEntity] {
    store.entities.filter { $0.windowCount > 0 || $0.hasCliRunner }.sorted { a, b in
      (a.kind == .agent) != (b.kind == .agent) ? (a.kind == .agent) : (a.name.localizedStandardCompare(b.name) == .orderedAscending)
    }
  }

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let list = targets
    let chosen = list.first(where: { $0.id == selectedId })

    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        if let onBack {
          Button(action: onBack) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)) }.buttonStyle(.plain)
        }
        Image(systemName: "paperplane.fill").font(.system(size: 11)).foregroundColor(palette.accent)
        Text("发往…").font(.system(size: 12.5, weight: .semibold))
        Text(payload.title).font(.system(size: 11)).foregroundColor(palette.textSecondary).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 0)
      }

      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(list) { ent in
            let selected = ent.id == selectedId
            Button { selectedId = ent.id } label: {
              HStack(spacing: 8) {
                RealAppIconView(appPath: ent.appPath, bundleId: ent.bundleId, fallbackName: ent.name, size: 18, cornerRadius: 4)
                Text(ent.name).font(.system(size: 11.5, weight: selected ? .semibold : .regular)).foregroundColor(palette.textPrimary).lineLimit(1)
                Text(ent.kind == .agent ? (ent.windowCount == 0 ? "CLI" : "Agent") : "App")
                  .stagePill(fg: palette.textMuted, bg: palette.inputBg, size: 9.5, hPad: 5, vPad: 1)
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark.circle.fill").foregroundColor(palette.accent) }
              }
              .padding(.horizontal, 8).padding(.vertical, 5).contentShape(Rectangle())
              .background(selected ? palette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }.buttonStyle(.plain)
          }
        }
      }.frame(height: min(240, CGFloat(max(1, list.count)) * 30 + 4))

      TextField("附带一句话（可选，回车发送）", text: $note, axis: .vertical)
        .textFieldStyle(.roundedBorder).font(.system(size: 11.5)).lineLimit(1...4).onSubmit { send(chosen) }

      HStack {
        Spacer()
        Button("取消", action: onDone).keyboardShortcut(.cancelAction)
        Button(chosen.map { "发送到 \($0.name)" } ?? "先选择目标") { send(chosen) }
          .buttonStyle(.borderedProminent).disabled(chosen == nil)
      }.font(.system(size: 11.5))
    }
    .padding(14).frame(width: 320)
    .onAppear {
      if selectedId == nil {
        selectedId = [store.lastSendTargetId, store.activeEntityId].first(where: { id in list.contains(where: { $0.id == id }) }) ?? list.first?.id
      }
    }
  }

  private func send(_ target: StageEntity?) {
    guard let target else { return }
    store.deliverPayloadToEntity(entity: target, filePath: payload.filePath, image: payload.image, text: payload.text, note: note)
    onDone()
  }
}

struct SendToButton: View {
  @EnvironmentObject var store: MissionStore
  let payload: SendPayload
  @State private var open = false
  var body: some View {
    let palette = StagePalette(theme: store.theme)
    Button { open = true } label: {
      Label("发往…", systemImage: "paperplane.fill").stagePill(fg: palette.onAccent, bg: palette.accent, size: 10, weight: .semibold, hPad: 8, vPad: 3.5)
    }
    .buttonStyle(.plain)
    .popover(isPresented: $open, arrowEdge: .leading) {
      SendToTargetPanel(payload: payload, onDone: { open = false }).environmentObject(store)
    }
  }
}
