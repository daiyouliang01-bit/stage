import Foundation

/// 容错读取文件尾部字节与文本行：始终使用 `String(decoding:as:UTF8.self)`，
/// 避免按固定字节偏移截断多字节 UTF-8（中文/emoji）时整块返回 nil。
enum FileTailReader {
  static func readTailData(path: String, maxBytes: UInt64) -> (data: Data, truncatedFromStart: Bool)? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    let endOffset = (try? fh.seekToEnd()) ?? 0
    guard endOffset > 0 else { return (Data(), false) }
    let startOffset = endOffset > maxBytes ? endOffset - maxBytes : 0
    try? fh.seek(toOffset: startOffset)
    let limit = Int(min(maxBytes, UInt64(Int.max)))
    guard let data = try? fh.read(upToCount: limit) else { return nil }
    return (data, startOffset > 0)
  }

  static func decodeTailText(_ data: Data, dropPartialFirstLine: Bool) -> String {
    let text = String(decoding: data, as: UTF8.self)
    guard dropPartialFirstLine else { return text }
    guard let nl = text.firstIndex(of: "\n") else { return "" }
    return String(text[text.index(after: nl)...])
  }

  static func readTailLines(path: String, maxBytes: UInt64) -> [String] {
    guard let (data, truncated) = readTailData(path: path, maxBytes: maxBytes), !data.isEmpty else {
      return []
    }
    let text = decodeTailText(data, dropPartialFirstLine: truncated)
    return text.components(separatedBy: "\n").filter { !$0.isEmpty }
  }
}
