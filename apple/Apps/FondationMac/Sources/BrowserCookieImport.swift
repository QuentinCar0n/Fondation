import AppKit
import FondationKit
import SwiftUI

// Wave 4A, Browser > Browser profiles > Import from :
// destination « Into » (nouveau profil ou profil existant, limite de profils), navigateur à quitter,
// Full Disk Access pour Safari, puis « Imported <n> cookies ».

struct BrowserCookieImportSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let source: BrowserCookieReader.Source
    let onClose: () -> Void

    enum Destination: Hashable { case new, existing(UUID) }
    enum Phase: Equatable { case choose, quit, fullDiskAccess, importing, done(String), failed(String) }

    @State private var destination: Destination = .new
    @State private var phase: Phase = .choose
    @State private var settingsError = false

    private var envName: String { store.shell?.environment.name ?? "This Mac" }
    private var browser: BrowserProfiles { .shared }
    private var atLimit: Bool { browser.profiles.count >= BrowserProfiles.maxProfiles }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import cookies from \(source.name)").settingsFont(15, .semibold).foregroundStyle(SettingsColors.strong(scheme))
            switch phase {
            case .choose: chooseView
            case .quit: quitView
            case .fullDiskAccess: fullDiskAccessView
            case .importing:
                HStack(spacing: 8) { ProgressView().controlSize(.small); SMuted("Importing cookies…") }
            case .done(let message):
                SMuted(message)
                HStack { Spacer(); SButton("Done", prominent: true) { onClose() } }
            case .failed(let message):
                Text(message).settingsFont(12).foregroundStyle(FStyle.removed).fixedSize(horizontal: false, vertical: true)
                HStack { Spacer(); SButton("Close") { onClose() }; SButton("Try again", prominent: true) { phase = .choose } }
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { if atLimit, let first = browser.profiles.first { destination = .existing(first.id) } }
    }

    // ── Destination ──

    private var chooseView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Into").settingsFont(11, .medium).textCase(.uppercase).tracking(0.6).foregroundStyle(SettingsColors.muted(scheme))
            if atLimit {
                VStack(alignment: .leading, spacing: 2) {
                    Text("You’ve reached the profile limit").settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                    SMuted("You've reached the profile limit. Choose an existing profile to import into.")
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading).sField()
            } else {
                option(title: "New profile", subtitle: "Created for these cookies", selected: destination == .new) { destination = .new }
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(browser.profiles) { p in
                        option(title: p.name, subtitle: "Existing profile", selected: destination == .existing(p.id)) { destination = .existing(p.id) }
                    }
                }
            }
            .frame(maxHeight: 180)
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton("Import", prominent: true) { start() }
                    .disabled(atLimit && destination == .new)
            }
        }
    }

    private func option(title: String, subtitle: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? SettingsColors.switchOn : SettingsColors.muted(scheme))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).settingsFont(13).foregroundStyle(SettingsColors.strong(scheme))
                    Text(subtitle).settingsFont(11).foregroundStyle(SettingsColors.muted(scheme))
                }
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    // ── Navigateur ouvert ──

    private var quitView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quit \(source.name) to import").settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
            SMuted("\(source.name) keeps its cookie file locked while it runs. Quit it, then continue.")
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton("Continue", prominent: true) { start() }
            }
        }
    }

    // ── Full Disk Access (Safari) ──

    private var fullDiskAccessView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "lock.shield").glyphFont(22).foregroundStyle(SettingsColors.muted(scheme))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Full Disk Access").settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                    SMuted("Read \(source.name)'s cookies for this import.")
                }
            }
            SMuted("To import cookies from \(source.name), Fondation needs Full Disk Access. Turn it on in System Settings, then come back to finish the import. You can revoke it again once the import is done.")
            if settingsError {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Could not open System Settings").settingsFont(12, .medium).foregroundStyle(FStyle.removed)
                    Text("Could not open System Settings. Try Allow again.").settingsFont(12).foregroundStyle(FStyle.removed)
                }
            }
            HStack {
                Spacer()
                SButton("Cancel") { onClose() }
                SButton("Check again") { start() }
                SButton("Allow", prominent: true) { openFullDiskAccess() }
            }
        }
    }

    private func openFullDiskAccess() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        settingsError = !NSWorkspace.shared.open(url)
        if settingsError {
            _ = ToastCenter.shared.show(.error, "Could not open System Settings", description: "Could not open System Settings. Try Allow again.")
        }
    }

    // ── Import ──

    private func start() {
        if BrowserCookieReader.isRunning(source) { phase = .quit; return }
        phase = .importing
        let src = source
        let into = destination
        Task {
            let result: Result<[ImportedCookie], CookieReadError> = await Task.detached(priority: .userInitiated) {
                do { return .success(try BrowserCookieReader.read(src)) } catch let e as CookieReadError { return .failure(e) } catch { return .failure(.failed(error.localizedDescription)) }
            }.value
            switch result {
            case .failure(.permission):
                phase = .fullDiskAccess
            case .failure(.notFound):
                phase = .done("No cookies found")
            case .failure(.failed(let message)):
                phase = .failed("No cookies were imported for \(envName). \(message)")
            case .success(let cookies):
                guard !cookies.isEmpty else { phase = .done("No cookies found"); return }
                do {
                    let target: BrowserProfile
                    switch into {
                    case .new:
                        target = try browser.add(BrowserProfileName.free("\(src.name) cookies", others: browser.profiles.map(\.name)))
                    case .existing(let id):
                        guard let p = browser.profiles.first(where: { $0.id == id }) else { phase = .choose; return }
                        target = p
                    }
                    let count = await browser.importCookies(cookies, into: target.id)
                    let formatted = NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
                    phase = .done("Imported \(formatted) cookies")
                    _ = ToastCenter.shared.show(.success, "Imported \(formatted) cookies", description: target.name)
                } catch {
                    phase = .failed("No cookies were imported for \(envName). \(error.localizedDescription)")
                }
            }
        }
    }
}
