import Foundation

public enum ResetCreditScope: String, Codable, Hashable, Sendable {
    case unspecified, session, weekly, full, fable

    public var label: String {
        switch self {
        case .unspecified: return "Unspecified"
        case .session: return "5-hour"
        case .weekly: return "Weekly"
        case .full: return "Full"
        case .fable: return "Fable"
        }
    }
}

public struct ResetCreditItem: Codable, Equatable, Sendable {
    public let scope: ResetCreditScope
    public let expiresAt: Date?

    public init(scope: ResetCreditScope = .unspecified, expiresAt: Date? = nil) {
        self.scope = scope
        self.expiresAt = expiresAt
    }
}

public enum ResetCreditInventory: Codable, Equatable, Sendable {
    case aggregate(count: Int, nextExpiry: Date?)
    case items([ResetCreditItem], partial: Bool)
    case notReported, awaitingUpdate

    public func at(_ now: Date) -> Self {
        switch self {
        case let .aggregate(count, expiry?) where count > 0 && expiry <= now:
            return .awaitingUpdate
        case let .items(items, partial):
            let available = items.filter { $0.expiresAt.map { $0 > now } ?? true }
            return partial && available.isEmpty ? .notReported : .items(available, partial: partial)
        default: return self
        }
    }

    public func nextExpiry(after now: Date) -> Date? {
        switch self {
        case let .aggregate(count, date?) where count > 0 && date > now: return date
        case let .items(items, _): return items.compactMap(\.expiresAt).filter { $0 > now }.min()
        default: return nil
        }
    }
}

public struct ResetCreditReading: Codable, Equatable, Sendable {
    public let identity: String
    public let source: String
    public let observedAt: Date
    public var inventory: ResetCreditInventory
    public var cached: Bool

    public init(identity: String, source: String, observedAt: Date, inventory: ResetCreditInventory, cached: Bool = false) {
        self.identity = identity
        self.source = source
        self.observedAt = observedAt
        self.inventory = inventory
        self.cached = cached
    }
}

public extension AccountID {
    var resetCreditSourceKey: String? {
        switch self {
        case .claudeWork: return ClaudeResetCredits.sourceKey
        case .codexPersonal, .codexWork: return rawValue + "ResetCredits"
        default: return nil
        }
    }
}
