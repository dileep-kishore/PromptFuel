import CNoctaliaIPC
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@MainActor
final class HelperServer {
    private let collection: NoctaliaCollection
    private let generation = UUID()
    private var revision = 0
    private var ready = false
    private var stopping = false
    private var termination: AsyncStream<Void>.Continuation?
    private var clients: [UUID: Task<Void, Never>] = [:]

    private func stop() {
        stopping = true
        termination?.finish()
    }

    private func socketIO<T>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    init(collection: NoctaliaCollection) {
        self.collection = collection
    }

    private func notice(_ event: String) {
        guard !stopping else { return }
        let line = "{\"version\":1,\"generation\":\"\(generation.uuidString)\",\"revision\":\(revision),\"event\":\"\(event)\"}\n"
        if Data(line.utf8).withUnsafeBytes({ pf_notice($0.baseAddress, $0.count) }) != 0 { stop() }
    }

    private func reply(_ input: Data) async -> Data {
        var object: [String: Any] = ["version": HelperWire.version, "generation": generation.uuidString, "revision": revision, "ok": false]
        do {
            let request = try HelperWire.Request(data: input)
            guard request.generation.map({ $0 == generation }) ?? true else { throw WireFailure.generationChanged }
            guard ready && !stopping && !Task.isCancelled else { throw WireFailure.unavailable }
            if request.args == ["display"] {
                let data = try await collection.presentation()
                guard data.count <= HelperWire.replyLimit else { throw WireFailure.invalidReply }
                let display = try HelperWire.object(data)
                guard HelperWire.integer(display["version"]) == HelperWire.version else { throw WireFailure.invalidReply }
                object["display"] = display
            } else {
                try await collection.perform(request.args)
            }
            guard !stopping && !Task.isCancelled else { throw WireFailure.unavailable }
            // A verified change can arrive during a display read. Fence that reply at its starting revision.
            if request.args != ["display"] { object["revision"] = revision }
            object["ok"] = true
            let data = try HelperWire.pack(object)
            guard data.count <= HelperWire.replyLimit else { throw WireFailure.invalidReply }
            return data
        } catch {
            let code = (error as? WireFailure) ?? .actionFailed
            object.removeValue(forKey: "display")
            object["ok"] = false
            object["error"] = code.rawValue
            return (try? HelperWire.pack(object)) ?? HelperWire.localError(code)
        }
    }

    private func handle(_ fd: Int32) {
        guard clients.count < 12 else { pf_disconnect(fd); return }
        let id = UUID()
        clients[id] = Task {
            defer {
                pf_disconnect(fd)
                clients.removeValue(forKey: id)
            }
            let request = await socketIO { HelperWire.receive(fd, limit: HelperWire.requestLimit, milliseconds: 1500) }
            guard let request, !Task.isCancelled else { return }
            let response = await reply(request)
            guard !Task.isCancelled else { return }
            _ = await socketIO { HelperWire.send(response, fd: fd) }
        }
    }

    func run(listener: OpaquePointer) async {
        let (lifetime, termination) = AsyncStream<Void>.makeStream()
        self.termination = termination
        let signals = [SIGTERM, SIGINT, SIGHUP].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in self?.stop() }
            source.resume()
            return source
        }
        defer { for source in signals { source.cancel() } }
        guard pf_prepare_stream() == 0 else { return }
        collection.onChange = { [weak self] event in
            guard let self, !self.stopping else { return }
            self.revision += 1
            if self.ready { self.notice(event.rawValue) }
        }
        let startup = Task {
            let available = await collection.start()
            guard !stopping && !Task.isCancelled else { return }
            ready = available
            notice(available ? "ready" : "paused")
        }
        let incoming = DispatchSource.makeReadSource(fileDescriptor: pf_listener_fd(listener), queue: .main)
        incoming.setEventHandler { [weak self] in
            guard let self, !self.stopping else { return }
            for _ in 0..<12 {
                let fd = pf_accept_client(listener)
                if fd < 0 { break }
                self.handle(fd)
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            self?.notice("heartbeat")
        }
        timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .milliseconds(25))
        incoming.resume()
        timer.resume()
        for await _ in lifetime {}
        incoming.cancel()
        timer.cancel()
        self.termination = nil
        collection.onChange = nil
        startup.cancel()
        let draining = Array(clients.values)
        for task in draining { task.cancel() }
        // On plugin unload the lock must outlive all collection writes, including outstanding interactive requests.
        alarm(5)
        await collection.stop()
        await startup.value
        for task in draining { await task.value }
        alarm(0)
    }
}
