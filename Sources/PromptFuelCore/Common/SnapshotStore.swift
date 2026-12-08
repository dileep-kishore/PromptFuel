#if os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

public actor SnapshotStore {
    private struct Document: Codable {
        let version: Int
        let snapshot: AppSnapshot
        let billingGenerations: [BillingID:UUID]?
    }
    private struct Policy: Codable {
        let version: Int
        let statuses: [String:SourceStatus]
        let billingRevisions: [BillingID:String]?
        let billingGenerations: [BillingID:UUID]?
    }
    public nonisolated let directory: URL
    private var lastSequence: UInt64 = 0
    private var lastBilling: [BillingID:BillingReading] = [:]
    private var lastGenerations: [BillingID:UUID] = [:]
    public private(set) var recoveryNotice: String?
    private var file: URL { directory.appendingPathComponent("snapshot-v1.json") }
    private var policyFile: URL { directory.appendingPathComponent("refresh-state-v1.json") }

    public init(directory: URL) { self.directory = directory }

    private func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= 8 * 1024 * 1024 else { throw SourceFailure.unavailable("Snapshot is too large.") }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    public func load() throws -> AppSnapshot {
        let policy = try read(Policy.self, at: policyFile)
        if let policy, policy.version != 1 { throw SourceFailure.unavailable("Unsupported refresh policy version.") }
        var value: AppSnapshot
        var generations: [BillingID:UUID] = [:]
        do {
            let document = try read(Document.self, at: file)
            if let document, document.version != 1 { throw SourceFailure.unavailable("Unsupported snapshot version.") }
            value = document?.snapshot ?? .empty
            generations = document?.billingGenerations ?? [:]
        } catch {
            guard policy != nil else { throw error }
            let archive = directory.appendingPathComponent("unreadable-" + UUID().uuidString + ".json")
            try FileManager.default.moveItem(at: file, to: archive)
            recoveryNotice = "Saved readings could not be decoded. Refresh deadlines were recovered."
            value = .empty
        }
        if let policy {
            let previousRevisions = value.billingRevisions ?? [:]
            for provider in BillingID.allCases {
                let differentSave = policy.billingGenerations.map { expected in
                    expected[provider] == nil || expected[provider] != generations[provider]
                } ?? false
                if differentSave || previousRevisions[provider] != policy.billingRevisions?[provider] {
                    value.billing.removeValue(forKey: provider)
                }
            }
            value.statuses = policy.statuses
            value.billingRevisions = policy.billingRevisions
        }
        value = diskSnapshot(value)
        lastBilling = value.billing
        lastGenerations = generations
        return value
    }

    // Inventory fetched with Claude's live sign-in stays in this process. A server hold survives restart.
    private func diskSnapshot(_ snapshot: AppSnapshot) -> AppSnapshot {
        var value = snapshot
        let key = ClaudeResetCredits.sourceKey
        value.statuses[key] = value.statuses[key]?.claudeServerHoldOnly()
        value.codexResetCredits = value.codexResetCredits?.filter { $0.key == .codexPersonal || $0.key == .codexWork }
        return value
    }

    public func save(_ snapshot: AppSnapshot, sequence: UInt64) throws {
        guard sequence > lastSequence else { return }
        let value = diskSnapshot(snapshot)
        lastSequence = sequence
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        var generations: [BillingID:UUID] = [:]
        for (provider, reading) in value.billing {
            if reading == lastBilling[provider], let last = lastGenerations[provider] {
                generations[provider] = last
            } else {
                generations[provider] = UUID()
            }
        }
        let snapshotData = try encoder.encode(Document(version: 1, snapshot: value, billingGenerations: generations))
        let policy = Policy(version: 1, statuses: value.statuses,
                            billingRevisions: value.billingRevisions, billingGenerations: generations)
        // The retry journal is authoritative if the process quits between the two atomic renames.
        try write(encoder.encode(policy), to: policyFile)
        try write(snapshotData, to: file)
        lastBilling = value.billing
        lastGenerations = generations
    }

    private func write(_ data: Data, to destination: URL) throws {
        var template = Array(directory.appendingPathComponent(".snapshot-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temporary = String(cString: template)
        defer { unlink(temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

public extension AppSnapshot {
    mutating func bindBilling(_ provider: BillingID, to revision: String?) {
        if billingRevisions?[provider] != revision || revision == nil {
            billing.removeValue(forKey: provider)
            statuses.removeValue(forKey: provider.rawValue)
        }
        var revisions = billingRevisions ?? [:]
        revisions[provider] = revision
        billingRevisions = revisions
    }
}
