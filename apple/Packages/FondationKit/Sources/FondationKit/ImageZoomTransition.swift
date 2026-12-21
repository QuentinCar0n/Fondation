import SwiftUI

#if os(iOS)
// Zoom d'une vignette d'image vers son plein écran, et retour (#25) : la vignette porte
// `matchedTransitionSource(id:in:)`, l'écran présenté porte `imageZoomDestination(id, in:)`.
// Réduire les animations : transition standard du système, sans zoom.

private struct ImageZoomDestination<ID: Hashable>: ViewModifier {
    let id: ID
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.navigationTransition(.zoom(sourceID: id, in: namespace))
        }
    }
}

public extension View {
    /// Écran plein écran d'une image qui s'ouvre en zoom depuis sa vignette.
    func imageZoomDestination<ID: Hashable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        modifier(ImageZoomDestination(id: id, namespace: namespace))
    }
}
#endif
