import AppKit
import Foundation
import PromptFuelCore

@MainActor
enum ResetCreditLifecycleCheck {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func run(delegate: MenuController) async throws {
        delegate.closeMenu()
        let id = UUID()
        let suite = "io.github.dileep-kishore.PromptFuel.ui-testing." + id.uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("Missing isolated preferences") }
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let asOf = Date()
        let settings = directory.appendingPathComponent(".t3/userdata/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"providerInstances":{"claudeAgent":{"driver":"claudeAgent","usageAccess":"allowed"}}}"#.utf8).write(to: settings)
        let ms = Int(asOf.timeIntervalSince1970 * 1000)
        let profile: [String:Any] = [
            "oauthAccount": ["accountUuid": "test-account", "emailAddress": "a@example.invalid", "organizationUuid": "test-org", "profileFetchedAt": ms - 1000],
            "cachedUsageUtilization": ["accountUuid": "test-account", "fetchedAtMs": ms, "utilization": ["seven_day": ["utilization": 40]]]
        ]
        try JSONSerialization.data(withJSONObject: profile).write(to: directory.appendingPathComponent(".claude.json"))
        let quota = QuotaCollector(home: directory, bindingDirectory: directory.appendingPathComponent("QuotaIdentities"))
        let ordinary = try await quota.read(.claudeWork, now: asOf)
        guard ordinary.windows.first?.remaining == 60, let owner = ordinary.identity else { throw Failure("Invalid bound quota fixture") }
        let key = ClaudeResetCredits.sourceKey
        let reading = ResetCreditReading(identity: owner, source: "live-only-reset-probe", observedAt: asOf,
                                         inventory: .items([ResetCreditItem(scope: .fable)], partial: false))
        var initial = AppSnapshot()
        initial.accounts[.claudeWork] = ordinary
        try await SnapshotStore(directory: directory).save(initial, sequence: 1)
        var calls = 0
        var schedulerTime = asOf
        var paintedBeforeProvider = false
        weak var probeMenu: MenuController?
        var interactiveCalls = 0
        let model = AppModel(fixtureDirectory: directory, fixtureDefaults: defaults, quota: quota, readClaudeCredits: { interactive in
            if interactive {
                interactiveCalls += 1
                if interactiveCalls == 3 { throw SourceFailure.unavailable(ClaudeResetCredits.permissionNeeded) }
                if interactiveCalls == 4 {
                    throw SourceFailure.unavailable("Claude connection was canceled. Connect Claude to try again.")
                }
                return reading
            }
            calls += 1
            if calls > 1 { throw SourceFailure.unavailable(ClaudeResetCredits.permissionNeeded) }
            paintedBeforeProvider = probeMenu?.panel.isVisible == true && (probeMenu?.lastPaintMilliseconds ?? 0) > 0
            return reading
        }) { statuses in
            var statuses = statuses
            statuses[key] = SourceStatus(lastAttempt: asOf.addingTimeInterval(-180))
            return RefreshEngine(statuses: statuses, clock: { schedulerTime }, jitter: { 0.5 }, constrained: { false })
        }
        let menu = MenuController(arguments: ["PromptFuel", "--ui-testing", id.uuidString], model: model)
        probeMenu = menu
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            menu.closeMenu()
            NSStatusBar.system.removeStatusItem(menu.item)
            model.stop()
        }
        model.start()
        await model.waitForInitialLoad()
        menu.updateStrip()
        try await Task.sleep(for: .milliseconds(50))
        guard calls == 0 else { throw Failure("Fixture provider ran before the menu was due") }
        menu.toggleMenu()
        guard calls == 0, menu.panel.isVisible, menu.lastPaintMilliseconds > 0 else { throw Failure("Provider work ran during first paint") }
        for _ in 0..<50 where model.claudeResetCredits == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard calls == 1, paintedBeforeProvider, model.claudeResetCredits == reading else { throw Failure("Live credit did not arrive after paint") }
        await model.flushSavedReadings()
        for name in ["snapshot-v1.json", "refresh-state-v1.json"] {
            let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
            guard bytes.range(of: Data(reading.source.utf8)) == nil,
                  bytes.range(of: Data(key.utf8)) == nil else { throw Failure("Live credit leaked into saved state") }
        }
        schedulerTime = asOf.addingTimeInterval(121)
        model.refresh()
        for _ in 0..<50 where model.snapshot.statuses[key]?.message == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard calls == 2, model.claudeResetCredits == nil, model.snapshot.accounts[.claudeWork] == ordinary else {
            throw Failure("A new Keychain refusal kept the previous live credit or removed ordinary quota")
        }
        guard interactiveCalls == 0 else { throw Failure("A scheduled Claude read requested consent") }
        try await NativeUICheck.clickControl("PromptFuel.connectClaude", in: menu.panel)
        for _ in 0..<50 where model.claudeResetCredits == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard interactiveCalls == 1, model.claudeResetCredits == reading, menu.navigation.account == nil else {
            throw Failure("Clicking Connect Claude in Overview did not connect exactly once in place")
        }
        schedulerTime = schedulerTime.addingTimeInterval(121)
        model.refresh()
        for _ in 0..<50 where model.snapshot.statuses[key]?.message == nil { try await Task.sleep(for: .milliseconds(10)) }
        try await NativeUICheck.clickControl("PromptFuel.account.claudeWork", in: menu.panel)
        guard menu.navigation.account == .claudeWork, interactiveCalls == 1 else {
            throw Failure("Clicking the Claude account did not open its details independently of Connect")
        }
        try await NativeUICheck.clickControl("PromptFuel.connectClaude", in: menu.panel)
        for _ in 0..<50 where model.claudeResetCredits == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard interactiveCalls == 2, model.claudeResetCredits == reading else {
            throw Failure("Clicking Connect Claude in details did not recover the inventory")
        }
        menu.navigation.account = nil
        schedulerTime = schedulerTime.addingTimeInterval(121)
        model.refresh()
        for _ in 0..<50 where model.claudeResetCredits != nil { try await Task.sleep(for: .milliseconds(10)) }
        try await NativeUICheck.clickControl("PromptFuel.connectClaude", in: menu.panel)
        try await NativeUICheck.assertPanel(menu.panel, "Overview did not explain a declined Claude connection") { entries in
            entries.contains { $0.contains("Keychain access was not granted.") } &&
                entries.contains { $0.id == "PromptFuel.connectClaude" && $0.role == "AXButton" }
        }
        try await NativeUICheck.clickControl("PromptFuel.connectClaude", in: menu.panel)
        try await NativeUICheck.assertPanel(menu.panel, "The canceled connection had no feedback") { entries in
            entries.contains { $0.contains("Connection canceled.") }
        }
        let previousCalls = calls
        schedulerTime = schedulerTime.addingTimeInterval(121)
        model.refresh()
        for _ in 0..<50 where calls == previousCalls { try await Task.sleep(for: .milliseconds(10)) }
        guard calls > previousCalls, model.claudeConnectionNotice == "Connection canceled." else {
            throw Failure("A silent credit check erased the result of the canceled connection")
        }
        try await NativeUICheck.clickControl("PromptFuel.connectClaude", in: menu.panel)
        for _ in 0..<50 where model.claudeResetCredits == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard interactiveCalls == 5, model.claudeResetCredits == reading, model.claudeConnectionNotice == nil else {
            throw Failure("Retrying declined consent did not recover the credits and clear the notice")
        }
        await model.flush()
        let cold = AppModel(offline: true, fixtureDirectory: directory, fixtureDefaults: defaults, quota: quota)
        defer { cold.stop() }
        cold.start()
        await cold.waitForInitialLoad()
        guard cold.snapshot.accounts[.claudeWork] == ordinary, cold.claudeResetCredits == nil else {
            throw Failure("Offline restore lost bound quota or restored live-only credits")
        }
        cold.stop()
        var pendingProfile = profile
        pendingProfile["cachedUsageUtilization"] = nil
        try JSONSerialization.data(withJSONObject: pendingProfile).write(to: directory.appendingPathComponent(".claude.json"))
        let prior = AccountReading(account: .claudeWork, state: .unavailable, source: "Account verification")
        initial.accounts[.claudeWork] = prior
        try await SnapshotStore(directory: directory).save(initial, sequence: 1)
        var simulated = asOf
        var pendingEngine: RefreshEngine?
        let pending = AppModel(fixtureDirectory: directory, fixtureDefaults: defaults, quota: quota,
                               readClaudeCredits: { _ in reading }) { statuses in
            var statuses = statuses
            statuses[key] = SourceStatus(lastAttempt: asOf)
            let engine = RefreshEngine(statuses: statuses, clock: { simulated }, jitter: { 0.5 }, constrained: { false })
            pendingEngine = engine
            return engine
        }
        defer { pending.stop() }
        pending.start()
        await pending.waitForInitialLoad()
        for _ in 0..<50 where pending.snapshot.accounts[.claudeWork] == prior {
            try await Task.sleep(for: .milliseconds(10))
        }
        simulated = asOf.addingTimeInterval(121)
        pending.refresh()
        for _ in 0..<50 where pending.claudeResetCredits == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard pending.snapshot.accounts[.claudeWork]?.identity == owner, pending.snapshot.accounts[.claudeWork]?.windows.isEmpty == true, pending.claudeResetCredits == reading else {
            throw Failure("Missing quota windows suppressed independently verified Claude credits")
        }
        try Data(#"{"providerInstances":{"claudeAgent":{"driver":"claudeAgent","usageAccess":"allowed","enabled":false}}}"#.utf8).write(to: settings)
        simulated = max(simulated.addingTimeInterval(121), pending.snapshot.statuses[AccountID.claudeWork.rawValue]?.retryAt ?? .distantPast)
        pending.refresh()
        for _ in 0..<50 where pending.snapshot.accounts[.claudeWork]?.state != .disconnected { try await Task.sleep(for: .milliseconds(10)) }
        guard pending.snapshot.accounts[.claudeWork]?.state == .disconnected, pending.claudeResetCredits == nil else {
            throw Failure("Disabling the selected Claude account retained its credits")
        }
        guard let pendingEngine, let codexKey = AccountID.codexPersonal.resetCreditSourceKey else { throw Failure("Missing Codex test source") }
        var quotaReply: CheckedContinuation<RefreshResult, Never>?
        var creditReply: CheckedContinuation<RefreshResult, Never>?
        let signedOut = AccountReading(account: .codexPersonal, state: .unavailable, source: "Signed-out fixture")
        var first = true
        pendingEngine.register(codexKey, kind: .quota) {
            if !first { return .codexResetCredits(.codexPersonal, nil) }
            first = false
            return await withCheckedContinuation { creditReply = $0 }
        }
        pendingEngine.register(AccountID.codexPersonal.rawValue, kind: .quota) {
            await withCheckedContinuation { quotaReply = $0 }
        }
        simulated = simulated.addingTimeInterval(121)
        pending.refresh()
        for _ in 0..<50 where creditReply == nil || quotaReply == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let releaseCredits = creditReply, let releaseQuota = quotaReply else { throw Failure("Codex race fixture did not start") }
        releaseQuota.resume(returning: .account(signedOut))
        for _ in 0..<50 where pending.snapshot.accounts[.codexPersonal] != signedOut { try await Task.sleep(for: .milliseconds(10)) }
        var publishedAfterLogout = false
        let updates = pending.$snapshot.sink { snapshot in
            if snapshot.codexResetCredits?[.codexPersonal] != nil { publishedAfterLogout = true }
        }
        releaseCredits.resume(returning: .codexResetCredits(.codexPersonal, reading))
        try await Task.sleep(for: .milliseconds(60))
        updates.cancel()
        guard !publishedAfterLogout else { throw Failure("A late Codex credit escaped after a previously unowned slot logged out") }
        try await checkFirstBinding(in: directory.appendingPathComponent("FirstRun"), profile: profile, reading: reading, defaults: defaults)
        print("Claude credits: pending quota preserved independent inventory; profile disablement cleared it.")
        print("Reset credits: first paint preceded provider work; bound quota survived save and offline relaunch; live inventory stayed in memory.")
    }

    private static func checkFirstBinding(in home: URL, profile: [String: Any], reading: ResetCreditReading, defaults: UserDefaults) async throws {
        let settings = home.appendingPathComponent(".t3/userdata/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"providerInstances":{"claudeAgent":{"driver":"claudeAgent","usageAccess":"allowed"}}}"#.utf8).write(to: settings)
        try JSONSerialization.data(withJSONObject: profile).write(to: home.appendingPathComponent(".claude.json"))
        let account = AccountID.claudeWork.rawValue
        let binding = home.appendingPathComponent("QuotaIdentities/" + account)
        var engine: RefreshEngine?
        var calls = 0
        let now = Date()
        let model = AppModel(fixtureDirectory: home, fixtureDefaults: defaults, readClaudeCredits: { _ in
            calls += 1
            guard FileManager.default.fileExists(atPath: binding.path) else { throw SourceFailure.claudeBindingPending }
            return reading
        }) { statuses in
            var seeded = statuses
            seeded[account] = SourceStatus(lastAttempt: now)
            let scheduler = RefreshEngine(statuses: seeded, clock: { now }, jitter: { 0.5 }, constrained: { false })
            engine = scheduler
            return scheduler
        }
        defer { model.stop() }
        model.start()
        await model.waitForInitialLoad()
        for _ in 0..<80 where model.snapshot.statuses[ClaudeResetCredits.sourceKey]?.localProfileUnavailable != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard calls == 1, model.claudeResetCredits == nil else { throw Failure("First-run fixture did not start before quota enrollment") }
        engine?.invalidate(account)
        for _ in 0..<80 where model.claudeResetCredits == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard calls == 2, model.snapshot.accounts[.claudeWork]?.identity == reading.identity, model.claudeResetCredits == reading else {
            throw Failure("Enrolling the selected account left the credit reader waiting for another polling interval")
        }
        print("ResetCreditLifecycleCheck first_binding=immediate connect=explicit codex_late_logout=discarded")
    }
}
