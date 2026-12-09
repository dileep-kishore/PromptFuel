#if os(macOS)
import Darwin
#endif
import Foundation

/// Reads existing profile evidence without starting a provider process.
public struct QuotaCollector: Sendable {
    private let home: URL
    private let bindingDirectory: URL
    private let writer: @Sendable () -> QuotaWriter

    public func codexWriterDiagnostic() -> String? { writer().diagnostic }

    private var t3: URL { home.appendingPathComponent(".t3", isDirectory: true) }

    public init() {
        let home = PromptFuelPaths.homeDirectory
        self.init(home:home, bindingDirectory:PromptFuelPaths.bindingsDirectory)
    }

    public init(home: URL, bindingDirectory: URL) {
        self.home = home
        self.bindingDirectory = bindingDirectory
#if os(Linux)
        self.writer = { LinuxQuotaWriter.inspect() }
#else
        self.writer = { Self.installedWriter() }
#endif
    }

    init(home: URL, bindingDirectory: URL, writerInstalledAt: Date?) {
        self.init(home: home, bindingDirectory: bindingDirectory, writer: { .mac(writerInstalledAt) })
    }

    init(home: URL, bindingDirectory: URL, writer: @escaping @Sendable () -> QuotaWriter) {
        self.home = home
        self.bindingDirectory = bindingDirectory
        self.writer = writer
    }

#if os(macOS)
    /// Any T3 build qualifies; its install time bounds which cache samples can count.
    static func installedWriter(bundle: URL = URL(fileURLWithPath: "/Applications/T3 Code (Nightly).app")) -> QuotaWriter {
        struct Info: Decodable { let CFBundleVersion: String }
        var before = stat(), after = stat()
        guard stat(bundle.path, &before) == 0,
              let data = try? QuotaFile.read(bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListDecoder().decode(Info.self, from: data),
              !info.CFBundleVersion.isEmpty,
              // A bundle replaced during the plist read would pair one install's time with another's files.
              stat(bundle.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { return .mac(nil) }
        return .mac(Date(timeIntervalSince1970: Double(before.st_ctimespec.tv_sec) + Double(before.st_ctimespec.tv_nsec) / 1e9))
    }
#endif

    public func restoringQuotaAccounts(in saved: AppSnapshot, now: Date = Date()) async -> AppSnapshot {
        await Task.detached(priority: .utility) { self.restoredSnapshot(saved, at: now) }.value
    }

    public func readCodexCredits(_ account: AccountID, now: Date, previous: ResetCreditReading?) async throws -> ResetCreditReading? {
        let reader = CodexResetCreditSource(home: home, bindings: QuotaBindings(directory: bindingDirectory),
                                            writer: writer)
        return try reader.read(account, now: now, previous: previous)
    }

    public func restoringCodexCredits(in saved: AppSnapshot, now: Date) async -> AppSnapshot {
        await Task.detached(priority: .utility) {
            var restored = saved
            let reader = CodexResetCreditSource(home: home, bindings: QuotaBindings(directory: bindingDirectory, allowEnrollment: false),
                                                writer: writer)
            var current: [AccountID: ResetCreditReading] = [:]
            let freshnessInterval = 2 * AdaptiveRefreshPolicyCore.longIdleDelay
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
            // The CodexBar fallback still saves windows without T3's kind and weekly flags.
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
            let platform = writer()
            let activeWriter = platform.usesMacSources ? platform.activeSince : nil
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
        if account == .claudeWork {
            let snapshot = try? QuotaFile.decode(T3QuotaSnapshot.self, at: url, maximum: 4 << 20)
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
        let currentWriter = writer()
        if case .linuxBlocked(let reason) = currentWriter { return unknown(reason) }
        let mayKeep = currentWriter.acceptsPrevious(source: previous?.source, observedAt: previous?.observedAt, now: now)
        let continuity = QuotaContinuity(account: account, identity: identity, bound: existing == true && mayKeep, previous: previous)
        let snapshot = try? QuotaFile.decode(T3QuotaSnapshot.self, at: url, maximum: 4 << 20)
        func savedOrStale(_ reason: String) throws -> AccountReading {
            let saved = home.appendingPathComponent("Library/Application Support/CodexBar/codex-account-snapshots.json")
            guard (try? readIdentity()) == selected else { return unknown("The selected account changed during this read.") }
            guard currentWriter.usesMacSources || writer() == currentWriter else {
                return unknown("The selected Codex account or T3 writer changed during this read.")
            }
            guard currentWriter.usesMacSources, let file = try? QuotaFile.decode(CodexBarProfileQuota.self, at: saved, maximum: 4 << 20),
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
                                   owner: selected, writer: currentWriter, now: now)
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

        let stillSelected = {
            guard let settings = try? QuotaFile.decode(QuotaSettings.self, at: t3.appendingPathComponent("userdata/settings.json")),
                  let current = settings.selected(account, home: home) else { return false }
            return current.id == instance.id && current.row.enabled != false && current.row.usageAccess == "allowed" &&
                (try? readIdentity()) == selected && (try? QuotaIdentity.codex(profile: other))?.digest != identity
        }
        guard currentWriter.usesMacSources || (stillSelected() && writer() == currentWriter) else {
            return unknown("The selected Codex account or T3 writer changed during this read.")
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
