import PromptFuelCore
import SwiftUI

struct WorkWeekDisplay {
    let period: DateInterval
    let reading: WorkAntigravityWeek?
    let budgetUSD: Double?
    let hosts: [HostID]
    private let staleHosts: Set<HostID>

    init(saved: WorkAntigravityWeek?, now: Date, statuses: [String: SourceStatus] = [:], budgetUSD: Double? = nil,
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

    var value: String {
        guard let tokens = reading?.tokens else { return "Awaiting records" }
        return tokens.formatted(.number.notation(.compactName).precision(.significantDigits(1...4))) + " tokens"
    }

    var includesCached: Bool {
        reading?.coverage.contains { $0.contributedToTotal && isCached($0) } == true
    }

    func isCached(_ host: WorkAntigravityHostCoverage) -> Bool {
        !host.available || host.includesRetained == true || staleHosts.contains(host.host)
    }

    var budgetRemainingPercent: Double? {
        guard let budgetUSD, let remaining = reading?.estimatedRemainingUSD(budgetUSD: budgetUSD) else { return nil }
        return 100 * (remaining / budgetUSD)
    }

    var lastContributingObservation: Date? {
        reading?.coverage.filter(\.contributedToTotal).compactMap(\.observedAt).max()
    }

    func budgetPaceMark(at now: Date) -> Double? {
        guard let remaining = budgetRemainingPercent, !includesCached else { return nil }
        let window = QuotaWindow(label: "Weekly", remaining: remaining, start: period.start, reset: period.end)
        switch window.pace(at: now)?.band {
        case .above, .exhausted: return period.end.timeIntervalSince(now) / period.duration
        default: return nil
        }
    }

    func budgetStatus(at now: Date) -> String {
        guard budgetUSD != nil else { return "No budget set" }
        guard let reading, let remaining = budgetRemainingPercent else { return "No estimate" }
        if includesCached { return "Cached estimate" }
        if remaining == 0 { return "Estimated budget spent" }
        if budgetPaceMark(at: now) != nil { return "Above pace · estimated" }
        let partial = reading.pricedRequests < reading.requestCount || reading.contributingHosts < hosts.count
        return partial ? "Partial estimate" : "Estimated"
    }

    var subtitle: String {
        guard let reading else { return "No reading for this week" }
        guard reading.tokens != nil else { return "No verified requests yet" }
        return includesCached ? "Since Friday · partial, includes cached logs" : "Since Friday · partial logs"
    }

    var spoken: String {
        guard let tokens = reading?.tokens else { return value + ". " + subtitle }
        return tokens.formatted() + " recorded tokens, since Friday midnight Pacific, partial work-profile logs" +
            (includesCached ? ", includes cached records" : "")
    }

    var nextFriday: String {
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return period.end.formatted(style) + " · 12:00 a.m. Pacific"
    }

    var budgetCoverage: String {
        guard let week = reading, week.tokens != nil else { return subtitle }
        return "\(week.pricedRequests.formatted()) of \(week.requestCount.formatted()) requests priced · \(week.contributingHosts) of \(hosts.count) \(hosts.count == 1 ? "host" : "hosts")" +
            (includesCached ? " · includes cached logs" : "")
    }
}

struct WorkWeekDetails: View {
    let display: WorkWeekDisplay
    let now: Date

    var body: some View {
        let week = display.reading
        SectionLabel(title: "Weekly work budget", detail: "Estimated from logs")
        InfoRow(title: "Weekly budget", value: display.budgetUSD.map(Display.money) ?? "Not configured")
        InfoRow(title: "Estimated spend", value: Display.money(week?.estimatedSpendUSD),
                detail: display.budgetCoverage)
        if let remaining = week?.estimatedRemainingUSD(budgetUSD: display.budgetUSD) {
            InfoRow(title: "Estimated remaining", value: Display.money(remaining))
        }
        if let date = week?.pricingDate {
            InfoRow(title: "Vertex list prices", value: date.formatted(date: .abbreviated, time: .omitted))
        }
        Text("Missing usage and differences from list prices can change this estimate.")
            .font(.caption).foregroundStyle(.secondary)
        SectionLabel(title: "Recorded since Friday", detail: "Work profile")
        InfoRow(title: "Attribution", value: "T3 work profile", detail: "Session logs omit the signed-in user.")
        InfoRow(title: "Recorded tokens", value: week?.tokens?.formatted() ?? "Awaiting records",
                detail: week.flatMap { $0.tokens == nil ? nil : "\($0.requestCount.formatted()) distinct requests" })
        InfoRow(title: "Next counter reset", value: display.nextFriday)
        SectionLabel(title: "Log coverage", detail: week?.tokens == nil ? "" : "Partial")
        ForEach(display.hosts, id: \.self) { host in
            let source = week?.coverage.first { $0.host == host }
            let age = source?.observedAt.map { Display.age($0, now: now) }
            let detail = source.flatMap { row in
                row.note ?? (row.observedAt == nil ? nil : "\(row.requestCount.formatted()) recorded requests")
            }
            let cached = source.map(display.isCached) ?? false
            InfoRow(title: host.label, value: age.map { (cached ? "Cached · " : "") + $0 } ?? "No reading",
                    detail: detail)
        }
        if let conflicts = week?.conflictedRequests, conflicts > 0 {
            Text("Excluded \(conflicts.formatted()) disputed requests.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
