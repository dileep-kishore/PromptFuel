import Foundation

public enum PromptFuelPaths {
    public static let identifier = "io.github.dileep-kishore.PromptFuel"

    public static let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(identifier, isDirectory: true)

    static let bindingsDirectory = supportDirectory.appendingPathComponent("QuotaIdentities", isDirectory: true)
}
