import Darwin
import Foundation

#if MACSTAGE_TESTING
enum StageTestPaths {
  static let root: URL = FileManager.default.temporaryDirectory
    .appendingPathComponent("MacStageTests-" + UUID().uuidString, isDirectory: true)
}
#endif

enum EntityID {
  static let antigravity = "agent-antigravity", claude = "agent-claude", omp = "agent-omp", wechat = "app-wechat", chrome = "app-chrome"
  static let defaultRibbon: [String] = [], spatialPriority: [String] = []
}
enum BundleID {
  static let macStage = "local.macstage.desktop", finder = "com.apple.finder", terminal = "com.apple.Terminal", wechat = "com.tencent.xinWeChat"
  static let claude = "com.anthropic.claudefordesktop", antigravity = "com.google.antigravity", chrome = "com.google.Chrome", flclash = "com.follow.clash"
  static let magpie = "com.yetone.magpie", ompCLI = "local.cli.omp", codexCLI = "local.cli.codex"
}
struct DiscoveredQuotaDropFile: Equatable, Sendable { let path, resolvedPath: String; let mtime: Date; let size: UInt64 }

enum AppPaths {
  private static func expandTilde(_ raw: String, homeDir: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines); guard !t.isEmpty else { return "" }
    var p = (t == "~") ? homeDir : (t.hasPrefix("~/") ? homeDir + String(t.dropFirst()) : t)
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }; return p
  }
  static let projectRoot = ProcessInfo.processInfo.environment["MACSTAGE_PROJECT_ROOT"].flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path
  static let customQuotasDir = universalQuotasDirs().first ?? (FileManager.default.homeDirectoryForCurrentUser.path + "/.stage/quotas.d")
  static var customQuotasDirs: [String] { universalQuotasDirs() }

  static func universalQuotasDirs(environment: [String: String] = ProcessInfo.processInfo.environment, homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
    let envDirs = ["STAGE_QUOTAS_DIR", "MACSTAGE_QUOTAS_DIR"].compactMap { environment[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    let stdDirs = ["\(homeDir)/.stage/quotas.d", "\(homeDir)/.config/stage/quotas.d", "\(homeDir)/Library/Application Support/MacStage/quotas.d", "\(homeDir)/.config/macstage/quotas.d"]
    var seen = Set<String>(); return (envDirs + stdDirs).map { expandTilde($0, homeDir: homeDir) }.filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  static func discoverQuotaDropFiles(in dirs: [String] = universalQuotasDirs(), maxFileBytes: UInt64 = 512 * 1024, maxFiles: Int = 128) -> [DiscoveredQuotaDropFile] {
    guard maxFiles > 0, maxFileBytes > 0 else { return [] }
    let fm = FileManager.default; var seen = Set<String>(), out: [DiscoveredQuotaDropFile] = []
    for dir in dirs {
      guard out.count < maxFiles, let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
      for name in names.filter({ !$0.hasPrefix(".") && $0.lowercased().hasSuffix(".json") }).sorted() {
        guard out.count < maxFiles else { break }
        let rawPath = (dir as NSString).appendingPathComponent(name)
        guard let cRes = realpath(rawPath, nil) else { continue }; defer { free(cRes) }
        let resolved = String(cString: cRes)
        guard seen.insert(resolved).inserted, let attrs = try? fm.attributesOfItem(atPath: resolved), (attrs[.type] as? FileAttributeType) == .typeRegular, let mt = attrs[.modificationDate] as? Date else { continue }
        let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if sz > 0 && sz <= maxFileBytes { out.append(DiscoveredQuotaDropFile(path: rawPath, resolvedPath: resolved, mtime: mt, size: sz)) }
      }
    }
    return out
  }

  static let recoveryJournalPath: String = {
    #if MACSTAGE_TESTING
    return StageTestPaths.root.appendingPathComponent("viewport-journal.json").path
    #else
    let fm = FileManager.default, base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    let dir = base.appendingPathComponent("MacStage/Recovery", isDirectory: true); try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("viewport-journal.json").path
    #endif
  }()
}
