import SwiftUI
import UIKit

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
}

/// Courbes de l'app : rapides, à peine rebondies.
enum MobileMotion {
    /// Bascules, apparitions de contenu, insertions de liste. Fondu si Réduire les animations.
    static var snappy: Animation { reduced ? fade : .snappy(duration: 0.28) }
    /// Ressort des pastilles et des changements de taille. Fondu si Réduire les animations.
    static var spring: Animation { reduced ? fade : .spring(duration: 0.3, bounce: 0.12) }
    /// Petit rebond des moments de réussite (coche, « Added »). Fondu si Réduire les animations.
    static var bounce: Animation { reduced ? fade : .spring(duration: 0.35, bounce: 0.3) }
    /// Fondu léger (changement d'onglet, Réduire les animations).
    static let fade = Animation.easeInOut(duration: 0.18)

    private static var reduced: Bool { UIAccessibility.isReduceMotionEnabled }

    /// Animation à utiliser selon Réduire les animations.
    static func pick(_ reduceMotion: Bool, _ animation: Animation = snappy) -> Animation {
        reduceMotion ? fade : animation
    }
}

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
        if let ns, let id, !reduceMotion {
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

extension MobileRoute {
    /// Zoom des écrans poussés dans la pile Chats : fil depuis sa ligne, nouveau fil depuis le bouton du dock.
    var zoomID: MobileZoomID? {
        switch self {
        case .thread(let id): .thread(id)
        case .chooseProject: .compose
        case .draft(let pid): pid.map { .project($0) }
        case .screen: nil
        }
    }
}
