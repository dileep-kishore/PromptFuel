import Foundation

extension NoctaliaDisplay {
    static func creditDisplay(_ id: AccountID, snapshot: AppSnapshot, now: Date, claudeCredits: ResetCreditReading?) -> ResetCreditDisplay? {
        guard let key = id.resetCreditSourceKey else { return nil }
        var reading = id == .claudeWork ? claudeCredits : snapshot.codexResetCredits?[id]
        if let candidate = reading, candidate.identity != snapshot.accounts[id]?.identity || candidate.observedAt > now {
            reading = nil
        }
        let status = snapshot.statuses[key]
        if status?.isStale(at: now) == true { reading?.cached = true }
        return ResetCreditDisplay(account: id, snapshot: snapshot, reading: reading, now: now)
    }

    static func accountDetail(_ account: AccountID, quota: AccountPresentation, message: String?, credit: ResetCreditDisplay?,
                              grok: GrokBotPresentation, work: WorkWeekDisplay, now: Date,
                              connected: Set<AccountID>, canConnect: Set<AccountID>) -> Detail {
        let windows = (quota.reading?.windows ?? []).map { item in
            let pace = item.pace(at: now, stale: quota.stale)
            return Window(label: item.label, remaining: item.remaining, value: Display.percent(item.remaining), start: item.start?.timeIntervalSince1970,
                          reset: item.reset?.timeIntervalSince1970, expired: item.reset.map { $0 <= now } ?? false,
                          pace: pace?.label, delta: pace?.delta, generalWeekly: item.isGeneralWeekly)
        }
        var sections = [Section]()
        if account == .antigravityWork { sections += weekSections(work, now: now) }
        if let credit {
            var rows = [Field("Available", credit.value, credit.summary)]
            if let reading = credit.reading { rows.append(Field("Source", DisplayText.source(reading.source))) }
            if case let .items(items, _) = credit.inventory {
                for scope in [ResetCreditScope.unspecified, .session, .weekly, .full, .fable] {
                    let group = items.filter { $0.scope == scope }
                    if !group.isEmpty {
                        let expiry = group.compactMap(\.expiresAt).min().map(ResetCreditDisplay.localDate)
                        rows.append(Field(scope.label, group.count.formatted(), expiry.map { "Next expiry " + $0 }))
                    }
                }
            }
            sections.append(Section(title: ResetCreditDisplay.title, rows: rows))
        }
        if account == .grok {
            sections.append(Section(title: "Grok Bot", rows: [Field("Dashboard allowance", grok.detailValue, grok.detail)]))
        }
        var sourceRows = [Field(quota.reading?.source ?? "Selected profile", Display.age(quota.reading?.observedAt, now: now))]
        sourceRows += (quota.reading?.details ?? []).map { Field($0.label, $0.value) }
        if let note = quota.reading?.note, note != quota.detail { sourceRows.append(Field("Account", note)) }
        if let message, message != quota.detail && message != quota.reading?.note {
            sourceRows.append(Field("Latest refresh", message))
        }
        sections.append(Section(title: "Source", rows: sourceRows))
        let page = account.usagePage
        return Detail(id: account.rawValue, title: account == .grok ? "Cursor · Overall" : account.label,
                      value: quota.value, state: quota.reading?.state.rawValue ?? "unavailable",
                      source: quota.reading?.source ?? "Selected profile", status: quota.detail,
                      observedAt: quota.reading?.observedAt?.timeIntervalSince1970, selected: quota.window?.label,
                      windows: windows, sections: sections, link: Link(title: page.title, url: page.url.absoluteString),
                      connected: connected.contains(account) ? true : (canConnect.contains(account) ? false : nil),
                      credits: credit.map(creditMetrics),
                      workWeek: account == .antigravityWork ? Week(
                        start: work.period.start.timeIntervalSince1970, end: work.period.end.timeIntervalSince1970,
                        budgetUSD: work.budgetUSD, estimatedSpendUSD: work.reading?.estimatedSpendUSD, tokens: work.reading?.tokens,
                        pricedRequests: work.reading?.pricedRequests, totalRequests: work.reading?.requestCount,
                        disputedRequests: work.reading?.conflictedRequests,
                        observedAt: work.lastContributingObservation?.timeIntervalSince1970) : nil)
    }

    private static func creditMetrics(_ credit: ResetCreditDisplay) -> Credits {
        let state: String, count: Int?, partial: Bool
        switch credit.inventory {
        case let .aggregate(value, _): (state, count, partial) = ("reported", value, false)
        case let .items(items, incomplete): (state, count, partial) = ("reported", items.count, incomplete)
        case .awaitingUpdate: (state, count, partial) = ("awaitingUpdate", nil, false)
        case .notReported: (state, count, partial) = ("notReported", nil, false)
        case nil: (state, count, partial) = ("unavailable", nil, false)
        }
        return Credits(state: state, count: count, partial: partial, observedAt: credit.reading?.observedAt.timeIntervalSince1970,
                       nextExpiry: credit.inventory?.nextExpiry(after: credit.now)?.timeIntervalSince1970,
                       cached: credit.reading?.cached ?? false)
    }

    static func weekSections(_ work: WorkWeekDisplay, now: Date) -> [Section] {
        let week = work.reading
        var budget = [Field("Weekly budget", work.budgetUSD.map(Display.money) ?? "Not configured"),
                      Field("Estimated spend", Display.money(week?.estimatedSpendUSD), work.budgetCoverage)]
        if let remaining = week?.estimatedRemainingUSD(budgetUSD: work.budgetUSD) {
            budget.append(Field("Estimated remaining", Display.money(remaining)))
        }
        if let date = week?.pricingDate { budget.append(Field("Vertex list prices", Display.utc(date))) }
        var recorded = [Field("Attribution", "T3 work profile", "Session logs omit the signed-in user."),
                        Field("Recorded tokens", week?.tokens?.formatted() ?? "Awaiting records",
                              week.map { "\($0.requestCount) distinct requests" }), Field("Next counter reset", work.nextFriday)]
        if let count = week?.conflictedRequests, count > 0 { recorded.append(Field("Excluded disputed requests", count.formatted())) }
        let coverage = work.hosts.map { host in
            let item = week?.coverage.first { $0.host == host }
            let cached = item.map(work.isCached) == true && item?.observedAt != nil
            return Field(host.label, (cached ? "Cached · " : "") + Display.age(item?.observedAt, now: now),
                         item.map { "\($0.requestCount) recorded requests" })
        }
        return [Section(title: "Weekly work budget", rows: budget), Section(title: "Recorded since Friday", rows: recorded),
                Section(title: "Log coverage", rows: coverage)]
    }
}
