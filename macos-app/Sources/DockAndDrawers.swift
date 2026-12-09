import Cocoa
import SwiftUI

// MARK: - BUG-047: Pure ID-Based List Operations (Zero Index-Capture OOB)

enum DockCustomizeOps {
  static func toggleExpanded(items: inout [DockShortcutItem], id: String) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    items[idx].expanded.toggle()
  }

  static func move(items: inout [DockShortcutItem], id: String, delta: Int) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    let (target, overflow) = idx.addingReportingOverflow(delta)
    guard !overflow, items.indices.contains(target), target != idx else { return }
    items.insert(items.remove(at: idx), at: target)
  }

  static func remove(items: inout [DockShortcutItem], id: String) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    items.remove(at: idx)
  }
}

struct WidgetChip: ViewModifier {
  let palette: StagePalette; var tint: Color; var height: CGFloat = 40
  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    content.padding(.horizontal, 9).frame(height: height)
      .background(LinearGradient(colors: [tint.opacity(palette.isDark ? 0.16 : 0.12), .clear], startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
      .background(palette.inputBg, in: shape)
      .overlay(shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(palette.isDark ? 0.14 : 0.7), palette.rimBorder], startPoint: .top, endPoint: .bottom), lineWidth: 1))
      .contentShape(shape)
  }
}

// MARK: - Right Side Drawers (Flush Edge-to-Edge in Stage Mode, Rounded in Spatial Mode)

struct TaskDrawerView: View {
  @EnvironmentObject var store: MissionStore
  var width: CGFloat = 340
  @State private var titleInput = ""; @State private var dirInput = AppPaths.projectRoot
  @State private var selectedAssigneeId = ""; @State private var dispatchNow = true

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let agentList = store.entities.filter { $0.kind == .agent }
    let agents = agentList.isEmpty ? store.entities.filter(\.isRunning) : agentList
    let selected = agents.first(where: { $0.id == selectedAssigneeId }) ?? agents.first
    DrawerShell(palette: palette, width: width, cornerRadius: store.viewMode == .stage ? 0 : 24, title: "待办与任务派发", icon: "checklist", onClose: { store.todosOpen = false }) {
      VStack(alignment: .leading, spacing: 8) {
        TextField("输入待办目标…", text: $titleInput).textFieldStyle(.plain).font(.system(size: 12)).padding(8).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
        TextField("工作目录路径", text: $dirInput).textFieldStyle(.plain).font(.system(size: 11, design: .monospaced)).padding(8).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
        HStack {
          Picker("指派", selection: $selectedAssigneeId) { ForEach(agents) { Text($0.name).tag($0.id) } }.labelsHidden().frame(maxWidth: 140)
          Toggle("立即执行", isOn: $dispatchNow).font(.system(size: 11)); Spacer()
          Button("+ 派发") {
            guard let a = selected else { return }
            store.addTodo(title: titleInput, projectDir: dirInput, assignee: a, dispatchNow: dispatchNow); titleInput = ""
          }.stagePill(fg: palette.onAccent, bg: palette.accent, size: 11.5, weight: .semibold, hPad: 12, vPad: 6).buttonStyle(.plain)
            .disabled(titleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }.padding(12)
      Divider().overlay(palette.rimBorder)
      ScrollView {
        LazyVStack(spacing: 8) {
          ForEach(store.todos) { todo in
            let done = todo.status == "done"
            HStack(alignment: .top, spacing: 8) {
              Button { store.toggleTodo(todo.id) } label: { Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 15)).foregroundColor(done ? palette.liveGreen : palette.accent) }.buttonStyle(.plain)
              VStack(alignment: .leading, spacing: 3) {
                Text(todo.title).font(.system(size: 12, weight: .medium)).strikethrough(done).foregroundColor(done ? palette.textMuted : palette.textPrimary)
                HStack(spacing: 6) {
                  Text(todo.assigneeName).font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.accent)
                  Text("·"); Text(todo.createdAt).font(.system(size: 10)).foregroundColor(palette.textMuted)
                }
                Text(todo.projectDir).font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted).lineLimit(1)
              }
              Spacer()
              Button { store.deleteTodo(todo.id) } label: { Image(systemName: "trash").font(.system(size: 10.5)).foregroundColor(palette.textMuted) }.buttonStyle(.plain)
            }.padding(10).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12))
          }
        }.padding(12)
      }
    }.onAppear { if !agents.contains(where: { $0.id == selectedAssigneeId }), let first = agents.first { selectedAssigneeId = first.id } }
  }
}

struct CompanionDrawerView: View {
  @EnvironmentObject var store: MissionStore
  var width: CGFloat = 340
  var body: some View {
    let palette = StagePalette(theme: store.theme), activeWb = store.workbenches.first(where: { $0.id == store.activeWorkbenchId }) ?? store.workbenches.first
    let agentHosts = store.entities.filter { $0.kind == .agent }
    let hosts = agentHosts.isEmpty ? store.entities.filter(\.isRunning) : agentHosts
    let host = hosts.first(where: { $0.id == store.companionHostId }) ?? hosts.first
    DrawerShell(palette: palette, width: width, cornerRadius: store.viewMode == .stage ? 0 : 24, title: activeWb?.name ?? "伴生工作台", icon: "bookmark", onClose: { store.activeWorkbenchId = nil }) {
      HStack(spacing: 6) {
        ForEach(store.workbenches) { wb in
          let sel = wb.id == activeWb?.id
          Button(wb.name) { store.activeWorkbenchId = wb.id }.buttonStyle(.plain)
            .stagePill(fg: sel ? palette.onAccent : palette.textSecondary, bg: sel ? palette.accent : palette.inputBg, size: 11, weight: sel ? .semibold : .regular, hPad: 9, vPad: 5)
        }
      }.padding(.horizontal, 12).padding(.vertical, 9)
      Divider().overlay(palette.rimBorder)
      HStack {
        Text("绑定宿主：").font(.system(size: 11)).foregroundColor(palette.textSecondary)
        Picker("宿主", selection: Binding(get: { store.companionHostId }, set: { store.bindCompanionHost($0) })) { ForEach(hosts) { Text($0.name).tag($0.id) } }.labelsHidden()
        Spacer()
      }.padding(.horizontal, 12).padding(.vertical, 8)
      Divider().overlay(palette.rimBorder)
      if let wb = activeWb {
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            Text(wb.subtitle).font(.system(size: 11)).foregroundColor(palette.textMuted)
            ForEach(wb.items) { item in
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(item.title).font(.system(size: 12.5, weight: .semibold)).foregroundColor(palette.textPrimary); Spacer()
                  Text(item.tag).stagePill(fg: palette.accent, bg: palette.accentSoft, size: 10, hPad: 6, vPad: 2)
                }
                Text(item.subtitle).font(.system(size: 11)).foregroundColor(palette.textSecondary)
                HStack {
                  Spacer()
                  Button { if let t = host { store.sendMessage(to: t, text: item.payloadText) } } label: {
                    Label("仅手动派发到 \(host?.name ?? "宿主")", systemImage: "paperplane").stagePill(fg: palette.onAccent, bg: palette.accent, size: 11, hPad: 10, vPad: 5)
                  }.buttonStyle(.plain)
                }
              }.padding(11).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 14))
            }
          }.padding(12)
        }
      }
    }
  }
}
