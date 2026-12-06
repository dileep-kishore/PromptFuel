import CryptoKit
import Foundation

public struct HistoryHosts: Sendable {
    private let aliases: [HostID: String]

    public init(peer1: String? = nil, peer2: String? = nil) {
        var aliases = [HostID: String]()
        for (slot, value) in [(HostID.peer1, peer1), (.peer2, peer2)] {
            guard let value, Self.isAlias(value),
                  !aliases.values.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) else { continue }
            aliases[slot] = value
        }
        self.aliases = aliases
    }

    public var enabled: [HostID] { HostID.allCases.filter { $0 == .local || aliases[$0] != nil } }

    func alias(for host: HostID) -> String? { aliases[host] }

    private static func isAlias(_ value: String) -> Bool {
        let bytes = value.utf8
        func alphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        guard bytes.count <= 63, let first = bytes.first, alphanumeric(first) else { return false }
        return bytes.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    // An old peer's ledger stays on disk if its slot is reassigned.
    public func ledgerName(for host: HostID) -> String {
        guard let alias = aliases[host] else { return host.rawValue + ".plist" }
        let digest = SHA256.hash(data: Data(alias.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
        return host.rawValue + "-" + digest + ".plist"
    }

    public func bind(_ snapshot: inout AppSnapshot) {
        for host in HostID.allCases where host != .local && aliases[host] == nil {
            snapshot.statuses.removeValue(forKey: host.rawValue)
        }
        let scope = aliases.isEmpty ? nil : Dictionary(uniqueKeysWithValues: aliases.keys.map { ($0.rawValue, ledgerName(for: $0)) })
        guard snapshot.historyScope != scope else { return }
        snapshot.history = []
        snapshot.workAntigravityWeek = nil
        for host in HostID.allCases where snapshot.historyScope?[host.rawValue] != scope?[host.rawValue] {
            snapshot.statuses.removeValue(forKey: host.rawValue)
        }
        snapshot.historyScope = scope
    }
}
