import Foundation
import Testing
@testable import PromptFuelCore

private final class FixtureValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.withLock { body(&value) }
    }
}

extension HistoryHosts {
    static var fixturePeers: Self { Self(peer1: "example-one", peer2: "example-two") }
}

extension HistoryCollector {
    init(fixtureDirectory: URL, observationDate: (@Sendable () -> Date)? = nil, reader: @escaping PageReader) {
        self.init(directory: fixtureDirectory, hosts: .fixturePeers,
                  ratesFile: fixtureDirectory.appendingPathComponent("usage-model-rates.json"),
                  observationDate: observationDate, reader: reader)
    }
}

@Suite struct HostHistoryTests {
    let day = HistoryLedger.day
    let start: Int64 = 1_735_689_600_000 // 2025-01-01 UTC
    let id = String(repeating: "a", count: 64)
    let id2 = String(repeating: "b", count: 64)

    func event(_ id: String, _ amount: Int, _ source: HistorySource = .codex, stamp: Int64? = nil) -> UsageEvent {
        UsageEvent(id: id, stamp: stamp ?? start + 1, account: source == .claude ? "claude" : "unattributed",
                   usage: [amount,0,0,0,0,0], model: nil, tier: nil, grokModel: nil, grokBot: nil)
    }

    func page(_ rows: [UsageEvent], source: HistorySource = .codex, host: HostID = .local,
              missing: Bool = false, revision: String? = nil, cursor: Int = 0, next: Int? = nil) -> HistoryPage {
        HistoryPage(version: 1, host: host, source: source, start: start, end: start + day,
                    revision: revision ?? id, offset: cursor, next: next, split: false, finished: next == nil,
                    complete: missing ? [] : [start], rows: rows, conflicts: [], notes: [], available: true)
    }
    var now: Date { HistoryLedger.date(start + day + 1000) }
    func window(_ range: Range<Int64>, rows: [UsageEvent] = [], complete: [Int64] = [], conflicts: [String] = [],
                scope: String? = nil, providerTime: Int64? = nil) -> HistoryPage {
        HistoryPage(version: 1, host: .local, source: scope == nil ? .codex : .grok, start: range.lowerBound,
                    end: range.upperBound, revision: id, offset: 0, next: nil, split: false, finished: true,
                    complete: complete, rows: rows, conflicts: conflicts, notes: [], available: true,
                    accountScope: scope, providerTime: providerTime)
    }
    func report(_ ledgers: [HostID:HistoryLedger], host: HostID? = nil, days: Int = 7) -> HistoryReport {
        HistoryReportBuilder.report(ledgers, rates: HistoryRates(), host: host, days: days, now: now)
    }

    @Test func splitScanKeepsEveryChunkWarningUntilTheNextScan() throws {
        let recent = HistoryPage(version: 1, host: .local, source: .codex, start: start, end: start + day,
                                 revision: id, offset: 0, next: nil, split: false, finished: true, complete: [],
                                 rows: [], conflicts: [], notes: ["changing"], available: true)
        let older = window((start-day)..<start)
        for chunks in [[recent, older], [older, recent]] {
            var ledger = HistoryLedger()
            for chunk in chunks { try ledger.commit([chunk], observed: now) }
            #expect(report([.local: ledger]).coverage.first?.note?.contains("Archive changed") == true)
            try ledger.commit([older], observed: now.addingTimeInterval(1))
            #expect(ledger.scans?["codex"]?.notes == [])
        }
    }

    @Test func correctionsCopiesAndConflictsAreOrderIndependent() throws {
        var local = HistoryLedger(), remote = HistoryLedger()
        try local.commit([page([event(id,10),event(id2,4)])], observed: now)
        try local.commit([page([event(id,12),event(id2,4)])], observed: now.addingTimeInterval(1))
        #expect(report([.local:local]).accounts["Codex Unattributed"] == 16)
        try remote.commit([page([event(id,10)],host:.peer1)], observed: now)
        let a = report([.local:local,.peer1:remote])
        let b = report([.peer1:remote,.local:local])
        #expect(a.accounts["Codex Unattributed"] == 4 && a.accounts == b.accounts)
        try remote.commit([page([event(id,12)],host:.peer1)], observed: now.addingTimeInterval(1))
        #expect(report([.local:local,.peer1:remote]).accounts["Codex Unattributed"] == 16)
        var priced = event(id,12)
        priced.model = "gpt-5"; priced.tier = "standard"
        let rates = HistoryRates(models: ["gpt-5": ["input_cost_per_token": 0.01],
                                          "claude-opus-5-5": ["input_cost_per_token": 0.03]])
        var partial = HistoryLedger()
        try partial.commit([page([priced])], observed: now)
        try partial.commit([page([event(id,12)], missing: true)], observed: now.addingTimeInterval(1))
        let preserved = HistoryReportBuilder.report([.peer1: partial], rates: rates, host: nil, days: 7, now: now)
        #expect(preserved.pricedRequests == 1 && preserved.estimatedUSD == 0.12)
        var standard = event(id,12,.claude)
        standard.model = "claude-opus-5-5"; standard.tier = "standard"
        var legacyFast = standard
        legacyFast.tier = nil
        var original = HistoryLedger(), copy = HistoryLedger()
        try original.commit([page([standard], source: .claude)], observed: now)
        try copy.commit([page([legacyFast], source: .claude)], observed: now)
        for hosts in [[HostID.peer1: copy, .local: original], [.peer1: original, .local: copy]] {
            let combined = HistoryReportBuilder.report(hosts, rates: rates, host: nil, days: 7, now: now)
            #expect(combined.totalRequests == 1 && combined.pricedRequests == 0)
        }
        try original.commit([page([legacyFast], source: .claude, missing: true)], observed: now.addingTimeInterval(1))
        #expect(HistoryReportBuilder.report([.peer1: original], rates: rates, host: nil, days: 7, now: now).pricedRequests == 0)
        for swap in [false, true] {
            var known = HistoryLedger(), opaque = HistoryLedger()
            try known.commit([page([priced])], observed: now)
            try opaque.commit([page([event(id,12)])], observed: now)
            let hosts: [HostID: HistoryLedger] = swap ? [.local: opaque, .peer1: known] : [.local: known, .peer1: opaque]
            let combined = HistoryReportBuilder.report(hosts, rates: rates, host: nil, days: 7, now: now)
            #expect(combined.estimatedUSD == 0.12 && combined.pricedRequests == 1 && combined.totalRequests == 1)
        }
        var differentTier = priced
        differentTier.tier = "priority"
        try local.commit([page([priced])], observed: now.addingTimeInterval(2))
        try remote.commit([page([differentTier])], observed: now.addingTimeInterval(2))
        let conflicting = HistoryReportBuilder.report([.local: local,.peer1: remote], rates: rates, host: nil, days: 7, now: now)
        #expect(conflicting.pricedRequests == 0 && conflicting.totalRequests == 1)
        var otherProvider = HistoryLedger()
        try otherProvider.commit([page([event(id,12,.claude)], source: .claude)], observed: now)
        let incompatible = report([.local: local, .peer1: otherProvider])
        #expect(incompatible.accounts.isEmpty && incompatible.totalRequests == 0)
        #expect(incompatible.notes.contains { $0.contains("Conflicting request IDs") })
        let outside = start - 7 * day
        var old = HistoryLedger(), recent = HistoryLedger()
        let older = [event(id, 12, stamp: outside + 1), event(String(repeating: "e", count: 64), 15, stamp: outside + 2)]
        try old.commit([window(outside..<(outside+day), rows: older, complete: [outside])], observed: now)
        try recent.commit([page([event(id,12), event(id2,4)])], observed: now)
        for swap in [false, true] {
            let hosts: [HostID: HistoryLedger] = swap ? [.local: recent, .peer1: old] : [.local: old, .peer1: recent]
            let week = report(hosts), month = report(hosts, days: 30)
            #expect(week.totalRequests == 1 && week.accounts == ["Codex Unattributed": 4])
            #expect(week.notes.contains { $0.contains("Conflicting request IDs") })
            #expect(month.totalRequests == 2 && month.accounts == ["Codex Unattributed": 19])
        }
    }

    @Test func undatedConflictSurvivesTrimAndResolvesOnlyAfterCoveredRescan() throws {
        var primary = HistoryLedger(), copy = HistoryLedger()
        let first = start - 29 * day, end = start + day
        try primary.commit([page([event(id,10)])], observed: now)
        try copy.commit([page([event(id,10)])], observed: now)
        let touched = try primary.commit([window(first..<end, conflicts: [id])], observed: now.addingTimeInterval(10))
        #expect(!touched && primary.slices["codex/\(first)"] == nil)
        #expect(primary.slices["codex/\(start)"]?.rows.isEmpty == true)
        #expect(primary.slices["codex/\(start)"]?.observed == now)
        primary.trim(at: end + day)
        try primary.commit([window((first + day)..<(first + 2 * day), complete: [first + day])], observed: now.addingTimeInterval(11))
        #expect(report([.local: primary, .peer1: copy]).totalRequests == 0)
        let later = Array(stride(from: first + 2 * day, to: end, by: Int(day)))
        try primary.commit([window((first + 2 * day)..<end, rows: [event(id,10)], complete: later)], observed: now.addingTimeInterval(12))
        #expect(report([.local: primary, .peer1: copy]).totalRequests == 1)
        var legacy = HistoryLedger()
        legacy.version = 2
        legacy.slices["codex/\(first)"] = HistorySlice(source: .codex, day: first, observed: now, complete: false,
                                                      rows: [], conflicts: [id], notes: ["excluded"])
        legacy.slices["codex/\(start)"] = HistorySlice(source: .codex, day: start, observed: now.addingTimeInterval(-1),
                                                      complete: false, rows: [event(id,10)], conflicts: [], notes: [])
        legacy.migrate()
        #expect(legacy.slices["codex/\(first)"]?.observed == nil)
        #expect(legacy.slices["codex/\(start)"]?.rows.isEmpty == true)
        legacy.trim(at: end + day)
        #expect(report([.local: legacy, .peer1: copy]).totalRequests == 0)
    }

    @Test func boundsCoverageAndAtomicPageCompletion() throws {
        var local = HistoryLedger()
        let first = page([event(id,10)], next:1)
        let wrong = page([event(id2,4)],revision:id2,cursor:1)
        #expect(throws: HistoryError.self) { try local.commit([first], observed: now) }
        #expect(throws: HistoryError.self) { try local.commit([first,wrong], observed: now) }
        #expect(local.slices.isEmpty)
        try local.commit([first,page([event(id2,4)],cursor:1)], observed: now)
        #expect(report([.local:local]).accounts["Codex Unattributed"] == 14)
        let previous = local.slices.values.first?.observed
        #expect(throws: HistoryError.self) { try local.commit([page([])], observed: HistoryLedger.date(start+day-1)) }
        #expect(local.slices.values.first?.observed == previous)
        try local.commit([page([],source:.claude)], observed: now)
        let r = report([.local:local],host:.local)
        #expect(r.buckets.count == 7 && r.buckets.dropLast().allSatisfy { $0.tokens == nil && $0.partial })
        #expect(r.buckets.last?.tokens == 14 && r.buckets.last?.partial == false)
        #expect(report([.local:local],host:.local,days:30).buckets.count == 30)
        #expect(r.end == HistoryLedger.date(start+day))
        #expect(HistoryLedger.end(HistoryLedger.date(start+day-1)) == start)
    }

    @Test func trustedSSHAndScopesRejectInjectedOrDerivativeData() throws {
        #expect(HistoryHosts().enabled == [.local])
        for value in ["", "-o", "a b", "a/b", "a;b", "aé", "p\n", String(repeating: "a", count: 64)] {
            #expect(HistoryHosts(peer1: value).enabled == [.local])
        }
        #expect(HistoryHosts(peer1: "office", peer2: "OFFICE").enabled == [.local, .peer1])
        #expect(throws: HistoryError.self) { try HistoryCollector.invocation(host: .peer2, hosts: .init(), arguments: []) }
        let hosts = HistoryHosts.fixturePeers
        let ssh = try HistoryCollector.invocation(host: .peer1, hosts: hosts, arguments: ["peer1", "codex"])
        #expect(ssh.0.path == "/usr/bin/ssh" && ssh.1.contains("example-one"))
        #expect(["StrictHostKeyChecking=yes","ClearAllForwardings=yes","BatchMode=yes","ForwardAgent=no","ControlPath=none"].allSatisfy(ssh.1.contains))
        let local = try HistoryCollector.invocation(host: .local, hosts: .init(), arguments: [])
        #expect(local.0.path == "/usr/bin/python3" && local.1 == ["-IB","-"])
        let row = event(id,100)
        var archive = HistoryLedger()
        try archive.commit([page([row])], observed: now)
        var snapshot = AppSnapshot.empty
        hosts.bind(&snapshot)
        snapshot.history = [report([.peer1: archive])]
        snapshot.statuses[HostID.local.rawValue] = SourceStatus()
        snapshot.statuses[HostID.peer1.rawValue] = SourceStatus()
        var recovered = AppSnapshot.empty
        recovered.statuses = snapshot.statuses
        HistoryHosts().bind(&recovered)
        #expect(recovered.statuses[HostID.peer1.rawValue] == nil)
        #expect(recovered.statuses[HostID.local.rawValue] != nil)
        let replacement = HistoryHosts(peer1: "another-computer", peer2: "example-two")
        hosts.bind(&snapshot)
        #expect(snapshot.history.count == 1)
        replacement.bind(&snapshot)
        #expect(snapshot.history.isEmpty && snapshot.statuses[HostID.peer1.rawValue] == nil)
        #expect(snapshot.statuses[HostID.local.rawValue] != nil)
        #expect(hosts.ledgerName(for: .peer1) == "peer1-5f29e23fd38c423996bef4450ba56aa16e11f06e926ddb0828b5d9649064b9b9.plist")
        #expect(hosts.ledgerName(for: .peer1) != replacement.ledgerName(for: .peer1))
        #expect(hosts.ledgerName(for: .peer2) == replacement.ledgerName(for: .peer2))
        #expect(HistorySource(rawValue:"t3Aggregate") == nil)
        #expect(report([.local:archive]).accounts["Codex Unattributed"] == 100)
        #expect(throws: HistoryError.self) {
            try page([row]).validate(host:.peer1,source:.codex,range:start..<start+day,cursor:0,revision:nil)
        }
        let privateID = event("private@example.org",10)
        #expect(throws: HistoryError.self) { try archive.commit([page([privateID])], observed: now) }
        let counts = UsageEvent(id:id,stamp:start+1,account:"claude",usage:[100,30,10,3,40,0],model:nil,tier:"standard",grokModel:nil,grokBot:nil)
        let codex = UsageEvent(id:id2,stamp:start+1,account:"unattributed",usage:[70,30,0,0,40,15],model:nil,tier:nil,grokModel:nil,grokBot:nil)
        try archive.commit([page([counts],source:.claude)],observed:now)
        try archive.commit([page([codex])],observed:now)
        #expect(counts.tokenCount == 180 && codex.tokenCount == 140)
        #expect(report([.local:archive]).accounts.values.reduce(0,+) == 320)
    }

    @Test func offlineCacheMigrationKeepsUsageAndDropsUnverifiedOwners() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("local.plist")
        let key = "codex/\(start)"
        var personal = event(id, 10)
        var work = event(id2, 20)
        personal.account = "personal"
        work.account = "work"
        var old = HistoryLedger()
        #expect(throws: HistoryError.self) { try old.commit([page([personal, work])], observed: now) }
        old.version = 1
        old.slices[key] = HistorySlice(source: .codex, day: start, observed: now, complete: true,
                                       rows: [personal, work], conflicts: [], notes: [])
        try PropertyListEncoder().encode(old).write(to: file)
        let collector = HistoryCollector(directory: directory, ratesFile: directory.appendingPathComponent("usage-model-rates.json"))
        #expect(await collector.workAntigravityWeek(now: now) == nil)
        let reports = await collector.reports(now: now)
        #expect(reports.count == 4 && reports.allSatisfy { $0.coverage.map(\.host) == [.local] })
        await #expect(throws: HistoryError.self) { try await collector.refresh(host: .peer1, now: now) }
        let result = try #require(reports.first { $0.days == 7 && $0.host == .local })
        #expect(result.accounts == ["Codex Unattributed": 30] && result.totalRequests == 2)
        #expect(result.coverage.first?.lastSuccess == now)
        let migrated = try PropertyListDecoder().decode(HistoryLedger.self, from: Data(contentsOf: file))
        let slice = try #require(migrated.slices[key])
        #expect(migrated.version == HistoryLedger.currentVersion && slice.complete && slice.rows.allSatisfy { $0.account == "unattributed" })
    }

    @Test func unreadableHostLedgerSurvivesRefreshAndLoadsAfterRepair() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(HistoryHosts.fixturePeers.ledgerName(for: .peer1))
        let calls = FixtureValue([HostID]())
        let collector = HistoryCollector(fixtureDirectory: directory) { host, _, source, range, _, _, _, _ in
            calls.withLock { $0.append(host) }
            guard source == .codex else { throw HistoryError.sourceUnavailable }
            return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                               revision: id, offset: 0, next: nil, split: false, finished: true, complete: [],
                               rows: [event(id, 12)], conflicts: [], notes: [], available: true)
        }
        var future = HistoryLedger()
        future.version += 1
        var invalid = HistoryLedger()
        try invalid.commit([page([event(id2, 4, .claude)], source: .claude)], observed: now)
        let restored = try PropertyListEncoder().encode(invalid)
        invalid.slices["claude/\(start)"]?.rows[0].account = "wrong"
        for rejected in try [Data("truncated".utf8), PropertyListEncoder().encode(future), PropertyListEncoder().encode(invalid)] {
            try rejected.write(to: file)
            await #expect(throws: SourceFailure.self) { try await collector.refresh(host: .peer1, now: now) }
            #expect(try Data(contentsOf: file) == rejected)
            #expect(calls.withLock { !$0.contains(.peer1) })
            let reports = await collector.reports(now: now)
            let peer = reports.first { $0.days == 7 && $0.host == .peer1 }
            #expect(peer?.coverage.first?.note?.contains(file.lastPathComponent) == true)
        }
        try await collector.refresh(host: .local, now: now)
        #expect(await collector.lastSuccess(host: .local) == now)
        var badWeek = try PropertyListDecoder().decode(HistoryLedger.self, from: restored)
        badWeek.workPrior = [WorkWeekPriorGroup(latest: start, aliases: ["invalid"])]
        let badWeekBytes = try PropertyListEncoder().encode(badWeek)
        try badWeekBytes.write(to: file)
        await #expect(throws: SourceFailure.self) { try await collector.refresh(host: .peer1, now: now) }
        let cached = await collector.reports(now: now).first { $0.days == 7 && $0.host == .peer1 }
        #expect(cached?.accounts == ["Claude": 4] && cached?.coverage.first?.note?.contains(file.lastPathComponent) == true)
        #expect(try Data(contentsOf: file) == badWeekBytes && calls.withLock { !$0.contains(.peer1) })
        try restored.write(to: file)
        try await collector.refresh(host: .peer1, now: now)
        let reports = await collector.reports(now: now)
        let peer = try #require(reports.first { $0.days == 7 && $0.host == .peer1 })
        #expect(peer.accounts == ["Claude": 4, "Codex Unattributed": 12])
        #expect(peer.coverage.first?.note?.contains(file.lastPathComponent) != true)
    }

    @Test func incompleteEmptyScanKeepsItsOriginalTimestampAndDailyBackfill() throws {
        var ledger = HistoryLedger()
        try ledger.commit([page([event(id,10)])], observed: now)
        #expect(try !ledger.commit([page([],missing:true)], observed: now.addingTimeInterval(90)))
        #expect(ledger.slices.values.first?.observed == now && ledger.slices.values.first?.complete == false)
        #expect(report([.local:ledger]).accounts["Codex Unattributed"] == 10)
        ledger.backfills = ["codex":now]
        let warm = ledger.range(source:.codex,now:now.addingTimeInterval(3600))
        #expect(warm.upperBound-warm.lowerBound == 2*day)
        let full = ledger.range(source:.codex,now:now.addingTimeInterval(86400))
        #expect(full.upperBound-full.lowerBound == 30*day)
    }

    @Test func accessibleEmptyProjectionFinishesBackfillWithoutManufacturingMeasurements() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let collector = HistoryCollector(fixtureDirectory: directory) { host, _, source, range, _, _, _, _ in
            let available = source == .codex
            return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                               revision: String(repeating: "a", count: 64), offset: 0, next: nil, split: false, finished: true,
                               complete: [], rows: [], conflicts: [], notes: available ? ["projected"] : ["absent"], available: available)
        }
        try await collector.refresh(host: .peer2, now: now)
        #expect(await collector.lastSuccess(host: .peer2) == nil)
        let reports = await collector.reports(now: now)
        let result = try #require(reports.first { $0.host == .peer2 && $0.days == 7 })
        #expect(result.coverage.first?.lastSuccess == nil && result.buckets.allSatisfy { $0.partial && $0.tokens == nil })
        #expect(result.coverage.first?.note?.contains("Unavailable this scan: claude, grok") == true)
        #expect(result.coverage.first?.note?.contains("Codex identified records only") == true)
        let bytes = try Data(contentsOf: directory.appendingPathComponent(HistoryHosts.fixturePeers.ledgerName(for: .peer2)))
        #expect(bytes.starts(with: "bplist00".utf8))
        let persisted = try PropertyListDecoder().decode(HistoryLedger.self, from: bytes)
        #expect(persisted.backfills == ["codex": now] && persisted.slices.isEmpty)
        let next = persisted.range(source: .codex, now: now.addingTimeInterval(3600))
        #expect(next.upperBound - next.lowerBound == 2 * day)
    }

    @Test func accountWideCursorFeedUsesOneRevisionAndRejectsMixedAccounts() throws {
        let row = UsageEvent(id:id,stamp:start+1,account:"grok",usage:[0,0,0,0,0,0],model:nil,tier:nil,grokModel:true,grokBot:false)
        var mac = HistoryLedger(), peer = HistoryLedger()
        var first = page([row],source:.grok)
        first.accountScope=id; first.providerTime=start+day
        var newer = page([],source:.grok,host:.peer1)
        newer.accountScope=id; newer.providerTime=start+day+10
        try mac.commit([first],observed:now)
        try peer.commit([newer],observed:now)
        #expect(report([.local:mac,.peer1:peer]).grokModelRequests == 0)
        #expect(report([.local:mac,.peer1:peer],host:.local).grokModelRequests == 1)
        newer.accountScope=id2
        try peer.commit([newer],observed:now.addingTimeInterval(1))
        #expect(report([.local:mac,.peer1:peer]).grokModelRequests == nil)
        #expect(report([.local: mac, .peer1: peer]).grokCoveredDays == nil)
        #expect(report([.local: mac, .peer1: peer]).grokFeedObservedAt == nil)
        let yesterday = start - day
        try mac.commit([window(yesterday..<start, complete: [yesterday], scope: id2, providerTime: start)], observed: now.addingTimeInterval(2))
        #expect(report([.local: mac], host: .local).grokModelRequests == 0)
        try mac.commit([window(start..<(start+day), scope: id, providerTime: start)], observed: now.addingTimeInterval(1))
        #expect(report([.local: mac], host: .local).grokModelRequests == 0)
        try mac.commit([window(start..<(start+day), scope: id, providerTime: start)], observed: now.addingTimeInterval(3))
        #expect(report([.local: mac], host: .local).grokModelRequests == nil)
        try mac.commit([first],observed:now.addingTimeInterval(4))
        var partial = page([], source: .grok, missing: true)
        partial.accountScope = id; partial.providerTime = start+day+100
        try mac.commit([partial],observed:now.addingTimeInterval(5))
        #expect(report([.local: mac], host: .local).grokModelRequests == 1)
        #expect(report([.local: mac], host: .local).grokFeedObservedAt == HistoryLedger.date(start + day + 100))
        var olderFeed = page([], source: .grok)
        olderFeed.accountScope = id; olderFeed.providerTime = start
        try mac.commit([olderFeed],observed:now.addingTimeInterval(6))
        #expect(report([.local: mac], host: .local).grokFeedObservedAt == HistoryLedger.date(start + day + 100))
        #expect(report([.local: mac], host: .local).grokModelRequests == 1)
        var oldMixed = mac
        oldMixed.version = 2; oldMixed.cursorScope = nil
        oldMixed.slices["grok/\(yesterday)"] = HistorySlice(source: .grok, day: yesterday, observed: now.addingTimeInterval(-1),
                                                            complete: true, rows: [], conflicts: [], notes: [], accountScope: id2, providerTime: start)
        oldMixed.migrate()
        #expect(oldMixed.cursorScope?.id == id && oldMixed.slices.count == 1)
    }

    @Test func grokCountsCarryTheirOwnCoverageAcrossOfflineReads() throws {
        let fourRows = (1...4).map { n in
            UsageEvent(id: String(repeating: String(n), count: 64), stamp: start + Int64(n), account: "grok",
                       usage: [0,0,0,0,0,0], model: nil, tier: nil, grokModel: true, grokBot: false)
        }
        let dates = [start - 2 * day, start - day, start], range = (start - 2 * day)..<(start + day)
        var mac = HistoryLedger(), peer = HistoryLedger()
        #expect(report([:]).grokCoveredDays == nil)
        let partial = window(range, rows: fourRows, scope: id, providerTime: start + day)
        try mac.commit([partial], observed: now)
        let some = report([.local: mac])
        #expect(some.grokModelRequests == 4 && some.grokBotRequests == 0 && some.grokCoveredDays == 0)
        #expect(some.grokRecordedRequests == 4 && some.grokBotActivityPercent == 0)
        try mac.commit([window(range, rows: fourRows, complete: dates, scope: id, providerTime: start + day)], observed: now)
        let measured = report([.local: mac])
        #expect(measured.grokModelRequests == 4 && measured.grokCoveredDays == 3 && measured.grokOverlap == nil)
        let encoded = try JSONEncoder().encode(measured)
        #expect(try JSONDecoder().decode(HistoryReport.self, from: encoded) == measured)
        var old = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        old.removeValue(forKey: "grokCoveredDays")
        old.removeValue(forKey: "grokRecordedRequests")
        let legacy = try JSONDecoder().decode(HistoryReport.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.grokModelRequests == 4 && legacy.grokCoveredDays == nil && legacy.grokOverlap == nil)
        #expect(legacy.grokRecordedRequests == nil && legacy.grokBotActivityPercent == nil)
        try peer.commit([window(range, complete: [start], scope: id, providerTime: start + day + 1)], observed: now)
        let zero = report([.peer1: peer])
        #expect(zero.grokModelRequests == 0 && zero.grokBotRequests == 0 && zero.grokCoveredDays == 1)
        #expect(zero.grokRecordedRequests == 0 && zero.grokBotActivityPercent == nil)
        try mac.commit([window(range, conflicts: [fourRows[0].id], scope: id, providerTime: start + day + 2)], observed: now.addingTimeInterval(1))
        let unresolved = report([.local: mac, .peer1: peer])
        #expect(unresolved.grokCoveredDays == 0 && unresolved.grokModelRequests == nil)
        var empty = HistoryLedger()
        try empty.commit([window(range, scope: id, providerTime: start + day)], observed: now)
        let emptyReading = report([.local: empty])
        #expect(emptyReading.grokCoveredDays == 0 && emptyReading.grokModelRequests == nil && emptyReading.grokBotRequests == nil)
        #expect(emptyReading.grokRecordedRequests == nil && emptyReading.grokBotActivityPercent == nil)
        let outside = start - 7 * day
        let shifted = UsageEvent(id: fourRows[0].id, stamp: outside+1, account: "grok", usage: [0,0,0,0,0,0],
                                 model: nil, tier: nil, grokModel: true, grokBot: false)
        let oldOnly = UsageEvent(id: id2, stamp: outside+2, account: "grok", usage: [0,0,0,0,0,0],
                                 model: nil, tier: nil, grokModel: false, grokBot: true)
        var earlier = HistoryLedger(), later = HistoryLedger()
        let oldRange = outside..<(outside+day)
        try earlier.commit([window(oldRange, rows: [shifted, oldOnly], complete: [outside], scope: id, providerTime: start)], observed: now)
        try later.commit([window(start..<(start+day), rows: fourRows, complete: [start], scope: id, providerTime: start+day)], observed: now)
        for swap in [false, true] {
            let hosts: [HostID: HistoryLedger] = swap ? [.local: later, .peer1: earlier] : [.local: earlier, .peer1: later]
            let week = report(hosts), month = report(hosts, days: 30)
            #expect(week.grokModelRequests == 3 && week.grokBotRequests == 0 && week.grokCoveredDays == 0)
            #expect(week.grokRecordedRequests == 3 && week.grokBotActivityPercent == 0)
            #expect(month.grokModelRequests == 3 && month.grokBotRequests == 1 && month.grokCoveredDays == 0)
            #expect(month.grokRecordedRequests == 4 && month.grokBotActivityPercent == 25)
        }
        var otherAccount = HistoryLedger()
        try otherAccount.commit([window((outside-day)..<outside, complete: [outside-day], scope: id2, providerTime: outside)],
                                observed: HistoryLedger.date(outside))
        let separate = [HostID.local: otherAccount, .peer1: later]
        #expect(report(separate).grokModelRequests == 4 && report(separate).grokCoveredDays == 1)
        #expect(report(separate, days: 30).grokModelRequests == nil)

        let tenRows = fourRows + (5...10).map { n in
            UsageEvent(id: String(repeating: String(n, radix: 16), count: 64), stamp: start + Int64(n), account: "grok",
                       usage: [0,0,0,0,0,0], model: nil, tier: nil, grokModel: n <= 8, grokBot: n >= 7)
        }
        var mirrored = HistoryLedger()
        try mirrored.commit([window(range, rows: tenRows, complete: dates, scope: id, providerTime: start + day)], observed: now)
        let mixed = report([.local: mirrored, .peer1: mirrored])
        #expect(mixed.grokModelRequests == 8 && mixed.grokBotRequests == 4 && mixed.grokCoveredDays == 3)
        #expect(mixed.grokRecordedRequests == 10 && mixed.grokBotActivityPercent == 40)
    }

    @Test func workWeekUsesPacificFridayAcrossBothClockChanges() throws {
        let iso = ISO8601DateFormatter()
        for (first, next, hours) in [("2026-03-06T08:00:00Z", "2026-03-13T07:00:00Z", 167),
                                     ("2026-10-30T07:00:00Z", "2026-11-06T08:00:00Z", 169)] {
            let start = try #require(iso.date(from: first)), end = try #require(iso.date(from: next))
            let week = WorkAntigravityWeek.window(containing: start)
            #expect(week.start == start && week.end == end && week.duration == Double(hours * 3600))
            #expect(WorkAntigravityWeek.window(containing: end.addingTimeInterval(-0.001)) == week)
            #expect(WorkAntigravityWeek.window(containing: end).start == end)
        }
    }

    @Test func workWeekMergesHostAliasesAndKeepsDatedEvidenceAcrossOfflineRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let observed = Int64(now.timeIntervalSince1970 * 1000) - 10_000
        let keys = "abcdef012".map { String(repeating: String($0), count: 64) }.sorted()
        let reader: HistoryCollector.PageReader = { host, _, source, range, cursor, _, _, _ in
            var rows = [UsageEvent](), groups = [[String]]()
            if source == .antigravity {
                let stamp = range.lowerBound + 1
                func row(_ slots: [Int], _ amount: Int, delay: Int64 = 0, output: Int = 4) -> UsageEvent {
                    let aliases = slots.map { keys[$0] }
                    return UsageEvent(id: aliases[0], stamp: stamp + delay, account: "work", usage: [amount, 2, 3, 0, output, 1],
                                      model: nil, tier: nil, grokModel: nil, grokBot: nil, aliases: aliases)
                }
                switch host {
                case .local: rows = [row([0,1], 10), row([3], 7), row([5,6], 25), row([7,8], 100)]
                case .peer1: rows = [row([1,2], 8, delay: 40, output: 7), row([3,4], 8)]
                case .peer2: rows = [row([2], 10)]; groups = [[keys[4], keys[5]]]
                }
            }
            let prior = source == .antigravity && host == .peer1 ? [String(repeating: "9", count: 64), keys[8]] : []
            let more = cursor + 1 < rows.count + prior.count
            let priorPage = cursor >= rows.count ? Array(prior.dropFirst(cursor - rows.count).prefix(1)) : []
            return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                               revision: keys[0], offset: cursor, next: more ? cursor + 1 : nil, split: false, finished: !more,
                               complete: [], rows: Array(rows.dropFirst(cursor).prefix(1)), conflicts: groups.flatMap { $0 },
                               notes: [], available: source == .antigravity || source == .codex,
                               providerTime: source == .antigravity ? observed : nil, conflictGroups: groups.isEmpty ? nil : groups,
                               outsideAliases: priorPage.isEmpty ? nil : priorPage)
        }
        let collector = HistoryCollector(fixtureDirectory: directory, reader: reader)
        for host in HostID.allCases { try await collector.refresh(host: host, now: now) }
        let result = try #require(await collector.workAntigravityWeek(now: now))
        #expect(result.tokens == 22 && result.requestCount == 1 && result.conflictedRequests == 2)
        #expect(result.coverage.allSatisfy { $0.observedAt == HistoryLedger.date(observed) && $0.checkedAt == now && $0.available })
        #expect(await collector.reports(now: now).allSatisfy { $0.totalRequests == 0 && $0.accounts.isEmpty })
        #expect(await collector.lastSuccess(host: .local) == HistoryLedger.date(observed))
        func saved(_ host: HostID) throws -> HistoryLedger {
            try PropertyListDecoder().decode(HistoryLedger.self, from: Data(contentsOf: directory.appendingPathComponent(HistoryHosts.fixturePeers.ledgerName(for: host))))
        }
        let swapped = try WorkAntigravityWeek.report([.peer1: saved(.local), .peer2: saved(.peer2), .local: saved(.peer1)], now: now)
        #expect(swapped?.tokens == 22 && swapped?.requestCount == 1 && swapped?.conflictedRequests == 2)
        let priorEvicted = HistoryCollector(fixtureDirectory: directory) { host, local, source, range, cursor, revision, fixture, timeout in
            if source == .antigravity {
                return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                                   revision: keys[1], offset: 0, next: nil, split: false, finished: true, complete: [], rows: [],
                                   conflicts: [], notes: ["projected"], available: true, providerTime: observed + 1000)
            }
            return try await reader(host, local, source, range, cursor, revision, fixture, timeout)
        }
        try await priorEvicted.refresh(host: .peer1, now: now)
        let offline = HistoryCollector(fixtureDirectory: directory) { _, _, _, _, _, _, _, _ in throw HistoryError.sourceUnavailable }
        let retained = try #require(await offline.workAntigravityWeek(now: now))
        #expect(retained.tokens == result.tokens && retained.requestCount == result.requestCount && retained.conflictedRequests == result.conflictedRequests)
        #expect(retained.coverage.first { $0.host == .peer1 }?.includesRetained == true)
        await #expect(throws: HistoryError.self) { try await offline.refresh(host: .local, now: now.addingTimeInterval(60)) }
        let restored = HistoryCollector(fixtureDirectory: directory, reader: reader)
        let cached = try #require(await restored.workAntigravityWeek(now: now.addingTimeInterval(120)))
        let mac = try #require(cached.coverage.first { $0.host == .local })
        #expect(cached.tokens == 22 && cached.conflictedRequests == 2)
        #expect(!mac.available && mac.observedAt == HistoryLedger.date(observed) && mac.checkedAt == now)
        #expect(await restored.workAntigravityWeek(now: result.end) == nil)
        await #expect(throws: HistoryError.self) { try await offline.refresh(host: .local, now: result.end) }
        let rolled = try #require(await offline.workAntigravityWeek(now: result.end))
        #expect(rolled.start == result.end && rolled.tokens == nil && rolled.requestCount == 0)
        #expect(rolled.coverage.allSatisfy { $0.observedAt == nil && $0.checkedAt == nil && !$0.available })
    }

    @Test func workWeekDistinguishesUnseenRequestsFromMeasuredZeroAndIgnoresFutureRequests() throws {
        let range = WorkAntigravityWeek.range(containing: now)
        let stamp = Int64(now.timeIntervalSince1970 * 1000) - 10_000
        let zeros = [0,0,0,0,0,0]
        let zero = UsageEvent(id: id, stamp: stamp, account: "work", usage: zeros, grokModel: nil, grokBot: nil, aliases: [id])
        let future = UsageEvent(id: id2, stamp: stamp + 20_000, account: "work", usage: [77,0,0,0,0,0],
                                grokModel: nil, grokBot: nil, aliases: [id2])
        func projection(_ rows: [UsageEvent], _ mtime: Int64, notes: [String] = ["projected"]) -> HistoryPage {
            HistoryPage(version: 1, host: .local, source: .antigravity, start: range.lowerBound, end: range.upperBound,
                        revision: id, offset: 0, next: nil, split: false, finished: true, complete: [], rows: rows, conflicts: [],
                        notes: notes, available: true, providerTime: mtime)
        }
        var archive = HistoryLedger()
        var slice = WorkWeekSlice(start: range.lowerBound)
        try slice.accept([projection([], stamp)], host: .local, range: range, now: now)
        archive.workAntigravity = slice
        let empty = try #require(WorkAntigravityWeek.report([.local: archive], now: now))
        #expect(empty.tokens == nil && empty.requestCount == 0 && empty.coverage.first { $0.host == .local }?.available == true)
        var stillEmpty = slice
        try stillEmpty.accept([projection([], stamp + 2000)], host: .local, range: range, now: now)
        #expect(stillEmpty.observedAt == HistoryLedger.date(stamp + 2000))
        try stillEmpty.accept([projection([], stamp + 1000)], host: .local, range: range, now: now)
        #expect(!stillEmpty.available)
        try slice.accept([projection([zero, future], stamp)], host: .local, range: range, now: now)
        try slice.accept([projection([], stamp + 1000)], host: .local, range: range, now: now.addingTimeInterval(10))
        archive.workAntigravity = slice
        let measured = try #require(WorkAntigravityWeek.report([.local: archive], now: now.addingTimeInterval(60)))
        #expect(measured.tokens == 0 && measured.requestCount == 1)
        #expect(measured.coverage.first { $0.host == .local }?.observedAt == HistoryLedger.date(stamp))
        #expect(WorkAntigravityWeek.report([.local: archive], now: now.addingTimeInterval(-60)) == nil)
        try slice.accept([projection([], stamp - 1)], host: .local, range: range, now: now.addingTimeInterval(70))
        #expect(slice.observedAt == HistoryLedger.date(stamp) && !slice.available && slice.requests.rows.count == 1)
        let updated = UsageEvent(id: id, stamp: stamp + 40, account: "work", usage: [30,0,0,0,5,2],
                                 grokModel: nil, grokBot: nil, aliases: [id])
        try slice.accept([projection([updated], stamp + 1000, notes: ["projected", "incomplete"])], host: .local, range: range, now: now)
        #expect(slice.requests.rows.map(\.stamp) == [stamp] && slice.requests.rows.map(\.tokenCount) == [35])
        #expect(slice.note == "Some work databases supplied no usage data.")
        try slice.accept([projection([updated, future], stamp + 21_000)], host: .local, range: range, now: now.addingTimeInterval(20))
        try slice.accept([projection([updated], stamp + 22_000)], host: .local, range: range, now: now.addingTimeInterval(20))
        #expect(slice.requests.rows.count == 2 && slice.observedAt == HistoryLedger.date(stamp + 21_000))
        #expect(slice.cacheWatermark == stamp + 22_000)
        #expect(slice.isValid && slice.includesRetained == true)
    }

    @Test func crossingFridayWhileCollectingReadsTheNewWeekImmediately() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let friday = WorkAntigravityWeek.window(containing: now).end
        let jobStarted = friday.addingTimeInterval(-120)
        let clock = FixtureValue(friday.addingTimeInterval(-1))
        let collector = HistoryCollector(fixtureDirectory: directory, observationDate: { clock.withLock { $0 } }) {
            host, _, source, range, _, _, _, _ in
            if source == .antigravity { clock.withLock { $0 = friday.addingTimeInterval(2) } }
            return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                               revision: id, offset: 0, next: nil, split: false, finished: true, complete: [], rows: [],
                               conflicts: [], notes: [], available: source == .antigravity || source == .codex,
                               providerTime: source == .antigravity ? range.lowerBound + 1_000 : nil)
        }
        try await collector.refresh(host: .local, now: jobStarted)
        let week = try #require(await collector.workAntigravityWeek(now: friday.addingTimeInterval(3)))
        let coverage = try #require(week.coverage.first { $0.host == .local })
        #expect(week.start == friday && week.tokens == nil)
        #expect(coverage.available && coverage.checkedAt == friday.addingTimeInterval(2))
        #expect(coverage.observedAt == friday.addingTimeInterval(1))
    }

    @Test func quietFridayRestorationReinstatesTheOriginalProjectsPriorEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let friday = WorkAntigravityWeek.range(containing: now).upperBound
        let thursday = HistoryLedger.date(friday - 1), restored = HistoryLedger.date(friday + 1000)
        func reader(scope: String, stamp: Int64, rows: [(String, Int)]) -> HistoryCollector {
            HistoryCollector(fixtureDirectory: directory) { host, _, source, range, _, _, _, _ in
                guard source == .antigravity else { throw HistoryError.sourceUnavailable }
                return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                                   revision: id, offset: 0, next: nil, split: false, finished: true, complete: [],
                                   rows: rows.map { key, tokens in UsageEvent(id: key, stamp: stamp, account: "work",
                                              usage: [tokens,0,0,0,0,0], grokModel: nil, grokBot: nil, aliases: [key]) },
                                   conflicts: [], notes: [], available: true, accountScope: scope, providerTime: stamp)
            }
        }
        try await reader(scope: id, stamp: friday - 1, rows: [(id,32)]).refresh(host: .peer1, now: thursday)
        let wrongProject = reader(scope: id2, stamp: friday, rows: [])
        await #expect(throws: HistoryError.self) { try await wrongProject.refresh(host: .peer1, now: restored) }
        let peer = reader(scope: id, stamp: friday + 1, rows: [(id,32),(id2,7)])
        try await peer.refresh(host: .local, now: restored)
        #expect(await peer.workAntigravityWeek(now: restored)?.tokens == 39)
        let original = reader(scope: id, stamp: friday - 1, rows: [])
        try await original.refresh(host: .peer1, now: restored)
        let week = try #require(await original.workAntigravityWeek(now: restored))
        #expect(week.tokens == 7 && week.conflictedRequests == 1)
        let coverage = try #require(week.coverage.first { $0.host == .peer1 })
        #expect(coverage.observedAt == nil)
    }

    @Test func weakCopiesBridgeDatedPeersAndPriorGroupsCountOneDispute() throws {
        let range = WorkAntigravityWeek.range(containing: now)
        let at = range.lowerBound + 1000
        func ledger(_ host: HostID, exact: String?, supplemental: WorkWeekAliasEvidence?) throws -> HistoryLedger {
            let rows = exact.map { key in [UsageEvent(id: key, stamp: at, account: "work", usage: [5,3,0,0,2,1],
                                                       grokModel: nil, grokBot: nil, aliases: [key])] } ?? []
            let page = HistoryPage(version: 1, host: host, source: .antigravity, start: range.lowerBound, end: range.upperBound,
                                   revision: id, offset: 0, next: nil, split: false, finished: true, complete: [], rows: rows,
                                   conflicts: [], notes: [], available: true, providerTime: at,
                                   aliasEvidence: supplemental.map { [$0] })
            var slice = WorkWeekSlice(start: range.lowerBound)
            try slice.accept([page], host: host, range: range, now: now)
            var saved = HistoryLedger()
            saved.workAntigravity = slice
            return try PropertyListDecoder().decode(HistoryLedger.self, from: PropertyListEncoder().encode(saved))
        }
        let a = try ledger(.local, exact: id, supplemental: nil)
        let b = try ledger(.peer1, exact: id2, supplemental: nil)
        let bridge = try ledger(.peer2, exact: nil, supplemental: .init(aliases: [id,id2], usage: [3,1,0,0,7,1]))
        #expect(WorkAntigravityWeek.report([.peer2: bridge], now: now)?.tokens == nil)
        let merged = try #require(WorkAntigravityWeek.report([.local: a, .peer1: b, .peer2: bridge], now: now))
        #expect(merged.requestCount == 1 && merged.tokens == 15)
        let prior = try ledger(.peer2, exact: nil, supplemental: .init(aliases: [id,id2], priorStamp: range.lowerBound - 1))
        let disputed = try #require(WorkAntigravityWeek.report([.local: a, .peer1: b, .peer2: prior], now: now))
        #expect(disputed.requestCount == 0 && disputed.tokens == nil && disputed.conflictedRequests == 1)
    }

    @Test func aRevokedOrChangedWorkProjectStaysHiddenUntilItsOriginalProfileIsVerified() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func collector(_ scope: String?, denied: Bool = false, requestID: String? = nil,
                       extraStamp: Int64? = nil, extraID: String? = nil) -> HistoryCollector {
            HistoryCollector(fixtureDirectory: directory) { host, _, source, range, _, _, _, _ in
                guard source == .antigravity else { throw HistoryError.sourceUnavailable }
                let stamp = range.lowerBound + 10
                let key = requestID ?? id
                let row = UsageEvent(id: key, stamp: stamp, account: "work", usage: [10,0,0,0,2,1],
                                     grokModel: nil, grokBot: nil, aliases: [key])
                let extraKey = extraID ?? id2
                let extra = extraStamp.map { time in UsageEvent(id: extraKey, stamp: time, account: "work", usage: [100,0,0,0,2,1],
                                                                 grokModel: nil, grokBot: nil, aliases: [extraKey]) }
                return HistoryPage(version: 1, host: host, source: source, start: range.lowerBound, end: range.upperBound,
                                   revision: id, offset: 0, next: nil, split: false, finished: true, complete: [],
                                   rows: denied ? [] : [row] + [extra].compactMap { $0 }, conflicts: [], notes: denied ? ["accessDenied"] : [],
                                   available: !denied, accountScope: scope, providerTime: denied ? nil : max(stamp, extraStamp ?? stamp))
            }
        }
        let legacy = collector(nil, requestID: id2)
        try await legacy.refresh(host: .peer1, now: now)
        let original = collector(id)
        try await original.refresh(host: .peer1, now: now)
        #expect(await original.workAntigravityWeek(now: now)?.tokens == 12)
        for invalid in [collector(nil, denied: true), collector(id2)] {
            await #expect(throws: HistoryError.self) { try await invalid.refresh(host: .peer1, now: now) }
            let suppressed = try #require(await collector(id).workAntigravityWeek(now: now))
            #expect(suppressed.tokens == nil)
            #expect(suppressed.coverage.first { $0.host == .peer1 }?.note?.contains("project") == true)
        }
        let offline = HistoryCollector(fixtureDirectory: directory) { _, _, _, _, _, _, _, _ in throw HistoryError.sourceUnavailable }
        await #expect(throws: HistoryError.self) { try await offline.refresh(host: .peer1, now: now) }
        #expect(await offline.workAntigravityWeek(now: now)?.coverage.first { $0.host == .peer1 }?.note?.contains("project") == true)
        let restored = collector(id, extraStamp: WorkAntigravityWeek.range(containing: now).lowerBound + 20)
        try await restored.refresh(host: .peer1, now: now)
        #expect(await restored.workAntigravityWeek(now: now)?.tokens == 12)
        let later = now.addingTimeInterval(1)
        let retimed = collector(id, extraStamp: Int64(later.timeIntervalSince1970 * 1000))
        try await retimed.refresh(host: .peer1, now: later)
        #expect(await retimed.workAntigravityWeek(now: later)?.tokens == 12)
        let newRequest = collector(id, extraStamp: Int64(later.timeIntervalSince1970 * 1000), extraID: String(repeating: "c", count: 64))
        try await newRequest.refresh(host: .peer1, now: later)
        #expect(await newRequest.workAntigravityWeek(now: later)?.tokens == 114)
        let other = collector(id2)
        try await other.refresh(host: .local, now: later)
        #expect(await other.workAntigravityWeek(now: later)?.tokens == nil)
    }

    @Test func projectorAndCodexBarAgreeOnGoldenNativeRecordAndRedaction() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:root) }
        let codex = root.appendingPathComponent(".codex/sessions/2025/01/01")
        let claude = root.appendingPathComponent(".claude/projects/secret-project")
        try fm.createDirectory(at:codex,withIntermediateDirectories:true)
        try fm.createDirectory(at:claude,withIntermediateDirectories:true)
        try fm.createDirectory(at:root.appendingPathComponent(".codex_work"),withIntermediateDirectories:true)
        try fm.createSymbolicLink(at: root.appendingPathComponent(".codex_work/sessions"), withDestinationURL: root.appendingPathComponent(".codex/sessions"))
        let ts = "2025-01-01T00:01:00.000Z", owner = "d0000000-1000-4000-8000-000000000001"
        // A present-day T3 instance match cannot identify the credentials that paid for an earlier request.
        let t3 = root.appendingPathComponent(".t3/userdata")
        try fm.createDirectory(at: t3, withIntermediateDirectories: true)
        try Data(#"{"providerInstances":{"codex":{"driver":"codex","config":{}}}}"#.utf8)
            .write(to: t3.appendingPathComponent("settings.json"))
        let database = t3.appendingPathComponent("statev2.sqlite")
        let sql = """
            CREATE TABLE orchestration_v2_projection_provider_threads (provider_session_id TEXT, provider_instance_id TEXT, driver TEXT);
            INSERT INTO orchestration_v2_projection_provider_threads VALUES ('\(owner)', 'codex', 'codex');
            """
        let setup = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/sqlite3"), arguments: [database.path, sql])
        try #require(setup.status == 0)
        let counts = ["input_tokens":100,"cached_input_tokens":30,"output_tokens":40,"reasoning_output_tokens":15]
        func line(_ v: [String:Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject:v),as:UTF8.self)
        }
        let record = try line(["timestamp":ts,"type":"token_usage_record","payload":["thread_id":owner,"session_id":owner,"turn_id":"turn","response_id":"resp","usage":counts,"thread_token_usage":counts,"turn_token_usage":counts,"model":"gpt-5"]])
        let lines = try [line(["timestamp":ts,"type":"session_meta","payload":["id":owner,"cwd":"private@example.org"]]),
                         line(["timestamp":ts,"type":"turn_context","payload":["turn_id":"turn","model":"gpt-5"]]),record,record]
        try (lines.joined(separator:"\n")+"\n").write(to:codex.appendingPathComponent("rollout-2025-01-01T00-00-00-"+owner+".jsonl"), atomically:true,encoding:.utf8)
        let a = try line(["timestamp":ts,"type":"assistant","sessionId":"secret-session","requestId":"secret-request","message":["id":"secret-message","content":"private@example.org","model":"claude-opus-5-5","usage":["input_tokens":100,"cache_read_input_tokens":30,"cache_creation_input_tokens":10,"output_tokens":40]]])
        try (a+"\n"+a+"\n").write(to:claude.appendingPathComponent("session.jsonl"),atomically:true,encoding:.utf8)
        let file = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/PromptFuelCore/History/Resources/history_projector.py")
        let script = try Data(contentsOf:file)
        func run(_ source: HistorySource, raw: Bool = false, host: HostID = .local) async throws -> HistoryPage {
            var args = ["-IB","-"]
            if raw {
                // Exercise the Linux path against exactly the same fixture on systems that have the native CLI.
                let driver = "import sys; ns={'__name__':'fixture'};exec(sys.stdin.buffer.read(),ns);s,e=map(int,sys.argv[3:5]);p=ns['Projection'](s,e);ns['scan_native'](ns['Path'].home(),'codex',p);print(ns['json'].dumps(ns['envelope'](p,'local','codex',0,'-')))"
                args=["-IB","-c",driver]
            }
            args += [host.rawValue,source.rawValue,String(start),String(start+day),"0","-"]
            var environment = ["HOME":root.path,"PATH":"/usr/bin:/bin"]
            if host != .local { environment["SSH_CONNECTION"] = "fixture" }
            let r = try await ProcessRunner.run(URL(fileURLWithPath:"/usr/bin/python3"),arguments:args,input:script,environment:environment,timeout:50)
            #expect(r.status == 0)
            let output = String(decoding:r.output,as:UTF8.self)
            #expect(!output.contains(owner) && !output.contains("private@example.org") && !output.contains("secret-project"))
            let page = try JSONDecoder().decode(HistoryPage.self,from:r.output)
            try page.validate(host:host,source:source,range:start..<start+day,cursor:0,revision:nil)
            return page
        }
        let projected = try await run(.codex,raw:true), native = try await run(.codex), anthropic = try await run(.claude)
        let peer = try await run(.codex, host: .peer1)
        #expect(peer.rows == native.rows)
        #expect(native.rows.count == 1 && projected.rows.count == 1 && anthropic.rows.count == 1)
        #expect(native.rows.first?.id == projected.rows.first?.id && native.rows.first?.usage == projected.rows.first?.usage)
        #expect(native.rows.first?.tokenCount == 140 && anthropic.rows.first?.tokenCount == 180)
        #expect(native.rows.first?.account == "unattributed" && projected.rows.first?.account == "unattributed")
        let range = WorkAntigravityWeek.range(containing: now)
        let weekly = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-IB", "-", "local", "antigravity", String(range.lowerBound), String(range.upperBound), "0", "-", "fixture"],
            input: script, environment: ["HOME": root.path, "PATH": "/usr/bin:/bin"])
        try #require(weekly.status == 0)
        let wire = try JSONDecoder().decode(HistoryPage.self, from: weekly.output)
        var week = WorkWeekSlice(start: range.lowerBound)
        try week.accept([wire], host: .local, range: range, now: now)
        #expect(week.requests.rows.count == 1 && week.requests.rows.first?.tokenCount == 140 && week.observedAt == HistoryLedger.date(range.lowerBound))
    }
}
