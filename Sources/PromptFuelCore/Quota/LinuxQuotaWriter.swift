#if os(Linux)
import CGLib
import Foundation
import Glibc

/// Linux package evidence is scoped to the audited Codex writer and Arch package revision.
enum LinuxQuotaWriter {
    static let archiveHashes = [
        "0.1.14_nightly.20261202.5597-1": "0006a8349ffad4e03617c77563ca7f26e656a9af99b0d61ae4fc133a7f8cb0bb",
        "0.1.15_nightly.20261206.5838-1": "c76d5c226864625b4e314cf7bc18b740c7ba184fd9a142e617f61be34966fb3e",
    ]
    private static let binary = "/opt/t3code-nightly-bin/t3code"
    private static let archive = "/opt/t3code-nightly-bin/resources/app.asar"
    private static let entry = archive + "/apps/server/dist/bin.mjs"
    private static let preload = archive + "/apps/desktop/dist-electron/compileCache.cjs"
    private static let binaryHash = "8f965fea2cb9d8a9892d77c7bb6753ee36e9638ded5ac6168c15fd202eefecf4"
    private static let files = VerifiedFiles()
    static let changed = "The installed T3 package changed. Waiting for a verified Codex writer."

    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int

        init?(_ path: String) {
            var value = stat()
            guard lstat(path, &value) == 0 else { return nil }
            self.init(value)
        }

        init?(_ value: stat) {
            guard value.st_uid == 0, value.st_mode & S_IFMT == S_IFREG, value.st_mode & 0o022 == 0 else { return nil }
            (device, inode, size) = (value.st_dev, value.st_ino, value.st_size)
            (seconds, nanos) = (value.st_ctim.tv_sec, value.st_ctim.tv_nsec)
        }

        var date: Date {
            Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
        }
    }

    private final class VerifiedFiles: @unchecked Sendable {
        private let lock = NSLock()
        private var stamps: [FileStamp] = []
        private var archiveHash: String?

        func verify(_ executable: FileStamp, _ resources: FileStamp, expectedArchive: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let candidate = [executable, resources]
            if stamps != candidate {
                archiveHash = Self.hash(binary, matches: executable) == binaryHash
                    ? Self.hash(archive, matches: resources) : nil
                stamps = candidate
            }
            return archiveHash == expectedArchive
        }

        private static func hash(_ path: String, matches expected: FileStamp) -> String? {
            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { return nil }
            defer { _ = close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, FileStamp(info) == expected,
                  let sum = g_checksum_new(G_CHECKSUM_SHA256) else { return nil }
            defer { g_checksum_free(sum) }
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { return nil }
                if count == 0 { break }
                g_checksum_update(sum, buffer, count)
            }
            guard fstat(descriptor, &info) == 0, FileStamp(info) == expected,
                  let digest = g_checksum_get_string(sum) else { return nil }
            return String(cString: digest)
        }
    }

    static func inspect() -> QuotaWriter {
        let database = URL(fileURLWithPath: "/var/lib/pacman/local", isDirectory: true)
        let packageName = "t3code-nightly-bin"
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: database.path)) ?? []
        let candidates = entries.filter { $0.hasPrefix(packageName + "-") }
        guard candidates.count == 1, let name = candidates.first else {
            return .linuxBlocked("No single installed T3 nightly package could be verified.")
        }
        let record = database.appendingPathComponent(name + "/desc")
        guard let metadata = FileStamp(record.path),
              let data = try? QuotaFile.read(record, maximum: 16_384), let text = String(data: data, encoding: .utf8) else {
            return .linuxBlocked(changed)
        }
        func field(_ name: String) -> String? {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            guard let index = lines.firstIndex(of: Substring("%" + name + "%")), index + 1 < lines.count else { return nil }
            return String(lines[index + 1])
        }
        guard field("NAME") == packageName, let installedVersion = field("VERSION"),
              name == packageName + "-" + installedVersion, let epoch = field("INSTALLDATE").flatMap(Int.init),
              epoch > 0 else { return .linuxBlocked(changed) }
        guard let expectedArchive = archiveHashes[installedVersion] else {
            return .linuxBlocked(unverifiedBuildMessage(installedVersion))
        }
        guard let executable = FileStamp(binary), let resources = FileStamp(archive),
              files.verify(executable, resources, expectedArchive: expectedArchive),
              FileStamp(record.path) == metadata else { return .linuxBlocked(changed) }
        let installed = max(Date(timeIntervalSince1970: Double(epoch)), max(metadata.date, max(executable.date, resources.date)))
        let servers = runningServers(executable: executable)
        return classify(installed: installed, serverStarts: servers)
    }

    static func unverifiedBuildMessage(_ value: String) -> String {
        // Package metadata is displayed in public plugin state.
        guard value.utf8.count <= 64,
              value.range(of: #"\A[0-9]{1,3}(?:\.[0-9]{1,3}){2}_nightly\.[0-9]{8}\.[0-9]{1,9}-[0-9]{1,4}\z"#, options: .regularExpression) != nil,
              let separator = value.lastIndex(of: "-") else { return "The installed T3 build could not be identified." }
        let build = value[..<separator].replacingOccurrences(of: "_nightly.", with: "-nightly.")
        return "T3 build \(build) is not verified for Codex on Linux."
    }

    static func classify(installed: Date, serverStarts: [Date]?) -> QuotaWriter {
        guard let serverStarts, serverStarts.count <= 1 else { return .linuxBlocked(changed) }
        guard let started = serverStarts.first else { return .linuxStopped(installed: installed) }
        guard started >= installed else { return .linuxBlocked(changed) }
        // Linux reports boot time to whole seconds. A sample inside the uncertain start second cannot qualify.
        return .linuxRunning(installed: installed, started: started.addingTimeInterval(1))
    }

    private static func runningServers(executable: FileStamp) -> [Date]? {
        guard let systemData = try? QuotaFile.read(URL(fileURLWithPath: "/proc/stat"), maximum: 256 * 1024),
              let system = String(data: systemData, encoding: .utf8),
              let line = system.split(separator: "\n").first(where: { $0.hasPrefix("btime ") }),
              let boot = Double(line.dropFirst(6)),
              let pids = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return nil }
        let frequency = sysconf(Int32(_SC_CLK_TCK))
        guard frequency > 0 else { return nil }
        var starts: [Date] = []
        for pid in pids where Int32(pid) != nil {
            let path = "/proc/" + pid
            var directory = stat()
            guard stat(path, &directory) == 0, directory.st_uid == getuid(),
                  let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path + "/exe") else { continue }
            let process = URL(fileURLWithPath: link.replacingOccurrences(of: " (deleted)", with: "")).lastPathComponent
            guard ["t3code", "electron", "node", "bun"].contains(process) else { continue }
            guard let data = try? QuotaFile.read(URL(fileURLWithPath: path + "/cmdline"), maximum: 128 * 1024) else { continue }
            let argv = data.split(separator: 0).compactMap { String(data: $0, encoding: .utf8) }
            guard let script = argv.first(where: { $0.hasSuffix("/apps/server/dist/bin.mjs") }) else { continue }
            var running = stat()
            guard script == entry, argv.count == 6, Array(argv.prefix(5)) == [binary, "--require", preload, entry, "--bootstrap-fd"],
                  Int32(argv[5]) != nil, link == binary, stat(path + "/exe", &running) == 0, FileStamp(running) == executable,
                  let infoData = try? QuotaFile.read(URL(fileURLWithPath: path + "/stat"), maximum: 8192),
                  let info = String(data: infoData, encoding: .utf8),
                  let end = info.lastIndex(of: ")") else { return nil }
            let fields = info[info.index(after: end)...].split(separator: " ")
            guard fields.count > 19, let ticks = Double(fields[19]) else { return nil }
            starts.append(Date(timeIntervalSince1970: boot + ticks / Double(frequency)))
        }
        return starts
    }
}
#endif
