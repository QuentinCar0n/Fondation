// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "TodayProof",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "<worktree>/apple/Packages/FondationKit")],
    targets: [.executableTarget(name: "TodayProof", dependencies: [.product(name: "FondationKit", package: "FondationKit")],
        swiftSettings: [.swiftLanguageMode(.v5)])]
)
