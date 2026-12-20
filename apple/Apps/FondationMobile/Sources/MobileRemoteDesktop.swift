import FondationKit
import SwiftUI
import FondationJumpspace

// Bureau à distance du Mac, côté iPhone et iPad. Deux entrées, aucune dans un projet ni dans un fil :
// - un bouton « écran » dans la barre du haut de la liste des fils, visible quand le démon répond
//   `enabled` à `/api/desktop/status` : un toucher ouvre directement le plein écran ;
// - une ligne « Connect to <Mac> » en tête de l'écran Computers, avec l'état (aide, permissions).
// Les deux lisent le même état (`MobileRemoteDesktop.shared`), relu par la barre du haut.

@MainActor @Observable
final class MobileRemoteDesktop {
    static let shared = MobileRemoteDesktop()

    private(set) var status: DesktopStatus?
    /// Démon dont vient `status` : un autre environnement ne doit pas montrer le Mac du précédent.
    private var statusURL: URL?
    var open = false

    /// nil while Jumpspace is turned off in Settings > Extensions: every entry hides.
    func status(for store: FondationStoreViewModel) -> DesktopStatus? {
        guard Jumpspace.isEnabled() else { return nil }
        return statusURL == store.baseURL ? status : nil
    }

    func reload(_ store: FondationStoreViewModel) async {
        #if DEBUG
        // E2E: the permissions card of a Mac without them (DesktopPermissionsCard), opened at once.
        if UserDefaults.standard.string(forKey: "FONDATION_TEST_DESKTOP_PERMISSIONS") != nil, !autoOpened {
            autoOpened = true
            open = true
        }
        #endif
        // Turned off: no read (the 30 s loop and the foreground reload skip it).
        guard Jumpspace.isEnabled() else { status = nil; statusURL = nil; return }
        let url = store.baseURL
        let s = await store.desktopStatus()
        guard url == store.baseURL else { return }
        status = s
        statusURL = url
        // Test de bout en bout : FONDATION_OPEN_DESKTOP=1 ouvre le plein écran dès que le Mac répond.
        if s?.enabled == true, !autoOpened,
           ProcessInfo.processInfo.environment["FONDATION_OPEN_DESKTOP"] == "1" {
            autoOpened = true
            open = true
        }
    }

    private var autoOpened = false

    /// Nom affiché : le nom du Mac quand le démon le donne.
    static func name(_ s: DesktopStatus) -> String {
        s.macName.isEmpty ? "Mac" : s.macName
    }

    static func detail(_ s: DesktopStatus) -> String {
        if s.helper != "connected" && s.helper != "not_running" { return "Helper unavailable on the Mac" }
        if let p = s.permissions, !p.allGranted {
            return "Turn on " + p.missing.map(\.title).joined(separator: " and ") + " on the Mac"
        }
        let display = s.displays.first { $0.main } ?? s.displays.first
        var parts = ["Remote desktop"]
        if let display { parts.append(display.name) }
        if !s.sessions.isEmpty { parts.append(s.sessions.count == 1 ? "1 session" : "\(s.sessions.count) sessions") }
        return parts.joined(separator: " · ")
    }
}

/// Bouton de la barre du haut : présent seulement quand le bureau à distance est activé sur l'hôte.
/// Il porte la relecture de l'état (toutes les 30 s, et au retour au premier plan).
struct MobileRemoteDesktopButton: View {
    @Bindable var store: FondationStoreViewModel
    @State private var model = MobileRemoteDesktop.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // Jamais vide : un `.task` sur une vue vide ne part pas, et l'état ne serait jamais lu.
        Group {
            if let s = model.status(for: store), s.enabled {
                Button { model.open = true } label: {
                    Image(systemName: "display").foregroundStyle(MStyle.fg)
                }
                .accessibilityLabel("Connect to \(MobileRemoteDesktop.name(s))")
                .accessibilityHint("Shows and controls the Mac's screen")
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: store.baseURL) {
            while !Task.isCancelled {
                await model.reload(store)
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.reload(store) } }
        }
        .fullScreenCover(isPresented: $model.open, onDismiss: { Task { await model.reload(store) } }) {
            RemoteDesktopView(store: store) { model.open = false }
        }
    }
}

/// Ligne « Connect to <Mac> » de l'écran Computers. Vide quand le bureau à distance est coupé.
struct MobileRemoteDesktopEntry: View {
    @Bindable var store: FondationStoreViewModel
    @State private var model = MobileRemoteDesktop.shared
    /// L'écran Computers est une feuille : le plein écran part d'ici, pas du bouton de la liste dessous.
    @State private var open = false

    var body: some View {
        VStack(spacing: 0) {
            if let s = model.status(for: store), s.enabled {
                Button { open = true } label: { row(s) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows and controls the Mac's screen")
                    .accessibilityIdentifier("fd.jumpspace.computers")
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .task(id: store.baseURL) { await model.reload(store) }
        .fullScreenCover(isPresented: $open, onDismiss: { Task { await model.reload(store) } }) {
            RemoteDesktopView(store: store) { open = false }.accessibilityIdentifier("fd.jumpspace.view")
        }
    }

    private func row(_ s: DesktopStatus) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "display")
                .font(.scaled(16)).foregroundStyle(MStyle.fg)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Connect to \(MobileRemoteDesktop.name(s))").font(.scaled(15, weight: .medium)).foregroundStyle(MStyle.fg)
                Text(MobileRemoteDesktop.detail(s)).font(.scaled(12)).foregroundStyle(MStyle.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.scaled(13, weight: .semibold)).foregroundStyle(MStyle.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(MStyle.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(Rectangle())
    }
}
