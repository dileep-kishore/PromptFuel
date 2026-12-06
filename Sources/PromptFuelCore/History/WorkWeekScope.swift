import Foundation

extension HistoryLedger {
    mutating func handleWorkScope(_ page: HistoryPage, range: Range<Int64>) -> Bool {
        let denied = page.notes.contains("accessDenied")
        let changed = workProjectScope.map { bound in
            page.accountScope.map { $0 != bound } ?? page.available
        } == true
        if denied || changed {
            workAccessSuspended = true
            workFailedWeek = range.lowerBound
            return true
        }
        guard page.available else { return false }
        if let project = page.accountScope {
            workProjectScope = project
            return false
        }
        return workAccessSuspended == true
    }
}
