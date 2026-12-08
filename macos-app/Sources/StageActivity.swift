import Foundation

@MainActor
enum StageActivity {
  static var isIdle = false

  static func sleepNanos(_ base: UInt64) -> UInt64 {
    isIdle ? base * StageTiming.idleSlowdownFactor : base
  }
}
