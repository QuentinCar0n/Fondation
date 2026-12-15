import SwiftUI
import FondationKit

// [ios-misc] Welcome, copie de WelcomeRouteScreen.tsx (T3 iOS) : fond noir, titre 32/39 gras
// centré (letterSpacing -1.25), sous-titre 17/24 #aaa9b2, lien souligné 15 pt "Connect locally
// instead" (indice "Pair with a QR code or address") qui ouvre l'ajout d'environnement.
// T3 l'ouvre au lancement quand aucun environnement n'est appairé et qu'aucun compte n'est connecté
// (App.tsx). [account] Bouton "Sign in to Fondation Connect" (compte Fondation, MobileAccountScreens.swift).

struct MobileWelcomeScreen: View {
    @Bindable var store: FondationStoreViewModel
    let onDone: () -> Void
    @State private var addEnvironment = false
    @State private var signIn = false

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Text("Welcome to Fondation")
                    .font(.system(size: 32, weight: .bold)).tracking(-1.25)
                    .lineSpacing(39 - 38.2)
                    .multilineTextAlignment(.center).foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                Text("Sign in once to connect to all your computers.")
                    .font(.system(size: 17)).lineSpacing(24 - 20.3)
                    .foregroundStyle(Color(red: 0xAA / 255, green: 0xA9 / 255, blue: 0xB2 / 255))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 246)
                    .padding(.top, 12)
                Button { signIn = true } label: {
                    Text("Sign in to Fondation Connect")
                        .font(.system(size: 17, weight: .semibold)).foregroundStyle(.black)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 36)
                Button { addEnvironment = true } label: {
                    Text("Connect locally instead")
                        .font(.system(size: 15)).underline(color: Color(red: 0x62 / 255, green: 0x61 / 255, blue: 0x68 / 255))
                        .foregroundStyle(Color(red: 0xAA / 255, green: 0xA9 / 255, blue: 0xB2 / 255))
                        .frame(maxWidth: .infinity, minHeight: 54)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Connect locally instead")
                .accessibilityHint("Pair with a QR code or address")
                .padding(.top, 8)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity, minHeight: UIScreen.main.bounds.height - 120)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $addEnvironment) { MobileAddEnvironmentSheet(store: store) }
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

/// T3 App.tsx : Welcome au premier lancement s'il n'y a aucun environnement enregistré.
/// FONDATION_WELCOME=1 (argument de lancement ou variable) l'affiche pour les captures.
@MainActor
enum MobileWelcomeGate {
    static var forced: Bool { MobileListsDebug.flag("FONDATION_WELCOME") }
    static func shouldShow(store: FondationStoreViewModel) -> Bool {
        forced || (MobileEnvironmentStore.shared.saved.isEmpty && !store.isConnected && !AccountStore.shared.isSignedIn)
    }
}
