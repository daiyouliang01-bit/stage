import Foundation

enum TranscriptIncrementalHelper {
  struct LineSplitter: Equatable {
    var partial = Data(); var discardingOversizedLine = false
    mutating func push(_ incoming: Data, dropFirstPartialLine: Bool = false, maxPartialBytes: Int = 2_000_000) -> [String] {
      let r = TranscriptIncrementalHelper.splitCompleteJSONLLines(previousPartial: partial, incoming: incoming, dropFirstPartialLine: dropFirstPartialLine, discardingOversizedLine: discardingOversizedLine, maxPartialBytes: maxPartialBytes)
      partial = r.remainingPartial; discardingOversizedLine = r.discardingOversizedLine; return r.lines
    }
  }
  static func stableHashHex(_ input: String) -> String {
    var h: UInt64 = 14_695_981_039_346_656_037; for b in input.utf8 { h ^= UInt64(b); h &*= 1_099_511_628_211 }; return String(h, radix: 16)
  }
  static func splitCompleteJSONLLines(previousPartial: Data, incoming: Data, dropFirstPartialLine: Bool = false, maxPartialBytes: Int = 2_000_000) -> (lines: [String], remainingPartial: Data) {
    let r = splitCompleteJSONLLines(previousPartial: previousPartial, incoming: incoming, dropFirstPartialLine: dropFirstPartialLine, discardingOversizedLine: false, maxPartialBytes: maxPartialBytes)
    return (r.lines, r.remainingPartial)
  }
  static func splitCompleteJSONLLines(previousPartial: Data, incoming: Data, dropFirstPartialLine: Bool = false, discardingOversizedLine: Bool, maxPartialBytes: Int = 2_000_000) -> (lines: [String], remainingPartial: Data, discardingOversizedLine: Bool) {
    let cap = max(0, maxPartialBytes); var discarding = discardingOversizedLine || dropFirstPartialLine
    let buf: Data = (discarding || previousPartial.isEmpty) ? incoming : (incoming.isEmpty ? previousPartial : { var b = Data(); b.reserveCapacity(previousPartial.count + incoming.count); b.append(previousPartial); b.append(incoming); return b }())
    guard !buf.isEmpty else { return ([], Data(), discarding) }
    var lines: [String] = [], tailStart = 0
    buf.withUnsafeBytes { raw in
      let b = raw.bindMemory(to: UInt8.self), n = b.count; var pos = 0
      while pos < n, let nl = b[pos..<n].firstIndex(of: 0x0A) {
        if discarding { discarding = false; pos = nl + 1; continue }
        if nl - pos <= cap {
          var start = pos
          let end = (nl > start && b[nl - 1] == 0x0D) ? nl - 1 : nl
          if end - start >= 3 && b[start] == 0xEF && b[start + 1] == 0xBB && b[start + 2] == 0xBF { start += 3 }
          if end > start {
            let s = String(decoding: b[start..<end], as: UTF8.self)
            if !s.isEmpty { lines.append(s) }
          }
        }
        pos = nl + 1
      }
      tailStart = pos
    }
    if discarding { return (lines, Data(), true) }
    if tailStart >= buf.count { return (lines, Data(), false) }
    return (buf.count - tailStart) > cap ? (lines, Data(), true) : (lines, Data(buf[buf.index(buf.startIndex, offsetBy: tailStart)..<buf.endIndex]), false)
  }
  static func shouldDecodeLine(_ line: String, kind: AgentTranscriptKind, isHead: Bool) -> Bool {
    guard !line.isEmpty else { return false }
    switch kind {
    case .antigravity: return isHead ? line.contains("USER_EXPLICIT") : (line.contains("USER_INPUT") || line.contains("PLANNER_RESPONSE"))
    case .claude: return isHead ? line.contains("customTitle") : (line.contains("\"user\"") || line.contains("\"assistant\"") || line.contains("customTitle"))
    case .omp: return isHead ? line.contains("\"title\"") : line.contains("\"message\"")
    }
  }
}
