import Foundation
#if canImport(Combine)
import Combine
#endif

public enum CollectionBillingAccess: Equatable, Sendable {
    case verified(String)
    case absent
    case unavailable

    var revision: String? {
        if case .verified(let revision) = self { return revision }
        return nil
    }
}

public extension AppSnapshot {
    mutating func hideUnverifiedBilling(using access: (BillingID) -> CollectionBillingAccess) {
        for provider in BillingID.allCases {
            guard case .verified(let revision) = access(provider), billingRevisions?[provider] == revision else {
                billing[provider] = nil
                continue
            }
        }
    }
}

@MainActor
open class CollectionController {
    public enum LoadState { case loading, ready, failed }
    public private(set) var loadState: LoadState = .loading { willSet { stateWillChange() } }
    #if canImport(Combine)
    @Published
    #endif
    public var snapshot: AppSnapshot = .empty { willSet { stateWillChange() } }
    public var now: Date = Date() { willSet { stateWillChange() } }
    public private(set) var cacheNotice: String? { willSet { stateWillChange() } }
    public private(set) var connectingCursorBot: Bool = false { willSet { stateWillChange() } }
    public private(set) var cursorBotConnectionNotice: String? { willSet { stateWillChange() } }
    public var claudeResetCredits: ResetCreditReading? { willSet { stateWillChange() } }
    public private(set) var connectingClaude: Bool = false { willSet { stateWillChange() } }
    public private(set) var claudeConnectionNotice: String? { willSet { stateWillChange() } }
    private let quota: QuotaCollector
    private let cursorBot: CursorBotDashboard
    private let readClaudeCredits: (Bool) async throws -> ResetCreditReading
    private let makeTestEngine: (([String:SourceStatus]) -> RefreshEngine)?
    private let offline: Bool
    private let defaults: UserDefaults
    private let billingAccess: (BillingID) -> CollectionBillingAccess
    private let store: SnapshotStore
    private let history: HistoryCollector
    public var historyHosts: [HostID] { history.hosts.enabled }
    private var engine: RefreshEngine?
    private var loadTask: Task<Void, Never>?
    private var active = false
    private var loaded: Bool { loadState == .ready }
    private var sleeping = false
    private var openedDuringLoad = false
    private var refreshDuringLoad = false
    private var clockTimer: Task<Void, Never>?
    private var writeSequence: UInt64 = 0
    private var historyGeneration: UInt64 = 0
    private var offlineHistory: (reports: [HistoryReport], week: WorkAntigravityWeek?)?

    public init(offline: Bool = false, fixtureDirectory: URL? = nil, fixtureDefaults: UserDefaults? = nil,
         uiFixture: AppSnapshot? = nil, quota: QuotaCollector? = nil,
         historyHosts: HistoryHosts? = nil, billingAccess: ((BillingID) -> CollectionBillingAccess)? = nil,
         readClaudeCredits: @escaping (Bool) async throws -> ResetCreditReading = {
             try await ClaudeResetCredits().read(now: Date(), interactive: $0)
         },
         makeTestEngine: (([String:SourceStatus]) -> RefreshEngine)? = nil) {
        self.offline = offline
        cursorBot = fixtureDirectory.map(CursorBotDashboard.offline(in:)) ?? CursorBotDashboard()
        self.quota = quota ?? fixtureDirectory.map { QuotaCollector(home: $0, bindingDirectory: $0.appendingPathComponent("QuotaIdentities")) } ?? QuotaCollector()
        self.makeTestEngine = makeTestEngine
        self.readClaudeCredits = readClaudeCredits
        let defaults = fixtureDefaults ?? (Bundle.main.bundleIdentifier == PromptFuelPaths.identifier ? .standard : (UserDefaults(suiteName: PromptFuelPaths.identifier) ?? .standard))
        self.defaults = defaults
        self.billingAccess = billingAccess ?? { provider in
            defaults.string(forKey: "billingRevision." + provider.rawValue).map(CollectionBillingAccess.verified) ?? .absent
        }
        let support = fixtureDirectory ?? PromptFuelPaths.supportDirectory
        store = SnapshotStore(directory: support)
        let hosts = historyHosts ?? HistoryHosts(peer1: defaults.string(forKey: "historyPeer1"), peer2: defaults.string(forKey: "historyPeer2"))
        history = HistoryCollector(directory: support.appendingPathComponent("History", isDirectory: true), hosts: hosts,
                                   ratesFile: fixtureDirectory?.appendingPathComponent(".t3/userdata/usage-model-rates.json"))
        if offline, let uiFixture {
            snapshot = uiFixture
            loadState = .ready
        }
    }

    public var onStateChange: (() -> Void)?
    open func stateWillChange() { onStateChange?() }
    open func didLoad(collecting: Bool) {}

    public func start() {
        guard !active else { return }
        active = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                var saved = try await store.load()
                history.hosts.bind(&saved)
                saved = await quota.restoringQuotaAccounts(in: saved)
                saved = await quota.restoringCodexCredits(in: saved, now: Date())
                saved = cursorBot.restoringAllowance(in: saved)
                guard active, !Task.isCancelled else { return }
                for provider in BillingID.allCases {
                    let access = billingAccess(provider)
                    if access != .unavailable { saved.bindBilling(provider, to: access.revision) }
                }
                let notice = await store.recoveryNotice
                guard active, !Task.isCancelled else { return }
                let asOf = Date()
                if offline {
                    // A clock correction can return to a previous date while the app is still offline.
                    offlineHistory = (saved.history, saved.workAntigravityWeek)
                    saved.history = await history.reports(now: asOf, offlineFallback: saved.history)
                    saved.workAntigravityWeek = await history.cachedWorkWeekForDisplay(now: asOf, offlineFallback: offlineHistory?.week)
                } else if let week = saved.workAntigravityWeek, week.start <= asOf, asOf < week.end {
                    if (!week.hasClockHistory && week.coverage.count > 1) ||
                        (week.reading(at: asOf) == nil && !week.futureHostTimes(at: asOf).isEmpty) {
                        saved.workAntigravityWeek = await history.cachedWorkWeekForDisplay(now: asOf) ?? week
                    }
                }
                guard active, !Task.isCancelled else { return }
                snapshot = saved
                cacheNotice = notice
                loadState = .ready
            } catch {
                guard active, !Task.isCancelled else { return }
                cacheNotice = "Saved refresh state is unreadable. Collection is paused. Preserve the PromptFuel Application Support folder before repairing the cache."
                loadState = .failed
                return
            }
            guard active, !Task.isCancelled else { return }
            didLoad(collecting: !offline)
            updateClock()
            if !offline { startCollection() }
        }
    }

    public func waitForInitialLoad() async { await loadTask?.value }

    private func startCollection() {
        let scheduler = makeTestEngine?(snapshot.statuses) ?? RefreshEngine(statuses: snapshot.statuses)
        engine = scheduler
        registerQuotaSources(in: scheduler)
        if makeTestEngine == nil { registerOtherSources(in: scheduler) }
        observeResults(from: scheduler)
        publishHistory()
        scheduler.start()
        if sleeping { scheduler.sleep() }
        if openedDuringLoad { scheduler.menuOpened() }
        if refreshDuringLoad { scheduler.refresh() }
        openedDuringLoad = false
        refreshDuringLoad = false
    }

    private func registerQuotaSources(in scheduler: RefreshEngine) {
        let quota = self.quota
        for account in [AccountID.codexPersonal, .codexWork] {
            guard let key = account.resetCreditSourceKey else { continue }
            scheduler.register(key, kind: .quota) { [weak self] in
                let previous = self?.snapshot.codexResetCredits?[account]
                return .codexResetCredits(account, try await quota.readCodexCredits(account, now: Date(), previous: previous))
            }
        }
        scheduler.register(ClaudeResetCredits.sourceKey, kind: .quota) { [readClaudeCredits] in
            .claudeResetCredits(try await readClaudeCredits(false))
        }
        for account in AccountID.allCases {
            scheduler.register(account.rawValue, kind: .quota) { [weak self] in
                let previous = self?.snapshot.accounts[account]
                return .account(try await quota.read(account, now: Date(), previous: previous))
            }
        }
    }

    private func registerOtherSources(in scheduler: RefreshEngine) {
        let billing = BillingCollector()
        let cursorBot = self.cursorBot
        let history = self.history
        scheduler.register("cursorBotAllowance", kind: .quota) {
            .cursorBot(try await cursorBot.read(now: Date()))
        }
        for provider in BillingID.allCases {
            scheduler.register(provider.rawValue, kind: .billing) { [weak self] in
                guard let revision = self?.revision(for: provider) else { throw CancellationError() }
                return .billing(try await billing.read(provider, now: Date()) { [weak self] denied in
                    guard let self, active, snapshot.revokeBilling(denied, for: provider, revision: revision) else { return }
                    save()
                })
            }
            if revision(for: provider) == nil { scheduler.setEnabled(false, for: provider.rawValue) }
        }
        for host in history.hosts.enabled {
            scheduler.register(host.rawValue, kind: .host) {
                try await history.refresh(host: host, now: Date())
                return .history(await history.lastSuccess(host: host))
            }
        }
    }

    private func observeResults(from scheduler: RefreshEngine) {
        scheduler.onResult = { [weak self, weak scheduler] key, result in
            guard let self, let scheduler else { return }
            switch result {
            case .account(let reading) where reading.account.rawValue == key:
                let previousOwner = snapshot.accounts[reading.account]?.identity
                snapshot.accounts[reading.account] = reading
                if reading.account == .claudeWork {
                    if let owner = reading.identity, reading.state != .disconnected {
                        if previousOwner.map({ $0 != owner }) == true || claudeResetCredits.map({ $0.identity != owner }) == true {
                            claudeResetCredits = nil
                            scheduler.invalidateClaudeCredits()
                        }
                        scheduler.claudeBindingAvailable()
                    } else {
                        claudeResetCredits = nil
                        claudeConnectionNotice = nil
                        scheduler.invalidateClaudeCredits()
                    }
                } else if (reading.account == .codexPersonal || reading.account == .codexWork),
                          let key = reading.account.resetCreditSourceKey,
                          (reading.identity == nil || reading.state == .disconnected || previousOwner != nil && previousOwner != reading.identity ||
                           snapshot.codexResetCredits?[reading.account].map({ $0.identity != reading.identity }) == true) {
                    snapshot.codexResetCredits?[reading.account] = nil
                    scheduler.invalidate(key)
                }
            case .claudeResetCredits(let reading) where key == ClaudeResetCredits.sourceKey:
                claudeConnectionNotice = nil
                if snapshot.accounts[.claudeWork]?.state == .disconnected { return }
                if let owner = snapshot.accounts[.claudeWork]?.identity, owner != reading.identity { return }
                claudeResetCredits = reading
            case .codexResetCredits(let account, let reading) where account.resetCreditSourceKey == key:
                guard account == .codexPersonal || account == .codexWork else { return }
                if let reading, let quota = snapshot.accounts[account],
                   quota.state == .disconnected || quota.identity.map({ $0 != reading.identity }) == true { return }
                var values = snapshot.codexResetCredits ?? [:]
                values[account] = reading
                snapshot.codexResetCredits = values
            case .billing(let reading) where reading.provider.rawValue == key:
                guard let current = revision(for: reading.provider) else { return }
                let previous = snapshot.billingRevisions?[reading.provider] == current ? snapshot.billing[reading.provider] : nil
                snapshot.billing[reading.provider] = reading.mergingLastGood(previous, at: Date())
                var revisions = snapshot.billingRevisions ?? [:]
                revisions[reading.provider] = current
                snapshot.billingRevisions = revisions
            case .history: publishHistory()
            case .cursorBot(let allowance) where key == "cursorBotAllowance":
                snapshot.cursorBotAllowance = allowance
                cursorBotConnectionNotice = nil
            default: break
            }
        }
        scheduler.onFailure = { [weak self, weak scheduler] key, error in
            guard let self else { return }
            if key == "cursorBotAllowance" { cursorBotConnectionNotice = nil }
            if key == ClaudeResetCredits.sourceKey, ClaudeResetCredits.needsPermission((error as? SourceFailure)?.errorDescription) {
                claudeResetCredits = nil
            }
            if let failure = error as? SourceFailure, failure.invalidatesIdentity {
                if key == ClaudeResetCredits.sourceKey || key == AccountID.claudeWork.rawValue {
                    claudeResetCredits = nil
                    if key == AccountID.claudeWork.rawValue { scheduler?.invalidateClaudeCredits() }
                }
                for account in [AccountID.codexPersonal, .codexWork] where key == account.resetCreditSourceKey || key == account.rawValue {
                    snapshot.codexResetCredits?[account] = nil
                    if key == account.rawValue, let creditKey = account.resetCreditSourceKey { scheduler?.invalidate(creditKey) }
                }
                if key == "cursorBotAllowance" { snapshot.cursorBotAllowance = nil }
                if let provider = BillingID(rawValue: key) { snapshot.billing.removeValue(forKey: provider) }
                if let account = AccountID(rawValue: key) {
                    snapshot.accounts[account] = AccountReading(account: account, state: .unavailable,
                                                                source: "Account verification", note: failure.errorDescription)
                }
            }
            if HostID(rawValue: key) != nil { publishHistory() }
        }
        scheduler.onStatus = { [weak self] statuses in
            guard let self else { return }
            snapshot.statuses = statuses
            if !sleeping { updateClock() }
            save()
        }
    }

    private func publishHistory(at asOf: Date = Date()) {
        historyGeneration &+= 1
        let generation = historyGeneration
        Task { [weak self] in
            guard let self else { return }
            let reports = await history.reports(now: asOf, offlineFallback: offlineHistory?.reports ?? [])
            let week = await history.cachedWorkWeekForDisplay(now: asOf, offlineFallback: offlineHistory?.week)
            guard active, generation == historyGeneration else { return }
            snapshot.history = reports
            snapshot.workAntigravityWeek = week
            save()
        }
    }

    private func save() {
        guard active, loaded, !offline else { return }
        writeSequence &+= 1
        let value = snapshot
        let sequence = writeSequence
        Task { [weak self, store] in
            do {
                try await store.save(value, sequence: sequence)
                if self?.writeSequence == sequence, self?.cacheNotice == "Readings could not be saved on this Mac." {
                    self?.cacheNotice = nil
                }
            }
            catch { self?.cacheNotice = "Readings could not be saved on this Mac." }
        }
    }

    public func advanceDisplayClock(to date: Date = Date(), systemChanged: Bool = false) {
        let previous = now
        now = date
        if date < previous || systemChanged ||
            Int(previous.timeIntervalSince1970 / 86400) != Int(date.timeIntervalSince1970 / 86400) ||
            WorkAntigravityWeek.window(containing: previous).start != WorkAntigravityWeek.window(containing: date).start {
            publishHistory(at: date)
        }
        if active, !sleeping { armDisplayTimer() }
    }

    private func updateClock(systemChanged: Bool = false) {
        advanceDisplayClock(systemChanged: systemChanged)
    }

    private func armDisplayTimer() {
        clockTimer?.cancel()
        let minute = floor(now.timeIntervalSince1970 / 60 + 1) * 60
        let boundaries = snapshot.accounts.values.flatMap { $0.windows.compactMap(\.reset) }
            + snapshot.statuses.values.compactMap(\.staleAfter)
            + [snapshot.cursorBotAllowance?.reset, snapshot.cursorBotAllowance?.trialExpiresAt].compactMap { $0 }
            + (snapshot.workAntigravityWeek?.futureHostTimes(at: now) ?? [])
        let credits = [AccountID.claudeWork, .codexPersonal, .codexWork]
            .compactMap { resetCredits(for: $0)?.inventory.nextExpiry(after: now) }
        let next = (boundaries + credits).filter { $0 > now }.min()?.timeIntervalSince1970 ?? minute
        let delay = max(0.02, min(minute, next) - now.timeIntervalSince1970)
        clockTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, active, !sleeping else { return }
            updateClock()
        }
    }

    public func systemClockChanged() {
        updateClock(systemChanged: true)
        engine?.clockChanged()
    }

    public func suspend() {
        sleeping = true
        connectingCursorBot = false
        connectingClaude = false
        claudeConnectionNotice = nil
        engine?.sleep()
        clockTimer?.cancel()
    }

    public func resume() {
        sleeping = false
        updateClock()
        engine?.wake()
    }

    public func menuOpened() {
        if let engine { engine.menuOpened() } else { openedDuringLoad = true }
    }

    public func resetCredits(for account: AccountID) -> ResetCreditReading? {
        guard let key = account.resetCreditSourceKey else { return nil }
        var reading = account == .claudeWork ? claudeResetCredits : snapshot.codexResetCredits?[account]
        if snapshot.statuses[key]?.isStale(at: now) == true { reading?.cached = true }
        return reading
    }

    public func canConnect(_ account: AccountID) -> Bool {
        switch account {
        case .claudeWork:
            #if os(Linux)
            guard ClaudeResetCredits().hasLocalGrant == false else { return false }
            return engine?.canConnect(ClaudeResetCredits.sourceKey, missingBoundGrant: true) == true
            #else
            return engine?.canConnect(ClaudeResetCredits.sourceKey) == true
            #endif
        case .grok: return engine?.canConnect("cursorBotAllowance") == true
        default: return false
        }
    }

    public func connectClaude() {
        guard !connectingClaude else { return }
        guard !offline, let engine else {
            claudeConnectionNotice = "Open PromptFuel online to connect Claude."
            return
        }
        #if os(Linux)
        guard canConnect(.claudeWork) else { return }
        let missingBoundGrant = true
        #else
        let missingBoundGrant = false
        #endif
        claudeConnectionNotice = nil
        connectingClaude = true
        let started = engine.connectClaude(missingBoundGrant: missingBoundGrant) { [weak self, readClaudeCredits] in
            defer { self?.connectingClaude = false }
            do {
                return .claudeResetCredits(try await readClaudeCredits(true))
            } catch {
                if !Task.isCancelled {
                    let reason = (error as? SourceFailure)?.errorDescription
                    if reason == ClaudeResetCredits.permissionNeeded {
                        self?.claudeConnectionNotice = "Keychain access was not granted."
                    } else if ClaudeResetCredits.needsPermission(reason) {
                        self?.claudeConnectionNotice = "Connection canceled."
                    } else {
                        self?.claudeConnectionNotice = "Couldn’t load reset credits. Open Claude Work for details."
                    }
                }
                throw error
            }
        }
        if !started {
            connectingClaude = false
            if ClaudeResetCredits.needsPermission(snapshot.statuses[ClaudeResetCredits.sourceKey]?.message) {
                claudeConnectionNotice = "A Claude credit check is already in progress."
            }
        }
    }

    public func connectCursorBot() {
        guard !offline, !connectingCursorBot, let engine else { return }
        connectingCursorBot = true
        cursorBotConnectionNotice = nil
        let started = engine.connectCursorBot { [weak self, cursorBot] in
            defer { self?.connectingCursorBot = false }
            return .cursorBot(try await cursorBot.readWithPermission(now: Date()))
        }
        if !started {
            connectingCursorBot = false
            cursorBotConnectionNotice = "A dashboard check is pending. Try again after it finishes."
        }
    }
    public func refresh() {
        if let engine { engine.refresh() } else { refreshDuringLoad = true }
    }

    private func revision(for provider: BillingID) -> String? {
        billingAccess(provider).revision
    }

    #if os(macOS)
    public func setCredential(_ key: String, for provider: BillingID) throws {
        guard loaded, !offline else { throw SourceFailure.unavailable("Billing setup requires the saved refresh state.") }
        try BillingCredentials.save(key, for: provider)
        defaults.set(UUID().uuidString, forKey: "billingRevision." + provider.rawValue)
        clearBilling(provider, enabled: true)
    }

    public func removeCredential(_ provider: BillingID) throws {
        guard loaded, !offline else { throw SourceFailure.unavailable("Billing setup requires the saved refresh state.") }
        try BillingCredentials.remove(provider)
        defaults.removeObject(forKey: "billingRevision." + provider.rawValue)
        clearBilling(provider, enabled: false)
    }

    #endif

    public func reconcileBilling(_ provider: BillingID) {
        guard loaded else { return }
        let access = billingAccess(provider)
        guard access != .unavailable else {
            engine?.setEnabled(false, for: provider.rawValue)
            return
        }
        let revision = access.revision
        if snapshot.billingRevisions?[provider] != revision ||
            (revision == nil && (snapshot.billing[provider] != nil || snapshot.statuses[provider.rawValue] != nil)) {
            clearBilling(provider, enabled: revision != nil)
        } else {
            engine?.setEnabled(revision != nil, for: provider.rawValue)
        }
    }

    public func disconnectCredits(for account: AccountID) {
        switch account {
        case .claudeWork:
            engine?.invalidateClaudeCredits()
            claudeResetCredits = nil
            claudeConnectionNotice = nil
            if snapshot.accounts[.claudeWork]?.identity != nil { engine?.claudeBindingAvailable() }
        case .grok:
            engine?.invalidate("cursorBotAllowance")
            snapshot.cursorBotAllowance = nil
            cursorBotConnectionNotice = nil
        default: return
        }
        save()
    }

    private func clearBilling(_ provider: BillingID, enabled: Bool) {
        snapshot.bindBilling(provider, to: revision(for: provider))
        if !enabled { engine?.setEnabled(false, for: provider.rawValue) }
        engine?.invalidate(provider.rawValue)
        if enabled { engine?.setEnabled(true, for: provider.rawValue) }
        save()
    }

    public func flush() async {
        stop()
        await flushSavedReadings()
    }

    public func flushSavedReadings() async {
        guard loaded, !offline else { return }
        writeSequence &+= 1
        do { try await store.save(snapshot, sequence: writeSequence) }
        catch { cacheNotice = "The last readings could not be saved." }
    }

    open func stop() {
        active = false
        claudeResetCredits = nil
        connectingClaude = false
        claudeConnectionNotice = nil
        loadTask?.cancel()
        engine?.stop()
        engine = nil
        clockTimer?.cancel()
    }
}
