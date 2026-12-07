import Foundation

enum TranscriptIncrementalTests {
  static func run() {
    test("多字节 UTF-8 跨块拆断拼合后无乱码") {
      let row = "{\"msg\":\"你好世界🚀🎉完成\"}\n"
      let raw = Data(row.utf8)
      // 故意切在 emoji 多字节中间
      let splitAt = raw.count - 7
      let chunk1 = raw[0..<splitAt]
      let chunk2 = raw[splitAt..<raw.count]

      let step1 = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: Data(chunk1))
      check(step1.lines.isEmpty, "未见换行前不产出完整行")
      check(step1.remainingPartial.count == splitAt, "半行缓冲保留原始字节")

      let step2 = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: step1.remainingPartial, incoming: Data(chunk2))
      check(step2.lines == ["{\"msg\":\"你好世界🚀🎉完成\"}"], "跨块 UTF-8 拼合应零损坏")
      check(step2.remainingPartial.isEmpty, "消费完后缓冲清空")
    }

    test("半行 JSONL 暂存并在下次换行到达后输出") {
      let p1 = Data("{\"a\":1}\n{\"b\":".utf8)
      let r1 = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: p1)
      check(r1.lines == ["{\"a\":1}"], "第 1 行输出")
      check(r1.remainingPartial == Data("{\"b\":".utf8), "第 2 行半片暂存")

      let r2 = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: r1.remainingPartial, incoming: Data("2}\n".utf8))
      check(r2.lines == ["{\"b\":2}"], "续写后输出完整第 2 行")
      check(r2.remainingPartial.isEmpty, "缓冲清零")
    }

    test("dropFirstPartialLine 丢弃中间截断首行并保留后续完整行") {
      let broken = Data([0xE4, 0xB8]) // 残缺中文前缀
      var payload = broken
      payload.append(contentsOf: "{\"x\":1}\n{\"x\":2}\n{\"x\":".utf8)
      let res = TranscriptIncrementalHelper.splitCompleteJSONLLines(
        previousPartial: Data(),
        incoming: payload,
        dropFirstPartialLine: true
      )
      check(res.lines == ["{\"x\":2}"], "丢弃首行残片后保留完整行")
      check(res.remainingPartial == Data("{\"x\":".utf8), "尾部残缺继续留存")

      let noNewline = TranscriptIncrementalHelper.splitCompleteJSONLLines(
        previousPartial: Data(),
        incoming: Data("abcdef".utf8),
        dropFirstPartialLine: true
      )
      check(noNewline.lines.isEmpty && noNewline.remainingPartial.isEmpty, "seek 无换行时安全丢弃")
    }

    test("remainingPartial 超过 maxPartialBytes 时自动清空") {
      let huge = Data(repeating: 0x61, count: 128)
      let res = TranscriptIncrementalHelper.splitCompleteJSONLLines(
        previousPartial: Data(),
        incoming: huge,
        maxPartialBytes: 64
      )
      check(res.lines.isEmpty && res.remainingPartial.isEmpty, "超限半行应丢弃防撑爆内存")
    }

    test("兼容 CRLF 换行并过滤空行") {
      let crlf = Data("{\"k\":1}\r\n\r\n{\"k\":2}\r\n".utf8)
      let res = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: Data(), incoming: crlf)
      check(res.lines == ["{\"k\":1}", "{\"k\":2}"], "去掉末尾 \\r 并过滤空行")
      check(res.remainingPartial.isEmpty, "无残留")
    }

    test("stableHashHex 输出确定且区分不同文本") {
      let h1 = TranscriptIncrementalHelper.stableHashHex("2026-12-08T01:00:00Z|你好")
      let h2 = TranscriptIncrementalHelper.stableHashHex("2026-12-08T01:00:00Z|你好")
      let h3 = TranscriptIncrementalHelper.stableHashHex("2026-12-08T01:00:01Z|你好")
      check(h1 == h2 && !h1.isEmpty, "同一输入哈希确定一致")
      check(h1 != h3, "不同输入哈希不同")
    }

    test("shouldDecodeLine 按 provider 精准预过滤") {
      check(
        TranscriptIncrementalHelper.shouldDecodeLine("{\"source\":\"USER_EXPLICIT\",\"content\":\"hi\"}", kind: .antigravity, isHead: true),
        "ag head 命中 USER_EXPLICIT"
      )
      check(
        !TranscriptIncrementalHelper.shouldDecodeLine("{\"source\":\"MODEL\",\"type\":\"GENERIC\",\"content\":\"huge\"}", kind: .antigravity, isHead: false),
        "ag tail 跳过 GENERIC 工具输出"
      )
      check(
        TranscriptIncrementalHelper.shouldDecodeLine("{\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\"}", kind: .antigravity, isHead: false),
        "ag tail 命中 PLANNER_RESPONSE"
      )
      check(
        TranscriptIncrementalHelper.shouldDecodeLine("{\"type\": \"user\", \"message\": {}}", kind: .claude, isHead: false),
        "claude 兼容带空格键值"
      )
      check(
        !TranscriptIncrementalHelper.shouldDecodeLine("{\"type\":\"progress\"}", kind: .claude, isHead: false),
        "claude 跳过 progress 行"
      )
      check(
        TranscriptIncrementalHelper.shouldDecodeLine("{\"type\":\"title\",\"title\":\"demo\"}", kind: .omp, isHead: true),
        "omp head 命中 title"
      )
      check(
        TranscriptIncrementalHelper.shouldDecodeLine("{\"type\":\"message\",\"message\":{\"role\":\"assistant\"}}", kind: .omp, isHead: false),
        "omp tail 命中 message"
      )
    }
  }
}
