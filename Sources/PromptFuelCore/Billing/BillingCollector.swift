import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct BillingCollector: Sendable {
    typealias Fetch = @Sendable (URLRequest) async throws -> BillingHTTPReply
    private let fetch: Fetch
    private let credential: @Sendable (BillingID) throws -> String?
    private let clock: @Sendable () -> Date

    public init() {
        self.init(fetch: { try await BillingHTTP.fetch($0) }, credential: { try BillingCredentials.load($0) })
    }

    init(fetch: @escaping Fetch, credential: @escaping @Sendable (BillingID) throws -> String?,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.fetch = fetch
        self.credential = credential
        self.clock = clock
    }

    public typealias AccessDenied = @MainActor @Sendable (Set<BillingMetric>) -> Void

    public func read(_ provider: BillingID, now: Date, onDenied: AccessDenied = { _ in }) async throws -> BillingReading {
        try Task.checkCancellation()
        guard let key = try credential(provider) else {
            return BillingReading(provider: provider, note: "Add a billing credential in API settings.")
        }
        let window = BillingPeriod(now: now)
        do {
            if provider == .openRouter {
                return try await router(key: key, period: window, onDenied: onDenied)
            }
            return try await organizationCosts(provider, key: key, period: window)
        } catch BillingResponse.denied {
            await onDenied(Set(BillingMetric.allCases))
            throw SourceFailure.identityChanged("\(provider.label) denied access. Check the billing credential and its reporting permissions.")
        }
    }

    private enum BillingResponse: Error { case denied(Int) }

    private func get<T: Decodable>(_ type: T.Type, _ endpoint: String, key: String,
                                   query: [URLQueryItem] = [], anthropic: Bool = false) async throws -> T {
        try Task.checkCancellation()
        var components = URLComponents(string: endpoint)!
        if !query.isEmpty {
            components.queryItems = query
            // Form decoders otherwise translate literal plus signs in opaque page cursors to spaces.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("PromptFuel/1", forHTTPHeaderField: "User-Agent")
        if anthropic {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
            request.setValue("analytics-usage-cost-2026-08-24", forHTTPHeaderField: "anthropic-beta")
        } else {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        let response = try await fetch(request)
        let received = clock()
        if response.status == 429 || (500...599).contains(response.status) && response.retryAfter != nil {
            throw SourceFailure.retryAfter(BillingHTTP.retryDate(response.retryAfter, received: received)
                                           ?? received.addingTimeInterval(300))
        }
        if response.status == 401 || response.status == 403 { throw BillingResponse.denied(response.status) }
        guard response.status == 200 else {
            throw SourceFailure.unavailable("Billing service returned HTTP \(response.status).")
        }
        guard response.data.count <= BillingHTTP.byteLimit else { throw BillingHTTP.tooLarge }
        do { return try JSONDecoder().decode(type, from: response.data) }
        catch { throw Self.invalid }
    }

    private func router(key: String, period: BillingPeriod, onDenied: AccessDenied) async throws -> BillingReading {
        var reading = BillingReading(provider: .openRouter)
        reading.spendPeriodEnd = period.end
        do {
            let account = try await get(RouterEnvelope<RouterWallet>.self,
                                        "https://openrouter.ai/api/v1/credits", key: key).data
            reading.balanceUSD = try dollars(account.total_credits - account.total_usage)
            reading.record(.wallet, as: .reported, at: clock())
        } catch BillingResponse.denied(403) {
            await onDenied([.wallet, .spend])
            reading.recordDenial([.wallet, .spend])
        }

        do {
            let current = try await get(RouterEnvelope<RouterKey>.self, "https://openrouter.ai/api/v1/key", key: key).data
            if let remaining = current.remaining { reading.keyBudgetUSD = try dollars(remaining) }
            reading.record(.keyBudget, as: .reported, at: clock())
        } catch BillingResponse.denied(401) {
            throw BillingResponse.denied(401)
        } catch BillingResponse.denied(403) {
            guard reading.observedAt != nil else { throw BillingResponse.denied(403) }
            await onDenied([.keyBudget])
            reading.recordDenial([.keyBudget])
        } catch let failure as SourceFailure {
            reading.record(.keyBudget, as: .transient, note: failure.localizedDescription)
            if case .retryAfter(let retryAt) = failure {
                reading.retryAt = retryAt
                if reading.balanceUSD != nil { reading.record(.spend, as: .transient, note: failure.localizedDescription) }
            }
        }
        // A workspace-scoped Activity response cannot stand in for account-wide spend.
        if reading.balanceUSD != nil, reading.retryAt == nil {
            do {
                guard BillingPeriod(now: clock()).end == period.end else { throw Self.windowChanged }
                let activity = try await get(RouterEnvelope<[RouterActivity]>.self, "https://openrouter.ai/api/v1/activity", key: key)
                guard BillingPeriod(now: clock()).end == period.end else { throw Self.windowChanged }
                var totals = PeriodCosts(period)
                for row in activity.data {
                    guard let day = BillingPeriod.activityDay(row.date), day >= period.start, day < period.end else {
                        throw Self.invalid
                    }
                    totals.add(row.usage, day: day)
                }
                try totals.apply(to: &reading)
                reading.record(.spend, as: .reported, at: clock())
                reading.details = [period.dateRange(days: 30), Fact("Scope", "OpenRouter account · metered spend, excluding BYOK estimates")]
            } catch BillingResponse.denied(403) {
                await onDenied([.spend])
                reading.recordDenial([.spend])
            } catch let failure as SourceFailure {
                reading.record(.spend, as: .transient, note: failure.localizedDescription)
                if case .retryAfter(let date) = failure { reading.retryAt = date }
            }
        }
        var reasons = [String]()
        for metric in BillingMetric.allCases {
            if let reason = reading.observation(for: metric).note, !reasons.contains(reason) { reasons.append(reason) }
        }
        if !reasons.isEmpty { reading.note = reasons.joined(separator: " ") }
        return reading
    }

    private func organizationCosts(_ provider: BillingID, key: String, period: BillingPeriod) async throws -> BillingReading {
        let anthropic = provider == .anthropic
        var query: [URLQueryItem]
        if anthropic {
            query = [.init(name: "starting_at", value: BillingPeriod.iso(period.start)),
                     .init(name: "ending_at", value: BillingPeriod.iso(period.end)),
                     .init(name: "time_bucket_width", value: "1d"),
                     .init(name: "order_by", value: "time")]
        } else {
            query = [.init(name: "start_time", value: String(Int(period.start.timeIntervalSince1970))),
                     .init(name: "end_time", value: String(Int(period.end.timeIntervalSince1970))),
                     .init(name: "bucket_width", value: "1d")]
        }
        query.append(.init(name: "limit", value: "30"))
        var cursor: String?
        var seenCursors: Set<String> = []
        var seenDays: Set<Date> = []
        var totals = PeriodCosts(period)
        var watermark: Date?
        for _ in 0..<8 {
            let parameters = query + (cursor.map { [.init(name: "page", value: $0)] } ?? [])
            let hasMore: Bool
            if anthropic {
                let page = try await get(AnthropicPage.self, "https://api.anthropic.com/v1/organizations/analytics/cost",
                                         key: key, query: parameters, anthropic: true)
                hasMore = page.has_more
                cursor = page.next_page
                guard let raw = page.data_refreshed_at else {
                    if page.data.isEmpty && !page.has_more {
                        throw SourceFailure.unavailable("Anthropic has not published costs for this period yet.")
                    }
                    throw Self.invalid
                }
                guard let date = BillingPeriod.instant(raw) else { throw Self.invalid }
                watermark = min(watermark ?? date, date)
                for bucket in page.data {
                    guard let day = BillingPeriod.instant(bucket.starting_at), let end = BillingPeriod.instant(bucket.ending_at),
                          period.contains(day: day, ending: end), seenDays.insert(day).inserted,
                          bucket.cost.currency.uppercased() == "USD",
                          let cents = BillingPeriod.decimal(bucket.cost.amount) else { throw Self.invalid }
                    totals.add(cents / 100, day: day)
                }
            } else {
                let page = try await get(OpenAIPage.self, "https://api.openai.com/v1/organization/costs",
                                         key: key, query: parameters)
                hasMore = page.has_more
                cursor = page.next_page
                for bucket in page.data {
                    let day = Date(timeIntervalSince1970: Double(bucket.start_time))
                    let end = Date(timeIntervalSince1970: Double(bucket.end_time))
                    guard period.contains(day: day, ending: end), seenDays.insert(day).inserted else { throw Self.invalid }
                    for result in bucket.results {
                        guard result.amount.currency.uppercased() == "USD" else { throw Self.invalid }
                        totals.add(result.amount.value, day: day)
                    }
                }
            }
            if !hasMore {
                var reading = BillingReading(provider: provider,
                    note: "Reported organization costs. Open billing for the prepaid balance.",
                    details: [period.dateRange(days: 30), Fact("Scope", anthropic ? "Organization · cost after discounts, before credits" : "Organization · reported costs")])
                try totals.apply(to: &reading)
                reading.spendPeriodEnd = period.end
                reading.publishedAt = watermark
                reading.record(.spend, as: .reported, at: clock())
                return reading
            }
            guard let next = cursor, !next.isEmpty, next.utf8.count <= 2048, seenCursors.insert(next).inserted else {
                throw Self.invalid
            }
        }
        throw SourceFailure.unavailable("Billing report exceeded its pagination limit.")
    }

    static var invalid: SourceFailure { .unavailable("Billing service returned an incomplete or invalid report.") }
    private static var windowChanged: SourceFailure { .unavailable("Activity window changed during the refresh.") }
}

private func dollars(_ amount: Decimal) throws -> Double {
    let result = NSDecimalNumber(decimal: amount).doubleValue
    guard result.isFinite else { throw BillingCollector.invalid }
    return result
}

private struct PeriodCosts {
    let period: BillingPeriod
    var short: Decimal = 0
    var long: Decimal = 0
    init(_ period: BillingPeriod) { self.period = period }
    mutating func add(_ value: Decimal, day: Date) {
        long += value
        if day >= period.recent { short += value }
    }
    func apply(to reading: inout BillingReading) throws {
        reading.spend7USD = try dollars(short)
        reading.spend30USD = try dollars(long)
    }
}

private struct RouterEnvelope<T: Decodable>: Decodable { let data: T }
private struct RouterWallet: Decodable { let total_credits: Decimal; let total_usage: Decimal }
private struct RouterKey: Decodable {
    let remaining: Decimal?
    enum CodingKeys: String, CodingKey { case limit_remaining }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.contains(.limit_remaining) else { throw BillingCollector.invalid }
        remaining = try container.decodeIfPresent(Decimal.self, forKey: .limit_remaining)
    }
}
private struct RouterActivity: Decodable { let date: String; let usage: Decimal }
private struct OpenAIPage: Decodable {
    let has_more: Bool; let next_page: String?; let data: [Bucket]
    struct Bucket: Decodable { let start_time: Int; let end_time: Int; let results: [Result] }
    struct Result: Decodable { let amount: Amount }
    struct Amount: Decodable { let currency: String; let value: Decimal }
}
private struct AnthropicPage: Decodable {
    let has_more: Bool; let next_page: String?; let data_refreshed_at: String?; let data: [Bucket]
    struct Bucket: Decodable { let starting_at: String; let ending_at: String; let cost: Cost }
    struct Cost: Decodable { let currency: String; let amount: String }
}

struct BillingPeriod {
    let end: Date
    var start: Date { end.addingTimeInterval(-30 * 86400) }
    var recent: Date { end.addingTimeInterval(-7 * 86400) }
    init(now: Date) { end = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 86400) * 86400) }

    func dateRange(days: Int) -> Fact {
        let first = end.addingTimeInterval(-Double(days) * 86400)
        return Fact("Completed UTC dates", String(Self.iso(first).prefix(10)) + " through " + String(Self.iso(end.addingTimeInterval(-1)).prefix(10)))
    }

    func contains(day: Date, ending: Date) -> Bool {
        day >= start && ending <= end && day == BillingPeriod(now: day).end && ending.timeIntervalSince(day) == 86400
    }

    static func iso(_ date: Date) -> String { date.ISO8601Format() }

    static func instant(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }

    static func activityDay(_ raw: String) -> Date? {
        guard raw.utf8.count == 10 || (raw.utf8.count == 19 && raw.hasSuffix(" 00:00:00")) else { return nil }
        let prefix = String(raw.prefix(10))
        guard let day = instant(prefix + "T00:00:00Z"), iso(day).hasPrefix(prefix) else { return nil }
        return day
    }

    static func decimal(_ raw: String) -> Decimal? {
        guard raw.utf8.count <= 48, raw.range(of: #"\A-?[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil else { return nil }
        return Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX"))
    }
}
