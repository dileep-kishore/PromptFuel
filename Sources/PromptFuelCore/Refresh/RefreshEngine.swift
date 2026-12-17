import Foundation

public enum RefreshKind: Sendable { case quota, billing, host }

/// Each source owns a request and retry clock. The menu records demand and consumes published snapshots.
@MainActor
public final class RefreshEngine {
    public typealias Job = () async throws -> RefreshResult
    public var onStatus: (([String: SourceStatus]) -> Void)?
    public var onResult: ((String, RefreshResult) -> Void)?
    public var onFailure: ((String, Error) -> Void)?
    public private(set) var statuses: [String: SourceStatus]

    private struct Source {
        var kind: RefreshKind
        var job: Job
        var enabled = true
        var credentialGeneration = UUID()
        var failures = 0
        var completedAt: Date?
        var credentialRetryAt: Date?
        var spread: Double
    }

    private enum Phase { case stopped, running, sleeping }
    private enum ClaudeBindingCheck { case idle, awaitingBinding, verifiedDuringRead }
    private var claudeBindingCheck = ClaudeBindingCheck.idle
    private var phase = Phase.stopped
    private var sources: [String: Source] = [:]
    private var running: [String: Task<Void, Never>] = [:]
    private var hostSlots: Set<String> = []
    private static let keychainRetryDelay: TimeInterval = 5
    private var lastMenuOpenAt: Date?
    private var pendingManual = false
    // A manual press rescans every idle history host, skipping the hourly floor; hosts over the slot cap stay queued.
    private var pendingManualHosts: Set<String> = []
    private var queued: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private let clock: () -> Date
    private let jitter: () -> Double
    private let constrained: () -> Bool

    public init(
        statuses: [String: SourceStatus] = [:],
        clock: @escaping () -> Date = Date.init,
        jitter: @escaping () -> Double = { Double.random(in: 0...1) },
        constrained: @escaping () -> Bool = {
#if os(Linux)
            return LinuxPowerState.isConstrained()
#else
            let process = ProcessInfo.processInfo
            return process.isLowPowerModeEnabled || process.thermalState == .critical || process.thermalState == .serious
#endif
        }
    ) {
        self.statuses = statuses
        self.clock = clock
        self.jitter = jitter
        self.constrained = constrained
    }

    public func register(_ key: String, kind: RefreshKind, job: @escaping Job) {
        if var source = sources[key] {
            source.kind = kind
            source.job = job
            sources[key] = source
            running[key]?.cancel()
        } else {
            sources[key] = Source(kind: kind, job: job, spread: jitter())
        }
        requestEvaluation()
    }

    public func setEnabled(_ enabled: Bool, for key: String) {
        guard var source = sources[key], source.enabled != enabled else { return }
        source.enabled = enabled
        sources[key] = source
        if !enabled {
            running[key]?.cancel()
            pendingManualHosts.remove(key)
        }
        requestEvaluation()
    }

    /// Forget an explicitly replaced credential's deadlines and discard any late response from that identity.
    public func invalidate(_ key: String) {
        guard var source = sources[key] else { return }
        source.credentialGeneration = UUID()
        source.completedAt = nil
        source.credentialRetryAt = nil
        source.failures = 0
        sources[key] = source
        running[key]?.cancel()
        statuses.removeValue(forKey: key)
        onStatus?(statuses)
        requestEvaluation()
    }

    public func invalidateClaudeCredits() {
        let key = ClaudeResetCredits.sourceKey
        guard var source = sources[key] else { return }
        claudeBindingCheck = .idle
        source.enabled = false
        source.credentialGeneration = UUID()
        source.completedAt = nil
        source.credentialRetryAt = nil
        source.failures = 0
        sources[key] = source
        running[key]?.cancel()
        let hold = statuses[key]?.claudeServerHoldOnly()
        let retained = (hold?.retryAt ?? .distantPast) > clock() ? hold : nil
        if statuses[key] != retained {
            statuses[key] = retained
            onStatus?(statuses)
        }
        requestEvaluation()
    }

    public func start() {
        guard phase == .stopped else { return }
        phase = .running
        requestEvaluation()
    }

    public func sleep() {
        guard phase == .running else { return }
        phase = .sleeping
        pendingManualHosts = []
        cancelWork()
    }

    public func wake() {
        guard phase != .stopped else { return }
        phase = .running
        requestEvaluation()
    }

    public func clockChanged() {
        requestEvaluation()
    }

    public func stop() {
        phase = .stopped
        pendingManualHosts = []
        cancelWork()
    }

    public func menuOpened() {
        lastMenuOpenAt = clock()
        requestEvaluation()
    }

    public func refresh() {
        guard phase == .running else { return }
        pendingManual = true
        pendingManualHosts.formUnion(sources.filter { $0.value.kind == .host && $0.value.enabled && running[$0.key] == nil }.keys)
        requestEvaluation()
    }

    public func connectCursorBot(using job: @escaping Job) -> Bool {
        connect("cursorBotAllowance", using: job)
    }

    public func connectClaude(missingBoundGrant: Bool = false, using job: @escaping Job) -> Bool {
        connect(ClaudeResetCredits.sourceKey, missingBoundGrant: missingBoundGrant, using: job)
    }

    public func claudeBindingAvailable() {
        let key = ClaudeResetCredits.sourceKey
        guard var source = sources[key] else { return }
        source.enabled = true
        if claudeBindingCheck == .awaitingBinding {
            source.completedAt = nil
            statuses[key] = statuses[key]?.claudeServerHoldOnly()
            onStatus?(statuses)
        }
        claudeBindingCheck = running[key] == nil ? .idle : .verifiedDuringRead
        sources[key] = source
        requestEvaluation()
    }

    private func needsPermission(_ key: String, message: String?) -> Bool {
        switch key {
        case "cursorBotAllowance": return CursorBotDashboard.needsPermission(message)
        case ClaudeResetCredits.sourceKey: return ClaudeResetCredits.needsPermission(message)
        default: return false
        }
    }

    func canConnect(_ key: String, missingBoundGrant: Bool = false) -> Bool {
        phase == .running && running[key] == nil && sources[key]?.enabled == true &&
            (needsPermission(key, message: statuses[key]?.message) || (missingBoundGrant && key == ClaudeResetCredits.sourceKey)) &&
            max(statuses[key]?.retryAt ?? .distantPast, statuses[key]?.serverRetryAt ?? .distantPast) <= clock()
    }

    private func connect(_ key: String, missingBoundGrant: Bool = false, using job: @escaping Job) -> Bool {
        guard canConnect(key, missingBoundGrant: missingBoundGrant), var source = sources[key] else { return false }
        source.job = job
        launch(key, source: source)
        return true
    }

    private func cancelWork() {
        queued?.cancel()
        queued = nil
        timer?.cancel()
        timer = nil
        pendingManual = false
        for task in running.values { task.cancel() }
    }

    private func requestEvaluation() {
        guard phase == .running, queued == nil else { return }
        queued = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.queued = nil
            self.evaluate()
        }
    }

    private func adaptiveQuotaDelay(at now: Date, lowPower: Bool) -> TimeInterval {
        AdaptiveRefreshPolicyCore.delay(now: now, lastMenuOpenAt: lastMenuOpenAt, lowPower: lowPower)
    }

    private func interval(for source: Source, quotaDelay: TimeInterval) -> TimeInterval {
        if source.kind != .quota { return 3600 + 120 * source.spread }
        return min(1800, max(120, quotaDelay * (0.975 + 0.05 * source.spread)))
    }

    private func nextDate(_ key: String, source: Source, interval: TimeInterval) -> Date {
        let status = statuses[key]
        if let retry = source.credentialRetryAt { return max(retry, status?.retryAt ?? .distantPast) }
        let last = [source.completedAt, status?.lastAttempt].compactMap { $0 }.max()
        let due = last?.addingTimeInterval(interval) ?? .distantPast
        return max(due, status?.retryAt ?? .distantPast)
    }

    private func evaluate() {
        guard phase == .running else { return }
        let now = clock()
        let manual = pendingManual
        pendingManual = false
        if let lastMenuOpenAt, lastMenuOpenAt > now { self.lastMenuOpenAt = now }
        let lowPower = constrained()
        let quotaDelay = adaptiveQuotaDelay(at: now, lowPower: lowPower)
        var earliest = lowPower ? nil : AdaptiveRefreshPolicyCore.nextMenuCadenceChange(after: now, lastMenuOpenAt: lastMenuOpenAt)
        var statusChanged = false
        for key in sources.keys.sorted() {
            guard var source = sources[key] else { continue }
            if let retry = source.credentialRetryAt, retry.timeIntervalSince(now) > Self.keychainRetryDelay {
                source.credentialRetryAt = now.addingTimeInterval(Self.keychainRetryDelay)
                sources[key] = source
            }
            if (source.completedAt ?? .distantPast) > now || (statuses[key]?.lastAttempt ?? .distantPast) > now {
                // Anchor the next interval to the corrected clock, including after relaunch.
                source.completedAt = nil
                sources[key] = source
                statuses[key, default: SourceStatus()].lastAttempt = now
                statusChanged = true
            }
            guard source.enabled else { continue }
            let scheduledInterval = interval(for: source, quotaDelay: quotaDelay)
            if source.kind == .quota, let status = statuses[key], status.message == nil, let observed = status.lastSuccess {
                let expiry = observed.addingTimeInterval(2 * scheduledInterval)
                if status.staleAfter != expiry {
                    statuses[key]?.staleAfter = expiry
                    statusChanged = true
                }
            }
            guard running[key] == nil else { continue }
            if source.kind == .host && hostSlots.count >= 2 { continue }
            if source.kind == .host, pendingManualHosts.remove(key) != nil {
                launch(key, source: source)
                continue
            }
            let floor: TimeInterval = source.kind == .quota ? 120 : 3600
            let due = nextDate(key, source: source, interval: manual ? floor : scheduledInterval)
            if due <= now {
                launch(key, source: source)
            } else {
                let scheduled = nextDate(key, source: source, interval: scheduledInterval)
                earliest = min(earliest ?? scheduled, scheduled)
            }
        }
        if statusChanged { onStatus?(statuses) }
        armTimer(for: earliest, now: now)
    }

    private func armTimer(for date: Date?, now: Date) {
        timer?.cancel()
        timer = nil
        guard let date else { return }
        // Re-evaluate wall-clock deadlines after clock corrections without scheduling an unbounded sleep.
        let delay = min(3600, max(0.1, date.timeIntervalSince(now)))
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.timer = nil
            self.requestEvaluation()
        }
    }

    private func launch(_ key: String, source: Source) {
        if source.kind == .host { hostSlots.insert(key) }
        if key == ClaudeResetCredits.sourceKey { claudeBindingCheck = .idle }
        running[key] = Task { [weak self] in
            let previousAttempt = self?.statuses[key]?.lastAttempt
            let result: Result<RefreshResult, Error>
            do {
                try Task.checkCancellation()
                guard self?.recordStart(key) == true else { throw CancellationError() }
                result = .success(try await source.job())
            } catch { result = .failure(error) }
            self?.finish(key, credential: source.credentialGeneration, previousAttempt: previousAttempt, result: result)
        }
    }

    private func recordStart(_ key: String) -> Bool {
        guard phase == .running else { return false }
        statuses[key, default: SourceStatus()].lastAttempt = clock()
        onStatus?(statuses)
        return true
    }

    // A wallet denial still needs publishing when the other billing read fails.
    private func schedulingOutcome(_ result: Result<RefreshResult, Error>) -> Result<RefreshResult, Error> {
        guard case .success(.billing(let reading)) = result, reading.observedAt == nil,
              let failed = reading.observations?.values.first(where: { $0.state == .transient }) else { return result }
        if let deadline = reading.retryAt { return .failure(SourceFailure.retryAfter(deadline)) }
        return .failure(SourceFailure.unavailable(failed.note ?? "Billing data could not be refreshed."))
    }

    private func finish(_ key: String, credential: UUID, previousAttempt: Date?, result: Result<RefreshResult, Error>) {
        running[key] = nil
        hostSlots.remove(key)
        defer { requestEvaluation() }
        guard var source = sources[key] else { return }
        let sameCredential = source.credentialGeneration == credential
        if sameCredential, case .failure(SourceFailure.credentialBusy) = result {
            // The provider request never started. Retry silently after the other Keychain query.
            source.credentialRetryAt = clock().addingTimeInterval(Self.keychainRetryDelay)
            sources[key] = source
            statuses[key]?.lastAttempt = previousAttempt
            if statuses[key] == SourceStatus() { statuses[key] = nil }
            onStatus?(statuses)
            return
        }
        guard sameCredential, !Task.isCancelled, source.enabled, phase == .running else {
            // A cleared Claude identity can still receive a server hold from its draining read.
            guard sameCredential || key == ClaudeResetCredits.sourceKey else { return }
            let hold: Date?
            switch result {
            case .failure(SourceFailure.retryAfter(let date)): hold = date
            case .success(.billing(let reading)): hold = reading.retryAt
            default: hold = nil
            }
            if let hold, hold > clock() {
                var status = statuses[key] ?? SourceStatus()
                status.retryAt = max(status.retryAt ?? .distantPast, hold)
                if key == ClaudeResetCredits.sourceKey {
                    status.serverRetryAt = max(status.serverRetryAt ?? .distantPast, hold)
                }
                if statuses[key] != status {
                    statuses[key] = status
                    onStatus?(statuses)
                }
            }
            return
        }
        let now = clock()
        var status = statuses[key] ?? SourceStatus()
        status.localProfileUnavailable = nil
        if key == ClaudeResetCredits.sourceKey { status.serverRetryAt = nil }
        source.completedAt = now
        source.credentialRetryAt = nil
        source.spread = jitter()
        switch schedulingOutcome(result) {
        case .success(let value):
            source.failures = 0
            status.message = nil
            status.retryAt = nil
            let observed: Date?
            switch value {
            case .account(let account):
                observed = account.observedAt
            case .billing(let billing):
                observed = billing.observedAt
                status.retryAt = billing.retryAt
            case .history(let committedAt):
                observed = committedAt
            case .cursorBot(let allowance):
                observed = allowance.observedAt
            case .claudeResetCredits(let credits):
                observed = credits.observedAt
            case .codexResetCredits(_, let credits):
                observed = credits?.observedAt
            }
            status.lastSuccess = observed
            status.staleAfter = observed?.addingTimeInterval(2 * interval(for: source, quotaDelay: adaptiveQuotaDelay(at: now, lowPower: constrained())))
        case .failure(let error):
            source.failures = min(6, source.failures + 1)
            let delay = min(3600, 120 * pow(2, Double(source.failures - 1))) * (1 + 0.05 * source.spread)
            status.retryAt = now.addingTimeInterval(delay)
            status.message = "Unable to refresh this source."
            if let failure = error as? SourceFailure {
                status.message = failure.errorDescription
                switch failure {
                case .retryAfter(let deadline):
                    status.retryAt = max(status.retryAt ?? now, deadline)
                    if key == ClaudeResetCredits.sourceKey { status.serverRetryAt = deadline }
                case .identityChanged: status.lastSuccess = nil; status.staleAfter = nil
                case .profileUnavailable, .claudeBindingPending:
                    status.localProfileUnavailable = true
                    status.lastSuccess = nil
                    status.staleAfter = nil
                    status.retryAt = nil
                    source.failures = 0
                    if case .claudeBindingPending = failure, key == ClaudeResetCredits.sourceKey {
                        if claudeBindingCheck == .verifiedDuringRead {
                            // The quota job enrolled while this local check was returning its missing-binding result.
                            source.completedAt = nil
                            status.lastAttempt = nil
                        }
                        claudeBindingCheck = .awaitingBinding
                    }
                case .unavailable(let reason) where needsPermission(key, message: reason):
                    // A denied local Keychain query made no provider request. A click can request consent immediately.
                    status.retryAt = nil
                    source.failures = 0
                case .unavailable, .timeout, .credentialBusy: break
                }
            }
            if let staleAfter = status.staleAfter { status.staleAfter = min(staleAfter, now) }
        }
        sources[key] = source
        statuses[key] = status
        switch result {
        case .success(let value): onResult?(key, value)
        case .failure(let error): onFailure?(key, error)
        }
        onStatus?(statuses)
    }
}
