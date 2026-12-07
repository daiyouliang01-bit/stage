import Cocoa
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct PebbleDockView: View {
  @EnvironmentObject var store: MissionStore
  @State private var downloadsPopoverOpen = false
  @State private var gatewayPopoverOpen = false
  @State private var magpiePopoverOpen = false
  @State private var flclashPopoverOpen = false
  @State private var pulsePopoverOpen = false
  @State private var portInput = ""

  var body: some View {
    let palette = StagePalette(theme: store.theme)

    HStack(spacing: 6) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) {
          ForEach(store.shortcuts) { item in
            dockCard(for: item, palette: palette)
          }
        }
        .padding(.horizontal, 2)
      }

      Button {
        store.setDockCustomizeOpen(true)
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "slider.horizontal.3")
            .font(.system(size: 10.5, weight: .semibold))
          Text("自定义")
            .font(.system(size: 11, weight: .medium))
        }
        .foregroundColor(palette.textPrimary)
        .modifier(WidgetChip(palette: palette, tint: palette.textSecondary, height: 40))
      }
      .buttonStyle(.plain)
      .help("自定义顶栏状态卡片")
    }
  }

  @ViewBuilder
  private func dockCard(for item: DockShortcutItem, palette: StagePalette) -> some View {
    switch item.type {
    case .magpie:
      magpieCard(item: item, palette: palette)
    case .flclash:
      flclashCard(item: item, palette: palette)
    case .systemPulse:
      systemPulseCard(item: item, palette: palette)
    case .appLiveCrop:
      appLiveCropCard(item: item, palette: palette)
    case .downloads:
      downloadsCard(item: item, palette: palette)
    case .gateway:
      gatewayCard(item: item, palette: palette)
    case .url:
      Button {
        if let raw = item.url, let u = URL(string: raw) {
          NSWorkspace.shared.open(u)
        }
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "globe")
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(palette.accent)
          if item.expanded {
            Text(item.label)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundColor(palette.textPrimary)
              .lineLimit(1)
          }
        }
        .padding(.horizontal, 7)
        .modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
      }
      .buttonStyle(.plain)
      .help(item.url ?? item.label)
    case .app:
      let entityMatch = store.entities.first {
        $0.id == item.entityId || ($0.bundleId == item.bundleId && item.bundleId != nil)
      }
      Button {
        if let ent = entityMatch {
          store.selectEntity(ent.id)
          if store.viewMode == .spatial {
            store.enterTrueWindowStage(ent.id)
          }
        } else if let bid = item.bundleId {
          if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
          }
        } else if let path = item.appPath {
          NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init())
        }
      } label: {
        HStack(spacing: 7) {
          RealAppIconView(
            appPath: item.appPath ?? entityMatch?.appPath,
            bundleId: item.bundleId ?? entityMatch?.bundleId,
            fallbackName: item.label,
            size: 24,
            cornerRadius: 7
          )
          if item.expanded {
            VStack(alignment: .leading, spacing: 1) {
              Text(item.label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(palette.textPrimary)
              if let sum = entityMatch?.summary {
                Text(sum)
                  .font(.system(size: 9.5))
                  .foregroundColor(palette.textSecondary)
                  .lineLimit(1)
                  .frame(maxWidth: 110, alignment: .leading)
              }
            }
          }
        }
        .padding(.horizontal, 0)
        .modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
      }
      .buttonStyle(.plain)
      .help(item.label)
    }
  }

  @ViewBuilder
  private func magpieCard(item: DockShortcutItem, palette: StagePalette) -> some View {
    let mp = store.widgetsTelemetry.magpie
    let latestRoute = mp.routes.first
    let topQuota = mp.quotas.first(where: { !$0.isRateLimited }) ?? mp.quotas.first
    let totalTokens = mp.inTokens + mp.outTokens + mp.cacheReadTokens

    Button {
      magpiePopoverOpen.toggle()
    } label: {
      HStack(spacing: 8) {
        ZStack(alignment: .bottomTrailing) {
          RealAppIconView(
            appPath: item.appPath ?? "/Applications/magpie.app",
            bundleId: BundleID.magpie,
            fallbackName: "Magpie",
            size: 23,
            cornerRadius: 6.5
          )
          Circle()
            .fill(mp.online ? palette.liveGreen : Color.red.opacity(0.85))
            .frame(width: 7, height: 7)
            .overlay(Circle().stroke(palette.canvasTop, lineWidth: 1))
            .offset(x: 2, y: 2)
        }

        if item.expanded {
          VStack(alignment: .leading, spacing: 0.5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
              if let q = topQuota {
                let remainPct = max(0, Int((100.0 - q.usedPercent).rounded()))
                Text("\(remainPct)%")
                  .font(.system(size: 14, weight: .semibold, design: .rounded))
                  .monospacedDigit()
                  .foregroundColor(remainPct <= 15 ? palette.urgentAmber : palette.textPrimary)
              } else {
                Text("\(mp.todayRequests)")
                  .font(.system(size: 14, weight: .semibold, design: .rounded))
                  .monospacedDigit()
                  .foregroundColor(palette.textPrimary)
              }
              if mp.rateLimitedCount > 0 {
                Text("429×\(mp.rateLimitedCount)")
                  .font(.system(size: 8.5, weight: .bold))
                  .foregroundColor(.white)
                  .padding(.horizontal, 4)
                  .padding(.vertical, 0.5)
                  .background(palette.urgentAmber, in: Capsule())
              }
            }
            Text(topQuota.map { "\($0.name) 余量 · 今日 \(mp.todayRequests) 次" } ?? "Magpie 今日请求")
              .font(.system(size: 9.5))
              .foregroundColor(palette.textSecondary)
              .lineLimit(1)
              .frame(maxWidth: 128, alignment: .leading)
          }
          .help(latestRoute.map { "最近路由：\($0.agent) → \($0.model) · \(formatTokenCount(totalTokens)) tok" } ?? "Magpie 网关")
        } else {
          VStack(alignment: .leading, spacing: 1) {
            Text("\(mp.todayRequests)req")
              .font(.system(size: 10, weight: .semibold, design: .monospaced))
              .foregroundColor(palette.textPrimary)
            if let q = topQuota {
              Text("\(max(0, Int((100 - q.usedPercent).rounded())))%")
                .font(.system(size: 9, design: .monospaced))
                .foregroundColor(palette.accent)
            }
          }
        }
      }
      .modifier(WidgetChip(palette: palette, tint: mp.online ? palette.accent : Color.red, height: 40))
    }
    .buttonStyle(.plain)
    .help("查看 Magpie 渠道额度、用量与实时路由流")
    .popover(isPresented: $magpiePopoverOpen) {
      MagpieTelemetryPopover()
        .environmentObject(store)
    }
  }

  @ViewBuilder
  private func flclashCard(item: DockShortcutItem, palette: StagePalette) -> some View {
    let fc = store.widgetsTelemetry.flclash
    let latencyText: String = {
      if !fc.running && fc.tcpLatencyMs == 0 { return "离线" }
      if let pd = fc.proxyDelayMs { return "\(pd)ms" }
      return ":\(fc.mixedPort)"
    }()
    let delayColor: Color = {
      guard fc.running || fc.tcpLatencyMs > 0 else { return .red.opacity(0.85) }
      if let pd = fc.proxyDelayMs {
        return pd > 600 ? palette.urgentAmber : palette.liveGreen
      }
      return palette.liveGreen
    }()

    Button {
      flclashPopoverOpen.toggle()
    } label: {
      HStack(spacing: 8) {
        RealAppIconView(
          appPath: item.appPath ?? "/Applications/FlClash.app",
          bundleId: BundleID.flclash,
          fallbackName: "FlClash",
          size: 22,
          cornerRadius: 6
        )

        if item.expanded {
          VStack(alignment: .leading, spacing: 0.5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
              Text(latencyText)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(delayColor)
              Text(clashModeLabel(fc.mode))
                .font(.system(size: 9.5, weight: .medium))
                .foregroundColor(palette.textSecondary)
            }
            Text(fc.primaryNode)
              .font(.system(size: 9.5))
              .foregroundColor(palette.textSecondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .frame(maxWidth: 104, alignment: .leading)
          }
        } else {
          VStack(alignment: .leading, spacing: 0.5) {
            Text(latencyText)
              .font(.system(size: 14, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .foregroundColor(delayColor)
            Text("代理 · \(clashModeLabel(fc.mode))")
              .font(.system(size: 9.5))
              .foregroundColor(palette.textSecondary)
              .lineLimit(1)
          }
        }
      }
      .modifier(WidgetChip(palette: palette, tint: delayColor, height: 40))
    }
    .buttonStyle(.plain)
    .help("切换 FlClash 代理节点与出站模式")
    .popover(isPresented: $flclashPopoverOpen) {
      FlClashNodePopover(isPresented: $flclashPopoverOpen)
        .environmentObject(store)
    }
  }

  @ViewBuilder
  private func systemPulseCard(item: DockShortcutItem, palette: StagePalette) -> some View {
    let pulse = store.widgetsTelemetry.systemPulse
    let memColor = pulse.memoryPercent >= 85 ? palette.urgentAmber : palette.liveGreen

    Button {
      pulsePopoverOpen.toggle()
    } label: {
      HStack(spacing: 7) {
        if item.expanded {
          let cpuColor = pulse.cpuPercent >= 85 ? palette.urgentAmber : palette.accent
          gaugeRing(value: pulse.cpuPercent / 100, value: String(format: "%.0f%%", pulse.cpuPercent), caption: "CPU", color: cpuColor, palette: palette)
          gaugeRing(value: pulse.memoryPercent / 100, value: String(format: "%.0fG", pulse.usedMemoryGB), caption: "内存", color: memColor, palette: palette)
        } else {
          Image(systemName: "memorychip")
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundColor(palette.accent)
          Text(String(format: "%.0fG", pulse.usedMemoryGB))
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundColor(memColor)
        }
      }
      .modifier(WidgetChip(palette: palette, tint: memColor, height: 40))
    }
    .buttonStyle(.plain)
    .help("本机算力与 \(Int(pulse.totalMemoryGB.rounded()))G 内存压力实时监控")
    .popover(isPresented: $pulsePopoverOpen) {
      VStack(alignment: .leading, spacing: 8) {
        Text("本机算力与推理内存守护")
          .font(.system(size: 12.5, weight: .semibold))
        HStack {
          Text("CPU 利用率")
          Spacer()
          Text(String(format: "%.1f %%", pulse.cpuPercent)).font(.system(.body, design: .monospaced))
        }
        .font(.system(size: 11.5))
        HStack {
          Text("活跃 + 压缩内存")
          Spacer()
          Text(String(format: "%.2f / %.0f GB (%.0f%%)", pulse.usedMemoryGB, pulse.totalMemoryGB, pulse.memoryPercent))
            .font(.system(.body, design: .monospaced))
        }
        .font(.system(size: 11.5))
        Text("当前压力：\(pulse.pressureLabel)（运行本地大模型时建议保留至少 3GB 可用内存）")
          .font(.system(size: 10.5))
          .foregroundColor(.secondary)
      }
      .padding(14)
      .frame(width: 290)
    }
  }

  /// 小圆环仪表 + 右侧「大数值 / 小说明」，与其它组件同一种两行节奏
  private func gaugeRing(value fraction: Double, value text: String, caption: String, color: Color, palette: StagePalette) -> some View {
    HStack(spacing: 5) {
      ZStack {
        Circle().stroke(Color.primary.opacity(0.12), lineWidth: 3)
        Circle()
          .trim(from: 0, to: max(0.02, min(1, fraction)))
          .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
          .rotationEffect(.degrees(-90))
      }
      .frame(width: 20, height: 20)
      VStack(alignment: .leading, spacing: 0.5) {
        Text(text)
          .font(.system(size: 13, weight: .semibold, design: .rounded))
          .monospacedDigit()
          .foregroundColor(palette.textPrimary)
        Text(caption)
          .font(.system(size: 9.5))
          .foregroundColor(palette.textSecondary)
      }
      .fixedSize()
    }
  }

  @ViewBuilder
  private func appLiveCropCard(item: DockShortcutItem, palette: StagePalette) -> some View {
    let entityMatch = store.entities.first {
      $0.id == item.entityId || ($0.bundleId == item.bundleId && item.bundleId != nil)
    }
    Button {
      if let ent = entityMatch {
        store.selectEntity(ent.id)
        store.enterTrueWindowStage(ent.id)
      } else if let bid = item.bundleId,
                let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
      }
    } label: {
      HStack(spacing: 6) {
        if let ent = entityMatch, ent.windowCount > 0 && store.captureService.hasNativeScreenAccess {
          LiveWindowSurfaceView(
            entity: ent,
            overrideROI: item.cropROI ?? CropROI(x: 0.0, y: 0.84, width: 1.0, height: 0.16),
            compact: true,
            cornerRadius: 6
          )
          .frame(width: item.expanded ? 140 : 62, height: 28)
        } else {
          RealAppIconView(
            appPath: item.appPath ?? entityMatch?.appPath,
            bundleId: item.bundleId ?? entityMatch?.bundleId,
            fallbackName: item.label,
            size: 22,
            cornerRadius: 6
          )
        }

        if item.expanded {
          VStack(alignment: .leading, spacing: 1) {
            Text(item.label)
              .font(.system(size: 10.5, weight: .semibold))
              .foregroundColor(palette.textPrimary)
              .lineLimit(1)
            Text("实时状态条")
              .font(.system(size: 9))
              .foregroundColor(palette.accent)
          }
        }
      }
      .padding(.horizontal, 0)
      .modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
    }
    .buttonStyle(.plain)
    .help("盯盘窗口局部实时状态条：\(item.label)")
  }

  @ViewBuilder
  private func downloadsCard(item: DockShortcutItem, palette: StagePalette) -> some View {
    let imageFiles = store.downloads.filter { $0.isImage }.prefix(3)

    Button {
      downloadsPopoverOpen.toggle()
    } label: {
      HStack(spacing: 8) {
        ZStack {
          if imageFiles.isEmpty {
            Image(systemName: "photo.stack")
              .font(.system(size: 14, weight: .semibold))
              .foregroundColor(palette.accent)
          } else {
            ForEach(Array(imageFiles.enumerated()), id: \.element.id) { idx, file in
              DownloadThumbnailView(filePath: file.path)
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                  RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.65), lineWidth: 1)
                )
                .rotationEffect(.degrees(Double(idx - 1) * 7))
                .offset(x: CGFloat(idx - 1) * 6)
            }
          }
        }
        .frame(width: 38, height: 28)

        if item.expanded {
          VStack(alignment: .leading, spacing: 0.5) {
            Text("\(store.downloads.count)")
              .font(.system(size: 14, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .foregroundColor(palette.textPrimary)
            Text("\(item.label) · 可拖")
              .font(.system(size: 9.5))
              .foregroundColor(palette.textSecondary)
              .lineLimit(1)
          }
        }
      }
      .modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
    }
    .buttonStyle(.plain)
    .popover(isPresented: $downloadsPopoverOpen) {
      DownloadsPopoverView(isPresented: $downloadsPopoverOpen)
        .environmentObject(store)
    }
  }

  @ViewBuilder
  private func gatewayCard(item: DockShortcutItem, palette: StagePalette) -> some View {
    Button {
      portInput = String(store.gateway.port)
      gatewayPopoverOpen.toggle()
    } label: {
      HStack(spacing: 8) {
        Circle()
          .fill(store.gateway.online ? palette.liveGreen : Color.red.opacity(0.8))
          .frame(width: 7, height: 7)

        if item.expanded {
          VStack(alignment: .leading, spacing: 0.5) {
            Text(store.gateway.online ? "\(store.gateway.latencyMs)ms" : "离线")
              .font(.system(size: 14, weight: .semibold, design: .rounded))
              .monospacedDigit()
              .foregroundColor(palette.textPrimary)
            Text(store.gateway.engineLabel)
              .font(.system(size: 9.5))
              .foregroundColor(palette.textSecondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .frame(maxWidth: 110, alignment: .leading)
          }
        } else {
          Text(":\(store.gateway.port)")
            .font(.system(size: 11, design: .monospaced))
            .foregroundColor(palette.textPrimary)
        }
      }
      .modifier(WidgetChip(palette: palette, tint: store.gateway.online ? palette.liveGreen : Color.red, height: 40))
    }
    .buttonStyle(.plain)
    .popover(isPresented: $gatewayPopoverOpen) {
      VStack(alignment: .leading, spacing: 10) {
        Text("本地网络网关端口检测")
          .font(.system(size: 12.5, weight: .semibold))
        HStack {
          TextField("端口号 (如 7890)", text: $portInput)
            .textFieldStyle(.roundedBorder)
            .frame(width: 120)
          Button("应用") {
            if let port = Int(portInput) {
              store.setGatewayPort(port)
              gatewayPopoverOpen = false
            }
          }
          .buttonStyle(.borderedProminent)
        }
      }
      .padding(14)
    }
  }
}

/// 顶栏小组件统一外观：等高圆角卡片、按状态色叠一层极淡的渐变、上亮下暗的细描边。
struct WidgetChip: ViewModifier {
  let palette: StagePalette
  var tint: Color
  var height: CGFloat = 40

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    content
      .padding(.horizontal, 9)
      .frame(height: height)
      .background(
        LinearGradient(
          colors: [tint.opacity(palette.isDark ? 0.16 : 0.12), tint.opacity(0.0)],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        ),
        in: shape
      )
      .background(palette.inputBg, in: shape)
      .overlay(
        shape.strokeBorder(
          LinearGradient(
            colors: [Color.white.opacity(palette.isDark ? 0.14 : 0.7), palette.rimBorder],
            startPoint: .top,
            endPoint: .bottom
          ),
          lineWidth: 1
        )
      )
      .contentShape(shape)
  }
}

private enum DownloadThumbnailCache {
  private static let cache: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 64
    return c
  }()

  @MainActor
  static func cached(for path: String) -> NSImage? {
    cache.object(forKey: path as NSString)
  }

  static func decodeThumbnail(path: String) async -> NSImage? {
    await Task.detached(priority: .utility) {
      let url = URL(fileURLWithPath: path) as CFURL
      guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
      let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 160,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
      return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }.value
  }

  @MainActor
  static func store(_ image: NSImage, for path: String) {
    cache.setObject(image, forKey: path as NSString)
  }
}

private struct DownloadThumbnailView: View {
  let filePath: String
  @State private var thumb: NSImage? = nil

  var body: some View {
    Group {
      if let img = thumb ?? DownloadThumbnailCache.cached(for: filePath) {
        Image(nsImage: img)
          .resizable()
          .aspectRatio(contentMode: .fill)
      } else {
        Color.gray.opacity(0.25)
      }
    }
    .task(id: filePath) {
      if let hit = DownloadThumbnailCache.cached(for: filePath) {
        thumb = hit
      } else if let decoded = await DownloadThumbnailCache.decodeThumbnail(path: filePath) {
        DownloadThumbnailCache.store(decoded, for: filePath)
        thumb = decoded
      }
    }
  }
}

private struct DownloadsPopoverView: View {
  @EnvironmentObject var store: MissionStore
  @Binding var isPresented: Bool
  /// 选中「发往…」的文件：弹窗内切换到目标选择面板（不嵌套第二层 popover）
  @State private var sendingFile: DownloadFile? = nil

  var body: some View {
    if let file = sendingFile {
      SendToTargetPanel(
        payload: SendPayload(filePath: file.path, image: nil, text: nil, title: file.name),
        onDone: {
          sendingFile = nil
          isPresented = false
        },
        onBack: { sendingFile = nil }
      )
    } else {
      fileList
    }
  }

  private var fileList: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("最近下载（可直拖进窗口卡片）")
          .font(.system(size: 12.5, weight: .semibold))
        Spacer()
        Button("打开访达") {
          NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
        }
        .font(.system(size: 11))
      }

      ScrollView {
        LazyVStack(spacing: 6) {
          ForEach(store.downloads.prefix(12)) { file in
            HStack(spacing: 8) {
              if file.isImage {
                DownloadThumbnailView(filePath: file.path)
                  .frame(width: 30, height: 30)
                  .clipShape(RoundedRectangle(cornerRadius: 6))
              } else {
                Image(systemName: "doc.fill")
                  .font(.system(size: 16))
                  .frame(width: 30, height: 30)
              }

              VStack(alignment: .leading, spacing: 1) {
                Text(file.name)
                  .font(.system(size: 11.5, weight: .medium))
                  .lineLimit(1)
                Text(formatByteSize(file.sizeBytes))
                  .font(.system(size: 10))
                  .foregroundColor(.secondary)
              }

              Spacer()

              Button("发往…") {
                sendingFile = file
              }
              .font(.system(size: 10.5))
            }
            .padding(6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .onDrag {
              NSItemProvider(object: URL(fileURLWithPath: file.path) as NSURL)
            }
          }
        }
      }
      .frame(width: 340, height: 280)
    }
    .padding(14)
  }
}

private func formatTokenCount(_ count: Int) -> String {
  if count >= 1_000_000 {
    return String(format: "%.1fM", Double(count) / 1_000_000.0)
  }
  if count >= 1_000 {
    return String(format: "%.1fK", Double(count) / 1_000.0)
  }
  return "\(count)"
}

private func clashModeLabel(_ mode: String) -> String {
  switch mode.lowercased() {
  case "global": return "全局"
  case "direct": return "直连"
  default: return "规则"
  }
}

private struct MagpieTelemetryPopover: View {
  @EnvironmentObject var store: MissionStore

  var body: some View {
    let mp = store.widgetsTelemetry.magpie
    let palette = StagePalette(theme: store.theme)

    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        RealAppIconView(appPath: "/Applications/magpie.app", bundleId: BundleID.magpie, fallbackName: "Magpie", size: 22, cornerRadius: 6)
        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 6) {
            Text("Magpie 额度 · 用量 · 实时路由")
              .font(.system(size: 13, weight: .semibold))
            Text(mp.online ? "在线 v\(mp.version)" : "未运行")
              .font(.system(size: 10, weight: .medium))
              .foregroundColor(mp.online ? palette.liveGreen : .red)
              .padding(.horizontal, 6)
              .padding(.vertical, 1.5)
              .background(Color.primary.opacity(0.06), in: Capsule())
          }
          Text("今日 \(mp.todayRequests) 次调用 · 均值 \(mp.avgLatencyMs)ms · 限流 \(mp.rateLimitedCount) 次")
            .font(.system(size: 10.5))
            .foregroundColor(.secondary)
        }
        Spacer()
        Button("刷新") {
          Task { await store.refreshTelemetry(forcePing: false) }
        }
        .font(.system(size: 11))
      }

      // Token summary row
      HStack(spacing: 10) {
        tokenBadge(label: "输入", value: formatTokenCount(mp.inTokens), color: palette.accent)
        tokenBadge(label: "输出", value: formatTokenCount(mp.outTokens), color: palette.liveGreen)
        tokenBadge(label: "缓存命中", value: formatTokenCount(mp.cacheReadTokens), color: .cyan)
      }

      Divider()

      Text("各渠道活跃额度余量")
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundColor(.secondary)

      ScrollView {
        VStack(spacing: 7) {
          if mp.quotas.isEmpty {
            Text("暂未发现 Magpie 渠道额度数据 (~/.config/magpie/quotas.json)")
              .font(.system(size: 11))
              .foregroundColor(.secondary)
          } else {
            ForEach(mp.quotas) { q in
              let remain = max(0.0, 100.0 - q.usedPercent)
              VStack(alignment: .leading, spacing: 4) {
                HStack {
                  Text(q.name)
                    .font(.system(size: 11.5, weight: .semibold))
                  if !q.user.isEmpty {
                    Text(q.user)
                      .font(.system(size: 10))
                      .foregroundColor(.secondary)
                      .lineLimit(1)
                  }
                  Spacer()
                  if q.isRateLimited {
                    Text("已触顶/限流")
                      .font(.system(size: 9.5, weight: .bold))
                      .foregroundColor(.white)
                      .padding(.horizontal, 5)
                      .padding(.vertical, 1)
                      .background(palette.urgentAmber, in: Capsule())
                  } else {
                    Text(q.displayText)
                      .font(.system(size: 10.5, design: .monospaced))
                      .foregroundColor(.secondary)
                  }
                }
                GeometryReader { g in
                  ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.09))
                    Capsule()
                      .fill(q.isRateLimited ? palette.urgentAmber : (remain < 20 ? Color.orange : palette.liveGreen))
                      .frame(width: max(4, g.size.width * min(1.0, q.usedPercent / 100.0)))
                  }
                }
                .frame(height: 4)
              }
              .padding(7)
              .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
          }
        }
      }
      .frame(maxHeight: 155)

      Divider()

      Text("实时路由信息流（最近 \(mp.routes.count) 条）")
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundColor(.secondary)

      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(mp.routes) { r in
            HStack(spacing: 7) {
              Text(r.timeLabel)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)
              Text(r.agent)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(palette.accent)
                .frame(width: 48, alignment: .leading)
                .lineLimit(1)
              Text("\(r.model) @ \(r.provider)")
                .font(.system(size: 10.5, design: .monospaced))
                .lineLimit(1)
              Spacer()
              Text(r.status > 0 ? "\(r.status)" : "RUN")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(r.status >= 400 ? palette.urgentAmber : (r.status == 200 ? palette.liveGreen : .secondary))
              if r.latencyMs > 0 {
                Text("\(r.latencyMs)ms")
                  .font(.system(size: 9.5, design: .monospaced))
                  .foregroundColor(.secondary)
              }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
          }
        }
      }
      .frame(maxHeight: 155)
    }
    .padding(14)
    .frame(width: 440)
  }

  private func tokenBadge(label: String, value: String, color: Color) -> some View {
    HStack(spacing: 5) {
      Circle().fill(color).frame(width: 6, height: 6)
      Text(label).font(.system(size: 10.5)).foregroundColor(.secondary)
      Text(value).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 5)
    .background(Color.primary.opacity(0.05), in: Capsule())
  }
}

private struct FlClashNodePopover: View {
  @EnvironmentObject var store: MissionStore
  @Binding var isPresented: Bool

  var body: some View {
    let fc = store.widgetsTelemetry.flclash
    let palette = StagePalette(theme: store.theme)

    VStack(alignment: .leading, spacing: 11) {
      HStack(spacing: 8) {
        RealAppIconView(appPath: "/Applications/FlClash.app", bundleId: BundleID.flclash, fallbackName: "FlClash", size: 22, cornerRadius: 6)
        VStack(alignment: .leading, spacing: 1) {
          HStack(spacing: 6) {
            Text("FlClash 节点实时切换")
              .font(.system(size: 13, weight: .semibold))
            Text(fc.running ? "运行中" : "已停止")
              .font(.system(size: 10, weight: .medium))
              .foregroundColor(fc.running ? palette.liveGreen : .red)
          }
          Text("配置：\(fc.profileLabel) · 混合端口 :\(fc.mixedPort) · \(fc.proxyDelayMs.map { "代理实测 \($0)ms" } ?? "待测速")")
            .font(.system(size: 10.5))
            .foregroundColor(.secondary)
        }
        Spacer()
        Button("测速") {
          Task { await store.refreshTelemetry(forcePing: true) }
        }
        .font(.system(size: 11))
      }

      // Mode switcher
      HStack(spacing: 6) {
        Text("出站模式：")
          .font(.system(size: 11))
          .foregroundColor(.secondary)
        ForEach([("rule", "规则 Rule"), ("global", "全局 Global"), ("direct", "直连 Direct")], id: \.0) { modeKey, title in
          let active = fc.mode.lowercased() == modeKey
          Button {
            store.selectFlClashMode(modeKey)
          } label: {
            Text(title)
              .font(.system(size: 10.5, weight: active ? .semibold : .regular))
              .foregroundColor(active ? (palette.isDark ? .black : .white) : .primary)
              .padding(.horizontal, 9)
              .padding(.vertical, 4)
              .background(active ? palette.accent : Color.primary.opacity(0.07), in: Capsule())
          }
          .buttonStyle(.plain)
        }
      }

      Divider()

      if fc.groups.isEmpty {
        Text("未发现代理策略组，点击下方打开 FlClash 查看")
          .font(.system(size: 11.5))
          .foregroundColor(.secondary)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            ForEach(fc.groups) { grp in
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(grp.name)
                    .font(.system(size: 12, weight: .semibold))
                  Text(grp.type)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                  Spacer()
                  Text("当前：\(grp.selected)")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(palette.accent)
                }

                VStack(spacing: 4) {
                  ForEach(grp.proxies, id: \.self) { proxy in
                    let isSel = (proxy == grp.selected)
                    Button {
                      store.selectFlClashProxy(groupName: grp.name, proxyName: proxy)
                    } label: {
                      HStack(spacing: 8) {
                        Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                          .font(.system(size: 12))
                          .foregroundColor(isSel ? palette.liveGreen : .secondary)
                        Text(proxy)
                          .font(.system(size: 11.5, weight: isSel ? .semibold : .regular))
                          .lineLimit(1)
                        Spacer()
                        if isSel, let pd = fc.proxyDelayMs {
                          Text("\(pd) ms")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(palette.liveGreen)
                        }
                      }
                      .padding(.horizontal, 9)
                      .padding(.vertical, 6)
                      .background(
                        RoundedRectangle(cornerRadius: 8)
                          .fill(isSel ? palette.accentSoft : Color.primary.opacity(0.04))
                      )
                    }
                    .buttonStyle(.plain)
                  }
                }
              }
            }
          }
        }
        .frame(maxHeight: 240)
      }

      HStack {
        if !store.isAccessibilityAuthorized {
          Text("提示：开启辅助功能权限后可在底座直接静默切节点")
            .font(.system(size: 10))
            .foregroundColor(palette.urgentAmber)
        }
        Spacer()
        Button("打开 FlClash 主窗口") {
          if let app = NSRunningApplication.runningApplications(withBundleIdentifier: BundleID.flclash).first {
            app.activate(options: [])
          } else {
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/FlClash.app"), configuration: .init())
          }
          isPresented = false
        }
        .font(.system(size: 11))
      }
    }
    .padding(14)
    .frame(width: 350)
  }
}

struct DockCustomizeSheet: View {
  @EnvironmentObject var store: MissionStore
  @State private var draftItems: [DockShortcutItem] = []
  @State private var linkLabel = ""
  @State private var linkUrl = ""
  @State private var cropEntityId = ""
  @State private var cropPreset: String = "bottom"

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("自定义底座信息流卡片与布局")
          .font(.system(size: 15, weight: .semibold))
          .foregroundColor(palette.textPrimary)
        Spacer()
        Button("取消") { store.dockCustomizeOpen = false }
        Button("保存并落盘") {
          store.saveShortcuts(draftItems)
          store.dockCustomizeOpen = false
        }
        .buttonStyle(.borderedProminent)
      }

      HStack(alignment: .top, spacing: 14) {
        // Left: current dock items
        VStack(alignment: .leading, spacing: 8) {
          Text("当前底座顺序与尺寸 (1x1 / 2x1)")
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(palette.textSecondary)

          List {
            ForEach(Array(draftItems.enumerated()), id: \.element.id) { idx, item in
              HStack(spacing: 8) {
                Text(item.label)
                  .font(.system(size: 12, weight: .medium))
                Spacer()
                Button(item.expanded ? "2x1" : "1x1") {
                  draftItems[idx].expanded.toggle()
                }
                .font(.system(size: 10.5))
                if idx > 0 {
                  Button {
                    draftItems.swapAt(idx, idx - 1)
                  } label: { Image(systemName: "chevron.up") }
                }
                if idx < draftItems.count - 1 {
                  Button {
                    draftItems.swapAt(idx, idx + 1)
                  } label: { Image(systemName: "chevron.down") }
                }
                Button(role: .destructive) {
                  draftItems.remove(at: idx)
                } label: {
                  Image(systemName: "trash")
                }
              }
            }
          }
          .frame(height: 360)
        }

        // Right: utility widgets + live window strip + installed apps + URL
        VStack(alignment: .leading, spacing: 10) {
          Text("实用实时信息流与控制胶囊")
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(palette.textSecondary)

          HStack(spacing: 6) {
            widgetTogglePill(
              title: "+ Magpie 额度·路由",
              exists: draftItems.contains { $0.type == .magpie }
            ) {
              draftItems.append(DockShortcutItem(
                id: "sc-magpie-\(Int(Date().timeIntervalSince1970))",
                type: .magpie, label: "Magpie 路由·额度", expanded: true,
                appPath: "/Applications/magpie.app", bundleId: BundleID.magpie
              ))
            }
            widgetTogglePill(
              title: "+ FlClash 节点",
              exists: draftItems.contains { $0.type == .flclash }
            ) {
              draftItems.append(DockShortcutItem(
                id: "sc-flclash-\(Int(Date().timeIntervalSince1970))",
                type: .flclash, label: "FlClash 节点", expanded: true,
                appPath: "/Applications/FlClash.app", bundleId: BundleID.flclash
              ))
            }
            widgetTogglePill(
              title: "+ 算力·内存",
              exists: draftItems.contains { $0.type == .systemPulse }
            ) {
              draftItems.append(DockShortcutItem(
                id: "sc-pulse-\(Int(Date().timeIntervalSince1970))",
                type: .systemPulse, label: "算力·内存", expanded: true
              ))
            }
            widgetTogglePill(
              title: "+ 下载扇面",
              exists: draftItems.contains { $0.type == .downloads }
            ) {
              draftItems.append(DockShortcutItem(
                id: "sc-dl-\(Int(Date().timeIntervalSince1970))",
                type: .downloads, label: "下载", expanded: true,
                appPath: "/System/Library/CoreServices/Finder.app"
              ))
            }
          }

          Divider()

          Text("截取任意窗口局部实时状态条放入底座")
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(palette.textSecondary)

          HStack(spacing: 6) {
            Picker("窗口", selection: $cropEntityId) {
              ForEach(store.entities.filter { $0.windowCount > 0 }) { ent in
                Text(ent.name).tag(ent.id)
              }
            }
            .labelsHidden()
            .frame(width: 140)

            Picker("位置", selection: $cropPreset) {
              Text("底部状态条").tag("bottom")
              Text("顶部标题/进度").tag("top")
              Text("右侧信息流").tag("right")
            }
            .labelsHidden()
            .frame(width: 120)

            Button("+ 盯盘条") {
              guard let target = store.entities.first(where: { $0.id == cropEntityId }) else { return }
              let roi: CropROI = {
                switch cropPreset {
                case "top": return CropROI(x: 0.0, y: 0.0, width: 1.0, height: 0.18)
                case "right": return CropROI(x: 0.55, y: 0.10, width: 0.45, height: 0.80)
                default: return CropROI(x: 0.0, y: 0.82, width: 1.0, height: 0.18)
                }
              }()
              draftItems.append(
                DockShortcutItem(
                  id: "sc-crop-\(Int(Date().timeIntervalSince1970 * 1000))",
                  type: .appLiveCrop,
                  label: "\(target.name)·盯盘",
                  expanded: true,
                  appPath: target.appPath,
                  bundleId: target.bundleId,
                  entityId: target.id,
                  cropROI: roi
                )
              )
            }
          }

          Text("添加自定义网页或本机应用")
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(palette.textSecondary)

          HStack(spacing: 6) {
            TextField("名称", text: $linkLabel)
              .textFieldStyle(.roundedBorder)
              .frame(width: 90)
            TextField("https://...", text: $linkUrl)
              .textFieldStyle(.roundedBorder)
            Button("添加") {
              let name = linkLabel.trimmingCharacters(in: .whitespacesAndNewlines)
              let url = linkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
              guard !name.isEmpty, !url.isEmpty else { return }
              draftItems.append(
                DockShortcutItem(
                  id: "sc-url-\(Int(Date().timeIntervalSince1970 * 1000))",
                  type: .url,
                  label: name,
                  expanded: true,
                  url: url
                )
              )
              linkLabel = ""
              linkUrl = ""
            }
          }

          ScrollView {
            LazyVStack(spacing: 4) {
              ForEach(store.installedApps) { app in
                let already = draftItems.contains { $0.bundleId == app.bundleId && $0.type == .app }
                HStack(spacing: 8) {
                  RealAppIconView(appPath: app.appPath, bundleId: app.bundleId, fallbackName: app.name, size: 20, cornerRadius: 5)
                  Text(app.name)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                  Spacer()
                  Button(already ? "已添加" : "+ 加入") {
                    guard !already else { return }
                    let ent = store.entities.first { $0.bundleId == app.bundleId }
                    draftItems.append(
                      DockShortcutItem(
                        id: "sc-\(Int(Date().timeIntervalSince1970 * 1000))-\(app.name.prefix(4))",
                        type: .app,
                        label: app.name,
                        expanded: false,
                        appPath: app.appPath,
                        bundleId: app.bundleId,
                        entityId: ent?.id
                      )
                    )
                  }
                  .disabled(already)
                  .font(.system(size: 10.5))
                }
                .padding(.vertical, 3)
              }
            }
          }
          .frame(height: 155)
        }
      }
    }
    .padding(18)
    .frame(width: 780, height: 470)
    .onAppear {
      draftItems = store.shortcuts
      cropEntityId = store.entities.first(where: { $0.windowCount > 0 })?.id ?? ""
    }
  }

  private func widgetTogglePill(title: String, exists: Bool, action: @escaping () -> Void) -> some View {
    Button(exists ? "✓ \(title.dropFirst(2))" : title, action: action)
      .disabled(exists)
      .font(.system(size: 10.5, weight: .medium))
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .background(exists ? Color.primary.opacity(0.06) : Color.accentColor.opacity(0.16), in: Capsule())
      .buttonStyle(.plain)
  }
}

struct TaskDrawerView: View {
  @EnvironmentObject var store: MissionStore
  var width: CGFloat = 340
  @State private var titleInput = ""
  @State private var dirInput = AppPaths.projectRoot
  @State private var selectedAssigneeId = EntityID.antigravity
  @State private var dispatchNow = true

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let agentChoices = store.entities.filter { $0.kind == .agent }
    let selectedAgent = agentChoices.first(where: { $0.id == selectedAssigneeId }) ?? agentChoices.first

    VStack(spacing: 0) {
      HStack {
        Label("待办与任务派发", systemImage: "checklist")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundColor(palette.textPrimary)
        Spacer()
        Button {
          store.todosOpen = false
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(palette.textSecondary)
            .padding(6)
            .background(palette.inputBg, in: Circle())
        }
        .buttonStyle(.plain)
      }
      .padding(14)

      Divider().overlay(palette.rimBorder)

      VStack(alignment: .leading, spacing: 8) {
        TextField("输入待办目标…", text: $titleInput)
          .textFieldStyle(.plain)
          .font(.system(size: 12))
          .padding(8)
          .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))

        TextField("工作目录路径", text: $dirInput)
          .textFieldStyle(.plain)
          .font(.system(size: 11, design: .monospaced))
          .padding(8)
          .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))

        HStack {
          Picker("指派", selection: $selectedAssigneeId) {
            ForEach(agentChoices) { ag in
              Text(ag.name).tag(ag.id)
            }
          }
          .labelsHidden()
          .frame(maxWidth: 140)

          Toggle("立即执行", isOn: $dispatchNow)
            .font(.system(size: 11))

          Spacer()

          Button("+ 派发") {
            guard let assignee = selectedAgent else { return }
            store.addTodo(title: titleInput, projectDir: dirInput, assignee: assignee, dispatchNow: dispatchNow)
            titleInput = ""
          }
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundColor(palette.isDark ? Color.black : Color.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(palette.accent, in: Capsule())
          .buttonStyle(.plain)
          .disabled(titleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .padding(12)

      Divider().overlay(palette.rimBorder)

      ScrollView {
        LazyVStack(spacing: 8) {
          ForEach(store.todos) { todo in
            HStack(alignment: .top, spacing: 8) {
              Button {
                store.toggleTodo(todo.id)
              } label: {
                Image(systemName: todo.status == "done" ? "checkmark.circle.fill" : "circle")
                  .font(.system(size: 15))
                  .foregroundColor(todo.status == "done" ? palette.liveGreen : palette.accent)
              }
              .buttonStyle(.plain)

              VStack(alignment: .leading, spacing: 3) {
                Text(todo.title)
                  .font(.system(size: 12, weight: .medium))
                  .strikethrough(todo.status == "done")
                  .foregroundColor(todo.status == "done" ? palette.textMuted : palette.textPrimary)
                HStack(spacing: 6) {
                  Text(todo.assigneeName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(palette.accent)
                  Text("·")
                  Text(todo.createdAt)
                    .font(.system(size: 10))
                    .foregroundColor(palette.textMuted)
                }
                Text(todo.projectDir)
                  .font(.system(size: 9.5, design: .monospaced))
                  .foregroundColor(palette.textMuted)
                  .lineLimit(1)
              }

              Spacer()

              Button {
                store.deleteTodo(todo.id)
              } label: {
                Image(systemName: "trash")
                  .font(.system(size: 10.5))
                  .foregroundColor(palette.textMuted)
              }
              .buttonStyle(.plain)
            }
            .padding(10)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12))
          }
        }
        .padding(12)
      }
    }
    .frame(width: width)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .background(palette.panelBg, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(palette.rimBorder, lineWidth: 1)
    )
    .onAppear {
      if !agentChoices.contains(where: { $0.id == selectedAssigneeId }), let first = agentChoices.first {
        selectedAssigneeId = first.id
      }
    }
  }
}

struct CompanionDrawerView: View {
  @EnvironmentObject var store: MissionStore
  var width: CGFloat = 340

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let activeWb = store.workbenches.first(where: { $0.id == store.activeWorkbenchId }) ?? store.workbenches.first
    let hostChoices = store.entities.filter { $0.kind == .agent }
    let host = hostChoices.first(where: { $0.id == store.companionHostId }) ?? hostChoices.first

    VStack(spacing: 0) {
      HStack {
        Text(activeWb?.name ?? "伴生工作台")
          .font(.system(size: 13.5, weight: .semibold))
          .foregroundColor(palette.textPrimary)
        Spacer()
        Button {
          store.activeWorkbenchId = nil
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(palette.textSecondary)
            .padding(6)
            .background(palette.inputBg, in: Circle())
        }
        .buttonStyle(.plain)
      }
      .padding(14)

      // Workbench tabs
      HStack(spacing: 6) {
        ForEach(store.workbenches) { wb in
          let selected = wb.id == activeWb?.id
          Button {
            store.activeWorkbenchId = wb.id
          } label: {
            Text(wb.name)
              .font(.system(size: 11, weight: selected ? .semibold : .regular))
              .foregroundColor(selected ? (palette.isDark ? Color.black : Color.white) : palette.textSecondary)
              .padding(.horizontal, 9)
              .padding(.vertical, 5)
              .background(Capsule().fill(selected ? palette.accent : palette.inputBg))
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 12)
      .padding(.bottom, 10)

      Divider().overlay(palette.rimBorder)

      // Host binding picker
      HStack {
        Text("绑定宿主：")
          .font(.system(size: 11))
          .foregroundColor(palette.textSecondary)
        Picker("宿主", selection: Binding(
          get: { store.companionHostId },
          set: { store.bindCompanionHost($0) }
        )) {
          ForEach(hostChoices) { ag in
            Text(ag.name).tag(ag.id)
          }
        }
        .labelsHidden()
        Spacer()
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)

      Divider().overlay(palette.rimBorder)

      if let wb = activeWb {
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            Text(wb.subtitle)
              .font(.system(size: 11))
              .foregroundColor(palette.textMuted)

            ForEach(wb.items) { item in
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(item.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(palette.textPrimary)
                  Spacer()
                  Text(item.tag)
                    .font(.system(size: 10))
                    .foregroundColor(palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accentSoft, in: Capsule())
                }
                Text(item.subtitle)
                  .font(.system(size: 11))
                  .foregroundColor(palette.textSecondary)

                HStack {
                  Spacer()
                  Button {
                    if let target = host {
                      store.sendMessage(to: target, text: item.payloadText)
                    }
                  } label: {
                    Label("仅手动派发到 \(host?.name ?? "宿主")", systemImage: "paperplane")
                      .font(.system(size: 11, weight: .medium))
                      .foregroundColor(palette.isDark ? Color.black : Color.white)
                      .padding(.horizontal, 10)
                      .padding(.vertical, 5)
                      .background(palette.accent, in: Capsule())
                  }
                  .buttonStyle(.plain)
                }
              }
              .padding(11)
              .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 14))
            }
          }
          .padding(12)
        }
      }
    }
    .frame(width: width)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .background(palette.panelBg, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .strokeBorder(palette.rimBorder, lineWidth: 1)
    )
  }
}
