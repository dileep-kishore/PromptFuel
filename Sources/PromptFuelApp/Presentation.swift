import Foundation
import PromptFuelCore

extension PinID {
    var account: AccountID? {
        AccountID(rawValue: rawValue)
    }

    var providerLabel: String {
        switch self {
        case .claudeWork: return "Claude"
        case .codexPersonal, .codexWork: return "Codex"
        case .antigravityWork, .antigravityPersonal: return "Antigravity"
        case .grok: return "Grok Build / Bot"
        case .openRouter: return "OpenRouter"
        }
    }

    var contextLabel: String {
        switch self {
        case .claudeWork, .codexWork: return "Work"
        case .codexPersonal, .antigravityPersonal: return "Personal"
        case .grok: return "T3 instance · user unverified"
        case .antigravityWork: return "Work profile · user unverified"
        case .openRouter: return "Account wallet"
        }
    }
}

@MainActor
func menuReadings(snapshot: AppSnapshot, preferences: PinPreferences, now: Date) -> [PinReading] {
    preferences.pinned.map { id in
        if id == .antigravityWork {
            let week = WorkWeekDisplay(saved: snapshot.workAntigravityWeek, now: now, statuses: snapshot.statuses,
                                       budgetUSD: preferences.workWeeklyBudgetUSD)
            guard let remaining = week.budgetRemainingPercent else {
                let reason = week.budgetUSD == nil ? "No weekly budget configured." : (week.reading?.tokens == nil ? week.subtitle : "Awaiting model prices")
                return PinReading(id: id, value: "—", spoken: "Weekly budget estimate unavailable. " + reason,
                                  remaining: nil, stale: false, observedAt: nil)
            }
            let percent = Display.percent(remaining)
            let observed = week.lastContributingObservation
            var spoken = "Estimated " + percent + " of the weekly work budget left. " + week.budgetCoverage
            if let observed { spoken += ". Latest contributing log observed " + Display.age(observed, now: now) }
            return PinReading(id: id, value: "≈" + percent, spoken: spoken, remaining: remaining,
                              stale: week.includesCached, observedAt: observed)
        }
        if id == .openRouter {
            let billing = snapshot.billing[.openRouter]
            let amount = billing?.balanceUSD
            let observation = billing?.observation(for: .wallet, at: now)
            let stale = observation?.state == .cached
                || Display.isStale(snapshot.statuses[BillingID.openRouter.rawValue], now: now)
            let date = amount != nil ? observation?.observedAt : nil
            let detail = Display.billingDetail(snapshot, provider: .openRouter, metric: .wallet, amount: amount, now: now)
            let spoken = [amount.map { Display.money($0) + " remaining" } ?? "balance unavailable", detail]
                .compactMap { $0 }.joined(separator: ", ")
            return PinReading(id: id, value: amount.map(Display.compactMoney) ?? "—", spoken: spoken,
                              remaining: nil, stale: amount != nil && stale, observedAt: date)
        }
        let account = AccountPresentation(id: id.account!, snapshot: snapshot, selected: preferences.selection.windows?[id.rawValue], now: now)
        let short = account.pinValue
        let observedAt = account.reading?.observedAt
        var full = account.value + (account.remaining != nil ? " left, " : ", ") + account.detail
        if let observedAt, !account.detail.hasPrefix("Cached · ") {
            full += ", observed " + Display.age(observedAt, now: now)
        }
        return PinReading(id: id, value: short, spoken: full, remaining: account.remaining,
                          stale: account.stale && observedAt != nil, observedAt: observedAt)
    }
}
