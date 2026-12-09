import Cocoa
import Foundation
import SwiftUI

// 底座快捷方式、右侧工作台/待办抽屉与访达采集。
extension MissionStore {
  nonisolated static func universalInitialWorkbenches() -> [CompanionWorkbench] {
    [
      CompanionWorkbench(id: "wb-code", name: "开发工作台", subtitle: "通用工程快捷指令 · 手动触发", items: [
        CompanionItem(id: "cd-1", title: "代码审查与边界检查", subtitle: "定位潜在缺陷、空值与并发隐患", tag: "审查", payloadText: "请审查当前改动，重点检查边界条件、错误处理、并发安全与性能回归，并给出最小可行修复建议。"),
        CompanionItem(id: "cd-2", title: "补齐回归测试", subtitle: "围绕核心不变量编写自动化测试", tag: "测试", payloadText: "请为当前模块的关键路径与边界输入编写可重复执行的单元测试或属性测试。"),
      ]),
      CompanionWorkbench(id: "wb-writing", name: "写作与文档", subtitle: "通用文案与总结 · 手动触发", items: [
        CompanionItem(id: "wr-1", title: "精炼润色", subtitle: "保留原意，提升结构清晰度", tag: "润色", payloadText: "请在不改变核心含义与事实的前提下，精炼以下内容的表达结构并消除冗余。"),
        CompanionItem(id: "wr-2", title: "提炼行动清单", subtitle: "提炼结论、风险与下一步", tag: "摘要", payloadText: "请将当前上下文整理为简洁要点：核心结论、待确认风险与按优先级排列的下一步行动。"),
      ]),
      CompanionWorkbench(id: "wb-research", name: "调研与拆解", subtitle: "通用方案比选 · 手动触发", items: [
        CompanionItem(id: "rs-1", title: "多方案权衡矩阵", subtitle: "对比复杂度、成本与可维护性", tag: "分析", payloadText: "请针对当前问题列出 2–3 个可行方案，从实现复杂度、运行开销与长期维护成本做结构化对比。"),
        CompanionItem(id: "rs-2", title: "分步拆解执行计划", subtitle: "拆分为可独立验证的小步骤", tag: "规划", payloadText: "请将当前目标拆解为顺序清晰、每步均有明确验收标准的执行计划。"),
      ]),
    ]
  }

  nonisolated static func universalDefaultShortcuts(
    installedLookup: (String, String) -> String?
  ) -> [DockShortcutItem] {
    var items: [DockShortcutItem] = [
      DockShortcutItem(id: "sc-finder", type: .app, label: "访达", expanded: false, appPath: "/System/Library/CoreServices/Finder.app", bundleId: BundleID.finder),
    ]
    let optionalSpecs: [(id: String, type: DockShortcutItem.ItemType, label: String, expanded: Bool, bid: String, eid: String?)] = [
      ("sc-chrome", .app, "Chrome", false, BundleID.chrome, EntityID.chrome),
      ("sc-magpie", .magpie, "Magpie 路由·额度", true, BundleID.magpie, nil),
      ("sc-flclash", .flclash, "FlClash 节点", true, BundleID.flclash, nil),
    ]
    for s in optionalSpecs {
      if let path = installedLookup(s.bid, "") {
        items.append(DockShortcutItem(id: s.id, type: s.type, label: s.label, expanded: s.expanded, appPath: path, bundleId: s.bid, entityId: s.eid))
      }
    }
    items.append(contentsOf: [
      DockShortcutItem(id: "sc-pulse", type: .systemPulse, label: "算力·内存", expanded: true),
      DockShortcutItem(id: "sc-downloads", type: .downloads, label: "下载", expanded: true, appPath: "/System/Library/CoreServices/Finder.app"),
    ])
    return items
  }

  func seedInitialWorkbenches() { workbenches = Self.universalInitialWorkbenches() }

  func seedDefaultShortcuts(includeInstalledOptional: Bool = false) {
    if includeInstalledOptional {
      shortcuts = Self.universalDefaultShortcuts { bid, _ in AppBundleLocator.appPath(bundleId: bid) }
    } else {
      shortcuts = Self.universalDefaultShortcuts { _, _ in nil }
    }
  }

  func toggleWorkbench(_ id: String? = nil) {
    let targetId = id ?? workbenches.first?.id ?? "wb-code"
    activeWorkbenchId = (activeWorkbenchId == nil) ? targetId : nil
    if activeWorkbenchId != nil { todosOpen = false }
  }

  func toggleTodosDrawer() {
    todosOpen.toggle()
    if todosOpen { activeWorkbenchId = nil }
  }

  func saveShortcuts(_ next: [DockShortcutItem]) {
    shortcuts = next
    storage.saveSetting(key: "dock_shortcuts", value: next)
    syncCaptureTargets()
    showToast("已保存底座快捷布局")
  }

  func bindCompanionHost(_ entityId: String) {
    companionHostId = entityId
    storage.saveSetting(key: "companion_host_id", value: entityId)
  }

  func fetchFinderSelectionToShelf() {
    let sysSvc = systemService
    Task {
      let paths = await Task.detached(priority: .utility) { sysSvc.getFinderSelectionPaths() }.value
      finderSelectedPaths = paths
      for p in paths { _ = shelfService.addFileToShelf(path: p, pin: true) }
      showToast(paths.isEmpty ? "当前访达未选中文件" : "已采集 \(paths.count) 个访达选中项至中转篮")
    }
  }
}
