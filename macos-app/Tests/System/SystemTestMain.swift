import Foundation

@main
enum SystemTestMain {
  @MainActor
  static func main() async {
    if CommandLine.arguments.contains("--window-fixture") { NativeWindowChecks.fixture(); return }
    if CommandLine.arguments.contains("--native-windows") { finish(await NativeWindowChecks.run()); return }
    let ok = await run()
    finish(ok)
  }

  static func finish(_ ok: Bool) {
    try? FileManager.default.removeItem(at: StageTestPaths.root)
    exit(ok ? 0 : 1)
  }

  @MainActor static func run() async -> Bool {
    PBT.resetStats()
    await SystemPropertyTests.run()
    print("")
    await SystemStrangerAppTests.run()
    print("")
    await SystemRound4PropertyTests.run()
    print("")
    await SystemRound5PropertyTests.run()
    print("")
    await SystemRound6PropertyTests.run()
    print("")
    await SystemRound7CentennialTests.run()
    ReturnProperties.run()
    StageOwnershipProperties.run()
    GestureProperties.run()
    RailDragProperties.run()
    QuotaSnapshotProperties.run()
    DeliveryProperties.run()
    RecoveryProperties.run()
    FitLiveProperties.run()
    DragLiveProperties.run()
    print("\nSystem PBT: \(PBT.passedProperties)/\(PBT.totalProperties) properties passed (\(PBT.totalCasesRun) randomized+adversarial checks), \(PBT.failures.count) failed")
    for f in PBT.failures {
      print("  FAIL \(f)")
    }
    return PBT.failures.isEmpty
  }
}
