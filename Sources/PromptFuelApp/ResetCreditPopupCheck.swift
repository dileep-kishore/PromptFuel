import AppKit
import PromptFuelCore

extension NativeUICheck {
    static func checkResetCreditPopup(_ menu: MenuController) async throws {
        let model = menu.model
        let now = Date()
        let old = now.addingTimeInterval(-3660)
        let later = now.addingTimeInterval(86400)
        let owner = "fixture-owner"
        var data = sample(at: now)
        data.statuses[ClaudeResetCredits.sourceKey] = nil
        data.accounts[.claudeWork]?.identity = owner
        data.accounts[.codexPersonal]?.identity = owner + "-personal"
        data.accounts[.codexWork]?.identity = owner + "-work"
        data.codexResetCredits = [
            .codexPersonal: ResetCreditReading(identity: owner + "-personal", source: "Bound personal credit fixture",
                observedAt: old, inventory: .aggregate(count: 2, nextExpiry: later), cached: true),
            .codexWork: ResetCreditReading(identity: owner + "-work", source: "Bound work credit fixture",
                observedAt: now, inventory: .aggregate(count: 0, nextExpiry: nil))
        ]
        model.snapshot = data
        model.claudeResetCredits = ResetCreditReading(identity: owner, source: "Verified Claude credit fixture", observedAt: now,
            inventory: .items([ResetCreditItem(scope: .fable, expiresAt: later), ResetCreditItem(scope: .weekly)], partial: false))
        let noDate = ResetCreditReading(identity: owner, source: "Fixture", observedAt: now, inventory: .aggregate(count: 2, nextExpiry: nil))
        try require(ResetCreditDisplay(reading: noDate, message: nil, now: now).expiry == "Expiry not reported",
                    "A summary without an expiry claimed the credits would never expire")
        var partial = noDate
        partial.inventory = .items([ResetCreditItem(expiresAt: later)], partial: true)
        try require(ResetCreditDisplay(reading: partial, message: nil, now: now).value == "At least 1 available" &&
                    ResetCreditDisplay(reading: partial, message: nil, now: later).value == "Not reported",
                    "Expiry of the only verified partial credit produced a confirmed zero")
        defer {
            menu.closeMenu()
            model.claudeResetCredits = nil
        }
        menu.toggleMenu()
        func ordered(_ entries: [AccessibleEntry], _ labels: [String]) -> Bool {
            var remainder = entries[...]
            for label in labels {
                guard let match = remainder.firstIndex(where: { $0.contains(label) }) else { return false }
                remainder = remainder.suffix(from: remainder.index(after: match))
            }
            return true
        }
        let title = ResetCreditDisplay.title
        try await assertPanel(menu.panel, "Overview lost account credit counts or leaked credit details into subscription rows") { entries in
            let personal = entries.first { $0.id == "PromptFuel.account.codexPersonal" }
            let work = entries.first { $0.id == "PromptFuel.account.codexWork" }
            let claude = entries.first { $0.id == "PromptFuel.account.claudeWork" }
            return personal?.contains("2 reset credits") == true && work?.contains("0 reset credits") == true &&
                claude?.contains("2 reset credits") == true &&
                !entries.contains { $0.id == "PromptFuel.connectClaude" || $0.contains(ResetCreditDisplay.localDate(later)) ||
                                     $0.contains("1h 1m ago") || $0.contains("Bound personal credit fixture") }
        }
        try await clickControl("PromptFuel.account.codexPersonal", in: menu.panel)
        try await assertPanel(menu.panel, "Codex Personal details lost the credit expiry or original source age") {
            $0.contains { $0.contains("Next expiry " + ResetCreditDisplay.localDate(later)) } &&
            $0.contains { $0.contains("Bound personal credit fixture") && $0.contains("Cached · 1h") }
        }
        menu.navigation.account = .claudeWork
        try await assertPanel(menu.panel, "Claude credit scopes, expiry, or Weekly → Resets → credits → Pace order missing") { entries in
            ordered(entries, ["WEEKLY", "Resets", title, "Fable", "No expiry", "Pace", "SOURCE"]) &&
                entries.contains { $0.contains("Expires " + ResetCreditDisplay.localDate(later)) } &&
                entries.filter { $0.contains(title) }.count == 1
        }

        menu.navigation.account = .codexWork
        try await assertPanel(menu.panel, "A Codex Work account without a Weekly window hid its zero credits or attached Personal credits") {
            ordered($0, [title, "SOURCE", "Open Codex usage"]) &&
                $0.contains { $0.contains("0 available") } && !$0.contains { $0.contains("2 available") }
        }
        data.accounts[.codexPersonal]?.windows = [
            QuotaWindow(label: "Subscription cycle", remaining: 28, kind: "weekly", generalWeekly: true),
            QuotaWindow(label: "Session", remaining: 50)
        ]
        menu.navigation.account = .codexPersonal
        model.snapshot = data
        try await assertPanel(menu.panel, "A Weekly window without a date misplaced credits or reported an invented reset") {
            ordered($0, ["SUBSCRIPTION CYCLE", "Allowance left", title, "SESSION", "SOURCE"]) &&
                !$0.contains { $0.contains("Resets") }
        }
        data.accounts[.claudeWork]?.windows = [
            QuotaWindow(label: "Weekly · Fable", remaining: 60, start: now.addingTimeInterval(-3 * 86400),
                        reset: now.addingTimeInterval(4 * 86400)),
            QuotaWindow(label: "Session", remaining: 70)
        ]
        menu.navigation.account = .claudeWork
        model.snapshot = data
        try await assertPanel(menu.panel, "The account-level credit section was attached to the model-specific Weekly window") {
            ordered($0, ["WEEKLY · FABLE", "SESSION", title, "SOURCE"])
        }
        data.accounts[.claudeWork] = nil
        model.claudeResetCredits = nil
        data.statuses[ClaudeResetCredits.sourceKey] = SourceStatus(message: ClaudeResetCredits.permissionNeeded)
        model.snapshot = data
        try await assertPanel(menu.panel, "Claude without quota needs a separate accessible consent button and usage link") { entries in
            entries.contains { $0.contains(title) } &&
                entries.contains { $0.id == "PromptFuel.connectClaude" && $0.role == "AXButton" } &&
                entries.contains { $0.id == "PromptFuel.usage.claudeWork" && $0.contains("Open Claude usage") }
        }
        menu.navigation.account = nil
        try await assertPanel(menu.panel, "Overview must expose one separate Claude consent button without flagging a global failure") { entries in
            entries.contains { $0.id == "PromptFuel.account.claudeWork" } &&
                entries.filter { $0.id == "PromptFuel.connectClaude" && $0.role == "AXButton" }.count == 1 &&
                !entries.contains { $0.id == "PromptFuel.usage.claudeWork" ||
                                     $0.contains("needs attention") || $0.contains("need attention") }
        }
        data.statuses[ClaudeResetCredits.sourceKey] = nil
        data.accounts[.claudeWork] = AccountReading(account: .claudeWork, state: .unavailable,
            source: "Offline fixture", note: "Enable the selected Claude Work profile.")
        data.accounts[.codexWork] = AccountReading(account: .codexWork, state: .unavailable,
            source: "Offline fixture", note: "No verified Work quota.")
        model.snapshot = data
        try await assertPanel(menu.panel, "Overview lost the independent zero or exposed the full recovery instructions") { entries in
            entries.contains { $0.id == "PromptFuel.account.codexWork" && $0.contains("0 reset credits") } &&
                !entries.contains { $0.contains("Enable the selected Claude Work profile.") }
        }
        try await clickControl("PromptFuel.account.claudeWork", in: menu.panel)
        try await assertPanel(menu.panel, "Claude details omitted the profile recovery instructions") { entries in
            entries.contains { $0.contains("Enable the selected Claude Work profile.") }
        }
        menu.closeMenu()

        // Leave room before the ordinary minute tick so only the credit deadline can pass this check.
        let clock = Date()
        let throughMinute = 60 - clock.timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
        if throughMinute < 4 { try await Task.sleep(for: .seconds(throughMinute + 0.15)) }
        let expires = Date().addingTimeInterval(1.1)
        data.codexResetCredits?[.codexPersonal] = ResetCreditReading(identity: owner + "-personal", source: "Expiry fixture",
            observedAt: now, inventory: .aggregate(count: 2, nextExpiry: expires))
        model.snapshot = data
        menu.toggleMenu()
        try require(accessibleEntries(menu.panel).contains {
            $0.id == "PromptFuel.account.codexPersonal" && $0.contains("2 reset credits")
        }, "The frame before credit expiry omitted the active inventory")
        try await assertPanel(menu.panel, "An open popup did not expire the credit inventory on its real sub-minute timer") { entries in
            menu.panel.isVisible && model.now >= expires && entries.contains {
                $0.id == "PromptFuel.account.codexPersonal" && !$0.contains("2 reset credits")
            }
        }
        try await clickControl("PromptFuel.account.codexPersonal", in: menu.panel)
        try await assertPanel(menu.panel, "Expired aggregate credits lost the pending count in Details") {
            $0.contains { $0.contains(title) && $0.contains("Awaiting updated count") }
        }
        print("ResetCreditPopupCheck overview=account-scoped details=ordered consent=separate-button subminute_expiry=observed")
    }
}
