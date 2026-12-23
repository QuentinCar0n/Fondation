// swift-tools-version: 6.0
// `fondation-vitals`: the program of the Vitals extension (dev.fondation.vitals). The daemon starts
// it when its screen opens and talks to it in JSON-RPC over stdio
// (crates/fondation-runtime/src/ext_host/). `VitalsCore` and `VitalsSMC` are copied from the Vitals
// app, unchanged (UPSTREAM.md). `VitalsScreen` turns the readings into the declarative screen
// (crates/fondation-protocol/src/ext_ui.rs) and answers the requests; it reads nothing itself.
import PackageDescription

let package = Package(
    name: "FondationVitals",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "fondation-vitals", targets: ["fondation-vitals"])],
    targets: [
        .target(name: "VitalsCore"),
        .target(name: "VitalsSMC", dependencies: ["VitalsCore"]),
        .target(name: "VitalsScreen", dependencies: ["VitalsCore"]),
        .executableTarget(name: "fondation-vitals", dependencies: ["VitalsCore", "VitalsSMC", "VitalsScreen"]),
        .testTarget(name: "VitalsCoreTests", dependencies: ["VitalsCore"]),
        .testTarget(name: "VitalsSMCTests", dependencies: ["VitalsSMC"]),
        .testTarget(name: "VitalsScreenTests", dependencies: ["VitalsScreen"]),
    ],
    swiftLanguageModes: [.v6]
)
