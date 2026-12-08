import Foundation

struct SystemDockAppItem: Identifiable, Codable, Equatable, Hashable, Sendable {
  let id: String
  let name: String
  let bundleId: String
  let appPath: String
}

/// 只读解析系统程序坞 `~/Library/Preferences/com.apple.dock.plist`，绝不改动或重启系统 Dock。
enum SystemDockReader {
  static let defaultExcludedBundleIds: Set<String> = [
    "local.macstage.desktop",
    "com.apple.apps.launcher",
  ]

  static let defaultExcludedPaths: Set<String> = [
    "/System/Applications/Apps.app",
    "/System/Applications/Launchpad.app",
  ]

  static func parsePersistentApps(
    from plistData: Data,
    excludingBundleIds: Set<String> = defaultExcludedBundleIds,
    excludingPaths: Set<String> = defaultExcludedPaths
  ) -> [SystemDockAppItem] {
    guard let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
          let dict = plist as? [String: Any],
          let rawApps = dict["persistent-apps"] as? [[String: Any]] else {
      return []
    }

    var results: [SystemDockAppItem] = []
    var seenKeys: Set<String> = []

    for entry in rawApps {
      guard let tileData = entry["tile-data"] as? [String: Any],
            let fileData = tileData["file-data"] as? [String: Any],
            let rawURLString = fileData["_CFURLString"] as? String else {
        continue
      }

      let rawPath: String
      if let parsedURL = URL(string: rawURLString), parsedURL.isFileURL {
        rawPath = parsedURL.path
      } else {
        let stripped = rawURLString.replacingOccurrences(of: "file://", with: "")
        rawPath = stripped.removingPercentEncoding ?? stripped
      }

      let normalizedPath = rawPath.hasSuffix("/") && rawPath.count > 1
        ? String(rawPath.dropLast())
        : rawPath
      guard !normalizedPath.isEmpty else { continue }

      let rawBundleId = (tileData["bundle-identifier"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let bundleId = rawBundleId
      let lowerBundleId = bundleId.lowercased()

      if !lowerBundleId.isEmpty && excludingBundleIds.contains(lowerBundleId) { continue }
      if excludingPaths.contains(normalizedPath) { continue }

      let dedupeKey = lowerBundleId.isEmpty ? normalizedPath.lowercased() : lowerBundleId
      if seenKeys.contains(dedupeKey) || seenKeys.contains(normalizedPath.lowercased()) {
        continue
      }
      seenKeys.insert(dedupeKey)
      seenKeys.insert(normalizedPath.lowercased())

      let rawLabel = (tileData["file-label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let fallbackName = URL(fileURLWithPath: normalizedPath).deletingPathExtension().lastPathComponent
      let displayName = rawLabel.isEmpty ? fallbackName : rawLabel

      let stableId = lowerBundleId.isEmpty ? normalizedPath : lowerBundleId
      results.append(
        SystemDockAppItem(
          id: stableId,
          name: displayName.isEmpty ? "App" : displayName,
          bundleId: bundleId,
          appPath: normalizedPath
        )
      )
    }

    return results
  }

  static func loadInstalledSystemDockApps() -> [SystemDockAppItem] {
    let plistPath = NSHomeDirectory() + "/Library/Preferences/com.apple.dock.plist"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)) else {
      return []
    }
    return parsePersistentApps(from: data).filter {
      FileManager.default.fileExists(atPath: $0.appPath)
    }
  }

  static func isSystemDockAutoHidden() -> Bool {
    if let suite = UserDefaults(suiteName: "com.apple.dock"),
       suite.object(forKey: "autohide") != nil {
      return suite.bool(forKey: "autohide")
    }
    let plistPath = NSHomeDirectory() + "/Library/Preferences/com.apple.dock.plist"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
          let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let dict = plist as? [String: Any],
          let hidden = dict["autohide"] as? Bool else {
      return false
    }
    return hidden
  }
}
