import Darwin
import Foundation

/// Reads existing profile evidence without starting a provider process.
public struct QuotaCollector: Sendable {
    private let home: URL
    private let bindingDirectory: URL
    private struct Writer: Sendable {
        var version: String
        var installed: Date
    }
    private let writer: @Sendable () -> Writer?
    private var verifiedWriterDate: Date? {
        writer().flatMap { $0.version == "0.1.14-nightly.20261205.5772" ? $0.installed : nil }
    }

    private var t3: URL { home.appendingPathComponent(".t3", isDirectory: true) }

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(home:home, bindingDirectory:PromptFuelPaths.bindingsDirectory)
    }

    public init(home: URL, bindingDirectory: URL) {
        self.home = home
        self.bindingDirectory = bindingDirectory
        self.writer = { Self.installedWriter() }
    }

    init(home: URL, bindingDirectory: URL, writerVersion: String?, writerInstalledAt: Date = .distantPast) {
        self.home = home
        self.bindingDirectory = bindingDirectory
        self.writer = { writerVersion.map { Writer(version: $0, installed: writerInstalledAt) } }
    }

    private static func installedWriter() -> Writer? {
        struct Info: Decodable { let CFBundleVersion: String }
        let bundle = URL(fileURLWithPath: "/Applications/T3 Code (Nightly).app")
        var attributes = stat()
        guard stat(bundle.path, &attributes) == 0,
              let data = try? QuotaFile.read(bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListDecoder().decode(Info.self, from: data) else { return nil }
        return Writer(version: info.CFBundleVersion, installed: Date(timeIntervalSince1970: Double(attributes.st_ctimespec.tv_sec)))
    }

    public func restoringQuotaAccounts(in saved: AppSnapshot, now: Date = Date()) async -> AppSnapshot {
        await Task.detached(priority: .utility) { self.restoredSnapshot(saved, at: now) }.value
    }

    public func readCodexCredits(_ account: AccountID, now: Date, previous: ResetCreditReading?) async throws -> ResetCreditReading? {
        let reader = CodexResetCreditSource(home: home, bindings: QuotaBindings(directory: bindingDirectory),
                                            writerInstalledAt: verifiedWriterDate)
        return try reader.read(account, now: now, previous: previous)
    }

    public func restoringCodexCredits(in saved: AppSnapshot, now: Date) async -> AppSnapshot {
        await Task.detached(priority: .utility) {
            var restored = saved
            let reader = CodexResetCreditSource(home: home, bindings: QuotaBindings(directory: bindingDirectory, allowEnrollment: false),
                                                writerInstalledAt: verifiedWriterDate)
            var current: [AccountID: ResetCreditReading] = [:]
            let policy = AdaptiveRefreshPolicyCore().nextDelay(for: .init(now: now, lastMenuOpenAt: nil,
                lowPowerModeEnabled: false, thermalPressure: .nominal))
            let freshnessInterval = 2 * Double(policy.delay.components.seconds)
            for slot in [AccountID.codexPersonal, .codexWork] {
                guard let key = slot.resetCreditSourceKey else { continue }
                let previous = saved.codexResetCredits?[slot]
                let oldStatus = saved.statuses[key]
                var status = SourceStatus(lastAttempt: oldStatus?.lastAttempt, retryAt: oldStatus?.retryAt)
                do {
                    if let reading = try reader.read(slot, now: now, previous: previous) {
                        current[slot] = reading
                        status.lastSuccess = reading.observedAt
                        if oldStatus?.message == nil, oldStatus?.lastSuccess == reading.observedAt,
                           previous?.identity == reading.identity, let deadline = oldStatus?.staleAfter {
                            status.staleAfter = deadline
                        } else {
                            status.staleAfter = reading.observedAt.addingTimeInterval(freshnessInterval)
                        }
                    } else if previous != nil || oldStatus != nil {
                        status.message = "The selected Codex account could not verify reset credits."
                    } else {
                        continue
                    }
                } catch {
                    status.message = (error as? SourceFailure)?.errorDescription ?? "The local Codex reset credit check failed."
                }
                restored.statuses[key] = status
            }
            restored.codexResetCredits = current.isEmpty ? nil : current
            return restored
        }.value
    }

    private func restoredSnapshot(_ saved: AppSnapshot, at now: Date) -> AppSnapshot {
        var restored = saved
        for slot in [AccountID.claudeWork, .codexPersonal, .codexWork, .grok] {
            guard let cached = saved.accounts[slot],
                  cached.account != slot || cached.state == .measured || cached.state == .unlimited || !cached.windows.isEmpty || cached.identity != nil else { continue }
            let decision = validateCached(cached, for: slot, at: now)
            var status = restored.statuses[slot.rawValue] ?? SourceStatus()
            switch decision {
            case .verified(let windows):
                restored.accounts[slot]?.windows = windows
                continue
            case .stale(let reason):
                status.message = status.message ?? reason
                status.staleAfter = min(now, status.staleAfter ?? now)
            case .clear(let reason):
                restored.accounts[slot] = AccountReading(account: slot, state: .unavailable, source: "Account verification", note: reason)
                status.lastSuccess = nil
                status.staleAfter = nil
                status.message = reason
            }
            restored.statuses[slot.rawValue] = status
        }
        return restored
    }

    private enum CacheDecision { case verified([QuotaWindow]), stale(String), clear(String) }

    private func validateCached(_ cached: AccountReading, for slot: AccountID, at now: Date) -> CacheDecision {
        guard cached.account == slot, let identity = cached.identity else { return .clear("The saved quota has no verified owner for this account.") }
        guard cached.state != .unlimited else { return .clear("A current provider reading is needed to verify this allowance.") }
        do {
            let current = try readLocal(slot, now: now, previous: cached, allowEnrollment: false)
            let emptyObservation = current.state == .unavailable && current.windows.isEmpty && current.observedAt != nil &&
                cached.state == .unavailable && cached.windows.isEmpty
            guard current.account == slot, current.identity == identity, current.state == .measured || emptyObservation else {
                return .clear(current.note ?? "The selected profile could not verify this saved allowance.")
            }
            let upgraded = zip(cached.windows, current.windows).map { saved, verified in
                var window = saved
                if window.kind == nil { window.kind = verified.kind }
                if window.generalWeekly == nil { window.generalWeekly = verified.generalWeekly }
                return window
            }
            if current.state != cached.state || current.windows.count != cached.windows.count || current.windows != upgraded {
                return .stale("The selected account has a newer quota observation.")
            }
            return .verified(current.windows)
        } catch SourceFailure.unavailable(let reason) {
            // QuotaContinuity only emits this failure for a matching native identity and an existing binding.
            return .stale(reason)
        } catch SourceFailure.identityChanged(let reason) {
            return .clear(reason)
        } catch {
            return .clear("The saved quota owner could not be verified.")
        }
    }

    public func read(_ account: AccountID, now: Date, previous: AccountReading? = nil) async throws -> AccountReading {
        try readLocal(account, now: now, previous: previous, allowEnrollment: true)
    }

    private func readLocal(_ account: AccountID, now: Date, previous: AccountReading?, allowEnrollment: Bool) throws -> AccountReading {
        let source = "Selected T3 profile"
        func unknown(_ reason: String) -> AccountReading {
            AccountReading(account: account, state: .unavailable, source: source, note: reason)
        }

        guard let settings = try? QuotaFile.decode(QuotaSettings.self, at: t3.appendingPathComponent("userdata/settings.json")),
              let instance = settings.selected(account, home: home) else {
            return unknown("The selected profile is missing or ambiguous.")
        }

        if instance.row.enabled == false {
            return AccountReading(account: account, state: .disconnected, source: source, note: "Disabled in T3 Code.")
        }
        guard instance.row.usageAccess == "allowed" else {
            return unknown("Usage access is disabled for this T3 profile.")
        }

        if account == .antigravityWork || account == .antigravityPersonal {
            return observed(account: account, instance: instance.id, driver: instance.row.driver, now: now)
        }

        let bindings = QuotaBindings(directory: bindingDirectory, allowEnrollment: allowEnrollment)
        let url = t3.appendingPathComponent("caches").appendingPathComponent(instance.id + ".json")
        if account == .grok {
            guard settings.providerInstances.values.filter({ $0.driver == "cursor" && $0.enabled != false }).count == 1 else {
                return unknown("More than one enabled Cursor profile can supply these quota checks.")
            }
            let activeWriter = verifiedWriterDate
            var reading = try CursorProfileQuota(home: home, snapshotURL: url).reading(
                bindings: bindings, writerInstalledAt: activeWriter, now: now, previous: previous)
            if let activity = ModelObservation.latest(instance: instance.id, driver: instance.row.driver,
                                                       database: t3.appendingPathComponent("userdata/statev2.sqlite"), now: now) {
                reading.details.append(Fact("Activity source", "Selected T3 instance · signed-in user unverified"))
                if let model = activity.model { reading.details.append(Fact("Completed model", model)) }
                reading.details.append(Fact("Last recorded activity", activity.date.formatted(date: .abbreviated, time: .shortened)))
            }
            return reading
        }
        let snapshot = try? QuotaFile.decode(T3QuotaSnapshot.self, at: url, maximum: 4 << 20)
        if account == .claudeWork {
            guard let cache = try? QuotaFile.decode(ClaudeProfileQuota.self, at: home.appendingPathComponent(".claude.json"), maximum: 8 << 20) else {
                return unknown("Waiting for a readable selected Claude Code profile.")
            }
            let owner = cache.oauthAccount
            let identity = QuotaIdentity(email: owner.emailAddress, organization: owner.organizationUuid, subject: owner.accountUuid)
            if snapshot?.contradicts(instance: instance.id, driver: instance.row.driver, owner: identity) == true {
                return unknown("The selected T3 login does not match the saved Claude profile.")
            }
            return try cache.reading(boundBy: bindings, at: now, previous: previous)
        }
        let readIdentity: () throws -> QuotaIdentity = {
            let profile = account == .codexWork ? ".codex_work" : ".codex"
            return try QuotaIdentity.codex(profile: home.appendingPathComponent(profile))
        }
        guard let selected = try? readIdentity() else {
            return unknown("The selected profile has no readable account identity.")
        }
        let other = home.appendingPathComponent(account == .codexWork ? ".codex" : ".codex_work")
        if let sibling = try? QuotaIdentity.codex(profile: other), sibling.digest == selected.digest {
            return unknown("Both Codex profiles currently identify the same account.")
        }
        let identity = selected.digest
        let existing = try bindings.existing(account, matches: identity)
        guard existing != false else {
            return unknown("Account changed. Restore the selected profile to read this pin.")
        }
        let continuity = QuotaContinuity(account: account, identity: identity, bound: existing == true, previous: previous)
        func savedOrStale(_ reason: String) throws -> AccountReading {
            let saved = home.appendingPathComponent("Library/Application Support/CodexBar/codex-account-snapshots.json")
            guard (try? readIdentity()) == selected else { return unknown("The selected account changed during this read.") }
            guard let file = try? QuotaFile.decode(CodexBarProfileQuota.self, at: saved, maximum: 4 << 20),
                  let reading = file.reading(for: account, owner: selected, now: now) else {
                return try continuity.transient(unknown(reason))
            }
            guard (try? readIdentity()) == selected, try bindings.matchesOrEnrolls(account, digest: identity) else {
                return unknown("The selected account changed during this read.")
            }
            return try continuity.newest(reading)
        }

        guard (try? readIdentity()) == selected else { return unknown("The selected account changed during this read.") }
        let check = CodexQuotaCheck(snapshot: snapshot, instance: instance.id, driver: instance.row.driver,
                                   owner: selected, writerInstalledAt: verifiedWriterDate, now: now)
        let limits: T3QuotaSnapshot.Limits
        let timestamp: Date
        switch check {
        case .denied(let reason): return unknown(reason)
        case .transient(let reason): return try savedOrStale(reason)
        case .verified(let checkedLimits, let checkedTime): (limits, timestamp) = (checkedLimits, checkedTime)
        }

        guard let metrics = limits.reportedWindows else {
            return try savedOrStale("The source did not supply a readable list of quota windows.")
        }
        var windows: [QuotaWindow] = []
        for metric in metrics {
            guard metric.usedPercent.isFinite, (0...100).contains(metric.usedPercent) else {
                return try savedOrStale("The source returned an invalid percentage.")
            }
            guard ["session", "daily", "weekly", "monthly", "custom", "other"].contains(metric.kind),
                  !metric.label.isEmpty, metric.label.utf8.count <= 100,
                  !metric.label.contains("@"), metric.label.rangeOfCharacter(from: .controlCharacters) == nil else {
                return try savedOrStale("The source returned an unrecognized quota window.")
            }
            let reset = metric.resetsAt.flatMap(QuotaDate.parse)
            guard metric.resetsAt == nil || reset != nil else { return try savedOrStale("The reset timestamp is malformed.") }
            var start: Date?
            if let duration = metric.windowDurationMins, let reset, duration.isFinite, duration > 0, duration <= 366 * 24 * 60 {
                start = reset.addingTimeInterval(-60 * duration)
            }
            windows.append(QuotaWindow(label: metric.label, remaining: 100 - metric.usedPercent,
                                       start: start, reset: reset, kind: metric.kind, generalWeekly: metric.codexGeneralWeekly))
        }

        guard try bindings.matchesOrEnrolls(account, digest: identity) else {
            return unknown("Account changed. Restore the selected profile to read this pin.")
        }
        if windows.isEmpty {
            return try continuity.newest(AccountReading(account: account, state: .unavailable, observedAt: timestamp,
                                  source: source, note: "This account did not report a quota window.", identity: identity))
        }
        return try continuity.newest(AccountReading(account: account, state: .measured, windows: windows, observedAt: timestamp,
                              source: "T3 scoped Codex app-server", identity: identity))
    }

    private func observed(account: AccountID, instance: String, driver: String, now: Date) -> AccountReading {
        let actual = ModelObservation.latest(instance: instance, driver: driver,
                                             database: t3.appendingPathComponent("userdata/statev2.sqlite"), now: now)
        let known = "The selected Antigravity profile does not report a remaining allowance."
        var facts = [Fact("Provider quota reset", "Unconfirmed")]
        if actual != nil {
            facts.append(Fact("Activity source", "Selected T3 instance · signed-in user unverified"))
        }
        if let model = actual?.model { facts.append(Fact("Completed model", model)) }
        return AccountReading(account: account, state: actual == nil ? .unavailable : .observed,
                              observedAt: actual?.date, source: actual == nil ? "Profile evidence" : "Completed T3 turn on this instance",
                              note: actual.map { ($0.model ?? "Model activity") + " · quota unknown" } ?? known,
                              details: facts + [Fact("Quota", known)])
    }
}
