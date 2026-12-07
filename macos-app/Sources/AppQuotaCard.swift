import AppKit
import SwiftUI

/// 中转篮底部的「当前 App 订阅额度卡 + 全部订阅总览」：
/// - 优先读取本机 App 直出订阅缓存（Antigravity / Claude / Codex），并合并 Magpie quotas.json（全部只读本地文件）；
/// - 支持周期圆环与账户余额（如 ¥12.50 / $20.00 / credits）；
/// - 支持 ChatGPT/GPT 等别名、未来新增服务商自动匹配，以及为任意 App（如终端 / Chrome / ZCode）手动绑定服务商；
/// - 可一键展开查看本机全部已订阅服务商的实时余量总览。
struct AppQuotaCardView: View {
  @EnvironmentObject var store: MissionStore
  let entity: StageEntity
  @State private var selectedAccountId: String? = nil
  @State private var showAllSubscriptions: Bool = false

  var body: some View {
    let palette = StagePalette(theme: store.theme)
    let boundProvider = store.quotaProviderBindings[entity.baseId]
    let accounts = QuotaMatcher.accounts(
      for: entity.bundleId,
      name: entity.name,
      in: store.quotaAccounts,
      boundProvider: boundProvider
    )
    let account = accounts.first(where: { $0.id == selectedAccountId }) ?? accounts.first
    let summaries = QuotaMatcher.allProviderSummaries(in: store.quotaAccounts)
    let session = store.transcriptService.snapshot(for: entity.id)

    if account != nil || (session?.turns.isEmpty == false) || !summaries.isEmpty {
      VStack(alignment: .leading, spacing: 7) {
        if showAllSubscriptions && !summaries.isEmpty {
          allSubscriptionsView(summaries: summaries, boundProvider: boundProvider, palette: palette)
        } else if account != nil || (session?.turns.isEmpty == false) {
          header(account: account, accounts: accounts, summaries: summaries, boundProvider: boundProvider, session: session, palette: palette)
          if let account {
            if !account.windows.isEmpty {
              rings(account: account, palette: palette)
            }
            if let balance = account.balance, !balance.isEmpty {
              balanceLine(balance: balance, hasWindows: !account.windows.isEmpty, palette: palette)
            }
            if account.provider == "claude" && QuotaFormat.isStale(account.updatedAt) {
              Text("打开 Claude 用量面板或在 Magpie 刷新可同步最新周期")
                .font(.system(size: 8.5))
                .foregroundColor(palette.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
            }
          }
          if let session, !session.turns.isEmpty {
            sessionLine(session, palette: palette)
          }
        } else {
          // 当前 App 自身无订阅额度时，折叠为单行紧凑总览条，不挤占中转篮空间
          compactOverviewStrip(summaries: summaries, palette: palette)
        }
      }
      .padding(.horizontal, 9)
      .padding(.vertical, (account == nil && session?.turns.isEmpty != false && !showAllSubscriptions) ? 6 : 8)
      .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.rimBorder, lineWidth: 1))
      .onChange(of: entity.id) { _, _ in
        selectedAccountId = nil
        showAllSubscriptions = false
      }
    }
  }

  // MARK: - 头部：图标 名称 套餐/来源 · 账号▾ · 更新时间   [全部] [复制] [刷新] [Magpie]

  @ViewBuilder
  private func header(
    account: QuotaAccountInfo?,
    accounts: [QuotaAccountInfo],
    summaries: [QuotaAccountInfo],
    boundProvider: String?,
    session: EntitySessionSnapshot?,
    palette: StagePalette
  ) -> some View {
    HStack(spacing: 4.5) {
      RealAppIconView(appPath: entity.appPath, bundleId: entity.bundleId, fallbackName: entity.name, size: 15, cornerRadius: 4)
      Text(boundProvider != nil && account != nil ? QuotaMatcher.providerShortName(for: account!) : entity.name)
        .font(.system(size: 11, weight: .semibold))
        .foregroundColor(palette.textPrimary)
        .lineLimit(1)
        .layoutPriority(2)
      if let plan = account?.plan, !plan.isEmpty {
        // 只留最后一个词（Google AI Pro → Pro），全名放悬停提示
        Text((plan.split(separator: " ").last.map(String.init) ?? plan).capitalized)
          .font(.system(size: 8, weight: .bold))
          .foregroundColor(palette.accent)
          .lineLimit(1)
          .truncationMode(.tail)
          .padding(.horizontal, 4)
          .padding(.vertical, 0.5)
          .background(palette.accentSoft, in: Capsule())
          .frame(maxWidth: 50, alignment: .leading)
          .help(plan)
      } else if let account, account.source != "Magpie" {
        let badge = account.source.contains("实时") ? "实时" : "本地"
        Text(badge)
          .font(.system(size: 8, weight: .bold))
          .foregroundColor(palette.liveGreen)
          .lineLimit(1)
          .padding(.horizontal, 4)
          .padding(.vertical, 0.5)
          .background(palette.liveGreen.opacity(0.14), in: Capsule())
          .help("直接读取：\(account.source)")
      }
      if let account {
        accountMenu(account: account, accounts: accounts, summaries: summaries, boundProvider: boundProvider, palette: palette)
      }
      Spacer(minLength: 2)
      if !summaries.isEmpty {
        iconButton("square.grid.2x2", help: "查看全部 \(summaries.count) 个订阅额度 / 绑定服务商", palette: palette) {
          withAnimation(.easeInOut(duration: 0.16)) { showAllSubscriptions = true }
        }
      }
      if let reply = session?.turns.last(where: { $0.role == .assistant })?.text, !reply.isEmpty {
        iconButton("doc.on.doc", help: "复制最后一条回复", palette: palette) {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(reply, forType: .string)
          store.showToast("已复制 \(entity.name) 的最后一条回复")
        }
      }
      if let account {
        iconButton("arrow.clockwise", help: "重新读取本地额度缓存（来源：\(account.source)）", palette: palette) {
          Task {
            await store.refreshQuotaAccounts(force: true)
            store.showToast("已刷新本地订阅额度")
          }
        }
        if account.source == "Magpie" || (account.provider == "claude" && QuotaFormat.isStale(account.updatedAt)) {
          iconButton("gauge.with.dots.needle.33percent", help: "打开 Magpie 查看或刷新额度", palette: palette) {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BundleID.magpie) {
              NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private func accountMenu(
    account: QuotaAccountInfo,
    accounts: [QuotaAccountInfo],
    summaries: [QuotaAccountInfo],
    boundProvider: String?,
    palette: StagePalette
  ) -> some View {
    let stale = QuotaFormat.isStale(account.updatedAt)
    let age = QuotaFormat.ageShort(account.updatedAt)
    let who = QuotaFormat.maskedUser(account.user.isEmpty ? account.name : account.user)
    let helpParts: [String?] = [
      account.isActiveAccount ? "当前登录账号：\(who)" : who,
      "来源：\(account.source) · \(QuotaFormat.ageText(account.updatedAt))",
      boundProvider.map { "已手动绑定服务商：\($0)" },
      stale ? "超过 6 小时未更新，旧周期已标为 --" : nil,
      "点击切换账号或绑定其它订阅",
    ]
    let helpText = helpParts.compactMap { $0 }.joined(separator: "\n")
    Menu {
      if accounts.count > 1 {
        Section("切换账号") {
          ForEach(accounts) { acc in
            let tag = acc.isActiveAccount ? "✓ 当前 · " : ""
            Button("\(tag)\(QuotaFormat.maskedUser(acc.user.isEmpty ? acc.name : acc.user)) · \(acc.source) · \(QuotaFormat.ageText(acc.updatedAt))") {
              selectedAccountId = acc.id
            }
          }
        }
      }
      if !summaries.isEmpty {
        Menu("绑定其它订阅到 \(entity.name)") {
          if boundProvider != nil {
            Button("恢复自动匹配") {
              selectedAccountId = nil
              store.setQuotaProviderBinding(for: entity.baseId, provider: nil)
            }
            Divider()
          }
          ForEach(summaries) { sum in
            let checked = boundProvider?.caseInsensitiveCompare(sum.provider) == .orderedSame
            Button("\(checked ? "✓ " : "")\(QuotaMatcher.providerDisplayName(for: sum))（\(QuotaMatcher.headlineMetric(for: sum))）") {
              selectedAccountId = nil
              store.setQuotaProviderBinding(for: entity.baseId, provider: sum.provider)
            }
          }
        }
      }
    } label: {
      Text(age + " ▾")
        .font(.system(size: 9))
        .foregroundColor(stale ? palette.urgentAmber : (account.source == "Magpie" ? palette.textMuted : palette.liveGreen))
        .lineLimit(1)
    }
    .menuStyle(.borderlessButton)
    .menuIndicator(.hidden)
    .fixedSize()
    .layoutPriority(1)
    .help(helpText)
  }

  private func balanceLine(balance: String, hasWindows: Bool, palette: StagePalette) -> some View {
    HStack(spacing: 5) {
      Image(systemName: "creditcard")
        .font(.system(size: 9))
        .foregroundColor(palette.accent)
      Text(hasWindows ? "账户余额" : "当前余额")
        .font(.system(size: 9.5))
        .foregroundColor(palette.textSecondary)
      Spacer()
      Text(balance)
        .font(.system(size: hasWindows ? 10 : 12, weight: .bold, design: .monospaced))
        .foregroundColor(balance.contains("-") ? Color(red: 0.93, green: 0.36, blue: 0.33) : palette.textPrimary)
    }
    .padding(.horizontal, 7)
    .padding(.vertical, hasWindows ? 3 : 5)
    .background(palette.cardBg.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
  }

  /// 当前 App 无专属订阅时的单行折叠总览条
  private func compactOverviewStrip(summaries: [QuotaAccountInfo], palette: StagePalette) -> some View {
    let now = Date()
    let preview = Array(summaries.prefix(3))
    return Button {
      withAnimation(.easeInOut(duration: 0.16)) { showAllSubscriptions = true }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "gauge.with.dots.needle.33percent")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundColor(palette.accent)
        Text(
          preview.map { "\(QuotaMatcher.providerShortName(for: $0)) \(QuotaMatcher.headlineMetric(for: $0, now: now))" }
            .joined(separator: " · ")
        )
        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
        .foregroundColor(palette.textSecondary)
        .lineLimit(1)
        .truncationMode(.tail)
        Spacer(minLength: 2)
        Image(systemName: "chevron.up")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundColor(palette.textMuted)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("点击展开全部 \(summaries.count) 个订阅额度，或为 \(entity.name) 绑定专属额度")
  }

  /// 全部订阅总览面板（支持一键绑定到当前 App）
  private func allSubscriptionsView(
    summaries: [QuotaAccountInfo],
    boundProvider: String?,
    palette: StagePalette
  ) -> some View {
    let now = Date()
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 5) {
        Image(systemName: "square.grid.2x2")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundColor(palette.accent)
        Text("全部订阅（\(summaries.count)）")
          .font(.system(size: 10.5, weight: .semibold))
          .foregroundColor(palette.textPrimary)
        Spacer()
        iconButton("arrow.clockwise", help: "刷新全部本地额度缓存", palette: palette) {
          Task {
            await store.refreshQuotaAccounts(force: true)
            store.showToast("已刷新全部本地订阅额度")
          }
        }
        iconButton("gauge.with.dots.needle.33percent", help: "打开 Magpie 刷新远端额度", palette: palette) {
          if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BundleID.magpie) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
          }
        }
        iconButton("chevron.down", help: "收起总览", palette: palette) {
          withAnimation(.easeInOut(duration: 0.16)) { showAllSubscriptions = false }
        }
      }

      ScrollView(.vertical, showsIndicators: false) {
        VStack(spacing: 3.5) {
          ForEach(summaries) { acc in
            subscriptionSummaryRow(acc: acc, boundProvider: boundProvider, now: now, palette: palette)
          }
        }
      }
      .frame(maxHeight: 168)
    }
  }

  private func subscriptionSummaryRow(
    acc: QuotaAccountInfo,
    boundProvider: String?,
    now: Date,
    palette: StagePalette
  ) -> some View {
    let stale = QuotaFormat.isStale(acc.updatedAt, now: now)
    let metric = QuotaMatcher.headlineMetric(for: acc, now: now)
    let isBound = boundProvider?.caseInsensitiveCompare(acc.provider) == .orderedSame
    let liveWin = acc.windows.first(where: { !$0.isExpired(updatedAt: acc.updatedAt, now: now) })
    let dangerRed = Color(red: 0.93, green: 0.36, blue: 0.33)
    let metricColor: Color
    if let w = liveWin {
      metricColor = w.remainingPercent < 15 ? dangerRed : (w.remainingPercent < 40 ? palette.urgentAmber : palette.liveGreen)
    } else if metric.contains("-") {
      metricColor = dangerRed
    } else {
      metricColor = palette.textMuted
    }
    let displayName = QuotaMatcher.providerDisplayName(for: acc)
    var tipLines: [String] = ["\(displayName) · \(acc.source)"]
    if let plan = acc.plan, !plan.isEmpty { tipLines.append("套餐：\(plan)") }
    tipLines.append("更新：\(QuotaFormat.ageText(acc.updatedAt, now: now))")
    tipLines.append(isBound ? "点击解除与 \(entity.name) 的绑定" : "点击绑定显示到 \(entity.name) 卡片")
    let tipText = tipLines.joined(separator: "\n")
    let rowBg = isBound ? palette.accentSoft : palette.cardBg.opacity(0.6)

    return Button {
      store.setQuotaProviderBinding(for: entity.baseId, provider: isBound ? nil : acc.provider)
      selectedAccountId = nil
      withAnimation(.easeInOut(duration: 0.16)) { showAllSubscriptions = false }
    } label: {
      HStack(spacing: 5) {
        Circle()
          .fill(stale ? palette.urgentAmber.opacity(0.6) : palette.liveGreen)
          .frame(width: 5, height: 5)
        Text(displayName)
          .font(.system(size: 10, weight: acc.isActiveAccount || isBound ? .semibold : .medium))
          .foregroundColor(palette.textPrimary)
          .lineLimit(1)
        if isBound {
          Image(systemName: "link")
            .font(.system(size: 7.5, weight: .bold))
            .foregroundColor(palette.accent)
        }
        Spacer(minLength: 2)
        Text(metric)
          .font(.system(size: 9.5, weight: .bold, design: .monospaced))
          .foregroundColor(metricColor)
        Text(QuotaFormat.ageShort(acc.updatedAt, now: now))
          .font(.system(size: 8, design: .monospaced))
          .foregroundColor(palette.textMuted)
          .frame(width: 26, alignment: .trailing)
      }
      .padding(.horizontal, 6)
      .padding(.vertical, 3.5)
      .background(rowBg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
    .buttonStyle(.plain)
    .help(tipText)
  }

  private func iconButton(_ icon: String, help: String, palette: StagePalette, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: icon)
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundColor(palette.textSecondary)
        .frame(width: 18, height: 18)
        .background(palette.cardBg, in: Circle())
    }
    .buttonStyle(.plain)
    .help(help)
  }

  // MARK: - 圆环额度

  private func rings(account: QuotaAccountInfo, palette: StagePalette) -> some View {
    let stale = QuotaFormat.isStale(account.updatedAt)
    let shown = Array(account.windows.prefix(8))
    // ≤5 个一行放下；更多时均分两行，避免最后一行孤零零一个
    let perRow = shown.count <= 5 ? shown.count : Int((Double(shown.count) / 2).rounded(.up))
    let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: max(1, perRow))
    return LazyVGrid(columns: columns, alignment: .center, spacing: 6) {
      ForEach(shown) { w in
        ring(w, updatedAt: account.updatedAt, stale: stale, palette: palette)
      }
    }
  }

  private func ring(_ w: QuotaWindowInfo, updatedAt: Date?, stale: Bool, palette: StagePalette) -> some View {
    let now = Date()
    let expired = w.isExpired(updatedAt: updatedAt, now: now)
    let remain = w.remainingPercent
    let color: Color = expired
      ? palette.textMuted.opacity(0.45)
      : (remain < 15 ? Color(red: 0.93, green: 0.36, blue: 0.33) : (remain < 40 ? palette.urgentAmber : palette.liveGreen))
    let reset = (stale || expired) ? nil : QuotaFormat.shortReset(w.resetsAt, now: now)
    return VStack(spacing: 2) {
      ZStack {
        Circle().stroke(Color.primary.opacity(0.10), lineWidth: 3)
        if expired {
          Circle()
            .stroke(color, style: StrokeStyle(lineWidth: 2, dash: [3, 3]))
          Text("--")
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .foregroundColor(palette.textMuted)
        } else {
          Circle()
            .trim(from: 0, to: max(0.015, remain / 100))
            .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            .rotationEffect(.degrees(-90))
          Text("\(Int(remain.rounded()))")
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundColor(palette.textPrimary)
        }
      }
      .frame(width: 30, height: 30)
      Text(QuotaFormat.shortLabel(w))
        .font(.system(size: 8.5, weight: .medium))
        .foregroundColor(palette.textSecondary)
        .lineLimit(1)
      if expired {
        Text("已重置")
          .font(.system(size: 7.5))
          .foregroundColor(palette.textMuted)
          .lineLimit(1)
      } else if let reset {
        Text(reset)
          .font(.system(size: 8, design: .monospaced))
          .foregroundColor(palette.textMuted)
          .lineLimit(1)
      }
    }
    .frame(maxWidth: .infinity)
    .opacity(expired ? 0.65 : (stale ? 0.58 : 1))
    .help(
      [
        (w.pool.map { "\($0) · " } ?? "") + w.label,
        expired ? "该周期已重置（上次快照剩余 \(Int(remain.rounded()))%，待 App 刷新新周期）" : "剩余 \(Int(remain.rounded()))%",
        expired ? nil : w.display,
        QuotaFormat.resetText(w.resetsAt, now: now),
      ]
      .compactMap { $0 }
      .joined(separator: "\n")
    )
  }

  // MARK: - 会话一行

  private func sessionLine(_ session: EntitySessionSnapshot, palette: StagePalette) -> some View {
    let assistant = session.turns.filter { $0.role == .assistant }
    let model = assistant.last(where: { ($0.modelLabel ?? "").isEmpty == false })?.modelLabel
    let tools = assistant.reduce(0) { $0 + $1.toolCount }
    let parts = ["\(session.turns.count) 条", tools > 0 ? "工具 ×\(tools)" : nil, model.map(QuotaFormat.shortModel)].compactMap { $0 }
    return HStack(spacing: 4) {
      Image(systemName: "bubble.left.and.text.bubble.right")
        .font(.system(size: 8.5))
      Text(parts.joined(separator: " · "))
        .lineLimit(1)
        .truncationMode(.tail)
    }
    .font(.system(size: 9, design: .monospaced))
    .foregroundColor(palette.textSecondary)
  }
}
