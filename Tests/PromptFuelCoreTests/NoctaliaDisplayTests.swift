import Foundation
import Testing
@testable import PromptFuelCore

@Suite struct NoctaliaDisplayTests {
    private let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("NoctaliaFixtures")
    private let clock = Date(timeIntervalSince1970: 1_796_558_400)

    private func load<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: directory.appendingPathComponent(name + ".json")))
    }

    @Test func projectedFixtureHidesUnconnectedCredits() throws {
        let sample = try load(AppSnapshot.self, "input")
        let credits = try load(ResetCreditReading.self, "credit")
        let noGrant = NoctaliaDisplay(snapshot: sample, now: clock, claudeCredits: credits)
        #expect(noGrant.overview.first { $0.id == "grokBot" }?.remaining == nil)
        #expect(noGrant.overview.first { $0.id == "claudeWork" }?.creditCount == nil)
        let pins = ["claudeWork", "codexPersonal", "openRouter"]
        let display = NoctaliaDisplay(snapshot: sample, now: clock, preferences: DisplayPreferences(order: pins, enabled: pins),
                                      budgetUSD: 100, hosts: HostID.allCases,
                                      claudeCredits: credits, connected: [.claudeWork, .grok])
        #expect(display.pins.map(\.id) == pins)
        #expect(display.overview.map(\.id) == ["claudeWork", "codexPersonal", "codexWork", "antigravityWork",
                                               "antigravityPersonal", "grok", "grokBot", "openRouter"])
        #expect(display.overview.filter { $0.reset?.hasPrefix("Resets ") == true }.map(\.id)
                == ["claudeWork", "codexPersonal", "codexWork", "antigravityWork", "grok", "grokBot"])
        // Tests/Noctalia/ui.lua renders this projection through the plugin.
        if let output = ProcessInfo.processInfo.environment["PROMPTFUEL_PROJECTION_OUTPUT"] {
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
        let unsupported = "The installed T3 package changed. Waiting for its Codex server to restart."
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
