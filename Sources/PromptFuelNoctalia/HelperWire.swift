import CNoctaliaIPC
import CoreFoundation
import Foundation
import PromptFuelCore

enum WireFailure: String, Error, CaseIterable {
    case invalidRequest, unsupportedVersion, generationChanged, unavailable, actionFailed, invalidReply
}

enum HelperWire {
    static let version = 1
    static let requestLimit = Int(PF_REQUEST_LIMIT)
    static let replyLimit = Int(PF_REPLY_LIMIT)
    static let runtime = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"] ?? ""

    static func object(_ bytes: Data) throws -> [String: Any] {
        guard let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            throw WireFailure.invalidRequest
        }
        return object
    }

    static func pack(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number == NSNumber(value: number.intValue) else { return nil }
        return number.intValue
    }

    static func valid(_ args: [String]) -> Bool {
        guard let verb = args.first else { return false }
        switch (verb, args.count) {
        case ("display", 1), ("refresh", 1), ("opened", 1), ("closed", 1), ("suspend", 1), ("resume", 1):
            return true
        case ("connect", 2), ("disconnect", 2):
            return ["claudeWork", "grok"].contains(args[1])
        case ("pin", 3):
            return (AccountID(rawValue: args[1]) != nil || args[1] == "openRouter") && ["on", "off"].contains(args[2])
        case ("window", 3):
            return AccountID(rawValue: args[1]) != nil && (args[2] == "auto" || DisplayPreferences.supports(window: args[2]))
        case ("billing", 3):
            return BillingID(rawValue: args[1]) != nil && ["set", "remove"].contains(args[2])
        case ("peer", 3):
            return ["peer1", "peer2"].contains(args[1]) && (args[2] == "off" || HistoryHosts.isAlias(args[2]))
        case ("budget", 2):
            if args[1] == "off" { return true }
            guard args[1].utf8.count <= 32, let amount = Double(args[1]) else { return false }
            return amount.isFinite && amount > 0
        default:
            return false
        }
    }

    struct Request {
        let args: [String]
        let generation: UUID?

        init(args: [String], generation: UUID?) throws {
            guard HelperWire.valid(args) else { throw WireFailure.invalidRequest }
            self.args = args
            self.generation = generation
        }

        init(data: Data) throws {
            guard data.count <= requestLimit else { throw WireFailure.invalidRequest }
            let object = try HelperWire.object(data)
            guard Set(object.keys).isSubset(of: ["version", "generation", "arguments"]),
                  let args = object["arguments"] as? [String] else { throw WireFailure.invalidRequest }
            guard integer(object["version"]) == version else { throw WireFailure.unsupportedVersion }
            var generation: UUID?
            if let value = object["generation"] {
                guard let string = value as? String, let uuid = UUID(uuidString: string) else {
                    throw WireFailure.invalidRequest
                }
                generation = uuid
            }
            try self.init(args: args, generation: generation)
        }

        func encode() throws -> Data {
            var object: [String: Any] = ["version": version, "arguments": args]
            object["generation"] = generation?.uuidString
            return try pack(object)
        }
    }

    static func receive(_ fd: Int32, limit: Int, milliseconds: Int32) -> Data? {
        var bytes = Data(count: limit)
        let count = bytes.withUnsafeMutableBytes { pf_read_frame(fd, $0.baseAddress, $0.count, milliseconds) }
        guard count > 0 else { return nil }
        bytes.count = Int(count)
        return bytes
    }

    static func send(_ bytes: Data, fd: Int32) -> Bool {
        bytes.withUnsafeBytes { pf_write_frame(fd, $0.baseAddress, $0.count, 1500) == 0 }
    }

    static func localError(_ error: WireFailure) -> Data {
        Data("{\"version\":1,\"ok\":false,\"error\":\"\(error.rawValue)\"}".utf8)
    }

    static func client(_ request: Request) throws -> (Data, Bool) {
        let fd = pf_connect(runtime, 1000)
        guard fd >= 0 else { throw WireFailure.unavailable }
        defer { pf_disconnect(fd) }
        let bytes = try request.encode()
        guard bytes.count <= requestLimit, send(bytes, fd: fd),
              let reply = receive(fd, limit: replyLimit, milliseconds: request.args.first == "billing" ? 55_000 : 8_000)
        else { throw WireFailure.unavailable }
        let object = try self.object(reply)
        guard integer(object["version"]) == version, let string = object["generation"] as? String,
              let generation = UUID(uuidString: string), let revision = integer(object["revision"]), revision >= 0,
              let ok = object["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID() else {
            throw WireFailure.invalidReply
        }
        if let wanted = request.generation, generation != wanted { throw WireFailure.generationChanged }
        var keys: Set<String> = ["version", "generation", "revision", "ok"]
        if !ok.boolValue {
            guard let code = object["error"] as? String, WireFailure(rawValue: code) != nil else {
                throw WireFailure.invalidReply
            }
            keys.insert("error")
        } else if request.args == ["display"] {
            guard let display = object["display"] as? [String: Any], integer(display["version"]) == version else {
                throw WireFailure.invalidReply
            }
            keys.insert("display")
        }
        guard Set(object.keys) == keys else { throw WireFailure.invalidReply }
        return (reply, ok.boolValue)
    }
}
