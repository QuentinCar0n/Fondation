import Foundation
import SwiftUI
import Combine
import Sparkle

/// Version shown in About and diagnostics: `CFBundleShortVersionString (commit)`.
/// The commit is stamped into Info.plist (`FondationGitCommit`) by the build phase in project.yml.
enum AppVersion {
    static var short: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }
    static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?" }
    static var commit: String? {
        (Bundle.main.object(forInfoDictionaryKey: "FondationGitCommit") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
    static var display: String { commit.map { "\(short) (\($0))" } ?? short }
}

/// Sparkle 2 updater of the macOS app. The appcast is an asset of the latest GitHub Release
/// (`SUFeedURL` in InfoExtra.plist), signed with the Ed25519 release key (`SUPublicEDKey`, stamped
/// at build time from packaging/update-public-key.txt). Sparkle also replaces the embedded
/// `Contents/Helpers/fondationd`, so the daemon never updates itself inside the app.
///
/// The updater stays off when the build has no public key or no feed (local builds), and in Debug
/// unless `FONDATION_ENABLE_UPDATER=1`.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var cancellables: Set<AnyCancellable> = []

    /// Sparkle runs in this build.
    let isAvailable: Bool
    /// Why updates are unavailable, for Settings.
    let unavailableReason: String?
    private(set) var canCheckForUpdates = false
    private(set) var lastCheck: Date?

    var automaticallyChecks: Bool = true {
        didSet { controller?.updater.automaticallyChecksForUpdates = automaticallyChecks }
    }

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let key = (info["SUPublicEDKey"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let feed = (info["SUFeedURL"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        var reason: String?
        #if DEBUG
        if ProcessInfo.processInfo.environment["FONDATION_ENABLE_UPDATER"] != "1" { reason = "Updates are off in development builds." }
        #endif
        if reason == nil && key.isEmpty { reason = "This build has no update signing key." }
        if reason == nil && feed.isEmpty { reason = "This build has no update feed." }
        unavailableReason = reason
        isAvailable = reason == nil
        guard isAvailable else { controller = nil; return }
        let c = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        controller = c
        // Daily background check (SUScheduledCheckInterval = 86400 in InfoExtra.plist).
        automaticallyChecks = c.updater.automaticallyChecksForUpdates
        lastCheck = c.updater.lastUpdateCheckDate
        c.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.canCheckForUpdates = value }
            .store(in: &cancellables)
        c.updater.publisher(for: \.lastUpdateCheckDate)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in self?.lastCheck = value }
            .store(in: &cancellables)
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}

/// Menu item "Check for Updates…" (application menu, after About).
struct CheckForUpdatesCommand: Commands {
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            CheckForUpdatesButton()
        }
    }
}

private struct CheckForUpdatesButton: View {
    @State private var updater = AppUpdater.shared
    var body: some View {
        Button("Check for Updates…") { updater.checkForUpdates() }
            .disabled(!updater.isAvailable || !updater.canCheckForUpdates)
    }
}

/// Rows of Settings > About: automatic daily check and a manual check.
struct AppUpdateSettingsRows: View {
    @State private var updater = AppUpdater.shared

    private var detail: String {
        if let reason = updater.unavailableReason { return reason }
        guard let last = updater.lastCheck else { return "" }
        return "Last checked \(last.formatted(date: .abbreviated, time: .shortened))."
    }

    var body: some View {
        SRow("Automatic updates", detail, info: updater.isAvailable ? "Fondation checks GitHub Releases once a day." : "") {
            SSwitch(isOn: Binding(get: { updater.automaticallyChecks }, set: { updater.automaticallyChecks = $0 }),
                    label: "Check for updates automatically")
                .disabled(!updater.isAvailable)
        }
        SRow("Updates") {
            SButton("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.isAvailable || !updater.canCheckForUpdates)
        }
    }
}
