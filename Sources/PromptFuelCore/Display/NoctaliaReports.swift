import Foundation

extension NoctaliaDisplay {
    static func report(_ item: HistoryReport, now: Date, hosts: [HostID]) -> Report {
        let rows = item.accounts.keys.sorted().compactMap { key -> Field? in
            guard let count = item.accounts[key], count >= 0 else { return nil }
            if let account = AccountID(rawValue: key) { return Field(account.label, count.formatted()) }
            guard ["Claude", "Codex Unattributed"].contains(key) else { return nil }
            return Field(key, count.formatted())
        }
        let buckets = item.buckets.map { Bucket(date: $0.date.timeIntervalSince1970, tokens: $0.tokens, partial: $0.partial) }
        var sections = [Section(title: "Recorded tokens by account", rows: rows)]
        var activity = [Field("Grok 4.7", item.grokModelRequests.map { "\($0) recorded requests" } ?? "Count unavailable"),
                        Field("Grok Bot", item.grokBotRequests.map { "\($0) recorded requests" } ?? "Count unavailable")]
        if let share = item.grokBotActivityPercent, let total = item.grokRecordedRequests {
            activity.append(Field("Bot share", Display.percent(share), "Of \(total) recorded Grok requests"))
        }
        if let days = item.grokCoveredDays { activity.append(Field("Coverage", "\(days) of \(item.days) days covered")) }
        if item.grokModelRequests != nil && item.grokBotRequests != nil {
            activity.append(Field("Requests in both counts", item.grokOverlap?.formatted() ?? "Overlap unknown"))
        }
        if let observed = item.grokFeedObservedAt {
            activity.append(Field("Last Cursor activity update", observed.formatted(date: .abbreviated, time: .shortened)))
        }
        sections.append(Section(title: "Recorded Grok activity", rows: activity))
        let coverage = item.coverage.filter { hosts.contains($0.host) }.map { host in
            let missing = host.missing.isEmpty ? nil : "Missing or partial: " + host.missing.map(Display.utc).joined(separator: ", ")
            let safeNotes = (host.note ?? "").components(separatedBy: " · ").filter { [
                "Codex identified records only", "Native exclusions", "Archive changed during scan", "Conflicting copies excluded",
                "Unavailable this scan: claude", "Unavailable this scan: codex", "Unavailable this scan: grok",
                "Unavailable this scan: claude, codex", "Unavailable this scan: claude, grok",
                "Unavailable this scan: codex, grok", "Unavailable this scan: claude, codex, grok"
            ].contains($0) }
            let summary = ([missing].compactMap { $0 } + safeNotes).joined(separator: " · ")
            return Field(host.host.label, Display.age(host.lastSuccess, now: now), summary.isEmpty ? nil : summary)
        }
        sections.append(Section(title: "Host coverage", rows: coverage))
        var notes = [Field("Recorded requests", Display.money(item.estimatedUSD),
                           "\(item.pricedRequests) of \(item.totalRequests) priced")]
        for note in item.notes where [
            "Codex request logs omit the account that paid for each request.",
            "Conflicting request IDs are excluded from recorded totals.",
            "Different Cursor accounts were observed. Select a host to inspect its account activity.",
            "Conflicting Cursor requests are excluded from activity counts.",
            "Grok activity has partial day coverage.",
            "Grok counts are account-wide Cursor model/Bot labels. Independent client overlap is unavailable."
        ].contains(note) { notes.append(Field("Coverage", note)) }
        sections.append(Section(title: "Estimated API equivalent", rows: notes))
        return Report(days: item.days, host: item.host?.rawValue ?? "all", start: item.start.timeIntervalSince1970,
                      end: item.end.timeIntervalSince1970, tokens: item.recordedTotal, estimatedUSD: item.estimatedUSD,
                      pricedRequests: item.pricedRequests, totalRequests: item.totalRequests, buckets: buckets,
                      coverage: item.coverage.filter { hosts.contains($0.host) }.map {
                          Coverage(host: $0.host.rawValue, observedAt: $0.lastSuccess?.timeIntervalSince1970,
                                   missing: $0.missing.map(\.timeIntervalSince1970))
                      }, sections: sections)
    }

    static func provider(_ provider: BillingID, snapshot: AppSnapshot, now: Date) -> Provider {
        let item = snapshot.billing[provider]
        let configured = snapshot.billingRevisions?[provider] != nil
        let latest = item?.latestObservation(at: now)
        let stale = latest?.state == .cached || snapshot.statuses[provider.rawValue]?.isStale(at: now) == true
        let age = latest?.observedAt.map { (stale ? "Cached · " : "") + Display.age($0, now: now) }
        let status = configured ? (age ?? snapshot.statuses[provider.rawValue]?.message ?? "No reading yet") : "No key saved on this device"
        func field(_ title: String, _ metric: BillingMetric, _ amount: Double?) -> Field {
            Field(title, Display.money(amount), Display.billingDetail(snapshot, provider: provider, metric: metric, amount: amount, now: now))
        }
        var rows = [Field("Source", status), field("Prepaid balance", .wallet, item?.balanceUSD)]
        if provider == .openRouter, item?.keyBudgetUSD != nil || item?.observation(for: .keyBudget).note != nil {
            rows.append(field("Key budget left", .keyBudget, item?.keyBudgetUSD))
        }
        let period = BillingPeriod(now: now)
        var sections = [Section(title: provider.label, rows: rows)]
        for days in [7, 30] {
            let amount = item?.spend(days: days, at: now)
            var values = [field("Reported spend", .spend, amount), Field("Completed UTC dates", period.dateRange(days: days).value)]
            if amount != nil {
                let scope: String
                switch provider {
                case .anthropic: scope = "Organization · cost after discounts, before credits"
                case .openAI: scope = "Organization · reported costs"
                case .openRouter: scope = "OpenRouter account · metered spend, excluding BYOK estimates"
                }
                values.append(Field("Scope", scope))
                if let published = item?.publishedAt {
                    values.append(Field("Report published through", published.formatted(date: .abbreviated, time: .shortened)))
                }
            }
            sections.append(Section(title: "\(days) completed UTC days", rows: values))
        }
        return Provider(id: provider.rawValue, title: provider.label, url: provider.billingURL.absoluteString, configured: configured,
                        partial: item?.hasPartialSpend == true, balanceUSD: item?.balanceUSD, keyBudgetUSD: item?.keyBudgetUSD,
                        spend7USD: item?.spend(days: 7, at: now),
                        spend30USD: item?.spend(days: 30, at: now), observedAt: latest?.observedAt?.timeIntervalSince1970,
                        publishedAt: item?.publishedAt?.timeIntervalSince1970, sections: sections)
    }
}
