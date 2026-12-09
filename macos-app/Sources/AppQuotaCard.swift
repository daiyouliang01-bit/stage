import AppKit
import SwiftUI

struct AppQuotaCardView: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  var body: some View { AppQuotaCardContent(entity: entity, transcriptService: store.transcriptService) }
}

private struct AppQuotaCardContent: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  @ObservedObject var transcriptService: SessionTranscriptService
  @State private var selectedAccountId: String? = nil; @State private var showAll = false

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let bound = store.quotaProviderBindings[entity.baseId]
    let query = QuotaEntityQuery(bundleId: entity.bundleId, processName: entity.processName, appName: entity.name, windowTitle: entity.windowTitle, boundProvider: bound)
    let accounts = QuotaMatcher.matchEntityToQuota(query, in: store.quotaAccounts)
    let account = accounts.first(where: { $0.id == selectedAccountId }) ?? accounts.first
    let summaries = QuotaMatcher.allProviderSummaries(in: store.quotaAccounts)
    let hasMagpie = AppBundleLocator.isInstalled(bundleId: BundleID.magpie) || store.quotaAccounts.contains { $0.source == "Magpie" }
    let session = transcriptService.snapshot(for: entity.id)
    let hasSession = session?.turns.isEmpty == false

    if account != nil || hasSession || !summaries.isEmpty {
      VStack(alignment: .leading, spacing: 7) {
        if showAll && !summaries.isEmpty {
          allSubscriptionsView(summaries, bound: bound, hasMagpie: hasMagpie, palette: palette)
        } else if account != nil || hasSession {
          header(account: account, accounts: accounts, summaries: summaries, bound: bound, hasMagpie: hasMagpie, session: session, palette: palette)
          if let account {
            if !account.windows.isEmpty { rings(account, palette: palette) }
            if let balance = account.balance, !balance.isEmpty { balanceLine(balance, hasWindows: !account.windows.isEmpty, palette: palette) }
            if account.provider == "claude" && QuotaFormat.isStale(account.updatedAt) {
              Text(hasMagpie ? "打开 Claude 用量面板或在 Magpie 刷新可同步最新周期" : "打开 Claude 用量面板或刷新本地缓存可同步最新周期")
                .font(.system(size: 8.5)).foregroundColor(palette.textMuted).lineLimit(1)
            }
          }
          if let session, !session.turns.isEmpty { sessionLine(session, palette: palette) }
        } else {
          compactOverviewStrip(summaries, palette: palette)
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, (account == nil && !hasSession && !showAll) ? 6 : 8)
      .stageSurface(palette: palette, radius: 12, fill: palette.inputBg)
      .onChange(of: entity.id) { _, _ in selectedAccountId = nil; showAll = false }
    }
  }

  private func header(
    account: QuotaAccountInfo?, accounts: [QuotaAccountInfo], summaries: [QuotaAccountInfo],
    bound: String?, hasMagpie: Bool, session: EntitySessionSnapshot?, palette: StagePalette
  ) -> some View {
    HStack(spacing: 4.5) {
      RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 15, cornerRadius: 4)
      Text(bound != nil && account != nil ? QuotaMatcher.providerShortName(for: account!) : entity.name)
        .font(.system(size: 11, weight: .semibold)).foregroundColor(palette.textPrimary).lineLimit(1).layoutPriority(2)

      if let plan = account?.plan, !plan.isEmpty {
        Text((plan.split(separator: " ").last.map(String.init) ?? plan).capitalized)
          .stagePill(fg: palette.accent, bg: palette.accentSoft, size: 8, weight: .bold, hPad: 4, vPad: 0.5)
          .lineLimit(1).frame(maxWidth: 50, alignment: .leading).help(plan)
      } else if let account, account.source != "Magpie" {
        Text(account.source.contains("实时") ? "实时" : "本地")
          .stagePill(fg: palette.liveGreen, bg: palette.liveGreen.opacity(0.14), size: 8, weight: .bold, hPad: 4, vPad: 0.5)
          .help("直接读取：\(account.source)")
      }

      if let account { accountMenu(account, accounts: accounts, summaries: summaries, bound: bound, palette: palette) }
      Spacer(minLength: 2)

      if !summaries.isEmpty {
        iconBtn("square.grid.2x2", "查看全部 \(summaries.count) 个订阅额度 / 绑定服务商", palette) {
          withAnimation(.easeInOut(duration: 0.16)) { showAll = true }
        }
      }
      if let reply = session?.turns.last(where: { $0.role == .assistant })?.text, !reply.isEmpty {
        iconBtn("doc.on.doc", "复制最后一条回复", palette) {
          NSPasteboard.general.clearContents(); NSPasteboard.general.setString(reply, forType: .string)
          store.showToast("已复制 \(entity.name) 的最后一条回复")
        }
      }
      if let account {
        iconBtn("arrow.clockwise", "重新读取本地额度缓存（来源：\(account.source)）", palette) {
          Task { await store.refreshQuotaAccounts(force: true); store.showToast("已刷新本地订阅额度") }
        }
        if hasMagpie && (account.source == "Magpie" || (account.provider == "claude" && QuotaFormat.isStale(account.updatedAt))) {
          iconBtn("gauge.with.dots.needle.33percent", "打开 Magpie 查看或刷新额度", palette) { AppBundleLocator.openOrActivate(bundleId: BundleID.magpie) }
        }
      }
    }
  }

  private func accountMenu(_ account: QuotaAccountInfo, accounts: [QuotaAccountInfo], summaries: [QuotaAccountInfo], bound: String?, palette: StagePalette) -> some View {
    let stale = QuotaFormat.isStale(account.updatedAt)
    let who = QuotaFormat.maskedUser(account.user.isEmpty ? account.name : account.user)
    let helpText = [
      account.isActiveAccount ? "当前登录账号：\(who)" : who,
      "来源：\(account.source) · \(QuotaFormat.ageText(account.updatedAt))",
      bound.map { "已手动绑定服务商：\($0)" },
      stale ? "超过 6 小时未更新，旧周期已标为 --" : nil, "点击切换账号或绑定其它订阅",
    ].compactMap { $0 }.joined(separator: "\n")

    return Menu {
      if accounts.count > 1 {
        Section("切换账号") {
          ForEach(accounts) { acc in
            Button("\(acc.isActiveAccount ? "✓ 当前 · " : "")\(QuotaFormat.maskedUser(acc.user.isEmpty ? acc.name : acc.user)) · \(acc.source) · \(QuotaFormat.ageText(acc.updatedAt))") {
              selectedAccountId = acc.id
            }
          }
        }
      }
      if !summaries.isEmpty {
        Menu("绑定其它订阅到 \(entity.name)") {
          if bound != nil {
            Button("恢复自动匹配") { selectedAccountId = nil; store.setQuotaProviderBinding(for: entity.baseId, provider: nil) }
            Divider()
          }
          ForEach(summaries) { sum in
            let checked = bound?.caseInsensitiveCompare(sum.provider) == .orderedSame
            Button("\(checked ? "✓ " : "")\(QuotaMatcher.providerDisplayName(for: sum))（\(QuotaMatcher.headlineMetric(for: sum))）") {
              selectedAccountId = nil; store.setQuotaProviderBinding(for: entity.baseId, provider: sum.provider)
            }
          }
        }
      }
    } label: {
      Text(QuotaFormat.ageShort(account.updatedAt) + " ▾").font(.system(size: 9))
        .foregroundColor(stale ? palette.urgentAmber : (account.source == "Magpie" ? palette.textMuted : palette.liveGreen)).lineLimit(1)
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().layoutPriority(1).help(helpText)
  }

  private func balanceLine(_ balance: String, hasWindows: Bool, palette: StagePalette) -> some View {
    HStack(spacing: 5) {
      Image(systemName: "creditcard").font(.system(size: 9)).foregroundColor(palette.accent)
      Text(hasWindows ? "账户余额" : "当前余额").font(.system(size: 9.5)).foregroundColor(palette.textSecondary)
      Spacer()
      Text(balance).font(.system(size: hasWindows ? 10 : 12, weight: .bold, design: .monospaced))
        .foregroundColor(balance.contains("-") ? palette.dangerRed : palette.textPrimary)
    }
    .padding(.horizontal, 7).padding(.vertical, hasWindows ? 3 : 5)
    .background(palette.cardBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
  }

  private func compactOverviewStrip(_ summaries: [QuotaAccountInfo], palette: StagePalette) -> some View {
    let now = Date()
    let text = summaries.prefix(3).map { "\(QuotaMatcher.providerShortName(for: $0)) \(QuotaMatcher.headlineMetric(for: $0, now: now))" }.joined(separator: " · ")
    return Button { withAnimation(.easeInOut(duration: 0.16)) { showAll = true } } label: {
      HStack(spacing: 5) {
        Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 9.5, weight: .semibold)).foregroundColor(palette.accent)
        Text(text).font(.system(size: 9.5, weight: .medium, design: .monospaced)).foregroundColor(palette.textSecondary).lineLimit(1)
        Spacer(minLength: 2)
        Image(systemName: "chevron.up").font(.system(size: 8.5, weight: .semibold)).foregroundColor(palette.textMuted)
      }.contentShape(Rectangle())
    }
    .buttonStyle(.plain).help("点击展开全部 \(summaries.count) 个订阅额度，或为 \(entity.name) 绑定专属额度")
  }

  private func allSubscriptionsView(_ summaries: [QuotaAccountInfo], bound: String?, hasMagpie: Bool, palette: StagePalette) -> some View {
    let now = Date()
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 5) {
        Image(systemName: "square.grid.2x2").font(.system(size: 9.5, weight: .semibold)).foregroundColor(palette.accent)
        Text("全部订阅（\(summaries.count)）").font(.system(size: 10.5, weight: .semibold)).foregroundColor(palette.textPrimary)
        Spacer()
        iconBtn("folder", "打开通用 quotas.d 额度目录", palette) { store.openCustomQuotasDirectory() }
        iconBtn("arrow.clockwise", "刷新全部本地额度缓存", palette) { Task { await store.refreshQuotaAccounts(force: true); store.showToast("已刷新全部本地订阅额度") } }
        if hasMagpie {
          iconBtn("gauge.with.dots.needle.33percent", "打开 Magpie 刷新远端额度", palette) { AppBundleLocator.openOrActivate(bundleId: BundleID.magpie) }
        }
        iconBtn("chevron.down", "收起总览", palette) { withAnimation(.easeInOut(duration: 0.16)) { showAll = false } }
      }
      ScrollView(.vertical, showsIndicators: false) {
        VStack(spacing: 3.5) {
          ForEach(summaries) { acc in
            let stale = QuotaFormat.isStale(acc.updatedAt, now: now), metric = QuotaMatcher.headlineMetric(for: acc, now: now)
            let isBound = bound?.caseInsensitiveCompare(acc.provider) == .orderedSame, name = QuotaMatcher.providerDisplayName(for: acc)
            let metricColor: Color = acc.windows.first(where: { !$0.isExpired(updatedAt: acc.updatedAt, now: now) }).map { $0.remainingPercent < 15 ? palette.dangerRed : ($0.remainingPercent < 40 ? palette.urgentAmber : palette.liveGreen) } ?? (metric.contains("-") ? palette.dangerRed : palette.textMuted)
            Button {
              store.setQuotaProviderBinding(for: entity.baseId, provider: isBound ? nil : acc.provider); selectedAccountId = nil
              withAnimation(.easeInOut(duration: 0.16)) { showAll = false }
            } label: {
              HStack(spacing: 5) {
                Circle().fill(stale ? palette.urgentAmber.opacity(0.6) : palette.liveGreen).frame(width: 5, height: 5)
                Text(name).font(.system(size: 10, weight: (acc.isActiveAccount || isBound) ? .semibold : .medium)).foregroundColor(palette.textPrimary).lineLimit(1)
                if isBound { Image(systemName: "link").font(.system(size: 7.5, weight: .bold)).foregroundColor(palette.accent) }
                Spacer(minLength: 2)
                Text(metric).font(.system(size: 9.5, weight: .bold, design: .monospaced)).foregroundColor(metricColor)
                Text(QuotaFormat.ageShort(acc.updatedAt, now: now)).font(.system(size: 8, design: .monospaced)).foregroundColor(palette.textMuted).frame(width: 26, alignment: .trailing)
              }.padding(.horizontal, 6).padding(.vertical, 3.5).background(isBound ? palette.accentSoft : palette.cardBg.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }.buttonStyle(.plain)
              .help(["\(name) · \(acc.source)", acc.plan.flatMap { $0.isEmpty ? nil : "套餐：\($0)" }, "更新：\(QuotaFormat.ageText(acc.updatedAt, now: now))", isBound ? "点击解除与 \(entity.name) 的绑定" : "点击绑定显示到 \(entity.name) 卡片"].compactMap { $0 }.joined(separator: "\n"))
          }
        }
      }.frame(maxHeight: 168)
    }
  }

  private func iconBtn(_ icon: String, _ help: String, _ palette: StagePalette, _ action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: icon).font(.system(size: 9.5, weight: .semibold)).foregroundColor(palette.textSecondary).stageIconCircle(palette: palette, size: 18, fill: palette.cardBg) }.buttonStyle(.plain).help(help)
  }

  private func rings(_ account: QuotaAccountInfo, palette: StagePalette) -> some View {
    let stale = QuotaFormat.isStale(account.updatedAt), shown = Array(account.windows.prefix(8)), now = Date(), perRow = max(1, shown.count <= 5 ? shown.count : (shown.count + 1) / 2)
    return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: perRow), alignment: .center, spacing: 6) {
      ForEach(shown) { w in
        let expired = w.isExpired(updatedAt: account.updatedAt, now: now), pct = StageViewMath.clampedPercent(w.remainingPercent)
        let color: Color = expired ? palette.textMuted.opacity(0.45) : (pct < 15 ? palette.dangerRed : (pct < 40 ? palette.urgentAmber : palette.liveGreen))
        let reset = (stale || expired) ? nil : QuotaFormat.shortReset(w.resetsAt, now: now)
        VStack(spacing: 2) {
          QuotaRingView(fraction: Double(pct) / 100.0, color: color, dashed: expired, centerText: expired ? "--" : "\(pct)", centerColor: expired ? palette.textMuted : palette.textPrimary)
          Text(QuotaFormat.shortLabel(w)).font(.system(size: 8.5, weight: .medium)).foregroundColor(palette.textSecondary).lineLimit(1)
          if expired { Text("已重置").font(.system(size: 7.5)).foregroundColor(palette.textMuted).lineLimit(1) }
          else if let reset { Text(reset).font(.system(size: 8, design: .monospaced)).foregroundColor(palette.textMuted).lineLimit(1) }
        }.frame(maxWidth: .infinity).opacity(expired ? 0.65 : (stale ? 0.58 : 1))
          .help([(w.pool.map { "\($0) · " } ?? "") + w.label, expired ? "该周期已重置（上次快照剩余 \(pct)%，待 App 刷新新周期）" : "剩余 \(pct)%", expired ? nil : w.display, QuotaFormat.resetText(w.resetsAt, now: now)].compactMap { $0 }.joined(separator: "\n"))
      }
    }
  }

  private func sessionLine(_ session: EntitySessionSnapshot, palette: StagePalette) -> some View {
    let assistant = session.turns.filter { $0.role == .assistant }, model = assistant.last(where: { !($0.modelLabel ?? "").isEmpty })?.modelLabel, tools = assistant.reduce(0) { $0 + $1.toolCount }
    let parts = ["\(session.turns.count) 条", tools > 0 ? "工具 ×\(tools)" : nil, model.map(QuotaFormat.shortModel)].compactMap { $0 }
    return HStack(spacing: 4) { Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 8.5)); Text(parts.joined(separator: " · ")).lineLimit(1) }.font(.system(size: 9, design: .monospaced)).foregroundColor(palette.textSecondary)
  }
}
