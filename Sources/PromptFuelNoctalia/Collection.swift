import Foundation
import PromptFuelCore

private extension LinuxBillingBinding {
    var collectionAccess: CollectionBillingAccess {
        switch self {
        case .verified(let revision): return .verified(revision)
        case .absent: return .absent
        case .unavailable, .unreadable: return .unavailable
        }
    }

    var explanation: String? {
        switch self {
        case .unavailable: return BillingCredentials.lockedMessage
        case .unreadable: return "The saved billing item could not be verified."
        case .verified, .absent: return nil
        }
    }
}

@MainActor
final class NoctaliaCollection {
    enum Notice: String { case change, refresh }
    var onChange: ((Notice) -> Void)?

    private struct DisplayScope: Equatable {
        let owners: [AccountID: String]
        let states: [AccountID: ReadingState]
        let credits: [AccountID: String]
        let dashboard: String?
        let connected: Set<AccountID>
        let billing: [BillingID: String]
        let metrics: [BillingID: Set<BillingMetric>]

        init(_ snapshot: AppSnapshot, connected: Set<AccountID>, claude: ResetCreditReading?) {
            owners = snapshot.accounts.compactMapValues(\.identity)
            states = snapshot.accounts.mapValues(\.state).filter { $0.value != .unavailable && $0.value != .disconnected }
            var credits = (snapshot.codexResetCredits ?? [:]).mapValues(\.identity)
            if connected.contains(.claudeWork) { credits[.claudeWork] = claude?.identity }
            self.credits = credits
            dashboard = snapshot.cursorBotAllowance?.identity
            self.connected = connected
            billing = (snapshot.billingRevisions ?? [:]).filter { snapshot.billing[$0.key] != nil }
            metrics = snapshot.billing.mapValues { reading in
                Set(BillingMetric.allCases.filter { reading.observation(for: $0).state != .unavailable })
            }
        }
        func covers(_ shown: DisplayScope) -> Bool {
            shown.owners.allSatisfy { owners[$0.key] == $0.value } &&
                shown.states.allSatisfy { states[$0.key] == $0.value } &&
                shown.credits.allSatisfy { credits[$0.key] == $0.value } &&
                (shown.dashboard == nil || dashboard == shown.dashboard) && connected.isSuperset(of: shown.connected) &&
                shown.billing.allSatisfy { billing[$0.key] == $0.value } &&
                shown.metrics.allSatisfy { metrics[$0.key]?.isSuperset(of: $0.value) == true }
        }
    }

    private var displayedScope: DisplayScope?
    private var pendingMutation: Task<Void, Never>?
    private var changePending = false
    private var suspended = false

    private var model: CollectionController?
    private let quota = QuotaCollector()
    private var preferences = NoctaliaPreferences()
    private var budgetAtStart: Double?
    private var stopped = false
    private var changeNotice: Task<Void, Never>?
    private var access = [BillingID: LinuxBillingBinding]()
    private var checking: Task<Void, Never>?
    private var checkID = 0
    private var editing = Set<BillingID>()

    func start() async -> Bool {
        guard !stopped, model == nil, let saved = try? NoctaliaPreferences.load() else { return false }
        preferences = saved
        budgetAtStart = saved.budgetUSD
        let model = CollectionController(quota: quota, historyHosts: saved.historyHosts, billingAccess: { [weak self] in
            self?.access[$0]?.collectionAccess ?? .unavailable
        })
        self.model = model
        model.onStateChange = { [weak self] in self?.notify() }
        model.start()
        await model.waitForInitialLoad()
        guard !stopped, model.loadState == .ready else { return false }
        beginBillingCheck(BillingID.allCases)
        return true
    }

    func stop() async {
        stopped = true
        pendingMutation?.cancel()
        changeNotice?.cancel()
        model?.onStateChange = nil
        checking?.cancel()
        await model?.flush()
    }

    private func notify() {
        guard !stopped, !suspended else { return }
        changePending = true
        guard pendingMutation == nil else { return }
        pendingMutation = Task { [weak self] in
            guard let self else { return }
            pendingMutation = nil
            guard !stopped, !suspended, let model, model.loadState == .ready else { return }
            // The controller publishes before mutation. Revoke known losses before awaiting any external check.
            if let shown = displayedScope,
               !DisplayScope(model.snapshot, connected: shown.connected, claude: model.claudeResetCredits).covers(shown) {
                invalidateDisplay()
            }
            verifyChange()
        }
    }

    private func verifyChange() {
        guard changeNotice == nil else { return }
        changeNotice = Task { [weak self] in
            guard let self else { return }
            defer { changeNotice = nil }
            repeat {
                await Task.yield()
                changePending = false
                guard !stopped, !suspended, let model, model.loadState == .ready else { return }
                do {
                    let (snapshot, connected) = try await verifiedState(model)
                    guard !suspended, !stopped else { return }
                    let scope = DisplayScope(snapshot, connected: connected, claude: model.claudeResetCredits)
                    if let shown = displayedScope, scope.covers(shown) {
                        if !changePending { onChange?(.refresh) }
                    } else {
                        invalidateDisplay()
                    }
                } catch {
                    if !suspended && !stopped { invalidateDisplay() }
                }
            } while changePending
        }
    }

    private func invalidateDisplay() {
        displayedScope = nil
        onChange?(.change)
    }

    private func beginBillingCheck(_ providers: [BillingID]) {
        let providers = providers.filter { !editing.contains($0) }
        guard !stopped, !providers.isEmpty, checking == nil else { return }
        let id = checkID
        checking = Task { [weak self] in
            let verified = await Task.detached(priority: .utility) {
                providers.map { ($0, BillingCredentials.binding($0)) }
            }.value
            guard let self, !stopped, checkID == id else { return }
            checking = nil
            for (provider, value) in verified where !editing.contains(provider) && access[provider] != value {
                if case .verified = access[provider] { invalidateDisplay() }
                access[provider] = value
                model?.reconcileBilling(provider)
                notify()
            }
        }
    }

    private func verifiedState(_ model: CollectionController) async throws -> (AppSnapshot, Set<AccountID>) {
        let configured = BillingID.allCases.filter { model.snapshot.billingRevisions?[$0] != nil }
        beginBillingCheck(configured)
        let probe = checkID
        if !configured.isEmpty {
            // A stalled keyring must not prevent the quota bar or history from opening.
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(1))
            while checking != nil && checkID == probe && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        let checkedAccess = checking == nil && probe == checkID ? access : [:]
        let beforeCheck = model.snapshot
        let verified = await quota.restoringQuotaAccounts(in: beforeCheck)
        try Task.checkCancellation()
        guard !stopped else { throw WireFailure.unavailable }
        // Other sources can finish while the owner check runs. Reuse only its verified account rows.
        var snapshot = model.snapshot
        for slot in AccountID.allCases {
            let checked = verified.accounts[slot]
            if snapshot.accounts[slot] != beforeCheck.accounts[slot] {
                // A newer sample for the same proven owner is handled by the queued revision.
                guard let current = snapshot.accounts[slot], let checked, let owner = current.identity,
                      owner == checked.identity, current.state == checked.state else {
                    snapshot.accounts[slot] = nil
                    continue
                }
            }
            snapshot.accounts[slot] = checked
            if let status = verified.statuses[slot.rawValue] { snapshot.statuses[slot.rawValue] = status }
        }
        snapshot.hideUnverifiedBilling { provider in
            guard checkID == probe, !editing.contains(provider),
                  let checked = checkedAccess[provider], checked == access[provider] else { return .unavailable }
            return checked.collectionAccess
        }
        for provider in configured where checkID == probe && !editing.contains(provider) {
            if let reason = checkedAccess[provider]?.explanation {
                snapshot.statuses[provider.rawValue, default: SourceStatus()].message = reason
            }
        }
        var connected = Set<AccountID>()
        if ClaudeResetCredits().hasLocalGrant == true { connected.insert(.claudeWork) }
        if CursorBotDashboard().isConnected { connected.insert(.grok) } else { snapshot.cursorBotAllowance = nil }
        return (snapshot, connected)
    }

    func presentation() async throws -> Data {
        guard let model, model.loadState == .ready, !stopped else { throw WireFailure.unavailable }
        let (snapshot, connected) = try await verifiedState(model)
        let scope = DisplayScope(snapshot, connected: connected, claude: model.claudeResetCredits)
        if let displayedScope, !scope.covers(displayedScope) { invalidateDisplay() }
        displayedScope = scope
        var canConnect = Set<AccountID>()
        if model.canConnect(.claudeWork) { canConnect.insert(.claudeWork) }
        if model.canConnect(.grok), (try? CursorBotDashboard().verifiedIdentity()) != nil { canConnect.insert(.grok) }
        let display = NoctaliaDisplay(snapshot: snapshot, now: Date(), preferences: preferences.display,
                                      budgetUSD: budgetAtStart, hosts: model.historyHosts,
                                      claudeCredits: connected.contains(.claudeWork) ? model.claudeResetCredits : nil,
                                      connected: connected, canConnect: canConnect)
        return try JSONEncoder().encode(display)
    }

    func perform(_ args: [String]) async throws {
        guard let model, !stopped, model.loadState == .ready else { throw WireFailure.unavailable }
        switch args.first {
        case "opened" where args.count == 1: model.menuOpened()
        case "closed" where args.count == 1: return
        case "suspend" where args.count == 1:
            suspended = true
            model.suspend()
        case "resume" where args.count == 1:
            suspended = false
            model.resume()
        case "refresh" where args.count == 1:
            beginBillingCheck(BillingID.allCases)
            model.refresh()
        case "connect" where args.count == 2:
            guard let account = AccountID(rawValue: args[1]), model.canConnect(account) else { throw WireFailure.actionFailed }
            switch args[1] {
            case "claudeWork":
                model.connectClaude()
                guard model.connectingClaude else { throw WireFailure.actionFailed }
            case "grok":
                model.connectCursorBot()
                guard model.connectingCursorBot else { throw WireFailure.actionFailed }
            default: throw WireFailure.invalidRequest
            }
        case "disconnect" where args.count == 2:
            switch args[1] {
            case "claudeWork":
                invalidateDisplay()
                model.disconnectCredits(for: .claudeWork)
                try ClaudeResetCredits().disconnect()
            case "grok":
                invalidateDisplay()
                model.disconnectCredits(for: .grok)
                try CursorBotDashboard().disconnect()
            default: throw WireFailure.invalidRequest
            }
        case "billing" where args.count == 3:
            guard let provider = BillingID(rawValue: args[1]), ["set", "remove"].contains(args[2]) else {
                throw WireFailure.invalidRequest
            }
            try await editBilling(provider, remove: args[2] == "remove")
        default: try setPreference(args, model: model)
        }
    }

    private func editBilling(_ provider: BillingID, remove: Bool) async throws {
        guard editing.insert(provider).inserted else { throw WireFailure.actionFailed }
        checkID &+= 1
        checking?.cancel()
        checking = nil
        invalidateDisplay()
        access[provider] = .unavailable
        model?.reconcileBilling(provider)
        notify()
        defer {
            editing.remove(provider)
            // A background probe started by another client excludes this provider during its edit.
            checkID &+= 1
            checking?.cancel()
            checking = nil
            beginBillingCheck(BillingID.allCases)
        }
        if remove {
            try await Task.detached(priority: .userInitiated) { try BillingCredentials.remove(provider) }.value
        } else {
            try await BillingCredentials.edit(provider)
        }
    }

    private func setPreference(_ args: [String], model: CollectionController) throws {
        var next = preferences
        switch args.first {
        case "pin" where args.count == 3:
            guard ["on", "off"].contains(args[2]) else { throw WireFailure.invalidRequest }
            try next.setPin(args[1], enabled: args[2] == "on")
        case "window" where args.count == 3:
            guard let account = AccountID(rawValue: args[1]) else { throw WireFailure.invalidRequest }
            try next.setWindow(args[2] == "auto" ? nil : args[2], for: account, snapshot: model.snapshot)
        case "peer" where args.count == 3:
            guard let host = HostID(rawValue: args[1]) else { throw WireFailure.invalidRequest }
            try next.setPeer(host, alias: args[2] == "off" ? nil : args[2])
        case "budget" where args.count == 2:
            try next.setBudget(args[1])
        default: throw WireFailure.invalidRequest
        }
        try next.save()
        preferences = next
        notify()
    }
}
