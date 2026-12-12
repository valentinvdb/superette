// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Superette",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SuperetteEngine", targets: ["SuperetteEngine"]),
        .executable(name: "superette-cli", targets: ["superette-cli"]),
        .executable(name: "Superette", targets: ["Superette"]),
    ],
    targets: [
        .target(name: "SuperetteEngine"),
        .executableTarget(name: "superette-cli", dependencies: ["SuperetteEngine"]),
        .executableTarget(name: "Superette", dependencies: ["SuperetteEngine"]),
        .testTarget(name: "SuperetteEngineTests", dependencies: ["SuperetteEngine"]),
    ],
    swiftLanguageModes: [.v5]
)
