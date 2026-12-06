import Foundation

struct WorkWeekAliasEvidence: Codable, Equatable {
    let aliases: [String]
    var priorStamp: Int64?
    var usage: [Int]?
    var model: String?
    var pricingUnavailable: Bool?

    func isValid(weekStart: Int64, observed: Int64?) -> Bool {
        guard WorkWeekRequests.validAliases(aliases) else { return false }
        if let priorStamp {
            return usage == nil && model == nil && pricingUnavailable == nil &&
                (max(0, weekStart - 31 * HistoryLedger.day)..<weekStart).contains(priorStamp)
                && observed.map { priorStamp <= $0 } == true
        }
        guard let usage, usage.count == 6 else { return false }
        return UsageEvent.validWorkModel(model, unavailable: pricingUnavailable) &&
            usage.allSatisfy { (0...10_000_000_000).contains($0) } && usage[3] == 0 && usage[5] <= usage[4]
    }
}
