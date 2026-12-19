import SwiftUI

/// Délai de grâce des signaux de reconnexion : une coupure courte reste invisible. Le contenu
/// n'apparaît qu'après `delay` secondes et disparaît dès que le parent le retire (connexion revenue).
public struct AfterDisconnectDelay<Content: View>: View {
    var delay: Double
    var transition: AnyTransition
    let content: () -> Content
    @State private var shown = false

    public init(delay: Double = 3, transition: AnyTransition = .opacity, @ViewBuilder content: @escaping () -> Content) {
        self.delay = delay
        self.transition = transition
        self.content = content
    }

    public var body: some View {
        // A real container: modifiers on an empty Group apply to no view, so `.task` may never run.
        ZStack { if shown { content().transition(transition) } }
            .task {
                try? await Task.sleep(for: .seconds(delay))
                if !Task.isCancelled { withAnimation(.spring(duration: 0.35, bounce: 0.12)) { shown = true } }
            }
    }
}

/// Phase de connexion déduite du store : un cache périmé ne compte jamais comme connecté.
public enum ConnectionPhase: Equatable, Sendable {
    case connected, connecting, reconnecting, unavailable

    @MainActor public static func of(_ store: FondationStoreViewModel) -> ConnectionPhase {
        if store.isConnected && !store.shellIsStale { return .connected }
        if !store.hasAttemptedConnection { return store.shell == nil ? .connecting : .reconnecting }
        return store.shell == nil ? .unavailable : .reconnecting
    }
}

/// Compact status pill: pulsing amber dot and "Reconnecting", or red dot and "Offline".
/// Same mark as `StatusCapsule` and the capsule chrome of `FPill`. No caller left in the apps:
/// prefer `StatusCapsule` (kept so the public API does not break).
public struct ConnectionStatusPill: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let offline: Bool
    let muted: Color
    let danger: Color

    public static let amber = Color(red: 0.96, green: 0.62, blue: 0.04)

    public init(offline: Bool, muted: Color, danger: Color) {
        self.offline = offline; self.muted = muted; self.danger = danger
    }

    public var body: some View {
        HStack(spacing: 5) {
            StatusMark(tone: offline ? .failure : .progress, animated: !reduceMotion)
            Text(offline ? "Offline" : "Reconnecting")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(muted)
                .lineLimit(1)
        }
        .fPillChrome(tone: .neutral)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Libellé de route d'un environnement : l'adresse seulement quand elle dit quelque chose.
/// Le port local du tunnel (127.0.0.1 / localhost) devient « Fondation Connect ».
public enum EnvironmentRouteLabel {
    public static func via(_ endpoint: String) -> String {
        let host = URL(string: endpoint).flatMap { u in u.host.map { h in u.port.map { "\(h):\($0)" } ?? h } } ?? endpoint
        if host.hasPrefix("127.0.0.1") || host.hasPrefix("localhost") || host.hasPrefix("[::1]") || host.hasPrefix("::1") {
            return "Fondation Connect"
        }
        return host
    }
}
