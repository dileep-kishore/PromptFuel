import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PromptFuelCore

@Suite struct CursorBotDashboardTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Profile {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var bindings: URL { home.appendingPathComponent("bindings") }

        init() throws {
            try write(#"{"providerInstances":{"cursor":{"driver":"cursor","enabled":true,"usageAccess":"allowed"}}}"#, ".t3/userdata/settings.json")
            try select(id: 17)
        }

        func select(id: Int) throws {
            try write(#"{"authInfo":{"userId":\#(id),"email":"cursor@example.test"}}"#, ".cursor/cli-config.json")
        }

        func write(_ json: String, _ path: String) throws {
            let file = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(json.utf8).write(to: file, options: .atomic)
        }

        func dashboard(owner: String = #"{"email":"CURSOR@example.test","userId":"17"}"#,
                       status: Int = 200, retry: String? = nil, expectConsent: Bool = false, beforeSandReturns: (@Sendable () throws -> Void)? = nil,
                       sand: String) -> CursorBotDashboard {
            CursorBotDashboard(home: home, bindingsDirectory: bindings, credential: { interactive in
                #expect(interactive == expectConsent)
                return "fixture"
            }) { request in
                #expect(request.httpMethod == "POST")
                #expect(request.url?.host == "api2.cursor.sh")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
                #expect(request.value(forHTTPHeaderField: "Connect-Protocol-Version") == "1")
                #expect(request.httpBody == Data("{}".utf8))
                if request.url?.path == "/aiserver.v1.DashboardService/GetMe" {
                    return BillingHTTPReply(data: Data(owner.utf8), status: 200, retryAfter: nil)
                }
                #expect(request.url?.path == "/aiserver.v1.DashboardService/GetSandUsageStatus")
                try beforeSandReturns?()
                return BillingHTTPReply(data: Data(sand.utf8), status: status, retryAfter: retry)
            }
        }
    }

    @Test func readsTheSignedInDashboardAndPreservesZeroMissingSharedAndTrial() async throws {
        let profile = try Profile()
        defer { try? FileManager.default.removeItem(at: profile.home) }
        let end = now.addingTimeInterval(3600)
        let reset = ISO8601DateFormatter().string(from: end)
        let paid = profile.dashboard(sand: #"{"hasNonZeroIncludedLimit":true,"usagePercent":37.5,"nextResetTimestampUtc":"\#(reset)"}"#)
        #expect(throws: SourceFailure.self) { try paid.verifiedIdentity() }
        let allowance = try await paid.read(now: now)
        #expect(allowance.remaining == 62.5 && allowance.reset == end && !allowance.shared)
        let noReset = profile.dashboard(sand: #"{"includedLimitZero":false,"isUnified":true,"usagePercent":37.5,"nextResetTimestampUtc":"","sandTrialExpiresAt":""}"#)
        let undated = try await noReset.read(now: now)
        #expect(undated.shared && undated.remaining == 62.5 && undated.reset == nil && undated.trialExpiresAt == nil)
        #expect(try paid.verifiedIdentity() == allowance.identity)
        let unified = profile.dashboard(sand: #"{"includedLimitZero":false,"isUnified":true,"usagePercent":100,"nextResetTimestampUtc":"\#(reset)"}"#)
        let exhausted = try await unified.read(now: now)
        let allowedOnce = profile.dashboard(expectConsent: true, sand: #"{"includedLimitZero":false,"usagePercent":100}"#)
        #expect(try await allowedOnce.read(now: now, interactive: true).remaining == 0)
        #expect(!CursorBotDashboard.needsPermission("The Cursor dashboard returned HTTP 429."))
        #expect(exhausted.shared && exhausted.remaining == 0)
        let unused = profile.dashboard(sand: #"{"includedLimitZero":false,"usagePercent":0}"#)
        #expect(try await unused.read(now: now).remaining == 100)

        let trial = profile.dashboard(sand: #"{"hasNonZeroIncludedLimit":true,"includedLimitZero":true,"usagePercent":10,"nextResetTimestampUtc":"\#(reset)","sandTrialExpiresAt":"\#(reset)"}"#)
        let trialReading = try await trial.read(now: now)
        #expect(trialReading.remaining == 90 && trialReading.reset == nil && trialReading.trialExpiresAt == end)
        let ended = try await trial.read(now: end)
        #expect(ended.remaining == nil && ended.trialExpiresAt == end)
        let missing = profile.dashboard(sand: #"{"includedLimitZero":true,"usagePercent":0}"#)
        #expect(try await missing.read(now: now).remaining == nil)
        for malformed in ["{}", #"{"includedLimitZero":false}"#, #"{"includedLimitZero":false,"usagePercent":-10}"#] {
            await #expect(throws: SourceFailure.self) { try await profile.dashboard(sand: malformed).read(now: now) }
        }
    }

    @Test func rejectsDifferentOwnerChangedProfileAndPreservesRetryAfter() async throws {
        let profile = try Profile()
        defer { try? FileManager.default.removeItem(at: profile.home) }
        let payload = #"{"hasNonZeroIncludedLimit":true,"usagePercent":10}"#
        let alien = profile.dashboard(owner: #"{"email":"cursor@example.test","userId":18}"#,
                                      beforeSandReturns: { Issue.record("Mismatched accounts must stop before the Bot request") }, sand: payload)
        await #expect(throws: SourceFailure.self) { try await alien.read(now: now) }
        let swapped = profile.dashboard(beforeSandReturns: { try profile.select(id: 18) }, sand: payload)
        await #expect(throws: SourceFailure.self) { try await swapped.read(now: now) }
        #expect(!FileManager.default.fileExists(atPath: profile.bindings.appendingPathComponent("grok").path))
        try profile.select(id: 17)
        let hold = profile.dashboard(status: 429, retry: "600", sand: "")
        let before = Date()
        do {
            _ = try await hold.read(now: now)
            Issue.record("Expected a server hold")
        } catch SourceFailure.retryAfter(let date) {
            #expect(date >= before.addingTimeInterval(600) && date <= Date().addingTimeInterval(600))
        }
        let valid = profile.dashboard(sand: payload)
        let key = "cursorBotAllowance"
        var saved = AppSnapshot()
        saved.cursorBotAllowance = try await valid.read(now: now)
        let deadline = now.addingTimeInterval(600)
        saved.statuses[key] = SourceStatus(lastSuccess: now, lastAttempt: now, retryAt: deadline,
            message: "Connect Cursor to allow PromptFuel to read the selected CLI sign-in in Keychain.")
        try profile.select(id: 18)
        let cleared = valid.restoringAllowance(in: saved)
        #expect(cleared.cursorBotAllowance == nil && cleared.statuses[key]?.localProfileUnavailable == true)
        #expect(cleared.statuses[key]?.lastAttempt == nil && cleared.statuses[key]?.retryAt == deadline)
        #expect(!CursorBotDashboard.needsPermission(cleared.statuses[key]?.message))
        #expect(throws: SourceFailure.self) { try valid.verifiedIdentity() }
        try profile.select(id: 17)
        let restored = valid.restoringAllowance(in: cleared)
        #expect(restored.statuses[key]?.message == nil && restored.statuses[key]?.retryAt == deadline)
        try profile.write(#"{"driver":"cursor","instanceId":"cursor","auth":{"status":"authenticated"},"usageLimits":{"needsUsageAccess":true}}"#, ".t3/caches/cursor.json")
        #expect(throws: SourceFailure.self) { try valid.verifiedIdentity() }
        await #expect(throws: SourceFailure.self) { try await valid.read(now: now) }
    }
}
