import Foundation

enum HistoryReportBuilder {
    private struct CursorConflicts {
        var ids = Set<String>()
        var days = Set<Int64>()
    }

    static func report(_ ledgers: [HostID:HistoryLedger], hosts configured: [HostID] = HostID.allCases, failures: [HostID:Set<HistorySource>] = [:],
                       rates: HistoryRates, host: HostID?, days: Int, now: Date) -> HistoryReport {
        let hosts = host.map { [$0] } ?? configured
        let end = HistoryLedger.end(now), start = end - Int64(days)*HistoryLedger.day
        let period = start..<end
        let retained = (end - 30 * HistoryLedger.day)..<end
        let dates = Array(stride(from: start, to: end, by: Int(HistoryLedger.day)))
        var accepted = [String:UsageEvent]()
        var outsideIDs = Set<String>()
        var conflicts = Set<String>()
        var visibleConflict = false
        var partialDays = Set<Int64>()
        var measuredDays = Set<Int64>()
        var cursorSnapshots = [HistorySlice]()
        var cursorScopes = Set<String>()
        var cursorConflicts = [String:CursorConflicts]()
        var coverage = [HostCoverage]()

        for host in hosts {
            let values = ledgers[host].map { Array($0.slices.values) } ?? []
            if let scope = ledgers[host]?.cursorScope, scope.observed >= HistoryLedger.date(start) { cursorScopes.insert(scope.id) }
            var conflictDays = Set<Int64>()
            for (id, conflict) in ledgers[host]?.unresolved ?? [:] where conflict.days.contains(where: retained.contains) {
                if conflict.source == .grok {
                    if let scope = ledgers[host]?.cursorScope?.id {
                        cursorConflicts[scope, default: CursorConflicts()].ids.insert(id)
                        cursorConflicts[scope, default: CursorConflicts()].days.formUnion(conflict.days)
                    }
                }
                else {
                    conflicts.insert(id)
                    conflictDays.formUnion(conflict.days)
                }
            }
            var latest: Date?
            var good = [Int64:Set<HistorySource>]()
            var hints = Set(ledgers[host]?.scans?.filter { $0.key != "grok" }.values.flatMap(\.notes) ?? [])
            for slice in values where retained.contains(slice.day) {
                if slice.source == .grok {
                    if let scope = slice.accountScope {
                        cursorSnapshots.append(slice)
                        if period.contains(slice.day) { cursorScopes.insert(scope) }
                    }
                    continue
                }
                guard period.contains(slice.day) else {
                    // Matching an in-window ID here proves the retained copies disagree on its timestamp.
                    outsideIDs.formUnion(slice.rows.lazy.map(\.id))
                    continue
                }
                if slice.complete { good[slice.day, default: []].insert(slice.source) }
                if slice.complete || !slice.rows.isEmpty { measuredDays.insert(slice.day) }
                if let observed = slice.observed { latest = max(latest ?? .distantPast, observed) }
                hints.formUnion(slice.notes)
                for row in slice.rows {
                    guard var existing = accepted[row.id] else { accepted[row.id] = row; continue }
                    if !existing.hasSameMeasurement(as: row) {
                        conflicts.insert(row.id)
                        partialDays.formUnion([existing.stamp / HistoryLedger.day * HistoryLedger.day, slice.day])
                    } else {
                        existing.mergePricing(from: row)
                        accepted[row.id] = existing
                    }
                }
            }
            let missing = dates.filter { conflictDays.contains($0) || good[$0] != [.codex,.claude] }
            partialDays.formUnion(missing)
            var details = [String]()
            if let failed = failures[host], !failed.isEmpty {
                details.append("Unavailable this scan: " + failed.map(\.rawValue).sorted().joined(separator: ", "))
            }
            if hints.contains("projected") { details.append("Codex identified records only") }
            if hints.contains("excluded") || hints.contains("legacy") { details.append("Native exclusions") }
            if hints.contains("changing") { details.append("Archive changed during scan") }
            let datedConflict = conflictDays.contains(where: period.contains)
            if datedConflict { visibleConflict = true }
            if hints.contains("conflict") || datedConflict {
                details.append("Conflicting copies excluded")
            }
            coverage.append(HostCoverage(host: host, lastSuccess: latest, missing: missing.map(HistoryLedger.date),
                                         note: details.isEmpty ? nil : details.joined(separator: " · ")))
        }

        var accounts = [String:Int](), daily = [Int64:Int]()
        var estimated = 0.0, priced = 0, total = 0
        for row in accepted.values {
            let day = row.stamp / HistoryLedger.day * HistoryLedger.day
            if conflicts.contains(row.id) || outsideIDs.contains(row.id) {
                partialDays.insert(day)
                visibleConflict = true
                continue
            }
            let label = row.account == "claude" ? "Claude" : "Codex Unattributed"
            accounts[label, default: 0] += row.tokenCount
            daily[day, default: 0] += row.tokenCount
            total += 1
            if !row.hasUnsupportedPricing, let price = rates.estimate(row) { estimated += price; priced += 1 }
        }
        let buckets = dates.map { day in
            HistoryDay(date: HistoryLedger.date(day), tokens: daily[day] ?? (measuredDays.contains(day) && !partialDays.contains(day) ? 0 : nil),
                       partial: partialDays.contains(day))
        }
        var notes = [String]()
        if accounts["Codex Unattributed"] != nil {
            notes.append("Codex request logs omit the account that paid for each request.")
        }
        if priced > 0, let date = rates.fetchedAt {
            notes.append("Estimated API equivalent at T3 catalog rates dated \(date.formatted(date: .abbreviated, time: .omitted)).")
        }
        if total > priced { notes.append("\(total-priced) requests lack confirmed pricing.") }
        if visibleConflict { notes.append("Conflicting request IDs are excluded from recorded totals.") }
        let grok = cursorActivity(cursorSnapshots, scopes: cursorScopes, conflicts: cursorConflicts, period: period)
        notes += grok.notes
        var report = HistoryReport(days: days, host: host, start: HistoryLedger.date(start), end: HistoryLedger.date(end),
                             buckets: buckets, accounts: accounts, estimatedUSD: priced > 0 ? estimated : nil,
                             pricedRequests: priced, totalRequests: total, coverage: coverage,
                             grokModelRequests: grok.model, grokBotRequests: grok.bot, grokOverlap: nil,
                             grokCoveredDays: grok.coveredDays, grokRecordedRequests: grok.total, notes: notes)
        if cursorScopes.count == 1, let scope = cursorScopes.first {
            let watermarks = hosts.compactMap { ledgers[$0]?.cursorScope }.filter { $0.id == scope }.compactMap(\.providerTime)
            let sliceTimes = cursorSnapshots.filter { $0.accountScope == scope }.compactMap(\.providerTime)
            report.grokFeedObservedAt = (watermarks + sliceTimes).max().map(HistoryLedger.date)
        }
        return report
    }

    private static func cursorActivity(_ slices: [HistorySlice], scopes: Set<String>, conflicts: [String: CursorConflicts],
                                       period: Range<Int64>) -> (model: Int?, bot: Int?, total: Int?, coveredDays: Int?, notes: [String]) {
        guard let scope = scopes.first else { return (nil, nil, nil, nil, []) }
        guard scopes.count == 1 else {
            return (nil, nil, nil, nil, ["Different Cursor accounts were observed. Select a host to inspect its account activity."])
        }
        var recorded = [String:UsageEvent]()
        var excluded = conflicts[scope]?.ids ?? []
        var uncertain = conflicts[scope]?.days ?? []
        var complete = Set<Int64>()
        for (day, copies) in Dictionary(grouping: slices.filter { $0.accountScope == scope }, by: \.day) {
            let full = copies.filter(\.complete)
            let candidates = full.isEmpty ? copies : full
            let newest = candidates.compactMap(\.providerTime).max()
            let current = candidates.filter { $0.providerTime == newest }
            guard let first = current.first else { continue }
            // Both Macs can cache the same account-wide feed. Compare equal-date revisions and use it once.
            let firstRows = Dictionary(uniqueKeysWithValues: first.rows.map { ($0.id, $0) })
            for copy in current.dropFirst() {
                let other = Dictionary(uniqueKeysWithValues: copy.rows.map { ($0.id, $0) })
                for id in Set(firstRows.keys).union(other.keys) where firstRows[id] != other[id] {
                    excluded.insert(id)
                    uncertain.insert(day)
                }
            }
            if period.contains(day) {
                if first.complete { complete.insert(day) }
            }
            for row in first.rows {
                if let earlier = recorded[row.id], earlier != row {
                    excluded.insert(row.id)
                    uncertain.insert(day)
                    uncertain.insert(earlier.stamp / HistoryLedger.day * HistoryLedger.day)
                }
                recorded[row.id] = row
            }
        }
        var model = 0, bot = 0, total = 0
        for row in recorded.values where period.contains(row.stamp) {
            if excluded.contains(row.id) {
                uncertain.insert(row.stamp / HistoryLedger.day * HistoryLedger.day)
            } else {
                // The ledger accepts only model- or Bot-labeled rows, and an ID can carry both labels.
                total += 1
                if row.grokModel == true { model += 1 }
                if row.grokBot == true { bot += 1 }
            }
        }
        let covered = complete.subtracting(uncertain).count
        let observed = covered > 0 || total > 0
        var notes = ["Grok counts are account-wide Cursor model/Bot labels. Independent client overlap is unavailable."]
        if uncertain.contains(where: period.contains) { notes.append("Conflicting Cursor requests are excluded from activity counts.") }
        if covered < Int((period.upperBound - period.lowerBound)/HistoryLedger.day) { notes.append("Grok activity has partial day coverage.") }
        return (observed ? model : nil, observed ? bot : nil, observed ? total : nil, covered, notes)
    }
}
