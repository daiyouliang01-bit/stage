import Foundation

enum FileTailReader {
  private static func readRaw(path: String, maxBytes: UInt64, peekPrev: Bool) -> (data: Data, truncated: Bool, prevIsLF: Bool)? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }; defer { try? fh.close() }
    guard maxBytes > 0 else { return (Data(), false, false) }
    let end = (try? fh.seekToEnd()) ?? 0; guard end > 0 else { return (Data(), false, false) }
    let start = end > maxBytes ? end - maxBytes : 0, peek = peekPrev && start > 0
    try? fh.seek(toOffset: peek ? start - 1 : start)
    guard let raw = try? fh.read(upToCount: Int(min(maxBytes + (peek ? 1 : 0), UInt64(Int.max)))) else { return nil }
    return peek ? (Data(raw.dropFirst()), true, raw.first == 0x0A) : (raw, start > 0, false)
  }
  static func readTailData(path: String, maxBytes: UInt64) -> (data: Data, truncatedFromStart: Bool)? { readRaw(path: path, maxBytes: maxBytes, peekPrev: false).map { ($0.data, $0.truncated) } }
  static func readTailLines(path: String, maxBytes: UInt64) -> [String] {
    guard let r = readRaw(path: path, maxBytes: maxBytes, peekPrev: true), !r.data.isEmpty else { return [] }
    let slice: Data.SubSequence
    if r.truncated && !r.prevIsLF { guard let nl = r.data.firstIndex(of: 0x0A) else { return [] }; slice = r.data[r.data.index(after: nl)...] } else { slice = r.data[...] }
    var lines: [String] = [], s = slice.startIndex
    while s < slice.endIndex {
      let e = slice[s..<slice.endIndex].firstIndex(of: 0x0A) ?? slice.endIndex
      let le = (e > s && slice[slice.index(before: e)] == 0x0D) ? slice.index(before: e) : e
      if le > s { let str = String(decoding: slice[s..<le], as: UTF8.self); if !str.isEmpty { lines.append(str) } }
      s = e < slice.endIndex ? slice.index(after: e) : slice.endIndex
    }
    return lines
  }
}
