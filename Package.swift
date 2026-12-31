// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Skra",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "SkraCore",
            targets: ["SkraCore"]
        ),
        .executable(
            name: "Skra",
            targets: ["Skra"]
        )
    ],
    targets: [
        .target(
            name: "SkraCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "Skra",
            dependencies: ["SkraCore"]
        ),
        .testTarget(
            name: "SkraCoreTests",
            dependencies: ["SkraCore"]
        ),
        .testTarget(
            name: "SkraTests",
            dependencies: ["Skra", "SkraCore"]
        )
    ],
    swiftLanguageModes: [.v6]
)
