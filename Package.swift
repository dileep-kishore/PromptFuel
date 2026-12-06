// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PromptFuel",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PromptFuel", targets: ["PromptFuelApp"]),
        .library(name: "PromptFuelCore", targets: ["PromptFuelCore"])
    ],
    targets: [
        .target(name: "PromptFuelCore", resources: [.copy("History/Resources/history_projector.py")]),
        .executableTarget(name: "PromptFuelApp", dependencies: ["PromptFuelCore"], resources: [.process("Resources")]),
        .testTarget(name: "PromptFuelCoreTests", dependencies: ["PromptFuelCore"])
    ],
    swiftLanguageModes: [.v5]
)
