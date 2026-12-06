// swift-tools-version: 6.0
import PackageDescription

var products: [Product] = [.library(name: "PromptFuelCore", targets: ["PromptFuelCore"])]
var targets: [Target] = []
var coreDependencies: [Target.Dependency] = []

#if os(Linux)
products.append(.executable(name: "promptfuel-noctalia", targets: ["PromptFuelNoctalia"]))
targets += [
    .systemLibrary(name: "SQLite3", pkgConfig: "sqlite3"),
    .systemLibrary(name: "CGLib", pkgConfig: "glib-2.0"),
    .systemLibrary(name: "CLibSecret", pkgConfig: "libsecret-1"),
    .systemLibrary(name: "CCurl", pkgConfig: "libcurl"),
    .target(name: "CPOSIXLinux"),
    .target(name: "CProviderLinux", dependencies: ["CLibSecret", "CCurl"]),
    .target(name: "CNoctaliaIPC"),
    .executableTarget(name: "PromptFuelNoctalia", dependencies: ["PromptFuelCore", "CNoctaliaIPC"])
]
coreDependencies = ["SQLite3", "CGLib", "CPOSIXLinux", "CProviderLinux"]
#else
products.append(.executable(name: "PromptFuel", targets: ["PromptFuelApp"]))
targets.append(.executableTarget(name: "PromptFuelApp", dependencies: ["PromptFuelCore"], resources: [.process("Resources")]))
#endif

targets += [
    .target(name: "PromptFuelCore", dependencies: coreDependencies, resources: [.copy("History/Resources/history_projector.py")]),
    .testTarget(name: "PromptFuelCoreTests", dependencies: ["PromptFuelCore"])
]

let package = Package(
    name: "PromptFuel",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v5]
)
