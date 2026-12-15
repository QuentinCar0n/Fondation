import SwiftUI

// Fondu discret quand le démon change le titre d'un fil (titre écrit par le modèle après le premier
// message, ou « Regenerate title ») : le nouveau texte arrive en fondu au lieu de sauter.
public extension View {
    func threadTitleFade(_ title: String) -> some View {
        contentTransition(.opacity)
            .animation(.easeInOut(duration: 0.35), value: title)
    }
}
