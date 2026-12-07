import Foundation

enum FileTailReaderTests {
  static func run() {
    test("多字节 UTF-8 截断不丢数据且丢弃残缺首行") {
      let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("macstage-tail-test-\(UUID().uuidString).jsonl").path
      defer { try? FileManager.default.removeItem(atPath: tmp) }
      let line1 = "{\"msg\":\"第一行中文内容与表情🚀🎉结束\"}\n"
      let line2 = "{\"msg\":\"第二行完整数据\"}\n"
      let line3 = "{\"msg\":\"第三行完整数据\"}\n"
      let full = Data((line1 + line2 + line3).utf8)
      // 故意从 line1 的多字节中文/emoji 中间截断读取
      let maxBytes = UInt64(Data((line2 + line3).utf8).count + 8)
      try? full.write(to: URL(fileURLWithPath: tmp))

      let lines = FileTailReader.readTailLines(path: tmp, maxBytes: maxBytes)
      check(lines.count == 2, "应保留完整第 2、3 行，实际 \(lines.count)")
      check(lines.first == "{\"msg\":\"第二行完整数据\"}", "第 2 行完整")
      check(lines.last == "{\"msg\":\"第三行完整数据\"}", "第 3 行完整")
    }

    test("Codex rate_limits 尾部头部含残缺 UTF-8 字节仍能解析") {
      let prefixBroken = Data([0xE4, 0xB8]) // 残缺的中文 UTF-8 前 2 字节
      let jsonLine = "\n{\"payload\":{\"rate_limits\":{\"plan_type\":\"plus\",\"primary\":{\"used_percent\":25,\"window_minutes\":300,\"resets_at\":1800000000}}}}\n"
      var combined = prefixBroken
      combined.append(contentsOf: jsonLine.utf8)
      let parsed = LocalQuotaParser.parseCodexSessionRateLimits(combined, fallbackUpdatedAt: Date(timeIntervalSince1970: 1_700_000_000))
      check(parsed != nil && parsed?.windows.first?.remainingPercent == 75, "残缺头部不应导致 Codex 额度静默归零")
    }

    test("Codex 单行完整 JSON 正常解析") {
      let single = Data("{\"payload\":{\"rate_limits\":{\"plan_type\":\"pro\",\"primary\":{\"used_percent\":10,\"window_minutes\":300}}}}".utf8)
      let parsed = LocalQuotaParser.parseCodexSessionRateLimits(single, fallbackUpdatedAt: Date(timeIntervalSince1970: 1_700_000_000))
      check(parsed != nil && parsed?.windows.first?.remainingPercent == 90, "单行完整 JSON 解析")
    }

    test("readTailData 严格限制读取字节数不超过 maxBytes") {
      let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("macstage-tail-limit-\(UUID().uuidString).jsonl").path
      defer { try? FileManager.default.removeItem(atPath: tmp) }
      let payload = Data(repeating: 0x41, count: 1024)
      try? payload.write(to: URL(fileURLWithPath: tmp))
      let res = FileTailReader.readTailData(path: tmp, maxBytes: 128)
      check(res?.data.count == 128 && res?.truncatedFromStart == true, "readTailData 不超过 maxBytes")
    }
  }
}
