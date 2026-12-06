import Foundation

enum HistorySource: String, Codable {
    case codex, claude, grok, antigravity
    static let daily: [Self] = [.codex, .claude, .grok]
}

struct UsageEvent: Codable, Equatable {
    let id: String
    let stamp: Int64
    var account: String
    let usage: [Int] // uncached input, cache read, cache writes (incl. one-hour), one-hour writes, output, reasoning subset
    var model: String?
    var tier: String?
    let grokModel: Bool?
    let grokBot: Bool?
    var aliases: [String]?
    var pricingUnavailable: Bool?

    var tokenCount: Int { usage[0] + usage[1] + usage[2] + usage[4] }

    var hasUnsupportedPricing: Bool {
        // Older Claude rows encoded fast mode with a missing tier.
        pricingUnavailable == true || (account == "claude" && tier == nil)
    }

    private static let workModelPattern = try! NSRegularExpression(
        pattern: #"\A(?:gemini-[1-9][0-9]?(?:\.[0-9]{1,2})?-(?:pro|flash(?:-lite)?)(?:-preview(?:-[0-9]{2}-[0-9]{2})?|-[0-9]{3})?|claude-(?:sonnet|opus|haiku)-[1-9][0-9]?(?:-[0-9]{1,2})?(?:-[0-9]{8})?)\z"#
    )

    static func isPublicWorkModel(_ model: String) -> Bool {
        workModelPattern.firstMatch(in: model, range: NSRange(model.startIndex..., in: model)) != nil
    }

    static func validWorkModel(_ model: String?, unavailable: Bool?) -> Bool {
        guard let model else { return true }
        guard unavailable != true, model.utf8.count <= 80 else { return false }
        if model.hasPrefix("sha256:") {
            return HistoryLedger.digest(String(model.dropFirst("sha256:".count)))
        }
        return isPublicWorkModel(model)
    }

    func hasSameMeasurement(as other: Self) -> Bool {
        account == other.account && usage == other.usage && stamp == other.stamp &&
            grokBot == other.grokBot && grokModel == other.grokModel
    }

    mutating func mergePricing(from other: Self) {
        if hasUnsupportedPricing || other.hasUnsupportedPricing ||
            (model != nil && other.model != nil && model != other.model) ||
            (tier != nil && other.tier != nil && tier != other.tier) {
            pricingUnavailable = true
            model = nil
            tier = nil
        } else {
            model = model ?? other.model
            tier = tier ?? other.tier
        }
    }

    func isValid(source: HistorySource, range: Range<Int64>) -> Bool {
        guard HistoryLedger.digest(id), range.contains(stamp), usage.count == 6,
              usage.allSatisfy({ (0...10_000_000_000).contains($0) }), usage[3] <= usage[2], usage[5] <= usage[4],
              tier.map({ ["standard","priority","included"].contains($0) }) ?? true else { return false }
        if source != .antigravity, let model {
            guard model.utf8.count <= 100,
                  model.range(of: #"^(openai/|anthropic/)?(gpt-|codex-|claude-|o[134](-|$))[a-z0-9.-]{0,80}$"#, options: .regularExpression) != nil
            else { return false }
        }
        guard source == .antigravity || aliases == nil else { return false }
        switch source {
        case .codex: return account == "unattributed" && usage[2] == 0 && grokModel == nil && grokBot == nil
        case .claude: return account == "claude" && grokModel == nil && grokBot == nil
        case .grok: return account == "grok" && usage.allSatisfy { $0 == 0 } && (grokModel == true || grokBot == true)
        case .antigravity:
            guard let aliases, aliases.first == id, WorkWeekRequests.validAliases(aliases) else { return false }
            return account == "work" && usage[3] == 0 && Self.validWorkModel(model, unavailable: pricingUnavailable) &&
                tier == nil && grokModel == nil && grokBot == nil
        }
    }
}

struct HistoryPage: Decodable {
    let version: Int
    let host: HostID
    let source: HistorySource
    let start: Int64
    let end: Int64
    let revision: String
    let offset: Int
    let next: Int?
    let split: Bool
    let finished: Bool
    let complete: [Int64]
    let rows: [UsageEvent]
    let conflicts: [String]
    let notes: [String]
    let available: Bool
    var accountScope: String?
    var providerTime: Int64?
    var conflictGroups: [[String]]?
    var outsideAliases: [String]?
    var aliasEvidence: [WorkWeekAliasEvidence]?

    var weeklyItemCount: Int { rows.count + (outsideAliases?.count ?? 0) + (aliasEvidence?.count ?? 0) }

    func validate(host expectedHost: HostID, source expectedSource: HistorySource,
                  range: Range<Int64>, cursor: Int, revision expectedRevision: String?) throws {
        let allowedNotes: Set<String> = ["excluded","conflict","absent","unidentified","incomplete","invalid","changing",
                                         "oversize","readError","unowned","legacy","projected","ambiguous","accessDenied"]
        let prior = outsideAliases ?? []
        let itemCount = weeklyItemCount
        guard version == 1, host == expectedHost, source == expectedSource, start == range.lowerBound, end == range.upperBound,
              end > start, (0...253_402_300_800_000).contains(end), start >= 0,
              HistoryLedger.digest(revision), expectedRevision.map({ $0 == revision }) ?? true, offset == cursor, (0...200_000).contains(cursor),
              Set(notes).isSubset(of: allowedNotes), notes.count <= allowedNotes.count, itemCount <= 20_000, conflicts.count <= 20_000,
              complete.count <= Int((end - start) / HistoryLedger.day),
              complete.allSatisfy({ range.contains($0) && $0 % HistoryLedger.day == 0 }), Set(complete).count == complete.count,
              conflicts.allSatisfy(HistoryLedger.digest), Set(conflicts).count == conflicts.count,
              Set(rows.map(\.id)).count == rows.count, Set(rows.map(\.id)).isDisjoint(with: conflicts),
              rows.allSatisfy({ $0.isValid(source: source, range: range) }),
              available || (complete.isEmpty && itemCount == 0 && conflicts.isEmpty),
              accountScope.map(HistoryLedger.digest) ?? true, providerTime.map({ (0...253_402_300_800_000).contains($0) }) ?? true,
              split ? (!finished && rows.isEmpty && next == nil && cursor == 0 && end-start > HistoryLedger.day) :
                  (finished ? next == nil : (itemCount > 0 && next == cursor + itemCount))
        else { throw HistoryError.invalid }
        if source == .antigravity {
            let groups = conflictGroups ?? []
            let evidence = aliasEvidence ?? []
            guard !split, complete.isEmpty, available == (providerTime != nil), cursor + itemCount <= 200_000,
                  !notes.contains("accessDenied") || (!available && finished && cursor == 0),
                  accountScope == nil || available || !Set(notes).isDisjoint(with: ["accessDenied", "absent", "unowned"]),
                  WorkAntigravityWeek.range(containing: HistoryLedger.date(start)) == range,
                  prior.allSatisfy(HistoryLedger.digest), Set(prior).count == prior.count,
                  evidence.allSatisfy({ $0.isValid(weekStart: start, observed: providerTime) }),
                  Set(evidence.compactMap { $0.aliases.first }).count == evidence.count,
                  groups.count <= 20_000, groups.allSatisfy(WorkWeekRequests.validAliases),
                  groups.reduce(0, { $0 + $1.count }) == conflicts.count, Set(groups.joined()) == Set(conflicts)
            else { throw HistoryError.invalid }
        } else {
            guard start % HistoryLedger.day == 0, end % HistoryLedger.day == 0, conflictGroups == nil, outsideAliases == nil,
                  aliasEvidence == nil, !notes.contains("accessDenied"),
                  source == .grok && available && !split ? (accountScope != nil && providerTime != nil) :
                      (accountScope == nil && providerTime == nil || source == .grok) else { throw HistoryError.invalid }
        }
    }
}

enum HistoryError: Error, LocalizedError {
    case invalid, sourceUnavailable, budget, busy
    var errorDescription: String? {
        switch self {
        case .invalid: return "History reader returned an invalid or changing snapshot."
        case .sourceUnavailable: return "History source unavailable. Last verified values were kept."
        case .budget: return "History scan reached its bounded transfer budget."
        case .busy: return "A history scan is already in progress."
        }
    }
}

struct HistorySlice: Codable {
    let source: HistorySource
    let day: Int64
    var observed: Date?
    var complete: Bool
    var rows: [UsageEvent]
    var conflicts: Set<String>
    var notes: [String]
    var accountScope: String?
    var providerTime: Int64?
}

struct HistoryConflict: Codable {
    var source: HistorySource
    var days: Set<Int64>
    var observed: Date
}

struct CursorScope: Codable {
    let id: String
    let observed: Date
    var providerTime: Int64?
}

struct HistoryScan: Codable {
    let observed: Date
    let notes: [String]
}

struct HistoryLedger: Codable {
    static let day: Int64 = 86_400_000
    static let currentVersion = 3
    var version = currentVersion
    var slices: [String: HistorySlice] = [:]
    var backfills: [String:Date]?
    var unresolved: [String:HistoryConflict]?
    var cursorScope: CursorScope?
    var scans: [String:HistoryScan]?
    var workAntigravity: WorkWeekSlice?
    var workPrior: [WorkWeekPriorGroup]?
    var workFailedWeek: Int64?
    var workProjectScope: String?
    var workAccessSuspended: Bool?
    var workTrustedSince: Int64?

    static func digest(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func end(_ now: Date) -> Int64 {
        Int64(floor(now.timeIntervalSince1970 / 86400)) * day
    }

    static func date(_ value: Int64) -> Date { Date(timeIntervalSince1970: Double(value)/1000) }

    mutating func migrate() {
        guard version < Self.currentVersion else { return }
        // Version 1 guessed who paid for a request from the current T3 instance that held its thread.
        for key in Array(slices.keys) {
            guard var slice = slices[key] else { continue }
            if version == 1 && slice.source == .codex {
                for index in slice.rows.indices where ["personal", "work"].contains(slice.rows[index].account) {
                    slice.rows[index].account = "unattributed"
                }
            }
            if !slice.conflicts.isEmpty, let observed = slice.observed {
                // Legacy slices put undated conflicts on the first day of an unknown 1–30 day scan.
                let end = min(max(Self.end(observed), slice.day + Self.day), slice.day + 30 * Self.day)
                let days = Set(stride(from: slice.day, to: end, by: Int(Self.day)))
                updateConflicts(slice.conflicts, possibleDays: days, complete: [], source: slice.source, observed: observed)
                slice.conflicts = []
                if !slice.complete { slice.observed = nil }
            }
            slices[key] = slice
        }
        scrubRows(Set(unresolved?.keys.map { $0 } ?? []))
        let grok = slices.values.filter { $0.source == .grok && $0.accountScope != nil }
        if let latest = grok.compactMap(\.observed).max() {
            let scopes = Set(grok.filter { $0.observed == latest }.compactMap(\.accountScope))
            if scopes.count == 1, let current = scopes.first { cursorScope = CursorScope(id: current, observed: latest) }
        }
        slices = slices.filter { $0.value.source != .grok || ($0.value.accountScope != nil && $0.value.accountScope == cursorScope?.id) }
        for (source, history) in Dictionary(grouping: slices.values, by: \.source) {
            let recent = history.compactMap(\.observed).max()
            if let recent {
                if scans == nil { scans = [:] }
                let notes = Set(history.filter { $0.observed == recent }.flatMap(\.notes))
                scans?[source.rawValue] = HistoryScan(observed: recent, notes: notes.sorted())
            }
        }
        backfills = nil
        version = Self.currentVersion
    }

    private mutating func scrubRows(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for (key, slice) in slices where slice.rows.contains(where: { ids.contains($0.id) }) {
            slices[key]?.rows.removeAll { ids.contains($0.id) }
            slices[key]?.complete = false
        }
    }

    private mutating func updateConflicts(_ found: Set<String>, possibleDays: Set<Int64>, complete: Set<Int64>,
                                          source: HistorySource, observed: Date) {
        var pending = unresolved ?? [:]
        for (id, var conflict) in pending where conflict.source == source && conflict.observed <= observed {
            conflict.days.subtract(complete)
            pending[id] = conflict.days.isEmpty ? nil : conflict
        }
        for id in found {
            var conflict = pending[id] ?? HistoryConflict(source: source, days: [], observed: observed)
            conflict.days.formUnion(possibleDays)
            conflict.observed = max(observed, conflict.observed)
            let end = Self.end(conflict.observed)
            conflict.days = conflict.days.filter { (end - 30 * Self.day..<end).contains($0) }
            pending[id] = conflict.days.isEmpty ? nil : conflict
        }
        unresolved = pending
    }

    @discardableResult
    mutating func commit(_ pages: [HistoryPage], observed: Date) throws -> Bool {
        guard let first = pages.first, let last = pages.last, first.offset == 0, last.finished,
              first.source != .antigravity, !first.split, first.available, first.end <= Self.end(observed) else { throw HistoryError.invalid }
        var cursor = 0
        var ids = Set<String>()
        var byDay = [Int64: [UsageEvent]]()
        var conflicts = Set<String>()
        for (i,page) in pages.enumerated() {
            try page.validate(host: first.host, source: first.source, range: first.start..<first.end,
                              cursor: cursor, revision: first.revision)
            guard !page.split, page.complete == first.complete, page.notes == first.notes,
                  page.accountScope == first.accountScope, page.providerTime == first.providerTime,
                  page.available, page.finished == (i == pages.count-1) else { throw HistoryError.invalid }
            for row in page.rows {
                guard ids.insert(row.id).inserted else { throw HistoryError.invalid }
                byDay[row.stamp / Self.day * Self.day, default: []].append(row)
            }
            conflicts.formUnion(page.conflicts)
            cursor += page.rows.count
        }
        guard ids.isDisjoint(with: conflicts) else { throw HistoryError.invalid }
        let lastScan = scans?[first.source.rawValue]
        if let lastScan, lastScan.observed > observed { return false }
        if let scope = first.accountScope {
            if let previous = cursorScope, previous.id != scope {
                guard previous.observed <= observed else { return false }
                guard previous.observed != observed else { throw HistoryError.invalid }
                slices = slices.filter { $0.value.source != .grok }
                unresolved = unresolved?.filter { $0.value.source != .grok }
                backfills?.removeValue(forKey: first.source.rawValue)
            }
            let priorTime = cursorScope?.id == scope ? cursorScope?.providerTime : nil
            cursorScope = CursorScope(id: scope, observed: observed, providerTime: [priorTime, first.providerTime].compactMap { $0 }.max())
        }
        let complete = Set(first.complete)
        let days = Set(stride(from: first.start, to: first.end, by: Int(Self.day)))
        let uncertainDays = days.subtracting(complete)
        updateConflicts(conflicts, possibleDays: uncertainDays.isEmpty ? days : uncertainDays,
                        complete: complete, source: first.source, observed: observed)
        scrubRows(conflicts)
        if scans == nil { scans = [:] }
        var notes = Set(first.notes)
        if let lastScan, lastScan.observed == observed { notes.formUnion(lastScan.notes) }
        scans?[first.source.rawValue] = HistoryScan(observed: observed, notes: notes.sorted())
        var recorded = false
        for day in days {
            let key = "\(first.source.rawValue)/\(day)"
            let rows = byDay[day] ?? []
            let previous = slices[key]
            if let previous {
                guard (previous.observed ?? .distantPast) <= observed else { continue }
                if first.source == .grok,
                   (previous.complete && !complete.contains(day) || (previous.providerTime ?? 0) > (first.providerTime ?? 0)) { continue }
            }
            if !complete.contains(day), rows.isEmpty {
                // A gap carries no new measured value. Keep the previous rows and their original timestamp.
                slices[key]?.complete = false
                continue
            }
            var next = HistorySlice(source: first.source, day: day, observed: observed, complete: complete.contains(day),
                                    rows: rows, conflicts: [], notes: first.notes,
                                    accountScope: first.accountScope, providerTime: first.providerTime)
            if let lastGood = previous, first.source != .grok {
                // An incomplete scan can add evidence and tombstones, but cannot certify that an old record vanished.
                if !next.complete {
                    var retained = Dictionary(uniqueKeysWithValues: lastGood.rows.map { ($0.id, $0) })
                    for var row in rows {
                        if let old = retained[row.id], row.hasSameMeasurement(as: old) {
                            row.mergePricing(from: old)
                        }
                        retained[row.id] = row
                    }
                    next.rows = retained.values.sorted { $0.id < $1.id }
                }
            }
            slices[key] = next
            recorded = true
        }
        return recorded
    }

    func range(source: HistorySource, now: Date) -> Range<Int64> {
        let end = Self.end(now), start = end-30*Self.day
        // Rescan the latest two completed days on regular ticks and the entire retained archive at least daily.
        let recentlyBackfilled = backfills?[source.rawValue].map {
            (0..<86400).contains(now.timeIntervalSince($0))
        } ?? false
        return (recentlyBackfilled ? end-2*Self.day : start)..<end
    }

    mutating func trim(at end: Int64) {
        let retained = (end - 30 * Self.day)..<end
        slices = slices.filter { retained.contains($0.value.day) }
        unresolved = unresolved?.compactMapValues {
            var conflict = $0
            conflict.days = conflict.days.filter(retained.contains)
            return conflict.days.isEmpty ? nil : conflict
        }
    }
}
