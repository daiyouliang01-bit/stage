import Foundation

@main
enum SystemTestMain {
  @MainActor
  static func main() async {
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
    print("\nSystem PBT: \(PBT.passedProperties)/\(PBT.totalProperties) properties passed (\(PBT.totalCasesRun) randomized+adversarial checks), \(PBT.failures.count) failed")
    for f in PBT.failures {
      print("  FAIL \(f)")
    }
    exit(PBT.failures.isEmpty ? 0 : 1)
  }
}
