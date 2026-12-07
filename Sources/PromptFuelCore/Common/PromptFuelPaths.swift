import Foundation

public enum PromptFuelPaths {
    public static let identifier = "io.github.dileep-kishore.PromptFuel"

#if os(Linux)
    // swift-corelibs Foundation resolves the passwd entry even when a desktop or fixture sets HOME.
    static let homeDirectory: URL = {
        if let path = ProcessInfo.processInfo.environment["HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }()

    public static let supportDirectory = xdgDirectory("XDG_STATE_HOME", fallback: ".local/state")
    public static let configurationDirectory = xdgDirectory("XDG_CONFIG_HOME", fallback: ".config")

    private static func xdgDirectory(_ variable: String, fallback: String) -> URL {
        let setting = ProcessInfo.processInfo.environment[variable]
        let base = setting.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? homeDirectory.appendingPathComponent(fallback, isDirectory: true)
        return base.appendingPathComponent("promptfuel", isDirectory: true)
    }
#else
    static let homeDirectory = FileManager.default.homeDirectoryForCurrentUser
    public static let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(identifier, isDirectory: true)
#endif

    static let bindingsDirectory = supportDirectory.appendingPathComponent("QuotaIdentities", isDirectory: true)
}
