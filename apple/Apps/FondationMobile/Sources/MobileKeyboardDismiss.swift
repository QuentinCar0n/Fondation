import SwiftUI
import UIKit

// Keyboard of the chats home (issue #24): a tap outside the composer, or a drag down, gives it back.
//
// The home has no scroll view to carry `scrollDismissesKeyboard`, and a SwiftUI tap gesture on the page
// would compete with the rows and buttons on it. Two UIKit recognizers on the page's view watch the
// touches without taking them: a button under the finger still gets its tap.

extension View {
    /// On the composer: touches outside its frame, on the same page, give the keyboard back.
    func mobileKeyboardDismissOutside() -> some View {
        background { MobileKeyboardDismissAnchor().accessibilityHidden(true) }
    }
}

private struct MobileKeyboardDismissAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> MobileKeyboardDismissView { MobileKeyboardDismissView() }
    func updateUIView(_ view: MobileKeyboardDismissView, context: Context) {}
}

/// Sits behind the composer with its exact frame, and watches the page it is on.
final class MobileKeyboardDismissView: UIView, UIGestureRecognizerDelegate {
    /// Whether the keyboard is up, and how to give it back (replaced by the tests).
    var keyboardUp: () -> Bool = { MobileKeyboard.shared.visible }
    var dismiss: () -> Void = { MobileKeyboard.dismiss() }

    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned))

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        for g in [tap, pan] {
            g.cancelsTouchesInView = false
            g.delaysTouchesEnded = false
            g.delegate = self
        }
        pan.maximumNumberOfTouches = 1
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        for g in [tap, pan] { g.view?.removeGestureRecognizer(g) }
        guard window != nil, let page else { return }
        for g in [tap, pan] { page.addGestureRecognizer(g) }
    }

    /// The view of the page that holds the composer: its toolbar and the other pages are not in it.
    private var page: UIView? {
        var r: UIResponder? = next
        while let current = r {
            if let c = current as? UIViewController { return c.viewIfLoaded }
            r = current.next
        }
        return nil
    }

    /// A drag that goes down, and more down than sideways (the pager takes the sideways ones).
    static func isDownward(_ t: CGPoint) -> Bool { t.y > 16 && t.y > abs(t.x) * 1.5 }

    /// True for a point outside the composer, given in its own coordinates.
    func watches(_ point: CGPoint) -> Bool { keyboardUp() && !bounds.contains(point) }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { watches(touch.location(in: self)) }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func tapped() { dismiss() }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        if g.state == .changed, keyboardUp(), Self.isDownward(g.translation(in: self)) { dismiss() }
    }
}
