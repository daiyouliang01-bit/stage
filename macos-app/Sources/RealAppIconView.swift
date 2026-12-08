import AppKit
import SwiftUI

@MainActor
enum AppIconCache {
  private static var cache: [String: NSImage] = [:], missing: Set<String> = []

  static func icon(for appPath: String?, bundleId: String?) -> NSImage? {
    let key = appPath ?? bundleId ?? ""
    guard !key.isEmpty, !missing.contains(key) else { return nil }
    if let cached = cache[key] { return cached }
    let path = appPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
      ?? bundleId.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path }
    guard let path else { if missing.count < 256 { missing.insert(key) }; return nil }
    let img = NSWorkspace.shared.icon(forFile: path); img.size = NSSize(width: 64, height: 64)
    cache[key] = img; return img
  }
}

struct RealAppIconView: View {
  @Environment(\.colorScheme) private var colorScheme
  let appPath: String?, bundleId: String?, fallbackName: String
  var size: CGFloat = 28, cornerRadius: CGFloat = 8

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    if let img = AppIconCache.icon(for: appPath, bundleId: bundleId) {
      Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        .frame(width: size, height: size).clipShape(shape)
    } else {
      let palette = StagePalette(theme: colorScheme == .dark ? .dusk : .gallery)
      ZStack {
        shape.fill(palette.accentSoft).overlay(shape.strokeBorder(palette.accent.opacity(0.45), lineWidth: 1))
        Text(String(fallbackName.prefix(1)).uppercased())
          .font(.system(size: size * 0.44, weight: .semibold, design: .rounded)).foregroundColor(palette.accent)
      }.frame(width: size, height: size)
    }
  }
}
