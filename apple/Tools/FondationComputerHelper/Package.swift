// swift-tools-version: 6.0
// Computer helper of the Fondation bots: the daemon talks to it over a Unix socket, one JSON
// line per message. `ComputerHelperCore` holds everything testable without macOS permissions
// (protocol, token, routing, AX tree model, takeover detection) and, under `System/`, the
// access to macOS (ScreenCaptureKit, accessibility, CGEvent, NSWorkspace).
// `FondationComputerMessages` serves the iMessage channel (P3): it reads `chat.db` read-only
// (Full Disk Access is granted to the helper) and sends through Messages with AppleScript.
// `FondationVM` runs the bots' macOS VMs (P4): life cycle and storage, testable through the
// `VirtualizationBackend` protocol without Virtualization.framework.
// `ComputerHelperFixture` is the AppKit test app driven by the gated system tests.
import PackageDescription

let package = Package(
    name: "FondationComputerHelper",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ComputerHelperCore", targets: ["ComputerHelperCore"]),
        .library(name: "FondationComputerMessages", targets: ["FondationComputerMessages"]),
        .library(name: "FondationVM", targets: ["FondationVM"]),
        .executable(name: "FondationComputerHelper", targets: ["FondationComputerHelper"]),
        .executable(name: "ComputerHelperFixture", targets: ["ComputerHelperFixture"]),
    ],
    targets: [
        .target(name: "ComputerHelperCore"),
        .target(
            name: "FondationComputerMessages",
            dependencies: ["ComputerHelperCore"],
            linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "FondationVM"),
        .executableTarget(
            name: "FondationComputerHelper",
            dependencies: ["ComputerHelperCore", "FondationComputerMessages", "FondationVM"]),
        .executableTarget(name: "ComputerHelperFixture", path: "TestFixture"),
        .testTarget(name: "ComputerHelperCoreTests", dependencies: ["ComputerHelperCore"]),
        .testTarget(
            name: "FondationComputerMessagesTests",
            dependencies: ["FondationComputerMessages", "ComputerHelperCore"]),
        .testTarget(name: "FondationVMTests", dependencies: ["FondationVM"]),
        // The fixture is a dependency so `swift test --filter` always builds it.
        .testTarget(
            name: "ComputerHelperSystemTests",
            dependencies: ["ComputerHelperCore", "ComputerHelperFixture"]),
    ]
)
