import Foundation

enum AppPaths {
  /// Agent 默认工作目录、访达卡片快捷目录，以及首次启动时迁移旧数据（`data/`、`config/`）的来源。
  /// 可用环境变量 `MACSTAGE_PROJECT_ROOT` 覆盖。
  static let projectRoot: String = {
    if let env = ProcessInfo.processInfo.environment["MACSTAGE_PROJECT_ROOT"], !env.isEmpty {
      return env
    }
    return FileManager.default.homeDirectoryForCurrentUser.path
  }()

  /// 开放本地实时额度投放目录：任意工具将 `*.json` 写入该目录即可按已打开 App 自动展示额度与速度。
  /// 可用环境变量 `MACSTAGE_QUOTAS_DIR` 覆盖。
  static let customQuotasDir: String = {
    if let env = ProcessInfo.processInfo.environment["MACSTAGE_QUOTAS_DIR"], !env.isEmpty {
      return env
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/macstage/quotas.d").path
  }()
}
