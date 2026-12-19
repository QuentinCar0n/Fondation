import SwiftUI
import UIKit

extension View {
    /// Keeps the edge swipe back on a pushed screen that hides the navigation bar and draws its own
    /// back button: hiding the bar also stops UIKit's interactive pop gesture. `allowed` can keep the
    /// edge for something else (the browser's own web back swipe while the page can go back).
    func mobileKeepsSwipeBack(allowed: @escaping @MainActor () -> Bool = { true }) -> some View {
        background(MobileSwipeBackEnabler(allowed: allowed).frame(width: 0, height: 0).accessibilityHidden(true))
    }
}

/// Becomes the pop gesture's delegate while its screen is on top, and gives the previous delegate
/// back when the screen goes away.
private struct MobileSwipeBackEnabler: UIViewControllerRepresentable {
    let allowed: @MainActor () -> Bool

    func makeUIViewController(context: Context) -> Controller { Controller(allowed: allowed) }

    func updateUIViewController(_ controller: Controller, context: Context) { controller.allowed = allowed }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var allowed: @MainActor () -> Bool
        private weak var navigation: UINavigationController?
        private weak var previousDelegate: UIGestureRecognizerDelegate?

        init(allowed: @escaping @MainActor () -> Bool) {
            self.allowed = allowed
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let nav = navigationController, let pop = nav.interactivePopGestureRecognizer else { return }
            navigation = nav
            if pop.delegate !== self {
                previousDelegate = pop.delegate
                pop.delegate = self
            }
            pop.isEnabled = true
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if let pop = navigation?.interactivePopGestureRecognizer, pop.delegate === self {
                pop.delegate = previousDelegate
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (navigation?.viewControllers.count ?? 0) > 1 && allowed()
        }
    }
}
