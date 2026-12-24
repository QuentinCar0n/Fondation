import SwiftUI

#if os(iOS)
// Zoom d'une vignette d'image vers son plein écran, et retour (#25) : la vignette porte
// `matchedTransitionSource(id:in:)`, l'écran présenté porte `imageZoomDestination(id, in:)`.
// Réduire les animations : fondu du système, sans zoom ni glissement. Ce fondu existe depuis iOS 27 ;
// avant, l'image vient et repart d'un coup (`withoutImageSlide`).

private struct ImageZoomDestination<ID: Hashable>: ViewModifier {
    let id: ID
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) { content.navigationTransition(.crossFade) } else { content }
            #else
            content
            #endif
        } else {
            content.navigationTransition(.zoom(sourceID: id, in: namespace))
        }
    }
}

/// Montre ou ferme une image en plein écran. Avec Réduire les animations avant iOS 27, l'écran standard glisse :
/// il change alors d'un coup.
@MainActor public func withoutImageSlide(_ change: () -> Void) {
    #if compiler(>=6.4)
    if #available(iOS 27.0, *) { return change() }
    #endif
    withTransaction(\.disablesAnimations, FMotion.reduced, change)
}

public extension View {
    /// Écran plein écran d'une image qui s'ouvre en zoom depuis sa vignette.
    func imageZoomDestination<ID: Hashable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        modifier(ImageZoomDestination(id: id, namespace: namespace))
    }
}
#endif
