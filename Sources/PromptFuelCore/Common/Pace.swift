import Foundation

public struct Pace: Equatable, Sendable {
    public enum Band: String, Sendable {
        case below = "Slower use", on = "On track", above = "Faster use", exhausted = "Exhausted"
    }
    public let band: Band
    public var label: String { band.rawValue }
    /// Percentage points above (positive) or below (negative) even consumption.
    public let delta: Double
    public let exhaustion: Date?
}

public extension QuotaWindow {
    func supportsPace(at now: Date, stale: Bool = false) -> Bool {
        elapsedShareForPace(at: now, stale: stale) != nil
    }

    private func elapsedShareForPace(at now: Date, stale: Bool) -> Double? {
        guard !stale, let start, let reset, start < now, now < reset else { return nil }
        let elapsed = now.timeIntervalSince(start)
        let share = elapsed / reset.timeIntervalSince(start)
        return elapsed >= 60 && share >= 0.01 ? share : nil
    }

    func pace(at now: Date, stale: Bool = false) -> Pace? {
        guard (0..<100).contains(remaining), let start, let share = elapsedShareForPace(at: now, stale: stale) else { return nil }
        let used = (100 - remaining) / 100
        let projection = used / share
        let exhaustion = start.addingTimeInterval(now.timeIntervalSince(start) / used)
        let band: Pace.Band
        if remaining == 0 { band = .exhausted }
        else if projection <= 0.90 { band = .below }
        else if projection <= 1 { band = .on }
        else { band = .above }
        return Pace(band: band, delta: (used - share) * 100, exhaustion: remaining > 0 && projection > 1 ? exhaustion : nil)
    }
}
