#if os(macOS)
import Foundation
import Testing
@testable import FondationKit

/// The files of the Mac app outside its own folders: `AppFile`.
struct AppFileTests {
    /// Where the installed app has them, from the Library folder. An update must find them at the same place.
    static let installed: [AppFile: String] = [
        .daemon: "Application Support/Fondation",
        .shortcuts: "Application Support/FondationUltra/keybindings.json",
        .browserCaptures: "Application Support/FondationUltra/BrowserArtifacts",
        .account: "Application Support/FondationAccount",
        .artifacts: "Caches/FondationArtifacts",
        .automationReports: "Caches/FondationAutomationReports",
        .forgeLists: "Caches/fondation-forge-lists",
        .markdownMedia: "Caches/fondation-markdown-media",
        .projectIcons: "Caches/fondation-project-icons",
        .relayLog: "Caches/relay-tunnel.log",
        .snapshots: "Caches/Fondation/SnapShots",
        .usageLimits: "Caches/usage-limits",
        .worktrees: "Caches/FondationUltra/worktree-cache",
    ]

    @Test(arguments: AppFile.allCases) func eachBuildOfTheMacAppKeepsItsOwnFiles(_ file: AppFile) {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].path
        let plain = file.url(bundleId: "com.ultra.fondation.mac").path
        #expect(plain == "\(library)/\(Self.installed[file] ?? "not in the list")")
        let bench = file.url(bundleId: "com.ultra.fondation.mac.e2e").path
        #expect(bench.contains("/com.ultra.fondation.mac.e2e/"))
        #expect(!bench.hasPrefix(plain + "/"))
        #expect(Set([plain, bench, file.url(bundleId: nil).path]).count == 3)
        // The tests are not the installed app: what they write by default is not in its files.
        #expect(file.url().path != plain)
    }

    @Test func aFileOfOneDaemonHasItsNameAtTheEnd() {
        #expect(AppFile.usageLimits.url("-http___127_0_0_1_7480.json", bundleId: MacAppBuild.installed).lastPathComponent == "usage-limits-http___127_0_0_1_7480.json")
    }

    /// These files make a path in one of the two folders themselves, with the bundle id in it.
    static let own: Set<String> = [
        "AppFile.swift", "DictationDraftTakes.swift", "DictationJournal.swift", "BrowserWebViews.swift", "AccountAvatar.swift",
        "ThreadPageCache.swift", "MediaFileCache.swift", "ActivityListCache.swift", "DeviceStore.swift", "CrashDiagnostics.swift",
        "FondationAPI.swift",
    ]

    @Test func noOtherSourceMakesSuchAPath() throws {
        var apple = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { apple.deleteLastPathComponent() }
        var found: Set<String> = []
        for folder in ["Apps/FondationMac/Sources", "Packages/FondationKit/Sources"] {
            let files = try #require(FileManager.default.enumerator(at: apple.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                if text.contains("cachesDirectory") || text.contains("applicationSupportDirectory") {
                    found.insert(file.lastPathComponent)
                }
            }
        }
        #expect(found.subtracting(Self.own).sorted() == [])
        #expect(Self.own.subtracting(found).sorted() == [])
    }
}
#endif
