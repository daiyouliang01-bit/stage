import Darwin
import Foundation

struct SystemDockAppItem: Identifiable, Codable, Equatable, Hashable, Sendable { let id, name, bundleId, appPath: String }

enum SystemDockReader {
  static let defaultExcludedBundleIds: Set<String> = ["local.macstage.desktop", "com.apple.apps.launcher"]
  static let defaultExcludedPaths: Set<String> = ["/System/Applications/Apps.app", "/System/Applications/Launchpad.app"]
  private static let maxDockPlistBytes = 4 * 1024 * 1024

  private static func normalizePath(_ path: String) -> String { var p = path; while p.count > 1 && p.hasSuffix("/") { p.removeLast() }; return p }
  private static func decodeFileURLPath(_ raw: String) -> String {
    if let url = URL(string: raw), url.isFileURL { return url.path }
    let l = raw.lowercased(), s = l.hasPrefix("file://localhost/") ? String(raw.dropFirst("file://localhost".count)) : (l == "file://localhost" ? "" : (l.hasPrefix("file://") ? String(raw.dropFirst("file://".count)) : raw))
    return s.removingPercentEncoding ?? s
  }
  static func parsePersistentApps(from plistData: Data, excludingBundleIds: Set<String> = defaultExcludedBundleIds, excludingPaths: Set<String> = defaultExcludedPaths) -> [SystemDockAppItem] {
    guard plistData.count <= maxDockPlistBytes,
          let dict = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any],
          let rawApps = dict["persistent-apps"] as? [[String: Any]] else { return [] }
    let exBundles = Set(excludingBundleIds.map { $0.lowercased() }), exPaths = Set(excludingPaths.map(normalizePath))
    var out: [SystemDockAppItem] = [], seen = Set<String>()
    for entry in rawApps.prefix(512) {
      guard let tile = entry["tile-data"] as? [String: Any], let rawURL = (tile["file-data"] as? [String: Any])?["_CFURLString"] as? String else { continue }
      let path = normalizePath(decodeFileURLPath(rawURL)); guard !path.isEmpty else { continue }
      let bid = (tile["bundle-identifier"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), lbid = bid.lowercased()
      if (!lbid.isEmpty && exBundles.contains(lbid)) || exPaths.contains(path) { continue }
      let pk = path.lowercased(), dk = lbid.isEmpty ? pk : lbid; guard !seen.contains(dk) && !seen.contains(pk) else { continue }; seen.insert(dk); seen.insert(pk)
      let lbl = (tile["file-label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), name = lbl.isEmpty ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent : lbl
      out.append(SystemDockAppItem(id: lbid.isEmpty ? path : lbid, name: name.isEmpty ? "App" : name, bundleId: bid, appPath: path))
    }
    return out
  }
  private static func readDockPlistData() -> Data? {
    let path = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Preferences/com.apple.dock.plist"
    let fd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0, st.st_size <= maxDockPlistBytes else { return nil }
    let size = Int(st.st_size)
    var data = Data(count: size)
    var total = 0
    while total < size {
      let n = data.withUnsafeMutableBytes { ptr -> Int in
        guard let base = ptr.baseAddress else { return -1 }
        return Darwin.read(fd, base.advanced(by: total), size - total)
      }
      if n > 0 { total += n } else if n == 0 { break } else if errno == EINTR { continue } else { return nil }
    }
    if total < size { data.removeSubrange(total..<size) }
    return data
  }
  static func loadInstalledSystemDockApps() -> [SystemDockAppItem] {
    readDockPlistData().map {
      parsePersistentApps(from: $0).filter {
        !$0.appPath.hasPrefix("/Volumes/") && !$0.appPath.hasPrefix("/net/") && !$0.appPath.hasPrefix("/Network/")
          && FileManager.default.fileExists(atPath: $0.appPath)
      }
    } ?? []
  }
  static func isSystemDockAutoHidden() -> Bool {
    if let s = UserDefaults(suiteName: "com.apple.dock"), s.object(forKey: "autohide") != nil { return s.bool(forKey: "autohide") }
    return (readDockPlistData().flatMap { try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil) } as? [String: Any])?["autohide"] as? Bool ?? false
  }
}
