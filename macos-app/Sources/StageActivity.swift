import Foundation

/// 舞台是否“闲置”（MacStage 不在前台且没有进入聚焦/连排）的单一来源。
/// 由 MissionStore 监控循环每轮写入，其它轮询服务只读，用来决定是否降频。
@MainActor
enum StageActivity {
  static var isIdle = false

  /// 闲置时把轮询间隔放大 `StageTiming.idleSlowdownFactor` 倍。
  static func sleepNanos(_ base: UInt64) -> UInt64 {
    isIdle ? base * StageTiming.idleSlowdownFactor : base
  }
}
