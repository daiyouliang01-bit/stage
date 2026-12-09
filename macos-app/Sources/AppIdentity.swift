import Foundation

enum EntityID {
  static let antigravity = "agent-antigravity"
  static let claude = "agent-claude"
  static let omp = "agent-omp"
  static let wechat = "app-wechat"
  static let chrome = "app-chrome"

  static let defaultRibbon: [String] = []
  static let spatialPriority: [String] = []
}

enum BundleID {
  static let macStage = "local.macstage.desktop"
  static let finder = "com.apple.finder"
  static let terminal = "com.apple.Terminal"
  static let wechat = "com.tencent.xinWeChat"
  static let claude = "com.anthropic.claudefordesktop"
  static let antigravity = "com.google.antigravity"
  static let chrome = "com.google.Chrome"
  static let flclash = "com.follow.clash"
  static let magpie = "com.yetone.magpie"
  static let ompCLI = "local.cli.omp"
  static let codexCLI = "local.cli.codex"
}
