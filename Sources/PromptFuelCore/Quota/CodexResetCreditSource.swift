import Foundation

struct CodexResetCreditSource {
    let home: URL
    let bindings: QuotaBindings
    let writer: @Sendable () -> QuotaWriter

    private struct Selection: Equatable {
        let instance: String
        let owner: QuotaIdentity
    }

    private func selection(_ account: AccountID) -> Selection? {
        guard account == .codexPersonal || account == .codexWork,
              let settings = try? QuotaFile.decode(QuotaSettings.self, at: home.appendingPathComponent(".t3/userdata/settings.json")),
              let selected = settings.selected(account, home: home), selected.row.enabled != false,
              selected.row.usageAccess == "allowed" else { return nil }
        let personal = account == .codexPersonal
        guard let owner = try? QuotaIdentity.codex(profile: home.appendingPathComponent(personal ? ".codex" : ".codex_work")) else { return nil }
        let sibling = try? QuotaIdentity.codex(profile: home.appendingPathComponent(personal ? ".codex_work" : ".codex"))
        guard sibling?.digest != owner.digest else { return nil }
        return Selection(instance: selected.id, owner: owner)
    }

    func read(_ account: AccountID, now: Date, previous: ResetCreditReading?) throws -> ResetCreditReading? {
        guard let selected = selection(account) else { return nil }
        let identity = selected.owner.digest
        let bound = try bindings.existing(account, matches: identity)
        guard bound == true || (bound == nil && bindings.allowEnrollment) else { return nil }
        let currentWriter = writer()
        if case .linuxBlocked = currentWriter { return nil }
        let mayKeep = currentWriter.acceptsPrevious(source: previous?.source, observedAt: previous?.observedAt, now: now)
        let prior = bound == true && previous?.identity == identity && mayKeep ? previous : nil

        let cache = home.appendingPathComponent(".t3/caches").appendingPathComponent(selected.instance + ".json")
        let snapshot = try? QuotaFile.decode(T3QuotaSnapshot.self, at: cache, maximum: 4 << 20)
        let check = CodexQuotaCheck(snapshot: snapshot, instance: selected.instance, driver: "codex", owner: selected.owner,
                                   writer: currentWriter, now: now)
        var t3: ResetCreditReading?
        switch check {
        case .denied: return nil
        case .transient: break
        case .verified(let limits, let stamp):
            t3 = ResetCreditReading(identity: identity, source: "T3 scoped Codex app-server", observedAt: stamp,
                                    inventory: limits.resetCredits?.inventory ?? .notReported)
        }
        var current = t3
        if currentWriter.usesMacSources && (current == nil || current?.inventory == .notReported) {
            let path = home.appendingPathComponent("Library/Application Support/CodexBar/codex-account-snapshots.json")
            let file = try? QuotaFile.decode(CodexBarProfileQuota.self, at: path, maximum: 4 << 20)
            if var fallback = file?.credits(for: selected.owner, now: now) {
                fallback.cached = t3.map { fallback.observedAt < $0.observedAt } ?? true
                current = fallback
            }
        }

        guard selection(account) == selected, currentWriter.usesMacSources || writer() == currentWriter else { return nil }
        guard let current else {
            guard bound == true, mayKeep else { return nil }
            if var prior { prior.cached = true; return prior }
            throw SourceFailure.unavailable("Waiting for a verified Codex reset credit observation.")
        }
        guard try bindings.matchesOrEnrolls(account, digest: identity) else { return nil }
        guard var prior else { return current }
        if prior.observedAt > current.observedAt { prior.cached = true; return prior }
        if prior.observedAt == current.observedAt {
            let earlier = possibleCounts(prior)
            let later = possibleCounts(current)
            if prior.inventory == .awaitingUpdate || !earlier.overlaps(later) {
                return ResetCreditReading(identity: identity, source: current.source, observedAt: current.observedAt, inventory: .awaitingUpdate)
            }
        }
        return current
    }

    private func possibleCounts(_ reading: ResetCreditReading) -> ClosedRange<Int> {
        switch reading.inventory.at(reading.observedAt) {
        case .aggregate(let count, _): return count...count
        case .items(let items, let partial): return items.count...(partial ? Int.max : items.count)
        case .notReported, .awaitingUpdate: return 0...Int.max
        }
    }
}
