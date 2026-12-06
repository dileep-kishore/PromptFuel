import Foundation

package struct ResetCreditDisplay {
    package static let title = "Limit Reset Credits"
    package let reading: ResetCreditReading?
    package let message: String?
    package let now: Date
    package var connectionNotice: String? = nil

    package init(reading: ResetCreditReading?, message: String?, now: Date, connectionNotice: String? = nil) {
        self.reading = reading
        self.message = message
        self.now = now
        self.connectionNotice = connectionNotice
    }

    package init(account: AccountID, snapshot: AppSnapshot, reading: ResetCreditReading?, now: Date, connectionNotice: String? = nil) {
        let status = account.resetCreditSourceKey.flatMap { snapshot.statuses[$0] }
        var message = status?.message
        if account == .claudeWork, let hold = status?.serverRetryAt, hold > now {
            message = "Anthropic requested a retry after " + Self.localDate(hold) + "."
        } else if reading == nil, message == nil, let quota = snapshot.accounts[account],
                  quota.identity == nil, quota.state == .unavailable || quota.state == .disconnected {
            message = snapshot.statuses[account.rawValue]?.message ?? quota.note ?? "The selected profile is unavailable."
        }
        self.init(reading: reading, message: message, now: now, connectionNotice: connectionNotice)
    }

    package var inventory: ResetCreditInventory? { reading?.inventory.at(now) }
    package var needsPermission: Bool { ClaudeResetCredits.needsPermission(message) || message == "Connect Claude to read reset credits for this profile." }
    package var consentFeedback: String? {
        connectionNotice ?? (needsPermission && message != ClaudeResetCredits.permissionNeeded ? "Connection canceled." : nil)
    }

    package var overviewCount: String? {
        let count: Int
        var prefix = ""
        switch inventory {
        case .aggregate(let total, _): count = total
        case .items(let items, let partial):
            guard !partial || !items.isEmpty else { return nil }
            count = items.count
            if partial { prefix = "At least " }
        default: return nil
        }
        let units = count == 1 ? " reset credit" : " reset credits"
        return prefix + String(count) + units + (reading?.cached == true ? " (cached)" : "")
    }

    package var value: String {
        switch inventory {
        case let .aggregate(count, _): return "\(count) available"
        case let .items(items, partial):
            if partial && items.isEmpty { return "Not reported" }
            return (partial ? "At least " : "") + "\(items.count) available"
        case .awaitingUpdate: return "Awaiting updated count"
        case .notReported: return "Not reported"
        case nil:
            if needsPermission { return "Permission needed" }
            return message == nil ? "Awaiting reading" : "Unavailable"
        }
    }

    package static func localDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .standard)
    }

    package var expiry: String? {
        let next: Date?
        switch inventory {
        case let .aggregate(count, nextExpiry) where count > 0:
            guard nextExpiry != nil else { return "Expiry not reported" }
            next = nextExpiry
        case let .items(items, _) where !items.isEmpty:
            next = items.compactMap(\.expiresAt).min()
            if next == nil { return "No expiry" }
        default: return nil
        }
        return next.map { "Next expiry " + Self.localDate($0) }
    }

    package var age: String? {
        reading.map { ($0.cached ? "Cached · " : "") + Display.age($0.observedAt, now: now) }
    }

    package var summary: String? {
        let guidance = needsPermission ? nil : message
        let parts = [expiry, age, guidance].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    package var spoken: String {
        [Self.title, value, summary].compactMap { $0 }.joined(separator: ", ")
    }
}
