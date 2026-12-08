import Foundation

/// Lightweight cached Markdown renderer and code-fence splitter (zero regex).
enum MarkdownLite {
  private final class Box<T> { let value: T; init(_ value: T) { self.value = value } }
  private static func makeCache<T>(_ limit: Int) -> NSCache<NSString, Box<T>> { let c = NSCache<NSString, Box<T>>(); c.countLimit = limit; return c }
  private static let cache: NSCache<NSString, Box<AttributedString>> = makeCache(600)
  private static let blocksCache: NSCache<NSString, Box<[(isCode: Bool, lang: String, content: String)]>> = makeCache(400)

  private static func cached<T>(_ key: String, in store: NSCache<NSString, Box<T>>, build: () -> T) -> T {
    let ns = key as NSString
    if let hit = store.object(forKey: ns) { return hit.value }
    let val = build(); store.setObject(Box(val), forKey: ns); return val
  }

  static func render(_ text: String) -> AttributedString { cached(text, in: cache) { parse(text) } }

  static func parse(_ text: String) -> AttributedString {
    let src = text.split(separator: "\n", omittingEmptySubsequences: false).map { rewriteLinePrefix(String($0)) }.joined(separator: "\n")
    let opts = AttributedString.MarkdownParsingOptions(
      allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
    )
    return (try? AttributedString(markdown: src, options: opts)) ?? AttributedString(text)
  }

  static func codeBlocks(_ text: String) -> [(isCode: Bool, lang: String, content: String)] {
    cached(text, in: blocksCache) {
      let chunks = text.components(separatedBy: "```")
      guard chunks.count > 1 else { return [(false, "", text)] }
      var out: [(isCode: Bool, lang: String, content: String)] = []
      for (idx, chunk) in chunks.enumerated() {
        let isCode = (idx & 1) == 1; var lang = "", body = chunk
        if isCode, let nl = body.firstIndex(of: "\n") {
          let first = body[..<nl].trimmingCharacters(in: .whitespaces)
          if first.count <= 18 && !first.contains(" ") { lang = first; body = String(body[body.index(after: nl)...]) }
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { out.append((isCode, lang, trimmed)) }
      }
      return out.isEmpty ? [(false, "", text)] : out
    }
  }

  static func rewriteLinePrefix(_ line: String) -> String {
    let trimmed = line.drop(while: { $0 == " " }), indent = String(repeating: " ", count: line.count - trimmed.count)
    let hashes = trimmed.prefix(while: { $0 == "#" })
    if (1...6).contains(hashes.count), let first = trimmed.dropFirst(hashes.count).first, first == " " || first == "\t" {
      let body = trimmed.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces)
      return body.isEmpty ? "" : indent + "**" + body.replacingOccurrences(of: "**", with: "") + "**"
    }
    if trimmed.hasPrefix(">") { return indent + "▎ " + trimmed.drop(while: { $0 == ">" || $0 == " " }) }
    if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") { return indent + "• " + trimmed.dropFirst(2) }
    return (trimmed == "---" || trimmed == "***") ? indent + "———" : line
  }
}
