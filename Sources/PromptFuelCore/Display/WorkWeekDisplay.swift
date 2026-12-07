import Foundation

package struct WorkWeekDisplay {
    package let period: DateInterval
    package let reading: WorkAntigravityWeek?
    package let budgetUSD: Double?
    package let hosts: [HostID]
    private let staleHosts: Set<HostID>

    package init(saved: WorkAntigravityWeek?, now: Date, statuses: [String: SourceStatus] = [:], budgetUSD: Double? = nil,
         hosts: [HostID] = [.local]) {
        let period = WorkAntigravityWeek.window(containing: now)
        self.period = period
        self.budgetUSD = budgetUSD.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        staleHosts = Set(HostID.allCases.filter { statuses[$0.rawValue]?.isStale(at: now) == true })
        // The popup can cross Friday midnight while every collector is asleep.
        if let saved, saved.start == period.start, saved.end == period.end {
            reading = saved.reading(at: now)
        } else {
            reading = nil
        }
        self.hosts = reading?.coverage.map(\.host) ?? hosts
    }

    package var value: String {
        guard let tokens = reading?.tokens else { return "Awaiting records" }
        return tokens.formatted(.number.notation(.compactName).precision(.significantDigits(1...4))) + " tokens"
    }

    package var includesCached: Bool {
        reading?.coverage.contains { $0.contributedToTotal && isCached($0) } == true
    }

    package func isCached(_ host: WorkAntigravityHostCoverage) -> Bool {
        !host.available || host.includesRetained == true || staleHosts.contains(host.host)
    }

    package var budgetRemainingPercent: Double? {
        guard let budgetUSD, let remaining = reading?.estimatedRemainingUSD(budgetUSD: budgetUSD) else { return nil }
        return 100 * (remaining / budgetUSD)
    }

    package var lastContributingObservation: Date? {
        reading?.coverage.filter(\.contributedToTotal).compactMap(\.observedAt).max()
    }

    package func budgetPaceMark(at now: Date) -> Double? {
        guard let remaining = budgetRemainingPercent, !includesCached else { return nil }
        let window = QuotaWindow(label: "Weekly", remaining: remaining, start: period.start, reset: period.end)
        switch window.pace(at: now)?.band {
        case .above, .exhausted: return period.end.timeIntervalSince(now) / period.duration
        default: return nil
        }
    }

    package func budgetStatus(at now: Date) -> String {
        guard budgetUSD != nil else { return "No budget set" }
        guard let reading, let remaining = budgetRemainingPercent else { return "No estimate" }
        if includesCached { return "Cached estimate" }
        if remaining == 0 { return "Estimated budget spent" }
        if budgetPaceMark(at: now) != nil { return "Above pace · estimated" }
        let partial = reading.pricedRequests < reading.requestCount || reading.contributingHosts < hosts.count
        return partial ? "Partial estimate" : "Estimated"
    }

    package var subtitle: String {
        guard let reading else { return "No reading for this week" }
        guard reading.tokens != nil else { return "No verified requests yet" }
        return includesCached ? "Since Friday · partial, includes cached logs" : "Since Friday · partial logs"
    }

    package var spoken: String {
        guard let tokens = reading?.tokens else { return value + ". " + subtitle }
        return tokens.formatted() + " recorded tokens, since Friday midnight Pacific, partial work-profile logs" +
            (includesCached ? ", includes cached records" : "")
    }

    package var nextFriday: String {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return period.end.formatted(style) + " · 12:00 a.m. Pacific"
    }

    package var budgetCoverage: String {
        guard let week = reading, week.tokens != nil else { return subtitle }
        return "\(week.pricedRequests.formatted()) of \(week.requestCount.formatted()) requests priced · \(week.contributingHosts) of \(hosts.count) \(hosts.count == 1 ? "host" : "hosts")" +
            (includesCached ? " · includes cached logs" : "")
    }
}
