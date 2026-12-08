import Foundation

enum AppPaths {
  private static func env(_ key: String, _ fallback: () -> String) -> String {
    ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 } ?? fallback()
  }

  static let projectRoot = env("MACSTAGE_PROJECT_ROOT") { FileManager.default.homeDirectoryForCurrentUser.path }
  static let customQuotasDir = env("MACSTAGE_QUOTAS_DIR") {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/macstage/quotas.d").path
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
