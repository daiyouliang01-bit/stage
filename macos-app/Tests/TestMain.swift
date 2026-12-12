import Foundation

// 极简测试框架：无 XCTest 依赖，由 scripts/test.sh 用 swiftc 直接编译运行。
var failures: [String] = []
var passed = 0

func check(_ cond: @autoclosure () -> Bool, _ msg: String, file: String = #fileID, line: Int = #line) {
  if cond() { passed += 1 } else { failures.append("\(file):\(line) \(msg)") }
}

func test(_ name: String, _ body: () -> Void) {
  let before = failures.count
  body()
  print(failures.count == before ? "  ✓ \(name)" : "  ✗ \(name)")
}

@main
enum TestMain {
  static func main() {
    print("EntityMerger")
    EntityMergerTests.run()
    print("StageLayout")
    StageLayoutTests.run()
    print("AppProfile")
    AppProfileTests.run()
    print("AppQuota")
    AppQuotaTests.run()
    print("FocusRailOrder")
    FocusRailOrderTests.run()
    print("AgentActivityFeed")
    AgentActivityFeedTests.run()
    print("RibbonStrip")
    RibbonStripTests.run()
    print("FileTailReader")
    FileTailReaderTests.run()
    print("TranscriptIncremental")
    TranscriptIncrementalTests.run()
    print("SystemDockReader")
    SystemDockReaderTests.run()

    let legacyPassed = passed
    let legacyFailed = failures.count
    print("\nLegacy Unit Tests: \(legacyPassed) passed, \(legacyFailed) failed")

    if !CommandLine.arguments.contains("--legacy-only") {
      print("")
      CorePropertyTests.run()
      print("")
      StrangerAppCapabilityTests.run()
      print("")
      UniversalQuotaFeedTests.run()
      print("")
      Round5CorePropertyTests.run()
      print("")
      Round6CorePropertyTests.run()
      print("")
      Round7CentennialCoreTests.run()
      DataIntegrityProperties.run()
      WindowIdentityProperties.run()
      print("\nCore PBT: \(PBT.passedProperties)/\(PBT.totalProperties) properties passed (\(PBT.totalCasesRun) randomized+adversarial checks), \(PBT.failures.count) failed")
      for f in PBT.failures { print("  FAIL \(f)") }
    }

    let totalFailures = failures.count + PBT.failures.count
    print("\nSummary: \(legacyPassed) unit checks + \(PBT.totalCasesRun) PBT checks (\(PBT.passedProperties)/\(PBT.totalProperties) properties), \(totalFailures) failed")
    for f in failures { print("  FAIL \(f)") }
    exit(totalFailures == 0 ? 0 : 1)
  }
}
