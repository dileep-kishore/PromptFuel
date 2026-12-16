import Foundation

struct WorkWeekPriorGroup: Codable {
    let latest: Int64
    let aliases: [String]
}

enum WorkWeekRetention {
    static func valid(_ groups: [WorkWeekPriorGroup]) -> Bool {
        groups.count <= 100_000 && groups.reduce(0) { $0 + $1.aliases.count } <= 300_000 &&
            groups.allSatisfy { (0..<253_402_300_800_000).contains($0.latest) && WorkWeekRequests.validAliases($0.aliases) }
    }

    private static func retained(in ledger: HistoryLedger, range: Range<Int64>, now: Date) -> [WorkWeekPriorGroup] {
        let cutoff = (HistoryLedger.end(now) - 30 * HistoryLedger.day)..<range.lowerBound
        var groups = (ledger.workPrior ?? []).filter { cutoff.contains($0.latest) }
        // A legacy work hash can disprove a date without attributing any tokens to a project.
        guard let slice = ledger.workAntigravity, slice.accountScope == nil || slice.accountScope == ledger.workProjectScope,
              slice.start < range.lowerBound,
              let sliceRange = WorkAntigravityWeek.savedRange(startingAt: slice.start),
              slice.checkedAt.map({ $0 <= now }) ?? true else { return groups }
        for row in slice.requests.rows where cutoff.contains(row.stamp) {
            groups.append(WorkWeekPriorGroup(latest: row.stamp, aliases: row.aliases ?? [row.id]))
        }
        // Contested copies have no single timestamp. The last observation bounds the prior-week copy.
        let end = sliceRange.upperBound
        let latest = min(end - 1, slice.observedAt.map { Int64($0.timeIntervalSince1970 * 1000) } ?? end - 1)
        if cutoff.contains(latest) {
            groups.append(contentsOf: slice.requests.conflicts.map { WorkWeekPriorGroup(latest: latest, aliases: $0) })
        }
        var legacy = slice.outsideAliases ?? []
        for item in slice.requests.evidence ?? [] {
            guard let stamp = item.priorStamp else { continue }
            legacy.subtract(item.aliases)
            if cutoff.contains(stamp) { groups.append(WorkWeekPriorGroup(latest: stamp, aliases: item.aliases)) }
        }
        // Legacy cache entries recorded only that these hashes came before this slice's week.
        if cutoff.contains(slice.start - 1) {
            groups.append(contentsOf: legacy.map { WorkWeekPriorGroup(latest: slice.start - 1, aliases: [$0]) })
        }
        return groups
    }

    static func outsideGroups(in ledger: HistoryLedger, range: Range<Int64>, now: Date) -> [[String]] {
        retained(in: ledger, range: range, now: now).map(\.aliases)
    }

    static func archive(in ledger: inout HistoryLedger, range: Range<Int64>, now: Date) throws {
        var dates: [[String]: Int64] = [:]
        for group in retained(in: ledger, range: range, now: now) {
            dates[group.aliases] = max(group.latest, dates[group.aliases] ?? 0)
        }
        let groups = dates.map { WorkWeekPriorGroup(latest: $0.value, aliases: $0.key) }
        guard valid(groups) else { throw HistoryError.budget }
        ledger.workPrior = groups.isEmpty ? nil : groups.sorted { $0.aliases.lexicographicallyPrecedes($1.aliases) }
    }
}
