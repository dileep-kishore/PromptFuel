import Foundation

package struct GrokBotPresentation {
    package let reading: CursorBotAllowance?
    package let status: SourceStatus?
    package let now: Date

    package init(reading: CursorBotAllowance?, status: SourceStatus?, now: Date) {
        self.reading = reading
        self.status = status
        self.now = now
    }

    private var trialEnded: Bool { reading?.trialExpiresAt.map { $0 <= now } == true }
    private var windowEnded: Bool { reading?.reset.map { $0 <= now } == true }
    package var remaining: Double? { trialEnded || windowEnded ? nil : reading?.remaining }
    package var value: String { remaining.map(Display.percent) ?? (trialEnded || windowEnded ? "Ended" : "—") }

    package var resetLabel: String? {
        guard remaining != nil, let reset = reading?.reset else { return nil }
        return Display.reset(reset, now: now)
    }

    package var overviewStatus: String? {
        if trialEnded { return "Trial ended" }
        if windowEnded { return "Awaiting reset" }
        if remaining == nil { return "No reading" }
        if Display.isStale(status, now: now) { return "Cached" }
        if reading?.shared == true { return "Shared pool" }
        return reading?.trialExpiresAt == nil ? nil : "Trial"
    }

    package var detailValue: String {
        if let remaining { return Display.percent(remaining) + " left" }
        if trialEnded { return "Trial ended" }
        if windowEnded { return "Awaiting reset reading" }
        return "Allowance unavailable"
    }

    package var detail: String {
        guard let reading else { return status?.message ?? "Awaiting a Cursor dashboard reading" }
        let pool = reading.shared ? (reading.reset == nil ? "Shared pool" : "Shared weekly pool") : "Bot allowance"
        let reset = reading.reset.map {
            ($0 <= now ? "Window ended " : "Resets ") + $0.formatted(date: .abbreviated, time: .shortened)
        }
        let trial = reading.trialExpiresAt.map {
            ($0 <= now ? "Trial ended " : "Trial ends ") + $0.formatted(date: .abbreviated, time: .shortened)
        }
        let age = (Display.isStale(status, now: now) ? "Cached · " : "") + Display.age(reading.observedAt, now: now)
        let reason = status?.message ?? (reading.remaining == nil ? "No percentage reported" : nil)
        return [pool, "Cursor dashboard", reset, trial, age, reason].compactMap { $0 }.joined(separator: " · ")
    }
}
