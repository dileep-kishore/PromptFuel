#if os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

enum QuotaFile {
    static func read(_ file: URL, maximum: Int = 1_048_576) throws -> Data {
        let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= maximum else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let contents = try handle.read(upToCount: maximum + 1) ?? Data()
        guard contents.count <= maximum else { throw CocoaError(.fileReadTooLarge) }
        return contents
    }

    static func decode<T: Decodable>(_ type: T.Type, at url: URL, maximum: Int = 1_048_576) throws -> T {
        try JSONDecoder().decode(type, from: read(url, maximum: maximum))
    }
}

struct QuotaIdentity: Equatable {
    var email: String
    var organization: String
    var subject: String

    var digest: String {
        let fields = [email.lowercased(), organization, subject]
        return PromptFuelDigest.sha256(Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8))
    }

    static func codex(profile: URL) throws -> Self {
        struct Auth: Decodable {
            struct Tokens: Decodable { var account_id, id_token: String }
            var tokens: Tokens
        }
        struct Claims: Decodable {
            struct ChatGPT: Decodable { var chatgpt_account_id: String }
            let email, sub: String
            let openai: ChatGPT
            enum CodingKeys: String, CodingKey { case email, sub, openai = "https://api.openai.com/auth" }
        }
        let tokens = try QuotaFile.decode(Auth.self, at: profile.appendingPathComponent("auth.json")).tokens
        let parts = tokens.id_token.components(separatedBy: ".")
        guard parts.count == 3 else { throw CocoaError(.fileReadCorruptFile) }
        var encoded = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded.append(String(repeating: "=", count: (4 - encoded.count % 4) % 4))
        guard let payload = Data(base64Encoded: encoded) else { throw CocoaError(.fileReadCorruptFile) }
        let claims = try JSONDecoder().decode(Claims.self, from: payload)
        guard claims.openai.chatgpt_account_id == tokens.account_id else { throw CocoaError(.fileReadCorruptFile) }
        return try checked(email: claims.email, organization: tokens.account_id, subject: claims.sub)
    }

    private static func checked(email: String, organization: String, subject: String) throws -> Self {
        guard [email, organization, subject].allSatisfy({ !$0.isEmpty && $0.utf8.count < 512 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Self(email: email, organization: organization, subject: subject)
    }
}

struct QuotaBindings {
    let directory: URL
    var allowEnrollment = true

    func existing(_ id: AccountID, matches digest: String) throws -> Bool? {
        let file = directory.appendingPathComponent(id.rawValue)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let stored = try? QuotaFile.read(file, maximum: 64) else {
            throw SourceFailure.identityChanged("PromptFuel cannot verify the saved identity for this account.")
        }
        return stored == Data(digest.utf8)
    }

    func matchesOrEnrolls(_ id: AccountID, digest: String) throws -> Bool {
        let file = directory.appendingPathComponent(id.rawValue)
        if let existing = try existing(id, matches: digest) { return existing }
        guard allowEnrollment else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = directory.appendingPathComponent(UUID().uuidString)
        try Data(digest.utf8).write(to: staged, options: [.withoutOverwriting])
        defer { try? FileManager.default.removeItem(at: staged) }
        guard chmod(staged.path, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        // Publish a complete binding once, including when two launches enroll the same account.
        guard link(staged.path, file.path) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        return try existing(id, matches: digest) == true
    }
}

struct QuotaContinuity {
    let canRetain: Bool
    let previousDate: Date?
    private let boundIdentity: String?

    init(account: AccountID, identity: String, bound: Bool, previous: AccountReading?) {
        let matches = previous?.account == account && previous?.identity == identity
        self.boundIdentity = bound ? identity : nil
        self.canRetain = bound && (previous == nil || matches)
        self.previousDate = bound && matches ? previous?.observedAt : nil
    }

    func transient(_ unavailable: AccountReading) throws -> AccountReading {
        if canRetain { throw SourceFailure.unavailable(unavailable.note ?? "Waiting for an account-bound quota observation.") }
        // An enrolled profile can prove ownership before its next quota sample arrives.
        var pending = unavailable
        pending.identity = boundIdentity
        return pending
    }

    func newest(_ value: AccountReading) throws -> AccountReading {
        if let previousDate, let date = value.observedAt, date < previousDate {
            throw SourceFailure.unavailable("The available source predates the last verified reading.")
        }
        return value
    }
}

struct QuotaInstance: Decodable {
    struct Configuration: Decodable {
        var authMethod: String?
        var shadowHomePath: String?
        var homePath: String?
        var configDir: String?
        var gcpProject: String?
    }
    let driver: String
    var enabled: Bool?
    var usageAccess: String?
    var displayName: String?
    var config: Configuration?
}

struct QuotaSettings: Decodable {
    var providerInstances: [String: QuotaInstance]

    func selected(_ account: AccountID, home: URL) -> (id: String, row: QuotaInstance)? {
        // T3 serializes its default home as either a missing or a blank path.
        func usesDefault(_ path: String?) -> Bool {
            path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        }
        let matches = providerInstances.filter { id, row in
            guard !id.isEmpty, id.utf8.count <= 96,
                  id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,95].contains($0) }) else { return false }
            switch account {
            case .claudeWork:
                return id == "claudeAgent" && row.driver == "claudeAgent" && usesDefault(row.config?.configDir) && usesDefault(row.config?.homePath)
            case .codexPersonal:
                return id == "codex" && row.driver == "codex" && usesDefault(row.config?.shadowHomePath) && usesDefault(row.config?.homePath)
            case .codexWork:
                guard row.driver == "codex", id != "codex", let path = row.config?.shadowHomePath else { return false }
                let absolute = path.hasPrefix("~/") ? home.appendingPathComponent(String(path.dropFirst(2))) : URL(fileURLWithPath: path)
                return absolute.standardizedFileURL.path == home.appendingPathComponent(".codex_work").standardizedFileURL.path
            case .antigravityWork:
                // agy 1.5.29 dropped oauth-business; a Google sign-in with a GCP project still bills that project.
                let project = row.config?.gcpProject?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                let auth = row.config?.authMethod
                return id == "antigravity" && row.driver == "antigravity" &&
                    (auth == "oauth-business" || (auth == "oauth-personal" && project)) &&
                    row.displayName?.lowercased() != "antigravity - personal"
            case .antigravityPersonal:
                return row.driver == "antigravity" && row.displayName?.lowercased() == "antigravity - personal" &&
                    (row.config?.authMethod == nil || row.config?.authMethod == "oauth-personal")
            case .grok: return id == "cursor" && row.driver == "cursor"
            }
        }
        guard matches.count == 1, let match = matches.first else { return nil }
        return (match.key, match.value)
    }
}

struct T3QuotaSnapshot: Decodable {
    struct Auth: Decodable { let status: String?; var email, workspaceId: String? }
    struct Window: Decodable {
        var id: String
        var label: String
        var kind: String
        var modelIds, providerIds: [String]?
        var usedPercent: Double
        var resetsAt: String?
        var windowDurationMins: Double?

        var codexGeneralWeekly: Bool {
            (id == "primary" || id == "secondary") && kind == "weekly" && modelIds == nil && providerIds == nil
        }
    }
    struct Limits: Decodable {
        struct Access: Decodable { var needsUsageAccess: Bool? }
        struct Availability: Decodable { var unavailable: Unavailable? }
        struct Unavailable: Decodable { var reason: String? }
        let checkedAt: String
        let reportedWindows: [Window]?
        var windows: [Window] { reportedWindows ?? [] }
        var unavailable: Unavailable?
        var needsUsageAccess: Bool?
        var resetCredits: Summary?

        enum CodingKeys: String, CodingKey { case checkedAt, windows, unavailable, needsUsageAccess, resetCredits }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            checkedAt = try fields.decode(String.self, forKey: .checkedAt)
            reportedWindows = try? fields.decode([Window].self, forKey: .windows)
            unavailable = try fields.decodeIfPresent(Unavailable.self, forKey: .unavailable)
            needsUsageAccess = try fields.decodeIfPresent(Bool.self, forKey: .needsUsageAccess)
            resetCredits = try fields.decodeIfPresent(Summary.self, forKey: .resetCredits)
        }

        struct Summary: Decodable {
            let inventory: ResetCreditInventory
            enum CodingKeys: String, CodingKey { case availableCount, nextExpiresAt }

            init(from decoder: Decoder) throws {
                guard let fields = try? decoder.container(keyedBy: CodingKeys.self),
                      let count = try? fields.decode(Int.self, forKey: .availableCount), count >= 0 else {
                    inventory = .notReported
                    return
                }
                if fields.contains(.nextExpiresAt), (try? fields.decodeNil(forKey: .nextExpiresAt)) != true {
                    guard let value = try? fields.decode(String.self, forKey: .nextExpiresAt),
                          let expiry = QuotaDate.parse(value) else { inventory = .notReported; return }
                    inventory = .aggregate(count: count, nextExpiry: expiry)
                } else {
                    inventory = .aggregate(count: count, nextExpiry: nil)
                }
            }
        }
    }
    var instanceId, driver: String
    var status, checkedAt: String?
    var enabled: Bool?
    var auth: Auth
    var usageLimits: Limits?
    var needsUsageAccess: Bool?
    var reportedUnavailable: Limits.Unavailable?

    func contradicts(instance: String, driver expected: String, owner: QuotaIdentity) -> Bool {
        if instanceId != instance || driver != expected || enabled == false || auth.status == "unauthenticated" { return true }
        if let email = auth.email, email.lowercased() != owner.email.lowercased() { return true }
        if let workspace = auth.workspaceId, workspace != owner.organization { return true }
        return false
    }

    enum CodingKeys: String, CodingKey { case instanceId, driver, status, checkedAt, enabled, auth, usageLimits }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        instanceId = try fields.decode(String.self, forKey: .instanceId)
        driver = try fields.decode(String.self, forKey: .driver)
        status = try? fields.decode(String.self, forKey: .status)
        checkedAt = try? fields.decode(String.self, forKey: .checkedAt)
        enabled = try? fields.decode(Bool.self, forKey: .enabled)
        auth = try fields.decode(Auth.self, forKey: .auth)
        // A new quota payload shape must not hide a known logout or changed account in the envelope.
        usageLimits = try? fields.decode(Limits.self, forKey: .usageLimits)
        needsUsageAccess = usageLimits?.needsUsageAccess ?? (try? fields.decode(Limits.Access.self, forKey: .usageLimits).needsUsageAccess)
        reportedUnavailable = usageLimits?.unavailable ?? (try? fields.decode(Limits.Availability.self, forKey: .usageLimits).unavailable)
    }
}

enum QuotaDate {
    static func parse(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let value = formatter.date(from: text) { return value }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
