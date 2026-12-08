import Foundation

struct SystemDockAppItem: Identifiable, Codable, Equatable, Hashable, Sendable { let id, name, bundleId, appPath: String }

/// Read-only parser for `~/Library/Preferences/com.apple.dock.plist`.
enum SystemDockReader {
  static let defaultExcludedBundleIds: Set<String> = ["local.macstage.desktop", "com.apple.apps.launcher"]
  static let defaultExcludedPaths: Set<String> = ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"]

  private static func normalizePath(_ path: String) -> String {
    var p = path; while p.count > 1 && p.hasSuffix("/") { p.removeLast() }; return p
  }

  private static func decodeFileURLPath(_ raw: String) -> String {
    if let url = URL(string: raw), url.isFileURL { return url.path }
    let lower = raw.lowercased()
    let stripped = lower.hasPrefix("file://localhost/") ? String(raw.dropFirst("file://localhost".count))
      : (lower == "file://localhost" ? "" : (lower.hasPrefix("file://") ? String(raw.dropFirst("file://".count)) : raw))
    return stripped.removingPercentEncoding ?? stripped
  }

  static func parsePersistentApps(
    from plistData: Data, excludingBundleIds: Set<String> = defaultExcludedBundleIds, excludingPaths: Set<String> = defaultExcludedPaths
  ) -> [SystemDockAppItem] {
    guard let dict = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
          let rawApps = dict["persistent-apps"] as? [[String: Any]] else { return [] }
    let exBundles = Set(excludingBundleIds.map { $0.lowercased() }), exPaths = Set(excludingPaths.map(normalizePath))
    var results: [SystemDockAppItem] = [], seen = Set<String>()
    for entry in rawApps {
      guard let tile = entry["tile-data"] as? [String: Any], let fd = tile["file-data"] as? [String: Any],
            let rawURL = fd["_CFURLString"] as? String else { continue }
      let path = normalizePath(decodeFileURLPath(rawURL))
      guard !path.isEmpty else { continue }
      let bid = (tile["bundle-identifier"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), lbid = bid.lowercased()
      if (!lbid.isEmpty && exBundles.contains(lbid)) || exPaths.contains(path) { continue }
      let pk = path.lowercased(), dk = lbid.isEmpty ? pk : lbid
      guard !seen.contains(dk) && !seen.contains(pk) else { continue }
      seen.insert(dk); seen.insert(pk)
      let label = (tile["file-label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let name = label.isEmpty ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent : label
      results.append(SystemDockAppItem(id: lbid.isEmpty ? path : lbid, name: name.isEmpty ? "App" : name, bundleId: bid, appPath: path))
    }
    return results
  }

  private static func readDockPlistData() -> Data? {
    try? Data(contentsOf: URL(fileURLWithPath: NSHomeDirectory() + "/Library/Preferences/com.apple.dock.plist"))
  }

  static func loadInstalledSystemDockApps() -> [SystemDockAppItem] {
    readDockPlistData().map { parsePersistentApps(from: $0).filter { FileManager.default.fileExists(atPath: $0.appPath) } } ?? []
  }

  static func isSystemDockAutoHidden() -> Bool {
    if let suite = UserDefaults(suiteName: "com.apple.dock"), suite.object(forKey: "autohide") != nil { return suite.bool(forKey: "autohide") }
    guard let data = readDockPlistData(),
          let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else { return false }
    return dict["autohide"] as? Bool ?? false
  }
}
