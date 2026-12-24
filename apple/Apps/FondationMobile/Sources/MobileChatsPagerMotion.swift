import SwiftUI
import UIKit

// How the two pages of the iPhone pager move (MobileChatsPager.swift). A page is moved by a transform on
// the layer that carries its navigation stack: its frame and its safe area stay the same during a slide,
// so nothing in it is laid out or evaluated again, and Core Animation runs the spring by itself even
// while the app is busy. A SwiftUI offset moved the frames instead: at every frame of a slide it gave
// the new chat and the list a new place in the window, and both were computed again.

/// Where the slide is. Views read only what changes at its ends, never the position itself.
@Observable @MainActor final class MobilePagerMotion {
    /// 0: new chat, 1: list fully in. Between the two only under a finger.
    @ObservationIgnored private(set) var progress: CGFloat = 0
    /// No slide running: the page that is fully covered can leave the screen and VoiceOver.
    private(set) var resting = true
    /// The list covers more than half of the new chat.
    private(set) var listAhead = false
    /// The list has reached its place, or is on its way to it.
    private(set) var listIn = false
    /// The new chat has reached its place, or is on its way to it.
    private(set) var listOut = true
    /// The list takes touches: not once it is on its way out, the new chat under it answers at once.
    private(set) var listTakesTouches = false
    /// Reduce Motion: opacity of the list. Nothing moves.
    private(set) var fade: CGFloat = 0

    /// The list is out of the screen and stays there.
    func listHidden(open: Bool) -> Bool { listOut && resting && !open }

    @ObservationIgnored let home = MobilePagerLayer()
    @ObservationIgnored let list = MobilePagerLayer()
    @ObservationIgnored let shade = MobilePagerShade()
    @ObservationIgnored private var slide = 0

    /// Places the pages at `value`, at once. `resting` nil: a slide in progress still ends by itself.
    func place(_ value: CGFloat, width: CGFloat, fades: Bool, resting: Bool?) {
        if let resting {
            slide += 1
            set(\.resting, resting)
            set(\.listTakesTouches, value > 0 || !resting)
        }
        set(value, width: width, fades: fades, animated: false)
    }

    /// Slides to `target` with the interruptible spring, from where the pages are drawn now.
    func slide(to target: CGFloat, width: CGFloat, fades: Bool, done: @escaping () -> Void) {
        slide += 1
        let current = slide
        set(\.resting, false)
        set(\.listTakesTouches, target > 0)
        set(target, width: width, fades: fades, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + (fades ? 0.2 : MobilePagerTabBar.springDuration)) { [weak self] in
            guard let self, slide == current else { return }
            set(\.resting, true)
            done()
        }
    }

    private func set(_ value: CGFloat, width: CGFloat, fades: Bool, animated: Bool) {
        progress = value
        set(\.listAhead, value > 0.5)
        set(\.listIn, value >= 1)
        set(\.listOut, value <= 0)
        if fades, fade != value { withAnimation(animated ? .easeInOut(duration: 0.2) : nil) { fade = value } }
        home.move(to: fades ? 0 : value * width * 0.22, animated: animated)
        list.move(to: fades ? 0 : (value - 1) * width, animated: animated)
        shade.set(value, width: width, fades: fades, animated: animated)
    }

    /// Published only when it changes: a finger that moves invalidates no view.
    private func set(_ key: ReferenceWritableKeyPath<MobilePagerMotion, Bool>, _ value: Bool) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }
}

/// One page as Core Animation sees it: the view that carries its navigation controller. Moved by
/// `sublayerTransform`, which neither UIKit nor SwiftUI sets, like the tab bar (MobilePagerTabBar).
@MainActor final class MobilePagerLayer {
    private(set) weak var navigation: UINavigationController?
    private weak var moved: UIView?
    private var x: CGFloat = 0

    func attach(_ navigation: UINavigationController) {
        self.navigation = navigation
        if navigation.view.superview !== moved { move(to: x, animated: false) }
    }

    func move(to x: CGFloat, animated: Bool) {
        self.x = x
        guard let host = navigation?.view.superview else { return }
        if host !== moved {
            moved.map { MobilePagerTabBar.shift($0.layer, to: 0, animated: false) }
            moved = host
        }
        MobilePagerTabBar.shift(host.layer, to: x, animated: animated)
    }
}

/// Between the two pages: the new chat dims a little under the incoming list, and the list has a soft
/// edge while it moves (a gradient, not a shadow: no offscreen pass at every frame).
@MainActor final class MobilePagerShade {
    fileprivate let view = ShadeView()

    func set(_ progress: CGFloat, width: CGFloat, fades: Bool, animated: Bool) {
        view.width = width
        MobilePagerTabBar.shift(view.edge, to: (progress - 1) * width, animated: animated && !fades)
        set(view.dim, opacity: Float(0.12 * progress), fades: fades, animated: animated)
        set(view.edge, opacity: progress > 0 && progress < 1 && !fades ? 1 : 0, fades: fades, animated: animated)
    }

    private func set(_ layer: CALayer, opacity: Float, fades: Bool, animated: Bool) {
        let key = "fd.pager.opacity"
        let from = layer.presentation()?.opacity ?? layer.opacity
        layer.removeAnimation(forKey: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = opacity
        CATransaction.commit()
        guard animated, from != opacity else { return }
        let a: CABasicAnimation
        if fades {
            a = CABasicAnimation(keyPath: "opacity")
            a.duration = 0.2
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        } else {
            a = MobilePagerTabBar.spring("opacity")
        }
        a.fromValue = from
        a.toValue = opacity
        layer.add(a, forKey: key)
    }

    final class ShadeView: UIView {
        let dim = CALayer()
        /// Moved by its `sublayerTransform`, as the list is.
        let edge = CALayer()
        private let gradient = CAGradientLayer()
        var width: CGFloat = 0 { didSet { if width != oldValue { setNeedsLayout() } } }

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            accessibilityElementsHidden = true
            dim.backgroundColor = UIColor.black.cgColor
            dim.opacity = 0
            gradient.colors = [UIColor.black.withAlphaComponent(0.22).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            edge.opacity = 0
            edge.addSublayer(gradient)
            layer.addSublayer(dim)
            layer.addSublayer(edge)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:)") }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dim.frame = bounds
            edge.frame = bounds
            gradient.frame = CGRect(x: width, y: 0, width: 18, height: bounds.height)
            CATransaction.commit()
        }
    }
}

struct MobilePagerShadeView: UIViewRepresentable {
    let shade: MobilePagerShade
    func makeUIView(context: Context) -> UIView { shade.view }
    func updateUIView(_ view: UIView, context: Context) {}
}

extension EnvironmentValues {
    /// The layer that carries this page of the pager; nil outside the pager (iPad).
    @Entry var mobilePagerLayer: MobilePagerLayer?
}

/// A page of the pager: its navigation stack. `key` holds every value of the parent its content is built
/// from, and the page is evaluated again only when it changes, not at every change of its parent.
/// The parent hands over new closures each time: they wait in `MobilePagerPageContent`, a reference, so
/// SwiftUI sees the same page. `.equatable()` was not enough: the pages of the app went through it.
struct MobilePagerPage<Key: Equatable, Root: View>: View {
    let key: Key
    let stack: Binding<[MobileRoute]>
    @ViewBuilder let root: (Key) -> Root
    @State private var content = MobilePagerPageContent<Key, Root>()

    var body: some View {
        MobilePagerPageStack(revision: content.take(key: key, stack: stack, root: root), content: content)
    }
}

/// What a page is built from. Plain storage: writing here never invalidates a view.
private final class MobilePagerPageContent<Key: Equatable, Root: View> {
    private(set) var now: (key: Key, stack: Binding<[MobileRoute]>, root: (Key) -> Root)?
    private var revision = 0

    /// Keeps the latest content; the number changes only with the key.
    func take(key: Key, stack: Binding<[MobileRoute]>, root: @escaping (Key) -> Root) -> Int {
        if now?.key != key { revision += 1 }
        now = (key, stack, root)
        return revision
    }
}

private struct MobilePagerPageStack<Key: Equatable, Root: View>: View {
    /// Evaluated again when it changes.
    let revision: Int
    let content: MobilePagerPageContent<Key, Root>
    @Environment(\.mobilePagerLayer) private var layer

    var body: some View {
        if let now = content.now {
            NavigationStack(path: now.stack) {
                now.root(now.key).background {
                    if let layer { MobilePagerPageLink(layer: layer).allowsHitTesting(false).accessibilityHidden(true) }
                }
            }
        }
    }
}

/// Finds the navigation controller of a page, from inside its first screen.
struct MobilePagerPageLink: UIViewRepresentable {
    let layer: MobilePagerLayer

    func makeUIView(context: Context) -> LinkView {
        let v = LinkView()
        v.pager = layer
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        return v
    }

    func updateUIView(_ view: LinkView, context: Context) {
        view.pager = layer
        view.link()
    }

    final class LinkView: UIView {
        weak var pager: MobilePagerLayer?
        private var tries = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            link()
        }

        // The view can reach a window before its controllers join the hierarchy: look again at each layout,
        // until the navigation controller is found.
        override func layoutSubviews() {
            super.layoutSubviews()
            link()
        }

        func link() {
            guard window != nil, let pager else { return }
            var next: UIResponder? = self
            while let r = next {
                if let navigation = r as? UINavigationController { pager.attach(navigation); return }
                next = r.next
            }
            guard pager.navigation == nil, tries < 120 else { return }
            tries += 1
            DispatchQueue.main.async { [weak self] in self?.setNeedsLayout() }
        }
    }
}
