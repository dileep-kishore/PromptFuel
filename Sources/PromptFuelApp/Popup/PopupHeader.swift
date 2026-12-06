import AppKit
import SwiftUI

struct PopupHeader: View {
    let freshness: String?
    let showSettings: (() -> Void)?

    private static let mark = Bundle.module.url(forResource: "PromptFuel", withExtension: "svg")
        .flatMap(NSImage.init(contentsOf:))

    var body: some View {
        HStack(spacing: 6) {
            if let mark = Self.mark {
                Image(nsImage: mark).renderingMode(.original).resizable().scaledToFit()
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
            }
            Text("PromptFuel").font(.system(size: 19, weight: .semibold, design: .rounded))
            Spacer()
            if let freshness {
                Text(freshness).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("PromptFuel.freshness")
            }
            if let showSettings {
                Button(action: showSettings) {
                    Image(systemName: "slider.horizontal.3").frame(width: 25, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Menu bar settings")
                .accessibilityIdentifier("PromptFuel.settings")
                .help("Menu bar accounts and preferences")
            }
        }
    }
}
