import Foundation
import Testing
@testable import PromptFuelCore

@MainActor
@Suite struct RefreshPolicyTests {
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: Double) { now = now.addingTimeInterval(seconds) }
    }

    @MainActor private final class Gates {
        var waiting: [String: CheckedContinuation<Void, Never>] = [:]
        var starts: [String] = []

        func block(_ key: String) async {
            starts.append(key)
            await withCheckedContinuation { waiting[key] = $0 }
        }

        func release(_ key: String) { waiting.removeValue(forKey: key)?.resume() }
        func releaseAll() { for key in Array(waiting.keys) { release(key) } }
    }

    private func engine(_ clock: Clock, saved: [String: SourceStatus] = [:]) -> RefreshEngine {
        RefreshEngine(statuses: saved, clock: { clock.now }, jitter: { 0.5 }, constrained: { false })
    }

    private func account(_ at: Date) -> RefreshResult {
        .account(AccountReading(account: .claudeWork, state: .measured,
            windows: [QuotaWindow(label: "Weekly", remaining: 45)], observedAt: at, source: "Fixture"))
    }

    private func waitUntil(_ condition: @escaping () -> Bool, _ clue: String) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while !condition() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        try #require(condition(), Comment(rawValue: clue))
    }

    @Test func independentSourcesCoalesceAcrossMenuWakeAndManualRefresh() async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let gates = Gates()
        var published: [String] = []
        var skippedCount = 0
        let observation = clock.now.addingTimeInterval(-300)
        scheduler.register("slow", kind: .quota) {
            await gates.block("slow")
            return self.account(clock.now)
        }
        scheduler.register("ready", kind: .quota) { self.account(observation) }
        scheduler.register("off", kind: .quota) { skippedCount += 1; return self.account(clock.now) }
        scheduler.setEnabled(false, for: "off")
        scheduler.onResult = { key, _ in published.append(key) }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        scheduler.menuOpened()
        scheduler.wake()
        scheduler.refresh()
        #expect(published.isEmpty)
        #expect(gates.starts.isEmpty)
        try await waitUntil({ published == ["ready"] && gates.waiting.count == 1 }, "Fast provider must finish independently")
        #expect(scheduler.statuses["ready"]?.lastSuccess == observation)
        #expect(scheduler.statuses["ready"]?.staleAfter == observation.addingTimeInterval(240))
        scheduler.menuOpened()
        scheduler.refresh()
        gates.release("slow")
        try await waitUntil({ published.count == 2 }, "One result per enabled source")
        #expect(gates.starts == ["slow"])
        #expect(skippedCount == 0)
    }

    @Test(arguments: [false, true])
    func connectOnlyRetriesLocalPermissionFailure(claude: Bool) async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let key = claude ? ClaudeResetCredits.sourceKey : "cursorBotAllowance"
        let localDenial = claude ? ClaudeResetCredits.permissionNeeded :
            "Connect Cursor to allow PromptFuel to read the selected CLI sign-in in Keychain."
        func connect(_ engine: RefreshEngine, using job: @escaping RefreshEngine.Job) -> Bool {
            claude ? engine.connectClaude(using: job) : engine.connectCursorBot(using: job)
        }
        let deadline = clock.now.addingTimeInterval(7200)
        var prompts = 0
        let consent: RefreshEngine.Job = { prompts += 1; throw SourceFailure.retryAfter(deadline) }
        scheduler.register(key, kind: .quota) { throw SourceFailure.unavailable(localDenial) }
        defer { scheduler.stop() }
        scheduler.start()
        #expect(!connect(scheduler, using: consent))
        try await waitUntil({ scheduler.statuses[key]?.message == localDenial }, "Expected a local Keychain denial")
        #expect(connect(scheduler, using: consent))
        #expect(!connect(scheduler, using: consent))
        try await waitUntil({ scheduler.statuses[key]?.retryAt == deadline }, "The server hold must survive the explicit read")
        #expect(!connect(scheduler, using: consent))
        #expect(!scheduler.canConnect(key, missingBoundGrant: true))
        scheduler.refresh()
        #expect(prompts == 1)

        let recovery = engine(clock)
        recovery.register(key, kind: .quota) { throw SourceFailure.unavailable(localDenial) }
        defer { recovery.stop() }
        recovery.start()
        try await waitUntil({ recovery.statuses[key]?.message == localDenial }, "Expected local denial before consent")
        #expect(connect(recovery) { throw SourceFailure.timeout })
        try await waitUntil({ recovery.statuses[key]?.message == SourceFailure.timeout.errorDescription }, "Expected first network failure")
        #expect(recovery.statuses[key]?.retryAt == clock.now.addingTimeInterval(123))
        if claude {
            let local = engine(clock)
            local.register(key, kind: .quota) { throw SourceFailure.profileUnavailable("Claude Code version unavailable.") }
            defer { local.stop() }
            local.start()
            try await waitUntil({ local.statuses[key]?.localProfileUnavailable == true }, "Local version check must finish")
            #expect(local.canConnect(key, missingBoundGrant: true))
        }
    }

    @Test func testClaudeResetCreditsConsentDefersSiblingWithoutPublishingFailure() async throws {
        let clock = Clock(), gates = Gates()
        let claude = ClaudeResetCredits.sourceKey
        let prior = clock.now.addingTimeInterval(-8000)
        let saved = SourceStatus(lastSuccess: prior, lastAttempt: prior, staleAfter: prior.addingTimeInterval(7200))
        let scheduler = engine(clock, saved: ["billing": saved])
        let reading = ResetCreditReading(identity: "work", source: "Fixture", observedAt: clock.now,
                                         inventory: .aggregate(count: 2, nextExpiry: nil))
        var billingAttempts = 0, billingFailures = 0
        var received: [String] = []
        scheduler.onFailure = { key, _ in if key == "billing" { billingFailures += 1 } }
        scheduler.onResult = { key, _ in received.append(key) }
        scheduler.register(claude, kind: .quota) { throw SourceFailure.unavailable(ClaudeResetCredits.permissionNeeded) }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ ClaudeResetCredits.needsPermission(scheduler.statuses[claude]?.message) }, "Expected local consent")
        #expect(scheduler.connectClaude {
            await gates.block("dialog")
            return .claudeResetCredits(reading)
        })
        try await waitUntil({ gates.waiting["dialog"] != nil }, "User-initiated consent must be in flight")
        scheduler.register("billing", kind: .billing) {
            billingAttempts += 1
            if gates.waiting["dialog"] != nil { throw SourceFailure.credentialBusy }
            return .billing(BillingReading(provider: .openRouter, balanceUSD: 15, observedAt: clock.now))
        }
        try await waitUntil({ billingAttempts == 1 && scheduler.statuses["billing"] == saved }, "Sibling must retain its good status")
        clock.advance(-3600)
        scheduler.clockChanged()
        try await Task.sleep(for: .milliseconds(10))
        clock.advance(4)
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(billingAttempts == 1)
        gates.release("dialog")
        try await waitUntil({ received.contains(claude) }, "Consent must deliver the Claude inventory")
        #expect(scheduler.statuses[claude]?.lastSuccess == reading.observedAt)
        clock.advance(1)
        scheduler.clockChanged()
        try await waitUntil({ received.contains("billing") }, "Deferred billing must collect when the dialog closes")
        #expect(billingAttempts == 2)
        #expect(billingFailures == 0)
        #expect(scheduler.statuses["billing"]?.retryAt == nil)
        let codex = try #require(AccountID.codexPersonal.resetCreditSourceKey)
        let local = ResetCreditReading(identity: "personal", source: "T3", observedAt: prior,
                                       inventory: .aggregate(count: 0, nextExpiry: nil))
        scheduler.register(codex, kind: .quota) { .codexResetCredits(.codexPersonal, local) }
        try await waitUntil({ received.contains(codex) }, "Separate Codex credit observations must route to their own source")
        #expect(scheduler.statuses[codex]?.lastSuccess == prior)
        #expect(scheduler.statuses[claude]?.lastSuccess == reading.observedAt)
    }

    @Test(arguments: [false, true])
    func testClaudeResetCreditsInvalidationRejectsLateResultAndKeepsServerHold(lateHold: Bool) async throws {
        let clock = Clock(), gates = Gates()
        let scheduler = engine(clock), key = ClaudeResetCredits.sourceKey
        let hold = clock.now.addingTimeInterval(7800)
        var attempts = 0, owners: [String] = []
        scheduler.register(key, kind: .quota) {
            attempts += 1
            let owner = attempts == 1 ? "old" : "new"
            if attempts == 1 {
                await gates.block("pending")
                if lateHold { throw SourceFailure.retryAfter(hold) }
            }
            return .claudeResetCredits(ResetCreditReading(identity: owner, source: "Fixture", observedAt: clock.now,
                                                         inventory: .notReported))
        }
        scheduler.onResult = { _, result in if case .claudeResetCredits(let row) = result { owners.append(row.identity) } }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ gates.waiting["pending"] != nil }, "Original owner must have a pending read")
        scheduler.invalidateClaudeCredits()
        scheduler.setEnabled(true, for: key)
        gates.release("pending")
        if lateHold {
            try await waitUntil({ scheduler.statuses[key]?.retryAt == hold }, "Preserve a late server deadline after identity loss")
            scheduler.sleep()
            clock.advance(7799)
            scheduler.wake()
            scheduler.refresh()
            try await Task.sleep(for: .milliseconds(10))
            #expect(attempts == 1)
            #expect(owners.isEmpty)
            clock.advance(1)
            scheduler.refresh()
        }
        try await waitUntil({ owners == ["new"] }, "Only the newly verified owner can be published")
    }

    @Test(arguments: [false, true])
    func testClaudeResetCreditsEnrollAfterLocalCheck(verificationDuringRead: Bool) async throws {
        let clock = Clock(), gates = Gates()
        let scheduler = engine(clock), key = ClaudeResetCredits.sourceKey
        var attempts = 0, successes = 0
        scheduler.register(key, kind: .quota) {
            attempts += 1
            if attempts == 1 {
                await gates.block("unbound")
                throw SourceFailure.claudeBindingPending
            }
            return .claudeResetCredits(ResetCreditReading(identity: "enrolled", source: "Fixture", observedAt: clock.now,
                                                          inventory: .notReported))
        }
        scheduler.onResult = { _, _ in successes += 1 }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ gates.waiting["unbound"] != nil }, "Initial local ownership check must run")
        if verificationDuringRead { scheduler.claudeBindingAvailable() }
        gates.release("unbound")
        if !verificationDuringRead {
            try await waitUntil({ scheduler.statuses[key]?.localProfileUnavailable == true }, "The initial missing binding must reach the scheduler")
            scheduler.claudeBindingAvailable()
        }
        try await waitUntil({ successes == 1 }, "Enrollment must release the local failure immediately in either completion order")
        scheduler.claudeBindingAvailable()
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(attempts == 2)
    }

    @Test(arguments: [0.0, 30.0, 7800.0])
    func testClaudeResetCreditsKeepOnlyProviderDeadlineAcrossRelaunchAndInvalidation(seconds: TimeInterval) async throws {
        let clock = Clock(), scheduler = engine(clock), key = ClaudeResetCredits.sourceKey
        let deadline = seconds > 0 ? clock.now.addingTimeInterval(seconds) : nil
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var attempts = 0
        scheduler.register(key, kind: .quota) {
            attempts += 1
            if let deadline { throw SourceFailure.retryAfter(deadline) }
            throw SourceFailure.unavailable("Cannot determine the installed Claude version.")
        }
        defer { scheduler.stop(); try? FileManager.default.removeItem(at: directory) }
        scheduler.start()
        try await waitUntil({ scheduler.statuses[key]?.message != nil }, "Initial failure must complete")
        scheduler.claudeBindingAvailable()
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(attempts == 1)
        #expect(scheduler.statuses[key]?.retryAt == max(deadline ?? .distantPast, clock.now.addingTimeInterval(123)))
        #expect(scheduler.statuses[key]?.serverRetryAt == deadline)
        var snapshot = AppSnapshot()
        snapshot.statuses = scheduler.statuses
        try await SnapshotStore(directory: directory).save(snapshot, sequence: 1)
        let restored = try await SnapshotStore(directory: directory).load()
        #expect(restored.statuses[key]?.retryAt == deadline)
        #expect(restored.statuses[key]?.serverRetryAt == deadline)
        scheduler.invalidateClaudeCredits()
        #expect(scheduler.statuses[key]?.retryAt == deadline)
    }

    @Test func persistedServerDeadlineBlocksAllPathsUntilAllowed() async throws {
        let clock = Clock()
        let deadline = clock.now.addingTimeInterval(600)
        let first = engine(clock)
        first.register("quota", kind: .quota) { throw SourceFailure.retryAfter(deadline) }
        first.start()
        try await waitUntil({ first.statuses["quota"]?.retryAt == deadline }, "The entire Retry-After must be saved")
        first.stop()
        let archive = try JSONEncoder().encode(first.statuses)
        let restored = try JSONDecoder().decode([String:SourceStatus].self, from: archive)
        let second = engine(clock, saved: restored)
        var requests = 0
        second.register("quota", kind: .quota) { requests += 1; return self.account(clock.now) }
        defer { second.stop() }
        second.start()
        second.menuOpened()
        second.sleep()
        clock.advance(599)
        second.wake()
        second.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(requests == 0)
        clock.advance(1)
        second.refresh()
        try await waitUntil({ requests == 1 && second.statuses["quota"]?.lastSuccess == clock.now }, "Retry hold expires at the provider deadline")
        #expect(second.statuses["quota"]?.retryAt == nil)
    }

    @Test func hostSlotsAndSleepBoundPhysicalRequestsIncludingCancelledWork() async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let gates = Gates()
        var delivered: [String] = []
        scheduler.onResult = { key, _ in delivered.append(key) }
        for id in ["a","b","c"] {
            scheduler.register(id, kind: .host) { await gates.block(id); return .history(nil) }
        }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ gates.waiting.count == 2 }, "Exactly two hosts can transfer together")
        #expect(Set(gates.starts) == Set(["a","b"]))
        gates.release("a")
        try await waitUntil({ gates.waiting["c"] != nil }, "A waiting host takes the freed slot")
        scheduler.sleep()
        clock.advance(7200)
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(gates.starts.count == 3)
        scheduler.wake()
        try await Task.sleep(for: .milliseconds(10))
        #expect(gates.starts.count == 3)
        gates.release("b")
        try await waitUntil({ gates.starts.count == 4 }, "Wake must wait for a draining host")
        #expect(delivered == ["a"])
        #expect(gates.waiting.count == 2)
    }

    @Test func manualRefreshRescansEveryHostWithinTheHourThroughTheSlotCap() async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let gates = Gates()
        for id in ["a","b","c"] {
            scheduler.register(id, kind: .host) { await gates.block(id); return .history(clock.now) }
        }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ gates.waiting.count == 2 }, "Two hosts start the first scan")
        gates.release("a")
        gates.release("b")
        try await waitUntil({ gates.waiting["c"] != nil }, "The third host takes a freed slot")
        gates.release("c")
        try await waitUntil({ scheduler.statuses["c"]?.lastSuccess != nil }, "All hosts finish the first scan")
        clock.advance(60)
        scheduler.refresh()
        try await waitUntil({ gates.waiting.count == 2 }, "A manual press rescans hosts inside the hourly interval")
        #expect(gates.starts.count == 5)
        // A second press must not requeue the scanning hosts ahead of the queued one.
        scheduler.refresh()
        let queued = Set(["a","b","c"]).subtracting(gates.waiting.keys)
        gates.release(gates.waiting.keys.sorted()[0])
        try await waitUntil({ queued.allSatisfy { gates.waiting[$0] != nil } }, "A host over the slot cap stays queued for the manual press")
        #expect(gates.starts.count == 6)
    }

    @Test func oldCredentialCompletionIsDiscardedBeforeReplacementCollects() async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let gates = Gates()
        let oldTime = clock.now
        var attempts = 0
        var results: [Date] = []
        scheduler.register("account", kind: .quota) {
            attempts += 1
            if attempts == 1 { await gates.block("old"); return self.account(oldTime) }
            return self.account(clock.now)
        }
        scheduler.onResult = { _, result in
            if case .account(let row) = result, let time = row.observedAt { results.append(time) }
        }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ gates.waiting["old"] != nil }, "Old credential read must be in flight")
        clock.advance(5)
        scheduler.invalidate("account")
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(attempts == 1)
        gates.release("old")
        try await waitUntil({ !results.isEmpty }, "Replacement must complete after cancelled request drains")
        #expect(results == [clock.now])
        #expect(scheduler.statuses["account"]?.lastSuccess == clock.now)
    }

    @Test func partialBillingPreservesWalletAndHourlyFloorAcrossManualRefresh() async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let observed = clock.now.addingTimeInterval(-900)
        let retry = clock.now.addingTimeInterval(600)
        var count = 0
        var balance: Double?
        scheduler.register("wallet", kind: .billing) {
            count += 1
            return .billing(BillingReading(provider: .openRouter, balanceUSD: 0, observedAt: observed, retryAt: retry))
        }
        scheduler.onResult = { _, value in
            if case .billing(let wallet) = value { balance = wallet.balanceUSD }
        }
        defer { scheduler.stop() }
        scheduler.start()
        try await waitUntil({ balance == 0 }, "The confirmed zero must survive a secondary reporting rate limit")
        #expect(scheduler.statuses["wallet"]?.retryAt == retry)
        #expect(scheduler.statuses["wallet"]?.lastSuccess == observed)
        clock.advance(3599)
        scheduler.wake()
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(count == 1)
        clock.advance(1)
        scheduler.refresh()
        try await waitUntil({ count == 2 }, "Manual billing refresh is eligible at its hourly floor")
    }

    @Test func billingDenialAndTransientFailurePublishRevocationAndRetainRetryState() async throws {
        let clock = Clock(), original = clock.now.addingTimeInterval(-4000)
        let saved = SourceStatus(lastSuccess: original, lastAttempt: original, staleAfter: original.addingTimeInterval(7200))
        let scheduler = engine(clock, saved: ["openRouter": saved])
        var reading = BillingReading(provider: .openRouter, balanceUSD: 18, keyBudgetUSD: 10, observedAt: original)
        var attempts = 0, deliveries = 0
        scheduler.register("openRouter", kind: .billing) {
            attempts += 1
            let attempt = attempts, now = clock.now
            let collector = BillingCollector(fetch: { request in
                if request.url?.lastPathComponent == "credits" {
                    return BillingHTTPReply(data: Data(), status: 403, retryAfter: nil)
                }
                #expect(request.url?.lastPathComponent == "key")
                switch attempt {
                case 1: return BillingHTTPReply(data: Data(), status: 500, retryAfter: nil)
                case 2: return BillingHTTPReply(data: Data(), status: 429, retryAfter: "8000")
                default: return BillingHTTPReply(data: Data(#"{"data":{"limit_remaining":7}}"#.utf8), status: 200, retryAfter: nil)
                }
            }, credential: { _ in "fixture" }, clock: { now })
            return .billing(try await collector.read(.openRouter, now: now))
        }
        scheduler.onResult = { _, result in
            guard case .billing(let next) = result else { return }
            reading = next.mergingLastGood(reading, at: clock.now)
            deliveries += 1
        }
        defer { scheduler.stop() }
        scheduler.start()
        try await waitUntil({ deliveries == 1 }, "Publish the denied wallet and cached key budget")
        #expect(reading.balanceUSD == nil && reading.keyBudgetUSD == 10)
        #expect(reading.observation(for: .keyBudget).observedAt == original)
        #expect(scheduler.statuses["openRouter"]?.lastSuccess == original)
        #expect(scheduler.statuses["openRouter"]?.isStale(at: clock.now) == true)
        #expect(scheduler.statuses["openRouter"]?.staleAfter == clock.now)
        #expect(scheduler.statuses["openRouter"]?.message?.contains("HTTP 500") == true)
        #expect(scheduler.statuses["openRouter"]?.retryAt == clock.now.addingTimeInterval(123))
        clock.advance(3599)
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(attempts == 1)
        clock.advance(1)
        scheduler.refresh()
        try await waitUntil({ deliveries == 2 }, "Retry after the hourly billing floor")
        #expect(scheduler.statuses["openRouter"]?.lastSuccess == original)
        #expect(scheduler.statuses["openRouter"]?.retryAt == clock.now.addingTimeInterval(8000))
        clock.advance(7999)
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(attempts == 2)
        clock.advance(1)
        scheduler.refresh()
        try await waitUntil({ deliveries == 3 }, "Recover when the server hold expires")
        #expect(reading.balanceUSD == nil && reading.keyBudgetUSD == 7)
        #expect(scheduler.statuses["openRouter"]?.lastSuccess == clock.now)
        #expect(scheduler.statuses["openRouter"]?.message == nil && scheduler.statuses["openRouter"]?.retryAt == nil)
    }

    @Test func schemaFailurePreservesTheLastGoodHostTimeAndMarksItStale() async throws {
        let clock = Clock()
        let hostDate = clock.now.addingTimeInterval(-7200)
        let saved: [String:SourceStatus] = [
            "peer2": SourceStatus(lastSuccess: hostDate, lastAttempt: hostDate, staleAfter: clock.now.addingTimeInterval(200))
        ]
        let scheduler = engine(clock, saved: saved)
        var delivered = false
        scheduler.register("peer2", kind: .host) { throw SourceFailure.unavailable("Unknown host schema") }
        scheduler.onResult = { _, _ in delivered = true }
        defer { scheduler.stop() }
        scheduler.start()
        try await waitUntil({ scheduler.statuses["peer2"]?.message != nil }, "Schema error must mark the retained host reading stale")
        #expect(!delivered)
        #expect(scheduler.statuses["peer2"]?.lastSuccess == hostDate)
        #expect(scheduler.statuses["peer2"]?.lastAttempt == clock.now)
        #expect(scheduler.statuses["peer2"]?.isStale(at: clock.now) == true)
    }

    @Test func idleTimerRunsWithoutMenuInteractionAndDoesNotStartEarly() async throws {
        let previous = Date().addingTimeInterval(-1799.8)
        let due = previous.addingTimeInterval(1800)
        let scheduler = RefreshEngine(statuses: ["quota": SourceStatus(lastAttempt: previous)],
            jitter: { 0.5 }, constrained: { false })
        var startedAt: Date?
        scheduler.register("quota", kind: .quota) {
            let now = Date()
            startedAt = now
            return self.account(now)
        }
        defer { scheduler.stop() }
        scheduler.start()
        try await waitUntil({ startedAt != nil }, "An idle source must refresh when the adaptive timer expires")
        #expect(try #require(startedAt) >= due)
    }

    enum Interruption: CaseIterable { case sleep, registerAgain, replaceCredential }

    @Test(arguments: [false, true], Interruption.allCases)
    func lateRateLimitKeepsItsCredentialScope(partialWallet: Bool, interruption: Interruption) async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let gates = Gates()
        let oldObservation = clock.now
        let deadline = clock.now.addingTimeInterval(7800)
        let kind: RefreshKind = partialWallet ? .billing : .quota
        var requests = 0, published = 0
        var saved: [String: SourceStatus] = [:]
        let job: RefreshEngine.Job = {
            requests += 1
            if requests == 1 {
                await gates.block("response")
                if partialWallet {
                    return .billing(BillingReading(provider: .openRouter, balanceUSD: 25, observedAt: oldObservation, retryAt: deadline))
                }
                throw SourceFailure.retryAfter(deadline)
            }
            return self.account(clock.now)
        }
        scheduler.register("source", kind: kind, job: job)
        scheduler.onResult = { _, _ in published += 1 }
        scheduler.onStatus = { saved = $0 }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ gates.waiting["response"] != nil }, "Original request must be active")
        switch interruption {
        case .sleep: scheduler.sleep()
        case .registerAgain: scheduler.register("source", kind: kind, job: job)
        case .replaceCredential: scheduler.invalidate("source")
        }
        clock.advance(7200)
        gates.release("response")
        if interruption == .replaceCredential {
            try await waitUntil({ published == 1 }, "Replacement credential must collect without the old hold")
            #expect(requests == 2)
            #expect(saved["source"]?.retryAt == nil)
            return
        }
        try await waitUntil({ saved["source"]?.retryAt == deadline }, "A late 429 must persist its same-credential hold")
        #expect(saved["source"]?.lastSuccess == nil)
        #expect(published == 0)
        clock.advance(599)
        scheduler.wake()
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(requests == 1)
        clock.advance(1)
        scheduler.refresh()
        try await waitUntil({ published == 1 }, "Collection resumes when the full hold has elapsed")
        #expect(requests == 2)
    }

    @Test func deniedWalletStaysRevokedWhenTheKeyRequestFinishesDuringSleep() async throws {
        let clock = Clock(), gates = Gates()
        let now = clock.now, previous = now.addingTimeInterval(-3600)
        let scheduler = engine(clock)
        let collector = BillingCollector(fetch: { request in
            if request.url?.lastPathComponent == "credits" {
                return BillingHTTPReply(data: Data(), status: 403, retryAfter: nil)
            }
            #expect(request.url?.lastPathComponent == "key")
            await gates.block("key")
            return BillingHTTPReply(data: Data(), status: 429, retryAfter: "600")
        }, credential: { _ in "fixture" }, clock: { now })
        var snapshot = AppSnapshot()
        snapshot.bindBilling(.openRouter, to: "current")
        snapshot.billing[.openRouter] = BillingReading(provider: .openRouter, balanceUSD: 15,
            keyBudgetUSD: 3, spend7USD: 2, spend30USD: 7, observedAt: previous)
        let revokedByOldCredential = snapshot.revokeBilling([.wallet], for: .openRouter, revision: "replaced")
        #expect(!revokedByOldCredential)
        #expect(snapshot.billing[.openRouter]?.balanceUSD == 15)
        scheduler.register("openRouter", kind: .billing) {
            .billing(try await collector.read(.openRouter, now: now) { metrics in
                _ = snapshot.revokeBilling(metrics, for: .openRouter, revision: "current")
            })
        }
        scheduler.onStatus = { snapshot.statuses = $0 }
        scheduler.onResult = { _, _ in Issue.record("A cancelled billing job published a reading") }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ gates.waiting["key"] != nil }, "The optional key endpoint must be pending")
        #expect(snapshot.billing[.openRouter]?.balanceUSD == nil)
        scheduler.sleep()
        gates.release("key")
        try await waitUntil({ snapshot.statuses["openRouter"]?.retryAt == now.addingTimeInterval(600) },
                            "A late rate limit must survive sleep")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await SnapshotStore(directory: folder).save(snapshot, sequence: 1)
        let restored = try await SnapshotStore(directory: folder).load()
        let reading = try #require(restored.billing[.openRouter])
        #expect(reading.balanceUSD == nil && reading.spend7USD == nil && reading.spend30USD == nil)
        #expect(reading.keyBudgetUSD == 3 && reading.observation(for: .keyBudget).observedAt == previous)
        #expect(restored.statuses["openRouter"]?.retryAt == now.addingTimeInterval(600))
    }

    @Test func wakeRespectsTheLatestStartedBillingRequest() async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let gates = Gates()
        var requests = 0, results = 0
        scheduler.register("wallet", kind: .billing) {
            requests += 1
            if requests == 2 { await gates.block("second") }
            return .billing(BillingReading(provider: .openRouter, balanceUSD: 1, observedAt: clock.now))
        }
        scheduler.onResult = { _, _ in results += 1 }
        defer { scheduler.stop(); gates.releaseAll() }
        scheduler.start()
        try await waitUntil({ results == 1 }, "Initial billing read")
        clock.advance(3600)
        scheduler.refresh()
        try await waitUntil({ gates.waiting["second"] != nil }, "Second billing request has started")
        scheduler.sleep()
        clock.advance(120)
        scheduler.wake()
        gates.release("second")
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(requests == 2)
        #expect(results == 1)
        clock.advance(3480)
        scheduler.refresh()
        try await waitUntil({ results == 2 }, "The next billing request becomes eligible an hour after the cancelled attempt")
    }

    @Test func unboundReadingReplacesAFormerReadingWhileTransientFailurePreservesIt() async throws {
        let clock = Clock()
        let scheduler = engine(clock)
        let measuredAt = clock.now
        var requests = 0, published = [ReadingState]()
        scheduler.register("account", kind: .quota) {
            requests += 1
            if requests == 1 { return self.account(measuredAt) }
            if requests == 2 { throw SourceFailure.timeout }
            return .account(AccountReading(account: .claudeWork, state: .unavailable, source: "Unverified identity"))
        }
        scheduler.onResult = { _, result in
            if case .account(let row) = result { published.append(row.state) }
        }
        defer { scheduler.stop() }
        scheduler.start()
        try await waitUntil({ published == [.measured] }, "Original measurement")
        clock.advance(1800)
        scheduler.refresh()
        try await waitUntil({ scheduler.statuses["account"]?.message != nil }, "Transient timeout")
        #expect(scheduler.statuses["account"]?.lastSuccess == measuredAt)
        #expect(published == [.measured])
        clock.advance(1800)
        scheduler.refresh()
        try await waitUntil({ published == [.measured, .unavailable] }, "An unverifiable identity must evict the previous display")
        #expect(scheduler.statuses["account"]?.lastSuccess == nil)
        #expect(scheduler.statuses["account"]?.staleAfter == nil)
    }

    @Test func forwardClockJumpRearmsAnUnchangedWallDeadline() async throws {
        let start = Date()
        let due = start.addingTimeInterval(1800)
        var offset: TimeInterval = 0, clockReads = 0
        var startedAt: Date?
        let scheduler = RefreshEngine(statuses: ["quota": SourceStatus(lastAttempt: start)], clock: {
            clockReads += 1
            return Date().addingTimeInterval(offset)
        }, jitter: { 0.5 }, constrained: { false })
        scheduler.register("quota", kind: .quota) {
            let now = Date().addingTimeInterval(offset)
            startedAt = now
            return self.account(now)
        }
        defer { scheduler.stop() }
        scheduler.start()
        try await waitUntil({ clockReads > 0 }, "The original 30-minute timer must be armed")
        offset = due.timeIntervalSinceNow - 0.25
        scheduler.clockChanged()
        try await waitUntil({ startedAt != nil }, "A wall-clock jump must shorten the pending monotonic sleep")
        #expect(try #require(startedAt) >= due)
    }

    @Test(arguments: [false, true])
    func backwardClockCorrectionPreservesFloorsAndServerHold(afterRestart: Bool) async throws {
        let clock = Clock()
        let original = clock.now, hold = original.addingTimeInterval(600)
        var saved: [String: SourceStatus] = [:], calls: [String: Int] = [:]
        func configuredEngine() -> RefreshEngine {
            let scheduler = engine(clock, saved: saved)
            scheduler.onStatus = { saved = $0 }
            for (key, kind) in [("quota", RefreshKind.quota), ("wallet", .billing), ("peer", .host), ("held", .billing)] {
                scheduler.register(key, kind: kind) {
                    calls[key, default: 0] += 1
                    if key == "held" {
                        return .billing(BillingReading(provider: .openRouter, observedAt: clock.now, retryAt: hold))
                    }
                    return .history(clock.now)
                }
            }
            return scheduler
        }
        var scheduler = configuredEngine()
        defer { scheduler.stop() }
        scheduler.start()
        try await waitUntil({ saved.count == 4 && saved.values.allSatisfy { $0.lastSuccess == original } }, "Record all four sources")
        clock.advance(-7200)
        let corrected = clock.now
        if afterRestart {
            scheduler.stop()
            scheduler = configuredEngine()
            scheduler.start()
        } else {
            scheduler.clockChanged()
        }
        try await waitUntil({ saved.values.allSatisfy { $0.lastAttempt == corrected } }, "Persist the corrected scheduling anchors")
        #expect(saved.values.allSatisfy { $0.lastSuccess == original && $0.isStale(at: corrected) })
        #expect(saved["held"]?.retryAt == hold)

        clock.advance(119)
        if afterRestart {
            scheduler.stop()
            scheduler = configuredEngine()
            scheduler.start()
        }
        scheduler.refresh()
        try await waitUntil({ calls["peer"] == 2 }, "A manual press rescans the host despite its corrected anchor")
        #expect(calls["quota"] == 1 && calls["wallet"] == 1 && calls["held"] == 1)
        clock.advance(1)
        scheduler.refresh()
        try await waitUntil({ calls["quota"] == 2 && calls["peer"] == 3 }, "Manual quota floor expires at 120 seconds")
        clock.advance(3479)
        scheduler.refresh()
        try await waitUntil({ calls["peer"] == 4 }, "Every manual press rescans the host")
        #expect(calls["wallet"] == 1 && calls["held"] == 1)
        clock.advance(1)
        scheduler.refresh()
        try await waitUntil({ calls["wallet"] == 2 }, "Billing floor expires at one hour")
        clock.advance(4199)
        scheduler.refresh()
        try await Task.sleep(for: .milliseconds(10))
        #expect(calls["held"] == 1)
        clock.advance(1)
        scheduler.refresh()
        try await waitUntil({ calls["held"] == 2 }, "The provider's original hold expires")
    }

#if os(Linux)
    @Test func linuxPowerReadsCpuPolicyAndThermalTrips() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ text: String, to path: String) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let preference = "devices/system/cpu/cpufreq/policy0/energy_performance_preference"
        let zone = "class/thermal/thermal_zone0/"
        #expect(!LinuxPowerState.isConstrained(sysfs: root.path))
        try write("power\n", to: preference)
        #expect(LinuxPowerState.isConstrained(sysfs: root.path))
        try write("performance\n", to: preference)
        try write("hot\n", to: zone + "trip_point_0_type")
        try write("76000\n", to: zone + "trip_point_0_temp")
        try write("75999\n", to: zone + "temp")
        #expect(!LinuxPowerState.isConstrained(sysfs: root.path))
        try write("76000\n", to: zone + "temp")
        #expect(LinuxPowerState.isConstrained(sysfs: root.path))
    }
#endif

    @Test func staleDeadlineTracksCadenceWithoutChangingObservationTime() async throws {
        let clock = Clock()
        let observed = clock.now
        var requests = 0
        var constrained = false
        let scheduler = RefreshEngine(clock: { clock.now }, jitter: { 0.5 }, constrained: { constrained })
        scheduler.register("quota", kind: .quota) { requests += 1; return self.account(observed) }
        defer { scheduler.stop() }
        scheduler.start()
        scheduler.menuOpened()
        try await waitUntil({ scheduler.statuses["quota"]?.staleAfter == observed.addingTimeInterval(240) }, "Recently opened quota freshness")
        constrained = true
        clock.advance(360)
        scheduler.clockChanged()
        try await waitUntil({ scheduler.statuses["quota"]?.staleAfter == observed.addingTimeInterval(3600) }, "Low power must extend the effective freshness interval")
        #expect(requests == 1)
        #expect(scheduler.statuses["quota"]?.lastSuccess == observed)
        #expect(scheduler.statuses["quota"]?.isStale(at: clock.now) == false)
        constrained = false
        scheduler.menuOpened()
        try await waitUntil({ scheduler.statuses["quota"]?.staleAfter == observed.addingTimeInterval(240) }, "Freshness must shrink again when recent cadence resumes")
        #expect(scheduler.statuses["quota"]?.isStale(at: clock.now) == true)
        clock.advance(-7200)
        scheduler.clockChanged()
        try await waitUntil({ scheduler.statuses["quota"]?.lastAttempt == clock.now }, "Rebase the recent interaction after clock rollback")
        clock.advance(301)
        scheduler.clockChanged()
        try await waitUntil({ scheduler.statuses["quota"]?.staleAfter == observed.addingTimeInterval(600) }, "The recent interaction must age into the warm cadence")
    }

    @Test func cancelledBeforeDispatchDoesNotConsumeBillingInterval() async throws {
        let clock = Clock()
        var scheduler: RefreshEngine!
        var cancelFirst = true, slept = false, entered = 0
        scheduler = RefreshEngine(clock: {
            if cancelFirst {
                cancelFirst = false
                Task { @MainActor in scheduler.sleep(); slept = true }
            }
            return clock.now
        }, jitter: { 0.5 }, constrained: { false })
        scheduler.register("billing", kind: .billing) {
            entered += 1
            return .billing(BillingReading(provider: .openRouter, observedAt: clock.now))
        }
        defer { scheduler.stop(); scheduler = nil }
        scheduler.start()
        try await waitUntil({ slept }, "Sleep was queued between evaluation and dispatch")
        #expect(entered == 0)
        #expect(scheduler.statuses["billing"]?.lastAttempt == nil)
        scheduler.wake()
        try await waitUntil({ entered == 1 }, "A cancelled reservation must not hold the source for an hour")
        #expect(scheduler.statuses["billing"]?.lastAttempt == clock.now)
    }
}
