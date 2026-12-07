#if os(Linux)
import CProviderLinux
import Foundation

public enum LinuxBillingBinding: Equatable, Sendable {
    case verified(String), absent, unavailable, unreadable
}

public enum BillingCredentials {
    private struct Journal: Codable, Equatable {
        var active: UUID?
        var pending: Bool
        var target: UUID?
    }

    private struct Item {
        let revision: UUID
        let key: String
    }

    private static let lock = NSLock()
    public static let lockedMessage = "Unlock the default keyring and check that Secret Service is running."
    private static let inaccessible = SourceFailure.unavailable(lockedMessage)
    private static let invalidItem = SourceFailure.unavailable("The saved billing item could not be verified.")

    private static func metadata(_ provider: BillingID) -> PrivateCredentialFile {
        .init(url: PromptFuelPaths.supportDirectory.appendingPathComponent("Credentials/billing-" + provider.rawValue + ".json"))
    }

    private static func operation(_ action: pf_secret_action, _ provider: BillingID, payload: String? = nil) throws -> String? {
        var output: UnsafeMutablePointer<CChar>?
        let status = pf_secret(action, provider.rawValue, payload, &output)
        defer { pf_secret_free(output) }
        switch status {
        case PF_SECRET_OK:
            guard action == PF_SECRET_READ else { return nil }
            guard let output, let value = String(validatingUTF8: output) else { throw invalidItem }
            return value
        case PF_SECRET_ABSENT: return nil
        case PF_SECRET_INVALID: throw invalidItem
        default: throw inaccessible
        }
    }

    private static func read(_ provider: BillingID) throws -> Item? {
        guard let text = try operation(PF_SECRET_READ, provider) else { return nil }
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let revision = UUID(uuidString: String(parts[0])), isValid(String(parts[1])) else {
            throw invalidItem
        }
        return Item(revision: revision, key: String(parts[1]))
    }

    private static func reconcile(_ provider: BillingID) throws -> Item? {
        let file = metadata(provider)
        let data = try file.read(maximum: 1024)
        let previous = try data.map { try JSONDecoder().decode(Journal.self, from: $0) }
        let item = try read(provider)
        let current = Journal(active: item?.revision, pending: false, target: nil)
        // The secret and its revision move atomically in one item. After a crash either side of an edit can win.
        if previous != current && (previous != nil || item != nil) { try file.write(current) }
        return item
    }

    public static func binding(_ provider: BillingID) -> LinuxBillingBinding {
        lock.withLock {
            do { return try reconcile(provider).map { .verified($0.revision.uuidString) } ?? .absent }
            catch SourceFailure.unavailable(let reason) where reason == lockedMessage { return .unavailable }
            catch { return .unreadable }
        }
    }

    static func load(_ provider: BillingID) throws -> String? {
        try lock.withLock { try reconcile(provider)?.key }
    }

    public static func save(_ key: String, for provider: BillingID) throws {
        guard isValid(key) else {
            throw SourceFailure.unavailable("Enter a valid API credential without spaces or control characters.")
        }
        try modify(provider, key: key)
    }

    public static func remove(_ provider: BillingID) throws { try modify(provider, key: nil) }

    private static func modify(_ provider: BillingID, key: String?) throws {
        try lock.withLock {
            let previous = try reconcile(provider)
            let revision = key.map { _ in UUID() }
            let pending = Journal(active: previous?.revision, pending: true, target: revision)
            try metadata(provider).write(pending)
            if let key, let revision {
                _ = try operation(PF_SECRET_WRITE, provider, payload: revision.uuidString + "\n" + key)
            } else {
                _ = try operation(PF_SECRET_REMOVE, provider)
            }
            guard try reconcile(provider)?.revision == revision else { throw inaccessible }
        }
    }

    public static func edit(_ provider: BillingID) async throws {
        try await edit(provider, dialog: URL(fileURLWithPath: "/usr/bin/zenity"))
    }

    static func edit(_ provider: BillingID, dialog: URL) async throws {
        let allowed = ["HOME", "USER", "LANG", "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY",
                       "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"]
        var environment = ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) }
        environment["PATH"] = "/usr/bin:/bin"
        let result = try await ProcessRunner.run(dialog, arguments: ["--password", "--title=PromptFuel · " + provider.label],
                                                 environment: environment, timeout: 35, maxOutput: 8192)
        try Task.checkCancellation()
        guard result.status == 0 else { throw SourceFailure.unavailable("Billing key setup was canceled.") }
        var data = result.output
        if data.last == 10 { data.removeLast() }
        guard let key = String(data: data, encoding: .utf8) else { throw inaccessible }
        try save(key, for: provider)
    }
}
#endif
