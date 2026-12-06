#if os(Linux)
import Glibc
import CPOSIXLinux
private typealias Child = pf_process
private let closeFD = Glibc.close
private let makePipe = pf_cloexec_pipe
private let writeInput = pf_pipe_write
#else
import Darwin
private typealias Child = pid_t
private let closeFD = Darwin.close
private let makePipe = Darwin.pipe
private let writeInput = Darwin.write
#endif
import Foundation

public struct ProcessOutput: Sendable {
    public let output: Data
    public let errorOutput: Data
    public let status: Int32
}

public enum ProcessRunner {
    public static func run(
        _ executable: URL,
        arguments: [String],
        input: Data? = nil,
        environment: [String: String]? = nil,
        timeout: TimeInterval = 15,
        maxOutput: Int = 4 * 1024 * 1024
    ) async throws -> ProcessOutput {
        guard executable.isFileURL, executable.path.hasPrefix("/"), timeout.isFinite, maxOutput >= 0 else {
            throw SourceFailure.unavailable("Invalid subprocess configuration.")
        }
        let environment = environment ?? standardEnvironment
        guard !([executable.path] + arguments).contains(where: { $0.utf8.contains(0) }),
              environment.allSatisfy({ key, value in
                  !key.isEmpty && !key.contains("=") && !key.utf8.contains(0) && !value.utf8.contains(0)
              })
        else { throw SourceFailure.unavailable("Invalid subprocess arguments.") }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try cancellation.check(until: deadline)
                        let channels = try Channels()
                        let child = try launch(executable.path, arguments, environment, channels)
                        defer { cleanUp(child) }
                        channels.closeChildEnds()
                        return try channels.communicate(
                            with: child, input: input ?? Data(), limit: maxOutput,
                            deadline: deadline, cancellation: cancellation)
                    })
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private static var standardEnvironment: [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        let allowed = ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "SSH_AUTH_SOCK"]
        var env = inherited.filter { allowed.contains($0.key) || $0.key.hasPrefix("LC_") }
#if os(Linux)
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
#else
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
#endif
        return env
    }

    private static func launch(
        _ binary: String, _ args: [String], _ env: [String: String], _ channels: Channels
    ) throws -> Child {
        var argv: [UnsafeMutablePointer<CChar>?] = ([binary] + args).map { strdup($0) }
        var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
        defer { for string in argv + envp { free(string) } }
        guard !argv.contains(nil), !envp.contains(nil) else { throw SourceFailure.unavailable("Out of memory.") }
        argv.append(nil)
        envp.append(nil)
#if os(Linux)
        var child = Child()
        try check(pf_spawn(binary, argv, envp, channels.stdin.reader.fd, channels.stdout.writer.fd,
                           channels.stderr.writer.fd, &child))
        return child
#else
        // Darwin spawn flags and group setup follow CodexBar's SpawnedProcessGroup (MIT).
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        try check(posix_spawn_file_actions_adddup2(&actions, channels.stdin.reader.fd, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, channels.stdout.writer.fd, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, channels.stderr.writer.fd, STDERR_FILENO))
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)))

        var pid: pid_t = 0
        try check(posix_spawn(&pid, binary, &actions, &attributes, argv, envp))
        return pid
#endif
    }

    private static func check(_ status: Int32) throws {
        guard status == 0 else { throw SourceFailure.unavailable("Subprocess setup failed (\(status)).") }
    }

    private static func cleanUp(_ child: Child) {
#if os(Linux)
        // Closing the socket also works when the kernel closes all FDs after forced helper loss.
        _ = closeFD(child.control)
        let pid = child.supervisor
        var result: Int32
#else
        let pid = child
        // The unreaped leader reserves its PID, including when a descendant holds a pipe open.
        var info = siginfo_t()
        var result: Int32
        repeat { result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) }
        while result < 0 && errno == EINTR
        guard result == 0, pid > 1 else { return }
        kill(-pid, SIGKILL)
#endif
        var status: Int32 = 0
        for _ in 0..<20 {
            result = waitpid(pid, &status, WNOHANG)
            if result == pid || (result < 0 && errno != EINTR) { return }
            usleep(5_000)
        }
        // An uninterruptible kernel operation can delay exit after SIGKILL; keep the reaper off the caller's deadline.
        DispatchQueue.global(qos: .utility).async {
            var lateStatus: Int32 = 0
            while waitpid(pid, &lateStatus, 0) < 0 && errno == EINTR {}
        }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func check(until deadline: TimeInterval) throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        if ProcessInfo.processInfo.systemUptime >= deadline { throw SourceFailure.timeout }
    }
}

private final class Descriptor {
    private(set) var fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    deinit { close() }
    func close() {
        if fd >= 0 { _ = closeFD(fd); fd = -1 }
    }
    func nonblocking() throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw SourceFailure.unavailable("Unable to set pipe flags.")
        }
    }
}

private struct PipePair {
    let reader: Descriptor
    let writer: Descriptor
    init() throws {
        var fds = [Int32](repeating: -1, count: 2)
        guard makePipe(&fds) == 0 else { throw SourceFailure.unavailable("Unable to open subprocess pipes.") }
        defer { for fd in fds { _ = closeFD(fd) } }
        // Reserve descriptors above stdio even when the GUI host launched with a standard stream closed.
        let readFD = fcntl(fds[0], F_DUPFD_CLOEXEC, 3)
        guard readFD >= 0 else { throw SourceFailure.unavailable("Unable to reserve subprocess pipe.") }
        reader = Descriptor(readFD)
        let writeFD = fcntl(fds[1], F_DUPFD_CLOEXEC, 3)
        guard writeFD >= 0 else { throw SourceFailure.unavailable("Unable to reserve subprocess pipe.") }
        writer = Descriptor(writeFD)
    }
}

private final class Channels {
    let stdin: PipePair
    let stdout: PipePair
    let stderr: PipePair

    init() throws {
        stdin = try PipePair()
        stdout = try PipePair()
        stderr = try PipePair()
        try stdin.writer.nonblocking()
        try stdout.reader.nonblocking()
        try stderr.reader.nonblocking()
#if !os(Linux)
        guard fcntl(stdin.writer.fd, F_SETNOSIGPIPE, 1) == 0 else {
            throw SourceFailure.unavailable("Unable to protect subprocess input.")
        }
#endif
    }

    func closeChildEnds() {
        stdin.reader.close()
        stdout.writer.close()
        stderr.writer.close()
    }

    func communicate(
        with child: Child, input: Data, limit: Int, deadline: TimeInterval, cancellation: CancellationFlag
    ) throws -> ProcessOutput {
        var output = Data(), errors = Data()
        var written = 0
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        if input.isEmpty { stdin.writer.close() }
        while true {
            try cancellation.check(until: deadline)
            var commandStatus: Int32?
#if os(Linux)
            var status: Int32 = 0
            switch pf_status(child.control, &status) {
            case 1: commandStatus = status
            case 0: break
            default: throw SourceFailure.unavailable("Subprocess exit status unavailable.")
            }
#else
            let pid = child
            var info = siginfo_t()
            if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == -1 {
                if errno == EINTR { continue }
                throw SourceFailure.unavailable("Subprocess exit status unavailable.")
            }
            if info.si_pid == pid {
                commandStatus = info.si_code == CLD_EXITED ? info.si_status : 128 + info.si_status
            }
#endif
            if let status = commandStatus, stdout.reader.fd < 0, stderr.reader.fd < 0 {
                return ProcessOutput(output: output, errorOutput: errors, status: status)
            }
            var events = [
                pollfd(fd: stdin.writer.fd, events: Int16(POLLOUT), revents: 0),
                pollfd(fd: stdout.reader.fd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: stderr.reader.fd, events: Int16(POLLIN), revents: 0)
            ]
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            let milliseconds = Int32(max(0, min(50, ceil(remaining * 1_000))))
            let n = poll(&events, nfds_t(events.count), milliseconds)
            if n < 0 {
                if errno == EINTR { continue }
                throw SourceFailure.unavailable("Unable to monitor subprocess pipes.")
            }
            if events[0].revents != 0 {
                let count = input.withUnsafeBytes {
                    writeInput(stdin.writer.fd, $0.baseAddress!.advanced(by: written), min(input.count - written, buffer.count))
                }
                if count > 0 { written += count }
                if written == input.count || (count < 0 && errno == EPIPE) { stdin.writer.close() }
                else if count < 0 && errno != EAGAIN && errno != EINTR { throw SourceFailure.unavailable("Subprocess input failed.") }
            }
            if events[1].revents != 0 { try drain(stdout.reader, into: &output, buffer: &buffer, limit: limit) }
            if events[2].revents != 0 { try drain(stderr.reader, into: &errors, buffer: &buffer, limit: limit) }
        }
    }

    private func drain(_ source: Descriptor, into data: inout Data, buffer: inout [UInt8], limit: Int) throws {
        let length = buffer.withUnsafeMutableBytes { read(source.fd, $0.baseAddress, $0.count) }
        if length == 0 { source.close(); return }
        if length < 0 {
            if errno == EINTR || errno == EAGAIN { return }
            throw SourceFailure.unavailable("Subprocess output failed.")
        }
        guard length <= limit - data.count else { throw SourceFailure.unavailable("Subprocess output exceeded its limit.") }
        data.append(contentsOf: buffer.prefix(length))
    }
}
