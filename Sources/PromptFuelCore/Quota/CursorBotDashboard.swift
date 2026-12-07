import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Security)
import LocalAuthentication
import Security
#endif

public struct CursorBotAllowance: Codable, Equatable, Sendable {
    public let identity: String
    public let observedAt: Date
    public let remaining: Double?
    public let reset: Date?
    public let shared: Bool
    public let trialExpiresAt: Date?

    public init(identity: String, observedAt: Date, remaining: Double?, reset: Date?, shared: Bool, trialExpiresAt: Date? = nil) {
        self.identity = identity
        self.observedAt = observedAt
        self.remaining = remaining
        self.reset = reset
        self.shared = shared
        self.trialExpiresAt = trialExpiresAt
    }
}

public struct CursorBotDashboard: Sendable {
    private var backendAvailable = true
    private let home: URL
    private let bindingsDirectory: URL
    private let credential: @Sendable (Bool) throws -> String
    private let fetch: @Sendable (URLRequest) async throws -> BillingHTTPReply

    public init() {
        let home = PromptFuelPaths.homeDirectory
        #if os(Linux)
        self.init(home: home, bindingsDirectory: PromptFuelPaths.bindingsDirectory,
                  credential: { _ in throw Self.unavailableBackend }, fetch: { try await BillingHTTP.fetch($0) })
        backendAvailable = false
        #else
        self.init(home: home, bindingsDirectory: PromptFuelPaths.bindingsDirectory,
                  credential: { try Self.cursorAccessToken(interactive: $0) }, fetch: { try await BillingHTTP.fetch($0) })
        #endif
    }

    public static func offline(in directory: URL) -> Self {
        Self(home: directory, bindingsDirectory: directory.appendingPathComponent("QuotaIdentities"),
             credential: { _ in throw SourceFailure.unavailable("The offline fixture has no credentials.") },
             fetch: { _ in throw SourceFailure.unavailable("The offline fixture has no network access.") })
    }

    init(home: URL, bindingsDirectory: URL, credential: @escaping @Sendable (Bool) throws -> String,
         fetch: @escaping @Sendable (URLRequest) async throws -> BillingHTTPReply) {
        self.home = home
        self.bindingsDirectory = bindingsDirectory
        self.credential = credential
        self.fetch = fetch
    }

    private struct Owner: Decodable {
        let email: String
        let userId: Int64

        enum CodingKeys: String, CodingKey { case email, userId }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            email = try fields.decode(String.self, forKey: .email)
            if let id = try? fields.decode(Int64.self, forKey: .userId) {
                userId = id
            } else {
                let text = try fields.decode(String.self, forKey: .userId)
                guard let id = Int64(text), String(id) == text else { throw CursorBotDashboard.invalid }
                userId = id
            }
            guard userId > 0, email.contains("@"), email.utf8.count <= 512 else { throw CursorBotDashboard.invalid }
        }

        var digest: String {
            QuotaIdentity(email: email, organization: "cursor", subject: String(userId)).digest
        }
    }

    private var bindings: QuotaBindings { QuotaBindings(directory: bindingsDirectory) }

    #if os(Linux)
    public var isConnected: Bool { false }
    public func disconnect() throws {}
    #endif

    private static let unavailableBackend = SourceFailure.profileUnavailable("A verified Cursor CLI credential source is unavailable for Grok Bot.")

    private func selectedOwner() throws -> Owner {
        guard backendAvailable else { throw Self.unavailableBackend }
        struct Profile: Decodable { let authInfo: Owner }
        guard let settings = try? QuotaFile.decode(QuotaSettings.self, at: home.appendingPathComponent(".t3/userdata/settings.json")),
              let selected = settings.selected(.grok, home: home), selected.row.enabled != false,
              selected.row.usageAccess == "allowed",
              settings.providerInstances.values.filter({ $0.driver == "cursor" && $0.enabled != false }).count == 1,
              let profile = try? QuotaFile.decode(Profile.self, at: home.appendingPathComponent(".cursor/cli-config.json")) else {
            throw SourceFailure.profileUnavailable("Select a signed-in Cursor profile with usage access in T3 Code.")
        }
        let owner = profile.authInfo
        if let snapshot = try? QuotaFile.decode(T3QuotaSnapshot.self, at: home.appendingPathComponent(".t3/caches/cursor.json"), maximum: 4 << 20) {
            guard snapshot.instanceId == "cursor", snapshot.driver == "cursor", snapshot.enabled != false,
                  snapshot.auth.status != "unauthenticated", snapshot.needsUsageAccess != true,
                  snapshot.auth.email.map({ $0.lowercased() == owner.email.lowercased() }) != false else {
                throw SourceFailure.profileUnavailable("The selected T3 Cursor profile has changed or no longer allows usage access.")
            }
        }
        guard try bindings.existing(.grok, matches: owner.digest) != false else { throw Self.accountChanged }
        return owner
    }

    public func verifiedIdentity() throws -> String {
        let owner = try selectedOwner()
        guard try bindings.existing(.grok, matches: owner.digest) == true else { throw Self.accountChanged }
        return owner.digest
    }

    public func restoringAllowance(in saved: AppSnapshot) -> AppSnapshot {
        let key = "cursorBotAllowance"
        guard saved.cursorBotAllowance != nil || saved.statuses[key] != nil else { return saved }
        var value = saved
        var status = saved.statuses[key] ?? SourceStatus()
        do {
            if let reading = saved.cursorBotAllowance {
                guard try verifiedIdentity() == reading.identity else { throw Self.accountChanged }
            } else { _ = try selectedOwner() }
            guard status.localProfileUnavailable == true else { return saved }
            status.localProfileUnavailable = nil
            status.message = nil
        } catch {
            value.cursorBotAllowance = nil
            status.lastSuccess = nil
            status.staleAfter = nil
            status.localProfileUnavailable = true
            status.message = (error as? SourceFailure)?.errorDescription ?? "PromptFuel could not verify the selected Cursor profile."
        }
        status.lastAttempt = nil
        value.statuses[key] = status
        return value
    }

    public func read(now: Date) async throws -> CursorBotAllowance {
        try await read(now: now, interactive: false)
    }

    public func readWithPermission(now: Date) async throws -> CursorBotAllowance {
        try await read(now: now, interactive: true)
    }

    private func read(now: Date, interactive: Bool) async throws -> CursorBotAllowance {
        try Task.checkCancellation()
        let owner = try selectedOwner()
        let token = try credential(interactive)
        try Task.checkCancellation()
        if interactive, try selectedOwner().digest != owner.digest { throw Self.accountChanged }
        guard (1...32768).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw SourceFailure.profileUnavailable("Sign in again with the selected Cursor CLI account.")
        }
        let current: Owner = try await post("GetMe", token: token)
        guard current.digest == owner.digest else { throw SourceFailure.identityChanged("The dashboard account does not match the selected Cursor profile.") }
        let status: SandStatus = try await post("GetSandUsageStatus", token: token)
        let reading = try status.reading(identity: owner.digest, now: now)
        try Task.checkCancellation()
        guard try selectedOwner().digest == owner.digest, try bindings.matchesOrEnrolls(.grok, digest: owner.digest) else {
            throw Self.accountChanged
        }
        return reading
    }

    private func post<T: Decodable>(_ method: String, token: String) async throws -> T {
        try Task.checkCancellation()
        let url = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/" + method)!
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        let response: BillingHTTPReply
        do { response = try await fetch(request) }
        catch SourceFailure.unavailable { throw SourceFailure.unavailable("The Cursor dashboard could not be reached.") }
        try Task.checkCancellation()
        switch response.status {
        case 200:
            guard response.data.count <= 65536,
                  let result = try? JSONDecoder().decode(T.self, from: response.data) else { throw Self.invalid }
            return result
        case 401, 403:
            throw SourceFailure.identityChanged("The Cursor dashboard denied access. Check the selected Cursor CLI sign-in.")
        default:
            if let retry = BillingHTTP.retryDate(response.retryAfter, received: Date()) { throw SourceFailure.retryAfter(retry) }
            throw SourceFailure.unavailable("The Cursor dashboard returned HTTP \(response.status).")
        }
    }

    private static var invalid: SourceFailure { .unavailable("The Cursor dashboard returned an unreadable allowance or account.") }
    private static var accountChanged: SourceFailure { .profileUnavailable("The selected Cursor profile has changed. Restore the bound Cursor account.") }

    private struct SandStatus: Decodable {
        var usagePercent: Double?
        var includedLimitZero, hasNonZeroIncludedLimit, isUnified: Bool?
        var nextResetTimestampUtc, sandTrialExpiresAt: String?

        func reading(identity: String, now: Date) throws -> CursorBotAllowance {
            let included = includedLimitZero.map { !$0 } ?? hasNonZeroIncludedLimit
            let trialEnd = sandTrialExpiresAt.flatMap(QuotaDate.parse)
            let trial = included != true && trialEnd.map { $0 > now } == true
            guard included != nil || trialEnd != nil else { throw CursorBotDashboard.invalid }
            if included != true && !trial {
                return CursorBotAllowance(identity: identity, observedAt: now, remaining: nil, reset: nil, shared: false, trialExpiresAt: trialEnd)
            }
            guard let used = usagePercent, used.isFinite, used >= 0 else { throw CursorBotDashboard.invalid }
            let reset = trial ? nil : nextResetTimestampUtc.flatMap(QuotaDate.parse)
            return CursorBotAllowance(identity: identity, observedAt: now, remaining: max(0, 100 - used), reset: reset,
                                      shared: !trial && isUnified == true,
                                      trialExpiresAt: trial ? trialEnd : nil)
        }
    }

    private static let permissionNeeded = "Connect Cursor to allow PromptFuel to read the selected CLI sign-in in Keychain."
    private static let permissionCancelled = "Cursor connection was canceled. Connect Cursor to try again."

    public static func needsPermission(_ message: String?) -> Bool {
        message == permissionNeeded || message == permissionCancelled
    }

    #if canImport(Security)
    private static func cursorAccessToken(interactive: Bool) throws -> String {
        let context = LAContext()
        context.interactionNotAllowed = !interactive
        if interactive { context.localizedReason = "Read your Grok Bot allowance from the selected Cursor dashboard." }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: "cursor-access-token", kSecAttrAccount as String: "cursor-user",
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne,
                                    kSecUseAuthenticationContext as String: context]
        var result: CFTypeRef?
        let status: OSStatus
        do { status = try BillingCredentials.withInteraction(interactive) { SecItemCopyMatching(query as CFDictionary, &result) } }
        catch SourceFailure.credentialBusy { throw SourceFailure.credentialBusy }
        catch { throw SourceFailure.unavailable("PromptFuel could not read the selected Cursor CLI sign-in from Keychain.") }
        if status == errSecItemNotFound { throw SourceFailure.profileUnavailable("Sign in with the selected Cursor CLI account to read Grok Bot usage.") }
        if status == errSecUserCanceled { throw SourceFailure.unavailable(permissionCancelled) }
        if status == errSecAuthFailed || status == errSecInteractionNotAllowed { throw SourceFailure.unavailable(permissionNeeded) }
        guard status == errSecSuccess else {
            throw SourceFailure.unavailable("Keychain access to the selected Cursor CLI sign-in is unavailable (\(status)).")
        }
        guard let data = result as? Data, data.count <= 32768, let token = String(data: data, encoding: .utf8) else {
            throw SourceFailure.profileUnavailable("Sign in again with the selected Cursor CLI account.")
        }
        return token
    }
    #endif
}
