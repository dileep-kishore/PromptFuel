#if os(Linux)
import Foundation

public enum LinuxPowerState {
    public static func isConstrained() -> Bool { isConstrained(sysfs: "/sys") }

    static func isConstrained(sysfs: String) -> Bool {
        let firmware = sysfs + "/firmware/acpi/platform_profile"
        let cpu = sysfs + "/devices/system/cpu/cpufreq/policy0/energy_performance_preference"
        if value(at: firmware) == "low-power" || value(at: cpu) == "power" { return true }
        let thermal = sysfs + "/class/thermal"
        let zones = (try? FileManager.default.contentsOfDirectory(atPath: thermal)) ?? []
        for zone in zones where zone.hasPrefix("thermal_zone") {
            let base = thermal + "/" + zone + "/"
            guard let temperature = value(at: base + "temp").flatMap(Int.init),
                  let entries = try? FileManager.default.contentsOfDirectory(atPath: base) else { continue }
            for entry in entries where entry.hasPrefix("trip_point_") && entry.hasSuffix("_type") {
                guard let severity = value(at: base + entry), severity == "hot" || severity == "critical",
                      let limit = value(at: base + String(entry.dropLast(4)) + "temp").flatMap(Int.init) else { continue }
                if limit > 0 && temperature >= limit { return true }
            }
        }
        return false
    }

    private static func value(at path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
