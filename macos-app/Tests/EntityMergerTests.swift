import Foundation

enum EntityMergerTests {
  static func app(_ name: String, _ bid: String, pid: Int = 100, active: Bool = false, windows: [(Int, String)] = [(1, "Main")]) -> RunningApp {
    let wins = windows.map { AppWindowInfo(windowId: $0.0, title: $0.1, bounds: WindowBounds(x: 0, y: 0, width: 800, height: 600)) }
    return RunningApp(pid: pid, name: name, bundleId: bid, appPath: "/Applications/\(name).app", isActive: active,
                         windowCount: wins.count, primaryWindowId: wins.first?.windowId, windowTitle: wins.first?.title ?? "",
                         bounds: wins.first?.bounds, windows: wins)
  }

  static func agent(_ id: String, _ name: String, _ bid: String, running: Bool = false) -> DiscoveredAgent {
    DiscoveredAgent(id: id, name: name, bundleId: bid, appPath: nil, modeLabel: "Agent", cwd: nil, cliCommand: nil, source: "test", running: running)
  }

  static func input(agents: [DiscoveredAgent] = [], apps: [RunningApp] = [], aliases: [String: String] = [:]) -> EntityMerger.Input {
    .init(agents: agents, runningApps: apps, messages: [], runningAgentIds: [], windowAliases: aliases,
          lastActiveAtById: [:], projectRoot: "/tmp/root", now: 1000)
  }

  static func run() {
    test("普通 App 按 bundleId 生成 slug ID") {
      let out = EntityMerger.merge(input(apps: [app("终端", "com.apple.Terminal")]))
      check(out.entities.map(\.id) == ["app-com-apple-terminal"], "got \(out.entities.map(\.id))")
    }

    test("微信与 Chrome 使用固定 ID，且未读数为 0") {
      let out = EntityMerger.merge(input(apps: [app("微信", BundleID.wechat), app("Google Chrome", BundleID.chrome, pid: 101)]))
      check(out.entities.map(\.id) == [EntityID.wechat, EntityID.chrome], "got \(out.entities.map(\.id))")
      check(out.entities.allSatisfy { $0.unreadCount == 0 }, "不应再有假未读数")
    }

    test("MacStage 自身被排除") {
      let out = EntityMerger.merge(input(apps: [app("MacStage", BundleID.macStage)]))
      check(out.entities.isEmpty, "got \(out.entities.map(\.id))")
    }

    test("Agent 优先：同 bundle 的运行中 App 不重复出现，并继承 pid/窗口") {
      let out = EntityMerger.merge(input(
        agents: [agent(EntityID.claude, "Claude", BundleID.claude)],
        apps: [app("Claude", BundleID.claude, pid: 4438)]
      ))
      check(out.entities.count == 1, "count \(out.entities.count)")
      check(out.entities.first?.id == EntityID.claude && out.entities.first?.pid == 4438, "\(String(describing: out.entities.first))")
      check(out.entities.first?.kind == .agent, "kind")
      check(out.entities.first?.cwd == "/tmp/root", "cwd 应回退到 projectRoot")
    }

    test("多窗口：第 2 个起用 #win-<id> 后缀，共享 baseId") {
      let out = EntityMerger.merge(input(apps: [app("终端", "com.apple.Terminal", windows: [(10, "zsh"), (11, "vim")])]))
      check(out.entities.map(\.id) == ["app-com-apple-terminal", "app-com-apple-terminal#win-11"], "got \(out.entities.map(\.id))")
      check(Set(out.entities.map(\.baseId)) == ["app-com-apple-terminal"], "baseId")
      check(out.entities.allSatisfy { $0.windowCount == 2 }, "windowCount")
    }

    test("多窗口：弹出的新窗口在最前面时，基础 ID 仍属于主窗口") {
      // 微信看图窗（id 20）弹在最前，主窗口（id 10）在后
      let out = EntityMerger.merge(input(apps: [app("终端", "com.apple.Terminal", active: true, windows: [(20, "看图"), (10, "主窗口")])]))
      let base = out.entities.first { $0.id == "app-com-apple-terminal" }
      let pop = out.entities.first { $0.id == "app-com-apple-terminal#win-20" }
      check(base?.windowId == 10, "基础 ID 指向主窗口，实际 \(String(describing: base?.windowId))")
      check(pop?.isActive == true && base?.isActive == false, "前台状态跟随最前面的窗口")
    }

    test("当前激活的 App 更新 lastActiveAt") {
      let out = EntityMerger.merge(input(apps: [app("终端", "com.apple.Terminal", active: true)]))
      check(out.lastActiveAtById["app-com-apple-terminal"] == 1000, "\(out.lastActiveAtById)")
      check(out.entities.first?.lastActiveAt == 1000, "entity lastActiveAt")
    }

    test("窗口标签：备注优先、取标题末段、空标题编号") {
      check(EntityMerger.windowBadge(title: "x", fallbackIndex: 0, alias: "工作号", totalWindows: 2) == "工作号", "alias")
      check(EntityMerger.windowBadge(title: "README.md - mac-stage", fallbackIndex: 0, alias: nil, totalWindows: 2) == "mac-stage", "tail")
      check(EntityMerger.windowBadge(title: "Inbox - Google Chrome", fallbackIndex: 0, alias: nil, totalWindows: 2) == "Inbox", "chrome suffix")
      check(EntityMerger.windowBadge(title: "  ", fallbackIndex: 1, alias: nil, totalWindows: 2) == "窗 2", "empty multi")
      check(EntityMerger.windowBadge(title: "", fallbackIndex: 0, alias: nil, totalWindows: 1) == nil, "empty single")
    }
  }
}
