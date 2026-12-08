import Foundation

/// UTF-8 byte-level tail reader (immune to Swift `\r\n` grapheme trap, exact newline boundary safe, maxBytes == 0 safe).
enum FileTailReader {
  private static func readRaw(path: String, maxBytes: UInt64, peekPrev: Bool) -> (data: Data, truncated: Bool, prevIsLF: Bool)? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    guard maxBytes > 0 else { return (Data(), false, false) }
    let end = (try? fh.seekToEnd()) ?? 0
    guard end > 0 else { return (Data(), false, false) }
    let start = end > maxBytes ? end - maxBytes : 0, peek = peekPrev && start > 0
    try? fh.seek(toOffset: peek ? start - 1 : start)
    guard let raw = try? fh.read(upToCount: Int(min(maxBytes + (peek ? 1 : 0), UInt64(Int.max)))) else { return nil }
    return peek ? (Data(raw.dropFirst()), true, raw.first == 0x0A) : (raw, start > 0, false)
  }

  static func readTailData(path: String, maxBytes: UInt64) -> (data: Data, truncatedFromStart: Bool)? {
    readRaw(path: path, maxBytes: maxBytes, peekPrev: false).map { ($0.data, $0.truncated) }
  }

  static func decodeTailText(_ data: Data, dropPartialFirstLine: Bool) -> String {
    guard dropPartialFirstLine else { return String(decoding: data, as: UTF8.self) }
    guard let nl = data.firstIndex(of: 0x0A) else { return "" }
    return String(decoding: data[data.index(after: nl)...], as: UTF8.self)
  }

  static func readTailLines(path: String, maxBytes: UInt64) -> [String] {
    guard let r = readRaw(path: path, maxBytes: maxBytes, peekPrev: true), !r.data.isEmpty else { return [] }
    let slice: Data.SubSequence
    if r.truncated && !r.prevIsLF {
      guard let nl = r.data.firstIndex(of: 0x0A) else { return [] }
      slice = r.data[r.data.index(after: nl)...]
    } else { slice = r.data[...] }
    var lines: [String] = [], start = slice.startIndex
    while start < slice.endIndex {
      let end = slice[start..<slice.endIndex].firstIndex(of: 0x0A) ?? slice.endIndex
      let lineEnd = (end > start && slice[slice.index(before: end)] == 0x0D) ? slice.index(before: end) : end
      if lineEnd > start { let s = String(decoding: slice[start..<lineEnd], as: UTF8.self); if !s.isEmpty { lines.append(s) } }
      start = end < slice.endIndex ? slice.index(after: end) : slice.endIndex
    }
    return lines
  }
}
