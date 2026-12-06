import Foundation
import LocalAuthentication
import Security

public struct ClaudeResetCredits: Sendable {
    public static let sourceKey = "claudeResetCredits"
    private let home: URL
    private let bindingsDirectory: URL
    private let credential: @Sendable (Bool) throws -> Data
    private let version: @Sendable (URL) async throws -> String
    private let fetch: @Sendable (URLRequest) async throws -> BillingHTTPReply
    private let clock: @Sendable () -> Date

    public init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(home: home, bindingsDirectory: PromptFuelPaths.bindingsDirectory,
                  credential: { try Self.keychainData(interactive: $0) }, version: { try await Self.installedVersion(home: $0) },
                  fetch: { try await BillingHTTP.fetch($0) }, clock: { Date() })
    }

    init(home: URL, bindingsDirectory: URL, credential: @escaping @Sendable (Bool) throws -> Data,
         version: @escaping @Sendable (URL) async throws -> String,
         fetch: @escaping @Sendable (URLRequest) async throws -> BillingHTTPReply, clock: @escaping @Sendable () -> Date) {
        self.home = home
        self.bindingsDirectory = bindingsDirectory
        self.credential = credential
        self.version = version
        self.fetch = fetch
        self.clock = clock
    }

    public static let permissionNeeded = "Connect Claude to allow PromptFuel to read your Claude Work sign-in in Keychain."
    private static let permissionCancelled = "Claude connection was canceled. Connect Claude to try again."
    private static let restoreSignIn = "Open Claude Code and restore your Claude Work sign-in to read reset credits."
    private static let changed = "The selected Claude account or organization has changed. Restore your bound Claude Work profile."
    private static let unknownVersion = "PromptFuel could not determine the installed Claude Code version."

    public static func needsPermission(_ message: String?) -> Bool {
        message == permissionNeeded || message == permissionCancelled
    }

    public func verifiedIdentity() throws -> String {
        let t3 = home.appendingPathComponent(".t3")
        guard let settings = try? QuotaFile.decode(QuotaSettings.self, at: t3.appendingPathComponent("userdata/settings.json")),
              let selected = settings.selected(.claudeWork, home: home), selected.row.enabled != false,
              selected.row.usageAccess == "allowed" else {
            throw SourceFailure.profileUnavailable("Enable usage access for the selected Claude Work profile in T3 Code.")
        }
        guard let profile = try? QuotaFile.decode(ClaudeProfileQuota.self, at: home.appendingPathComponent(".claude.json"), maximum: 8 << 20) else {
            throw SourceFailure.profileUnavailable(Self.restoreSignIn)
        }
        let account = profile.oauthAccount
        guard [account.emailAddress, account.organizationUuid, account.accountUuid].allSatisfy({ !$0.isEmpty && $0.utf8.count < 512 }) else {
            throw SourceFailure.profileUnavailable(Self.restoreSignIn)
        }
        let owner = QuotaIdentity(email: account.emailAddress, organization: account.organizationUuid, subject: account.accountUuid)
        let cache = t3.appendingPathComponent("caches/\(selected.id).json")
        if let snapshot = try? QuotaFile.decode(T3QuotaSnapshot.self, at: cache, maximum: 4 << 20) {
            guard snapshot.needsUsageAccess != true,
                  !snapshot.contradicts(instance: selected.id, driver: selected.row.driver, owner: owner) else {
                throw SourceFailure.profileUnavailable(Self.changed)
            }
        }
        let digest = owner.digest
        let binding = try QuotaBindings(directory: bindingsDirectory, allowEnrollment: false).existing(.claudeWork, matches: digest)
        guard let binding else { throw SourceFailure.claudeBindingPending }
        guard binding else { throw SourceFailure.profileUnavailable(Self.changed) }
        return digest
    }

    public func read(now: Date, interactive: Bool = false) async throws -> ResetCreditReading {
        try Task.checkCancellation()
        let identity = try verifiedIdentity()
        let installed = try await version(home)
        guard Self.validVersion(installed) else { throw SourceFailure.unavailable(Self.unknownVersion) }
        func checkOwner() throws {
            try Task.checkCancellation()
            guard try verifiedIdentity() == identity else { throw SourceFailure.identityChanged(Self.changed) }
        }
        try checkOwner()
        // An interactive Keychain lookup can wait for the user beyond the lifetime of this refresh.
        let bytes: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try credential(interactive) })
            }
        }
        try checkOwner()
        let token = try Self.accessToken(bytes, at: max(now, clock()))
        let profile = try await request(Self.profileURL, token: token, version: installed)
        guard let remote = try? JSONDecoder().decode(OAuthProfile.self, from: profile),
              QuotaIdentity(email: remote.account.email, organization: remote.organization.uuid, subject: remote.account.uuid).digest == identity else {
            throw SourceFailure.identityChanged("Anthropic could not verify this sign-in as the selected Claude Work account and organization.")
        }
        try checkOwner()
        let usage = try await request(Self.usageURL, token: token, version: installed)
        try checkOwner()
        let observed = clock()
        let inventory = try ClaudeResetGrants.inventory(in: usage, at: observed)
        return ResetCreditReading(identity: identity, source: "Claude subscription OAuth", observedAt: observed, inventory: inventory)
    }

    private struct OAuthProfile: Decodable {
        struct Account: Decodable { let uuid, email: String }
        struct Organization: Decodable { let uuid: String }
        let account: Account
        let organization: Organization
    }

    private static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!

    private func request(_ url: URL, token: String, version: String) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let reply: BillingHTTPReply
        do { reply = try await fetch(request) }
        catch SourceFailure.unavailable { throw SourceFailure.unavailable("The Claude reset-credit service could not return a readable response.") }
        let received = clock()
        if reply.status == 200 { return reply.data }
        if reply.status == 429 || (500...599).contains(reply.status) {
            if let hold = BillingHTTP.retryDate(reply.retryAfter, received: received) { throw SourceFailure.retryAfter(hold) }
        }
        if reply.status == 401 { throw SourceFailure.identityChanged(Self.restoreSignIn) }
        if reply.status == 403 {
            throw SourceFailure.identityChanged("Claude reset credits are unavailable for this sign-in (HTTP 403). Open Claude usage to check availability.")
        }
        if reply.status == 400 {
            throw SourceFailure.unavailable("Claude reset credits are unavailable for this request (HTTP 400). Open Claude usage to check availability.")
        }
        throw SourceFailure.unavailable("The Claude reset-credit service returned HTTP \(reply.status).")
    }

    private struct Credentials: Decodable {
        struct OAuth: Decodable { let accessToken: String; let expiresAt: Double? }
        let claudeAiOauth: OAuth
    }

    private static func accessToken(_ data: Data, at now: Date) throws -> String {
        guard data.count <= 128 << 10, let oauth = try? JSONDecoder().decode(Credentials.self, from: data).claudeAiOauth,
              !oauth.accessToken.isEmpty, oauth.accessToken.utf8.count <= 32_768,
              oauth.accessToken.utf8.allSatisfy({ (33...126).contains($0) }),
              oauth.expiresAt.map({ $0.isFinite && $0 / 1000 > now.timeIntervalSince1970 }) ?? true else {
            throw SourceFailure.profileUnavailable(restoreSignIn)
        }
        return oauth.accessToken
    }

    private static func keychainData(interactive: Bool) throws -> Data {
        let context = LAContext()
        context.interactionNotAllowed = !interactive
        if interactive { context.localizedReason = "Read Limit Reset Credits for your selected Claude Work account." }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Claude Code-credentials",
                                    kSecAttrAccount as String: NSUserName(), kSecMatchLimit as String: kSecMatchLimitOne,
                                    kSecReturnData as String: true, kSecUseAuthenticationContext as String: context]
        var value: CFTypeRef?
        let status = try BillingCredentials.withInteraction(interactive) { SecItemCopyMatching(query as CFDictionary, &value) }
        switch status {
        case errSecSuccess:
            guard let data = value as? Data else { throw SourceFailure.profileUnavailable(restoreSignIn) }
            return data
        case errSecItemNotFound: throw SourceFailure.profileUnavailable(restoreSignIn)
        case errSecUserCanceled: throw SourceFailure.unavailable(permissionCancelled)
        case errSecInteractionNotAllowed, errSecAuthFailed: throw SourceFailure.unavailable(permissionNeeded)
        default: throw SourceFailure.unavailable("Keychain could not read the selected Claude Work sign-in (\(status)).")
        }
    }

    private static func validVersion(_ value: String) -> Bool {
        value.utf8.count <= 64 && value.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?\z"#,
                                             options: .regularExpression) != nil
    }

    static func installedVersion(home: URL) async throws -> String {
        let native = home.appendingPathComponent(".local/bin/claude")
        let file = native.resolvingSymlinksInPath()
        let directory = home.appendingPathComponent(".local/share/claude/versions").resolvingSymlinksInPath()
        if file.deletingLastPathComponent().path == directory.path, validVersion(file.lastPathComponent),
           FileManager.default.isExecutableFile(atPath: file.path) { return file.lastPathComponent }
        let paths = [native, URL(fileURLWithPath: "/opt/homebrew/bin/claude"), URL(fileURLWithPath: "/usr/local/bin/claude")]
        guard let executable = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw SourceFailure.unavailable(unknownVersion)
        }
        let output = try? await ProcessRunner.run(executable, arguments: ["--version"], timeout: 2, maxOutput: 2048)
        try Task.checkCancellation()
        guard let output, output.status == 0, let line = String(data: output.output, encoding: .utf8),
              let word = line.split(whereSeparator: \.isWhitespace).first, validVersion(String(word)) else {
            throw SourceFailure.unavailable(unknownVersion)
        }
        return String(word)
    }
}
