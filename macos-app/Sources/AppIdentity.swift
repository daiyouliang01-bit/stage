import Foundation

/// 被特殊对待的应用 / Agent 的唯一身份表。
/// 新增特殊适配时在这里登记，不要在业务代码里再写字符串字面量。
///
/// 实体 ID 规则（见 `MissionStore.recomputeEntities`）：
/// - Agent：`agent-<agents.json 中的 id>`
/// - 普通桌面 App：`app-<bundleId 转小写、非字母数字替换为 ->`，例如 `app-com-apple-terminal`
/// - 同一 App 的第 2 个及以后的窗口：`<baseId>#win-<CGWindowID>`
/// 持久化设置（卡片坐标、连排组合、窗口备注）以实体 ID 为键，修改规则需要写迁移。
enum EntityID {
  static let antigravity = "agent-antigravity"
  static let claude = "agent-claude"
  static let omp = "agent-omp"
  static let wechat = "app-wechat"
  static let chrome = "app-chrome"

  /// 首次启动时的默认连排组合
  static let defaultRibbon = [antigravity, wechat, claude]
  /// 空间模式优先展示的卡片顺序
  static let spatialPriority = [antigravity, wechat, claude, omp, chrome]
}

enum BundleID {
  static let macStage = "local.macstage.desktop"
  static let wechat = "com.tencent.xinWeChat"
  static let claude = "com.anthropic.claudefordesktop"
  static let antigravity = "com.google.antigravity"
  static let chrome = "com.google.Chrome"
  static let flclash = "com.follow.clash"
  static let magpie = "com.yetone.magpie"
  /// 无 GUI 的命令行 Agent，用虚拟 bundle id 标识
  static let ompCLI = "local.cli.omp"
  static let codexCLI = "local.cli.codex"
}
