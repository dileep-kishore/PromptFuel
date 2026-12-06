import Foundation

public extension AppSnapshot {
    mutating func revokeBilling(_ metrics: Set<BillingMetric>, for provider: BillingID, revision: String) -> Bool {
        guard billingRevisions?[provider] == revision, var reading = billing[provider] else { return false }
        if metrics == Set(BillingMetric.allCases) {
            billing.removeValue(forKey: provider)
            return true
        }
        for metric in metrics {
            switch metric {
            case .wallet: reading.balanceUSD = nil
            case .keyBudget: reading.keyBudgetUSD = nil
            case .spend:
                reading.spend7USD = nil
                reading.spend30USD = nil
                reading.publishedAt = nil
                reading.spendPeriodEnd = nil
                reading.details = []
            }
        }
        reading.recordDenial(metrics)
        reading.observedAt = BillingMetric.allCases.compactMap { reading.observation(for: $0).observedAt }.max()
        guard billing[provider] != reading else { return false }
        billing[provider] = reading
        return true
    }
}

extension BillingReading {
    public func observation(for metric: BillingMetric, at now: Date? = nil) -> BillingObservation {
        if metric == .spend, let now {
            let period = BillingPeriod(now: now)
            if provenPeriodEnd != period.end || provider == .anthropic && (publishedAt ?? .distantPast) <= period.start {
                let prior = observations?[metric]
                return BillingObservation(state: .unavailable, observedAt: nil, note: prior?.state == .unavailable ? prior?.note : nil)
            }
        }
        if let observation = observations?[metric] { return observation }
        let hasValue: Bool
        switch metric {
        case .wallet: hasValue = balanceUSD != nil
        case .keyBudget: hasValue = keyBudgetUSD != nil
        case .spend: hasValue = spend7USD != nil || spend30USD != nil
        }
        return BillingObservation(state: hasValue ? .reported : .unavailable, observedAt: hasValue ? observedAt : nil)
    }

    public func latestObservation(at now: Date) -> BillingObservation? {
        BillingMetric.allCases.map { observation(for: $0, at: now) }
            .filter { $0.observedAt != nil }
            .max {
                if $0.observedAt == $1.observedAt { return $0.state == .cached && $1.state == .reported }
                return ($0.observedAt ?? .distantPast) < ($1.observedAt ?? .distantPast)
            }
    }

    mutating func record(_ metric: BillingMetric, as state: BillingObservation.State, at time: Date? = nil, note: String? = nil) {
        if observations == nil { observations = [:] }
        observations?[metric] = BillingObservation(state: state, observedAt: time, note: note)
        if state == .reported, let time { observedAt = time }
    }

    mutating func recordDenial(_ metrics: Set<BillingMetric>) {
        let accountAccess = "Account totals require an account-scoped Management key with billing access."
        for metric in metrics {
            let reason: String
            if provider == .openRouter {
                switch metric {
                case .wallet: reason = accountAccess
                case .spend: reason = metrics.contains(.wallet) ? accountAccess : "This key cannot read account Activity."
                case .keyBudget: reason = "This key cannot read its spending cap."
                }
            } else {
                reason = "\(provider.label) denied access. Check the organization billing credential."
            }
            record(metric, as: .unavailable, note: reason)
        }
    }

    /// Only the caller knows whether the previous reading belongs to the same saved credential revision.
    public func mergingLastGood(_ previous: BillingReading?, at now: Date) -> Self {
        guard let previous, provider == previous.provider else { return self }
        var result = self
        for metric in [BillingMetric.wallet, .keyBudget, .spend] where observation(for: metric).state == .transient {
            let earlier = previous.observation(for: metric)
            if earlier.state == .unavailable, let reason = earlier.note {
                result.record(metric, as: .unavailable, note: reason)
                continue
            }
            guard [.reported, .cached].contains(earlier.state), let time = earlier.observedAt else { continue }
            switch metric {
            case .wallet:
                guard let balance = previous.balanceUSD else { continue }
                result.balanceUSD = balance
            case .keyBudget:
                guard let budget = previous.keyBudgetUSD else { continue }
                result.keyBudgetUSD = budget
            case .spend:
                guard let end = spendPeriodEnd, end == previous.provenPeriodEnd, end == Self.utcMidnight(now),
                      previous.spend7USD != nil && previous.spend30USD != nil else { continue }
                result.spend7USD = previous.spend7USD
                result.spend30USD = previous.spend30USD
                result.publishedAt = previous.publishedAt
                result.details = previous.details
            }
            result.record(metric, as: .cached, at: time, note: observation(for: metric).note)
        }
        return result
    }

    public var hasPartialSpend: Bool {
        guard provider == .anthropic, let publishedAt, let end = provenPeriodEnd else { return false }
        return publishedAt < end
    }

    public func spend(days: Int, at now: Date) -> Double? {
        guard days == 7 || days == 30, let end = provenPeriodEnd, end == Self.utcMidnight(now) else { return nil }
        if provider == .anthropic {
            guard let publishedAt, publishedAt > end.addingTimeInterval(-Double(days) * 86400) else { return nil }
        }
        return days == 7 ? spend7USD : spend30USD
    }

    public func spendDetails(days: Int, at now: Date) -> [Fact] {
        guard spend(days: days, at: now) != nil else { return [] }
        let dates = BillingPeriod(now: now).dateRange(days: days)
        return details.map { $0.label == dates.label ? dates : $0 }
    }

    private var provenPeriodEnd: Date? {
        if let spendPeriodEnd { return spendPeriodEnd }
        // Older snapshots stored their inclusive range as a display fact.
        guard let range = details.first(where: { $0.label == "Completed UTC dates" })?.value else { return nil }
        let bounds = range.components(separatedBy: " through ")
        guard bounds.count == 2, let first = BillingPeriod.activityDay(bounds[0]),
              let last = BillingPeriod.activityDay(bounds[1]), last.timeIntervalSince(first) == 29 * 86400 else { return nil }
        return last.addingTimeInterval(86400)
    }

    private static func utcMidnight(_ now: Date) -> Date { BillingPeriod(now: now).end }
}
