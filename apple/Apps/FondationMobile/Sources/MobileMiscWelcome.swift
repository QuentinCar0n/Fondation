import SwiftUI
import FondationKit

// [ios-misc] Welcome: what the app does (title, one line, three one-line steps in simple mode), one main
// action (sign in, MobileAccountScreens.swift) and quiet text ones (pair with a code or an address, Health).
// Shown at launch when nothing is paired and no account is signed in.

struct MobileWelcomeScreen: View {
    @Bindable var store: FondationStoreViewModel
    let onDone: () -> Void
    @State private var addEnvironment = false
    @State private var pairIntro = false // MobilePairingIntro.swift: explains pairing, opens the scanner
    @State private var signIn = false
    @UIModeSetting private var uiMode // [ui-mode] simple: three steps and the pairing explanation
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let _ = typeSize // Font.scaled reads the size once: this draws the page again when it changes.
        ScrollView {
            VStack(spacing: 0) {
                // One brand line: the title. The wordmark header above it said the name a second time.
                Text("Welcome to Fondation")
                    .textFont(32, weight: .bold).tracking(-1.25)
                    .multilineTextAlignment(.center).foregroundStyle(MStyle.fg)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("fd.onboarding.welcomeTitle")
                Text("Follow and answer your coding agents.")
                    .textFont(17).foregroundStyle(MStyle.muted)
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
                if uiMode == .simple { steps.padding(.top, 36) }
                Button { signIn = true } label: {
                    Text("Sign in").textFont(17, weight: .semibold)
                        .frame(maxWidth: .infinity, minHeight: 36) // 50 pt with the padding of the style
                }
                .fAccentProminentButton(glass: false)
                .buttonBorderShape(.capsule)
                .accessibilityIdentifier("fd.onboarding.signIn")
                .padding(.top, 40)
                // Text only: Sign in is the one filled button. The Help pages (HelpTopics.swift,
                // docs/help/pairing.md) name this button "Pair with a code": keep them in step.
                Button { if uiMode == .simple { pairIntro = true } else { addEnvironment = true } } label: {
                    Text(uiMode == .simple ? "Pair with a code" : "Connect locally instead")
                        .textFont(16, weight: .medium).foregroundStyle(MStyle.primary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Pair with a QR code or address")
                .accessibilityIdentifier("fd.onboarding.pair")
                .padding(.top, 12)
                // Health reads this iPhone's own data: it works before any computer is paired.
                Button {
                    onDone()
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        MobileScreens.push(.health)
                    }
                } label: {
                    Text("Open Health")
                        .textFont(15).foregroundStyle(MStyle.muted)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Your health data on this iPhone. No computer needed.")
                .accessibilityIdentifier("fd.onboarding.health")
                .padding(.top, 12)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity, minHeight: UIScreen.main.bounds.height - 120)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("fd.onboarding.welcome")
        .tint(MStyle.primary)
        .background(MStyle.screen.ignoresSafeArea())
        // A pairing link opened while Welcome is up: its cover hides the root's sheet (MobilePairing.swift).
        .pairingApprovalSheet(store: store, blocked: addEnvironment || pairIntro || signIn)
        .mobileColorScheme()
        .sheet(isPresented: $addEnvironment) { MobileAddEnvironmentSheet(store: store) }
        .sheet(isPresented: $pairIntro) { MobilePairingIntro(store: store) }
        .sheet(isPresented: $signIn) { NavigationStack { MobileAccountScreen(store: store) } }
        .onChange(of: store.isConnected) { _, connected in
            if connected && !MobileWelcomeGate.forced { onDone() }
        }
        // Signed in (and approved) from the sheet: leave Welcome, the tunnel opens on its own.
        .onChange(of: AccountStore.shared.isApproved) { _, approved in
            if approved && !MobileWelcomeGate.forced { signIn = false; onDone() }
        }
    }
}

extension MobileWelcomeScreen {
    /// [ui-mode] What must be true for the app to show something: the agents run on the computer, and
    /// the Fondation account joins the two. One line each on iPhone Duo (245 pt for the text).
    fileprivate var steps: some View {
        VStack(alignment: .leading, spacing: 16) {
            step(1, "Sign in to Fondation on a computer")
            step(2, "Connect Claude or Codex there")
            step(3, "Sign in here with the same account")
        }
    }

    private func step(_ n: Int, _ title: String) -> some View {
        // The number stays on the first line when a large text size wraps the title.
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)").glyphFont(14, weight: .semibold).monospacedDigit()
                .foregroundStyle(MStyle.fg).frame(width: 28, height: 28).background(MStyle.chip, in: Circle())
            Text(title).textFont(15).foregroundStyle(MStyle.fg)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(n), \(title)")
        .accessibilityIdentifier("fd.onboarding.welcomeStep.\(n)")
    }
}

/// App.tsx : Welcome au premier lancement s'il n'y a aucun environnement enregistré.
/// FONDATION_WELCOME=1 (argument de lancement ou variable) l'affiche pour les captures.
@MainActor
enum MobileWelcomeGate {
    static var forced: Bool { MobileListsDebug.flag("FONDATION_WELCOME") }
    static func shouldShow(store: FondationStoreViewModel) -> Bool {
        // `-FONDATION_SCREEN pair` is the pairing step itself (MobilePairingHost): no welcome over it.
        if UserDefaults.standard.string(forKey: "FONDATION_SCREEN") == "pair" { return false }
        return forced || (MobileEnvironmentStore.shared.saved.isEmpty && !store.isConnected && !AccountStore.shared.isSignedIn)
    }

    /// Nothing to connect to: no paired Mac and no account. Welcome then shows without waiting.
    static var unpairedAtLaunch: Bool {
        MobileEnvironmentStore.shared.saved.isEmpty && !AccountStore.shared.isSignedIn
    }
}
