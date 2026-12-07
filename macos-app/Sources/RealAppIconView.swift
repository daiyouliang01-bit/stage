import AppKit
import SwiftUI

struct RealAppIconView: View {
  @EnvironmentObject var store: MissionStore
  let appPath: String?
  let bundleId: String?
  let fallbackName: String
  var size: CGFloat = 28
  var cornerRadius: CGFloat = 8

  var body: some View {
    if let img = store.captureService.icon(for: appPath, bundleId: bundleId) {
      Image(nsImage: img)
        .resizable()
        .interpolation(.high)
        .aspectRatio(contentMode: .fit)
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    } else {
      let palette = StagePalette(theme: store.theme)
      ZStack {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
          .fill(palette.accentSoft)
          .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
              .strokeBorder(palette.accent.opacity(0.45), lineWidth: 1)
          )
        Text(String(fallbackName.prefix(1)).uppercased())
          .font(.system(size: size * 0.44, weight: .semibold, design: .rounded))
          .foregroundColor(palette.accent)
      }
      .frame(width: size, height: size)
    }
  }
}
