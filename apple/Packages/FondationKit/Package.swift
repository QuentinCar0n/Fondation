// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FondationKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18)
    ],
    products: [
        .library(name: "FondationKit", targets: ["FondationKit"])
    ],
    targets: [
        .target(
            name: "FondationKit",
            path: "Sources/FondationKit"
        ),
        .testTarget(
            name: "FondationKitTests",
            dependencies: ["FondationKit"],
            path: "Tests/FondationKitTests"
        )
    ]
)
