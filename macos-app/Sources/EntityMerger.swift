import Foundation

/// 把「已发现的 Agent」与「正在运行的桌面 App」合并成舞台实体列表。
///
/// 纯函数：不读写任何全局状态，输入相同则输出相同，便于单测（见 macos-app/Tests/EntityMergerTests.swift）。
/// 实体 ID 规则见 `EntityID` 的文档注释。
enum EntityMerger {
  struct Input {
    var agents: [DiscoveredAgent]
    var runningApps: [RunningApp]
    var messages: [StoredMessage]
    var runningAgentIds: Set<String>
    var windowAliases: [String: String]
    /// 上一轮记录的「最后活跃时间」，用于聚焦左栏排序
    var lastActiveAtById: [String: Double]
    var projectRoot: String
    var now: Double
  }

  struct Output {
    var entities: [StageEntity]
    var lastActiveAtById: [String: Double]
  }

  static func merge(_ input: Input) -> Output {
    var result: [StageEntity] = []
    var seenBundleIds = Set<String>()
    var seenIds = Set<String>()
    var lastActive = input.lastActiveAtById
    let nowSec = input.now

    let runningByBundle = Dictionary(
      input.runningApps.map { ($0.bundleId, $0) },
      uniquingKeysWith: { a, _ in a }
    )

    // 1) Agent：优先于普通 App，同一 bundle 只出现一次
    for agent in input.agents {
      if agent.bundleId == BundleID.macStage { continue }
      if seenIds.contains(agent.id) || seenBundleIds.contains(agent.bundleId) { continue }
      seenIds.insert(agent.id)
      seenBundleIds.insert(agent.bundleId)

      let runningMatch = runningByBundle[agent.bundleId]
      let entityMsgs = input.messages.filter { $0.entityId == agent.id }
      let isStream = input.runningAgentIds.contains(agent.id) || entityMsgs.contains(where: { $0.status == "streaming" })
      let lastMsg = entityMsgs.last?.text.trimmingCharacters(in: .whitespacesAndNewlines)

      let summaryText: String
      if let lastMsg, !lastMsg.isEmpty {
        summaryText = String(lastMsg.prefix(46))
      } else if let title = runningMatch?.windowTitle, !title.isEmpty {
        summaryText = title
      } else {
        summaryText = "\(agent.modeLabel) · 待命中"
      }

      let isAct = runningMatch?.isActive ?? false
      if isAct { lastActive[agent.id] = nowSec }
      let appWindows = runningMatch?.windows ?? []

      if appWindows.count >= 2 {
        // 编号按窗口 ID 升序分配（最早打开的主窗口拿基础 ID），而不是按前后顺序：
        // 否则切换窗口或弹出看图窗时 ID 会互换，连排/聚焦选中的对象就会跳到别的窗口。前台状态仍跟随最前面的窗口。
        let frontWinId = appWindows.first?.windowId
        for (idx, w) in appWindows.sorted(by: { $0.windowId < $1.windowId }).enumerated() {
          let isFront = (w.windowId == frontWinId)
          let winEntityId = idx == 0 ? agent.id : "\(agent.id)#win-\(w.windowId)"
          if isAct && isFront { lastActive[winEntityId] = nowSec }
          let badge = windowBadge(title: w.title, fallbackIndex: idx, alias: input.windowAliases[winEntityId], totalWindows: appWindows.count)
          seenIds.insert(winEntityId)
          result.append(
            StageEntity(
              id: winEntityId,
              baseId: agent.id,
              pid: runningMatch?.pid ?? 0,
              name: agent.name,
              kind: .agent,
              bundleId: agent.bundleId,
              appPath: runningMatch?.appPath ?? agent.appPath,
              cliCommand: agent.cliCommand,
              cwd: agent.cwd ?? input.projectRoot,
              modeLabel: agent.modeLabel,
              windowId: w.windowId,
              windowTitle: w.title.isEmpty ? agent.modeLabel : w.title,
              windowBounds: w.bounds,
              windowBadge: badge,
              windowCount: appWindows.count,
              isActive: isAct && isFront,
              lastActiveAt: lastActive[winEntityId] ?? 0,
              isRunning: true,
              isStreaming: isStream && isFront,
              unreadCount: 0,
              summary: w.title.isEmpty ? summaryText : String(w.title.prefix(46)),
              activeSubId: ""
            )
          )
        }
      } else {
        result.append(
          StageEntity(
            id: agent.id,
            baseId: agent.id,
            pid: runningMatch?.pid ?? 0,
            name: agent.name,
            kind: .agent,
            bundleId: agent.bundleId,
            appPath: runningMatch?.appPath ?? agent.appPath,
            cliCommand: agent.cliCommand,
            cwd: agent.cwd ?? input.projectRoot,
            modeLabel: agent.modeLabel,
            windowId: appWindows.first?.windowId ?? runningMatch?.primaryWindowId,
            windowTitle: appWindows.first?.title ?? runningMatch?.windowTitle ?? agent.modeLabel,
            windowBounds: appWindows.first?.bounds ?? runningMatch?.bounds,
            windowBadge: input.windowAliases[agent.id],
            windowCount: runningMatch?.windowCount ?? 0,
            isActive: isAct,
            lastActiveAt: lastActive[agent.id] ?? 0,
            isRunning: agent.running || runningMatch != nil || isStream,
            isStreaming: isStream,
            unreadCount: 0,
            summary: summaryText,
            activeSubId: ""
          )
        )
      }
    }

    // 2) 其余运行中的桌面 App
    for app in input.runningApps {
      if app.bundleId == BundleID.macStage { continue }
      if seenBundleIds.contains(app.bundleId) { continue }
      seenBundleIds.insert(app.bundleId)

      let baseEntityId = entityId(forAppBundleId: app.bundleId, name: app.name)
      let appWindows = app.windows ?? []
      if appWindows.count >= 2 {
        let frontWinId = appWindows.first?.windowId
        for (idx, w) in appWindows.sorted(by: { $0.windowId < $1.windowId }).enumerated() {
          let isFront = (w.windowId == frontWinId)
          let winEntityId = idx == 0 ? baseEntityId : "\(baseEntityId)#win-\(w.windowId)"
          if seenIds.contains(winEntityId) { continue }
          seenIds.insert(winEntityId)
          if app.isActive && isFront { lastActive[winEntityId] = nowSec }
          let badge = windowBadge(title: w.title, fallbackIndex: idx, alias: input.windowAliases[winEntityId], totalWindows: appWindows.count)
          let titleTxt = w.title.isEmpty ? app.name : w.title

          result.append(
            StageEntity(
              id: winEntityId,
              baseId: baseEntityId,
              pid: app.pid,
              name: app.name,
              kind: .desktopApp,
              bundleId: app.bundleId,
              appPath: app.appPath,
              cliCommand: nil,
              cwd: nil,
              modeLabel: badge ?? "多窗口",
              windowId: w.windowId,
              windowTitle: titleTxt,
              windowBounds: w.bounds,
              windowBadge: badge,
              windowCount: appWindows.count,
              isActive: app.isActive && isFront,
              lastActiveAt: lastActive[winEntityId] ?? 0,
              isRunning: true,
              isStreaming: false,
              unreadCount: 0,
              summary: String(titleTxt.prefix(46)),
              activeSubId: ""
            )
          )
        }
      } else {
        if seenIds.contains(baseEntityId) { continue }
        seenIds.insert(baseEntityId)
        if app.isActive { lastActive[baseEntityId] = nowSec }

        let entityMsgs = input.messages.filter { $0.entityId == baseEntityId }
        let lastMsg = entityMsgs.last?.text
        let summaryText = !app.windowTitle.isEmpty ? app.windowTitle : (lastMsg ?? "\(app.windowCount) 个活动窗口")

        result.append(
          StageEntity(
            id: baseEntityId,
            baseId: baseEntityId,
            pid: app.pid,
            name: app.name,
            kind: .desktopApp,
            bundleId: app.bundleId,
            appPath: app.appPath,
            cliCommand: nil,
            cwd: nil,
            modeLabel: "桌面应用",
            windowId: appWindows.first?.windowId ?? app.primaryWindowId,
            windowTitle: appWindows.first?.title ?? (app.windowTitle.isEmpty ? app.name : app.windowTitle),
            windowBounds: appWindows.first?.bounds ?? app.bounds,
            windowBadge: input.windowAliases[baseEntityId],
            windowCount: app.windowCount,
            isActive: app.isActive,
            lastActiveAt: lastActive[baseEntityId] ?? 0,
            isRunning: true,
            isStreaming: false,
            unreadCount: 0,
            summary: String(summaryText.prefix(46)),
            activeSubId: ""
          )
        )
      }
    }

    return Output(entities: result, lastActiveAtById: lastActive)
  }

  /// 普通桌面 App 的实体 ID：微信、Chrome 用固定 ID，其余按 bundleId 生成 slug。
  static func entityId(forAppBundleId bundleId: String, name: String) -> String {
    if bundleId == BundleID.wechat || name.contains("微信") { return EntityID.wechat }
    if bundleId == BundleID.chrome { return EntityID.chrome }
    let slug = bundleId.replacingOccurrences(of: "[^a-zA-Z0-9]+", with: "-", options: .regularExpression).lowercased()
    return "app-\(slug)"
  }

  /// 多窗口时用于区分窗口的短标签：用户备注优先，其次取标题中最有辨识度的一段。
  static func windowBadge(title: String, fallbackIndex: Int, alias: String?, totalWindows: Int) -> String? {
    if let custom = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
      return custom
    }
    let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
    if clean.isEmpty {
      return totalWindows > 1 ? "窗 \(fallbackIndex + 1)" : nil
    }
    if clean.contains(" - ") {
      let parts = clean.components(separatedBy: " - ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
      if parts.count >= 2, let last = parts.last, last != "Google Chrome", last.count <= 14 {
        return last
      }
      if let first = parts.first {
        return String(first.prefix(10))
      }
    }
    return String(clean.prefix(9))
  }
}
