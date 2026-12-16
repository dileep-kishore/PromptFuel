import Foundation

public struct WorkAntigravityHostCoverage: Codable, Equatable, Sendable {
    public let host: HostID
    public let observedAt: Date?
    public let checkedAt: Date?
    public let requestCount: Int
    public let available: Bool
    public let note: String?
    public var includesRetained: Bool?
    public var contributed: Bool?
    public var contributedToTotal: Bool { contributed ?? (requestCount > 0) }

    public init(host: HostID, observedAt: Date?, checkedAt: Date?, requestCount: Int, available: Bool, note: String?) {
        self.host = host
        self.observedAt = observedAt
        self.checkedAt = checkedAt
        self.requestCount = requestCount
        self.available = available
        self.note = note
    }
}

public struct WorkAntigravityWeek: Codable, Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let tokens: Int?
    public let requestCount: Int
    public let conflictedRequests: Int
    public let coverage: [WorkAntigravityHostCoverage]
    public let estimatedSpendUSD: Double?
    public let pricingDate: Date?
    private let pricedRequestCount: Int?
    private var earlierReadings: [Self]?

    public var pricedRequests: Int { pricedRequestCount ?? 0 }
    public func estimatedRemainingUSD(budgetUSD: Double?) -> Double? {
        guard let budgetUSD, budgetUSD.isFinite, budgetUSD > 0, pricedRequests > 0,
              let estimatedSpendUSD, estimatedSpendUSD.isFinite, estimatedSpendUSD >= 0 else { return nil }
        return max(0, budgetUSD - estimatedSpendUSD)
    }
    public var contributingHosts: Int { coverage.filter(\.contributedToTotal).count }

    public init(start: Date, end: Date, tokens: Int?, requestCount: Int, conflictedRequests: Int,
                coverage: [WorkAntigravityHostCoverage], estimatedSpendUSD: Double? = nil,
                pricedRequests: Int = 0, pricingDate: Date? = nil) {
        self.start = start
        self.end = end
        self.tokens = tokens
        self.requestCount = requestCount
        self.conflictedRequests = conflictedRequests
        self.coverage = coverage
        self.estimatedSpendUSD = estimatedSpendUSD
        self.pricedRequestCount = pricedRequests
        self.pricingDate = pricingDate
    }

    public func futureHostTimes(at now: Date) -> [Date] {
        coverage.compactMap { host in
            [host.observedAt, host.checkedAt].compactMap { $0 }.max()
        }.filter { $0 > now }
    }

    public var hasClockHistory: Bool { earlierReadings != nil }

    public func reading(at date: Date) -> Self? {
        guard start <= date, date < end else { return nil }
        if futureHostTimes(at: date).isEmpty { return self }
        return earlierReadings?.last { $0.start == start && $0.end == end && $0.futureHostTimes(at: date).isEmpty }
    }

    /// 2026-12-10T16:06:48Z, when the lab's Antigravity Work quota pool reset; it resets every 7 days.
    /// `history_projector.py` keeps the same value in `WORK_WEEK_ANCHOR`.
    static let resetAnchor: Int64 = 1_796_918_808_000
    static let period: Int64 = 7 * HistoryLedger.day

    public static func window(containing now: Date) -> DateInterval {
        let range = range(containing: now)
        return DateInterval(start: HistoryLedger.date(range.lowerBound), end: HistoryLedger.date(range.upperBound))
    }

    static func range(containing now: Date) -> Range<Int64> {
        let millis = Int64(floor(now.timeIntervalSince1970 * 1000))
        let offset = (millis - resetAnchor) % period
        let start = millis - (offset < 0 ? offset + period : offset)
        return start..<(start + period)
    }

    /// The week a saved slice covers. Slices saved before December 2026 start at Friday midnight Pacific.
    static func savedRange(startingAt start: Int64) -> Range<Int64>? {
        let current = range(containing: HistoryLedger.date(start))
        return current.lowerBound == start ? current : legacyRange(startingAt: start)
    }

    static func isLegacy(_ start: Int64) -> Bool {
        range(containing: HistoryLedger.date(start)).lowerBound != start && legacyRange(startingAt: start) != nil
    }

    private static func legacyRange(startingAt start: Int64) -> Range<Int64>? {
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let date = HistoryLedger.date(start)
        guard pacific.startOfDay(for: date) == date, pacific.component(.weekday, from: date) == 6,
              let end = pacific.date(byAdding: .day, value: 7, to: date) else { return nil }
        return start..<Int64(end.timeIntervalSince1970 * 1000)
    }

    static func report(_ ledgers: [HostID: HistoryLedger], hosts: [HostID] = HostID.allCases, now: Date, rates: HistoryRates = .init()) -> Self? {
        guard var result = subtotal(ledgers, hosts: hosts, now: now, rates: rates) else { return nil }
        // At most three local subtotals let a clock correction paint without rescanning the hosts.
        let hostTimes = Set(result.coverage.compactMap { [$0.observedAt, $0.checkedAt].compactMap { $0 }.max() })
        result.earlierReadings = hostTimes.union([result.start]).sorted().dropLast().compactMap { asOf in
            guard result.start <= asOf, asOf <= now else { return nil }
            return subtotal(ledgers, hosts: hosts, now: asOf, rates: rates)
        }
        return result
    }

    private static func subtotal(_ ledgers: [HostID: HistoryLedger], hosts: [HostID], now: Date, rates: HistoryRates) -> Self? {
        let range = range(containing: now)
        let permitted = ledgers.filter { $0.value.workAccessSuspended != true }
        let current = permitted.compactMapValues(\.workAntigravity).filter {
            $0.value.start == range.lowerBound && ($0.value.checkedAt ?? .distantPast) <= now && ($0.value.observedAt ?? .distantPast) <= now
        }
        guard !current.isEmpty || ledgers.values.contains(where: { $0.workFailedWeek == range.lowerBound || $0.workAccessSuspended == true }) else { return nil }
        let cutoff = Int64(floor(now.timeIntervalSince1970 * 1000))
        var rows = [UsageEvent](), disputes = [[String]]()
        var evidence = [WorkWeekAliasEvidence]()
        var priorGroups = [[String]]()
        var outsideAliases = Set<String>()
        let scopes = Set(current.values.compactMap(\.accountScope))
        let project = scopes.count == 1 ? scopes.first : nil
        var sourceIDs = [HostID: [String]]()
        var coverage = hosts.map { host in
            let ledger = ledgers[host]
            let slice = current[host]
            if let ledger = permitted[host], ledger.workProjectScope == nil || ledger.workProjectScope == project {
                priorGroups.append(contentsOf: WorkWeekRetention.outsideGroups(in: ledger, range: range, now: now))
            }
            let note: String?
            if ledger?.workAccessSuspended == true { note = "Work usage access is disabled or the selected project changed." }
            else if slice != nil && scopes.count > 1 { note = "Selected work projects differ across hosts." }
            else if let slice, project != nil, slice.accountScope == nil {
                note = slice.note ?? "Awaiting verification of this work project."
            }
            else { note = nil }
            if let note {
                return WorkAntigravityHostCoverage(host: host, observedAt: nil, checkedAt: nil, requestCount: 0, available: false, note: note)
            }
            let observable = slice?.requests.rows.filter { $0.stamp <= cutoff } ?? []
            sourceIDs[host] = observable.map(\.id) + (slice?.requests.evidence ?? []).compactMap {
                $0.usage == nil ? nil : $0.aliases.first
            }
            rows.append(contentsOf: observable)
            disputes.append(contentsOf: slice?.requests.conflicts ?? [])
            evidence.append(contentsOf: slice?.requests.evidence ?? [])
            if let prior = slice?.outsideAliases { outsideAliases.formUnion(prior) }
            var source = WorkAntigravityHostCoverage(host: host, observedAt: slice?.observedAt, checkedAt: slice?.checkedAt,
                                                     requestCount: observable.count, available: slice?.available == true, note: slice?.note)
            source.includesRetained = slice?.includesRetained
            return source
        }
        let result = WorkWeekRequests(rows: rows, conflicts: disputes, outsideAliases: outsideAliases,
                                      outsideGroups: priorGroups, evidence: evidence)
        let accepted = Set(result.rows.flatMap { $0.aliases ?? [$0.id] })
        for index in coverage.indices {
            coverage[index].contributed = sourceIDs[coverage[index].host]?.contains(where: accepted.contains) == true
        }
        let prices = result.rows.compactMap(rates.estimateWorkRequest)
        return Self(start: HistoryLedger.date(range.lowerBound), end: HistoryLedger.date(range.upperBound),
                    tokens: result.rows.isEmpty ? nil : result.rows.reduce(0) { $0 + $1.tokenCount },
                    requestCount: result.rows.count, conflictedRequests: result.conflicts.count, coverage: coverage,
                    estimatedSpendUSD: prices.isEmpty ? nil : prices.reduce(0, +), pricedRequests: prices.count,
                    pricingDate: prices.isEmpty ? nil : rates.fetchedAt)
    }
}

struct WorkWeekRequests: Codable {
    var rows: [UsageEvent]
    var conflicts: [[String]]
    var evidence: [WorkWeekAliasEvidence]?

    static func validAliases(_ values: [String]) -> Bool {
        (1...64).contains(values.count) && values.allSatisfy(HistoryLedger.digest) &&
            zip(values, values.dropFirst()).allSatisfy { $0 < $1 }
    }

    init(rows: [UsageEvent] = [], conflicts: [[String]] = [], outsideAliases: Set<String> = [],
         outsideGroups: [[String]] = [], evidence: [WorkWeekAliasEvidence] = []) {
        // One copy can contain both stable IDs while each other host knows only one.
        var parents = [String: String]()
        func root(_ id: String) -> String {
            var key = id
            while let parent = parents[key], parent != key { key = parent }
            var path = id
            while let parent = parents[path], parent != key {
                parents[path] = key
                path = parent
            }
            return key
        }
        func join(_ aliases: [String]) {
            guard let first = aliases.first else { return }
            let destination = root(first)
            parents[destination] = destination
            for id in aliases.dropFirst() { parents[root(id)] = destination }
        }
        for row in rows { join(row.aliases ?? [row.id]) }
        for aliases in conflicts { join(aliases) }
        for item in evidence { join(item.aliases) }
        for aliases in outsideGroups { join(aliases) }
        let excluded = Set(conflicts.compactMap { $0.first.map(root) })
        let records = Dictionary(grouping: rows) { root($0.id) }
        let supplements = Dictionary(grouping: evidence) { root($0.aliases[0]) }
        let older = Set(outsideGroups.compactMap { $0.first.map(root) })
        let components = Dictionary(grouping: Array(parents.keys), by: root)
        self.rows = []
        self.conflicts = []
        var unresolved = [WorkWeekAliasEvidence]()
        for (key, group) in components {
            let aliases = group.sorted()
            let copies = records[key] ?? []
            let extra = supplements[key] ?? []
            let prior = extra.compactMap(\.priorStamp).max()
            let hasPrior = prior != nil || older.contains(key) || !outsideAliases.isDisjoint(with: aliases)
            if let prior { unresolved.append(.init(aliases: aliases, priorStamp: prior, usage: nil)) }
            if excluded.contains(key) || hasPrior && !copies.isEmpty {
                self.conflicts.append(aliases)
                continue
            }
            guard !hasPrior else { continue }
            let counts = copies.map(\.usage) + extra.compactMap(\.usage)
            guard var usage = counts.first else { continue }
            for update in counts.dropFirst() {
                for index in usage.indices { usage[index] = max(usage[index], update[index]) }
            }
            var models = Set(copies.compactMap(\.model) + extra.compactMap(\.model))
            // A retained fingerprint and a newer public name can identify the same model.
            if models.count == 2, let name = models.first(where: { !$0.hasPrefix("sha256:") }) {
                models.remove(HistoryRates.workModelKey(name))
            }
            let conflict = models.count > 1 || copies.contains { $0.pricingUnavailable == true } ||
                extra.contains { $0.pricingUnavailable == true }
            let model = conflict ? nil : models.first
            if let stamp = copies.map(\.stamp).min() {
                self.rows.append(UsageEvent(id: aliases[0], stamp: stamp, account: "work", usage: usage,
                                            model: model, tier: nil, grokModel: nil, grokBot: nil, aliases: aliases,
                                            pricingUnavailable: conflict ? true : nil))
            } else {
                unresolved.append(.init(aliases: aliases, priorStamp: nil, usage: usage, model: model,
                                        pricingUnavailable: conflict ? true : nil))
            }
        }
        self.evidence = unresolved.isEmpty ? nil : unresolved.sorted { $0.aliases[0] < $1.aliases[0] }
        self.rows.sort { $0.id < $1.id }
        self.conflicts.sort { $0[0] < $1[0] }
    }
}

struct WorkWeekSlice: Codable {
    let start: Int64
    var accountScope: String?
    var cacheWatermark: Int64?
    var includesRetained: Bool?
    var interruptedAliases: Set<String>?
    var observedAt: Date?
    var checkedAt: Date?
    var available = false
    var note: String?
    var requests = WorkWeekRequests()
    var outsideAliases: Set<String>?

    var isValid: Bool {
        guard (0..<253_402_300_800_000).contains(start),
              let range = WorkAntigravityWeek.savedRange(startingAt: start) else { return false }
        let latest = cacheWatermark.map(HistoryLedger.date) ?? observedAt ?? .distantPast
        return requests.rows.count <= 100_000 && requests.conflicts.count <= 100_000 &&
            (interruptedAliases.map { $0.count <= 100_000 && $0.allSatisfy(HistoryLedger.digest) } ?? true) &&
            (accountScope.map(HistoryLedger.digest) ?? true) &&
            (cacheWatermark.map { (0...253_402_300_800_000).contains($0) } ?? true) &&
            ((requests.evidence ?? []).count <= 100_000 && (requests.evidence ?? []).allSatisfy {
                $0.isValid(weekStart: start, observed: cacheWatermark)
            }) &&
            (outsideAliases.map { $0.count <= 100_000 && $0.allSatisfy(HistoryLedger.digest) } ?? true) &&
            requests.rows.allSatisfy { $0.isValid(source: .antigravity, range: range) } &&
            requests.conflicts.allSatisfy(WorkWeekRequests.validAliases) &&
            (requests.rows.isEmpty || observedAt != nil) && requests.rows.allSatisfy { HistoryLedger.date($0.stamp) <= latest } &&
            (observedAt.map { (0...253_402_300_800).contains($0.timeIntervalSince1970) } ?? true) &&
            (checkedAt.map { (0...253_402_300_800).contains($0.timeIntervalSince1970) } ?? true)
    }

    /// A Friday-start slice from before the reset moved, carried into the reset week that contains its start.
    /// Its conflicts, undated outside aliases and later prior stamps can all lie inside that week; the next scan rebuilds them.
    func rebased(to range: Range<Int64>) -> WorkWeekSlice {
        var carried = requests
        carried.rows.removeAll { !range.contains($0.stamp) }
        carried.conflicts = []
        carried.evidence = carried.evidence?.filter { $0.priorStamp.map { $0 < range.lowerBound } ?? true }
        return WorkWeekSlice(start: range.lowerBound, accountScope: accountScope, cacheWatermark: cacheWatermark,
                             includesRetained: includesRetained, interruptedAliases: interruptedAliases, observedAt: observedAt,
                             checkedAt: checkedAt, available: available, note: note, requests: carried)
    }

    mutating func accept(_ pages: [HistoryPage], host: HostID, range: Range<Int64>, now: Date, trustedSince: Int64? = nil) throws {
        guard let first = pages.first, let mtime = first.providerTime, first.available,
              HistoryLedger.date(mtime) <= now else { throw HistoryError.invalid }
        var rows = [UsageEvent]()
        let groups = first.conflictGroups ?? []
        var ids = Set<String>()
        var prior = Set<String>()
        var evidence = [WorkWeekAliasEvidence]()
        var cursor = 0
        for (index, page) in pages.enumerated() {
            try page.validate(host: host, source: .antigravity, range: range, cursor: cursor, revision: first.revision)
            let chunk = page.outsideAliases ?? []
            guard page.available, page.providerTime == mtime, page.notes == first.notes, page.finished == (index == pages.count - 1),
                  page.accountScope == first.accountScope,
                  (page.conflictGroups ?? []) == groups, page.conflicts == first.conflicts,
                  prior.count + chunk.count <= 100_000, chunk.allSatisfy({ prior.insert($0).inserted }),
                  ids.count + page.rows.count <= 100_000, page.rows.allSatisfy({ ids.insert($0.id).inserted })
            else { throw HistoryError.invalid }
            rows.append(contentsOf: page.rows.filter { $0.stamp <= mtime })
            evidence.append(contentsOf: page.aliasEvidence ?? [])
            guard evidence.count <= 100_000 else { throw HistoryError.budget }
            cursor += page.weeklyItemCount
        }
        if cacheWatermark.map({ mtime < $0 }) == true || observedAt.map({ HistoryLedger.date(mtime) < $0 }) == true {
            checkedAt = now
            available = false
            note = "Work cache predates the saved reading."
            return
        }
        if let trustedSince, trustedSince >= start {
            // The T3 cache can still contain another project's requests after switching back.
            var trusted = Set(requests.rows.flatMap { $0.aliases ?? [$0.id] })
            var interrupted = interruptedAliases ?? []
            rows.removeAll { row in
                let aliases = row.aliases ?? [row.id]
                if !interrupted.isDisjoint(with: aliases) || row.stamp <= trustedSince && trusted.isDisjoint(with: aliases) {
                    interrupted.formUnion(aliases)
                    return true
                }
                return false
            }
            guard interrupted.count <= 100_000 else { throw HistoryError.budget }
            interruptedAliases = interrupted.isEmpty ? nil : interrupted
            trusted.formUnion(rows.flatMap { $0.aliases ?? [$0.id] })
            evidence.removeAll { $0.priorStamp == nil && (trusted.isDisjoint(with: $0.aliases) || !interrupted.isDisjoint(with: $0.aliases)) }
        }
        // A truncated T3 cache can lose a valid request between two successful reads.
        if let outsideAliases { prior.formUnion(outsideAliases) }
        guard prior.count <= 100_000 else { throw HistoryError.budget }
        let retained = HistoryLedger.end(now) - 30 * HistoryLedger.day
        let oldEvidence = (requests.evidence ?? []).filter { $0.priorStamp.map { $0 >= retained } ?? true }
        let merged = WorkWeekRequests(rows: requests.rows + rows, conflicts: requests.conflicts + groups,
                                      outsideAliases: prior, evidence: oldEvidence + evidence)
        guard merged.rows.count <= 100_000, merged.conflicts.count <= 100_000,
              (merged.evidence ?? []).count <= 100_000,
              (merged.evidence ?? []).allSatisfy({ $0.aliases.count <= 64 }),
              merged.rows.allSatisfy({ ($0.aliases?.count ?? 0) <= 64 }),
              merged.conflicts.allSatisfy({ $0.count <= 64 }) else { throw HistoryError.budget }
        let seen = Set(rows.flatMap { $0.aliases ?? [$0.id] } + groups.flatMap { $0 })
        let allReconfirmed = requests.rows.allSatisfy { !seen.isDisjoint(with: $0.aliases ?? [$0.id]) } &&
            requests.conflicts.allSatisfy { !seen.isDisjoint(with: $0) }
        includesRetained = allReconfirmed ? nil : true
        requests = merged
        cacheWatermark = mtime
        accountScope = first.accountScope ?? accountScope
        outsideAliases = prior.isEmpty ? nil : prior
        checkedAt = now
        available = true
        if first.notes.contains("incomplete") {
            note = "Some work databases supplied no usage data."
        } else {
            note = first.notes.contains("unidentified") || first.notes.contains("invalid") ? "Some requests lack usable evidence." : nil
        }
        if observedAt == nil || allReconfirmed {
            observedAt = max(observedAt ?? .distantPast, HistoryLedger.date(mtime))
        }
    }
}
