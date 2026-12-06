import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import Security
#endif
import Testing
@testable import PromptFuelCore

@Suite struct ReportingScopeTests {
    private let now = Date(timeIntervalSince1970: 1_769_947_200) // February 1, 2026 at 12:00 UTC.

    private struct Step {
        var path: String
        var json: String = "{}"
        var status: Int = 200
        var retry: String?
    }

    private actor Server {
        private var steps: [Step]
        private(set) var requests: [URLRequest] = []
        init(_ steps: [Step]) { self.steps = steps }

        func fetch(_ request: URLRequest) throws -> BillingHTTPReply {
            requests.append(request)
            let step = try #require(steps.isEmpty ? nil : steps.removeFirst())
            #expect(step.path == request.url?.path)
            return BillingHTTPReply(data: Data(step.json.utf8), status: step.status, retryAfter: step.retry)
        }
    }

    private func setup(_ steps: [Step], key: String? = "fixture", now nowOverride: Date? = nil) -> (BillingCollector, Server) {
        let server = Server(steps)
        let date = nowOverride ?? now
        return (BillingCollector(fetch: { try await server.fetch($0) }, credential: { _ in key }, clock: { date }), server)
    }

    #if canImport(Security)
    @Test func billingDoesNotWaitForCursorConsent() async throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let dialog = Task.detached {
            try BillingCredentials.withInteraction(true) {
                entered.signal()
                _ = release.wait(timeout: .now() + 2)
            }
        }
        defer { release.signal() }
        try #require(entered.wait(timeout: .now() + 2) == .success)
        #expect {
            try BillingCredentials.withoutInteraction {}
        } throws: { error in
            if case SourceFailure.credentialBusy = error { return true }
            return false
        }
        release.signal()
        try await dialog.value
        try BillingCredentials.withoutInteraction {}
    }

    #endif

    @Test func keychainScopeAndUnconfiguredProvider() async throws {
        #expect(!BillingCredentials.isValid("a\rb"))
        #expect(!BillingCredentials.isValid(String(repeating: "x", count: 4097)))
        #if canImport(Security)
        for id in BillingID.allCases {
            let selector = BillingCredentials.query(id)
            #expect(selector[kSecAttrAccount as String] as? String == id.rawValue)
            #expect(selector[kSecAttrService as String] as? String == "io.github.dileep-kishore.PromptFuel.billing.v1")
        }
        #endif
        let (reader, server) = setup([], key: nil)
        for id in BillingID.allCases {
            let row = try await reader.read(id, now: now)
            #expect(row.observedAt == nil && row.spend7USD == nil && row.balanceUSD == nil)
        }
        #expect(await server.requests.isEmpty)
    }

    #if os(Linux)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PROMPTFUEL_LOOPBACK_TLS"] == "1"))
    func isolatedHTTPS() async throws {
        let hosts = try String(contentsOfFile: "/etc/hosts", encoding: .utf8)
        try #require(hosts == "127.0.0.1 localhost api.anthropic.com api.openai.com openrouter.ai\n")
        let origin = "https://api.anthropic.com/api/oauth/profile"
        func request(_ suffix: String) -> URLRequest {
            var request = URLRequest(url: URL(string: origin + suffix)!)
            request.setValue("Bearer ephemeral-fixture", forHTTPHeaderField: "Authorization")
            return request
        }
        let success = try await BillingHTTP.fetch(request(""))
        #expect(success.status == 200 && success.data == Data("verified".utf8))
        let redirect = try await BillingHTTP.fetch(request("?redirect"))
        #expect(redirect.status == 302 && redirect.data.isEmpty && redirect.retryAfter == "120")
        do {
            _ = try await BillingHTTP.fetch(request("?oversized"))
            Issue.record("The transport accepted an oversized response.")
        } catch let failure as SourceFailure {
            #expect(failure.localizedDescription == BillingHTTP.tooLarge.localizedDescription)
        }
        let invalidCertificate = URLRequest(url: URL(string: "https://api.openai.com/v1/organization/costs")!)
        await #expect(throws: SourceFailure.self) { try await BillingHTTP.fetch(invalidCertificate) }
        let inFlight = Task { try await BillingHTTP.fetch(request("?slow")) }
        try await Task.sleep(for: .milliseconds(100))
        inFlight.cancel()
        await #expect(throws: CancellationError.self) { try await inFlight.value }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PROMPTFUEL_PRIVATE_KEYRING_TEST"] == "1"))
    func isolatedSecretServiceRevisions() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = try #require(env["HOME"])
        try #require(root.hasPrefix("/tmp/") && env["XDG_RUNTIME_DIR"] == root + "/run")
        try #require(env["XDG_STATE_HOME"] == root + "/state" && env["GNOME_KEYRING_CONTROL"] == root + "/run/keyring")
        let provider = BillingID.openRouter
        let url = PromptFuelPaths.supportDirectory.appendingPathComponent("Credentials/billing-" + provider.rawValue + ".json")
        if env["PROMPTFUEL_KEYRING_PHASE"] == "recovered" {
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            let revision = try #require(saved?["active"] as? String)
            #expect(BillingCredentials.binding(provider) == .verified(revision))
            try BillingCredentials.remove(provider)
            #expect(BillingCredentials.binding(provider) == .absent)
            #expect(try BillingCredentials.load(provider) == nil)
            return
        }
        try #require(env["PROMPTFUEL_KEYRING_PHASE"] == "editing")
        try #require(BillingCredentials.binding(provider) == .absent)
        let key = UUID().uuidString + UUID().uuidString
        try BillingCredentials.save(key, for: provider)
        let first = BillingCredentials.binding(provider)
        guard case .verified = first else { Issue.record("First revision was missing."); return }
        #expect(try BillingCredentials.load(provider) == key)
        let replaced = UUID().uuidString + UUID().uuidString
        try BillingCredentials.save(replaced, for: provider)
        let current = BillingCredentials.binding(provider)
        guard case .verified(let revision) = current else { Issue.record("Replacement revision was missing."); return }
        #expect(current != first)
        #expect(try BillingCredentials.load(provider) == replaced)
        let dialog = URL(fileURLWithPath: root).appendingPathComponent("cancel-prompt")
        try Data("#!/bin/sh\n[ \"$1\" = --password ] && [ \"$#\" = 2 ] || exit 65\nexit 1\n".utf8).write(to: dialog)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dialog.path)
        await #expect(throws: SourceFailure.self) { try await BillingCredentials.edit(provider, dialog: dialog) }
        #expect(BillingCredentials.binding(provider) == current)

        let metadata = try Data(contentsOf: url)
        let text = String(decoding: metadata, as: UTF8.self)
        #expect(!text.contains(key) && !text.contains(replaced) && text.contains(revision))
        let interrupted = ["active": UUID().uuidString, "target": revision, "pending": true] as [String: Any]
        try JSONSerialization.data(withJSONObject: interrupted).write(to: url)
        #expect(BillingCredentials.binding(provider) == current)
        let repaired = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(repaired?["active"] as? String == revision && repaired?["pending"] as? Bool == false)

        let lock = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/gdbus"),
            arguments: ["call", "--session", "--dest", "org.freedesktop.secrets", "--object-path", "/org/freedesktop/secrets",
                        "--method", "org.freedesktop.Secret.Service.Lock", "[objectpath '/org/freedesktop/secrets/collection/login']"],
            environment: env, timeout: 3)
        try #require(lock.status == 0)
        #expect(BillingCredentials.binding(provider) == .unavailable)
        #expect(throws: SourceFailure.self) { try BillingCredentials.load(provider) }
        #expect(throws: SourceFailure.self) { try BillingCredentials.save("replacement", for: provider) }
        let lockedMetadata = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(lockedMetadata?["active"] as? String == revision)

    }
    #endif

    @Test func actualZeroAndKeyBudgetAndCompletedPeriods() async throws {
        let (reader, server) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":20,"total_usage":20}}"#),
            .init(path: "/api/v1/key", json: #"{"data":{"limit_remaining":4.20}}"#),
            .init(path: "/api/v1/activity", json: #"{"data":[{"date":"2026-01-02","usage":0.5},{"date":"2026-01-24","usage":5},{"date":"2026-01-25 00:00:00","usage":2.1},{"date":"2026-01-31","usage":1.4,"byok_usage_inference":10.5}]}"#),
        ])
        let row = try await reader.read(.openRouter, now: now)
        #expect(row.balanceUSD == 0 && row.keyBudgetUSD == 4.2)
        #expect(row.spend7USD == 3.5 && row.spend30USD == 9)
        #expect(row.observedAt == now)
        let requests = await server.requests
        #expect(requests.count == 3 && requests.allSatisfy { $0.url?.host == "openrouter.ai" })
    }

    @Test func regularKeyCannotImpersonateAccountWallet() async throws {
        let (reader, server) = setup([
            .init(path: "/api/v1/credits", status: 403),
            .init(path: "/api/v1/key", json: #"{"data":{"limit_remaining":0}}"#),
        ])
        let row = try await reader.read(.openRouter, now: now)
        #expect(row.balanceUSD == nil && row.keyBudgetUSD == 0 && row.spend7USD == nil)
        #expect(row.observation(for: .wallet).note?.contains("Management key") == true)
        #expect(row.observation(for: .spend).note == row.observation(for: .wallet).note)
        #expect(row.observation(for: .keyBudget).note == nil)
        #expect(await server.requests.count == 2)

        let earlier = now.addingTimeInterval(-3600)
        var previous = BillingReading(provider: .openRouter, balanceUSD: 15, keyBudgetUSD: 5,
                                      spend7USD: 1, spend30USD: 3, observedAt: earlier)
        previous.spendPeriodEnd = BillingPeriod(now: now).end
        let (limited, limitedServer) = setup([
            .init(path: "/api/v1/credits", status: 403),
            .init(path: "/api/v1/key", status: 429, retry: "600")
        ])
        let partial = try await limited.read(.openRouter, now: now)
        let restored = partial.mergingLastGood(previous, at: now)
        #expect(restored.balanceUSD == nil && restored.spend7USD == nil && restored.spend30USD == nil)
        #expect(restored.observation(for: .wallet).state == .unavailable)
        #expect(restored.observation(for: .spend).state == .unavailable)
        #expect(restored.keyBudgetUSD == 5 && restored.observation(for: .keyBudget).observedAt == earlier)
        #expect(restored.observation(for: .keyBudget).state == .cached)
        #expect(restored.observation(for: .keyBudget).note == SourceFailure.retryAfter(now).errorDescription)
        #expect(restored.observedAt == nil && restored.retryAt == now.addingTimeInterval(600))
        #expect(restored.latestObservation(at: now)?.observedAt == earlier && restored.latestObservation(at: now)?.state == .cached)
        #expect(await limitedServer.requests.count == 2)
    }

    @Test func optionalKeyLookupFailureKeepsWalletAndIndependentHistory() async throws {
        let (reader, _) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":5,"total_usage":1}}"#),
            .init(path: "/api/v1/key", status: 500),
            .init(path: "/api/v1/activity", json: #"{"data":[{"date":"2026-01-31","usage":1}]}"#),
        ])
        let row = try await reader.read(.openRouter, now: now)
        #expect(row.balanceUSD == 4 && row.keyBudgetUSD == nil)
        #expect(row.spend7USD == 1 && row.spend30USD == 1 && row.note != nil)
    }

    @Test func walletTimeoutDoesNotPublishAFreshReading() async throws {
        let reader = BillingCollector(fetch: { _ in throw SourceFailure.timeout }, credential: { _ in "fixture" })
        do {
            _ = try await reader.read(.openRouter, now: now)
            Issue.record("Timeout published a new wallet timestamp")
        } catch SourceFailure.timeout {}
    }

    @Test func partialRouterUpdatesKeepCompatibleSpendWithItsOriginalTime() async throws {
        let (originalReader, _) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":20,"total_usage":2}}"#),
            .init(path: "/api/v1/key", json: #"{"data":{"limit_remaining":4}}"#),
            .init(path: "/api/v1/activity", json: #"{"data":[{"date":"2026-01-31","usage":2}]}"#)
        ])
        let previous = try await originalReader.read(.openRouter, now: now)
        let later = now.addingTimeInterval(3600)
        let (refreshReader, _) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":20,"total_usage":3}}"#),
            .init(path: "/api/v1/key", json: #"{"data":{"limit_remaining":3}}"#),
            .init(path: "/api/v1/activity", status: 500)
        ], now: later)
        let incoming = try await refreshReader.read(.openRouter, now: later)
        let result = incoming.mergingLastGood(previous, at: later)
        #expect(previous.spend7USD == 2 && result.balanceUSD == 17)
        #expect(result.spend7USD == 2 && result.spend30USD == 2)
        #expect(!previous.details.isEmpty && result.details == previous.details)
        #expect(result.spendDetails(days: 7, at: later).first == Fact("Completed UTC dates", "2026-01-25 through 2026-01-31"))
        #expect(result.spendDetails(days: 30, at: later) == previous.details)
        #expect(result.spendDetails(days: 7, at: later.addingTimeInterval(86400)).isEmpty)
        #expect(result.observation(for: .spend).state == .cached && result.observation(for: .spend).observedAt == now)
        #expect(result.observation(for: .spend).note?.contains("500") == true && result.observation(for: .wallet).note == nil)
        #expect(result.observation(for: .wallet).observedAt == later && result.observedAt == later)
        #expect(incoming.mergingLastGood(nil, at: later).spend(days: 7, at: later) == nil)
        #expect(result.spend(days: 7, at: later) == 2 && result.spend(days: 30, at: later.addingTimeInterval(86400)) == nil)
        #expect(incoming.mergingLastGood(previous, at: later.addingTimeInterval(86400)).spend30USD == nil)
        let (forbidden, _) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":20,"total_usage":3}}"#),
            .init(path: "/api/v1/key", status: 403),
            .init(path: "/api/v1/activity", status: 403)
        ], now: later)
        let denied = try await forbidden.read(.openRouter, now: later).mergingLastGood(result, at: later)
        #expect(denied.keyBudgetUSD == nil && denied.spend7USD == nil && denied.spend30USD == nil)
        #expect(denied.balanceUSD == 17)
        #expect(denied.observation(for: .spend).state == .unavailable)
        #expect(denied.observation(for: .spend, at: later.addingTimeInterval(86400)).note == "This key cannot read account Activity.")

        let tomorrow = now.addingTimeInterval(86400)
        let (rateLimited, _) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":20,"total_usage":5}}"#),
            .init(path: "/api/v1/key", status: 429, retry: "600")
        ], now: tomorrow)
        let limited = try await rateLimited.read(.openRouter, now: tomorrow)
        let changedPeriod = limited.mergingLastGood(result, at: tomorrow)
        #expect(changedPeriod.balanceUSD == 15 && changedPeriod.keyBudgetUSD == 3)
        #expect(changedPeriod.observation(for: .keyBudget).state == .cached)
        #expect(changedPeriod.observation(for: .keyBudget).observedAt == later)
        #expect(changedPeriod.spend7USD == nil && changedPeriod.spend30USD == nil)
        let skipped = limited.mergingLastGood(denied, at: tomorrow)
        #expect(skipped.observation(for: .spend, at: tomorrow).note == "This key cannot read account Activity.")
        #expect(skipped.spend(days: 7, at: tomorrow) == nil && skipped.balanceUSD == 15)
        #expect(previous.mergingLastGood(skipped, at: now).observation(for: .spend, at: now).note == nil)
    }

    @Test func olderSnapshotNeedsAnExactCompletedPeriodBeforeShowingSpend() throws {
        var legacy = BillingReading(provider: .openAI, spend7USD: 1.05, spend30USD: 3.75, observedAt: now)
        #expect(legacy.spend(days: 7, at: now) == nil)
        legacy.details = [Fact("Completed UTC dates", "2026-01-02 through 2026-01-31")]
        let restored = try JSONDecoder().decode(BillingReading.self, from: JSONEncoder().encode(legacy))
        #expect(restored.spend(days: 30, at: now) == 3.75)
        #expect(restored.observation(for: .spend, at: now).observedAt == now)
        let tomorrow = now.addingTimeInterval(86400)
        #expect(restored.spend(days: 7, at: tomorrow) == nil)
        #expect(restored.observation(for: .spend, at: tomorrow).observedAt == nil)
    }

    @Test func lateRateLimitPreservesBalanceAndStopsRequests() async throws {
        let (reader, server) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":99,"total_usage":1.01}}"#),
            .init(path: "/api/v1/key", status: 429, retry: "90000"),
        ])
        let row = try await reader.read(.openRouter, now: now)
        #expect(row.balanceUSD == 97.99 && row.keyBudgetUSD == nil && row.retryAt == now.addingTimeInterval(90_000))
        #expect(await server.requests.count == 2)
    }

    @Test func permissionFailureAndRetryDateAreDifferent() async throws {
        let (denied, _) = setup([.init(path: "/v1/organization/costs", status: 403)])
        do {
            _ = try await denied.read(.openAI, now: now)
            Issue.record("Denied organization returned dollar values")
        } catch SourceFailure.identityChanged {}
        for (wallet, key) in [(200, 401), (403, 401), (403, 403), (401, 200)] {
            let (reader, server) = setup([
                .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":5,"total_usage":1}}"#, status: wallet),
                .init(path: "/api/v1/key", status: key)
            ])
            do {
                _ = try await reader.read(.openRouter, now: now)
                Issue.record("OpenRouter retained billing access after wallet \(wallet), key \(key)")
            } catch SourceFailure.identityChanged {}
            #expect(await server.requests.count == (wallet == 401 ? 1 : 2))
        }
        let retryAt = now.addingTimeInterval(600)
        let (limited, _) = setup([.init(path: "/v1/organization/costs", status: 503, retry: "600")])
        do {
            _ = try await limited.read(.openAI, now: now)
            Issue.record("Retry-After was lost")
        } catch SourceFailure.retryAfter(let until) {
            #expect(until == retryAt)
        }
        #expect(BillingHTTP.retryDate("Sun, 01 Feb 2026 12:10:00 GMT", received: now) == retryAt)
    }

    @Test func openAIPagesKeepOneFixedUTCRangeAndNoBalance() async throws {
        let midnight = Int(floor(now.timeIntervalSince1970 / 86400) * 86400)
        let old = midnight - 8 * 86400, recent = midnight - 7 * 86400
        let first = """
        {"data":[{"start_time":\(old),"end_time":\(old+86400),"results":[{"amount":{"currency":"usd","value":9.20}}]}],"has_more":true,"next_page":"a+b&offset=3"}
        """
        let next = """
        {"data":[{"start_time":\(recent),"end_time":\(recent+86400),"results":[{"amount":{"currency":"usd","value":2.37}}]}],"has_more":false,"next_page":null}
        """
        let (reader, server) = setup([.init(path: "/v1/organization/costs", json: first), .init(path: "/v1/organization/costs", json: next)])
        let row = try await reader.read(.openAI, now: now)
        #expect(row.balanceUSD == nil && row.spend7USD == 2.37 && row.spend30USD == 11.57)
        let requests = await server.requests
        #expect(requests.count == 2)
        for request in requests {
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems
            #expect(query?.first { $0.name == "start_time" }?.value == String(midnight-30*86400))
            #expect(query?.first { $0.name == "end_time" }?.value == String(midnight))
            #expect(request.url?.host == "api.openai.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        }
        let nextQuery = URLComponents(url: try #require(requests.last?.url), resolvingAgainstBaseURL: false)?.queryItems
        #expect(nextQuery?.first { $0.name == "page" }?.value == "a+b&offset=3")
        #expect(requests.last?.url?.absoluteString.contains("a%2Bb%26offset%3D3") == true)
    }

    @Test func anthropicCentsWatermarkAndReportedDays() async throws {
        let body = """
        {"data":[{"starting_at":"2026-01-02T00:00:00Z","ending_at":"2026-01-03T00:00:00Z","cost":{"currency":"USD","amount":"100.550000"}},{"starting_at":"2026-01-31T00:00:00Z","ending_at":"2026-02-01T00:00:00Z","cost":{"currency":"USD","amount":"234.450000"}}],"has_more":false,"next_page":null,"data_refreshed_at":"2026-02-01T10:00:00.000Z"}
        """
        let (reader, server) = setup([.init(path: "/v1/organizations/analytics/cost", json: body)])
        let row = try await reader.read(.anthropic, now: now)
        #expect(row.balanceUSD == nil && row.spend7USD == 2.3445 && row.spend30USD == 3.35)
        #expect(row.observedAt == now)
        #expect(row.publishedAt == now.addingTimeInterval(-7200))
        var delayed = row
        delayed.publishedAt = try #require(BillingPeriod.instant("2026-01-31T22:00:00Z"))
        #expect(delayed.hasPartialSpend && delayed.spend(days: 7, at: now) == 2.3445)
        delayed.publishedAt = try #require(BillingPeriod.instant("2026-01-15T00:00:00Z"))
        #expect(delayed.spend(days: 7, at: now) == nil && delayed.spend(days: 30, at: now) == 3.35)
        #expect(delayed.latestObservation(at: now)?.observedAt == now)
        delayed.publishedAt = BillingPeriod(now: now).start
        #expect(delayed.spend(days: 30, at: now) == nil && delayed.latestObservation(at: now) == nil)
        delayed.publishedAt = nil
        #expect(delayed.spend(days: 30, at: now) == nil && delayed.observation(for: .spend, at: now).observedAt == nil)
        #expect(row.observation(for: .spend).observedAt == now)
        let request = try #require(await server.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "fixture")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "analytics-usage-cost-2026-08-24")
    }

    @Test func incompleteOrWrongCurrencyCannotBecomeAConfirmedZero() async throws {
        let badInputs = [
            #"{"data":[],"has_more":false,"data_refreshed_at":null}"#,
            #"{"data":[],"has_more":false}"#,
            #"{"data":[],"has_more":true,"next_page":null,"data_refreshed_at":"2026-02-01T01:00:00Z"}"#,
            #"{"data":[{"starting_at":"2026-01-31T00:00:00Z","ending_at":"2026-02-01T00:00:00Z","cost":{"currency":"EUR","amount":"1"}}],"has_more":false,"data_refreshed_at":"2026-02-01T01:00:00Z"}"#,
            #"{"data":[{"starting_at":"2026-01-31T00:00:00Z","ending_at":"2026-02-01T00:00:00Z","cost":{"currency":"USD","amount":"1 USD"}}],"has_more":false,"data_refreshed_at":"2026-02-01T01:00:00Z"}"#,
        ]
        for body in badInputs {
            let (reader, _) = setup([.init(path: "/v1/organizations/analytics/cost", json: body)])
            do { _ = try await reader.read(.anthropic, now: now); Issue.record("Malformed report accepted") }
            catch SourceFailure.unavailable {}
        }
        let (reader, _) = setup([.init(path: "/v1/organizations/analytics/cost", json: #"{"data":[],"has_more":false,"data_refreshed_at":"2026-02-01T01:00:00Z"}"#)])
        let zero = try await reader.read(.anthropic, now: now)
        #expect(zero.balanceUSD == nil && zero.spend7USD == 0 && zero.spend30USD == 0)

        let (router, server) = setup([
            .init(path: "/api/v1/credits", json: #"{"data":{"total_credits":5,"total_usage":1}}"#),
            .init(path: "/api/v1/key", json: #"{"data":{"limit_remaining":2}}"#),
            .init(path: "/api/v1/activity", json: #"{"data":[{"date":"2026-01-31","usage":1.4},{"date":"2026-02-01","usage":0.2}]}"#)
        ])
        let mixedPeriod = try await router.read(.openRouter, now: now)
        #expect(mixedPeriod.balanceUSD == 4 && mixedPeriod.keyBudgetUSD == 2)
        #expect(mixedPeriod.spend7USD == nil && mixedPeriod.spend30USD == nil)
        #expect(mixedPeriod.observation(for: .spend).state == .transient)
        #expect(await server.requests.count == 3)
    }
}
