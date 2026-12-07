import Foundation

package extension HistoryReport {
    var recordedTotal: Int? {
        guard buckets.contains(where: { $0.tokens != nil }) else { return nil }
        var sum = 0
        for day in buckets.compactMap(\.tokens) {
            let added = sum.addingReportingOverflow(day)
            guard !added.overflow, day >= 0 else { return nil }
            sum = added.partialValue
        }
        return sum
    }
}
