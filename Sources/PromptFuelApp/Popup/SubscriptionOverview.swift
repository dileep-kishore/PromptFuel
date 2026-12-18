import PromptFuelCore
import SwiftUI

@MainActor
struct SubscriptionOverview: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preferences: PinPreferences
    @ObservedObject var navigation: PopupNavigation
    let workWeek: WorkWeekDisplay
    let botAllowance: GrokBotPresentation

    var body: some View {
        let pinned = preferences.pinned.filter { $0.account != nil }
        let unpinned = PinID.allCases.filter { $0.account != nil && !pinned.contains($0) }
        return VStack(alignment: .leading, spacing: 6) {
            if !pinned.isEmpty {
                overviewHeading("Pinned")
                ForEach(pinned) { subscription($0) }
            }
            if !unpinned.isEmpty {
                overviewHeading(pinned.isEmpty ? "Subscriptions" : "Other subscriptions")
                ForEach(unpinned) { subscription($0) }
            }
            Divider().padding(.vertical, 3)
            walletRow
        }
    }

    private func overviewHeading(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary.opacity(0.72))
            .padding(.top, 6).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func subscription(_ id: PinID) -> some View {
        if id == .antigravityWork {
            let work = workWeek
            let percent = work.budgetRemainingPercent
            let value = percent.map { "≈" + Display.percent($0) } ?? "—"
            overviewButton(SubscriptionOverviewRow(id: id, title: id.name, value: value,
                remaining: percent, paceMark: work.budgetPaceMark(at: model.now),
                reset: Display.reset(work.period.end, now: model.now),
                status: work.budgetStatus(at: model.now), estimated: true)) { navigation.account = id }
        } else if let account = id.account {
            let selected = id == .grok ? "Overall" : preferences.selection.windows?[id.rawValue]
            let quota = AccountPresentation(id: account, snapshot: model.snapshot, selected: selected, now: model.now)
            let credits = model.creditDisplay(for: account)
            let windowName = quota.window.flatMap { window in
                selected != nil || (quota.reading?.windows.count ?? 0) > 1 || !window.isGeneralWeekly ? window.label : nil
            }
            let title = id == .grok ? "Cursor · Overall" : [id.name, windowName].compactMap { $0 }.joined(separator: " · ")
            let status = quota.overviewStatus(at: model.now)
            overviewButton(SubscriptionOverviewRow(id: id, title: title,
                value: quota.overviewValue, remaining: quota.remaining, paceMark: quota.paceMark(at: model.now),
                reset: quota.resetLabel(at: model.now),
                status: status == windowName ? nil : status, credits: credits?.overviewCount)) {
                navigation.showBotFirst = false
                navigation.account = id
            }
            if account == .claudeWork, credits?.needsPermission == true || model.connectingClaude {
                ClaudeConnectButton(connecting: model.connectingClaude, action: model.connectClaude)
                    .padding(.leading, 23)
            }
            if account == .claudeWork, !model.connectingClaude, let notice = credits?.consentFeedback {
                Text(notice).font(.callout).foregroundStyle(.secondary).padding(.leading, 23)
            }
            if account == .grok {
                let bot = botAllowance
                overviewButton(SubscriptionOverviewRow(id: id, title: "Grok Bot", value: bot.value,
                    remaining: bot.remaining, reset: bot.resetLabel, status: bot.overviewStatus),
                    identifier: "PromptFuel.grokBotAllowance") {
                    navigation.showBotFirst = true
                    navigation.account = id
                }
            }
        }
    }

    private var walletRow: some View {
        let wallet = model.snapshot.billing[.openRouter]
        let balance = wallet?.balanceUSD
        let stale = wallet?.observation(for: .wallet, at: model.now).state == .cached ||
            Display.isStale(model.snapshot.statuses[BillingID.openRouter.rawValue], now: model.now)
        let status = balance == nil ? "Unavailable" : (stale ? "Cached" : nil)
        return overviewButton(SubscriptionOverviewRow(id: .openRouter, title: "OpenRouter wallet",
            value: balance.map(Display.money) ?? "—", remaining: nil, status: status),
            identifier: "PromptFuel.wallet.openRouter") { navigation.tab = .api }
    }

    private func overviewButton(_ row: SubscriptionOverviewRow, identifier: String? = nil,
                                action: @escaping () -> Void) -> some View {
        let allowance = row.remaining == nil ? row.value : row.value + " left"
        let spoken = [row.title, row.estimated && row.remaining != nil ? "Estimated budget" : nil,
                      allowance == "—" ? nil : allowance, row.reset, row.status, row.credits]
            .compactMap { $0 }.joined(separator: ", ")
        return Button(action: action) { row }
            .buttonStyle(.plain)
            .accessibilityLabel(spoken)
            .accessibilityIdentifier(identifier ?? "PromptFuel.account." + row.id.rawValue)
    }
}
