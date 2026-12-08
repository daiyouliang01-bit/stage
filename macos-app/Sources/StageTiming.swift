import Foundation

/// WindowServer / AX interaction timings (see docs/decisions/0003-raising-external-windows.md).
enum StageTiming {
  static let windowReappearAfterActivateMicros: useconds_t = 280_000
  static let openApplicationTimeoutMillis = 600
  static let raiseSettleMicros: useconds_t = 35_000

  static let monitorLoopNanos: UInt64 = 1_500_000_000
  static let idleSlowdownFactor: UInt64 = 3
  static let restorePerimeterOnLaunchSeconds: TimeInterval = 0.25
  static let toastNanos: UInt64 = 2_600_000_000
}
