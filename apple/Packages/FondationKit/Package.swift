// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FondationKit",
    platforms: [
        .macOS(.v15),
        .iOS(.v18)
    ],
    products: [
        .library(name: "FondationKit", targets: ["FondationKit"]),
        // Dictée (moteurs, découpage, cloud) : aussi utilisée par l'assistant `fondation-speech` du démon.
        .library(name: "FondationSpeech", targets: ["FondationSpeech"]),
        // Widgets iOS : données et textes partagés par l'app et l'extension WidgetKit (sans SwiftUI lourd).
        .library(name: "FondationWidgetCore", targets: ["FondationWidgetCore"])
    ],
    targets: [
        .target(
            name: "FondationSpeech",
            path: "Sources/FondationSpeech"
        ),
        .target(
            name: "FondationKit",
            dependencies: ["FondationSpeech"],
            path: "Sources/FondationKit",
            // Health suggestion card art (Mac and iOS).
            resources: [.process("Health/HealthCards.xcassets")]
        ),
        .testTarget(
            name: "FondationKitTests",
            dependencies: ["FondationKit"],
            path: "Tests/FondationKitTests"
        ),
        .target(
            name: "FondationWidgetCore",
            path: "Sources/FondationWidgetCore"
        ),
        .testTarget(
            name: "FondationWidgetCoreTests",
            dependencies: ["FondationWidgetCore"],
            path: "Tests/FondationWidgetCoreTests"
        ),
        .testTarget(
            name: "FondationSpeechTests",
            dependencies: ["FondationSpeech"],
            path: "Tests/FondationSpeechTests"
        )
    ]
)
