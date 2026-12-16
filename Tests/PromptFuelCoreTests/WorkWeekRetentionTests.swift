import Foundation
import Testing
@testable import PromptFuelCore

@Suite struct WorkWeekRetentionTests {
    // The quota reset on 2026-12-03T16:06:48Z, one week before WorkAntigravityWeek.resetAnchor.
    private let reset: Int64 = 1_796_314_008_000
    private let id = String(repeating: "a", count: 64)
    private let other = String(repeating: "b", count: 64)

    private func row(_ id: String, stamp: Int64, tokens: Int) -> UsageEvent {
        UsageEvent(id: id, stamp: stamp, account: "work", usage: [tokens,0,0,0,0,0], grokModel: nil, grokBot: nil, aliases: [id])
    }

    private func reader(_ rows: [UsageEvent], _ mtime: Int64, daily: Bool = false, scope: String? = nil) -> HistoryCollector.PageReader {
        { host, _, source, range, cursor, _, _, _ in
            guard source == .antigravity || (daily && source == .codex) else { throw HistoryError.sourceUnavailable }
            return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                               revision: id, offset: cursor, next: nil, split: false, finished: true, complete: [],
                               rows: source == .antigravity ? rows : [], conflicts: [], notes: ["projected"], available: true,
                               accountScope: source == .antigravity ? scope : nil, providerTime: source == .antigravity ? mtime : nil)
        }
    }

    @Test func retainedPriorWeekStampRejectsCopyAfterResetBeforeAndAfterPeerReconnects() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = HistoryLedger.date(reset - 1), now = HistoryLedger.date(reset + 120_000)
        let beforeReset = HistoryCollector(fixtureDirectory: directory, reader: reader([row(id, stamp: reset - 100, tokens: 32)], reset - 1, daily: true))
        try await beforeReset.refresh(host: .local, now: old)
        let copied = HistoryCollector(fixtureDirectory: directory, reader: reader([row(id, stamp: reset + 10, tokens: 32),
                                        row(other, stamp: reset + 20, tokens: 7)], reset + 90_000, daily: true, scope: id))
        try await copied.refresh(host: .peer1, now: now)
        let atRollover = try #require(await copied.workAntigravityWeek(now: now))
        #expect(atRollover.tokens == 7 && atRollover.conflictedRequests == 1)
        let sleeping = HistoryCollector(fixtureDirectory: directory) { _, _, _, _, _, _, _, _ in throw HistoryError.sourceUnavailable }
        await #expect(throws: HistoryError.self) { try await sleeping.refresh(host: .local, now: now) }
        let afterFailure = try #require(await sleeping.workAntigravityWeek(now: now))
        #expect(afterFailure.tokens == 7 && afterFailure.conflictedRequests == 1)
        let truncated = HistoryCollector(fixtureDirectory: directory, reader: reader([], reset + 100_000, daily: true, scope: id))
        try await truncated.refresh(host: .local, now: now)
        let restarted = HistoryCollector(fixtureDirectory: directory, reader: reader([], reset + 110_000))
        let afterRescan = try #require(await restarted.workAntigravityWeek(now: now))
        #expect(afterRescan.tokens == 7 && afterRescan.conflictedRequests == 1)

        let afterRetention = reset + 35 * HistoryLedger.day
        let fresh = HistoryCollector(fixtureDirectory: directory, reader: reader([row(id, stamp: afterRetention + 1, tokens: 32)], afterRetention + 1000, daily: true, scope: id))
        try await fresh.refresh(host: .peer1, now: HistoryLedger.date(afterRetention + 1100))
        let expired = try #require(await fresh.workAntigravityWeek(now: HistoryLedger.date(afterRetention + 1100)))
        #expect(expired.tokens == 32 && expired.conflictedRequests == 0)
    }

    @Test func fridaySliceSavedBeforeTheResetMoveCarriesIntoTheResetWeekAndKeepsDailyHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // 2026-12-11T08:00:00Z, Friday midnight Pacific: the week start builds wrote before the reset anchor.
        let legacyStart: Int64 = 1_796_976_000_000
        let anchor = WorkAntigravityWeek.resetAnchor
        let observed = legacyStart + 3 * HistoryLedger.day, now = HistoryLedger.date(anchor + 5 * HistoryLedger.day)
        var saved = HistoryLedger()
        let day = anchor - anchor % HistoryLedger.day
        let daily = UsageEvent(id: other, stamp: day + 1, account: "unattributed", usage: [17,0,0,0,0,0], grokModel: nil, grokBot: nil)
        _ = try saved.commit([HistoryPage(version: 1, host: .local, source: .codex, start: day, end: day + HistoryLedger.day, revision: id,
                                          offset: 0, next: nil, split: false, finished: true, complete: [day], rows: [daily],
                                          conflicts: [], notes: [], available: true)], observed: HistoryLedger.date(day + HistoryLedger.day))
        // Access resumed after the first request; only the saved slice shows that request was verified.
        // The third request's copies straddled Friday midnight but both fall inside the reset week.
        let third = String(repeating: "c", count: 64)
        saved.workTrustedSince = legacyStart + 100
        saved.workAntigravity = WorkWeekSlice(start: legacyStart, accountScope: id, cacheWatermark: observed, observedAt: HistoryLedger.date(observed),
                                              checkedAt: HistoryLedger.date(observed), available: true,
                                              requests: WorkWeekRequests(rows: [row(id, stamp: legacyStart + 10, tokens: 32)], conflicts: [[third]],
                                                                         evidence: [WorkWeekAliasEvidence(aliases: [other], priorStamp: anchor - 1000)]))
        #expect(try #require(saved.workAntigravity).isValid)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(HistoryHosts.fixturePeers.ledgerName(for: .local))
        try PropertyListEncoder().encode(saved).write(to: file)
        let rows = [row(id, stamp: legacyStart + 10, tokens: 32), row(other, stamp: legacyStart + 500, tokens: 7),
                    row(third, stamp: legacyStart + 600, tokens: 5)]

        let restored = HistoryCollector(fixtureDirectory: directory, reader: reader(rows, observed - 1000, scope: id))
        try? await restored.refresh(host: .local, now: now)
        let kept = try PropertyListDecoder().decode(HistoryLedger.self, from: Data(contentsOf: file))
        #expect(kept.workAntigravity?.start == legacyStart && kept.workAntigravity?.requests.rows.count == 1)

        let collector = HistoryCollector(fixtureDirectory: directory, reader: reader(rows, anchor + 4 * HistoryLedger.day, scope: id))
        try await collector.refresh(host: .local, now: now)
        let week = try #require(await collector.workAntigravityWeek(now: now))
        #expect(week.start == HistoryLedger.date(anchor) && week.end == HistoryLedger.date(anchor + 7 * HistoryLedger.day))
        // The verified request stays despite the trust cutoff, and the Friday slice's evidence dates the other one before the reset.
        #expect(week.tokens == 37 && week.conflictedRequests == 1)
        let stored = try PropertyListDecoder().decode(HistoryLedger.self, from: Data(contentsOf: file))
        #expect(stored.workAntigravity?.start == anchor && stored.workFailedWeek == nil)
        #expect(stored.slices.values.flatMap(\.rows).map(\.id) == [other])
        #expect(await collector.reports(now: now).contains { $0.host == .local && $0.totalRequests == 1 })
    }

    @Test func offlineClockJumpPreservesVerifiedWeekAndWeeklyOnlySourceIsReachable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mtime = reset + 1000, now = HistoryLedger.date(mtime + 100)
        let source = HistoryCollector(fixtureDirectory: directory, reader: reader([row(id, stamp: mtime, tokens: 75)], mtime))
        do { try await source.refresh(host: .peer1, now: now) }
        catch { Issue.record("A successful work-only host reported failure: \(error)") }
        #expect(await source.lastSuccess(host: .peer1) == HistoryLedger.date(mtime))
        #expect(await source.reports(now: now).allSatisfy { $0.totalRequests == 0 && $0.accounts.isEmpty })
        let offline = HistoryCollector(fixtureDirectory: directory) { _, _, _, _, _, _, _, _ in throw HistoryError.sourceUnavailable }
        for direction in [-1.0, 1.0] {
            await #expect(throws: HistoryError.self) {
                try await offline.refresh(host: .peer1, now: now.addingTimeInterval(direction * 7 * 86_400))
            }
            let restored = HistoryCollector(fixtureDirectory: directory, reader: reader([], mtime))
            #expect(await restored.workAntigravityWeek(now: now)?.tokens == 75)
        }
        let later = mtime + 120_000
        let next = HistoryCollector(fixtureDirectory: directory, reader: reader([row(other, stamp: later, tokens: 11)], later))
        try await next.refresh(host: .local, now: HistoryLedger.date(later))
        let backedUp = try #require(await next.cachedWorkWeekForDisplay(now: now))
        let saved = try JSONDecoder().decode(WorkAntigravityWeek.self, from: JSONEncoder().encode(backedUp))
        #expect(saved.reading(at: now)?.tokens == 75)
        #expect(saved.reading(at: HistoryLedger.date(later))?.tokens == 86)
        #expect(saved.reading(at: saved.end) == nil)
        var suspended = HistoryLedger()
        suspended.workAccessSuspended = true
        let peerData = try Data(contentsOf: directory.appendingPathComponent(HistoryHosts.fixturePeers.ledgerName(for: .peer1)))
        let peer = try PropertyListDecoder().decode(HistoryLedger.self, from: peerData)
        let beforeFirst = try #require(WorkAntigravityWeek.report([.peer2: suspended, .peer1: peer], now: now)?
            .reading(at: HistoryLedger.date(reset)))
        #expect(beforeFirst.tokens == nil && beforeFirst.coverage.first { $0.host == .peer2 }?.note != nil)
        #expect(beforeFirst.coverage.first { $0.host == .peer1 }?.observedAt == nil)
    }

    @Test func priceOnlyResolvedModelsAfterMergingWorkRequests() throws {
        let now = HistoryLedger.date(reset + 120_000)
        let period = WorkAntigravityWeek.range(containing: now)
        let date = now.addingTimeInterval(-120)
        var flat = ["input_cost_per_token": 3e-6, "cache_read_input_token_cost": 0.15e-6,
                    "output_cost_per_token": 15e-6]
        var rates = HistoryRates(fetchedAt: date, models: ["vertex_ai/gemini-2.5-pro": flat])
        let old = UsageEvent(id: id, stamp: reset, account: "work", usage: [1_000_000,2_000_000,0,0,100_000,50_000],
                             grokModel: nil, grokBot: nil, aliases: [id])
        var priced = old
        priced.model = "gemini-2.5-pro"
        let unpriced = row(other, stamp: reset + 1, tokens: 75)
        func host(_ rows: [UsageEvent], evidence: [WorkWeekAliasEvidence] = []) -> HistoryLedger {
            var ledger = HistoryLedger()
            ledger.workAntigravity = WorkWeekSlice(start: reset, observedAt: now, checkedAt: now, available: true,
                                                   requests: WorkWeekRequests(rows: rows, evidence: evidence))
            return ledger
        }
        let legacy = host([old, unpriced])
        let book = host([priced])
        let both: [HostID: HistoryLedger] = [.peer1: legacy, .local: book]
        #expect(priced.isValid(source: .antigravity, range: period))
        #expect(try #require(legacy.workAntigravity).isValid)
        let result = try #require(WorkAntigravityWeek.report(both, now: now, rates: rates))
        #expect(abs(try #require(result.estimatedSpendUSD) - 4.8) < 1e-9)
        #expect(abs(try #require(result.estimatedRemainingUSD(budgetUSD: 100)) - 95.2) < 1e-9)
        for invalidBudget: Double? in [nil, 0, -1, .infinity, .nan] {
            #expect(result.estimatedRemainingUSD(budgetUSD: invalidBudget) == nil)
        }
        #expect(result.pricedRequests == 1 && result.requestCount == 2 && result.pricingDate == date)
        #expect(result.tokens == 3_100_075 && result.contributingHosts == 2)
        let decoded = try JSONDecoder().decode(WorkAntigravityWeek.self, from: JSONEncoder().encode(result))
        #expect(decoded.estimatedRemainingUSD(budgetUSD: 100) == result.estimatedRemainingUSD(budgetUSD: 100) && decoded.pricedRequests == 1)
        #expect(result.reading(at: result.end) == nil)
        #expect(WorkAntigravityWeek.report([.peer1: legacy], now: now, rates: rates)?.estimatedRemainingUSD(budgetUSD: 100) == nil)

        let supplement = WorkWeekAliasEvidence(aliases: [id], usage: old.usage, model: priced.model)
        let bridged = try #require(WorkAntigravityWeek.report([.peer1: legacy, .peer2: host([], evidence: [supplement])],
                                                               now: now, rates: rates))
        #expect(bridged.estimatedSpendUSD == result.estimatedSpendUSD && bridged.contributingHosts == 2)
        var flash = priced
        flash.model = "gemini-2.5-flash"
        let ambiguous = host([priced, flash])
        let saved = try PropertyListDecoder().decode(HistoryLedger.self, from: PropertyListEncoder().encode(ambiguous))
        let conflict = try #require(WorkAntigravityWeek.report([.peer1: saved, .local: book], now: now, rates: rates))
        #expect(conflict.tokens == old.tokenCount && conflict.estimatedSpendUSD == nil && conflict.pricedRequests == 0)
        var invalid = priced
        invalid.model = "gemini-2.5-pro-private-account"
        #expect(!invalid.isValid(source: .antigravity, range: period))
        var catalogRow = priced
        catalogRow.model = "sha256:7d787e01a7c1d88b7781a306500565b46ffbc3034777b98008ff3a13129e7dcb"
        #expect(catalogRow.isValid(source: .antigravity, range: period))
        #expect(rates.estimateWorkRequest(catalogRow) == nil)
        let catalogURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: catalogURL) }
        let catalog: [String: Any] = ["fetchedAtMs": date.timeIntervalSince1970 * 1000,
                                      "document": ["vertex_ai/gemini-2.5-secret": flat, "vertex_ai/gemini-2.5-pro": flat]]
        try JSONSerialization.data(withJSONObject: catalog).write(to: catalogURL)
        let privateRates = HistoryRates.load(now: now, file: catalogURL)
        let privateWeek = try #require(WorkAntigravityWeek.report([.local: host([catalogRow, unpriced])],
                                                                  now: now, rates: privateRates))
        #expect(privateWeek.estimatedSpendUSD == result.estimatedSpendUSD)
        #expect(privateWeek.estimatedRemainingUSD(budgetUSD: 100) == result.estimatedRemainingUSD(budgetUSD: 100))
        #expect(privateWeek.pricedRequests == 1 && privateWeek.tokens == result.tokens)
        var earlierCopy = priced
        earlierCopy.model = "sha256:a26a559287a72ad04e1e46c0acedfc9456131cee3d2ee731ffe9ac28e6134ca4"
        #expect(privateRates.estimateWorkRequest(earlierCopy) == privateRates.estimateWorkRequest(priced))
        let mixedWeek = try #require(WorkAntigravityWeek.report([.local: host([earlierCopy]), .peer1: book],
                                                                now: now, rates: privateRates))
        #expect(mixedWeek.requestCount == 1 && mixedWeek.pricedRequests == 1 && mixedWeek.estimatedSpendUSD == result.estimatedSpendUSD)
        let ambiguousCatalog: [String:Any] = ["fetchedAtMs": date.timeIntervalSince1970 * 1000,
            "document": ["vertex_ai/gemini-2.5-secret": flat,
                         "vertex_ai/gemini-2.5-secret-thinking": ["input_cost_per_token": 9e-6]]]
        try JSONSerialization.data(withJSONObject: ambiguousCatalog).write(to: catalogURL)
        #expect(HistoryRates.load(now: now, file: catalogURL).estimateWorkRequest(catalogRow) == nil)
        #expect(WorkWeekRequests(rows: [old], outsideAliases: [id]).rows.isEmpty)

        flat["output_cost_per_token_above_200k_tokens"] = 30e-6
        rates.models["vertex_ai/gemini-2.5-pro"] = flat
        #expect(rates.estimateWorkRequest(priced) == nil)
        flat["input_cost_per_token_above_200k_tokens"] = 6e-6
        rates.models["vertex_ai/gemini-2.5-pro"] = flat
        #expect(rates.estimateWorkRequest(priced) == nil) // Cached inputs have no matching long-context price yet.
        flat["cache_read_input_token_cost_above_200k_tokens"] = 0.3e-6
        rates.models["vertex_ai/gemini-2.5-pro"] = flat
        #expect(abs(try #require(rates.estimateWorkRequest(priced)) - 9.6) < 1e-9)
        let boundary = UsageEvent(id: id, stamp: reset, account: "work", usage: [200_000,0,0,0,0,0],
                                  model: priced.model, grokModel: nil, grokBot: nil, aliases: [id])
        #expect(abs(try #require(rates.estimateWorkRequest(boundary)) - 0.6) < 1e-9)
        let withWrites = UsageEvent(id: id, stamp: reset, account: "work", usage: [0,0,10_000,0,100_000,50_000],
                                    model: priced.model, grokModel: nil, grokBot: nil, aliases: [id])
        #expect(rates.estimateWorkRequest(withWrites) == nil)
        flat["cache_creation_input_token_cost"] = 3.75e-6
        flat["output_cost_per_reasoning_token"] = 20e-6
        rates.models["vertex_ai/gemini-2.5-pro"] = flat
        #expect(abs(try #require(rates.estimateWorkRequest(withWrites)) - 1.5375) < 1e-9)
        rates.fetchedAt = nil
        #expect(rates.estimateWorkRequest(priced) == nil)
    }
}
