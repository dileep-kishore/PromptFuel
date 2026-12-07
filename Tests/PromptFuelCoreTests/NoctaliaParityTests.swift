import Foundation
import Testing
@testable import PromptFuelCore

@Suite struct NoctaliaParityTests {
    private let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("NoctaliaParity")
    private let clock = Date(timeIntervalSince1970: 1_796_558_400)

    private func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: directory.appendingPathComponent(name + ".json")))
    }

    private struct Reference: Decodable {
        struct Pin: Decodable {
            let id: String, value: String, stale: Bool, remaining: Double?, observedAt: Double?
        }
        struct Account: Decodable {
            let id: String, value: String, overviewValue: String, status: String?, selected: String?, paceMark: Double?
            let creditCount: String?, creditValue: String?
        }
        struct History: Decodable {
            let days: Int, host: String, tokens: Int?, estimatedUSD: Double?, pricedRequests: Int, totalRequests: Int
        }
        struct Billing: Decodable {
            let id: String, spend7USD: Double?, spend30USD: Double?, partial: Bool
        }
        let now: Double, pins: [Pin], accounts: [Account], history: [History], billing: [Billing]
        let workRemaining: Double?, workStatus: String, botValue: String, botStatus: String?
    }

    private func rebuildHistory(at now: Date) throws -> [HistoryReport] {
        let pages = try load([HistoryPage].self, "history-pages")
        let rates = HistoryRates(fetchedAt: now, models: try load([String: [String: Double]].self, "rates"))
        var ledgers = [HostID: HistoryLedger]()
        for page in pages { _ = try ledgers[page.host, default: HistoryLedger()].commit([page], observed: now) }
        return [7, 30].flatMap { days in ([nil] + HostID.allCases.map(Optional.some)).map { host in
            HistoryReportBuilder.report(ledgers, rates: rates, host: host, days: days, now: now)
        } }
    }

    @Test(arguments: ["current", "expiry", "rollover", "unpriced"])
    func originalMacPresentation(_ scenario: String) throws {
        let original = try load(Reference.self, scenario)
        let now = Date(timeIntervalSince1970: original.now)
        var sample = try load(AppSnapshot.self, "input")
        if scenario == "current" {
            let noGrant = NoctaliaDisplay(snapshot: sample, now: now, claudeCredits: try load(ResetCreditReading.self, "credit"))
            #expect(noGrant.overview.first { $0.id == "grokBot" }?.remaining == nil)
            #expect(noGrant.overview.first { $0.id == "claudeWork" }?.creditCount == nil)
        }
        let originalHistory = sample.history
        sample.history = try rebuildHistory(at: clock)
        if scenario == "unpriced" {
            sample.accounts[.antigravityPersonal]?.state = .disconnected
            let week = try #require(sample.workAntigravityWeek)
            sample.workAntigravityWeek = WorkAntigravityWeek(start: week.start, end: week.end, tokens: 100, requestCount: 1,
                                                             conflictedRequests: 2, coverage: week.coverage)
        }
        let prefs = try load(DisplayPreferences.self, "preferences")
        let display = NoctaliaDisplay(snapshot: sample, now: now, preferences: prefs, budgetUSD: 100,
                                      hosts: HostID.allCases, claudeCredits: try load(ResetCreditReading.self, "credit"),
                                      connected: [.claudeWork, .grok])
        #expect(display.pins.map(\.id) == original.pins.map(\.id))
        #expect(display.overview.map(\.id) == ["claudeWork", "codexPersonal", "codexWork", "antigravityWork",
                                               "antigravityPersonal", "grok", "grokBot", "openRouter"])
        #expect(display.details.map(\.id) == original.accounts.map(\.id))
        for (actual, expected) in zip(display.pins, original.pins) {
            #expect(actual.value == expected.value)
            #expect(actual.stale == expected.stale)
            #expect(actual.remaining == expected.remaining)
            #expect(actual.observedAt == expected.observedAt)
        }
        for (detail, expected) in zip(display.details, original.accounts) {
            let row = try #require(display.overview.first { $0.id == detail.id })
            #expect(detail.value == expected.value)
            #expect(detail.selected == expected.selected)
            if detail.id == "antigravityWork" {
                #expect(row.remaining == original.workRemaining)
                #expect(row.status == original.workStatus)
                #expect(detail.sections.map(\.title).contains("Weekly work budget"))
            } else {
                #expect(row.value == expected.overviewValue)
                #expect(row.paceMark == expected.paceMark)
                if expected.status != expected.selected { #expect(row.status == expected.status) }
            }
            #expect(row.creditCount == expected.creditCount)
            let credit = detail.sections.first { $0.title == "Limit Reset Credits" }?.rows.first?.value
            #expect(credit == expected.creditValue)
            let account = try #require(AccountID(rawValue: detail.id))
            let windows = sample.accounts[account]?.windows ?? []
            #expect(windows.map(\.label) == detail.windows.map(\.label))
            for (actual, original) in zip(detail.windows, windows) {
                #expect(actual.remaining == original.remaining)
                #expect(actual.start == original.start?.timeIntervalSince1970)
                #expect(actual.reset == original.reset?.timeIntervalSince1970)
                #expect(actual.expired == (original.reset.map { $0 <= now } ?? false))
                if row.stale || actual.expired { #expect(actual.pace == nil) }
            }
        }
        let bot = try #require(display.overview.first { $0.id == "grokBot" })
        #expect(bot.value == original.botValue)
        #expect(bot.status == original.botStatus)
        #expect(display.history.count == original.history.count)
        for (actual, expected) in zip(display.history, original.history) {
            #expect(actual.days == expected.days)
            #expect(actual.host == expected.host)
            #expect(actual.tokens == expected.tokens)
            #expect(actual.estimatedUSD == expected.estimatedUSD)
            #expect(actual.pricedRequests == expected.pricedRequests)
            #expect(actual.totalRequests == expected.totalRequests)
            let report = try #require(originalHistory.first { $0.days == actual.days && ($0.host?.rawValue ?? "all") == actual.host })
            #expect(actual.start == report.start.timeIntervalSince1970)
            #expect(actual.end == report.end.timeIntervalSince1970)
            #expect(actual.buckets.map(\.tokens) == report.buckets.map(\.tokens))
            #expect(actual.buckets.map(\.partial) == report.buckets.map(\.partial))
            #expect(actual.coverage.map(\.host) == report.coverage.map { $0.host.rawValue })
            #expect(actual.coverage.map(\.observedAt) == report.coverage.map { $0.lastSuccess?.timeIntervalSince1970 })
            #expect(actual.coverage.map(\.missing) == report.coverage.map { $0.missing.map(\.timeIntervalSince1970) })
            let grok = try #require(actual.sections.first { $0.title == "Recorded Grok activity" })
            if let count = report.grokBotRequests { #expect(grok.rows.contains { $0.title == "Grok Bot" && $0.value == "\(count) recorded requests" }) }
        }
        #expect(display.billing.count == original.billing.count)
        for (actual, expected) in zip(display.billing, original.billing) {
            #expect(actual.id == expected.id)
            #expect(actual.spend7USD == expected.spend7USD)
            #expect(actual.spend30USD == expected.spend30USD)
            #expect(actual.partial == expected.partial)
        }
        if scenario == "current", let output = ProcessInfo.processInfo.environment["PROMPTFUEL_PARITY_OUTPUT"] {
            try JSONEncoder().encode(display).write(to: URL(fileURLWithPath: output), options: .atomic)
        }
    }

    @Test func unavailableProfilesAndBillingGuidanceReachThePanel() throws {
        var snapshot = AppSnapshot.empty
        let reason = "The selected profile is missing or ambiguous."
        snapshot.accounts[.codexWork] = AccountReading(account: .codexWork, state: .unavailable, source: "Selected T3 profile", note: reason)
        snapshot.accounts[.antigravityPersonal] = AccountReading(account: .antigravityPersonal, state: .observed,
            source: "Completed T3 turn on this instance", note: "Gemini 3 Pro · quota unknown")
        let locked = "Unlock the default keyring and check that Secret Service is running."
        snapshot.billingRevisions = [.openRouter: "fixture-revision"]
        snapshot.statuses["openRouter"] = SourceStatus(message: locked)
        snapshot.accounts[.claudeWork] = AccountReading(account: .claudeWork, state: .measured,
            windows: [QuotaWindow(label: "Weekly", remaining: 0.49), QuotaWindow(label: "Session", remaining: 99.51)],
            source: "Claude Code account cache", identity: "fixture-owner")
        let display = NoctaliaDisplay(snapshot: snapshot, now: clock, canConnect: [.claudeWork])
        let work = try #require(display.details.first { $0.id == "codexWork" })
        #expect(work.sections.flatMap(\.rows).contains { $0.value == "Unavailable" && $0.detail == reason })
        let claude = try #require(display.details.first { $0.id == "claudeWork" })
        #expect(claude.windows.map(\.value) == ["<1%", ">99%"] && claude.connected == false)
        #expect(display.details.first { $0.id == "grok" }?.connected == nil)
        let wallet = try #require(display.billing.first { $0.id == "openRouter" })
        #expect(wallet.sections.flatMap(\.rows).contains { $0.title == "Prepaid balance" && $0.detail == locked })
        for safe in ["Gemini 3 Pro · quota unknown", "Billing service returned HTTP 403.",
                     "Account totals require an account-scoped Management key with billing access.",
                     "Open Claude Code and restore your Claude Work sign-in to read reset credits."] {
            #expect(DisplayText.reason(safe) == safe)
        }
        for privateText in ["private@example.invalid · quota unknown", "Billing service returned HTTP 403. private"] {
            #expect(DisplayText.reason(privateText) != privateText)
        }
    }

    @Test func publicDisplayCannotCarryPrivateSourceTextOrCrossedOwnership() throws {
        let secret = "CANARY-private@example.invalid"
        var sample = try load(AppSnapshot.self, "input")
        let personalOwner = sample.accounts[.codexPersonal]?.identity
        sample.accounts[.codexWork]?.identity = personalOwner
        sample.accounts[.claudeWork]?.source = secret
        sample.accounts[.claudeWork]?.identity = "other-profile"
        sample.accounts[.claudeWork]?.note = secret
        sample.accounts[.claudeWork]?.windows.append(QuotaWindow(label: secret, remaining: 42))
        sample.accounts[.claudeWork]?.details = [Fact("Completed model", secret), Fact("Last recorded activity", secret), Fact("Other", secret)]
        sample.cursorBotAllowance = CursorBotAllowance(identity: secret, observedAt: clock, remaining: 51, reset: nil, shared: false)
        sample.statuses["claudeResetCredits"] = SourceStatus(message: secret)
        sample.billing[.anthropic]?.note = secret
        sample.billing[.anthropic]?.details = [Fact("Scope", secret)]
        sample.history[0].notes = [secret]
        sample.history[0].accounts[secret] = 42
        let unsupported = "T3 build 0.1.14-nightly.20261205.5772 is not verified for Codex on Linux."
        sample.statuses["codexWork"] = SourceStatus(message: unsupported)
        sample.statuses["grok"] = SourceStatus(message: "Waiting for a verified T3 Cursor account check.")
        let backend = "A verified Cursor CLI credential source is unavailable for Grok Bot."
        sample.statuses["cursorBotAllowance"] = SourceStatus(message: backend)
        let prefs = DisplayPreferences(order: [secret, "claudeWork"], enabled: [secret, "claudeWork"], windows: ["claudeWork": secret])
        let display = NoctaliaDisplay(snapshot: sample, now: clock, preferences: prefs, hosts: HostID.allCases,
                                      claudeCredits: try load(ResetCreditReading.self, "credit"),
                                      connected: [.claudeWork, .grok])
        let data = try JSONEncoder().encode(display)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(unsupported))
        #expect(json.contains(backend))
        let cursor = try #require(display.details.first { $0.id == "grok" })
        let latest = cursor.sections.flatMap(\.rows).first { $0.title == "Latest refresh" }
        #expect(latest?.value == "This Linux T3 writer has not been verified for Cursor quota.")
        #expect(!json.contains(secret))
        #expect(!json.contains("other-profile"))
        #expect(!json.contains("synthetic-claude"))
        #expect(!json.contains("fixture-wallet"))
        #expect(display.pins.map(\.id) == ["claudeWork"])
        #expect(display.pins.first?.creditCount == nil)
        #expect(display.overview.first { $0.id == "grokBot" }?.remaining == nil)
        #expect(display.overview.first { $0.id == "codexPersonal" }?.remaining == nil)
        #expect(display.overview.first { $0.id == "codexWork" }?.remaining == nil)
        #expect(NoctaliaDisplay(snapshot: sample, now: clock, preferences: DisplayPreferences(order: [], enabled: [])).pins.isEmpty)
        #expect(NoctaliaDisplay(snapshot: sample, now: clock).pins.map(\.id) == ["claudeWork", "codexPersonal"])
    }
}
