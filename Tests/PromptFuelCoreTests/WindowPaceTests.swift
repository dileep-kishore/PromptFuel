import Foundation
import Testing
@testable import PromptFuelCore

@Suite struct WindowPaceTests {
    private let midpoint = Date(timeIntervalSince1970: 1_796_428_800)
    private func window(_ used: Double) -> QuotaWindow {
        QuotaWindow(label: "Weekly", remaining: 100 - used,
                    start: midpoint.addingTimeInterval(-302_400), reset: midpoint.addingTimeInterval(302_400))
    }

    @Test func midpointCutoffsAndCalendarBoundary() throws {
        for (used, label) in [(38.0,"Slower use"),(45.0,"Slower use"),(49.0,"On track"),(50.0,"On track"),(50.01,"Faster use")] {
            let pace = try #require(window(used).pace(at: midpoint))
            #expect(pace.label == label)
            #expect(abs(pace.delta - (used - 50)) < 0.00001)
            #expect((pace.exhaustion != nil) == (used > 50))
        }
        #expect(window(50).pace(at: midpoint.addingTimeInterval(-1))?.exhaustion != nil)
        #expect(window(50).pace(at: midpoint.addingTimeInterval(1))?.exhaustion == nil)
    }

    @Test func guardsAndExhaustion() {
        #expect(window(0).pace(at: midpoint) == nil)
        #expect(window(0).supportsPace(at: midpoint))
        #expect(!window(0).supportsPace(at: midpoint, stale: true))
        #expect(!window(0).supportsPace(at: midpoint.addingTimeInterval(302_400)))
        #expect(!QuotaWindow(label: "Unknown", remaining: 100).supportsPace(at: midpoint))
        #expect(window(50).pace(at: midpoint, stale: true) == nil)
        #expect(window(50).pace(at: midpoint.addingTimeInterval(302_400)) == nil)
        #expect(window(50).pace(at: midpoint.addingTimeInterval(-302_350)) == nil)
        #expect(QuotaWindow(label: "Unknown", remaining: 40).pace(at: midpoint) == nil)
        #expect(window(100).pace(at: midpoint)?.label == "Exhausted")
        #expect(window(100).pace(at: midpoint)?.exhaustion == nil)
    }
}
