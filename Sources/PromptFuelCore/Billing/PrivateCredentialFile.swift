import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// The data directory holds opaque revisions and consent. Provider credentials use the read-only path.
struct PrivateCredentialFile {
    let url: URL
    static let inaccessible = SourceFailure.unavailable("PromptFuel could not verify its private credential state.")

    func read(maximum: Int) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0 && errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw Self.inaccessible }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_size <= maximum else { throw Self.inaccessible }
        let bytes = try handle.read(upToCount: maximum + 1) ?? Data()
        guard bytes.count <= maximum else { throw Self.inaccessible }
        return bytes
    }

    func write<T: Encodable>(_ value: T) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o077 == 0 else { throw Self.inaccessible }
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.inaccessible }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); _ = unlink(temporary.path) }
        try handle.write(contentsOf: JSONEncoder().encode(value))
        try handle.synchronize()
        guard rename(temporary.path, url.path) == 0 else { throw Self.inaccessible }
        try syncDirectory()
    }

    func remove() throws {
        if unlink(url.path) < 0 {
            if errno == ENOENT { return }
            throw Self.inaccessible
        }
        try syncDirectory()
    }

    private func syncDirectory() throws {
        let descriptor = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Self.inaccessible }
        defer { _ = close(descriptor) }
        guard fsync(descriptor) == 0 else { throw Self.inaccessible }
    }
}
