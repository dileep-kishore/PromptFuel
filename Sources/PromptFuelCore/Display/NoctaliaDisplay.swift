import Foundation

public struct DisplayPreferences: Codable, Equatable, Sendable {
    public var order: [String]
    public var enabled: [String]
    public var windows: [String: String]

    public init(order: [String] = ["claudeWork", "codexPersonal"],
                enabled: [String] = ["claudeWork", "codexPersonal"],
                windows: [String: String] = [:]) {
        self.order = order
        self.enabled = enabled
        self.windows = windows
    }

    func displaySelection() -> Self {
        let ids = Set(AccountID.allCases.map(\.rawValue) + ["openRouter"])
        var seen = Set<String>()
        let order = order.filter { ids.contains($0) && seen.insert($0).inserted }
        let selected = Set(enabled)
        return Self(order: order, enabled: order.filter(selected.contains),
                    windows: windows.filter { AccountID(rawValue: $0.key) != nil && DisplayText.window($0.value) })
    }
}

// Only these fields cross the local IPC boundary. AppSnapshot also contains private ownership evidence.
public struct NoctaliaDisplay: Encodable, Sendable {
    struct Row: Encodable, Sendable {
        var id: String
        var title: String
        var value: String
        var status: String?
        var remaining: Double?
        var paceMark: Double?
        var stale = false
        var observedAt: Double?
        var creditCount: String?
    }

    struct Field: Encodable, Sendable {
        let title: String
        let value: String
        var detail: String?
        init(_ title: String, _ value: String, _ detail: String? = nil) {
            self.title = title
            self.value = value
            self.detail = detail
        }
    }

    struct Section: Encodable, Sendable {
        let title: String
        let rows: [Field]
    }

    struct Window: Encodable, Sendable {
        let label: String
        let remaining: Double
        let value: String
        var start: Double?
        var reset: Double?
        let expired: Bool
        var pace: String?
        var delta: Double?
        let generalWeekly: Bool
    }

    struct Link: Encodable, Sendable {
        let title: String
        let url: String
    }

    struct Credits: Encodable, Sendable {
        let state: String
        let count: Int?
        let partial: Bool
        let observedAt: Double?
        let nextExpiry: Double?
        let cached: Bool
    }

    struct Week: Encodable, Sendable {
        let start: Double
        let end: Double
        let budgetUSD: Double?
        let estimatedSpendUSD: Double?
        let tokens: Int?
        let pricedRequests: Int?
        let totalRequests: Int?
        let disputedRequests: Int?
        let observedAt: Double?
    }

    struct Detail: Encodable, Sendable {
        let id: String
        let title: String
        let value: String
        let state: String
        let source: String
        let status: String?
        let observedAt: Double?
        let selected: String?
        let windows: [Window]
        let sections: [Section]
        let link: Link
        let connected: Bool?
        let credits: Credits?
        let workWeek: Week?
    }

    struct Bucket: Encodable, Sendable {
        let date: Double
        let tokens: Int?
        let partial: Bool
    }

    struct Coverage: Encodable, Sendable {
        let host: String
        let observedAt: Double?
        let missing: [Double]
    }

    struct Report: Encodable, Sendable {
        let days: Int
        let host: String
        let start: Double
        let end: Double
        let tokens: Int?
        let estimatedUSD: Double?
        let pricedRequests: Int
        let totalRequests: Int
        let buckets: [Bucket]
        let coverage: [Coverage]
        let sections: [Section]
    }

    struct Provider: Encodable, Sendable {
        let id: String
        let title: String
        let url: String
        let configured: Bool
        let partial: Bool
        let balanceUSD: Double?
        let keyBudgetUSD: Double?
        let spend7USD: Double?
        let spend30USD: Double?
        let observedAt: Double?
        let publishedAt: Double?
        let sections: [Section]
    }

    let version = 1
    let now: Double
    let pins: [Row]
    let overview: [Row]
    let details: [Detail]
    let history: [Report]
    let billing: [Provider]
    let hosts: [String]
    let preferences: DisplayPreferences

    public init(snapshot raw: AppSnapshot, now: Date, preferences: DisplayPreferences = .init(),
                budgetUSD: Double? = nil, hosts: [HostID] = [.local], claudeCredits: ResetCreditReading? = nil,
                connected: Set<AccountID> = [], canConnect: Set<AccountID> = []) {
        self.now = now.timeIntervalSince1970
        let selectedHosts = HostID.allCases.filter { $0 == .local || hosts.contains($0) }
        self.hosts = selectedHosts.map(\.rawValue)
        let preferences = preferences.displaySelection()
        self.preferences = preferences
        let snapshot = DisplayText.sanitized(raw, now: now)
        let work = WorkWeekDisplay(saved: snapshot.workAntigravityWeek, now: now, statuses: snapshot.statuses,
                                   budgetUSD: budgetUSD, hosts: selectedHosts)
        let grok = GrokBotPresentation(reading: connected.contains(.grok) ? snapshot.cursorBotAllowance : nil,
                                       status: snapshot.statuses["cursorBotAllowance"], now: now)
        var rows = [String: Row]()
        var pinRows = [String: Row]()
        let wallet = snapshot.billing[.openRouter]
        let amount = wallet?.balanceUSD
        let walletStatus = wallet?.observation(for: .wallet, at: now)
        let walletStale = amount != nil && (walletStatus?.state == .cached || Display.isStale(snapshot.statuses["openRouter"], now: now))
        var walletRow = Row(id: "openRouter", title: "OpenRouter wallet", value: amount.map(Display.money) ?? "—",
                            status: amount == nil ? "Unavailable" : (walletStale ? "Cached" : nil),
                            stale: walletStale, observedAt: amount == nil ? nil : walletStatus?.observedAt?.timeIntervalSince1970)
        rows[walletRow.id] = walletRow
        walletRow.value = amount.map(Display.compactMoney) ?? "—"
        pinRows[walletRow.id] = walletRow
        var details = [Detail]()
        for account in AccountID.allCases {
            let id = account.rawValue
            let selection = account == .grok ? "Overall" : preferences.windows[id]
            let quota = AccountPresentation(id: account, snapshot: snapshot, selected: selection, now: now)
            let credit = Self.creditDisplay(account, snapshot: snapshot, now: now,
                                            claudeCredits: connected.contains(.claudeWork) ? claudeCredits : nil)
            let windowName = quota.window.flatMap { w in
                selection != nil || (quota.reading?.windows.count ?? 0) > 1 || !w.isGeneralWeekly ? w.label : nil
            }
            let title = account == .grok ? "Cursor · Overall" : [account.label, windowName].compactMap { $0 }.joined(separator: " · ")
            let status = quota.overviewStatus(at: now)
            var row = Row(id: id, title: title, value: quota.overviewValue, status: status == windowName ? nil : status,
                          remaining: quota.remaining, paceMark: quota.paceMark(at: now), stale: quota.stale && quota.reading?.observedAt != nil,
                          observedAt: quota.reading?.observedAt?.timeIntervalSince1970, creditCount: credit?.overviewCount)
            if account == .antigravityWork {
                let remaining = work.budgetRemainingPercent
                row = Row(id: id, title: account.label, value: remaining.map { "≈" + Display.percent($0) } ?? "—",
                          status: work.budgetStatus(at: now), remaining: remaining, paceMark: work.budgetPaceMark(at: now),
                          stale: remaining != nil && work.includesCached,
                          observedAt: remaining == nil ? nil : work.lastContributingObservation?.timeIntervalSince1970)
            }
            rows[id] = row
            if account != .antigravityWork {
                let pin = AccountPresentation(id: account, snapshot: snapshot, selected: preferences.windows[id], now: now)
                row.title = account == .grok ? "Cursor · Overall" : account.label
                row.value = pin.pinValue
                row.remaining = pin.remaining
                row.status = pin.detail
            }
            pinRows[id] = row
            details.append(Self.accountDetail(account, quota: quota, message: snapshot.statuses[id]?.message, credit: credit, grok: grok, work: work,
                                              now: now, connected: connected, canConnect: canConnect))
        }
        rows["grokBot"] = Row(id: "grokBot", title: "Grok Bot", value: grok.value, status: grok.overviewStatus,
                              remaining: grok.remaining, stale: grok.remaining != nil && grok.status?.isStale(at: now) == true,
                              observedAt: grok.reading?.observedAt.timeIntervalSince1970)
        pins = preferences.enabled.compactMap { pinRows[$0] }
        let pinnedAccounts = preferences.enabled.filter { AccountID(rawValue: $0) != nil }
        let accounts = pinnedAccounts + AccountID.allCases.map(\.rawValue).filter { !pinnedAccounts.contains($0) }
        overview = (accounts.flatMap { $0 == "grok" ? [$0, "grokBot"] : [$0] } + ["openRouter"]).compactMap { rows[$0] }
        self.details = details
        history = [7, 30].flatMap { days in ([nil] + selectedHosts.map(Optional.some)).compactMap { host in
            snapshot.historyReport(host: host, days: days, at: now).map { Self.report($0, now: now, hosts: selectedHosts) }
        } }
        billing = BillingID.allCases.map { Self.provider($0, snapshot: snapshot, now: now) }
    }
}

package extension AccountPresentation {
    var pinValue: String {
        if expired { return "Reset" }
        if let remaining { return Display.percent(remaining) }
        guard window == nil else { return "—" }
        switch reading?.state {
        case .unlimited: return "∞"
        case .observed where hasObservation: return "Seen"
        case .disconnected: return "Off"
        default: return "—"
        }
    }
}
