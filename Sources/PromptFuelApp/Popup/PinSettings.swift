import PromptFuelCore
import SwiftUI

@MainActor
struct PinSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preferences: PinPreferences
    @ObservedObject var navigation: PopupNavigation
    let previewMotion: () -> Void

    var body: some View {
        Group {
            Button("‹ Back") { navigation.settings = false }.buttonStyle(.borderless)
            Text("Menu bar accounts").font(.headline)
            Text("Checked accounts appear in the strip. All accounts stay in Overview.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(PinID.allCases) { id in
                Toggle(id.name, isOn: preferences.pinBinding(id)).toggleStyle(.checkbox)
                    .accessibilityIdentifier("PromptFuel.pin." + id.rawValue)
                if let account = id.account, preferences.selection.enabled.contains(id.rawValue) {
                    let windows = model.snapshot.accounts[account]?.windows ?? []
                    let saved = preferences.selection.windows?[id.rawValue]
                    if !windows.isEmpty || saved != nil {
                        Picker("Window", selection: Binding(get: { saved ?? "" }, set: { preferences.setWindow($0.isEmpty ? nil : $0, for: id) })) {
                            Text("Automatic").tag("")
                            ForEach(Array(Set(windows.map(\.label) + [saved].compactMap { $0 })).sorted(), id: \.self) { Text($0).tag($0) }
                        }
                        .controlSize(.small).padding(.leading, 18)
                    }
                }
                Divider()
            }
            Button("Preview animation", action: previewMotion)
                .disabled(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }
    }
}

extension PinPreferences {
    func pinBinding(_ id: PinID) -> Binding<Bool> {
        Binding(get: { self.selection.enabled.contains(id.rawValue) },
                set: { self.set(id, enabled: $0) })
    }
}
