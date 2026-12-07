import Foundation

enum TranscriptIncrementalHelper {
  /// 确定性 64-bit FNV-1a 哈希，跨进程输出稳定，用于生成不受滑窗漂移影响的 Turn ID。
  static func stableHashHex(_ input: String) -> String {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in input.utf8 {
      hash ^= UInt64(byte)
      hash &*= 1_099_511_628_211
    }
    return String(hash, radix: 16)
  }

  /// 按字节 `0x0A` (`\n`) 拆分 JSONL 完整行并保留未结束的半行字节缓冲，避免跨块拆断多字节 UTF-8 字符。
  static func splitCompleteJSONLLines(
    previousPartial: Data,
    incoming: Data,
    dropFirstPartialLine: Bool = false,
    maxPartialBytes: Int = 2_000_000
  ) -> (lines: [String], remainingPartial: Data) {
    var buffer: Data
    if previousPartial.isEmpty {
      buffer = incoming
    } else if incoming.isEmpty {
      buffer = previousPartial
    } else {
      buffer = Data()
      buffer.reserveCapacity(previousPartial.count + incoming.count)
      buffer.append(previousPartial)
      buffer.append(incoming)
    }

    guard !buffer.isEmpty else { return ([], Data()) }

    var start = buffer.startIndex
    var skippedFirst = !dropFirstPartialLine
    var lines: [String] = []

    while start < buffer.endIndex {
      guard let nlIndex = buffer[start..<buffer.endIndex].firstIndex(of: 0x0A) else {
        break
      }
      if !skippedFirst {
        skippedFirst = true
        start = buffer.index(after: nlIndex)
        continue
      }
      var lineEnd = nlIndex
      if lineEnd > start, buffer[buffer.index(before: lineEnd)] == 0x0D {
        lineEnd = buffer.index(before: lineEnd)
      }
      if lineEnd > start {
        let line = String(decoding: buffer[start..<lineEnd], as: UTF8.self)
        if !line.isEmpty {
          lines.append(line)
        }
      }
      start = buffer.index(after: nlIndex)
    }

    if !skippedFirst {
      // 从文件中间 seek 读尾且整段无换行符：无法确定该残片起止边界，直接丢弃
      return ([], Data())
    }

    if start >= buffer.endIndex {
      return (lines, Data())
    }

    let remainingCount = buffer.distance(from: start, to: buffer.endIndex)
    if remainingCount > maxPartialBytes {
      return (lines, Data())
    }
    return (lines, Data(buffer[start..<buffer.endIndex]))
  }

  /// 在 JSONSerialization 反序列化前按关键字预过滤，跳过无关的超大 GENERIC/工具输出行。
  static func shouldDecodeLine(_ line: String, kind: AgentTranscriptKind, isHead: Bool) -> Bool {
    guard !line.isEmpty else { return false }
    switch kind {
    case .antigravity:
      if isHead {
        return line.contains("USER_EXPLICIT")
      }
      return line.contains("USER_INPUT") || line.contains("PLANNER_RESPONSE")
    case .claude:
      if isHead {
        return line.contains("customTitle")
      }
      return line.contains("\"user\"") || line.contains("\"assistant\"") || line.contains("customTitle")
    case .omp:
      if isHead {
        return line.contains("\"title\"")
      }
      return line.contains("\"message\"")
    }
  }
}
