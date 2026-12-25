import SwiftUI
import UIKit
import FondationKit

// Transitions zoom natives (iOS 18+) partagées par toute l'app mobile.
// MobileNativeRoot pose un seul Namespace dans l'environnement : l'élément touché porte
// `.mobileZoomSource(id)`, l'écran poussé ou présenté porte `.mobileZoomDestination(id)`.
// Le système gère seul le retour interactif (balayage vers le bas, pincement, bord gauche).
// Réduire les animations : pas de zoom, la poussée standard (fondu système) reste.

/// Identifiants des paires source/destination.
enum MobileZoomID: Hashable {
    case settings
    case compose
    case thread(String)
    case project(String)
    case pullRequest(String)
    case issue(String)
    case usage(String)
    case threadSettings
    case attach
    case file(String)
    case preview(String)
    case bot(String)
    case homeComposer
}

/// App curves: FMotion in FondationKit (snappy, spring, bounce, panel, fade, looping, pick).
typealias MobileMotion = FMotion

extension EnvironmentValues {
    /// Namespace des transitions zoom (nil : pas de zoom, ex. iPad en vue partagée).
    @Entry var mobileZoomNamespace: Namespace.ID? = nil
}

private struct MobileZoomSourceModifier: ViewModifier {
    let id: MobileZoomID
    let cornerRadius: CGFloat
    let background: Color?
    @Environment(\.mobileZoomNamespace) private var ns

    func body(content: Content) -> some View {
        if let ns {
            content.matchedTransitionSource(id: id, in: ns) { source in
                source
                    .background(background ?? .clear)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        } else {
            content
        }
    }
}

private struct MobileZoomDestinationModifier: ViewModifier {
    let id: MobileZoomID?
    @Environment(\.mobileZoomNamespace) private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if let ns, let id, !reduceMotion, !MobileDebugMotion.reduced {
            content.navigationTransition(.zoom(sourceID: id, in: ns))
        } else {
            content
        }
    }
}

extension View {
    /// Élément touché d'où part le zoom. `cornerRadius` reprend l'arrondi de la source
    /// pour que la forme se raccorde à celle de l'écran pendant l'animation.
    func mobileZoomSource(_ id: MobileZoomID, cornerRadius: CGFloat = 0, background: Color? = nil) -> some View {
        modifier(MobileZoomSourceModifier(id: id, cornerRadius: cornerRadius, background: background))
    }

    /// Écran poussé (navigationDestination) ou présenté (sheet, fullScreenCover) qui s'ouvre en zoom.
    /// `nil` garde la transition standard.
    func mobileZoomDestination(_ id: MobileZoomID?) -> some View {
        modifier(MobileZoomDestinationModifier(id: id))
    }

    /// Apparition discrète du contenu : fondu et léger glissement vers le haut.
    func mobileContentReveal() -> some View {
        transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .opacity))
    }
}

/// Steps out of the way of the message being written: fades and blurs, a plain fade under Reduce Motion.
private struct MobileSoftFade: ViewModifier {
    let hidden: Bool
    let reduceMotion: Bool
    func body(content: Content) -> some View {
        content.opacity(hidden ? 0 : 1).blur(radius: hidden && !reduceMotion ? 8 : 0)
    }
}

extension AnyTransition {
    /// The greeting and the recent chats of the home, around the message being written.
    @MainActor static var mobileSoftFade: AnyTransition {
        let still = MobileMotion.reduced
        return .modifier(active: MobileSoftFade(hidden: true, reduceMotion: still), identity: MobileSoftFade(hidden: false, reduceMotion: still))
    }
}

extension MobileRoute {
    /// Zoom des écrans poussés dans la pile Chats : fil depuis sa ligne, nouveau fil depuis le bouton du dock.
    var zoomID: MobileZoomID? {
        switch self {
        case .thread(let id): .thread(id)
        case .chooseProject: .compose
        case .home, .chatsList: nil // standard push, Back swipe intact
        case .draft(let pid): pid.map { .project($0) }
        case .screen(let r): if case .bot(let id, _) = r { .bot(id) } else { nil } // bot row or avatar grows into its page
        }
    }
}

// MARK: - Composer zoom (iPhone home and chat, 2026-12-21)

// On iPhone a chat opened from the home (a recent row, the first message sent from the home composer)
// opens out of the home composer, and Back (button or interactive swipe) closes it into the composer
// again. The two composers read as one object that keeps its place on the bottom edge.
//
// SwiftUI's `.zoom` maps the top of the chat onto its source: the home composer flew to the top of the
// closing card, then fell back to the bottom. UIKit's zoom takes an alignment rect, so the chat's own
// composer is drawn exactly over the home composer at the first and at the last frame, and the chat
// opens around it. It stays the system transition: interruptible, with the system Back swipe.

@MainActor
enum MobileComposerZoom {
    /// The home composer's anchor: the source of the zoom.
    static weak var homeAnchor: UIView?
    /// Debug proof (MobileFrameProbe): how many times UIKit asked where the chat lands.
    private(set) static var alignments = 0

    /// The home is out of the window: a chat covers it and no transition shows it.
    static var homeOffscreen: Bool { homeAnchor?.window == nil }

    static func transition() -> UIViewController.Transition {
        let options = UIViewController.Transition.ZoomOptions()
        options.alignmentRectProvider = { context in
            alignments += 1
            return alignment(zoomed: context.zoomedViewController.view, source: context.sourceView)
        }
        return .zoom(options: options) { _ in homeAnchor }
    }

    /// The rect of the chat that lands on the home composer: the home composer's size, on the chat's
    /// own composer. A chat without one (a question waits) lands with its bottom edge.
    static func alignment(zoomed: UIView, source: UIView) -> CGRect {
        let size = source.bounds.size
        let bottom: CGFloat
        if let anchor = chatAnchor(in: zoomed) {
            bottom = anchor.convert(anchor.bounds, to: zoomed).maxY
        } else {
            bottom = zoomed.bounds.maxY - zoomed.safeAreaInsets.bottom - 12
        }
        return CGRect(x: zoomed.bounds.midX - size.width / 2, y: bottom - size.height, width: size.width, height: size.height)
    }

    private static func chatAnchor(in root: UIView) -> UIView? {
        var stack: [UIView] = [root]
        while let v = stack.popLast() {
            if let a = v as? MobileComposerZoomAnchor.Marker, a.role == .chat, a.bounds.height > 0 { return a }
            stack.append(contentsOf: v.subviews)
        }
        return nil
    }

    /// Returns once no navigation transition runs any more (4 s at most).
    static func waitForTransitions() async {
        try? await Task.sleep(for: .milliseconds(80)) // the pop starts on the update that follows the path
        var calm = 0
        for _ in 0..<80 {
            calm = transitionRunning ? 0 : calm + 1
            if calm >= 2 { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private static var transitionRunning: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var stack = scenes.flatMap(\.windows).compactMap(\.rootViewController)
        while let vc = stack.popLast() {
            if (vc as? UINavigationController)?.transitionCoordinator != nil { return true }
            stack.append(contentsOf: vc.children)
        }
        return false
    }
}

/// A clear, untouchable UIView that marks a composer's frame for MobileComposerZoom.
struct MobileComposerZoomAnchor: UIViewRepresentable {
    enum Role { case home, chat }
    let role: Role

    func makeUIView(context: Context) -> Marker {
        let v = Marker()
        v.role = role
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        v.layer.cornerRadius = 26 // the composer's corners: the card ends with the same shape
        v.layer.cornerCurve = .continuous
        return v
    }

    func updateUIView(_ view: Marker, context: Context) { view.role = role }

    final class Marker: UIView {
        var role: Role = .home
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            // The newest home wins: the home rebuilt under a chat (a fresh draft) replaces the old one.
            if role == .home, superview != nil { MobileComposerZoom.homeAnchor = self }
        }
    }
}

/// Swaps the aligned zoom in on the pushed page that holds it, over SwiftUI's own (which is there
/// before the push, this host is not).
private struct MobileComposerZoomHost: UIViewControllerRepresentable {
    let enabled: Bool

    func makeUIViewController(context: Context) -> Controller {
        let c = Controller()
        c.enabled = enabled
        return c
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.enabled = enabled
        controller.install()
    }

    final class Controller: UIViewController {
        var enabled = true
        private lazy var zoom = MobileComposerZoom.transition()

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            install()
        }

        /// The pushed page is the outermost ancestor under the navigation controller.
        func install() {
            var page: UIViewController? = parent
            while let p = page?.parent, !(p is UINavigationController) { page = p }
            guard let page else { return }
            if enabled {
                if page.preferredTransition !== zoom { page.preferredTransition = zoom }
            } else if page.preferredTransition === zoom {
                page.preferredTransition = nil // Reduce Motion: the standard push
            }
        }
    }
}

/// How a pushed page opens: on the home composer, or as a zoom from the element that was tapped.
/// Decided once, when the page is made: the path changes while it closes, its identity must not.
private struct MobileRouteZoomModifier: ViewModifier {
    let id: MobileZoomID?
    @State private var onComposer: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(id: MobileZoomID?, onComposer: Bool) {
        self.id = id
        _onComposer = State(initialValue: onComposer)
    }

    func body(content: Content) -> some View {
        if onComposer {
            // SwiftUI's zoom is on the page before the push starts, so the push and the system Back
            // gestures are a zoom from the first frame. The host then swaps in the aligned zoom.
            content.mobileZoomDestination(.homeComposer).background {
                MobileComposerZoomHost(enabled: !reduceMotion && !MobileDebugMotion.reduced)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        } else {
            content.mobileZoomDestination(id)
        }
    }
}

extension View {
    /// A page pushed in Chats: `onComposer` opens it out of the home composer (iPhone home only).
    func mobileRouteZoom(_ id: MobileZoomID?, onComposer: Bool) -> some View {
        modifier(MobileRouteZoomModifier(id: id, onComposer: onComposer))
    }
}

/// Debug test switches for motion (ZM1). Release: always off.
enum MobileDebugMotion {
    /// -FONDATION_REDUCE_MOTION 1: the zoom transitions behave as with Reduce Motion on (standard push).
    static let reduced: Bool = {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "FONDATION_REDUCE_MOTION")
        #else
        return false
        #endif
    }()
}

/// Debug hook of the root: the navigation loop (-FONDATION_NAV_LOOP). Nothing in Release.
struct MobileDebugMotionHooks: ViewModifier {
    let navLoop: (() async -> Void)?
    func body(content: Content) -> some View {
        content.task { await navLoop?() }
    }
}
