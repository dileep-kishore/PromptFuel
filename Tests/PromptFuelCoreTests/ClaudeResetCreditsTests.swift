import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import PromptFuelCore

@Suite struct ClaudeResetCreditsTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let token = Data(#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":1900000000000}}"#.utf8)
    private static let profile = #"{"account":{"uuid":"alice","email":"work@example.test"},"organization":{"uuid":"lab"}}"#
    private static let empty = #"{"cedar_ember":{"eligible":true,"grants":[]}}"#

    private struct Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var bindings: URL { home.appendingPathComponent("bindings") }
        var selectedProfile: URL { home.appendingPathComponent(".claude.json") }
        let identity = QuotaIdentity(email: "work@example.test", organization: "lab", subject: "alice").digest

        init() throws {
            let userData = home.appendingPathComponent(".t3/userdata")
            try FileManager.default.createDirectory(at: userData, withIntermediateDirectories: true)
            try Data(#"{"providerInstances":{"claudeAgent":{"driver":"claudeAgent","usageAccess":"allowed"}}}"#.utf8)
                .write(to: userData.appendingPathComponent("settings.json"))
            try Data(#"{"oauthAccount":{"accountUuid":"alice","emailAddress":"work@example.test","organizationUuid":"lab"}}"#.utf8)
                .write(to: selectedProfile)
            _ = try QuotaBindings(directory: bindings).matchesOrEnrolls(.claudeWork, digest: identity)
        }

        func reader(credential: @escaping @Sendable (Bool) throws -> Data = { _ in token },
                    consent: ProviderConsent? = nil,
                    fetch: @escaping @Sendable (URLRequest) async throws -> BillingHTTPReply) -> ClaudeResetCredits {
            ClaudeResetCredits(home: home, bindingsDirectory: bindings, credential: credential,
                               version: { _ in "2.1.337" }, fetch: fetch, clock: { now }, consent: consent)
        }
        func clean() { try? FileManager.default.removeItem(at: home) }
    }

    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var requests = [URLRequest]()
        private var access = [Bool]()
        func append(_ request: URLRequest) { lock.withLock { requests.append(request) } }
        func consent(_ interactive: Bool) { lock.withLock { access.append(interactive) } }
        var reads: [Bool] { lock.withLock { access } }
        var sent: [URLRequest] { lock.withLock { requests } }
    }

    @Test func securityPasswordDecodesHexOutput() {
        let json = Data(#"{"claudeAiOauth":{"accessToken":"café"}}"#.utf8)
        let hex = Data((json.map { String(format: "%02x", $0) }.joined() + "\n").utf8)
        #expect(ClaudeResetCredits.securityPassword(hex) == json)
        #expect(ClaudeResetCredits.securityPassword(Self.token + Data("\n".utf8)) == Self.token)
    }

    @Test func accountBoundReadUsesTheSameTokenAndOnlyConnectAsksForConsent() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let versioned = fixture.home.appendingPathComponent(".local/share/claude/versions/2.1.337")
        let launcher = fixture.home.appendingPathComponent(".local/bin/claude")
        for directory in [versioned.deletingLastPathComponent(), launcher.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data().write(to: versioned)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: versioned.path)
        try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: versioned)
        let installed = try await ClaudeResetCredits.installedVersion(home: fixture.home)
        #expect(installed == "2.1.337")
        try FileManager.default.removeItem(at: launcher)
        try Data("#!/bin/sh\n[ \"$1\" = --version ] || exit 64\necho '2.1.338 (Claude Code)'\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        #expect(try await ClaudeResetCredits.installedVersion(home: fixture.home) == "2.1.338")
        #if os(Linux)
        try Data("#!/bin/sh\necho unknown\n".utf8).write(to: launcher)
        do {
            _ = try await ClaudeResetCredits.installedVersion(home: fixture.home)
            Issue.record("Invalid local CLI output must leave Connect eligible for an immediate retry.")
        } catch SourceFailure.profileUnavailable(let message) {
            #expect(message.contains("Claude Code version"))
        }
        #endif
        let trace = Trace()
        let reader = fixture.reader(credential: { interactive in
            trace.consent(interactive)
            guard interactive else { throw SourceFailure.unavailable(ClaudeResetCredits.permissionNeeded) }
            return Self.token
        }, fetch: { request in
            trace.append(request)
            let data = request.url?.path == "/api/oauth/profile" ? Self.profile : Self.empty
            return BillingHTTPReply(data: Data(data.utf8), status: 200, retryAfter: nil)
        })
        do {
            _ = try await reader.read(now: Self.now)
            Issue.record("Background access should require explicit consent in this fixture.")
        } catch {
            #expect(ClaudeResetCredits.needsPermission(error.localizedDescription))
        }
        #expect(trace.sent.isEmpty)
        let reading = try await reader.read(now: Self.now, interactive: true)
        #expect(trace.reads == [false, true])
        #expect(trace.sent.map(\.url?.absoluteString) == [
            "https://api.anthropic.com/api/oauth/profile", "https://api.anthropic.com/api/oauth/usage?cedar_ember=1"
        ])
        #expect(trace.sent.allSatisfy { request in
            request.httpMethod == "GET" && request.httpBody == nil && request.cachePolicy == .reloadIgnoringLocalCacheData &&
                request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" &&
                request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20" &&
                request.value(forHTTPHeaderField: "User-Agent") == "claude-cli/2.1.337 (external, cli)"
        })
        #expect(reading.identity == fixture.identity && reading.observedAt == Self.now && !reading.cached)
        #expect(reading.inventory == .items([], partial: false))
    }

    @Test func localConsentPrecedesTokenAccessAndIsRevokedOnChangedOwner() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let file = fixture.home.appendingPathComponent("credentials/grant.json")
        let consent = ProviderConsent(url: file)
        let trace = Trace()
        func reader() -> ClaudeResetCredits {
            fixture.reader(credential: { interactive in
                trace.consent(interactive)
                return Self.token
            }, consent: consent, fetch: { request in
                trace.append(request)
                let json = request.url?.path == "/api/oauth/profile" ? Self.profile : Self.empty
                return BillingHTTPReply(data: Data(json.utf8), status: 200, retryAfter: nil)
            })
        }
        await #expect(throws: SourceFailure.self) { try await reader().read(now: Self.now) }
        #expect(trace.reads.isEmpty && trace.sent.isEmpty)
        _ = try await reader().read(now: Self.now, interactive: true)
        _ = try await reader().read(now: Self.now)
        #expect(trace.reads == [true, false] && trace.sent.count == 4)
        let saved = try Data(contentsOf: file)
        #expect(saved.range(of: Self.token) == nil && !String(decoding: saved, as: UTF8.self).contains("example.test"))
        let original = try Data(contentsOf: fixture.selectedProfile)
        try Data(#"{"oauthAccount":{"accountUuid":"other","emailAddress":"other@example.test","organizationUuid":"lab"}}"#.utf8)
            .write(to: fixture.selectedProfile)
        await #expect(throws: SourceFailure.self) { try await reader().read(now: Self.now) }
        try original.write(to: fixture.selectedProfile)
        await #expect(throws: SourceFailure.self) { try await reader().read(now: Self.now) }
        #expect(trace.reads == [true, false] && trace.sent.count == 4)
        _ = try await reader().read(now: Self.now, interactive: true)
        let signedOut = fixture.reader(credential: { _ in throw SourceFailure.profileUnavailable("Signed out.") },
                                       consent: consent, fetch: { _ in throw SourceFailure.timeout })
        await #expect(throws: SourceFailure.self) { try await signedOut.read(now: Self.now) }
        await #expect(throws: SourceFailure.self) { try await reader().read(now: Self.now) }
        #expect(trace.reads == [true, false, true] && trace.sent.count == 6)
        _ = try await reader().read(now: Self.now, interactive: true)
        try consent.revoke()
        await #expect(throws: SourceFailure.self) { try await reader().read(now: Self.now) }
        #expect(trace.reads == [true, false, true, true] && trace.sent.count == 8)
    }

    @Test func localConsentRecoversAfterTemporaryVerificationFailures() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let grant = fixture.home.appendingPathComponent("local-consent/grant.json")
        let consent = ProviderConsent(url: grant)
        let trace = Trace()
        let fetch: @Sendable (URLRequest) async throws -> BillingHTTPReply = { request in
            trace.append(request)
            let body = request.url?.path == "/api/oauth/profile" ? Self.profile : Self.empty
            return BillingHTTPReply(data: Data(body.utf8), status: 200, retryAfter: nil)
        }
        let reader = fixture.reader(credential: { interactive in trace.consent(interactive); return Self.token },
                                    consent: consent, fetch: fetch)
        _ = try await reader.read(now: Self.now, interactive: true)
        let saved = try Data(contentsOf: grant)
        let expired = fixture.reader(credential: { _ in Data(#"{"claudeAiOauth":{"accessToken":"expired","expiresAt":1}}"#.utf8) },
                                     consent: consent, fetch: fetch)
        await #expect(throws: SourceFailure.self) { try await expired.read(now: Self.now) }
        let unreadable = fixture.reader(credential: { _ in throw CocoaError(.fileReadNoPermission) },
                                        consent: consent, fetch: fetch)
        await #expect(throws: SourceFailure.self) { try await unreadable.read(now: Self.now) }
        for url in [fixture.selectedProfile, fixture.bindings.appendingPathComponent(AccountID.claudeWork.rawValue)] {
            let original = try Data(contentsOf: url)
            if url == fixture.selectedProfile { try Data("{".utf8).write(to: url) }
            else { try FileManager.default.removeItem(at: url) }
            await #expect(throws: SourceFailure.self) { try await reader.read(now: Self.now) }
            try original.write(to: url)
        }
        #expect(try Data(contentsOf: grant) == saved)
        #expect(trace.sent.count == 2 && trace.reads == [true])
        _ = try await reader.read(now: Self.now)
        #expect(trace.sent.count == 4 && trace.reads == [true, false])
        try Data("{".utf8).write(to: grant)
        await #expect(throws: SourceFailure.self) { try await reader.read(now: Self.now) }
        #expect(trace.sent.count == 4 && trace.reads == [true, false])
        _ = try await reader.read(now: Self.now, interactive: true)
        _ = try await reader.read(now: Self.now)
        #expect(trace.sent.count == 8 && trace.reads == [true, false, true, false])
        let original = try Data(contentsOf: fixture.selectedProfile)
        try Data(#"{"oauthAccount":null}"#.utf8).write(to: fixture.selectedProfile)
        await #expect(throws: SourceFailure.self) { try await reader.read(now: Self.now) }
        try original.write(to: fixture.selectedProfile)
        await #expect(throws: SourceFailure.self) { try await reader.read(now: Self.now) }
        #expect(trace.sent.count == 8 && trace.reads == [true, false, true, false])
    }

    @Test func missingAndExpiredSignInNeverSendRequests() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        for raw in ["{}", #"{"claudeAiOauth":{"accessToken":"old","expiresAt":1800000000000}}"#] {
            let trace = Trace()
            let reader = fixture.reader(credential: { _ in Data(raw.utf8) }, fetch: { request in
                trace.append(request)
                return BillingHTTPReply(data: Data(), status: 500, retryAfter: nil)
            })
            do {
                _ = try await reader.read(now: Self.now)
                Issue.record("An unusable Claude sign-in should be rejected.")
            } catch SourceFailure.profileUnavailable(let message) {
                #expect(message.contains("Claude Code") && !ClaudeResetCredits.needsPermission(message))
            }
            #expect(trace.sent.isEmpty)
        }
        try FileManager.default.removeItem(at: fixture.bindings.appendingPathComponent(AccountID.claudeWork.rawValue))
        let trace = Trace()
        let pending = fixture.reader(credential: { interactive in trace.consent(interactive); return Self.token }) { request in
            trace.append(request)
            return BillingHTTPReply(data: Data(), status: 500, retryAfter: nil)
        }
        do {
            _ = try await pending.read(now: Self.now)
            Issue.record("The reader must wait for the first binding.")
        } catch SourceFailure.claudeBindingPending {}
        #expect(trace.reads.isEmpty && trace.sent.isEmpty)
    }

    @Test func foreignProfileAndLocalRotationPreventPublication() async throws {
        for variant in ["account", "organization", "rotate during profile", "logout during usage", "logout during consent"] {
            let fixture = try Fixture()
            defer { fixture.clean() }
            let trace = Trace()
            let reader = fixture.reader(credential: { _ in
                if variant == "logout during consent" { try FileManager.default.removeItem(at: fixture.selectedProfile) }
                return Self.token
            }, fetch: { request in
                trace.append(request)
                let profile = request.url?.path == "/api/oauth/profile"
                var body = profile ? Self.profile : Self.empty
                if profile && variant == "account" { body = body.replacingOccurrences(of: "alice", with: "bob") }
                if profile && variant == "organization" { body = body.replacingOccurrences(of: "lab", with: "other") }
                if (profile && variant == "rotate during profile") || (!profile && variant == "logout during usage") {
                    try FileManager.default.removeItem(at: fixture.selectedProfile)
                }
                return BillingHTTPReply(data: Data(body.utf8), status: 200, retryAfter: nil)
            })
            do {
                _ = try await reader.read(now: Self.now, interactive: true)
                Issue.record("An unproven owner should not publish Claude inventory.")
            } catch let error as SourceFailure { #expect(error.invalidatesIdentity) }
            let expected = variant == "logout during consent" ? 0 : variant == "logout during usage" ? 2 : 1
            #expect(trace.sent.count == expected)
        }
    }

    @Test func providerFailuresCannotBecomeACountOrFollowARedirect() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        #if os(Linux)
        let unknown = URLRequest(url: URL(string: "https://other.example.invalid/profile")!)
        await #expect(throws: SourceFailure.self) { try await BillingHTTP.fetch(unknown) }
        #else
        let origin = try #require(URL(string: "https://api.anthropic.com/api/oauth/profile"))
        let location = try #require(URL(string: "https://other.example.invalid/profile"))
        let redirect = try #require(HTTPURLResponse(url: origin, statusCode: 302, httpVersion: "HTTP/1.1",
                                                    headerFields: ["Location": location.absoluteString]))
        let session = URLSession(configuration: .ephemeral)
        let suspended = session.dataTask(with: origin)
        defer { suspended.cancel(); session.invalidateAndCancel() }
        let followed: URLRequest? = await withCheckedContinuation { continuation in
            BillingHTTP.NoRedirect().urlSession(session, task: suspended, willPerformHTTPRedirection: redirect,
                                                newRequest: URLRequest(url: location)) { continuation.resume(returning: $0) }
        }
        #expect(followed == nil)
        #endif
        for status in [302, 400, 401, 403, 429, 503] {
            let trace = Trace()
            let reader = fixture.reader { request in
                trace.append(request)
                if request.url?.path == "/api/oauth/profile" {
                    return BillingHTTPReply(data: Data(Self.profile.utf8), status: 200, retryAfter: nil)
                }
                return BillingHTTPReply(data: Data(Self.empty.utf8), status: status, retryAfter: "3600")
            }
            do {
                _ = try await reader.read(now: Self.now)
                Issue.record("An unsuccessful response cannot supply reset credits.")
            } catch let error as SourceFailure {
                switch error {
                case .retryAfter(let deadline): #expect([429, 503].contains(status) && deadline == Self.now.addingTimeInterval(3600))
                case .identityChanged: #expect([401, 403].contains(status))
                case .unavailable: #expect([302, 400].contains(status))
                default: Issue.record("Unexpected error classification for \(status).")
                }
            }
            #expect(trace.sent.count == 2 && trace.sent.allSatisfy { $0.url?.host == "api.anthropic.com" })
        }
        for status in [429, 503] {
            for header in [nil, "invalid"] as [String?] {
                let reader = fixture.reader { _ in BillingHTTPReply(data: Data(), status: status, retryAfter: header) }
                do {
                    _ = try await reader.read(now: Self.now)
                    Issue.record("A failed response cannot supply inventory.")
                } catch SourceFailure.unavailable(let message) {
                    #expect(message.contains(String(status)))
                }
            }
        }
    }

    @Test func eligibleGrantsTrackScopesExpiryAndUnclassifiedRows() throws {
        let now = try #require(QuotaDate.parse("2026-12-06T10:00:00Z"))
        let expires = try #require(QuotaDate.parse("2026-12-06T12:00:00Z"))
        let raw = #"""
        {"cedar_ember":{"eligible":true,"grants":[
          {"resets_left":2,"paused":false,"usable_now":false,"gives_back_weekly":true,"ends_at":"2026-12-06T12:00:00Z"},
          {"resets_left":1,"paused":false,"type":"weekly"},
          {"resets_left":1,"paused":false,"clears":["five_hour","seven_day"]},
          {"resets_left":1,"paused":false,"clears":["five_hour"]},
          {"resets_left":1,"paused":false,"clears":["unknown_window"]},
          {"resets_left":1,"paused":false,"ends_at":"2026-12-06T10:00:00Z"},
          {"resets_left":1,"paused":true}, {"resets_left":0,"paused":false},
          {"resets_left":1,"paused":false,"starts_at":"2026-12-07T10:00:00Z"},
          {"resets_left":1,"paused":false,"ends_at":"bad"}
        ]}}
        """#
        let original = try ClaudeResetGrants.inventory(in: Data(raw.utf8), at: now)
        let open = [ResetCreditItem(scope: .weekly), .init(scope: .full), .init(scope: .session), .init()]
        #expect(original == .items([.init(scope: .fable, expiresAt: expires), .init(scope: .fable, expiresAt: expires)] + open, partial: true))
        #expect(original.at(expires) == .items(open, partial: true))
        for missing in ["{}", #"{"cedar_ember":null}"#, #"{"cedar_ember":{"eligible":false,"grants":[]}}"#,
                        #"{"cedar_ember":{"eligible":true}}"#, #"{"cedar_ember":{"eligible":true,"grants":[{"paused":"unknown"}]}}"#] {
            #expect(try ClaudeResetGrants.inventory(in: Data(missing.utf8), at: now) == .notReported)
        }
    }

    @Test func eligibleInventoryChecksBothLimitsBeforeAllocatingCredits() throws {
        func inventory(_ records: Int, left: Int) throws -> ResetCreditInventory {
            let grants = (0..<records).map { index in #"{"resets_left":\#(index == 0 ? left : 0),"paused":false}"# }
            let body = #"{"cedar_ember":{"eligible":true,"grants":[\#(grants.joined(separator: ","))]}}"#
            return try ClaudeResetGrants.inventory(in: Data(body.utf8), at: Self.now)
        }
        #expect(try inventory(0, left: 0) == .items([], partial: false))
        #expect(try inventory(200, left: 50) == .items(Array(repeating: .init(), count: 50), partial: false))
        #expect(try inventory(201, left: 1) == .notReported)
        #expect(try inventory(1, left: 51) == .notReported)
    }
}
