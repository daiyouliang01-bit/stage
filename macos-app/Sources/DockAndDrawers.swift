import Cocoa
import SwiftUI

enum DockCustomizeOps {
  static func toggleExpanded(items: inout [DockShortcutItem], id: String) { guard let i = items.firstIndex(where: { $0.id == id }) else { return }; items[i].expanded.toggle() }
  static func move(items: inout [DockShortcutItem], id: String, delta: Int) {
    guard let i = items.firstIndex(where: { $0.id == id }) else { return }
    let (target, overflow) = i.addingReportingOverflow(delta); guard !overflow, items.indices.contains(target), target != i else { return }
    items.insert(items.remove(at: i), at: target)
  }
  static func remove(items: inout [DockShortcutItem], id: String) { guard let i = items.firstIndex(where: { $0.id == id }) else { return }; items.remove(at: i) }
}
@MainActor private func drawerAgents(_ store: MissionStore) -> [StageEntity] { let ag = store.entities.filter { $0.kind == .agent }; return ag.isEmpty ? store.entities.filter(\.isRunning) : ag }

struct TaskDrawerView: View {
  @EnvironmentObject var store: MissionStore; var width: CGFloat = 340
  @State private var titleInput = ""; @State private var dirInput = AppPaths.projectRoot; @State private var selectedAssigneeId = ""; @State private var dispatchNow = true
  var body: some View {
    let p = StagePalette(theme: store.theme), agents = drawerAgents(store), selected = agents.first(where: { $0.id == selectedAssigneeId }) ?? agents.first
    DrawerShell(palette: p, width: width, cornerRadius: store.viewMode == .stage ? 0 : 22, title: "待办与任务派发", icon: "checklist", onClose: { store.todosOpen = false }) {
      VStack(alignment: .leading, spacing: 8) {
        TextField("输入待办目标…", text: $titleInput).textFieldStyle(.plain).font(.system(size: 12)).padding(8).background(p.inputBg, in: RoundedRectangle(cornerRadius: 10))
        TextField("工作目录路径", text: $dirInput).textFieldStyle(.plain).font(.system(size: 11, design: .monospaced)).padding(8).background(p.inputBg, in: RoundedRectangle(cornerRadius: 10))
        HStack {
          Picker("指派", selection: $selectedAssigneeId) { ForEach(agents) { Text($0.name).tag($0.id) } }.labelsHidden().frame(maxWidth: 140)
          Toggle("立即执行", isOn: $dispatchNow).font(.system(size: 11)); Spacer()
          StagePillButton(title: "+ 派发", active: true, palette: p) { if let a = selected { store.addTodo(title: titleInput, projectDir: dirInput, assignee: a, dispatchNow: dispatchNow); titleInput = "" } }.disabled(titleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }.padding(12); Divider().overlay(p.rimBorder)
      ScrollView { LazyVStack(spacing: 8) { ForEach(store.todos) { todo in
        let done = todo.status == "done"
        HStack(alignment: .top, spacing: 8) {
          Button { store.toggleTodo(todo.id) } label: { Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 15)).foregroundColor(done ? p.liveGreen : p.accent) }.buttonStyle(.plain)
          VStack(alignment: .leading, spacing: 3) {
            Text(todo.title).font(.system(size: 12, weight: .medium)).strikethrough(done).foregroundColor(done ? p.textMuted : p.textPrimary)
            HStack(spacing: 6) { Text(todo.assigneeName).font(.system(size: 10.5, weight: .medium)).foregroundColor(p.accent); Text("· \(todo.createdAt)").font(.system(size: 10)).foregroundColor(p.textMuted) }
            Text(todo.projectDir).font(.system(size: 9.5, design: .monospaced)).foregroundColor(p.textMuted).lineLimit(1)
          }; Spacer(); StageIconBtn(icon: "trash", help: "删除待办", palette: p, size: 20, fg: p.textMuted, fill: .clear) { store.deleteTodo(todo.id) }
        }.padding(10).background(p.inputBg, in: RoundedRectangle(cornerRadius: 12))
      } }.padding(12) }
    }.onAppear { if !agents.contains(where: { $0.id == selectedAssigneeId }), let f = agents.first { selectedAssigneeId = f.id } }
  }
}

struct CompanionDrawerView: View {
  @EnvironmentObject var store: MissionStore; var width: CGFloat = 340
  var body: some View {
    let p = StagePalette(theme: store.theme), wb = store.workbenches.first(where: { $0.id == store.activeWorkbenchId }) ?? store.workbenches.first
    let hosts = drawerAgents(store), host = hosts.first(where: { $0.id == store.companionHostId }) ?? hosts.first
    DrawerShell(palette: p, width: width, cornerRadius: store.viewMode == .stage ? 0 : 22, title: wb?.name ?? "伴生工作台", icon: "bookmark", onClose: { store.activeWorkbenchId = nil }) {
      HStack(spacing: 6) { ForEach(store.workbenches) { w in StagePillButton(title: w.name, active: w.id == wb?.id, palette: p) { store.activeWorkbenchId = w.id } } }.padding(.horizontal, 12).padding(.vertical, 9); Divider().overlay(p.rimBorder)
      HStack { Text("绑定宿主：").font(.system(size: 11)).foregroundColor(p.textSecondary); Picker("宿主", selection: store.binding(\.companionHostId, set: { store.bindCompanionHost($0) })) { ForEach(hosts) { Text($0.name).tag($0.id) } }.labelsHidden(); Spacer() }.padding(.horizontal, 12).padding(.vertical, 8); Divider().overlay(p.rimBorder)
      if let wb { ScrollView { VStack(alignment: .leading, spacing: 10) {
        Text(wb.subtitle).font(.system(size: 11)).foregroundColor(p.textMuted)
        ForEach(wb.items) { it in VStack(alignment: .leading, spacing: 6) {
          HStack { Text(it.title).font(.system(size: 12.5, weight: .semibold)).foregroundColor(p.textPrimary); Spacer(); Text(it.tag).stagePill(fg: p.accent, bg: p.accentSoft, size: 10, hPad: 6, vPad: 2) }
          Text(it.subtitle).font(.system(size: 11)).foregroundColor(p.textSecondary)
          HStack { Spacer(); StagePillButton(title: "仅手动派发到 \(host?.name ?? "宿主")", icon: "paperplane", active: true, palette: p) { if let t = host { store.sendMessage(to: t, text: it.payloadText) } } }
        }.padding(11).background(p.inputBg, in: RoundedRectangle(cornerRadius: 14)) }
      }.padding(12) } }
    }
  }
}
