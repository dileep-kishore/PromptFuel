import Foundation
import Testing
@testable import PromptFuelCore

@Suite struct LinuxQuotaWriterTests {
    @Test func onlyAccountBoundPostStartupSamplesSurviveLinuxWriterTransitions() async throws {
        let files = AccountSnapshotTests.Files()
        defer { files.remove() }
        try files.config()
        try files.codex(true, org: "personal", subject: "alpha")
        try files.codex(false, org: "work", subject: "beta")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let installed = now.addingTimeInterval(-900)
        let started = now.addingTimeInterval(-60)
        let observed = now.addingTimeInterval(-10)
        let window: [String: Any] = ["id": "primary", "label": "Week", "kind": "weekly", "usedPercent": 36]
        func write(org: String = "personal", checked: Date, usageDate: Date? = nil) throws {
            try files.cache("codex", driver: "codex", org: org, subject: "alpha", windows: [window], checked: checked,
                            usageDate: usageDate, resetCredits: ["availableCount": 2])
        }
        func collector(_ state: QuotaWriter) -> QuotaCollector {
            QuotaCollector(home: files.root, bindingDirectory: files.bindings) { state }
        }
        let active = collector(.linuxRunning(installed: installed, started: started))
        for timestamp in [started.addingTimeInterval(-1), now.addingTimeInterval(1)] {
            try write(checked: timestamp)
            #expect(try await active.read(.codexPersonal, now: now).windows.isEmpty)
            #expect(try await active.readCodexCredits(.codexPersonal, now: now, previous: nil) == nil)
        }
        try write(checked: observed, usageDate: now)
        #expect(try await active.read(.codexPersonal, now: now).windows.isEmpty)
        try write(org: "work", checked: observed)
        #expect(try await active.read(.codexPersonal, now: now).windows.isEmpty)
        #expect(try await active.readCodexCredits(.codexPersonal, now: now, previous: nil) == nil)
        try write(checked: observed)
        try FileManager.default.copyItem(at: files.root.appendingPathComponent(".t3/caches/codex.json"),
                                         to: files.root.appendingPathComponent(".t3/caches/codex_w.json"))
        #expect(try await active.read(.codexWork, now: now).windows.isEmpty)
        #expect(try await active.readCodexCredits(.codexWork, now: now, previous: nil) == nil)
        let reading = try await active.read(.codexPersonal, now: now)
        #expect(reading.windows.first?.remaining == 64)
        let credits = try #require(try await active.readCodexCredits(.codexPersonal, now: now, previous: nil))
        var saved = AppSnapshot()
        saved.accounts[.codexPersonal] = reading
        saved.codexResetCredits = [.codexPersonal: credits]
        let stopped = collector(.linuxStopped(installed: installed))
        let retained = await stopped.restoringQuotaAccounts(in: saved, now: now)
        #expect(retained.accounts[.codexPersonal]?.windows == reading.windows)
        #expect(retained.statuses[AccountID.codexPersonal.rawValue]?.isStale(at: now) == true)
        #expect(try await stopped.readCodexCredits(.codexPersonal, now: now, previous: credits)?.cached == true)
        for state in [QuotaWriter.linuxBlocked("The T3 package changed."), .linuxStopped(installed: now)] {
            let replaced = collector(state)
            let restored = await replaced.restoringQuotaAccounts(in: saved, now: now)
            #expect(restored.accounts[.codexPersonal]?.windows.isEmpty == true)
            #expect(try await replaced.readCodexCredits(.codexPersonal, now: now, previous: credits) == nil)
        }
    }

#if os(Linux)
    @Test func aPackageChangeOrAmbiguousServerInvalidatesTheWriter() {
        let install = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = LinuxQuotaWriter.archiveHashes["0.1.14_nightly.20261202.5597-1"]
        let current = LinuxQuotaWriter.archiveHashes["0.1.15_nightly.20261206.5838-1"]
        #expect(previous == "0006a8349ffad4e03617c77563ca7f26e656a9af99b0d61ae4fc133a7f8cb0bb")
        #expect(current == "c76d5c226864625b4e314cf7bc18b740c7ba184fd9a142e617f61be34966fb3e")
        #expect(LinuxQuotaWriter.archiveHashes["0.1.15_nightly.20261206.5838-2"] == nil)
        #expect(LinuxQuotaWriter.unverifiedBuildMessage("1.2.3_nightly.20261207.6000-2").contains("1.2.3-nightly.20261207.6000"))
        #expect(!LinuxQuotaWriter.unverifiedBuildMessage("bad/package").contains("bad/package"))
        for starts in [nil, [install.addingTimeInterval(-1)], [install, install.addingTimeInterval(5)]] {
            #expect(LinuxQuotaWriter.classify(installed: install, serverStarts: starts) == .linuxBlocked(LinuxQuotaWriter.changed))
        }
        #expect(LinuxQuotaWriter.classify(installed: install, serverStarts: []) == .linuxStopped(installed: install))
        #expect(LinuxQuotaWriter.classify(installed: install, serverStarts: [install.addingTimeInterval(3)]).activeSince ==
                install.addingTimeInterval(4))
    }
#endif
}
