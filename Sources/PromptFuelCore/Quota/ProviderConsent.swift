import Foundation

struct ProviderConsent: Sendable {
    struct Lease: Codable, Equatable {
        let owner: String
        let id: UUID
    }

    let url: URL
    private static let lock = NSLock()
    private static var connecting = [URL: Lease]()
    private var file: PrivateCredentialFile { .init(url: url) }
    private var denied: SourceFailure { .unavailable(ClaudeResetCredits.permissionNeeded) }

    private func saved() throws -> Lease? {
        guard let data = try file.read(maximum: 1024) else { return nil }
        // Damaged private metadata cannot authorize a read. Connect can replace it explicitly.
        return try? JSONDecoder().decode(Lease.self, from: data)
    }

    func isGranted(for owner: String) throws -> Bool {
        try Self.lock.withLock { try saved()?.owner == owner }
    }

    func begin(owner: String, interactive: Bool) throws -> Lease {
        try Self.lock.withLock {
            if interactive {
                try file.remove()
                let lease = Lease(owner: owner, id: UUID())
                Self.connecting[url] = lease
                return lease
            }
            guard let lease = try saved(), lease.owner == owner else { throw denied }
            return lease
        }
    }

    func check(_ lease: Lease, interactive: Bool) throws {
        try Self.lock.withLock {
            let active = interactive ? Self.connecting[url] : try saved()
            guard active == lease else { throw denied }
        }
    }

    func complete(_ lease: Lease) throws {
        try Self.lock.withLock {
            guard Self.connecting[url] == lease else { throw denied }
            try file.write(lease)
            Self.connecting[url] = nil
        }
    }

    func abandon(_ lease: Lease) {
        Self.lock.withLock { if Self.connecting[url] == lease { Self.connecting[url] = nil } }
    }

    func revoke() throws {
        try Self.lock.withLock {
            Self.connecting[url] = nil
            try file.remove()
        }
    }

    func revoke(_ lease: Lease) throws {
        try Self.lock.withLock {
            if Self.connecting[url] == lease { Self.connecting[url] = nil }
            if try saved() == lease { try file.remove() }
        }
    }

    func verifyOwner(_ owner: String) throws {
        try Self.lock.withLock {
            if let lease = Self.connecting[url], lease.owner != owner { Self.connecting[url] = nil }
            if let lease = try saved(), lease.owner != owner { try file.remove() }
        }
    }
}
