import AppKit
import PromptFuelCore
import SwiftUI

@MainActor
struct PopupView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preferences: PinPreferences
    @ObservedObject var navigation: PopupNavigation
    var previewMotion: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PopupHeader(freshness: model.loadState == .ready ? freshness : nil,
                        showSettings: model.loadState == .ready ? { navigation.settings.toggle() } : nil)
            if let notice = model.cacheNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if model.loadState == .ready {
                if !navigation.settings {
                    Picker("View", selection: $navigation.tab) {
                        ForEach(MenuTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented)
                    .onChange(of: navigation.tab) { _, _ in navigation.account = nil }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if navigation.settings {
                            PinSettings(model: model, preferences: preferences, navigation: navigation, previewMotion: previewMotion)
                        } else {
                            switch navigation.tab {
                            case .overview:
                                if let id = navigation.account, let account = id.account {
                                    SubscriptionDetail(model: model, preferences: preferences, navigation: navigation,
                                                       id: id, account: account, workWeek: workWeek, botAllowance: botAllowance)
                                } else {
                                    SubscriptionOverview(model: model, preferences: preferences, navigation: navigation,
                                                         workWeek: workWeek, botAllowance: botAllowance)
                                }
                            case .history: HistoryPane(model: model, navigation: navigation)
                            case .api: BillingPane(model: model, navigation: navigation, preferences: preferences, input: navigation.credentialForm)
                            }
                        }
                    }
                    .padding(.trailing, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Spacer() }
            Divider()
            HStack {
                if model.loadState == .ready {
                    Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .help("Request an eligible background refresh")
                }
                Spacer()
                Button("Quit PromptFuel") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless).font(.caption)
        }
        .padding(15)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var freshness: String? {
        let creditKeys = AccountID.allCases.compactMap(\.resetCreditSourceKey)
        let failures = model.snapshot.statuses.filter { !creditKeys.contains($0.key) && $0.value.message != nil }.count
        if failures > 0 { return failures == 1 ? "1 source needs attention" : "\(failures) sources need attention" }
        if navigation.tab == .overview && navigation.account == nil { return nil }
        let newest = [model.snapshot.accounts.values.compactMap(\.observedAt).max(),
                      model.snapshot.cursorBotAllowance?.observedAt].compactMap { $0 }.max()
        guard let newest else { return "Awaiting readings" }
        return "Latest account · " + Display.age(newest, now: model.now)
    }

    private var workWeek: WorkWeekDisplay {
        WorkWeekDisplay(saved: model.snapshot.workAntigravityWeek, now: model.now, statuses: model.snapshot.statuses,
                        budgetUSD: preferences.workWeeklyBudgetUSD, hosts: model.historyHosts)
    }

    private var botAllowance: GrokBotPresentation {
        GrokBotPresentation(reading: model.snapshot.cursorBotAllowance,
            status: model.snapshot.statuses["cursorBotAllowance"], now: model.now)
    }
}
