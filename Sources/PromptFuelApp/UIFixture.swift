import Foundation
import PromptFuelCore

/// Synthetic readings for `--ui-testing` launches (XCUITest and screenshot capture).
@MainActor
enum UIFixture {
    private static let firstPeer = "example-one"
    private static let secondPeer = "example-two"
    private static let fixtureHosts = HistoryHosts(peer1: firstPeer, peer2: secondPeer)

    static func configureFixture(_ defaults: UserDefaults) {
        defaults.set(100.0, forKey: "workWeeklyBudgetUSD")
        defaults.set(firstPeer, forKey: "historyPeer1")
        defaults.set(secondPeer, forKey: "historyPeer2")
    }

    static func sample(at now: Date) -> AppSnapshot {
        let start = now.addingTimeInterval(-3.5 * 86400), reset = now.addingTimeInterval(3.5 * 86400)
        var sample = AppSnapshot.empty
        fixtureHosts.bind(&sample)
        for (account, percent) in [(AccountID.claudeWork, 62.0), (.codexPersonal, 28.0)] {
            sample.accounts[account] = AccountReading(account: account, state: .measured,
                windows: [QuotaWindow(label: "Weekly", remaining: percent, start: start, reset: reset, generalWeekly: true)],
                observedAt: now, source: "Offline UI fixture")
        }
        sample.accounts[.codexWork] = AccountReading(account: .codexWork, state: .measured,
            windows: [QuotaWindow(label: "Session", remaining: 55, start: start, reset: reset)],
            observedAt: now, source: "Offline Work fixture")
        sample.statuses[ClaudeResetCredits.sourceKey] = SourceStatus(message: ClaudeResetCredits.permissionNeeded)
        sample.accounts[.codexPersonal]?.identity = "fixture-owner-personal"
        sample.accounts[.codexWork]?.identity = "fixture-owner-work"
        sample.codexResetCredits = [
            .codexPersonal: ResetCreditReading(identity: "fixture-owner-personal", source: "Offline Personal fixture",
                observedAt: now, inventory: .aggregate(count: 2, nextExpiry: reset)),
            .codexWork: ResetCreditReading(identity: "fixture-owner-work", source: "Offline Work fixture",
                observedAt: now, inventory: .aggregate(count: 0, nextExpiry: nil))
        ]
        sample.accounts[.antigravityPersonal] = AccountReading(account: .antigravityPersonal, state: .disconnected,
            source: "Fixture", note: "Disabled in the sample profile")
        sample.accounts[.grok] = AccountReading(account: .grok, state: .measured,
            windows: [QuotaWindow(label: "Overall", remaining: 76.25, start: start, reset: reset)],
            observedAt: now, source: "Offline Cursor fixture")
        sample.cursorBotAllowance = CursorBotAllowance(identity: "fixture-owner", observedAt: now, remaining: 73, reset: reset, shared: false)
        let week = WorkAntigravityWeek.window(containing: now)
        let coverage = fixtureHosts.enabled.map { host in
            let available = host != .peer2
            return WorkAntigravityHostCoverage(host: host, observedAt: available ? week.start : nil,
                                               checkedAt: available ? week.start : nil, requestCount: available ? 50 : 0,
                                               available: available, note: nil)
        }
        sample.workAntigravityWeek = WorkAntigravityWeek(start: week.start, end: week.end, tokens: 12_345_000,
            requestCount: 100, conflictedRequests: 0, coverage: coverage, estimatedSpendUSD: 30,
            pricedRequests: 84, pricingDate: now)
        let end = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 86400) * 86400)
        sample.history = [HistoryReport(days: 7, start: end.addingTimeInterval(-7 * 86400), end: end,
            grokModelRequests: 6, grokBotRequests: 4, grokCoveredDays: 5, grokRecordedRequests: 10)]
        sample.billing[.openRouter] = BillingReading(provider: .openRouter, balanceUSD: 42.50, observedAt: now)
        return sample
    }
}
