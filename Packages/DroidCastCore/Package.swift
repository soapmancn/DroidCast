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
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-ssl.git", "2.27.0"..<"2.32.0")
    ],
    targets: [
        .target(
            name: "DroidCastCore",
            dependencies: [
                .product(name: "NIOSSL", package: "swift-nio-ssl")
            ],
            path: "Sources/DroidCastCore"
        ),
        .testTarget(
            name: "DroidCastCoreTests",
            dependencies: ["DroidCastCore"],
            path: "Tests/DroidCastCoreTests"
        )
    ]
)
