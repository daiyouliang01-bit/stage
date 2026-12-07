import Foundation

/// 与 WindowServer / 外部 App 交互时使用的等待时间。数值均来自 macOS 26.5 真机调试，修改前先跑 scripts/verify_stage.py。
/// 背景见 docs/decisions/0003-raising-external-windows.md。
enum StageTiming {
  // MARK: 真窗平铺（WindowTilingEngine，在 axTilerQueue 上同步等待）

  /// App 在运行但拿不到 AX 窗口时（常见于窗口已关闭、仅剩 Dock 图标），激活后等待窗口重新出现再重试。
  static let windowReappearAfterActivateMicros: useconds_t = 280_000
  /// `NSWorkspace.openApplication` 回调的最长等待；超时后回退到 `NSRunningApplication.activate()`。
  static let openApplicationTimeoutMillis = 600
  /// 激活 + AXRaise 后留给 WindowServer 完成重排的时间，之后才处理下一个槽位。
  static let raiseSettleMicros: useconds_t = 35_000

  // MARK: MissionStore 循环

  /// 运行中 App / Agent 列表与小组件的轮询间隔。
  static let monitorLoopNanos: UInt64 = 1_500_000_000
  /// MacStage 不在前台且没有环绕舞台时（用户看不到动态面板），各轮询循环放慢的倍数。
  static let idleSlowdownFactor: UInt64 = 3
  /// 启动时若上次停在聚焦/连排，等主窗口建好后再进入环绕舞台。
  static let restorePerimeterOnLaunchSeconds: TimeInterval = 0.25
  /// Toast 提示停留时长。
  static let toastNanos: UInt64 = 2_600_000_000
}
