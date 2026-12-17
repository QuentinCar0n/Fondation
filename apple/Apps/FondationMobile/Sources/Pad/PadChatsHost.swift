import SwiftUI
import UIKit

// Une seule instance de Chats pour toutes les entrées de la barre latérale (Chats et un projet par entrée).
// `TabView` donne à chaque `Tab` son propre contrôleur : une vue par entrée reconstruirait le fil ouvert
// (défilement, composer) à chaque changement d'entrée. Ici, un seul `UIHostingController` porte
// `PadChatsTab` ; l'entrée affichée le prend comme enfant. SwiftUI garde l'état de la vue hébergée
// (même arbre, même identité) quand le contrôleur change de parent.

@MainActor final class PadChatsHost {
    let controller = UIHostingController(rootView: AnyView(EmptyView()))

    init() {
        controller.view.backgroundColor = .clear
    }

    /// Place la vue partagée dans `container` (la retire de l'entrée précédente).
    func attach(to container: UIViewController) {
        guard controller.parent !== container else { return }
        if controller.parent != nil {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        container.addChild(controller)
        let v = controller.view!
        v.translatesAutoresizingMaskIntoConstraints = false
        container.view.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: container.view.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: container.view.trailingAnchor),
            v.topAnchor.constraint(equalTo: container.view.topAnchor),
            v.bottomAnchor.constraint(equalTo: container.view.bottomAnchor),
        ])
        controller.didMove(toParent: container)
    }
}

/// Emplacement de Chats dans une entrée de la barre latérale. L'entrée affichée (`active`) héberge
/// la vue partagée et lui transmet son environnement (modèle de navigation, teinte, marques…).
struct PadChatsSlot<Content: View>: UIViewControllerRepresentable {
    let host: PadChatsHost
    let active: Bool
    @ViewBuilder let content: () -> Content

    func makeUIViewController(context: Context) -> UIViewController {
        let c = UIViewController()
        c.view.backgroundColor = .clear
        return c
    }

    func updateUIViewController(_ container: UIViewController, context: Context) {
        guard active else { return }
        // Même type de racine à chaque mise à jour : l'état de la vue hébergée est conservé.
        host.controller.rootView = AnyView(content().environment(\.self, context.environment))
        host.attach(to: container)
    }
}
