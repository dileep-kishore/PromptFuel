import Foundation

/// Decodes the persisted FileCodexAccountUsageSnapshotStore v1 format from CodexBar.
struct CodexBarProfileQuota: Decodable {
    struct Record: Decodable {
        struct Owner: Decodable { let normalizedEmail, workspaceAccountID: String? }
        struct Snapshot: Decodable {
            struct Identity: Decodable { let providerID, accountEmail: String? }
            struct Window: Decodable {
                let usedPercent: Double
                let windowMinutes: Int?
                let resetsAt: Date?
                let isSyntheticPlaceholder: Bool?
            }
            let accountEmail, dataConfidence: String?
            let identity: Identity?
            let updatedAt: Date
            struct Windows: Decodable { let primary, secondary, tertiary: Window? }
            let windows: Windows?
            let resetCredits: Credits?

            enum CodingKeys: String, CodingKey { case accountEmail, dataConfidence, identity, updatedAt, codexResetCredits }
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                accountEmail = try fields.decodeIfPresent(String.self, forKey: .accountEmail)
                dataConfidence = try fields.decodeIfPresent(String.self, forKey: .dataConfidence)
                identity = try fields.decodeIfPresent(Identity.self, forKey: .identity)
                updatedAt = try fields.decode(Date.self, forKey: .updatedAt)
                windows = try? Windows(from: decoder)
                resetCredits = try? fields.decode(Credits.self, forKey: .codexResetCredits)
            }
        }
        let accountIdentity: Owner?
        let sourceLabel, error: String?
        let snapshot: Snapshot?
    }
    let version: Int
    let records: [Record]

    private func ownedSnapshot(for owner: QuotaIdentity, now: Date) -> Record.Snapshot? {
        guard version == 1 else { return nil }
        let email = owner.email.lowercased()
        let owned = records.filter {
            $0.accountIdentity?.normalizedEmail?.lowercased() == email &&
            $0.accountIdentity?.workspaceAccountID == owner.organization
        }
        guard owned.count == 1, let record = owned.first,
              record.error == nil, let source = record.sourceLabel?.lowercased(), ["oauth", "cli"].contains(source),
              let snapshot = record.snapshot, snapshot.accountEmail?.lowercased() == email,
              snapshot.identity?.providerID == "codex", snapshot.identity?.accountEmail?.lowercased() == email,
              snapshot.dataConfidence == "exact", snapshot.updatedAt <= now.addingTimeInterval(60) else { return nil }
        return snapshot
    }

    func reading(for account: AccountID, owner: QuotaIdentity, now: Date) -> AccountReading? {
        guard let snapshot = ownedSnapshot(for: owner, now: now), let quota = snapshot.windows else { return nil }
        var windows: [QuotaWindow] = []
        for (position, candidate) in [quota.primary, quota.secondary, quota.tertiary].enumerated() {
            guard let window = candidate, window.isSyntheticPlaceholder != true else { continue }
            guard window.usedPercent.isFinite, window.usedPercent >= 0 else { return nil }
            var start: Date?
            var label = ["Primary", "Secondary", "Tertiary"][position]
            if let minutes = window.windowMinutes {
                guard (1...527_040).contains(minutes) else { return nil }
                label = [300:"Session", 1_440:"Daily", 10_080:"Weekly"][minutes] ?? label
                start = window.resetsAt?.addingTimeInterval(-Double(minutes) * 60)
            }
            windows.append(QuotaWindow(label: label, remaining: max(0, 100 - window.usedPercent),
                                       start: start, reset: window.resetsAt,
                                       generalWeekly: position < 2 && window.windowMinutes == 10_080))
        }
        guard !windows.isEmpty else { return nil }
        return AccountReading(account: account, state: .measured, windows: windows, observedAt: snapshot.updatedAt,
                              source: "CodexBar saved account snapshot", identity: owner.digest)
    }

    func credits(for owner: QuotaIdentity, now: Date) -> ResetCreditReading? {
        guard let credits = ownedSnapshot(for: owner, now: now)?.resetCredits,
              credits.updatedAt <= now.addingTimeInterval(60) else { return nil }
        var items: [ResetCreditItem] = []
        var partial = false
        for item in credits.credits {
            switch item {
            case .available(let expiry):
                if expiry.map({ $0 > credits.updatedAt }) ?? true {
                    items.append(ResetCreditItem(expiresAt: expiry))
                }
            case .unavailable: continue
            case .unknown: partial = true
            }
        }
        items.sort { ($0.expiresAt ?? .distantFuture) < ($1.expiresAt ?? .distantFuture) }
        let inventory: ResetCreditInventory = partial && items.isEmpty ? .notReported : .items(items, partial: partial)
        return ResetCreditReading(identity: owner.digest, source: "CodexBar saved account snapshot",
                                  observedAt: credits.updatedAt, inventory: inventory)
    }

    struct Credits: Decodable {
        let updatedAt: Date
        let credits: [Item]

        enum Item: Decodable {
            case available(Date?), unavailable, unknown
            enum CodingKeys: String, CodingKey { case status, expiry = "expires_at" }
            init(from decoder: Decoder) throws {
                guard let fields = try? decoder.container(keyedBy: CodingKeys.self),
                      let status = try? fields.decode(String.self, forKey: .status) else { self = .unknown; return }
                switch status {
                case "available":
                    do { self = .available(try fields.decodeIfPresent(Date.self, forKey: .expiry)) }
                    catch { self = .unknown }
                case "redeemed", "redeeming", "expired": self = .unavailable
                default: self = .unknown
                }
            }
        }
    }
}
