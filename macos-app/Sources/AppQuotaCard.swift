import AppKit
import SwiftUI

struct AppQuotaCardView: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity
  var body: some View { AppQuotaCardContent(entity: entity, transcriptService: store.transcriptService) }
}

private struct AppQuotaCardContent: View {
  @EnvironmentObject var store: MissionStore; let entity: StageEntity; @ObservedObject var transcriptService: SessionTranscriptService
  @State private var selectedAccountId: String? = nil; @State private var showAll = false
  @State private var magpieInstalled = AppBundleLocator.cachedIsInstalled(bundleId: BundleID.magpie)
  @State private var refreshTask: Task<Void, Never>? = nil
  private func refreshAll(_ msg: String) {
    refreshTask?.cancel()
    refreshTask = Task { await store.refreshQuotaAccounts(force: true); if !Task.isCancelled { store.showToast(msg) } }
  }

  var body: some View {
    let p = StagePalette(theme: store.theme), bound = store.quotaProviderBindings[entity.baseId]
    let accounts = QuotaMatcher.matchEntityToQuota(QuotaEntityQuery(bundleId: entity.bundleId, processName: entity.processName, appName: entity.name, windowTitle: entity.windowTitle, boundProvider: bound), in: store.quotaAccounts)
    let account = accounts.first(where: { $0.id == selectedAccountId }) ?? accounts.first, summaries = QuotaMatcher.allProviderSummaries(in: store.quotaAccounts)
    let hasMagpie = magpieInstalled || store.quotaAccounts.contains { $0.source == "Magpie" }
    let session = transcriptService.snapshot(for: entity.id), hasSession = session?.turns.isEmpty == false
    if account != nil || hasSession || !summaries.isEmpty {
      VStack(alignment: .leading, spacing: 7) {
        if showAll && !summaries.isEmpty { allSubscriptionsView(summaries, bound: bound, hasMagpie: hasMagpie, p: p) }
        else if account != nil || hasSession {
          header(account: account, accounts: accounts, summaries: summaries, bound: bound, hasMagpie: hasMagpie, session: session, p: p)
          if let account {
            if !account.windows.isEmpty { rings(account, p: p) }
            if let bal = account.balance, !bal.isEmpty {
              HStack(spacing: 5) {
                Image(systemName: "creditcard").font(.system(size: 9)).foregroundColor(p.accent); Text(account.windows.isEmpty ? "当前余额" : "账户余额").font(.system(size: 9.5)).foregroundColor(p.textSecondary); Spacer()
                Text(bal).font(.system(size: account.windows.isEmpty ? 12 : 10, weight: .bold, design: .monospaced)).foregroundColor(bal.contains("-") ? p.dangerRed : p.textPrimary)
              }.padding(.horizontal, 7).padding(.vertical, account.windows.isEmpty ? 5 : 3).background(p.cardBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            if account.provider == "claude" && QuotaFormat.isStale(account.updatedAt) { Text(hasMagpie ? "打开 Claude 用量面板或在 Magpie 刷新可同步最新周期" : "打开 Claude 用量面板或刷新本地缓存可同步最新周期").font(.system(size: 8.5)).foregroundColor(p.textMuted).lineLimit(1) }
          }
          if let session, !session.turns.isEmpty {
            let asst = session.turns.filter { $0.role == .assistant }, tools = asst.reduce(0) { $0 + $1.toolCount }, model = asst.last(where: { !($0.modelLabel ?? "").isEmpty })?.modelLabel
            let parts = ["\(session.turns.count) 条", tools > 0 ? "工具 ×\(tools)" : nil, model.map(QuotaFormat.shortModel)].compactMap { $0 }
            HStack(spacing: 4) { Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 8.5)); Text(parts.joined(separator: " · ")).lineLimit(1) }.font(.system(size: 9, design: .monospaced)).foregroundColor(p.textSecondary)
          }
        } else {
          let now = Date(), txt = summaries.prefix(3).map { "\(QuotaMatcher.providerShortName(for: $0)) \(QuotaMatcher.headlineMetric(for: $0, now: now))" }.joined(separator: " · ")
          Button { withAnimation(StageMotion.quick) { showAll = true } } label: {
            HStack(spacing: 5) { Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 9.5, weight: .semibold)).foregroundColor(p.accent); Text(txt).font(.system(size: 9.5, weight: .medium, design: .monospaced)).foregroundColor(p.textSecondary).lineLimit(1); Spacer(minLength: 2); Image(systemName: "chevron.up").font(.system(size: 8.5, weight: .semibold)).foregroundColor(p.textMuted) }.contentShape(Rectangle())
          }.buttonStyle(.plain).help("展开全部 \(summaries.count) 个订阅额度")
        }
      }.padding(.horizontal, 9).padding(.vertical, (account == nil && !hasSession && !showAll) ? 6 : 8).stageSurface(palette: p, radius: 14, fill: p.cardBg, material: true)
        .onChange(of: entity.id) { _, _ in selectedAccountId = nil; showAll = false }
        .task { magpieInstalled = await AppBundleLocator.prewarmInstalledAsync(bundleId: BundleID.magpie) }
        .onDisappear { refreshTask?.cancel(); refreshTask = nil }
    }
  }

  private func header(account: QuotaAccountInfo?, accounts: [QuotaAccountInfo], summaries: [QuotaAccountInfo], bound: String?, hasMagpie: Bool, session: EntitySessionSnapshot?, p: StagePalette) -> some View {
    HStack(spacing: 4.5) {
      RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 15, cornerRadius: 4)
      Text(bound != nil ? (account.map { QuotaMatcher.providerShortName(for: $0) } ?? entity.name) : entity.name).font(.system(size: 11, weight: .semibold)).foregroundColor(p.textPrimary).lineLimit(1).layoutPriority(2)
      if let plan = account?.plan, !plan.isEmpty { Text((plan.split(separator: " ").last.map(String.init) ?? plan).capitalized).stagePill(fg: p.accent, bg: p.accentSoft, size: 8, weight: .bold, hPad: 4, vPad: 0.5).lineLimit(1).frame(maxWidth: 50, alignment: .leading).help(plan) }
      else if let account, account.source != "Magpie" { Text(account.source.contains("实时") ? "实时" : "本地").stagePill(fg: p.liveGreen, bg: p.liveGreen.opacity(0.14), size: 8, weight: .bold, hPad: 4, vPad: 0.5).help("直接读取：\(account.source)") }
      if let account { accountMenu(account, accounts: accounts, summaries: summaries, bound: bound, p: p) }
      Spacer(minLength: 2)
      if !summaries.isEmpty { StageIconBtn(icon: "square.grid.2x2", help: "查看全部订阅 / 绑定服务商", palette: p, size: 18) { withAnimation(StageMotion.quick) { showAll = true } } }
      if let reply = session?.turns.last(where: { $0.role == .assistant })?.text, !reply.isEmpty { StageIconBtn(icon: "doc.on.doc", help: "复制最后一条回复", palette: p, size: 18) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(reply, forType: .string); store.showToast("已复制 \(entity.name) 的最后一条回复") } }
      if let account {
        StageIconBtn(icon: "arrow.clockwise", help: "刷新本地额度缓存（\(account.source)）", palette: p, size: 18) { refreshAll("已刷新本地订阅额度") }
        if hasMagpie && (account.source == "Magpie" || (account.provider == "claude" && QuotaFormat.isStale(account.updatedAt))) { StageIconBtn(icon: "gauge.with.dots.needle.33percent", help: "打开 Magpie 查看或刷新额度", palette: p, size: 18) { AppBundleLocator.openOrActivate(bundleId: BundleID.magpie) } }
      }
    }
  }

  @ViewBuilder
  private func accountMenu(_ account: QuotaAccountInfo, accounts: [QuotaAccountInfo], summaries: [QuotaAccountInfo], bound: String?, p: StagePalette) -> some View {
    let stale = QuotaFormat.isStale(account.updatedAt), who = QuotaFormat.maskedUser(account.user.isEmpty ? account.name : account.user)
    let hasItems = accounts.count > 1 || !summaries.isEmpty
    if hasItems {
      Menu {
        if accounts.count > 1 { Section("切换账号") { ForEach(accounts) { a in Button("\(a.isActiveAccount ? "✓ 当前 · " : "")\(QuotaFormat.maskedUser(a.user.isEmpty ? a.name : a.user)) · \(a.source)") { selectedAccountId = a.id } } } }
        if !summaries.isEmpty { Menu("绑定其它订阅到 \(entity.name)") {
          if bound != nil { Button("恢复自动匹配") { selectedAccountId = nil; store.setQuotaProviderBinding(for: entity.baseId, provider: nil) }; Divider() }
          ForEach(summaries) { s in Button("\(bound?.caseInsensitiveCompare(s.provider) == .orderedSame ? "✓ " : "")\(QuotaMatcher.providerDisplayName(for: s))（\(QuotaMatcher.headlineMetric(for: s))）") { selectedAccountId = nil; store.setQuotaProviderBinding(for: entity.baseId, provider: s.provider) } }
        } }
      } label: { Text(QuotaFormat.ageShort(account.updatedAt) + " ▾").font(.system(size: 9)).foregroundColor(stale ? p.urgentAmber : (account.source == "Magpie" ? p.textMuted : p.liveGreen)).lineLimit(1) }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().layoutPriority(1).help("\(who) · \(account.source) · \(QuotaFormat.ageText(account.updatedAt))")
    } else {
      Text(QuotaFormat.ageShort(account.updatedAt)).font(.system(size: 9)).foregroundColor(stale ? p.urgentAmber : (account.source == "Magpie" ? p.textMuted : p.liveGreen)).lineLimit(1).fixedSize().layoutPriority(1).help("\(who) · \(account.source) · \(QuotaFormat.ageText(account.updatedAt))")
    }
  }

  private func allSubscriptionsView(_ summaries: [QuotaAccountInfo], bound: String?, hasMagpie: Bool, p: StagePalette) -> some View {
    let now = Date()
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 5) {
        Image(systemName: "square.grid.2x2").font(.system(size: 9.5, weight: .semibold)).foregroundColor(p.accent); Text("全部订阅（\(summaries.count)）").font(.system(size: 10.5, weight: .semibold)).foregroundColor(p.textPrimary); Spacer()
        StageIconBtn(icon: "folder", help: "打开 quotas.d 目录", palette: p, size: 18) { store.openCustomQuotasDirectory() }
        StageIconBtn(icon: "arrow.clockwise", help: "刷新全部本地额度", palette: p, size: 18) { refreshAll("已刷新全部本地订阅额度") }
        if hasMagpie { StageIconBtn(icon: "gauge.with.dots.needle.33percent", help: "打开 Magpie", palette: p, size: 18) { AppBundleLocator.openOrActivate(bundleId: BundleID.magpie) } }
        StageIconBtn(icon: "chevron.down", help: "收起", palette: p, size: 18) { withAnimation(StageMotion.quick) { showAll = false } }
      }
      ScrollView(.vertical, showsIndicators: false) { VStack(spacing: 3.5) { ForEach(summaries) { acc in
        let stale = QuotaFormat.isStale(acc.updatedAt, now: now), metric = QuotaMatcher.headlineMetric(for: acc, now: now), isBound = bound?.caseInsensitiveCompare(acc.provider) == .orderedSame
        let mc: Color = acc.windows.first(where: { !$0.isExpired(updatedAt: acc.updatedAt, now: now) }).map { $0.remainingPercent < 15 ? p.dangerRed : ($0.remainingPercent < 40 ? p.urgentAmber : p.liveGreen) } ?? (metric.contains("-") ? p.dangerRed : p.textMuted)
        HStack(spacing: 5) {
          Circle().fill(stale ? p.urgentAmber.opacity(0.6) : p.liveGreen).frame(width: 5, height: 5)
          Text(QuotaMatcher.providerDisplayName(for: acc)).font(.system(size: 10, weight: (acc.isActiveAccount || isBound) ? .semibold : .medium)).foregroundColor(p.textPrimary).lineLimit(1)
          Spacer(minLength: 2)
          Text(metric).font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(mc)
          Text(QuotaFormat.ageShort(acc.updatedAt, now: now)).font(.system(size: 8, design: .monospaced)).foregroundColor(p.textMuted).frame(width: 26, alignment: .trailing)
          Button {
            store.setQuotaProviderBinding(for: entity.baseId, provider: isBound ? nil : acc.provider)
            selectedAccountId = nil
            withAnimation(StageMotion.quick) { showAll = false }
          } label: {
            Text(isBound ? "已绑" : "绑定").stagePill(fg: isBound ? p.onAccent : p.accent, bg: isBound ? p.accent : p.accentSoft, size: 8, weight: .semibold, hPad: 5, vPad: 1.5)
          }.buttonStyle(.plain).help(isBound ? "解除与「\(entity.name)」的绑定" : "将此订阅绑定到「\(entity.name)」")
        }.padding(.horizontal, 6).padding(.vertical, 3.5).background(isBound ? p.accentSoft : p.cardBg.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
      } } }.frame(maxHeight: 168)
    }
  }

  private func rings(_ account: QuotaAccountInfo, p: StagePalette) -> some View {
    let stale = QuotaFormat.isStale(account.updatedAt), shown = Array(account.windows.prefix(8)), now = Date(), cols = max(1, shown.count <= 5 ? shown.count : (shown.count + 1) / 2)
    return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: cols), alignment: .center, spacing: 6) { ForEach(shown) { w in
      let exp = w.isExpired(updatedAt: account.updatedAt, now: now), pct = StageViewMath.clampedPercent(w.remainingPercent), color: Color = exp ? p.textMuted.opacity(0.45) : (pct < 15 ? p.dangerRed : (pct < 40 ? p.urgentAmber : p.liveGreen)), reset = (stale || exp) ? nil : QuotaFormat.shortReset(w.resetsAt, now: now)
      VStack(spacing: 2) {
        QuotaRingView(fraction: Double(pct) / 100.0, color: color, dashed: exp, centerText: exp ? "--" : "\(pct)", centerColor: exp ? p.textMuted : p.textPrimary)
        Text(QuotaFormat.shortLabel(w)).font(.system(size: 8.5, weight: .medium)).foregroundColor(p.textSecondary).lineLimit(1)
        if exp { Text("已重置").font(.system(size: 7.5)).foregroundColor(p.textMuted).lineLimit(1) } else if let reset { Text(reset).font(.system(size: 8, design: .monospaced)).foregroundColor(p.textMuted).lineLimit(1) }
      }.frame(maxWidth: .infinity).opacity(exp ? 0.65 : (stale ? 0.58 : 1))
    } }
  }
}
