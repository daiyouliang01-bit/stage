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
    print("\n\(passed) passed, \(failures.count) failed")
    for f in failures { print("  FAIL \(f)") }
    exit(failures.isEmpty ? 0 : 1)
  }
}
