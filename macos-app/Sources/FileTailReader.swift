import Darwin
import Foundation

enum FileTailReader {
  private static func readRaw(path: String, maxBytes: UInt64, peekPrev: Bool) -> (data: Data, truncated: Bool, prevIsLF: Bool)? {
    let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    guard maxBytes > 0 else { return (Data(), false, false) }
    let end = UInt64(max(0, st.st_size))
    guard end > 0 else { return (Data(), false, false) }

    let effectiveMax = min(maxBytes, UInt64(Int.max - 1))
    let start = end > effectiveMax ? (end - effectiveMax) : 0
    let peek = peekPrev && start > 0
    let readOffset = peek ? (start - 1) : start
    let remaining = end > readOffset ? (end - readOffset) : 0
    let wantU64 = min(remaining, effectiveMax + (peek ? 1 : 0))
    guard wantU64 > 0, wantU64 <= UInt64(Int.max) else { return (Data(), start > 0, false) }
    let want = Int(wantU64)

    var raw = Data(count: want)
    var total = 0
    while total < want {
      let off = off_t(readOffset) + off_t(total)
      let n = raw.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.pread(fd, base.advanced(by: total), want - total, off)
      }
      if n > 0 { total += n }
      else if n == 0 { break }
      else if errno == EINTR { continue }
      else { return nil }
    }
    if total < want { raw.removeSubrange(total..<want) }
    if peek {
      guard let firstByte = raw.first else { return nil }
      return (Data(raw.dropFirst()), true, firstByte == 0x0A)
    }
    return (raw, start > 0, false)
  }

  static func readTailData(path: String, maxBytes: UInt64) -> (data: Data, truncatedFromStart: Bool)? {
    readRaw(path: path, maxBytes: maxBytes, peekPrev: false).map { ($0.data, $0.truncated) }
  }

  static func readTailLines(path: String, maxBytes: UInt64) -> [String] {
    guard let r = readRaw(path: path, maxBytes: maxBytes, peekPrev: true), !r.data.isEmpty else { return [] }
    let slice: Data.SubSequence
    if r.truncated && !r.prevIsLF {
      guard let nl = r.data.firstIndex(of: 0x0A) else { return [] }
      slice = r.data[r.data.index(after: nl)...]
    } else {
      slice = r.data[...]
    }
    var lines: [String] = [], s = slice.startIndex
    while s < slice.endIndex {
      let e = slice[s..<slice.endIndex].firstIndex(of: 0x0A) ?? slice.endIndex
      let le = (e > s && slice[slice.index(before: e)] == 0x0D) ? slice.index(before: e) : e
      if le > s {
        let str = String(decoding: slice[s..<le], as: UTF8.self)
        if !str.isEmpty { lines.append(str) }
      }
      s = e < slice.endIndex ? slice.index(after: e) : slice.endIndex
    }
    return lines
  }
}
