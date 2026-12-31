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
        )
    ],
    targets: [
        .target(
            name: "SkraCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "SkraCoreTests",
            dependencies: ["SkraCore"]
        )
    ],
    swiftLanguageModes: [.v6]
)
