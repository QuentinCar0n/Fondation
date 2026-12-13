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
            ?? baseURL.host() ?? "Environment"
    }

    /// Relance immédiate de la connexion (T3 : "Retry now").
    func retryConnectionNow() {
        reconnect(to: baseURL)
    }
}

/// [ios-screens] T3 `WorkspaceConnectionTitle.tsx` : tant que l'espace de travail n'est pas connecté,
/// le titre de l'accueil laisse la marque pour un statut (indicateur ou wifi.slash + libellé).
/// Le statut est un bouton "Opens environment settings" qui ouvre l'écran Environments.
struct MobileWorkspaceConnectionTitle<Brand: View>: View {
    @Bindable var store: FondationStoreViewModel
    let onPress: () -> Void
    @ViewBuilder let brand: () -> Brand

    var body: some View {
        let phase = MobileConnectionPhase.of(store)
        if phase == .connected {
            brand()
        } else {
            Button(action: onPress) {
                HStack(spacing: 8) {
                    if phase == .unavailable {
                        Image(systemName: "wifi.slash").font(.system(size: 15)).foregroundStyle(T3M.muted)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(label(phase)).font(.system(size: 16, weight: .bold)).foregroundStyle(T3M.muted).lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label(phase))
            .accessibilityHint("Opens environment settings")
            .accessibilityAddTraits(.isButton)
            .transition(.opacity)
        }
    }

    private func label(_ phase: MobileConnectionPhase) -> String {
        switch phase {
        case .connected: return ""
        case .connecting: return "Loading threads..."
        case .reconnecting: return "Reconnecting to \(store.environmentLabel)"
        case .unavailable: return store.lastError ?? "Not connected"
        }
    }
}
