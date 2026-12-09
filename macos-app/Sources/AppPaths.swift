import Darwin
import Foundation

struct DiscoveredQuotaDropFile: Equatable, Sendable { let path, resolvedPath: String; let mtime: Date; let size: UInt64 }

enum AppPaths {
  private static func env(_ key: String, _ fallback: () -> String) -> String {
    ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 } ?? fallback()
  }
  private static func expandTilde(_ raw: String, homeDir: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return "" }
    var p = (t == "~") ? homeDir : (t.hasPrefix("~/") ? homeDir + String(t.dropFirst()) : t)
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    return p
  }

  static let projectRoot = env("MACSTAGE_PROJECT_ROOT") { FileManager.default.homeDirectoryForCurrentUser.path }
  static let customQuotasDir: String = universalQuotasDirs().first ?? (FileManager.default.homeDirectoryForCurrentUser.path + "/.stage/quotas.d")
  static var customQuotasDirs: [String] { universalQuotasDirs() }

  /// Ordered, deduplicated universal `quotas.d` discovery directories (`BUG-060`).
  static func universalQuotasDirs(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
    let envDirs = ["STAGE_QUOTAS_DIR", "MACSTAGE_QUOTAS_DIR"].compactMap { environment[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    let stdDirs = ["\(homeDir)/.stage/quotas.d", "\(homeDir)/.config/stage/quotas.d",
                   "\(homeDir)/Library/Application Support/MacStage/quotas.d", "\(homeDir)/.config/macstage/quotas.d"]
    var seen = Set<String>(), out: [String] = []
    for item in envDirs + stdDirs { let n = expandTilde(item, homeDir: homeDir); if !n.isEmpty && seen.insert(n).inserted { out.append(n) } }
    return out
  }

  /// Follows symlinks safely via `realpath` (skipping broken/cyclic symlinks & deduplicating targets, `BUG-060`).
  static func discoverQuotaDropFiles(in dirs: [String] = universalQuotasDirs(), maxFileBytes: UInt64 = 512 * 1024, maxFiles: Int = 128) -> [DiscoveredQuotaDropFile] {
    guard maxFiles > 0, maxFileBytes > 0 else { return [] }
    let fm = FileManager.default
    var seenResolved = Set<String>(), out: [DiscoveredQuotaDropFile] = []
    for dir in dirs {
      guard out.count < maxFiles, let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
      for name in names.filter({ !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".json") }).sorted() {
        guard out.count < maxFiles else { break }
        let rawPath = (dir as NSString).appendingPathComponent(name)
        guard let cRes = realpath(rawPath, nil) else { continue }
        defer { free(cRes) }
        let resolved = String(cString: cRes)
        guard seenResolved.insert(resolved).inserted, let attrs = try? fm.attributesOfItem(atPath: resolved),
              (attrs[.type] as? FileAttributeType) == .typeRegular, let mt = attrs[.modificationDate] as? Date else { continue }
        let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if sz > 0 && sz <= maxFileBytes { out.append(DiscoveredQuotaDropFile(path: rawPath, resolvedPath: resolved, mtime: mt, size: sz)) }
      }
    }
    return out
  }

  static let recoveryJournalPath: String = {
    let fm = FileManager.default
    let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    let dir = base.appendingPathComponent("MacStage/Recovery", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("viewport-journal.json").path
  }()
}
