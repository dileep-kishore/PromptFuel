#if os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Testing
@testable import PromptFuelCore

struct ProcessRunnerTests {
    @Test func concurrentPipesPreserveBinaryInputAndExitCode() async throws {
        let input = Data(repeating: 0xff, count: 512 * 1024)
        let program = """
        import sys
        sys.stdout.buffer.write(b'x' * 131072)
        sys.stdout.buffer.flush()
        sys.stderr.buffer.write(b'y' * 131072)
        sys.stderr.buffer.flush()
        sys.stdout.buffer.write(sys.stdin.buffer.read())
        sys.exit(17)
        """
        let result = try await ProcessRunner.run(
            URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-IBc", program], input: input)
        #expect(result.status == 17)
        #expect(result.output == Data(repeating: 120, count: 131072) + input)
        #expect(result.errorOutput == Data(repeating: 121, count: 131072))
        let early = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/true"), arguments: [], input: input)
        #expect(early.status == 0)
    }

    @Test func childCannotInheritAnUnprotectedHostDescriptor() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("parent-only")
        try Data().write(to: file)
        let fd = open(file.path, O_RDONLY)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(fcntl(fd, F_SETFD, 0) == 0)
        let check = """
        import os, sys
        try:
            inherited = os.path.samestat(os.fstat(int(sys.argv[1])), os.stat(sys.argv[2]))
        except OSError:
            inherited = False
        sys.exit(int(inherited))
        """
        let result = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/python3"),
                                                 arguments: ["-IBc", check, String(fd), file.path])
        #expect(result.status == 0)
    }

    @Test func rejectsEitherOversizedStreamAtItsLimit() async throws {
        for descriptor in ["stdout", "stderr"] {
            do {
                _ = try await ProcessRunner.run(
                    URL(fileURLWithPath: "/usr/bin/python3"),
                    arguments: ["-IBc", "import sys; sys.\(descriptor).buffer.write(b'x' * 65536)"],
                    maxOutput: 1024)
                Issue.record("Accepted an oversized \(descriptor) stream")
            } catch SourceFailure.unavailable(let message) {
                #expect(message.contains("limit"))
            }
        }
        let exact = try await ProcessRunner.run(
            URL(fileURLWithPath: "/usr/bin/printf"), arguments: ["abcd"], maxOutput: 4)
        #expect(exact.output.count == 4)
    }

    @Test func deadlineAfterLeaderExitTerminatesPipeHolder() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = directory.appendingPathComponent("child")
        do {
            _ = try await ProcessRunner.run(
                URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "/bin/sleep 5 & echo $! > \"$1\"; exit 0", "fixture", record.path],
                timeout: 0.6)
            Issue.record("Returned a complete result before the child closed stdout")
        } catch SourceFailure.timeout {}
        let child = try #require(pid_t(try String(contentsOf: record, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await vanished(child))
    }

    @Test func cancellationReapsGroupAndPreservesUnrelatedSibling() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["8"]
        try unrelated.run()
        defer {
            if unrelated.isRunning { kill(unrelated.processIdentifier, SIGKILL) }
            unrelated.waitUntilExit()
        }

        let record = directory.appendingPathComponent("children")
        let task = Task {
            try await ProcessRunner.run(
                URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "/bin/sleep 6 & echo $$ $! > \"$1\"; wait", "fixture", record.path], timeout: 3)
        }
        defer { task.cancel() }
        var children: [pid_t] = []
        for _ in 0..<100 {
            if let contents = try? String(contentsOf: record, encoding: .utf8) {
                children = contents.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            }
            if children.count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(children.count == 2)
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled command returned successfully") }
        catch is CancellationError {}
        for pid in children { #expect(await vanished(pid)) }
        #expect(unrelated.isRunning)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func vanished(_ pid: pid_t) async -> Bool {
        for _ in 0..<100 {
            if kill(pid, 0) < 0 && errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
