import Foundation

enum ClaudeResetGrants {
    static func inventory(in data: Data, at now: Date) throws -> ResetCreditInventory {
        guard let response = try? JSONDecoder().decode(Usage.self, from: data) else {
            throw SourceFailure.unavailable("Claude returned an unreadable usage response.")
        }
        guard let block = response.block, block.eligible else { return .notReported }
        var credits = [ResetCreditItem]()
        var partial = false
        for record in block.grants {
            guard let grant = record.value else { partial = true; continue }
            guard !grant.paused, grant.remaining > 0, grant.startsAt.map({ $0 <= now }) ?? true,
                  grant.endsAt.map({ $0 > now }) ?? true else { continue }
            guard grant.remaining <= 50 - credits.count else { return .notReported }
            credits.append(contentsOf: repeatElement(ResetCreditItem(scope: grant.scope, expiresAt: grant.endsAt), count: grant.remaining))
        }
        return partial && credits.isEmpty ? .notReported : .items(credits, partial: partial)
    }

    private struct Usage: Decodable {
        let block: Block?
        enum CodingKeys: String, CodingKey { case block = "cedar_ember" }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            block = try? fields.decode(Block.self, forKey: .block)
        }
    }

    private struct Block: Decodable {
        let eligible: Bool
        let grants: [Record]
        enum CodingKeys: String, CodingKey { case eligible, grants }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            eligible = try fields.decode(Bool.self, forKey: .eligible)
            var rows = try fields.nestedUnkeyedContainer(forKey: .grants)
            var records = [Record]()
            while !rows.isAtEnd {
                guard records.count < 200 else { throw CocoaError(.coderInvalidValue) }
                records.append(try rows.decode(Record.self))
            }
            grants = records
        }
    }

    private struct Record: Decodable {
        let value: Grant?
        init(from decoder: Decoder) { value = try? Grant(from: decoder) }
    }

    private struct Grant: Decodable {
        let remaining: Int
        let paused: Bool
        let startsAt, endsAt: Date?
        let scope: ResetCreditScope
        enum CodingKeys: String, CodingKey {
            case remaining = "resets_left", total = "resets_total", paused, startsAt = "starts_at", endsAt = "ends_at"
            case givesBackWeekly = "gives_back_weekly", type, clears
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let count = try fields.decode(Int.self, forKey: .remaining)
            let total = try fields.decodeIfPresent(Int.self, forKey: .total)
            guard count >= 0, total.map({ $0 >= count }) ?? true else { throw CocoaError(.coderInvalidValue) }
            remaining = count
            paused = try fields.decode(Bool.self, forKey: .paused)
            func bound(_ key: CodingKeys) throws -> Date? {
                guard let raw = try fields.decodeIfPresent(String.self, forKey: key) else { return nil }
                guard let date = QuotaDate.parse(raw) else { throw CocoaError(.coderInvalidValue) }
                return date
            }
            startsAt = try bound(.startsAt)
            endsAt = try bound(.endsAt)
            if let startsAt, let endsAt, startsAt > endsAt { throw CocoaError(.coderInvalidValue) }
            scope = Self.refillScope(fields)
        }

        static func refillScope(_ fields: KeyedDecodingContainer<CodingKeys>) -> ResetCreditScope {
            if (try? fields.decode(Bool.self, forKey: .givesBackWeekly)) == true { return .fable }
            if let type = try? fields.decode(String.self, forKey: .type) {
                switch type {
                case "session": return .session
                case "weekly": return .weekly
                case "full": return .full
                default: break
                }
            }
            guard let clears = try? fields.decode([String].self, forKey: .clears) else { return .unspecified }
            switch Set(clears) {
            case ["five_hour"]: return .session
            case ["seven_day"]: return .weekly
            case ["five_hour", "seven_day"]: return .full
            default: return .unspecified
            }
        }
    }
}
