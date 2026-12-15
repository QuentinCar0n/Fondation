import FondationKit
import SwiftUI

// [ios-screens] T3 `features/connection/EnvironmentConnectionNotice.tsx` : écran plein quand
// l'environnement du fil n'est pas prêt (terminal, revue, aperçu de fichier).
// Titres : "Connecting to <env>...", "Reconnecting to <env>...", "<env> is unavailable".
// Détail : "The app will keep retrying automatically. <erreur>" ou "The <resource> will load as soon as
// the environment is ready." Bouton "Retry now" (sauf hors ligne).

enum MobileConnectionPhase: Equatable {
    case connected, connecting, reconnecting, unavailable

    /// Phase T3 déduite du store : un cache périmé ne compte jamais comme "connected".
    @MainActor static func of(_ store: FondationStoreViewModel) -> MobileConnectionPhase {
        if store.isConnected && !store.shellIsStale { return .connected }
        if !store.hasAttemptedConnection { return store.shell == nil ? .connecting : .reconnecting }
        // Fondation Connect: the loopback address only answers once the relay tunnel is up.
        // While it opens (cold launch, back from background) a refused call is not a failure.
        if store.baseURL.host() == "127.0.0.1", let port = store.baseURL.port,
           let tunnel = AccountStore.shared.relayPhase(port: port), tunnel == .connecting || tunnel == .idle {
            return store.shell == nil ? .connecting : .reconnecting
        }
        return store.shell == nil ? .unavailable : .reconnecting
    }
}

struct MobileScreensConnectionNotice: View {
    enum Resource: String { case preview, review, terminal }

    let environment: String
    let phase: MobileConnectionPhase
    let error: String?
    let resource: Resource
    let onRetry: () -> Void

    private var title: String {
        switch phase {
        case .connecting: return "Connecting to \(environment)..."
        case .reconnecting: return "Reconnecting to \(environment)..."
        case .unavailable: return "\(environment) is unavailable"
        case .connected: return ""
        }
    }

    private var detail: String {
        if let error, !error.isEmpty {
            return phase == .reconnecting ? "The app will keep retrying automatically. \(error)" : error
        }
        switch phase {
        case .connecting, .reconnecting: return "The \(resource.rawValue) will load as soon as the environment is ready."
        default: return "Reconnect the environment to load the \(resource.rawValue)."
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            if phase == .connecting || phase == .reconnecting {
                ProgressView().tint(T3M.muted)
            } else {
                Image(systemName: "bolt.horizontal.circle").font(.system(size: 24)).foregroundStyle(T3M.muted)
            }
            Text(title).font(.system(size: 18, weight: .bold)).foregroundStyle(T3M.fg)
                .multilineTextAlignment(.center)
            Text(detail).font(.system(size: 14)).foregroundStyle(T3M.muted)
                .multilineTextAlignment(.center)
            Button("Retry now", action: onRetry)
                .buttonStyle(.bordered)
                .padding(.top, 4)
        }
        .frame(maxWidth: 320)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension FondationStoreViewModel {
    /// Nom de l'environnement actif (même si son état est périmé).
    var environmentLabel: String {
        shell?.environment.name ?? MobileEnvironmentStore.shared.saved.first { $0.url == baseURL.absoluteString }?.label
            ?? relayMachineName ?? baseURL.host() ?? "Environment"
    }

    /// Name of the account machine behind a Fondation Connect loopback address (never "127.0.0.1").
    private var relayMachineName: String? {
        guard baseURL.host() == "127.0.0.1", let port = baseURL.port else { return nil }
        return AccountStore.shared.relayHost(port: port)?.name
    }

    /// Relance immédiate de la connexion (T3 : "Retry now").
    func retryConnectionNow() {
        reconnect(to: baseURL)
    }
}

/// Délai de grâce des signaux de reconnexion : une coupure courte (retour au premier plan, relais
/// qui se rouvre) reste invisible. Le contenu n'apparaît qu'après `delay` secondes hors connexion et
/// disparaît dès que la connexion revient (la vue est retirée, son état repart de zéro).
struct MobileAfterDisconnectDelay<Content: View>: View {
    var delay: Double = 3
    @ViewBuilder let content: () -> Content
    @State private var shown = false

    var body: some View {
        // A real container: modifiers on an empty Group apply to no view, so `.task` never ran
        // and the delayed content never appeared.
        ZStack { if shown { content().transition(.opacity) } }
            .task {
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled { withAnimation(.easeOut(duration: 0.2)) { shown = true } }
            }
    }
}

/// [ios-screens] T3 `WorkspaceConnectionTitle.tsx`, version discrète : le titre de l'app reste
/// toujours affiché ; hors connexion depuis plus de 3 s, une petite pastille d'état apparaît à côté
/// (point ambre + "Reconnecting", ou point rouge + "Offline"). Elle ouvre l'écran Environments.
struct MobileWorkspaceConnectionTitle<Brand: View>: View {
    @Bindable var store: FondationStoreViewModel
    let onPress: () -> Void
    @ViewBuilder let brand: () -> Brand

    var body: some View {
        let phase = MobileConnectionPhase.of(store)
        HStack(spacing: 8) {
            brand()
            if phase != .connected {
                MobileAfterDisconnectDelay {
                    Button(action: onPress) { MobileConnectionPill(phase: phase) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(label(phase))
                        .accessibilityHint("Opens environment settings")
                }
            }
        }
        // A leading toolbar item is proposed the width of what it showed before: without this the
        // title and its pill get truncated ("Re...").
        .fixedSize(horizontal: true, vertical: false)
    }

    private func label(_ phase: MobileConnectionPhase) -> String {
        switch phase {
        case .connected: return ""
        case .connecting: return "Connecting to \(store.environmentLabel)"
        case .reconnecting: return "Reconnecting to \(store.environmentLabel)"
        case .unavailable: return store.lastError ?? "Not connected"
        }
    }
}

/// Pastille d'état compacte (12 pt) : point coloré + un mot.
struct MobileConnectionPill: View {
    let phase: MobileConnectionPhase
    @State private var pulse = false

    var body: some View {
        let offline = phase == .unavailable
        let color = offline ? T3M.danger : Color(red: 0.96, green: 0.62, blue: 0.04)
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
                .opacity(offline ? 1 : (pulse ? 0.35 : 1))
                .animation(offline ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            Text(offline ? "Offline" : "Reconnecting")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(T3M.muted)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Capsule().fill(T3M.muted.opacity(0.12)))
        .onAppear { pulse = true }
    }
}
