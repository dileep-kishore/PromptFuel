import CNoctaliaIPC
import Foundation
import PromptFuelCore
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@main
struct HelperMain {
    private static func output(_ data: Data) {
        var line = data
        line.append(10)
        try? FileHandle.standardOutput.write(contentsOf: line)
    }

    @MainActor
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        if args == ["serve"] {
            guard let listener = pf_listen(HelperWire.runtime) else { exit(1) }
            await HelperServer(collection: NoctaliaCollection()).run(listener: listener)
            pf_close_listener(listener)
            return
        }
        if args == ["doctor"] {
            guard pf_runtime_valid(HelperWire.runtime) == 1 else {
                print("Runtime directory unavailable. Check XDG_RUNTIME_DIR ownership, mode 0700 and path length.")
                exit(1)
            }
            do {
                let temporary = FileManager.default.temporaryDirectory
                let verified = try await HistoryCollector(directory: temporary).verifyTransport(host: .local)
                guard verified == 140 else { throw WireFailure.unavailable }
                print("Protocol 1. Private runtime directory verified. Packaged history projector passed (140 synthetic tokens).")
                print(QuotaCollector().codexWriterDiagnostic() ?? "T3 Codex writer verified.")
            } catch {
                print("Packaged history projector failed. Check the installed resource, Python 3 and process launcher.")
                exit(1)
            }
            return
        }
        do {
            var generation: UUID?
            if args.first == "--generation" {
                guard args.count >= 3, let value = UUID(uuidString: args[1]) else { throw WireFailure.invalidRequest }
                generation = value
                args.removeFirst(2)
            }
            let request = try HelperWire.Request(args: args, generation: generation)
            let (reply, ok) = try HelperWire.client(request)
            output(reply)
            exit(ok ? 0 : 1)
        } catch {
            output(HelperWire.localError(error as? WireFailure ?? .invalidReply))
            exit(1)
        }
    }
}
