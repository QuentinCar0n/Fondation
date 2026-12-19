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
        .library(name: "FondationWidgetCore", targets: ["FondationWidgetCore"]),
        // Jumpspace (remote control of the Mac), a bundled extension: the apps import it beside the Kit.
        .library(name: "FondationJumpspace", targets: ["FondationJumpspace"])
    ],
    targets: [
        // The one authenticated HTTP gateway to a daemon (DaemonClient), shared by every target.
        .target(
            name: "FondationHTTP",
            path: "Sources/FondationHTTP"
        ),
        .target(
            name: "FondationSpeech",
            dependencies: ["FondationHTTP"],
            path: "Sources/FondationSpeech"
        ),
        .target(
            name: "FondationKit",
            // FondationWidgetCore: FStatus, the one status vocabulary (re-exported).
            dependencies: ["FondationSpeech", "FondationHTTP", "FondationWidgetCore"],
            path: "Sources/FondationKit",
            // Health suggestion card art (Mac and iOS); What's New pictures and release notes.
            resources: [
                .process("Health/HealthCards.xcassets"),
                .process("WhatsNew/WhatsNew.xcassets"),
                .process("WhatsNew/release-notes.json"),
            ]
        ),
        .testTarget(
            name: "FondationKitTests",
            dependencies: ["FondationKit"],
            path: "Tests/FondationKitTests",
            // Read from disk by the tests (`#filePath`), shared with the Rust protocol tests.
            exclude: ["Fixtures"]
        ),
        .target(
            name: "FondationWidgetCore",
            dependencies: ["FondationHTTP"],
            path: "Sources/FondationWidgetCore"
        ),
        .target(
            name: "FondationJumpspace",
            dependencies: ["FondationKit"],
            path: "Sources/FondationJumpspace"
        ),
        .testTarget(
            name: "FondationJumpspaceTests",
            dependencies: ["FondationJumpspace", "FondationKit"],
            path: "Tests/FondationJumpspaceTests"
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
