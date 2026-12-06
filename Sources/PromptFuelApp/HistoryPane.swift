import PromptFuelCore
import SwiftUI

extension HistoryReport {
    var recordedTotal: Int? {
        guard buckets.contains(where: { $0.tokens != nil }) else { return nil }
        var sum = 0
        for day in buckets.compactMap(\.tokens) {
            let added = sum.addingReportingOverflow(day)
            guard !added.overflow, day >= 0 else { return nil }
            sum = added.partialValue
        }
        return sum
    }
}

struct GrokActivity: View {
    let report: HistoryReport?
    static func coverage(_ report: HistoryReport?) -> String? {
        guard let report else { return nil }
        guard let covered = report.grokCoveredDays else { return "Coverage unknown" }
        let dates = "\(covered) of \(report.days) days covered"
        return covered < report.days ? "Partial · " + dates : dates
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Recorded Grok activity").fontWeight(.semibold)
            if report?.grokModelRequests == nil && report?.grokBotRequests == nil {
                Text("Local Cursor history has no verified request counts for these dates.")
            } else {
                Text("Grok 4.7 · " + (report?.grokModelRequests.map { "\($0.formatted()) recorded requests" } ?? "Count unavailable"))
                Text("Grok Bot · " + (report?.grokBotRequests.map { "\($0.formatted()) recorded requests" } ?? "Count unavailable"))
                if let share = report?.grokBotActivityPercent, let total = report?.grokRecordedRequests {
                    Text("Bot share · " + Display.percent(share) + " of \(total.formatted()) recorded Grok requests")
                }
            }
            if let coverage = Self.coverage(report) { Text(coverage) }
            if let observed = report?.grokFeedObservedAt {
                Text("Last Cursor activity update · " + observed.formatted(date: .abbreviated, time: .shortened))
            }
            if let overlap = report?.grokOverlap {
                Text("\(overlap) included in both counts.")
            } else if report?.grokModelRequests != nil && report?.grokBotRequests != nil {
                Text("Overlap unknown")
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

@MainActor
struct HistoryPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var navigation: PopupNavigation

    var body: some View {
        Group {
            HStack {
                Text("Usage history").font(.headline)
                Spacer()
                Picker("History period", selection: $navigation.days) {
                    Text("7 days").tag(7); Text("30 days").tag(30)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 132)
            }
            Picker("Local activity", selection: $navigation.host) {
                Text("All hosts").tag(nil as HostID?)
                ForEach(model.historyHosts, id: \.self) { Text($0.label).tag($0 as HostID?) }
            }
            if let report = model.snapshot.historyReport(host: navigation.host, days: navigation.days, at: model.now) {
                reportBody(report)
            } else {
                Text("Awaiting history for this period. Each host keeps its last successful reading.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            SectionLabel(title: "Account-wide API charges", detail: "\(navigation.days) days")
            ForEach(BillingID.allCases, id: \.self) { provider in
                let amount = model.snapshot.billing[provider]?.spend(days: navigation.days, at: model.now)
                BillingSummaryRow(title: provider.label, provider: provider, amount: amount,
                                  detail: Display.billingDetail(model.snapshot, provider: provider, metric: .spend, amount: amount, now: model.now))
            }
        }
    }

    private func reportBody(_ report: HistoryReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Display.utc(report.start) + " – " + Display.utc(report.end.addingTimeInterval(-1)) + " · completed UTC days")
                .font(.caption).foregroundStyle(.secondary)
            SectionLabel(title: "Recorded tokens", detail: report.host?.label ?? "All hosts")
            Text(report.recordedTotal?.formatted() ?? "Unavailable")
                .font(.title2.weight(.semibold)).monospacedDigit()
            if !report.buckets.isEmpty {
                HistoryChart(days: report.buckets)
                Text("Striped bars mark partial days. Dots mark missing readings.")
                    .font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("Daily values") {
                    ForEach(Array(report.buckets.enumerated()), id: \.offset) { _, day in
                        InfoRow(title: Display.utc(day.date), value: day.tokens?.formatted() ?? "No reading",
                                detail: day.partial && day.tokens != nil ? "Partial" : nil)
                    }
                }.font(.caption)
            }
            ForEach(report.accounts.keys.sorted(), id: \.self) { name in
                if let value = report.accounts[name] {
                    InfoRow(title: AccountID(rawValue: name)?.label ?? name, value: value.formatted())
                }
            }
            GrokActivity(report: report)
            SectionLabel(title: "Estimated API equivalent")
            InfoRow(title: "Recorded requests", value: Display.money(report.estimatedUSD),
                    detail: "\(report.pricedRequests.formatted()) of \(report.totalRequests.formatted()) priced")
            SectionLabel(title: "Host coverage", detail: "Last successful read")
            ForEach(report.coverage, id: \.host) { source in
                VStack(alignment: .leading, spacing: 2) {
                    InfoRow(title: source.host.label, value: Display.age(source.lastSuccess, now: model.now))
                    if !source.missing.isEmpty {
                        Text("Missing or partial: " + source.missing.map(Display.utc).joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let note = source.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
            }
            ForEach(Array(report.notes.enumerated()), id: \.offset) { _, note in
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct HistoryChart: View {
    let days: [HistoryDay]
    var body: some View {
        Canvas { context, size in
            let maxValue = Double(max(days.compactMap(\.tokens).max() ?? 0, 1))
            let step = size.width / CGFloat(max(days.count, 1))
            for (index, day) in days.enumerated() {
                let x = CGFloat(index) * step
                let width = max(1, step - 2)
                guard let value = day.tokens else {
                    let y = size.height - 2
                    var gap = Path()
                    gap.move(to: CGPoint(x: x, y: y)); gap.addLine(to: CGPoint(x: x + width, y: y))
                    context.stroke(gap, with: .color(.secondary), style: StrokeStyle(lineWidth: 2, dash: [1, 2]))
                    continue
                }
                let height = max(1, CGFloat(Double(value) / maxValue) * size.height)
                let rect = CGRect(x: x, y: size.height - height, width: width, height: height)
                let bar = Path(roundedRect: rect, cornerRadius: 1)
                context.fill(bar, with: .color(.teal.opacity(day.partial ? 0.32 : 0.85)))
                if day.partial {
                    context.drawLayer { stripe in
                        stripe.clip(to: bar)
                        var hatch = Path()
                        var offset: CGFloat = -size.height
                        while offset < width {
                            hatch.move(to: CGPoint(x: x + offset, y: size.height))
                            hatch.addLine(to: CGPoint(x: x + offset + height, y: size.height - height))
                            offset += 5
                        }
                        stripe.stroke(hatch, with: .color(.teal), lineWidth: 1)
                    }
                }
            }
        }
        .frame(height: 43)
        .accessibilityLabel("Daily token usage. Expand Daily values for readings and coverage.")
    }
}
