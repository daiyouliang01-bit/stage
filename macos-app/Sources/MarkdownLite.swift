import Foundation

/// 卡片里的轻量 Markdown：行内语法（粗体、斜体、行内代码、链接）交给 AttributedString，
/// 行首语法（标题、引用、列表）先换成可读的纯文本符号。结果按原文缓存，长会话刷新时不重复解析。
enum MarkdownLite {
  private final class Box {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
  }

  private static let cache: NSCache<NSString, Box> = {
    let c = NSCache<NSString, Box>()
    c.countLimit = 600
    return c
  }()

  static func render(_ text: String) -> AttributedString {
    let key = text as NSString
    if let hit = cache.object(forKey: key) { return hit.value }
    let value = parse(text)
    cache.setObject(Box(value), forKey: key)
    return value
  }

  static func parse(_ text: String) -> AttributedString {
    let lines = text.components(separatedBy: "\n").map(rewriteLinePrefix)
    let source = lines.joined(separator: "\n")
    let options = AttributedString.MarkdownParsingOptions(
      allowsExtendedAttributes: false,
      interpretedSyntax: .inlineOnlyPreservingWhitespace,
      failurePolicy: .returnPartiallyParsedIfPossible
    )
    return (try? AttributedString(markdown: source, options: options)) ?? AttributedString(text)
  }

  /// 行首语法 → 纯文本符号；标题整行加粗。
  static func rewriteLinePrefix(_ line: String) -> String {
    let trimmed = line.drop(while: { $0 == " " })
    let indent = String(repeating: " ", count: line.count - trimmed.count)
    if let m = trimmed.range(of: "^#{1,6}\\s+", options: .regularExpression) {
      let body = trimmed[m.upperBound...].trimmingCharacters(in: .whitespaces)
      return body.isEmpty ? "" : indent + "**" + body.replacingOccurrences(of: "**", with: "") + "**"
    }
    if trimmed.hasPrefix(">") {
      let body = trimmed.drop(while: { $0 == ">" || $0 == " " })
      return indent + "▎ " + body
    }
    if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
      return indent + "• " + trimmed.dropFirst(2)
    }
    if trimmed == "---" || trimmed == "***" {
      return indent + "———"
    }
    return line
  }
}
