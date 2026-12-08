import Cocoa
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// MARK: - BUG-047: Pure ID-Based Dock Customize Operations (Zero Index-Capture OOB)

enum DockCustomizeOps {
  static func toggleExpanded(items: inout [DockShortcutItem], id: String) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    items[idx].expanded.toggle()
  }

  static func move(items: inout [DockShortcutItem], id: String, delta: Int) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    let (target, overflow) = idx.addingReportingOverflow(delta)
    guard !overflow, items.indices.contains(target), target != idx else { return }
    items.insert(items.remove(at: idx), at: target)
  }

  static func remove(items: inout [DockShortcutItem], id: String) {
    guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
    items.remove(at: idx)
  }
}

struct PebbleDockView: View {
  @EnvironmentObject var store: MissionStore
  @State private var downloadsOpen = false; @State private var gatewayOpen = false
  @State private var magpieOpen = false; @State private var flclashOpen = false
  @State private var pulseOpen = false; @State private var portInput = ""

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    HStack(spacing: 6) {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 6) { ForEach(store.shortcuts) { dockCard($0, palette: palette) } }.padding(.horizontal, 2)
      }
      Button { store.setDockCustomizeOpen(true) } label: {
        Label("自定义", systemImage: "slider.horizontal.3").font(.system(size: 11, weight: .medium)).foregroundColor(palette.textPrimary)
          .modifier(WidgetChip(palette: palette, tint: palette.textSecondary, height: 40))
      }.buttonStyle(.plain).help("自定义顶栏状态卡片")
    }
  }

  @ViewBuilder
  private func dockCard(_ item: DockShortcutItem, palette: StagePalette) -> some View {
    switch item.type {
    case .magpie: magpieCard(item, palette)
    case .flclash: flclashCard(item, palette)
    case .systemPulse: systemPulseCard(item, palette)
    case .appLiveCrop: AppLiveCropDockChip(item: item, palette: palette, captureService: store.captureService)
    case .downloads: downloadsCard(item, palette)
    case .gateway: gatewayCard(item, palette)
    case .url:
      Button { if let raw = item.url, let u = URL(string: raw) { NSWorkspace.shared.open(u) } } label: {
        HStack(spacing: 6) {
          Image(systemName: "globe").font(.system(size: 14, weight: .semibold)).foregroundColor(palette.accent)
          if item.expanded { Text(item.label).font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.textPrimary).lineLimit(1) }
        }.padding(.horizontal, 7).modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
      }.buttonStyle(.plain).help(item.url ?? item.label)
    case .app:
      let ent = store.entities.first { $0.id == item.entityId || ($0.bundleId == item.bundleId && item.bundleId != nil) }
      Button {
        if let ent { store.selectEntity(ent.id); if store.viewMode == .spatial { store.enterTrueWindowStage(ent.id) } }
        else if let bid = item.bundleId { AppBundleLocator.openOrActivate(bundleId: bid, fallbackPath: item.appPath) }
        else if let path = item.appPath { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init()) }
      } label: {
        HStack(spacing: 7) {
          RealAppIconView(appPath: item.appPath ?? ent?.appPath, bundleId: item.bundleId ?? ent?.bundleId, fallbackName: item.label, size: 24, cornerRadius: 7)
          if item.expanded {
            VStack(alignment: .leading, spacing: 1) {
              Text(item.label).font(.system(size: 11.5, weight: .semibold)).foregroundColor(palette.textPrimary)
              if let sum = ent?.summary { Text(sum).font(.system(size: 9.5)).foregroundColor(palette.textSecondary).lineLimit(1).frame(maxWidth: 110, alignment: .leading) }
            }
          }
        }.modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
      }.buttonStyle(.plain).help(item.label)
    }
  }

  private func magpieCard(_ item: DockShortcutItem, _ palette: StagePalette) -> some View {
    let mp = store.widgetsTelemetry.magpie, topQ = mp.quotas.first(where: { !$0.isRateLimited }) ?? mp.quotas.first
    let totalTok = mp.inTokens + mp.outTokens + mp.cacheReadTokens
    return Button { magpieOpen.toggle() } label: {
      HStack(spacing: 8) {
        ZStack(alignment: .bottomTrailing) {
          RealAppIconView(appPath: item.appPath ?? AppBundleLocator.appPath(bundleId: BundleID.magpie), bundleId: BundleID.magpie, fallbackName: "Magpie", size: 23, cornerRadius: 6.5)
          Circle().fill(mp.online ? palette.liveGreen : Color.red.opacity(0.85)).frame(width: 7, height: 7).overlay(Circle().stroke(palette.canvasTop, lineWidth: 1)).offset(x: 2, y: 2)
        }
        if item.expanded {
          VStack(alignment: .leading, spacing: 0.5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
              let pct = topQ.map { StageViewMath.clampedPercent(100 - $0.usedPercent) }
              Text(pct.map { "\($0)%" } ?? "\(mp.todayRequests)").font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundColor((pct ?? 100) <= 15 ? palette.urgentAmber : palette.textPrimary)
              if mp.rateLimitedCount > 0 { Text("429×\(mp.rateLimitedCount)").stagePill(fg: .white, bg: palette.urgentAmber, size: 8.5, weight: .bold, hPad: 4, vPad: 0.5) }
            }
            Text(topQ.map { "\($0.name) 余量 · 今日 \(mp.todayRequests) 次" } ?? "Magpie 今日请求").font(.system(size: 9.5)).foregroundColor(palette.textSecondary).lineLimit(1).frame(maxWidth: 128, alignment: .leading)
          }.help(mp.routes.first.map { "最近路由：\($0.agent) → \($0.model) · \(formatTokenCount(totalTok)) tok" } ?? "Magpie 网关")
        } else {
          VStack(alignment: .leading, spacing: 1) {
            Text("\(mp.todayRequests)req").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(palette.textPrimary)
            if let q = topQ { Text("\(StageViewMath.clampedPercent(100 - q.usedPercent))%").font(.system(size: 9, design: .monospaced)).foregroundColor(palette.accent) }
          }
        }
      }.modifier(WidgetChip(palette: palette, tint: mp.online ? palette.accent : .red, height: 40))
    }.buttonStyle(.plain).help("查看 Magpie 渠道额度、用量与实时路由流").popover(isPresented: $magpieOpen) { MagpieTelemetryPopover().environmentObject(store) }
  }

  private func flclashCard(_ item: DockShortcutItem, _ palette: StagePalette) -> some View {
    let fc = store.widgetsTelemetry.flclash, online = fc.running || fc.tcpLatencyMs > 0
    let text = !online ? "离线" : (fc.proxyDelayMs.map { "\($0)ms" } ?? ":\(fc.mixedPort)")
    let color: Color = !online ? .red.opacity(0.85) : ((fc.proxyDelayMs ?? 0) > 600 ? palette.urgentAmber : palette.liveGreen)
    return Button { flclashOpen.toggle() } label: {
      MetricDockCard(palette: palette, tint: color, primary: text, primaryColor: color,
                     primaryBadge: item.expanded ? clashModeLabel(fc.mode) : nil,
                     secondary: item.expanded ? fc.primaryNode : "代理 · \(clashModeLabel(fc.mode))",
                     secondaryMaxWidth: item.expanded ? 104 : nil) {
        RealAppIconView(appPath: item.appPath ?? AppBundleLocator.appPath(bundleId: BundleID.flclash), bundleId: BundleID.flclash, fallbackName: "FlClash", size: 22, cornerRadius: 6)
      }
    }
    .buttonStyle(.plain).help("切换 FlClash 代理节点与出站模式")
    .popover(isPresented: $flclashOpen) { FlClashNodePopover(isPresented: $flclashOpen).environmentObject(store) }
  }

  private func systemPulseCard(_ item: DockShortcutItem, _ palette: StagePalette) -> some View {
    let p = store.widgetsTelemetry.systemPulse, memColor = p.memoryPercent >= 85 ? palette.urgentAmber : palette.liveGreen
    let totalGB = p.totalMemoryGB.isFinite ? Int(max(0, min(100_000, p.totalMemoryGB)).rounded()) : 0
    return Button { pulseOpen.toggle() } label: {
      HStack(spacing: 7) {
        if item.expanded {
          gaugePill(p.cpuPercent / 100, String(format: "%.0f%%", p.cpuPercent), "CPU", p.cpuPercent >= 85 ? palette.urgentAmber : palette.accent, palette)
          gaugePill(p.memoryPercent / 100, String(format: "%.0fG", p.usedMemoryGB), "内存", memColor, palette)
        } else {
          Image(systemName: "memorychip").font(.system(size: 13.5, weight: .semibold)).foregroundColor(palette.accent)
          Text(String(format: "%.0fG", p.usedMemoryGB)).font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundColor(memColor)
        }
      }.modifier(WidgetChip(palette: palette, tint: memColor, height: 40))
    }
    .buttonStyle(.plain).help("本机算力与 \(totalGB)G 内存压力实时监控")
    .popover(isPresented: $pulseOpen) {
      VStack(alignment: .leading, spacing: 8) {
        Text("本机算力与推理内存守护").font(.system(size: 12.5, weight: .semibold))
        HStack { Text("CPU 利用率"); Spacer(); Text(String(format: "%.1f %%", p.cpuPercent)).font(.system(.body, design: .monospaced)) }.font(.system(size: 11.5))
        HStack { Text("活跃 + 压缩内存"); Spacer(); Text(String(format: "%.2f / %.0f GB (%.0f%%)", p.usedMemoryGB, p.totalMemoryGB, p.memoryPercent)).font(.system(.body, design: .monospaced)) }.font(.system(size: 11.5))
        Text("当前压力：\(p.pressureLabel)（运行本地大模型时建议保留至少 3GB 可用内存）").font(.system(size: 10.5)).foregroundColor(.secondary)
      }.padding(14).frame(width: 290)
    }
  }

  private func gaugePill(_ frac: Double, _ text: String, _ cap: String, _ color: Color, _ palette: StagePalette) -> some View {
    HStack(spacing: 5) {
      QuotaRingView(fraction: frac, color: color, diameter: 20, lineWidth: 3)
      VStack(alignment: .leading, spacing: 0.5) {
        Text(text).font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit().foregroundColor(palette.textPrimary)
        Text(cap).font(.system(size: 9.5)).foregroundColor(palette.textSecondary)
      }.fixedSize()
    }
  }

  private func downloadsCard(_ item: DockShortcutItem, _ palette: StagePalette) -> some View {
    let imgs = store.downloads.filter(\.isImage).prefix(3)
    return Button { downloadsOpen.toggle() } label: {
      HStack(spacing: 8) {
        ZStack {
          if imgs.isEmpty { Image(systemName: "photo.stack").font(.system(size: 14, weight: .semibold)).foregroundColor(palette.accent) }
          else {
            ForEach(Array(imgs.enumerated()), id: \.element.id) { idx, file in
              DownloadThumbnailView(filePath: file.path).frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.white.opacity(0.65), lineWidth: 1))
                .rotationEffect(.degrees(Double(idx - 1) * 7)).offset(x: CGFloat(idx - 1) * 6)
            }
          }
        }.frame(width: 38, height: 28)
        if item.expanded {
          VStack(alignment: .leading, spacing: 0.5) {
            Text("\(store.downloads.count)").font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit().foregroundColor(palette.textPrimary)
            Text("\(item.label) · 可拖").font(.system(size: 9.5)).foregroundColor(palette.textSecondary).lineLimit(1)
          }
        }
      }.modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
    }
    .buttonStyle(.plain)
    .popover(isPresented: $downloadsOpen) { DownloadsPopoverView(isPresented: $downloadsOpen).environmentObject(store) }
  }

  private func gatewayCard(_ item: DockShortcutItem, _ palette: StagePalette) -> some View {
    Button { portInput = String(store.gateway.port); gatewayOpen.toggle() } label: {
      if item.expanded {
        MetricDockCard(palette: palette, tint: store.gateway.online ? palette.liveGreen : .red,
                       primary: store.gateway.online ? "\(store.gateway.latencyMs)ms" : "离线",
                       secondary: store.gateway.engineLabel, secondaryMaxWidth: 110) {
          Circle().fill(store.gateway.online ? palette.liveGreen : Color.red.opacity(0.8)).frame(width: 7, height: 7)
        }
      } else {
        HStack(spacing: 8) {
          Circle().fill(store.gateway.online ? palette.liveGreen : Color.red.opacity(0.8)).frame(width: 7, height: 7)
          Text(":\(store.gateway.port)").font(.system(size: 11, design: .monospaced)).foregroundColor(palette.textPrimary)
        }.modifier(WidgetChip(palette: palette, tint: store.gateway.online ? palette.liveGreen : .red, height: 40))
      }
    }
    .buttonStyle(.plain)
    .popover(isPresented: $gatewayOpen) {
      VStack(alignment: .leading, spacing: 10) {
        Text("本地网络网关端口检测").font(.system(size: 12.5, weight: .semibold))
        HStack {
          TextField("端口号 (如 7890)", text: $portInput).textFieldStyle(.roundedBorder).frame(width: 120)
          Button("应用") { if let port = Int(portInput) { store.setGatewayPort(port); gatewayOpen = false } }.buttonStyle(.borderedProminent)
        }
      }.padding(14)
    }
  }
}

private struct AppLiveCropDockChip: View {
  @EnvironmentObject var store: MissionStore
  let item: DockShortcutItem; let palette: StagePalette
  @ObservedObject var captureService: LiveWindowCaptureService
  var body: some View {
    let ent = store.entities.first { $0.id == item.entityId || ($0.bundleId == item.bundleId && item.bundleId != nil) }
    Button {
      if let ent { store.selectEntity(ent.id); store.enterTrueWindowStage(ent.id) }
      else if let bid = item.bundleId { AppBundleLocator.openOrActivate(bundleId: bid, fallbackPath: item.appPath) }
    } label: {
      HStack(spacing: 6) {
        if let ent, ent.windowCount > 0 && captureService.hasNativeScreenAccess {
          LiveWindowSurfaceView(entity: ent, overrideROI: item.cropROI ?? CropROI(x: 0, y: 0.84, width: 1, height: 0.16), compact: true, cornerRadius: 6)
            .frame(width: item.expanded ? 140 : 62, height: 28)
        } else {
          RealAppIconView(appPath: item.appPath ?? ent?.appPath, bundleId: item.bundleId ?? ent?.bundleId, fallbackName: item.label, size: 22, cornerRadius: 6)
        }
        if item.expanded {
          VStack(alignment: .leading, spacing: 1) {
            Text(item.label).font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
            Text("实时状态条").font(.system(size: 9)).foregroundColor(palette.accent)
          }
        }
      }.modifier(WidgetChip(palette: palette, tint: palette.accent, height: 40))
    }.buttonStyle(.plain).help("盯盘窗口局部实时状态条：\(item.label)")
  }
}

struct WidgetChip: ViewModifier {
  let palette: StagePalette; var tint: Color; var height: CGFloat = 40
  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    content.padding(.horizontal, 9).frame(height: height)
      .background(LinearGradient(colors: [tint.opacity(palette.isDark ? 0.16 : 0.12), .clear], startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
      .background(palette.inputBg, in: shape)
      .overlay(shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(palette.isDark ? 0.14 : 0.7), palette.rimBorder], startPoint: .top, endPoint: .bottom), lineWidth: 1))
      .contentShape(shape)
  }
}

private enum DownloadThumbnailCache {
  private static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 64; return c }()
  @MainActor static func cached(for path: String) -> NSImage? { cache.object(forKey: path as NSString) }
  @MainActor static func store(_ img: NSImage, for path: String) { cache.setObject(img, forKey: path as NSString) }
  static func decode(path: String) async -> NSImage? {
    await Task.detached(priority: .utility) {
      guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
      let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 160, kCGImageSourceShouldCacheImmediately: true]
      guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
      return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }.value
  }
}

private struct DownloadThumbnailView: View {
  let filePath: String; @State private var thumb: NSImage? = nil
  var body: some View {
    Group {
      if let img = thumb ?? DownloadThumbnailCache.cached(for: filePath) { Image(nsImage: img).resizable().aspectRatio(contentMode: .fill) }
      else { Color.gray.opacity(0.25) }
    }.task(id: filePath) {
      if let hit = DownloadThumbnailCache.cached(for: filePath) { thumb = hit }
      else if let img = await DownloadThumbnailCache.decode(path: filePath) { DownloadThumbnailCache.store(img, for: filePath); thumb = img }
    }
  }
}

private struct DownloadsPopoverView: View {
  @EnvironmentObject var store: MissionStore
  @Binding var isPresented: Bool
  @State private var sendingFile: DownloadFile? = nil

  var body: some View {
    if let file = sendingFile {
      SendToTargetPanel(payload: SendPayload(filePath: file.path, image: nil, text: nil, title: file.name),
                        onDone: { sendingFile = nil; isPresented = false }, onBack: { sendingFile = nil })
    } else {
      VStack(alignment: .leading, spacing: 10) {
        PopoverHeader(title: "最近下载（可直拖进窗口卡片）") {
          Button("打开访达") { NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")) }.font(.system(size: 11))
        }
        ScrollView {
          LazyVStack(spacing: 6) {
            ForEach(store.downloads.prefix(12)) { file in
              HStack(spacing: 8) {
                if file.isImage { DownloadThumbnailView(filePath: file.path).frame(width: 30, height: 30).clipShape(RoundedRectangle(cornerRadius: 6)) }
                else { Image(systemName: "doc.fill").font(.system(size: 16)).frame(width: 30, height: 30) }
                VStack(alignment: .leading, spacing: 1) {
                  Text(file.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                  Text(formatByteSize(file.sizeBytes)).font(.system(size: 10)).foregroundColor(.secondary)
                }
                Spacer(); Button("发往…") { sendingFile = file }.font(.system(size: 10.5))
              }
              .padding(6).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
              .onDrag { NSItemProvider(object: URL(fileURLWithPath: file.path) as NSURL) }
            }
          }
        }.frame(width: 340, height: 280)
      }.padding(14)
    }
  }
}

private func formatTokenCount(_ count: Int) -> String {
  count >= 1_000_000 ? String(format: "%.1fM", Double(count) / 1e6) : (count >= 1_000 ? String(format: "%.1fK", Double(count) / 1e3) : "\(count)")
}

private func clashModeLabel(_ mode: String) -> String {
  switch mode.lowercased() { case "global": return "全局"; case "direct": return "直连"; default: return "规则" }
}

private struct MagpieTelemetryPopover: View {
  @EnvironmentObject var store: MissionStore
  var body: some View {
    let mp = store.widgetsTelemetry.magpie, palette = StagePalette(theme: store.theme)
    VStack(alignment: .leading, spacing: 11) {
      PopoverHeader(title: "Magpie 额度 · 用量 · 实时路由", badge: (mp.online ? "在线 v\(mp.version)" : "未运行", mp.online ? palette.liveGreen : .red),
                    subtitle: "今日 \(mp.todayRequests) 次调用 · 均值 \(mp.avgLatencyMs)ms · 限流 \(mp.rateLimitedCount) 次", appBundleId: BundleID.magpie, fallbackName: "Magpie") {
        Button("刷新") { Task { await store.refreshTelemetry(forcePing: false) } }.font(.system(size: 11))
      }
      HStack(spacing: 10) {
        ForEach([("输入", formatTokenCount(mp.inTokens), palette.accent), ("输出", formatTokenCount(mp.outTokens), palette.liveGreen), ("缓存命中", formatTokenCount(mp.cacheReadTokens), Color.cyan)], id: \.0) { label, val, col in
          HStack(spacing: 5) { Circle().fill(col).frame(width: 6, height: 6); Text(label).font(.system(size: 10.5)).foregroundColor(.secondary); Text(val).font(.system(size: 11.5, weight: .semibold, design: .monospaced)) }
            .padding(.horizontal, 9).padding(.vertical, 5).background(Color.primary.opacity(0.05), in: Capsule())
        }
      }
      Divider()
      Text("各渠道活跃额度余量").font(.system(size: 11.5, weight: .semibold)).foregroundColor(.secondary)
      ScrollView {
        VStack(spacing: 7) {
          if mp.quotas.isEmpty {
            Text("暂未发现 Magpie 渠道额度数据 (~/.config/magpie/quotas.json)").font(.system(size: 11)).foregroundColor(.secondary)
          } else {
            ForEach(mp.quotas) { q in
              let remain = max(0, 100 - q.usedPercent)
              VStack(alignment: .leading, spacing: 4) {
                HStack {
                  Text(q.name).font(.system(size: 11.5, weight: .semibold))
                  if !q.user.isEmpty { Text(q.user).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1) }
                  Spacer()
                  if q.isRateLimited { Text("已触顶/限流").stagePill(fg: .white, bg: palette.urgentAmber, size: 9.5, weight: .bold, hPad: 5, vPad: 1) }
                  else { Text(q.displayText).font(.system(size: 10.5, design: .monospaced)).foregroundColor(.secondary) }
                }
                GeometryReader { g in
                  ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.09))
                    Capsule().fill(q.isRateLimited ? palette.urgentAmber : (remain < 20 ? Color.orange : palette.liveGreen))
                      .frame(width: max(4, g.size.width * min(1, max(0, q.usedPercent.isFinite ? q.usedPercent / 100 : 0))))
                  }
                }.frame(height: 4)
              }.padding(7).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            }
          }
        }
      }.frame(maxHeight: 155)
      Divider()
      Text("实时路由信息流（最近 \(mp.routes.count) 条）").font(.system(size: 11.5, weight: .semibold)).foregroundColor(.secondary)
      ScrollView {
        LazyVStack(spacing: 4) {
          ForEach(mp.routes) { r in
            HStack(spacing: 7) {
              Text(r.timeLabel).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
              Text(r.agent).font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.accent).frame(width: 48, alignment: .leading).lineLimit(1)
              Text("\(r.model) @ \(r.provider)").font(.system(size: 10.5, design: .monospaced)).lineLimit(1); Spacer()
              Text(r.status > 0 ? "\(r.status)" : "RUN").font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundColor(r.status >= 400 ? palette.urgentAmber : (r.status == 200 ? palette.liveGreen : .secondary))
              if r.latencyMs > 0 { Text("\(r.latencyMs)ms").font(.system(size: 9.5, design: .monospaced)).foregroundColor(.secondary) }
            }.padding(.horizontal, 6).padding(.vertical, 4).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
          }
        }
      }.frame(maxHeight: 155)
    }.padding(14).frame(width: 440)
  }
}

private struct FlClashNodePopover: View {
  @EnvironmentObject var store: MissionStore
  @Binding var isPresented: Bool
  var body: some View {
    let fc = store.widgetsTelemetry.flclash, palette = StagePalette(theme: store.theme)
    VStack(alignment: .leading, spacing: 11) {
      PopoverHeader(title: "FlClash 节点实时切换", badge: (fc.running ? "运行中" : "已停止", fc.running ? palette.liveGreen : .red),
                    subtitle: "配置：\(fc.profileLabel) · 混合端口 :\(fc.mixedPort) · \(fc.proxyDelayMs.map { "代理实测 \($0)ms" } ?? "待测速")", appBundleId: BundleID.flclash, fallbackName: "FlClash") {
        Button("测速") { Task { await store.refreshTelemetry(forcePing: true) } }.font(.system(size: 11))
      }
      HStack(spacing: 6) {
        Text("出站模式：").font(.system(size: 11)).foregroundColor(.secondary)
        FlClashModeStrip(currentMode: fc.mode, palette: palette) { store.selectFlClashMode($0) }
      }
      Divider()
      if fc.groups.isEmpty {
        Text("未发现代理策略组，点击下方打开 FlClash 查看").font(.system(size: 11.5)).foregroundColor(.secondary)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            ForEach(fc.groups) { grp in
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(grp.name).font(.system(size: 12, weight: .semibold))
                  Text(grp.type).stagePill(fg: .secondary, bg: Color.primary.opacity(0.06), size: 9.5, design: .monospaced, hPad: 5, vPad: 1)
                  Spacer(); Text("当前：\(grp.selected)").font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.accent)
                }
                VStack(spacing: 4) {
                  ForEach(grp.proxies, id: \.self) { proxy in
                    let sel = (proxy == grp.selected)
                    Button { store.selectFlClashProxy(groupName: grp.name, proxyName: proxy) } label: {
                      HStack(spacing: 8) {
                        Image(systemName: sel ? "checkmark.circle.fill" : "circle").font(.system(size: 12)).foregroundColor(sel ? palette.liveGreen : .secondary)
                        Text(proxy).font(.system(size: 11.5, weight: sel ? .semibold : .regular)).lineLimit(1); Spacer()
                        if sel, let pd = fc.proxyDelayMs { Text("\(pd) ms").font(.system(size: 10, design: .monospaced)).foregroundColor(palette.liveGreen) }
                      }.padding(.horizontal, 9).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(sel ? palette.accentSoft : Color.primary.opacity(0.04)))
                    }.buttonStyle(.plain)
                  }
                }
              }
            }
          }
        }.frame(maxHeight: 240)
      }
      HStack {
        if !store.isAccessibilityAuthorized { Text("提示：开启辅助功能权限后可在底座直接静默切节点").font(.system(size: 10)).foregroundColor(palette.urgentAmber) }
        Spacer()
        Button("打开 FlClash 主窗口") { AppBundleLocator.openOrActivate(bundleId: BundleID.flclash); isPresented = false }.font(.system(size: 11))
      }
    }.padding(14).frame(width: 350)
  }
}

struct DockCustomizeSheet: View {
  @EnvironmentObject var store: MissionStore
  @State private var draftItems: [DockShortcutItem] = []
  @State private var linkLabel = ""; @State private var linkUrl = ""
  @State private var cropEntityId = ""; @State private var cropPreset = "bottom"

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("自定义底座信息流卡片与布局").font(.system(size: 15, weight: .semibold)).foregroundColor(palette.textPrimary); Spacer()
        Button("取消") { store.dockCustomizeOpen = false }
        Button("保存并落盘") { store.saveShortcuts(draftItems); store.dockCustomizeOpen = false }.buttonStyle(.borderedProminent)
      }
      HStack(alignment: .top, spacing: 14) {
        VStack(alignment: .leading, spacing: 8) {
          Text("当前底座顺序与尺寸 (1x1 / 2x1)").font(.system(size: 12, weight: .medium)).foregroundColor(palette.textSecondary)
          List {
            ForEach(draftItems) { item in
              HStack(spacing: 8) {
                Text(item.label).font(.system(size: 12, weight: .medium)); Spacer()
                Button(item.expanded ? "2x1" : "1x1") { DockCustomizeOps.toggleExpanded(items: &draftItems, id: item.id) }.font(.system(size: 10.5))
                if draftItems.first?.id != item.id { Button { DockCustomizeOps.move(items: &draftItems, id: item.id, delta: -1) } label: { Image(systemName: "chevron.up") } }
                if draftItems.last?.id != item.id { Button { DockCustomizeOps.move(items: &draftItems, id: item.id, delta: 1) } label: { Image(systemName: "chevron.down") } }
                Button(role: .destructive) { DockCustomizeOps.remove(items: &draftItems, id: item.id) } label: { Image(systemName: "trash") }
              }
            }
          }.frame(height: 360)
        }

        VStack(alignment: .leading, spacing: 10) {
          Text("实用实时信息流与控制胶囊").font(.system(size: 12, weight: .semibold)).foregroundColor(palette.textSecondary)
          HStack(spacing: 6) {
            widgetPill("+ Magpie 额度·路由", .magpie, label: "Magpie 路由·额度", bid: BundleID.magpie)
            widgetPill("+ FlClash 节点", .flclash, label: "FlClash 节点", bid: BundleID.flclash)
            widgetPill("+ 算力·内存", .systemPulse, label: "算力·内存", bid: nil)
            widgetPill("+ 下载扇面", .downloads, label: "下载", bid: "com.apple.finder")
          }
          Divider()
          Text("截取任意窗口局部实时状态条放入底座").font(.system(size: 12, weight: .medium)).foregroundColor(palette.textSecondary)
          HStack(spacing: 6) {
            Picker("窗口", selection: $cropEntityId) { ForEach(store.entities.filter { $0.windowCount > 0 }) { Text($0.name).tag($0.id) } }.labelsHidden().frame(width: 140)
            Picker("位置", selection: $cropPreset) { Text("底部状态条").tag("bottom"); Text("顶部标题/进度").tag("top"); Text("右侧信息流").tag("right") }.labelsHidden().frame(width: 120)
            Button("+ 盯盘条") {
              guard let t = store.entities.first(where: { $0.id == cropEntityId }) else { return }
              let roi = cropPreset == "top" ? CropROI(x: 0, y: 0, width: 1, height: 0.18) : (cropPreset == "right" ? CropROI(x: 0.55, y: 0.10, width: 0.45, height: 0.80) : CropROI(x: 0, y: 0.82, width: 1, height: 0.18))
              draftItems.append(DockShortcutItem(id: "sc-crop-\(UUID().uuidString.prefix(8))", type: .appLiveCrop, label: "\(t.name)·盯盘", expanded: true, appPath: t.appPath, bundleId: t.bundleId, entityId: t.id, cropROI: roi))
            }
          }
          Text("添加自定义网页或本机应用").font(.system(size: 12, weight: .medium)).foregroundColor(palette.textSecondary)
          HStack(spacing: 6) {
            TextField("名称", text: $linkLabel).textFieldStyle(.roundedBorder).frame(width: 90)
            TextField("https://...", text: $linkUrl).textFieldStyle(.roundedBorder)
            Button("添加") {
              let n = linkLabel.trimmingCharacters(in: .whitespacesAndNewlines), u = linkUrl.trimmingCharacters(in: .whitespacesAndNewlines)
              guard !n.isEmpty, !u.isEmpty else { return }
              draftItems.append(DockShortcutItem(id: "sc-url-\(UUID().uuidString.prefix(8))", type: .url, label: n, expanded: true, url: u))
              linkLabel = ""; linkUrl = ""
            }
          }
          ScrollView {
            LazyVStack(spacing: 4) {
              ForEach(store.installedApps) { app in
                let already = draftItems.contains { $0.bundleId == app.bundleId && $0.type == .app }
                HStack(spacing: 8) {
                  RealAppIconView(appPath: app.appPath, bundleId: app.bundleId, fallbackName: app.name, size: 20, cornerRadius: 5)
                  Text(app.name).font(.system(size: 11.5)).lineLimit(1); Spacer()
                  Button(already ? "已添加" : "+ 加入") {
                    guard !already else { return }
                    draftItems.append(DockShortcutItem(id: "sc-app-\(UUID().uuidString.prefix(8))", type: .app, label: app.name, expanded: false, appPath: app.appPath, bundleId: app.bundleId, entityId: store.entities.first { $0.bundleId == app.bundleId }?.id))
                  }.disabled(already).font(.system(size: 10.5))
                }.padding(.vertical, 3)
              }
            }
          }.frame(height: 155)
        }
      }
    }
    .padding(18).frame(width: 780, height: 470)
    .onAppear { draftItems = store.shortcuts; cropEntityId = store.entities.first(where: { $0.windowCount > 0 })?.id ?? "" }
  }

  private func widgetPill(_ title: String, _ type: DockShortcutItem.ItemType, label: String, bid: String?) -> some View {
    let exists = draftItems.contains { $0.type == type }
    return Button(exists ? "✓ \(title.dropFirst(2))" : title) {
      draftItems.append(DockShortcutItem(id: "sc-\(type.rawValue)-\(UUID().uuidString.prefix(8))", type: type, label: label, expanded: true,
                                         appPath: bid.flatMap { AppBundleLocator.appPath(bundleId: $0) }, bundleId: type == .downloads ? nil : bid))
    }.disabled(exists).stagePill(fg: .primary, bg: exists ? Color.primary.opacity(0.06) : Color.accentColor.opacity(0.16), size: 10.5, hPad: 8, vPad: 5).buttonStyle(.plain)
  }
}

struct TaskDrawerView: View {
  @EnvironmentObject var store: MissionStore
  var width: CGFloat = 340
  @State private var titleInput = ""; @State private var dirInput = AppPaths.projectRoot
  @State private var selectedAssigneeId = EntityID.antigravity; @State private var dispatchNow = true

  var body: some View {
    let palette = StagePalette(theme: store.theme), agents = store.entities.filter { $0.kind == .agent }
    let selected = agents.first(where: { $0.id == selectedAssigneeId }) ?? agents.first
    DrawerShell(palette: palette, width: width, title: "待办与任务派发", icon: "checklist", onClose: { store.todosOpen = false }) {
      VStack(alignment: .leading, spacing: 8) {
        TextField("输入待办目标…", text: $titleInput).textFieldStyle(.plain).font(.system(size: 12)).padding(8).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
        TextField("工作目录路径", text: $dirInput).textFieldStyle(.plain).font(.system(size: 11, design: .monospaced)).padding(8).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10))
        HStack {
          Picker("指派", selection: $selectedAssigneeId) { ForEach(agents) { Text($0.name).tag($0.id) } }.labelsHidden().frame(maxWidth: 140)
          Toggle("立即执行", isOn: $dispatchNow).font(.system(size: 11)); Spacer()
          Button("+ 派发") {
            guard let a = selected else { return }
            store.addTodo(title: titleInput, projectDir: dirInput, assignee: a, dispatchNow: dispatchNow); titleInput = ""
          }.stagePill(fg: palette.onAccent, bg: palette.accent, size: 11.5, weight: .semibold, hPad: 12, vPad: 6).buttonStyle(.plain)
            .disabled(titleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }.padding(12)
      Divider().overlay(palette.rimBorder)
      ScrollView {
        LazyVStack(spacing: 8) {
          ForEach(store.todos) { todo in
            let done = todo.status == "done"
            HStack(alignment: .top, spacing: 8) {
              Button { store.toggleTodo(todo.id) } label: { Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 15)).foregroundColor(done ? palette.liveGreen : palette.accent) }.buttonStyle(.plain)
              VStack(alignment: .leading, spacing: 3) {
                Text(todo.title).font(.system(size: 12, weight: .medium)).strikethrough(done).foregroundColor(done ? palette.textMuted : palette.textPrimary)
                HStack(spacing: 6) {
                  Text(todo.assigneeName).font(.system(size: 10.5, weight: .medium)).foregroundColor(palette.accent)
                  Text("·"); Text(todo.createdAt).font(.system(size: 10)).foregroundColor(palette.textMuted)
                }
                Text(todo.projectDir).font(.system(size: 9.5, design: .monospaced)).foregroundColor(palette.textMuted).lineLimit(1)
              }
              Spacer()
              Button { store.deleteTodo(todo.id) } label: { Image(systemName: "trash").font(.system(size: 10.5)).foregroundColor(palette.textMuted) }.buttonStyle(.plain)
            }.padding(10).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12))
          }
        }.padding(12)
      }
    }.onAppear { if !agents.contains(where: { $0.id == selectedAssigneeId }), let first = agents.first { selectedAssigneeId = first.id } }
  }
}

struct CompanionDrawerView: View {
  @EnvironmentObject var store: MissionStore
  var width: CGFloat = 340
  var body: some View {
    let palette = StagePalette(theme: store.theme), activeWb = store.workbenches.first(where: { $0.id == store.activeWorkbenchId }) ?? store.workbenches.first
    let hosts = store.entities.filter { $0.kind == .agent }, host = hosts.first(where: { $0.id == store.companionHostId }) ?? hosts.first
    DrawerShell(palette: palette, width: width, title: activeWb?.name ?? "伴生工作台", icon: "bookmark", onClose: { store.activeWorkbenchId = nil }) {
      HStack(spacing: 6) {
        ForEach(store.workbenches) { wb in
          let sel = wb.id == activeWb?.id
          Button(wb.name) { store.activeWorkbenchId = wb.id }.buttonStyle(.plain)
            .stagePill(fg: sel ? palette.onAccent : palette.textSecondary, bg: sel ? palette.accent : palette.inputBg, size: 11, weight: sel ? .semibold : .regular, hPad: 9, vPad: 5)
        }
      }.padding(.horizontal, 12).padding(.vertical, 9)
      Divider().overlay(palette.rimBorder)
      HStack {
        Text("绑定宿主：").font(.system(size: 11)).foregroundColor(palette.textSecondary)
        Picker("宿主", selection: Binding(get: { store.companionHostId }, set: { store.bindCompanionHost($0) })) { ForEach(hosts) { Text($0.name).tag($0.id) } }.labelsHidden()
        Spacer()
      }.padding(.horizontal, 12).padding(.vertical, 8)
      Divider().overlay(palette.rimBorder)
      if let wb = activeWb {
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            Text(wb.subtitle).font(.system(size: 11)).foregroundColor(palette.textMuted)
            ForEach(wb.items) { item in
              VStack(alignment: .leading, spacing: 6) {
                HStack {
                  Text(item.title).font(.system(size: 12.5, weight: .semibold)).foregroundColor(palette.textPrimary); Spacer()
                  Text(item.tag).stagePill(fg: palette.accent, bg: palette.accentSoft, size: 10, hPad: 6, vPad: 2)
                }
                Text(item.subtitle).font(.system(size: 11)).foregroundColor(palette.textSecondary)
                HStack {
                  Spacer()
                  Button { if let t = host { store.sendMessage(to: t, text: item.payloadText) } } label: {
                    Label("仅手动派发到 \(host?.name ?? "宿主")", systemImage: "paperplane").stagePill(fg: palette.onAccent, bg: palette.accent, size: 11, hPad: 10, vPad: 5)
                  }.buttonStyle(.plain)
                }
              }.padding(11).background(palette.inputBg, in: RoundedRectangle(cornerRadius: 14))
            }
          }.padding(12)
        }
      }
    }
  }
}
