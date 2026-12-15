// swift-tools-version: 6.0
// Computer helper of the Fondation bots: the daemon talks to it over a Unix socket, one JSON
// line per message. `ComputerHelperCore` holds everything testable without macOS permissions
// (protocol, token, routing, AX tree model, takeover detection). The executables are filled
// in by later tasks.
import PackageDescription

let package = Package(
    name: "FondationComputerHelper",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ComputerHelperCore", targets: ["ComputerHelperCore"]),
        .executable(name: "FondationComputerHelper", targets: ["FondationComputerHelper"]),
        .executable(name: "ComputerHelperFixture", targets: ["ComputerHelperFixture"]),
    ],
    targets: [
        .target(name: "ComputerHelperCore"),
        .executableTarget(name: "FondationComputerHelper", dependencies: ["ComputerHelperCore"]),
        .executableTarget(name: "ComputerHelperFixture", dependencies: ["ComputerHelperCore"]),
        .testTarget(name: "ComputerHelperCoreTests", dependencies: ["ComputerHelperCore"]),
    ]
)
