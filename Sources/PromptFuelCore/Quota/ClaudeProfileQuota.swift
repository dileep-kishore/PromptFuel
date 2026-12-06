import Foundation

/// Claude Code atomically saves the source account UUID and the original fetch time beside its utilization payload.
struct ClaudeProfileQuota: Decodable {
    struct Account: Decodable {
        let accountUuid, organizationUuid, emailAddress: String
        let profileFetchedAt: Double?
    }
    struct Usage: Decodable {
        struct LegacyWindow: Decodable {
            let utilization: Double?
            let utilization_precise: Double?
            let resets_at: String?
        }
        struct Limit: Decodable {
            struct Scope: Decodable {
                struct Model: Decodable { let display_name: String? }
                let model: Model?
            }
            let kind: String
            let percent, percent_precise: Double?
            let resets_at: String?
            let scope: Scope?
        }
        struct Spend: Decodable { let percent: Double?; let enabled: Bool? }
        struct Payload: Decodable {
            let five_hour, seven_day, seven_day_opus, seven_day_sonnet: LegacyWindow?
            let limits: [Limit]?
            let spend: Spend?
        }
        let accountUuid: String?
        let fetchedAtMs: Double?
        let utilization: Payload?

        enum CodingKeys: String, CodingKey { case accountUuid, fetchedAtMs, utilization }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            accountUuid = try? fields.decode(String.self, forKey: .accountUuid)
            fetchedAtMs = try? fields.decode(Double.self, forKey: .fetchedAtMs)
            utilization = try? fields.decode(Payload.self, forKey: .utilization)
        }
    }
    let oauthAccount: Account
    let cachedUsageUtilization: Usage?

    enum CodingKeys: String, CodingKey { case oauthAccount, cachedUsageUtilization }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        oauthAccount = try fields.decode(Account.self, forKey: .oauthAccount)
        cachedUsageUtilization = try? fields.decode(Usage.self, forKey: .cachedUsageUtilization)
    }

    func reading(boundBy bindings: QuotaBindings, at now: Date, previous: AccountReading?) throws -> AccountReading {
        let source = "Claude Code account cache"
        func unknown(_ reason: String) -> AccountReading {
            AccountReading(account: .claudeWork, state: .unavailable, source: source, note: reason)
        }
        let profile = oauthAccount
        guard !profile.emailAddress.isEmpty, !profile.accountUuid.isEmpty, !profile.organizationUuid.isEmpty else {
            return unknown("The selected Claude profile has no identified account.")
        }
        let identity = QuotaIdentity(email: profile.emailAddress, organization: profile.organizationUuid, subject: profile.accountUuid).digest
        let existing = try bindings.existing(.claudeWork, matches: identity)
        guard existing != false else {
            return unknown("Account changed. Restore the selected Claude profile to read this pin.")
        }
        let continuity = QuotaContinuity(account: .claudeWork, identity: identity, bound: existing == true, previous: previous)
        guard let usage = cachedUsageUtilization, let owner = usage.accountUuid, !owner.isEmpty else {
            return try continuity.transient(unknown("Waiting for an account-bound Claude usage reading."))
        }
        guard owner == profile.accountUuid else {
            return unknown("Waiting for a usage reading owned by the selected Claude account.")
        }
        guard let fetchedAt = usage.fetchedAtMs, let profileTime = profile.profileFetchedAt,
              profileTime > 0, fetchedAt >= profileTime, let payload = usage.utilization else {
            return try continuity.transient(unknown("Waiting for a supported usage reading dated after this profile selection."))
        }
        let at = Date(timeIntervalSince1970: fetchedAt / 1000)
        guard at <= now.addingTimeInterval(60) else {
            return try continuity.transient(unknown("The usage reading has a future timestamp."))
        }
        guard try bindings.matchesOrEnrolls(.claudeWork, digest: identity) else {
            return unknown("Account changed. Restore the selected Claude profile to read this pin.")
        }
        var windows: [QuotaWindow] = []
        func add(_ label: String, percent: Double?, reset: String?, hours: Double) {
            guard let used = percent, used.isFinite, used >= 0, label.utf8.count <= 100,
                  !label.contains("@"), label.rangeOfCharacter(from: .controlCharacters) == nil,
                  !windows.contains(where: { $0.label == label }) else { return }
            let end = reset.flatMap(QuotaDate.parse)
            guard reset == nil || end != nil else { return }
            windows.append(QuotaWindow(label: label, remaining: max(0, 100 - used),
                                       start: end?.addingTimeInterval(-hours * 3600), reset: end, generalWeekly: label == "Weekly"))
        }
        func addLegacy(_ label: String, _ value: Usage.LegacyWindow?, hours: Double) {
            add(label, percent: value?.utilization_precise ?? value?.utilization, reset: value?.resets_at, hours: hours)
        }
        addLegacy("Weekly", payload.seven_day, hours: 168)
        addLegacy("Session", payload.five_hour, hours: 5)
        for row in payload.limits ?? [] {
            let percent = row.percent_precise ?? row.percent
            switch row.kind {
            case "weekly_all": add("Weekly", percent: percent, reset: row.resets_at, hours: 168)
            case "weekly_scoped":
                if let model = row.scope?.model?.display_name, !model.isEmpty {
                    add("Weekly · " + model, percent: percent, reset: row.resets_at, hours: 168)
                }
            default: continue
            }
        }
        addLegacy("Weekly · Opus", payload.seven_day_opus, hours: 168)
        addLegacy("Weekly · Sonnet", payload.seven_day_sonnet, hours: 168)
        var details: [Fact] = []
        if let spend = payload.spend, spend.enabled == true, let percent = spend.percent, percent.isFinite, percent >= 0 {
            details.append(Fact("Monthly spending limit used", percent.formatted(.number.precision(.fractionLength(0...2))) + "%"))
        }
        return try continuity.newest(AccountReading(account: .claudeWork, state: windows.isEmpty ? .unavailable : .measured,
                              windows: windows, observedAt: at, source: source,
                              note: windows.isEmpty ? "The account reported no subscription windows." : nil,
                              identity: identity, details: details))
    }
}
