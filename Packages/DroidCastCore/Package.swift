// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DroidCastCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "DroidCastCore",
            targets: ["DroidCastCore"]
        )
    ],
    targets: [
        .target(
            name: "DroidCastCore",
            path: "Sources/DroidCastCore"
        ),
        .testTarget(
            name: "DroidCastCoreTests",
            dependencies: ["DroidCastCore"],
            path: "Tests/DroidCastCoreTests"
        )
    ]
)
