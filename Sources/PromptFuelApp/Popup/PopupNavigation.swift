import PromptFuelCore
import SwiftUI

enum MenuTab: String, CaseIterable { case overview = "Overview", history = "History", api = "API" }

@MainActor
final class PopupNavigation: ObservableObject {
    @Published var tab = MenuTab.overview
    @Published var settings = false
    @Published var account: PinID?
    var showBotFirst = false
    @Published var days = 7
    @Published var host: HostID?
    let credentialForm = CredentialInput()

    func reset() {
        tab = .overview; settings = false; account = nil; showBotFirst = false
        credentialForm.key = ""; credentialForm.provider = nil; credentialForm.feedback = nil
    }

    func back() -> Bool {
        if settings { settings = false; return true }
        if account != nil { account = nil; return true }
        return false
    }
}
