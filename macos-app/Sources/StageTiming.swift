import Foundation

/// WindowServer / AX interaction timings (see docs/decisions/0003-raising-external-windows.md).
enum StageTiming {
  static let windowReappearAfterActivateMicros: useconds_t = 280_000
  static let openApplicationTimeoutMillis = 600
  static let raiseSettleMicros: useconds_t = 35_000
  static let activeRaiseSettleMicros: useconds_t = 12_000
  static let activeRaisePollStepMicros: useconds_t = 3_000
  static let unhideSettleMaxMicros: useconds_t = 80_000
  static let unminimizeSettleMaxMicros: useconds_t = 120_000

  static let monitorLoopNanos: UInt64 = 1_500_000_000
  static let idleSlowdownFactor: UInt64 = 3
  static let restorePerimeterOnLaunchSeconds: TimeInterval = 0.25
  static let toastNanos: UInt64 = 2_600_000_000

  static let programmaticSwitchGraceSeconds: TimeInterval = 0.85
  static let externalAdoptionCooldownSeconds: TimeInterval = 0.25
  static let coldLaunchRetryDelaySeconds: TimeInterval = 0.25
  static let coldLaunchRetryDelaysSeconds: [TimeInterval] = [0.0, 0.15, 0.25, 0.40, 0.60, 0.85, 1.15, 1.40]
  static let externalLaunchCheckDelaysSeconds: [TimeInterval] = [0.15, 0.60, 1.50, 3.00]
  static let windowReplacementDebounceSeconds: TimeInterval = 0.80
  static let outOfSlotSelfHealCooldownSeconds: TimeInterval = 2.50
  static let neighborPrewarmDelaySeconds: TimeInterval = 0.12
  static let focusUsageSaveDebounceSeconds: TimeInterval = 1.5
  static let capabilityStoreSaveDebounceSeconds: TimeInterval = 0.6
  static let backdropRecheckDelaySeconds: TimeInterval = 0.35
  static let backdropDirtyRecheckDelays: [TimeInterval] = [0.28, 0.75]
}
