import PromptFuelCore
import SwiftUI

extension AppModel {
    func creditDisplay(for account: AccountID) -> ResetCreditDisplay? {
        guard let key = account.resetCreditSourceKey else { return nil }
        let reading = resetCredits(for: account)
        let status = snapshot.statuses[key]
        var message = status?.message
        if account == .claudeWork, let hold = status?.serverRetryAt, hold > now {
            message = "Anthropic requested a retry after " + ResetCreditDisplay.localDate(hold) + "."
        } else if reading == nil, message == nil, let quota = snapshot.accounts[account],
                  quota.identity == nil, quota.state == .unavailable || quota.state == .disconnected {
            message = snapshot.statuses[account.rawValue]?.message ?? quota.note ?? "The selected profile is unavailable."
        }
        return ResetCreditDisplay(reading: reading, message: message, now: now,
                                  connectionNotice: account == .claudeWork ? claudeConnectionNotice : nil)
    }
}

struct ResetCreditDisplay {
    static let title = "Limit Reset Credits"
    let reading: ResetCreditReading?
    let message: String?
    let now: Date
    var connectionNotice: String? = nil

    var inventory: ResetCreditInventory? { reading?.inventory.at(now) }
    var needsPermission: Bool { ClaudeResetCredits.needsPermission(message) }
    var consentFeedback: String? {
        connectionNotice ?? (needsPermission && message != ClaudeResetCredits.permissionNeeded ? "Connection canceled." : nil)
    }

    var overviewCount: String? {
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

    var value: String {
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

    static func localDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .standard)
    }

    var expiry: String? {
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

    var age: String? {
        reading.map { ($0.cached ? "Cached · " : "") + Display.age($0.observedAt, now: now) }
    }

    var summary: String? {
        let guidance = needsPermission ? nil : message
        let parts = [expiry, age, guidance].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var spoken: String {
        [Self.title, value, summary].compactMap { $0 }.joined(separator: ", ")
    }
}

struct ClaudeConnectButton: View {
    let connecting: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(connecting ? "Connecting…" : "Connect Claude")
                .frame(minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .disabled(connecting)
        .accessibilityIdentifier("PromptFuel.connectClaude")
        .accessibilityHint("Allow PromptFuel to read reset credits for the selected Claude Work sign-in.")
    }
}

struct ResetCreditDetails: View {
    let display: ResetCreditDisplay
    let connecting: Bool
    let connect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            InfoRow(title: ResetCreditDisplay.title, value: display.value)
                .accessibilityAddTraits(.isHeader)
            switch display.inventory {
            case let .items(items, _):
                let byScope = Dictionary(grouping: items, by: \.scope)
                ForEach(byScope.keys.sorted { $0.label < $1.label }, id: \.self) { scope in
                    InfoRow(title: scope.label, value: "\(byScope[scope]?.count ?? 0) available",
                            detail: scope == .fable ? "Restores Fable and returns its usage to the weekly limit." : nil)
                }
                let byExpiry = Dictionary(grouping: items, by: \.expiresAt)
                ForEach(byExpiry.keys.compactMap { $0 }.sorted(), id: \.self) { date in
                    InfoRow(title: "Expires " + ResetCreditDisplay.localDate(date), value: scopeCounts(byExpiry[date] ?? []))
                }
                if let undated = byExpiry[nil] {
                    InfoRow(title: "No expiry", value: scopeCounts(undated))
                }
            case let .aggregate(count, _) where count > 0:
                InfoRow(title: "Refill scope", value: "Unspecified")
                if let expiry = display.expiry { Text(expiry).font(.callout) }
            default: EmptyView()
            }
            if let reading = display.reading, let age = display.age {
                Text(reading.source + " · " + age).font(.caption).foregroundStyle(.secondary)
            }
            if !display.needsPermission, let message = display.message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            if let notice = display.consentFeedback {
                Text(notice).font(.callout).foregroundStyle(.secondary)
            }
            if display.needsPermission || connecting {
                ClaudeConnectButton(connecting: connecting, action: connect)
            }
        }
    }

    private func scopeCounts(_ items: [ResetCreditItem]) -> String {
        Dictionary(grouping: items, by: \.scope).sorted { $0.key.label < $1.key.label }
            .map { "\($0.value.count) \($0.key.label)" }.joined(separator: ", ")
    }
}
