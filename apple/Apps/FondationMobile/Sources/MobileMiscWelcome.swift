import SwiftUI
import FondationKit

// [ios-misc] Welcome, copie de WelcomeRouteScreen.tsx : fond noir, titre 32/39 gras
// centré (letterSpacing -1.25), sous-titre 17/24 #aaa9b2, lien souligné 15 pt "Connect locally
// instead" (indice "Pair with a QR code or address") qui ouvre l'ajout d'environnement.
// L'ouvre au lancement quand aucun environnement n'est appairé et qu'aucun compte n'est connecté
// (App.tsx). [account] Bouton "Sign in to Fondation Connect" (compte Fondation, MobileAccountScreens.swift).

struct MobileWelcomeScreen: View {
    @Bindable var store: FondationStoreViewModel
    let onDone: () -> Void
    @State private var addEnvironment = false
    @State private var pairIntro = false // MobilePairingIntro.swift: explains pairing, opens the scanner
    @State private var signIn = false
    @UIModeSetting private var uiMode // [ui-mode] simple: three steps, the same as on the Mac
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let _ = typeSize // Font.scaled reads the size once: this draws the page again when it changes.
        ScrollView {
            VStack(spacing: 0) {
                // One brand line: the title. The wordmark header above it said the name a second time.
                Text("Welcome to Fondation")
                    .font(.scaled(32, weight: .bold)).tracking(-1.25)
                    .lineSpacing(39 - 38.2)
                    .multilineTextAlignment(.center).foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("fd.onboarding.welcomeTitle")
                Text("Sign in once to connect to all your computers.")
                    .font(.scaled(17)).lineSpacing(24 - 20.3)
                    .foregroundStyle(Color(red: 0xAA / 255, green: 0xA9 / 255, blue: 0xB2 / 255))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 246)
                    .padding(.top, 12)
                if uiMode == .simple { steps.padding(.top, 28) }
                Button { signIn = true } label: {
                    Text("Sign in to Fondation Connect")
                        .font(.scaled(17, weight: .semibold)).foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("fd.onboarding.signIn")
                .padding(.top, 36)
                Button { if uiMode == .simple { pairIntro = true } else { addEnvironment = true } } label: {
                    Text(uiMode == .simple ? "Pair this iPhone" : "Connect locally instead")
                        .font(.scaled(15)).underline(color: Color(red: 0x62 / 255, green: 0x61 / 255, blue: 0x68 / 255))
                        .foregroundStyle(Color(red: 0xAA / 255, green: 0xA9 / 255, blue: 0xB2 / 255))
                        .frame(maxWidth: .infinity, minHeight: 54)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(uiMode == .simple ? "Pair this iPhone" : "Connect locally instead")
                .accessibilityHint("Pair with a QR code or address")
                .accessibilityIdentifier("fd.onboarding.pair")
                .padding(.top, 8)
                // Health reads this iPhone's own data: it works before any Mac is paired.
                Button {
                    onDone()
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        MobileScreens.push(.health)
                    }
                } label: {
                    Label("Open Health", systemImage: "heart.text.square")
                        .font(.scaled(15)).foregroundStyle(Color(red: 0xAA / 255, green: 0xA9 / 255, blue: 0xB2 / 255))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Your health data on this iPhone. No Mac needed.")
                .accessibilityIdentifier("fd.onboarding.health")
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity, minHeight: UIScreen.main.bounds.height - 120)
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("fd.onboarding.welcome")
        .tint(.white)
        .background(Color.black.ignoresSafeArea())
        // A pairing link opened while Welcome is up: its cover hides the root's sheet (MobilePairing.swift).
        .pairingApprovalSheet(store: store, blocked: addEnvironment || pairIntro || signIn)
        .preferredColorScheme(.dark)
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
    /// [ui-mode] PLAN.md 2.5: 1 Sign in, 2 Connect an AI provider, 3 Pair this iPhone.
    fileprivate var steps: some View {
        VStack(alignment: .leading, spacing: 14) {
            step(1, "Sign in", "One account for all your computers.")
            step(2, "Connect an AI provider", "Claude or Codex, on your computer.")
            step(3, "Pair this iPhone", "Scan the code shown on your computer.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .fondationGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func step(_ n: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").font(.scaled(15, weight: .semibold)).monospacedDigit()
                .foregroundStyle(.black).frame(width: 24, height: 24).background(Color.white, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.scaled(16, weight: .semibold)).foregroundStyle(.white)
                Text(detail).font(.scaled(14)).foregroundStyle(.white.opacity(0.6))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(n), \(title). \(detail)")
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
