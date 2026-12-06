import PromptFuelCore
import SwiftUI

extension AppModel {
    func creditDisplay(for account: AccountID) -> ResetCreditDisplay? {
        guard account.resetCreditSourceKey != nil else { return nil }
        return ResetCreditDisplay(account: account, snapshot: snapshot, reading: resetCredits(for: account), now: now,
                                  connectionNotice: account == .claudeWork ? claudeConnectionNotice : nil)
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
