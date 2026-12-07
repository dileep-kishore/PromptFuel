import Foundation

public enum AccountID: String, Codable, CaseIterable, Sendable {
    case claudeWork, codexPersonal, codexWork, antigravityWork, antigravityPersonal, grok

    public var label: String {
        switch self {
        case .claudeWork: return "Claude Work"
        case .codexPersonal: return "Codex Personal"
        case .codexWork: return "Codex Work"
        case .antigravityWork: return "Antigravity Work"
        case .antigravityPersonal: return "Antigravity Personal"
        case .grok: return "Grok Build / Bot"
        }
    }
}

public enum BillingID: String, Codable, CaseIterable, Sendable {
    case openRouter, anthropic, openAI
    public var label: String {
        switch self { case .openRouter: return "OpenRouter"; case .anthropic: return "Anthropic"; case .openAI: return "OpenAI" }
    }
    public var billingURL: URL {
        switch self {
        case .openRouter: return URL(string: "https://openrouter.ai/settings/credits")!
        case .anthropic: return URL(string: "https://platform.claude.com/settings/billing")!
        case .openAI: return URL(string: "https://platform.openai.com/settings/organization/billing/overview")!
        }
    }
}

public enum HostID: String, Codable, CaseIterable, Sendable {
    case local, peer1, peer2
    public var label: String {
        switch self {
        case .local:
#if os(Linux)
            return "This device"
#else
            return "This Mac"
#endif
        case .peer1: return "Peer 1"
        case .peer2: return "Peer 2"
        }
    }
}

public struct Fact: Codable, Equatable, Sendable {
    public var label: String
    public var value: String
    public init(_ label: String, _ value: String) { self.label = label; self.value = value }
}

public enum ReadingState: String, Codable, Sendable {
    case measured, unlimited, observed, disconnected, unavailable
}

public struct QuotaWindow: Codable, Equatable, Sendable {
    public var label: String
    public var remaining: Double
    public var start: Date?
    public var reset: Date?
    public var kind: String?
    public var generalWeekly: Bool?
    public var isGeneralWeekly: Bool {
        generalWeekly == true
    }
    public init(label: String, remaining: Double, start: Date? = nil, reset: Date? = nil, kind: String? = nil,
                generalWeekly: Bool? = nil) {
        self.label = label; self.remaining = remaining; self.start = start; self.reset = reset
        self.kind = kind
        self.generalWeekly = generalWeekly
    }
}

public struct AccountReading: Codable, Equatable, Sendable {
    public var account: AccountID
    public var state: ReadingState
    public var windows: [QuotaWindow]
    public var observedAt: Date?
    public var source: String
    public var note: String?
    public var identity: String?
    public var details: [Fact]
    public init(account: AccountID, state: ReadingState, windows: [QuotaWindow] = [], observedAt: Date? = nil, source: String, note: String? = nil, identity: String? = nil, details: [Fact] = []) {
        self.account = account; self.state = state; self.windows = windows; self.observedAt = observedAt
        self.source = source; self.note = note; self.identity = identity; self.details = details
    }
}

public struct BillingReading: Codable, Equatable, Sendable {
    public var provider: BillingID
    public var balanceUSD: Double?
    public var keyBudgetUSD: Double?
    public var spend7USD: Double?
    public var spend30USD: Double?
    /// Last successful retrieval; individual cached components keep their own timestamps.
    public var observedAt: Date?
    /// Provider's report watermark, which may lag a successful retrieval by hours.
    public var publishedAt: Date?
    /// The exclusive end shared by both completed-UTC-day totals.
    public var spendPeriodEnd: Date?
    public internal(set) var observations: [BillingMetric: BillingObservation]?
    public var note: String?
    public var details: [Fact]
    public var retryAt: Date?
    public init(provider: BillingID, balanceUSD: Double? = nil, keyBudgetUSD: Double? = nil, spend7USD: Double? = nil, spend30USD: Double? = nil, observedAt: Date? = nil, note: String? = nil, details: [Fact] = [], retryAt: Date? = nil) {
        self.provider = provider; self.balanceUSD = balanceUSD; self.keyBudgetUSD = keyBudgetUSD
        self.spend7USD = spend7USD; self.spend30USD = spend30USD; self.observedAt = observedAt
        self.note = note; self.details = details; self.retryAt = retryAt
    }
}

public enum BillingMetric: String, Codable, CaseIterable, Sendable { case wallet, keyBudget, spend }

public struct BillingObservation: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case reported, unavailable, transient, cached }
    public let state: State
    public let observedAt: Date?
    public internal(set) var note: String?
}

public struct HistoryDay: Codable, Equatable, Sendable {
    public var date: Date
    public var tokens: Int?
    public var partial: Bool
    public init(date: Date, tokens: Int? = nil, partial: Bool) { self.date = date; self.tokens = tokens; self.partial = partial }
}

public struct HostCoverage: Codable, Equatable, Sendable {
    public var host: HostID
    public var lastSuccess: Date?
    public var missing: [Date]
    public var note: String?
    public init(host: HostID, lastSuccess: Date? = nil, missing: [Date] = [], note: String? = nil) {
        self.host = host; self.lastSuccess = lastSuccess; self.missing = missing; self.note = note
    }
}

public struct HistoryReport: Codable, Equatable, Sendable {
    public var days: Int
    public var host: HostID?
    public var start: Date
    public var end: Date
    public var buckets: [HistoryDay]
    public var accounts: [String:Int]
    public var estimatedUSD: Double?
    public var pricedRequests: Int
    public var totalRequests: Int
    public var coverage: [HostCoverage]
    public var grokModelRequests: Int?
    public var grokBotRequests: Int?
    public var grokOverlap: Int?
    public var grokCoveredDays: Int?
    public var grokRecordedRequests: Int?
    public var grokFeedObservedAt: Date?
    public var grokBotActivityPercent: Double? {
        guard let total = grokRecordedRequests, total > 0,
              let count = grokBotRequests, (0...total).contains(count) else { return nil }
        return Double(count) * 100 / Double(total)
    }
    public var notes: [String]
    public init(days: Int, host: HostID? = nil, start: Date, end: Date, buckets: [HistoryDay] = [], accounts: [String:Int] = [:], estimatedUSD: Double? = nil, pricedRequests: Int = 0, totalRequests: Int = 0, coverage: [HostCoverage] = [], grokModelRequests: Int? = nil, grokBotRequests: Int? = nil, grokOverlap: Int? = nil, grokCoveredDays: Int? = nil, grokRecordedRequests: Int? = nil, notes: [String] = []) {
        self.days = days; self.host = host; self.start = start; self.end = end; self.buckets = buckets
        self.accounts = accounts; self.estimatedUSD = estimatedUSD; self.pricedRequests = pricedRequests
        self.totalRequests = totalRequests; self.coverage = coverage; self.grokModelRequests = grokModelRequests
        self.grokBotRequests = grokBotRequests; self.grokOverlap = grokOverlap; self.grokCoveredDays = grokCoveredDays
        self.grokRecordedRequests = grokRecordedRequests
        self.notes = notes
    }
}

public extension AppSnapshot {
    func historyReport(host: HostID?, days: Int, at now: Date) -> HistoryReport? {
        let end = BillingPeriod(now: now).end
        let start = end.addingTimeInterval(-Double(days) * 86400)
        return history.first { $0.days == days && $0.host == host && $0.start == start && $0.end == end }
    }
}

public struct SourceStatus: Codable, Equatable, Sendable {
    public var localProfileUnavailable: Bool?
    public var lastSuccess: Date?
    public var lastAttempt: Date?
    public var staleAfter: Date?
    public var retryAt: Date?
    public var serverRetryAt: Date?
    public var message: String?
    public init(lastSuccess: Date? = nil, lastAttempt: Date? = nil, staleAfter: Date? = nil, retryAt: Date? = nil,
                serverRetryAt: Date? = nil, message: String? = nil) {
        self.lastSuccess = lastSuccess; self.lastAttempt = lastAttempt; self.staleAfter = staleAfter; self.retryAt = retryAt; self.message = message
        self.serverRetryAt = serverRetryAt
    }
    public func isStale(at now: Date) -> Bool {
        message != nil || lastSuccess.map { $0 > now } == true || staleAfter.map { now >= $0 } == true
    }

    func claudeServerHoldOnly(acceptLegacy: Bool = false) -> SourceStatus? {
        // The first credit journal stored only retryAt, so its origin cannot be recovered on upgrade.
        let legacy = acceptLegacy && self == SourceStatus(retryAt: retryAt)
        return (serverRetryAt ?? (legacy ? retryAt : nil)).map { SourceStatus(retryAt: $0, serverRetryAt: $0) }
    }
}

public struct AppSnapshot: Codable, Equatable, Sendable {
    public var accounts: [AccountID:AccountReading] = [:]
    public var billing: [BillingID:BillingReading] = [:]
    public var billingRevisions: [BillingID:String]?
    var historyScope: [String: String]?
    public var history: [HistoryReport] = []
    public var workAntigravityWeek: WorkAntigravityWeek?
    public var cursorBotAllowance: CursorBotAllowance?
    public var codexResetCredits: [AccountID:ResetCreditReading]?
    public var statuses: [String:SourceStatus] = [:]
    public init() {}
    public static let empty = AppSnapshot()
}

public enum RefreshResult: Sendable {
    case account(AccountReading), billing(BillingReading), history(Date?), cursorBot(CursorBotAllowance)
    case claudeResetCredits(ResetCreditReading), codexResetCredits(AccountID, ResetCreditReading?)
}

public enum SourceFailure: Error, LocalizedError, Sendable {
    case retryAfter(Date), unavailable(String), identityChanged(String), profileUnavailable(String), timeout
    case credentialBusy
    case claudeBindingPending
    public var invalidatesIdentity: Bool {
        switch self {
        case .identityChanged, .profileUnavailable, .claudeBindingPending: return true
        default: return false
        }
    }
    public var errorDescription: String? {
        switch self {
        case .retryAfter: return "Provider requested a later retry."
        case .unavailable(let message), .identityChanged(let message), .profileUnavailable(let message): return message
        case .timeout: return "The source timed out."
        case .credentialBusy: return "Waiting for the current Keychain request to finish."
        case .claudeBindingPending: return "Verify the selected Claude Work profile before reading its reset credits."
        }
    }
}
