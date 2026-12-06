import PromptFuelCore
import SwiftUI

@MainActor
struct SubscriptionDetail: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preferences: PinPreferences
    @ObservedObject var navigation: PopupNavigation
    let id: PinID
    let account: AccountID
    let workWeek: WorkWeekDisplay
    let botAllowance: GrokBotPresentation

    var body: some View {
        let display = AccountPresentation(id: account, snapshot: model.snapshot,
                    selected: account == .grok ? "Overall" : preferences.selection.windows?[id.rawValue], now: model.now)
        let botSelected = account == .grok && navigation.showBotFirst
        let title = account == .grok ? (botSelected ? "Grok Bot" : "Cursor · Overall") : id.name
        let credits = model.creditDisplay(for: account)
        let weekly = display.reading?.windows.firstIndex(where: \.isGeneralWeekly)
        return VStack(alignment: .leading, spacing: 8) {
            Button("‹ Accounts") { navigation.account = nil }.buttonStyle(.borderless)
            HStack {
                ProviderMark(id: id)
                Text(title).font(.headline).accessibilityIdentifier("PromptFuel.accountDetail.title")
                Spacer()
                if account != .antigravityWork {
                    Text(botSelected ? botAllowance.detailValue : display.value)
                        .font(.headline).foregroundStyle(Color(nsColor: id.color))
                }
            }
            Toggle(account == .grok ? "Pin Cursor allowance to menu bar" : "Pin to menu bar",
                   isOn: preferences.pinBinding(id)).toggleStyle(.switch).controlSize(.small)
            if account == .antigravityWork {
                WorkWeekDetails(display: workWeek, now: model.now)
            }
            if botSelected {
                grokBotMeter
            }
            if let reading = display.reading {
                ForEach(Array(reading.windows.enumerated()), id: \.offset) { index, window in
                    let expired = window.reset.map { model.now >= $0 } ?? false
                    SectionLabel(title: window.label)
                    InfoRow(title: expired ? "Previous window" : "Allowance left", value: Display.percent(window.remaining))
                    if let reset = window.reset {
                        InfoRow(title: expired ? "Window ended" : "Resets", value: reset.formatted(date: .abbreviated, time: .shortened))
                    }
                    if weekly == index, let credits {
                        ResetCreditDetails(display: credits, connecting: account == .claudeWork && model.connectingClaude,
                                           connect: model.connectClaude)
                    }
                    if let pace = window.pace(at: model.now, stale: display.stale) {
                        InfoRow(title: "Pace", value: pace.label,
                                detail: String(format: "%+.1f percentage points versus even use", pace.delta))
                    }
                }
            }
            if weekly == nil, let credits {
                ResetCreditDetails(display: credits, connecting: account == .claudeWork && model.connectingClaude,
                                   connect: model.connectClaude)
            }
            if account == .grok && !botSelected {
                grokBotMeter
            }
            if let reading = display.reading {
                SectionLabel(title: "Source")
                InfoRow(title: reading.source, value: Display.age(reading.observedAt, now: model.now))
                if let note = reading.note { Text(note).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                ForEach(Array(reading.details.enumerated()), id: \.offset) { _, fact in
                    // Older snapshots used an ambiguous label for the provider's unconfirmed reset.
                    if account == .antigravityWork && fact.label == "Weekly reset" {
                        InfoRow(title: "Provider quota reset", value: "Unconfirmed")
                    } else {
                        InfoRow(title: fact.label, value: fact.value)
                    }
                }
            }
            if let message = model.snapshot.statuses[account.rawValue]?.message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            Link(account.usagePage.title, destination: account.usagePage.url).font(.callout)
                .accessibilityIdentifier("PromptFuel.usage." + account.rawValue)
        }
    }

    private var grokBotMeter: some View {
        GrokBotMeter(reading: model.snapshot.cursorBotAllowance, status: model.snapshot.statuses["cursorBotAllowance"], now: model.now,
                     connect: model.connectCursorBot, connectionNotice: model.cursorBotConnectionNotice, connecting: model.connectingCursorBot)
    }
}
