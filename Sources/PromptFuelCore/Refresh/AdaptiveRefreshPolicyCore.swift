// CodexBar v0.85.0 (5dd48cab), MIT. See Sources/PromptFuelApp/Resources/CodexBar-LICENSE.txt.
import Foundation

/// Quota refresh cadence chosen from how recently the menu was opened.
package enum AdaptiveRefreshPolicyCore {
    private static let recentInteractionThreshold: TimeInterval = 5 * 60
    private static let warmThreshold: TimeInterval = 60 * 60
    private static let idleThreshold: TimeInterval = 4 * 60 * 60
    static let longIdleDelay: TimeInterval = 30 * 60

    static func delay(now: Date, lastMenuOpenAt: Date?, lowPower: Bool) -> TimeInterval {
        guard !lowPower, let lastMenuOpenAt else { return longIdleDelay }
        // A future or clock-adjusted timestamp yields a negative age, which reads as recent.
        let age = now.timeIntervalSince(lastMenuOpenAt)
        if age <= recentInteractionThreshold { return 2 * 60 }
        if age <= warmThreshold { return 5 * 60 }
        if age < idleThreshold { return 15 * 60 }
        return longIdleDelay
    }

    static func nextMenuCadenceChange(after now: Date, lastMenuOpenAt: Date?) -> Date? {
        guard let lastMenuOpenAt else { return nil }
        return [recentInteractionThreshold + 0.001, warmThreshold + 0.001, idleThreshold]
            .map { lastMenuOpenAt.addingTimeInterval($0) }.first { $0 > now }
    }
}
