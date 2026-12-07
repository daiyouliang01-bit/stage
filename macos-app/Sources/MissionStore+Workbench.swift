import Cocoa
import Foundation
import SwiftUI

// 底座快捷方式、右侧工作台/待办抽屉与访达采集。
// 存储属性仍定义在 MissionStore.swift。

extension MissionStore {
  func seedInitialWorkbenches() {
    workbenches = [
      CompanionWorkbench(
        id: "wb-novel",
        name: "长文工作台",
        subtitle: "示例快捷指令 · 人工触发",
        items: [
          CompanionItem(
            id: "nv-1",
            title: "章节草稿校对",
            subtitle: "保持人物设定与语境一致",
            tag: "示例",
            payloadText: "请对当前章节草稿进行病句与连贯性核对，保持原有角色设定不变。"
          ),
          CompanionItem(
            id: "nv-2",
            title: "大纲与伏笔台账同步",
            subtitle: "时间线核对",
            tag: "示例",
            payloadText: "检查当前大纲与时间线状态是否完整，列出待回收伏笔。"
          ),
        ]
      ),
      CompanionWorkbench(
        id: "wb-drama",
        name: "分镜工作台",
        subtitle: "竖屏分镜 · 示例流程",
        items: [
          CompanionItem(
            id: "dr-1",
            title: "特写镜头动态运镜词",
            subtitle: "补充镜头运动与声轨",
            tag: "示例",
            payloadText: "请将当前分镜转写为英文动态运镜提示词，并附带环境声轨描述。"
          ),
          CompanionItem(
            id: "dr-2",
            title: "跨镜连戏状态核查",
            subtitle: "轴线与服装一致性",
            tag: "示例",
            payloadText: "核查相邻两镜之间的人物站位、持物与服装连戏状态。"
          ),
        ]
      ),
      CompanionWorkbench(
        id: "wb-prompts",
        name: "提示词库",
        subtitle: "Veo 运镜 / GPT-Image-2 模板",
        items: [
          CompanionItem(
            id: "pr-1",
            title: "Veo 3.1 推近特写（含声轨）",
            subtitle: "50mm 物理光影",
            tag: "视频",
            payloadText: "Slow dolly-in on subject, 50mm lens, warm practical tungsten wall light rim on cheekbone, shallow depth of field. Audio: soft rain against window, quiet breath."
          ),
          CompanionItem(
            id: "pr-2",
            title: "GPT-Image-2 冷暖对冲首帧",
            subtitle: "9:16 竖屏参考",
            tag: "图像",
            payloadText: "Cinematic 9:16 vertical still, cool cyan rainlight contrasting warm amber desk lamp, realistic fabric weave, clean frame without text."
          ),
        ]
      ),
    ]
  }

  func seedDefaultShortcuts() {
    func isInstalled(bundleId: String, fallbackPath: String) -> Bool {
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) != nil
        || FileManager.default.fileExists(atPath: fallbackPath)
    }

    var items: [DockShortcutItem] = [
      DockShortcutItem(
        id: "sc-finder",
        type: .app,
        label: "访达",
        expanded: false,
        appPath: "/System/Library/CoreServices/Finder.app",
        bundleId: "com.apple.finder"
      )
    ]

    if isInstalled(bundleId: BundleID.chrome, fallbackPath: "/Applications/Google Chrome.app") {
      items.append(DockShortcutItem(
        id: "sc-chrome",
        type: .app,
        label: "Chrome",
        expanded: false,
        appPath: "/Applications/Google Chrome.app",
        bundleId: BundleID.chrome,
        entityId: EntityID.chrome
      ))
    }

    if isInstalled(bundleId: BundleID.magpie, fallbackPath: "/Applications/magpie.app") {
      items.append(DockShortcutItem(
        id: "sc-magpie",
        type: .magpie,
        label: "Magpie 路由·额度",
        expanded: true,
        appPath: "/Applications/magpie.app",
        bundleId: BundleID.magpie
      ))
    }

    if isInstalled(bundleId: BundleID.flclash, fallbackPath: "/Applications/FlClash.app") {
      items.append(DockShortcutItem(
        id: "sc-flclash",
        type: .flclash,
        label: "FlClash 节点",
        expanded: true,
        appPath: "/Applications/FlClash.app",
        bundleId: BundleID.flclash
      ))
    }

    items.append(contentsOf: [
      DockShortcutItem(
        id: "sc-pulse",
        type: .systemPulse,
        label: "算力·内存",
        expanded: true
      ),
      DockShortcutItem(
        id: "sc-downloads",
        type: .downloads,
        label: "下载",
        expanded: true,
        appPath: "/System/Library/CoreServices/Finder.app"
      ),
    ])

    shortcuts = items
  }

  func toggleWorkbench(_ id: String = "wb-novel") {
    activeWorkbenchId = (activeWorkbenchId == nil) ? id : nil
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
      let paths = await Task.detached(priority: .utility) {
        sysSvc.getFinderSelectionPaths()
      }.value
      finderSelectedPaths = paths
      for p in paths {
        _ = shelfService.addFileToShelf(path: p, pin: true)
      }
      if paths.isEmpty {
        showToast("当前访达未选中文件")
      } else {
        showToast("已采集 \(paths.count) 个访达选中项至中转篮")
      }
    }
  }
}
