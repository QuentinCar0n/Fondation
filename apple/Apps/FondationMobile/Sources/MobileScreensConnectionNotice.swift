import FondationKit
import SwiftUI

// [ios-screens] `features/connection/EnvironmentConnectionNotice.tsx` : écran plein quand
// l'environnement du fil n'est pas prêt (terminal, revue, aperçu de fichier). La page reste ; son
// centre montre le même état que le reste de l'app (MobileConnectionPresence.swift) : rien sous 3 s,
// la capsule « Reconnecting to <Mac> » ensuite, la carte « <Mac> is offline » après 20 s.

enum MobileConnectionPhase: Equatable {
    case connected, connecting, reconnecting, unavailable

    /// Phase déduite du store : un cache périmé ne compte jamais comme "connected".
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

    let store: FondationStoreViewModel
    let resource: Resource
    let onRetry: () -> Void

    var body: some View {
        // The page stays; its middle shows the app's one connection status (MobileConnectionPresence.swift).
        MobileConnectionPresenceView(store: store, context: .screen,
                                     waitingLine: "The \(resource.rawValue) loads as soon as \(store.presenceMachineName) is back.",
                                     onRetry: onRetry)
            .frame(maxWidth: 360)
            .padding(.horizontal, 24)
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

    /// Relance immédiate de la connexion.
    func retryConnectionNow() {
        // Over Fondation Connect, Retry also repairs the tunnel: its loopback listener is bound
        // again and a new link opens (the session resumes). Restarting only the sync loop left
        // a dead listener in place, so Retry never helped.
        if baseURL.host() == "127.0.0.1", let port = baseURL.port {
            AccountStore.shared.repairTunnel(port: port, reconnect: true)
        }
        reconnect(to: baseURL)
    }
}

/// [ios-screens] `WorkspaceConnectionTitle.tsx`, version discrète : le titre de l'app reste
/// toujours affiché ; à partir du niveau « reconnecting » du modèle de connexion
/// (MobileConnectionPresence), une petite pastille d'état apparaît à côté (point ambre +
/// "Reconnecting", ou point rouge + "Offline"). Elle ouvre l'écran Computers.
struct MobileWorkspaceConnectionTitle<Brand: View>: View {
    @Bindable var store: FondationStoreViewModel
    let onPress: () -> Void
    @ViewBuilder let brand: () -> Brand
    private var presence = MobileConnectionPresence.shared

    init(store: FondationStoreViewModel, onPress: @escaping () -> Void, @ViewBuilder brand: @escaping () -> Brand) {
        self.store = store
        self.onPress = onPress
        self.brand = brand
    }

    var body: some View {
        HStack(spacing: 8) {
            brand()
            if presence.level != .calm {
                Button(action: onPress) { MobileConnectionPill(level: presence.level) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(presence.title(machine: store.presenceMachineName) ?? "")
                    .accessibilityHint("Opens Computers")
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .animation(MobileMotion.spring, value: presence.level)
        .task { presence.attach(store) }
        // A leading toolbar item is proposed the width of what it showed before: without this the
        // title and its pill get truncated ("Re...").
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Compact status beside a title (12 pt): a colored dot and one word ("Reconnecting" or "Offline").
struct MobileConnectionPill: View {
    let level: ConnectionPresence.Level
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(level: ConnectionPresence.Level) { self.level = level }

    /// Previews and renders that still speak in store phases.
    init(phase: MobileConnectionPhase) {
        self.level = phase == .unavailable ? .offline : (phase == .connected ? .calm : .reconnecting)
    }

    var body: some View {
        let offline = level == .offline
        HStack(spacing: 4) {
            // Same status mark as the capsule above the composer (StatusCapsule).
            StatusMark(tone: offline ? .failure : .progress, animated: !reduceMotion)
            Text(ConnectionPresence.shortWord(level) ?? "")
                .font(.scaled(12, weight: .medium))
                .foregroundStyle(MStyle.muted)
                .lineLimit(1)
        }
        // No capsule (minimal list, 2026-12-19): a dot and one muted word beside the title, with
        // a 44 pt tap target that opens Computers.
        .padding(.horizontal, 4)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
