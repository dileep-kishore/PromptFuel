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
        // The popup can cross the weekly reset while every collector is asleep.
        if let saved, saved.start == period.start, saved.end == period.end {
            reading = saved.reading(at: now)
        } else {
            reading = nil
        }
        self.hosts = reading?.coverage.map(\.host) ?? hosts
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
        return includesCached ? "Since Thursday reset · partial, includes cached logs" : "Since Thursday reset · partial logs"
    }

    package var nextReset: String {
        let pacific = TimeZone(identifier: "America/Los_Angeles")!
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.timeZone = pacific
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = pacific
        let hour = calendar.component(.hour, from: period.end), minute = calendar.component(.minute, from: period.end)
        let clock = "\(hour % 12 == 0 ? 12 : hour % 12):" + String(format: "%02d", minute) + (hour < 12 ? " a.m." : " p.m.")
        return period.end.formatted(style) + " · " + clock + " Pacific"
    }

    package var budgetCoverage: String {
        guard let week = reading, week.tokens != nil else { return subtitle }
        return "\(week.pricedRequests.formatted()) of \(week.requestCount.formatted()) requests priced · \(week.contributingHosts) of \(hosts.count) \(hosts.count == 1 ? "host" : "hosts")" +
            (includesCached ? " · includes cached logs" : "")
    }
}
