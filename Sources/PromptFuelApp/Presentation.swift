import Foundation
import PromptFuelCore

extension AccountID {
    var usagePage: (title: String, url: URL) {
        switch self {
        case .claudeWork: return ("Open Claude usage", URL(string: "https://claude.ai/settings/usage")!)
        case .codexPersonal, .codexWork: return ("Open Codex usage", URL(string: "https://chatgpt.com/codex/settings/usage")!)
        case .grok: return ("Open Grok dashboard", URL(string: "https://grok.com/dashboard")!)
        case .antigravityWork, .antigravityPersonal:
            return ("Antigravity quota guide", URL(string: "https://antigravity.google/docs/plans/")!)
        }
    }
}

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

enum Display {
    static func money(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "Unavailable" }
        return value.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }

    static func compactMoney(_ value: Double) -> String {
        if abs(value) < 1000 {
            return String(format: "$%.2f", value)
        }
        return "$" + value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(Locale(identifier: "en_US")))
    }

    static func percent(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        if value > 0 && value < 1 { return "<1%" }
        if value < 100 && value > 99 { return ">99%" }
        return "\(Int(min(max(value.rounded(), 0), 100)))%"
    }

    static func duration(_ interval: TimeInterval) -> String {
        let minutes = max(0, Int(interval / 60))
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h \(minutes % 60)m" }
        return "\(minutes / 1440)d \((minutes % 1440) / 60)h"
    }

    static func age(_ date: Date?, now: Date) -> String {
        guard let date else { return "No reading yet" }
        let elapsed = now.timeIntervalSince(date)
        guard elapsed >= 0 else { return "Ahead of local clock" }
        return elapsed < 60 ? "Just now" : duration(elapsed) + " ago"
    }

    static func utc(_ date: Date) -> String {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.timeZone = TimeZone(secondsFromGMT: 0)!
        return date.formatted(style)
    }

    static func isStale(_ status: SourceStatus?, now: Date) -> Bool {
        status?.isStale(at: now) ?? false
    }

    static func billingAge(_ reading: BillingReading?, metric: BillingMetric, status: SourceStatus?, now: Date) -> String? {
        guard let observation = reading?.observation(for: metric, at: now), let date = observation.observedAt else { return nil }
        let stale = observation.state == .cached || isStale(status, now: now)
        let partial = metric == .spend && reading?.hasPartialSpend == true ? "Partial · " : ""
        return partial + (stale ? "Cached · " : "") + age(date, now: now)
    }

    static func billingDetail(_ snapshot: AppSnapshot, provider: BillingID, metric: BillingMetric, amount: Double?, now: Date) -> String? {
        let item = snapshot.billing[provider]
        let status = snapshot.statuses[provider.rawValue]
        if metric == .wallet, provider != .openRouter { return "Open billing to check prepaid funds." }
        let observation = item?.observation(for: metric, at: now)
        let age = amount == nil ? nil : billingAge(item, metric: metric, status: status, now: now)
        if observation?.state == .unavailable, let reason = observation?.note {
            if let error = status?.message, error != reason { return reason + " Latest refresh: " + error }
            return reason
        }
        if let reason = status?.message ?? observation?.note {
            return [age, reason].compactMap { $0 }.joined(separator: " · ")
        }
        if amount != nil { return age }
        if snapshot.billingRevisions?[provider] == nil {
            let key = provider == .openRouter ? "a Management key" : "an organization Admin key"
            return "Add " + key + " in API settings."
        }
        if metric == .spend, item?.spend7USD != nil || item?.spend30USD != nil { return "Awaiting a report for these dates." }
        if item?.observations?.values.contains(where: { $0.note != nil }) != true, let reason = item?.note {
            return reason
        }
        switch metric {
        case .spend: return "Awaiting a report for these dates."
        case .wallet: return "Awaiting a wallet reading."
        case .keyBudget: return "Awaiting a spending cap."
        }
    }
}

struct AccountPresentation {
    let reading: AccountReading?
    let window: QuotaWindow?
    let value: String
    let detail: String
    let remaining: Double?
    let stale: Bool
    let expired: Bool
    var hasObservation: Bool {
        guard let reading, reading.state == .observed else { return false }
        return reading.observedAt != nil
    }

    init(id: AccountID, snapshot: AppSnapshot, selected: String?, now: Date) {
        let input = snapshot.accounts[id]
        let sourceStatus = snapshot.statuses[id.rawValue]
        reading = input
        stale = Display.isStale(sourceStatus, now: now)
        let windows = input?.windows ?? []
        let quota: QuotaWindow?
        if let selected {
            quota = windows.first { $0.label == selected }
        } else {
            let active = windows.filter { $0.reset.map { $0 > now } ?? true }
            let candidates = active.isEmpty ? windows : active
            quota = candidates.first { $0.label.localizedCaseInsensitiveContains("week") } ?? candidates.first
        }
        window = quota
        expired = quota?.reset.map { now >= $0 } ?? false
        remaining = expired ? nil : quota?.remaining
        if let quota {
            if expired {
                value = "Awaiting reset reading"
                detail = "Previous window ended"
            } else {
                value = Display.percent(quota.remaining)
                let reset = quota.reset.map { "Resets in " + Display.duration($0.timeIntervalSince(now)) }
                let pace = quota.pace(at: now, stale: stale)
                if stale {
                    detail = "Cached · " + Display.age(input?.observedAt, now: now)
                } else if let end = pace?.exhaustion, end > now, let resetAt = quota.reset, end < resetAt {
                    detail = "Empty in " + Display.duration(end.timeIntervalSince(now)) + " · " + (reset ?? "")
                } else if let pace {
                    detail = [pace.label, reset].compactMap { $0 }.joined(separator: " · ")
                } else if quota.remaining == 100, quota.supportsPace(at: now, stale: stale) {
                    detail = ["Pace pending", reset].compactMap { $0 }.joined(separator: " · ")
                } else {
                    detail = reset ?? quota.label
                }
            }
        } else if selected != nil, !(windows.isEmpty) {
            value = "Unavailable"
            detail = "Selected window missing"
        } else if let input {
            switch input.state {
            case .unlimited:
                value = "No limit"
            case .observed:
                value = input.observedAt != nil ? "Observed" : "Unavailable"
            case .disconnected:
                value = "Disconnected"
            default:
                value = "Unavailable"
            }
            detail = input.note ?? sourceStatus?.message ?? input.source
        } else {
            value = "Awaiting reading"
            detail = sourceStatus?.message ?? "No saved reading"
        }
    }

    func paceMark(at now: Date) -> Double? {
        guard let window, let start = window.start, let reset = window.reset,
              window.pace(at: now, stale: stale) != nil, reset > start else { return nil }
        return min(max(reset.timeIntervalSince(now) / reset.timeIntervalSince(start), 0), 1)
    }

    var overviewValue: String {
        if expired { return "Ended" }
        if let remaining { return Display.percent(remaining) }
        switch reading?.state {
        case .unlimited: return "No limit"
        case .disconnected: return "Off"
        default: return "—"
        }
    }

    func overviewStatus(at now: Date) -> String? {
        if expired { return "Awaiting reset reading" }
        guard let window else {
            if overviewValue == "—" { return reading == nil ? "Awaiting reading" : "Unavailable" }
            return nil
        }
        if stale { return "Cached" }
        switch window.pace(at: now)?.band {
        case .above: return "Above pace"
        case .on: return "On pace"
        case .below: return "Below pace"
        case .exhausted: return "Exhausted"
        case nil: return window.remaining == 100 && window.supportsPace(at: now) ? "Pace pending" : window.label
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
        var short = account.expired ? "Reset" : account.remaining.map(Display.percent) ?? "—"
        if account.window == nil {
            switch account.reading?.state {
            case .unlimited: short = "∞"
            case .observed where account.hasObservation: short = "Seen"
            case .disconnected: short = "Off"
            default: break
            }
        }
        let observedAt = account.reading?.observedAt
        var full = account.value + (account.remaining != nil ? " left, " : ", ") + account.detail
        if let observedAt, !account.detail.hasPrefix("Cached · ") {
            full += ", observed " + Display.age(observedAt, now: now)
        }
        return PinReading(id: id, value: short, spoken: full, remaining: account.remaining,
                          stale: account.stale && observedAt != nil, observedAt: observedAt)
    }
}
