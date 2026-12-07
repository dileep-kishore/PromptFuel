import Foundation
import Testing
@testable import PromptFuelCore

@Suite struct SnapshotStoreTests {
    @Test func lateWriteCannotResurrectRemovedWallet() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SnapshotStore(directory: folder)
        var old = AppSnapshot()
        old.billing[.openRouter] = BillingReading(provider: .openRouter, balanceUSD: 43)
        try await store.save(.empty, sequence: 2)
        try await store.save(old, sequence: 1)
        let reloaded = try await SnapshotStore(directory: folder).load()
        #expect(reloaded.billing.isEmpty)
    }
}

extension SnapshotStoreTests {
    @Test func ambiguousLegacyClaudeHoldSurvivesUpgrade() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let deadline = Date(timeIntervalSince1970: 1_900_000_000)
        let key = ClaudeResetCredits.sourceKey
        let legacyEntry = ["retryAt": deadline.timeIntervalSinceReferenceDate]
        let policy: [String: Any] = ["version": 1, "statuses": [key: legacyEntry]]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: policy).write(to: directory.appendingPathComponent("refresh-state-v1.json"))
        let store = SnapshotStore(directory: directory)
        let saved = try await store.load()
        #expect(saved.statuses[key] == SourceStatus(retryAt: deadline, serverRetryAt: deadline))
        try await store.save(saved, sequence: 1)
        let reloaded = try await SnapshotStore(directory: directory).load()
        #expect(reloaded.statuses[key] == saved.statuses[key])
    }

    @Test func legacyHistoryLabelsCannotReappearOnOfflineLaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var snapshot = AppSnapshot()
        snapshot.history = [HistoryReport(days: 7, start: .distantPast, end: .now,
            accounts: ["Codex Personal": 4, "Codex Work": 5, "Codex Unattributed": 2, "Claude": 7])]
        let store = SnapshotStore(directory: directory)
        try await store.save(snapshot, sequence: 1)
        let loaded = try await SnapshotStore(directory: directory).load()
        #expect(loaded.history.first?.accounts == ["Codex Unattributed": 11, "Claude": 7])
    }

    @Test func firstRateLimitSurvivesDamagedWalletDataAndRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hold = Date(timeIntervalSince1970: 1_900_000_000)
        var snapshot = AppSnapshot()
        snapshot.bindBilling(.openRouter, to: "first")
        snapshot.billing[.openRouter] = BillingReading(provider: .openRouter, balanceUSD: 15)
        snapshot.billing[.anthropic] = BillingReading(provider: .anthropic, spend30USD: 3.75)
        let store = SnapshotStore(directory: directory)
        try await store.save(snapshot, sequence: 1)
        let file = directory.appendingPathComponent("snapshot-v1.json")
        let journal = directory.appendingPathComponent("refresh-state-v1.json")
        let priorPolicy = try Data(contentsOf: journal)
        let beforeDenial = try Data(contentsOf: file)
        snapshot.billing[.openRouter] = BillingReading(provider: .openRouter, retryAt: hold)
        snapshot.statuses[BillingID.openRouter.rawValue] = SourceStatus(retryAt: hold)
        try await store.save(snapshot, sequence: 2)
        // A crash between renames leaves the new retry journal beside the previous readings.
        try beforeDenial.write(to: file, options: .atomic)
        let interrupted = try await SnapshotStore(directory: directory).load()
        #expect(interrupted.billing[.openRouter]?.balanceUSD == nil)
        #expect(interrupted.statuses[BillingID.openRouter.rawValue]?.retryAt == hold)
        #expect(interrupted.billing[.anthropic]?.spend30USD == 3.75)
        try priorPolicy.write(to: journal)
        for path in [file, journal] {
            var legacy = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
            legacy.removeValue(forKey: "billingGenerations")
            try JSONSerialization.data(withJSONObject: legacy).write(to: path)
        }
        let legacyStore = SnapshotStore(directory: directory)
        var legacy = try await legacyStore.load()
        #expect(legacy.billing[.openRouter]?.balanceUSD == 15)
        let legacyData = try Data(contentsOf: file)
        legacy.billing.removeValue(forKey: .openRouter)
        legacy.statuses[BillingID.openRouter.rawValue] = SourceStatus(retryAt: hold)
        try await legacyStore.save(legacy, sequence: 1)
        try legacyData.write(to: file, options: .atomic)
        let upgraded = try await SnapshotStore(directory: directory).load()
        #expect(upgraded.billing[.openRouter] == nil)
        #expect(upgraded.billing[.anthropic]?.spend30USD == 3.75)
        try Data([0xff,0x30]).write(to: file)
        var restored = try await SnapshotStore(directory: directory).load()
        restored.bindBilling(.openRouter, to: "first")
        #expect(restored.statuses[BillingID.openRouter.rawValue]?.retryAt == hold)
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(contents.contains(where: { $0.hasPrefix("unreadable-") }))
        restored.bindBilling(.openRouter, to: "replacement")
        #expect(restored.statuses[BillingID.openRouter.rawValue] == nil)
    }
}

extension SnapshotStoreTests {
    @MainActor @Test func lockedBillingRetainsHoldUntilTheCredentialCanBeVerified() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let hold = Date.now.addingTimeInterval(300)
        let wallet = BillingID.openRouter
        var original = AppSnapshot()
        original.bindBilling(wallet, to: "original")
        original.statuses[wallet.rawValue] = SourceStatus(retryAt: hold)
        original.billing[wallet] = BillingReading(provider: wallet, balanceUSD: 42)
        try await SnapshotStore(directory: folder).save(original, sequence: 1)

        var binding = CollectionBillingAccess.unavailable
        let model = CollectionController(offline: true, fixtureDirectory: folder, historyHosts: HistoryHosts(),
                                         billingAccess: { $0 == wallet ? binding : .absent })
        defer { model.stop() }
        model.start()
        await model.waitForInitialLoad()
        #expect(model.loadState == .ready)
        func balanceForDisplay() -> Double? {
            var display = model.snapshot
            display.hideUnverifiedBilling { $0 == wallet ? binding : .absent }
            return display.billing[wallet]?.balanceUSD
        }
        #expect(balanceForDisplay() == nil)
        #expect(model.snapshot.statuses[wallet.rawValue]?.retryAt == hold)
        binding = .verified("original")
        model.reconcileBilling(wallet)
        #expect(balanceForDisplay() == 42)
        #expect(model.snapshot.statuses[wallet.rawValue]?.retryAt == hold)
        binding = .verified("replacement")
        model.reconcileBilling(wallet)
        #expect(balanceForDisplay() == nil)
        #expect(model.snapshot.billingRevisions?[wallet] == "replacement")
        #expect(model.snapshot.statuses[wallet.rawValue] == nil)
        binding = .absent
        model.reconcileBilling(wallet)
        #expect(model.snapshot.billingRevisions?[wallet] == nil)
    }
}
