import Foundation

public extension DisplayPreferences {
    static func supports(window: String) -> Bool { DisplayText.window(window) }
}

enum DisplayText {
    static func window(_ label: String) -> Bool {
        switch label {
        case "Weekly", "Session", "Daily", "Monthly", "Primary", "Secondary", "Tertiary",
             "Overall", "Cursor Models", "Other Models", "5h", "5-hour", "7-day",
             "5 hours", "7 days", "Weekly · Opus", "Weekly · Sonnet", "Weekly · Haiku":
            return true
        default:
            guard label.hasPrefix("Weekly · ") else { return false }
            return model(String(label.dropFirst("Weekly · ".count)))
        }
    }

    static func model(_ name: String) -> Bool {
        // A provider's display name is untrusted. Admit model families, versions and known SKU suffixes only.
        if UsageEvent.isPublicWorkModel(name) { return true }
        return name.utf8.count <= 72 && name.range(of: #"\A(?:claude[- ](?:opus|sonnet|haiku|fable)(?:[- .][0-9]{1,8}){0,4}|gemini[- ][0-9](?:[.-][0-9])?(?:[- ](?:pro|flash|lite|preview|thinking|high|low)){1,4}|gpt[- ][0-9](?:[.-][0-9])?(?:[- ](?:pro|codex|mini|max|nano)){0,3}|grok[- ][0-9](?:\.[0-9])?(?:[- ](?:build|bot|fast|thinking)){0,2}|(?:Opus|Sonnet|Haiku|Fable)(?: [0-9](?:\.[0-9])?)?)\z"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func source(_ name: String) -> String {
        switch name {
        case "Selected T3 profile", "Claude Code account cache", "T3 scoped Codex app-server", "T3 Cursor account check",
             "CodexBar saved account snapshot", "Selected Cursor profile", "Account verification", "Profile evidence",
             "Completed T3 turn on this instance", "Claude subscription OAuth", "Cursor dashboard":
            return name
        default: return "Selected profile"
        }
    }

    static func reason(_ text: String?) -> String? {
        guard let text else { return nil }
        switch text {
        case "Waiting for a verified T3 Cursor account check.":
            return "This Linux T3 writer has not been verified for Cursor quota."
        case "The selected profile is missing or ambiguous.", "Usage access is disabled for this T3 profile.",
             "The selected T3 login does not match the saved Claude profile.", "Both Codex profiles currently identify the same account.",
             "Waiting for a readable selected Claude Code profile.", "The selected profile has no readable account identity.",
             "Disabled in T3 Code.", "Account changed. Restore the selected profile to read this pin.",
             "The selected account changed during this read.", "This account did not report a quota window.",
             "This T3 cache writer has not been verified for account changes.",
             "Waiting for an account-bound reading from the verified T3 build.", "Waiting for an account-bound Codex health check.",
             "The selected T3 and Cursor profiles could not verify the same signed-in user.",
             "Waiting for a readable T3 Cursor account check.",
             "The selected Antigravity profile does not report a remaining allowance.",
             "The source timed out.", "Provider requested a later retry.",
             "The saved quota owner could not be verified.", "Waiting for the verified T3 Codex server to run.",
             "The installed T3 package changed. Waiting for a verified Codex writer.",
             "No single installed T3 nightly package could be verified.", "The installed T3 build could not be identified.",
             "The selected Codex account or T3 writer changed during this read.",
             "A verified Cursor CLI credential source is unavailable for Grok Bot.", "Waiting for a signed-in Cursor profile.",
             "Account changed. Restore the selected Cursor profile to read this pin.", "The selected Cursor profile requires usage access.",
             "Waiting for a Cursor allowance from a verified account check.", "The selected Cursor account changed during this read.",
             "More than one enabled Cursor profile can supply these quota checks.", "The dashboard account does not match the selected Cursor profile.",
             "Unlock the default keyring and check that Secret Service is running.", "The saved billing item could not be verified.",
             "Add a billing credential in API settings.", "Account totals require an account-scoped Management key with billing access.",
             "This key cannot read account Activity.", "This key cannot read its spending cap.",
             "Anthropic has not published costs for this period yet.", "Reported organization costs. Open billing for the prepaid balance.",
             "Billing report exceeded its pagination limit.", "Billing report exceeded its size limit.",
             "Billing service returned an incomplete or invalid report.", "Billing service returned an invalid response.",
             "Billing service could not be reached.", "Activity window changed during the refresh.",
             "Verify the selected Claude Work profile before reading its reset credits.",
             "Open Claude Code and restore your Claude Work sign-in to read reset credits.",
             "The selected Claude account or organization has changed. Restore your bound Claude Work profile.",
             "Enable usage access for the selected Claude Work profile in T3 Code.",
             "Anthropic could not verify this sign-in as the selected Claude Work account and organization.",
             "PromptFuel could not determine the installed Claude Code version.",
             "The Claude reset-credit service could not return a readable response.",
             "Claude reset credits are unavailable for this sign-in (HTTP 403). Open Claude usage to check availability.",
             "Claude reset credits are unavailable for this request (HTTP 400). Open Claude usage to check availability.",
             "The selected Claude profile has no identified account.", "Account changed. Restore the selected Claude profile to read this pin.",
             "Waiting for an account-bound Claude usage reading.", "Waiting for a usage reading owned by the selected Claude account.",
             "Waiting for a supported usage reading dated after this profile selection.", "The usage reading has a future timestamp.",
             "The account reported no subscription windows.", "Waiting for a verified Codex reset credit observation.":
            return text
        default:
            guard text.utf8.count <= 256 else { return "The source could not verify a current reading." }
            let suffix = " · quota unknown"
            if text.hasSuffix(suffix) {
                let name = String(text.dropLast(suffix.count))
                if name == "Model activity" || model(name) { return text }
            }
            for provider in BillingID.allCases {
                if text == "\(provider.label) denied access. Check the organization billing credential." ||
                    text == "\(provider.label) denied access. Check the billing credential and its reporting permissions." { return text }
            }
            if text.range(of: #"\A(?:Billing service|The Claude reset-credit service) returned HTTP [1-5][0-9]{2}\.\z"#,
                          options: .regularExpression) != nil { return text }
            if text.utf8.count <= 120,
               text.range(of: #"\AT3 build [0-9]{1,3}(?:\.[0-9]{1,3}){2}[-_]nightly\.[0-9]{8}\.[0-9]{1,9}(?:-[0-9]{1,5})? is not verified for Codex on Linux\.\z"#, options: .regularExpression) != nil {
                return text
            }
            if ClaudeResetCredits.needsPermission(text) { return "Connect Claude to read reset credits for this profile." }
            if CursorBotDashboard.needsPermission(text) { return "Connect Cursor to read this profile’s dashboard." }
            return "The source could not verify a current reading."
        }
    }

    static func sanitized(_ raw: AppSnapshot, now: Date) -> AppSnapshot {
        var snapshot = raw
        for (id, var item) in raw.accounts {
            guard item.account == id, item.observedAt.map({ $0 <= now }) != false else {
                snapshot.accounts.removeValue(forKey: id)
                continue
            }
            item.windows = item.windows.filter { window($0.label) && $0.remaining.isFinite && (0...100).contains($0.remaining) }
            if item.state == .observed && (id == .antigravityWork || id == .antigravityPersonal) {
                let name = item.details.first { $0.label == "Completed model" && model($0.value) }?.value
                item.note = (name ?? "Model activity") + " · quota unknown"
            } else {
                item.note = reason(item.note)
            }
            item.source = source(item.source)
            item.details = item.details.compactMap { fact in
                switch (fact.label, fact.value) {
                case ("Completed model", let name) where model(name): return fact
                case ("Provider quota reset", "Unconfirmed"), ("Weekly reset", "Unconfirmed"): return Fact("Provider quota reset", "Unconfirmed")
                case ("Quota", "The selected Antigravity profile does not report a remaining allowance."),
                     ("Activity source", "Selected T3 instance · signed-in user unverified"),
                     ("Allowance", "Current billing cycle for the selected Cursor account"): return fact
                case ("Monthly spending limit used", let value) where value.range(of: #"\A[0-9]{1,3}(?:[.,][0-9]{1,2})?%\z"#, options: .regularExpression) != nil: return fact
                case ("Last recorded activity", let value):
                    let style = Date.FormatStyle(date: .abbreviated, time: .shortened)
                    guard let date = try? style.parse(value), date <= now else { return nil }
                    return Fact(fact.label, date.formatted(date: .abbreviated, time: .shortened))
                default: return nil
                }
            }
            snapshot.accounts[id] = item
        }
        if let p = snapshot.accounts[.codexPersonal]?.identity, p == snapshot.accounts[.codexWork]?.identity {
            snapshot.accounts.removeValue(forKey: .codexPersonal)
            snapshot.accounts.removeValue(forKey: .codexWork)
        }
        if let bot = raw.cursorBotAllowance, bot.observedAt > now ||
            snapshot.accounts[.grok]?.identity.map({ $0 != bot.identity }) == true {
            snapshot.cursorBotAllowance = nil
        }
        for (key, var status) in raw.statuses {
            status.message = reason(status.message)
            snapshot.statuses[key] = status
        }
        for (id, var item) in raw.billing {
            guard raw.billingRevisions?[id] != nil, item.provider == id,
                  item.observedAt.map({ $0 <= now }) != false else {
                snapshot.billing.removeValue(forKey: id)
                continue
            }
            item.note = reason(item.note)
            item.observations = item.observations?.mapValues { observation in
                var safe = observation
                safe.note = reason(observation.note)
                return safe
            }
            snapshot.billing[id] = item
        }
        return snapshot
    }
}
