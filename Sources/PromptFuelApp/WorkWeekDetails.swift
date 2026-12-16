import PromptFuelCore
import SwiftUI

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
        SectionLabel(title: "Recorded since Thursday reset", detail: "Work profile")
        InfoRow(title: "Attribution", value: "T3 work profile", detail: "Session logs omit the signed-in user.")
        InfoRow(title: "Recorded tokens", value: week?.tokens?.formatted() ?? "Awaiting records",
                detail: week.flatMap { $0.tokens == nil ? nil : "\($0.requestCount.formatted()) distinct requests" })
        InfoRow(title: "Next counter reset", value: display.nextReset)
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
