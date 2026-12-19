// swift-tools-version: 6.0
// Assistant de transcription du démon (fondationd lance `fondation-speech serve`) :
// Apple SpeechAnalyzer sur le Mac et Whisper (whisper.cpp, Metal) avec les modèles ggml du démon.
import PackageDescription
import Foundation

let infoPlist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Support/Info.plist").path

let package = Package(
    name: "FondationSpeechHelper",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "fondation-speech", targets: ["fondation-speech"])],
    dependencies: [.package(path: "../../Packages/FondationKit")],
    targets: [
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-b5907-xcframework.zip",
            checksum: "2482ad38f3c8f25a0521d284c9ad3e5838aaa812f57c936f32624b9b7b1bc36c"
        ),
        .executableTarget(
            name: "fondation-speech",
            dependencies: [.product(name: "FondationSpeech", package: "FondationKit"), "whisper"],
            linkerSettings: [
                // Info.plist intégré : la reconnaissance vocale exige ses textes d'usage.
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                              "-Xlinker", infoPlist,
                              "-Xlinker", "-rpath", "-Xlinker", "@executable_path",
                              "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
        )
    ]
)
