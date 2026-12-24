#if os(iOS)
import SwiftUI
import UIKit

// A chat opens with the system's zoom, and a pull down closes it again (#28). The system starts that
// close from any place under the finger that does not scroll: the request above the composer, or the
// composer. There, a pull down belongs to what is under the finger, so the close waits for this
// recognizer and gives up when it takes the drag. Top bar, list at its top, Back swipe: unchanged.

public extension View {
    /// A pull down that starts here never closes the page. `pulled` runs when it was a real pull. With
    /// the keyboard up, that pull puts the keyboard away instead.
    func holdsPullDown(_ pulled: (() -> Void)? = nil) -> some View {
        background { PullDownAnchor(pulled: pulled).accessibilityHidden(true) }
    }
}

private struct PullDownAnchor: UIViewRepresentable {
    let pulled: (() -> Void)?
    func makeUIView(context: Context) -> PullDownView { PullDownView() }
    func updateUIView(_ view: PullDownView, context: Context) { view.pulled = pulled }
}

/// Sits behind a view with its exact frame. Its recognizer is on the page, where it sees the touches of
/// everything drawn over that frame.
public final class PullDownView: UIView, UIGestureRecognizerDelegate {
    var pulled: (() -> Void)?
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
    private var hidesKeyboard = false

    public init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        _ = KeyboardWatch.shared
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        pan.view?.removeGestureRecognizer(pan)
        if window != nil { page?.addGestureRecognizer(pan) }
    }

    private var page: UIView? {
        var r: UIResponder? = next
        while let current = r {
            if let c = current as? UIViewController { return c.viewIfLoaded }
            r = current.next
        }
        return nil
    }

    /// Down, more than sideways, and nothing under the finger has room to scroll that way.
    public static func takes(velocity v: CGPoint, scrolledDown: Bool) -> Bool { v.y > 0 && v.y > abs(v.x) && !scrolledDown }

    /// A finger that shook is no pull.
    public static func isPull(_ y: CGFloat, velocity: CGFloat) -> Bool { y > 48 || (y > 16 && velocity > 600) }

    /// The gestures of the pages around, and the lists under the finger, wait for this one. Those that
    /// only watch the touches do not.
    public static func waits(_ other: UIGestureRecognizer, page: UIView) -> Bool {
        guard let view = other.view, !(view is UIWindow), other.cancelsTouchesInView else { return false }
        if other is UITapGestureRecognizer || other is UILongPressGestureRecognizer || other is UIPinchGestureRecognizer { return false }
        return page.isDescendant(of: view) || (view as? UIScrollView)?.panGestureRecognizer === other
    }

    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        bounds.contains(touch.location(in: self))
    }

    public override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan, let page = pan.view else { return super.gestureRecognizerShouldBegin(g) }
        var scrolledDown = false
        var view = page.hitTest(pan.location(in: page), with: nil)
        while let v = view, v !== page {
            if let s = v as? UIScrollView, s.contentOffset.y > 1 - s.adjustedContentInset.top { scrolledDown = true }
            view = v.superview
        }
        return Self.takes(velocity: pan.velocity(in: page), scrolledDown: scrolledDown)
    }

    public func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        pan.view.map { Self.waits(other, page: $0) } ?? false
    }

    @objc private func panned() {
        guard let pulled else { return }
        switch pan.state {
        case .began: hidesKeyboard = KeyboardWatch.shared.visible
        case .ended:
            guard Self.isPull(pan.translation(in: self).y, velocity: pan.velocity(in: self).y) else { return }
            if hidesKeyboard {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            } else {
                pulled()
            }
        default: break
        }
    }
}

@MainActor private final class KeyboardWatch {
    static let shared = KeyboardWatch()
    private(set) var visible = false

    private init() {
        for (name, up) in [(UIResponder.keyboardWillShowNotification, true), (UIResponder.keyboardWillHideNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { KeyboardWatch.shared.visible = up }
            }
        }
    }
}
#endif
