#if os(Linux)
import Foundation

public struct NoctaliaPreferences: Codable {
    public private(set) var display = DisplayPreferences()
    public private(set) var budgetUSD: Double?
    private var peer1: String?
    private var peer2: String?
    private var version = 1

    public init() {}

    private static let file = PrivateCredentialFile(url: PromptFuelPaths.configurationDirectory
        .appendingPathComponent("settings-v1.json"))

    public var historyHosts: HistoryHosts { HistoryHosts(peer1: peer1, peer2: peer2) }

    public static func load() throws -> Self {
        guard let data = try file.read(maximum: 32_768) else { return Self() }
        let saved = try JSONDecoder().decode(Self.self, from: data)
        guard saved.version == 1, saved.display == saved.display.displaySelection(),
              saved.budgetUSD.map({ $0.isFinite && $0 > 0 }) ?? true,
              saved.peer1 == nil || saved.historyHosts.enabled.contains(.peer1),
              saved.peer2 == nil || saved.historyHosts.enabled.contains(.peer2) else { throw invalid }
        return saved
    }

    public func save() throws { try Self.file.write(self) }

    public mutating func setPin(_ slot: String, enabled: Bool) throws {
        guard AccountID(rawValue: slot) != nil || slot == BillingID.openRouter.rawValue else { throw Self.invalid }
        if enabled {
            if !display.order.contains(slot) { display.order.append(slot) }
            display.enabled = display.order.filter { $0 == slot || display.enabled.contains($0) }
        } else {
            display.enabled.removeAll { $0 == slot }
        }
    }

    public mutating func setWindow(_ window: String?, for account: AccountID, snapshot: AppSnapshot) throws {
        if let window {
            guard DisplayPreferences.supports(window: window),
                  snapshot.accounts[account]?.windows.contains(where: { $0.label == window }) == true else { throw Self.invalid }
        }
        display.windows[account.rawValue] = window
    }

    public mutating func setBudget(_ value: String) throws {
        if value == "off" { budgetUSD = nil; return }
        guard let amount = Double(value), amount.isFinite, amount > 0 else { throw Self.invalid }
        budgetUSD = amount
    }

    public mutating func setPeer(_ slot: HostID, alias: String?) throws {
        guard slot == .peer1 || slot == .peer2 else { throw Self.invalid }
        let other = slot == .peer1 ? peer2 : peer1
        if let alias {
            guard HistoryHosts.isAlias(alias), other?.caseInsensitiveCompare(alias) != .orderedSame else { throw Self.invalid }
        }
        if slot == .peer1 { peer1 = alias } else { peer2 = alias }
    }

    private static let invalid = SourceFailure.unavailable("Check the PromptFuel setting and try again.")
}
#endif
