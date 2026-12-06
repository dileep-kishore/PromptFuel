import PromptFuelCore
import SwiftUI

@MainActor
final class CredentialInput: ObservableObject {
    @Published var provider: BillingID?
    @Published var key = ""
    @Published var feedback: String?
}

struct BillingSummaryRow: View {
    let title: String
    let provider: BillingID
    let amount: Double?
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            InfoRow(title: title, value: Display.money(amount), detail: detail)
            if amount == nil {
                Link("\(provider.label) billing ↗", destination: provider.billingURL)
                    .font(.caption).buttonStyle(.borderless)
            }
        }
    }
}

@MainActor
struct BillingPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var navigation: PopupNavigation
    @ObservedObject var preferences: PinPreferences
    @ObservedObject var input: CredentialInput

    var body: some View {
        Group {
            HStack {
                Text("API money").font(.headline)
                Spacer()
                Picker("Spend period", selection: $navigation.days) {
                    Text("7 days").tag(7); Text("30 days").tag(30)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 132)
            }
            ForEach(BillingID.allCases, id: \.self) { provider in
                let item = model.snapshot.billing[provider]
                let latest = item?.latestObservation(at: model.now)
                let date = Display.age(latest?.observedAt, now: model.now)
                let status = model.snapshot.statuses[provider.rawValue]
                let stale = latest != nil && (latest?.state == .cached || Display.isStale(status, now: model.now))
                let configured = model.snapshot.billingRevisions?[provider] != nil
                SectionLabel(title: provider.label, detail: configured ? (stale ? "Cached · " : "") + date : "No key saved on this Mac")
                InfoRow(title: "Prepaid balance", value: Display.money(item?.balanceUSD),
                        detail: Display.billingDetail(model.snapshot, provider: provider, metric: .wallet, amount: item?.balanceUSD, now: model.now))
                if provider == .openRouter {
                    if item?.keyBudgetUSD != nil || item?.observation(for: .keyBudget).note != nil {
                        let budget = item?.keyBudgetUSD
                        InfoRow(title: "Key budget left", value: Display.money(budget),
                                detail: Display.billingDetail(model.snapshot, provider: provider, metric: .keyBudget, amount: budget, now: model.now))
                    }
                    Toggle("Pin wallet to menu bar", isOn: Binding(
                        get: { preferences.selection.enabled.contains(PinID.openRouter.rawValue) },
                        set: { preferences.set(.openRouter, enabled: $0) }))
                        .toggleStyle(.checkbox).font(.caption)
                }
                let spend = item?.spend(days: navigation.days, at: model.now)
                InfoRow(title: "Reported spend", value: Display.money(spend),
                        detail: ["Last \(navigation.days) completed UTC days", Display.billingDetail(model.snapshot, provider: provider, metric: .spend, amount: spend, now: model.now)].compactMap { $0 }.joined(separator: " · "))
                if spend != nil, let published = item?.publishedAt {
                    InfoRow(title: "Provider data as of", value: published.formatted(date: .abbreviated, time: .shortened))
                }
                let details = item?.spendDetails(days: navigation.days, at: model.now) ?? []
                ForEach(Array(details.enumerated()), id: \.offset) { _, info in
                    InfoRow(title: info.label, value: info.value)
                }
                HStack(spacing: 14) {
                    Link("Open billing ↗", destination: provider.billingURL)
                    Button("API key…") {
                        input.provider = input.provider == provider ? nil : provider
                        input.key = ""; input.feedback = nil
                    }
                }.buttonStyle(.borderless).font(.caption)
                if input.provider == provider { credentialEditor(provider) }
                Divider()
            }
            if let feedback = input.feedback { Text(feedback).font(.caption).foregroundStyle(.secondary) }
        }
        .onDisappear { input.key = ""; input.provider = nil; input.feedback = nil }
    }

    private func credentialEditor(_ provider: BillingID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let kind = provider == .openRouter ? "Management key" : "Organization Admin key"
            SecureField(kind, text: $input.key).textFieldStyle(.roundedBorder)
                .accessibilityLabel(provider.label + " " + kind)
            HStack {
                Button("Save to Keychain") {
                    do {
                        try model.setCredential(input.key.trimmingCharacters(in: .whitespacesAndNewlines), for: provider)
                        input.feedback = "Saved the \(provider.label) key."
                        input.key = ""; input.provider = nil
                    } catch { input.feedback = (error as? SourceFailure)?.errorDescription ?? "Could not save that Keychain item." }
                }.disabled(input.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Remove saved key", role: .destructive) {
                    do {
                        try model.removeCredential(provider)
                        input.key = ""; input.provider = nil
                        input.feedback = "Removed the \(provider.label) key."
                    } catch { input.feedback = (error as? SourceFailure)?.errorDescription ?? "Could not remove that Keychain item." }
                }
            }.controlSize(.small)
        }
        .padding(.vertical, 3)
    }
}
