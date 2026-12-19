import FondationKit
import SwiftUI

// Release notes on iPhone and iPad (sheet in MobileWhatsNewSheet.swift, notes and rules in
// FondationKit WhatsNew/). Shown by itself once per edition, after an update, the first time the
// app is connected to a Mac; never on a fresh install. Settings > About reopens it any time.
// `-FONDATION_WHATS_NEW 1` shows it at every launch (proofs); `-FONDATION_WHATS_NEW 0` never shows it
// by itself (the E2E user bench, whose `.e2e` build also never shows it unless forced).

enum MobileWhatsNew {
    /// Decided once, at the first read (the root view's first appearance, at launch).
    static let store = WhatsNewStore(hasPriorUsage: hasPriorUsage)

    /// The app was used before the notes existed: a saved Mac, or a Fondation Connect machine.
    private static var hasPriorUsage: Bool {
        let d = UserDefaults.standard
        return d.string(forKey: "fondation.mobile.activeEnvironment") != nil
            || d.dictionary(forKey: "fondation.mobile.connectHosts")?.isEmpty == false
    }

    /// Deep links of release-note items.
    static func open(_ link: String) {
        switch link {
        case "bots": MobileScreens.push(.bots())
        default: break
        }
    }
}

private struct MobileWhatsNewHost: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var edition: ReleaseEdition?
    @State private var checked = false
    @State private var pendingLink: String?

    func body(content: Content) -> some View {
        content
            .sheet(item: $edition, onDismiss: dismissed) { e in
                MobileWhatsNewSheet(edition: e, onLink: { pendingLink = $0 }) { edition = nil }
            }
            // Only once a Mac is connected: never over the sign-in or onboarding screens.
            .onChange(of: store.isConnected, initial: true) { _, connected in
                guard connected, !checked else { return }
                checked = true
                guard let pending = MobileWhatsNew.store.pending else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    edition = pending
                }
            }
    }

    private func dismissed() {
        if let e = MobileWhatsNew.store.pending { MobileWhatsNew.store.markSeen(e) }
        if let link = pendingLink {
            pendingLink = nil
            MobileWhatsNew.open(link)
        }
    }
}

/// Settings > About: "What's New in <version>", reopens the sheet of the running version.
struct MobileWhatsNewAboutRow: View {
    @State private var edition: ReleaseEdition?
    @State private var pendingLink: String?

    var body: some View {
        if let current = MobileWhatsNew.store.current {
            // MSActionRow's look, with the E2E id on the button itself.
            Button { edition = current } label: {
                MSRowLayout(icon: "sparkles", label: "What's New in \(current.version)") { MSChevron() }
                    .contentShape(Rectangle())
            }
            .buttonStyle(MSPressStyle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("What's New in \(current.version)")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("fd.whatsnew.reopen")
                .sheet(item: $edition, onDismiss: {
                    MobileWhatsNew.store.markSeen(current)
                    if let link = pendingLink { pendingLink = nil; MobileWhatsNew.open(link) }
                }) { e in
                    MobileWhatsNewSheet(edition: e, onLink: { pendingLink = $0 }) { edition = nil }
                }
        }
    }
}

extension View {
    /// Release notes sheet, once per edition (FondationKit `WhatsNewStore`).
    func mobileWhatsNew(store: FondationStoreViewModel) -> some View {
        modifier(MobileWhatsNewHost(store: store))
    }
}
