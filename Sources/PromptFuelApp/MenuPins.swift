import AppKit
import Combine
import PromptFuelCore

enum PinID: String, CaseIterable, Identifiable {
    case claudeWork, codexPersonal, codexWork, antigravityWork, antigravityPersonal, grok, openRouter

    var id: Self { self }

    var name: String {
        AccountID(rawValue: rawValue)?.label ?? "OpenRouter wallet"
    }

    var brand: String {
        switch self {
        case .claudeWork: return "claude"
        case .codexWork, .codexPersonal: return "codex"
        case .antigravityWork, .antigravityPersonal: return "antigravity"
        case .grok: return "grok"
        case .openRouter: return "openrouter"
        }
    }

    var color: NSColor {
        let light: UInt32
        let dark: UInt32
        switch self {
        case .claudeWork: (light, dark) = (0x91411C, 0xFFAE87)
        case .codexPersonal, .codexWork: (light, dark) = (0x63469A, 0xCBBAFF)
        case .antigravityPersonal, .antigravityWork: (light, dark) = (0x285AA7, 0xA4C8FF)
        case .grok: (light, dark) = (0x394046, 0xF2F4F5)
        case .openRouter: (light, dark) = (0x27664D, 0xA3DEC3)
        }
        return NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    private static let percentWidth = ceil(("100%" as NSString).size(withAttributes: [.font: valueFont]).width)
    private static let moneyWidth = ceil(("$-999.99" as NSString).size(withAttributes: [.font: valueFont]).width)

    static let markSize: CGFloat = 21
    static let discSize: CGFloat = 15
    static let gap: CGFloat = 2
    static let slotSpacing: CGFloat = 3
    static let discOffset = markSize + gap
    static let percentOffset = discOffset + discSize + gap

    /// Width of a pin in the strip, from its mark to the end of its value.
    static func slotWidth(for reading: PinReading) -> CGFloat {
        // Numbers get a fixed width so the strip does not shift as they change.
        if reading.remaining != nil { return percentOffset + percentWidth }
        if reading.id == .openRouter && reading.value.hasPrefix("$") { return discOffset + moneyWidth }
        return discOffset + ceil((reading.value as NSString).size(withAttributes: [.font: valueFont]).width)
    }
}

@MainActor
final class PinPreferences: ObservableObject {
    struct Selection: Codable {
        var order: [String]
        var enabled: Set<String>
        var windows: [String: String]?
    }

    @Published private(set) var selection: Selection
    private let defaults: UserDefaults
    private let key = "menuPinSelection.v1"

    var workWeeklyBudgetUSD: Double? {
        guard let number = defaults.object(forKey: "workWeeklyBudgetUSD") as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let amount = number.doubleValue
        return amount.isFinite && amount > 0 ? amount : nil
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode(Selection.self, from: data) {
            selection = saved
        } else {
            let initial = [PinID.claudeWork.rawValue, PinID.codexPersonal.rawValue]
            selection = Selection(order: initial, enabled: Set(initial))
        }
    }

    var pinned: [PinID] {
        selection.order.compactMap(PinID.init(rawValue:)).filter { selection.enabled.contains($0.rawValue) }
    }

    func set(_ id: PinID, enabled: Bool) {
        var next = selection
        if enabled {
            next.enabled.insert(id.rawValue)
            if !next.order.contains(id.rawValue) { next.order.append(id.rawValue) }
        } else {
            next.enabled.remove(id.rawValue)
        }
        save(next)
    }

    func setWindow(_ name: String?, for pin: PinID) {
        var next = selection
        var windows = next.windows ?? [:]
        windows[pin.rawValue] = name
        next.windows = windows
        save(next)
    }

    private func save(_ next: Selection) {
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: key) }
        selection = next
    }
}

struct PinReading: Equatable {
    var id: PinID
    var value: String
    var spoken: String
    var remaining: Double?
    var stale: Bool
    var observedAt: Date?
}

struct StripLayout {
    struct Slot {
        let reading: PinReading
        let x: CGFloat
    }

    let slots: [Slot]
    let hiddenCount: Int
    let width: CGFloat

    init(readings: [PinReading], budget: CGFloat) {
        var fitted: [Slot] = []
        var used: CGFloat = 0
        for reading in readings {
            let x = fitted.isEmpty ? 0 : used + PinID.slotSpacing
            let end = x + PinID.slotWidth(for: reading)
            if end > budget && !fitted.isEmpty { break }
            fitted.append(Slot(reading: reading, x: x))
            used = end
        }
        slots = fitted
        hiddenCount = readings.count - slots.count
        width = slots.isEmpty ? 22 : used
    }
}
