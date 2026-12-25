import SwiftUI
import UIKit

// The system tab bar belongs to the full list page of the iPhone pager (MobileChatsPager.swift). UIKit
// keeps it shown, and its inset in the safe area, on both pages of the pager, so neither page lays out
// again when the slide starts or ends; this moves the bar with the list (same offset, same spring) and
// takes it off the new chat page: out of the screen, without touches, hidden from VoiceOver. Off the
// Chats tab, or once the pager is gone, the bar is given back untouched.

extension EnvironmentValues {
    /// Bottom inset of the window under the new chat of the pager; nil outside it, or not known yet.
    @Entry var mobileHomeWindowBottom: CGFloat?
}

/// The composer of the new chat on the bottom edge of the screen.
enum MobileHomeInset {
    /// The part of `inset` (the page's bottom safe area) that belongs to the tab bar, which the new chat
    /// does not show. Nothing to take back over a keyboard, or before the window's own inset is known.
    static func tabBar(inset: CGFloat, window: CGFloat?, keyboard: CGFloat) -> CGFloat {
        guard let window else { return 0 }
        return max(0, inset - max(window, keyboard))
    }
}

@Observable @MainActor final class MobilePagerTabBar {
    @ObservationIgnored private weak var bar: UITabBar?
    /// Bottom inset of the window, without the tab bar: what the new chat page lays out against.
    /// Known once the bar is found (its window). Never read from UIKit here: the pager's `@State`
    /// builds this object again at every update of its parent, and asking UIApplication for its key
    /// window there made the Chats stack drop the route a launch opens (a chat, E4).
    private(set) var windowBottom: CGFloat?
    @ObservationIgnored private var last: (progress: CGFloat, width: CGFloat, fade: Bool)?
    @ObservationIgnored private var active = false
    /// Width of the pager, for the slides started outside its layout (taps, swipe ends).
    @ObservationIgnored var width: CGFloat = 1

    func attach(_ bar: UITabBar, windowBottom: CGFloat) {
        if self.bar !== bar {
            self.bar = bar
            if active, let last { apply(last.progress, width: last.width, fade: last.fade, animated: false) }
        }
        // Read during a view update: published on the next turn of the run loop.
        if self.windowBottom != windowBottom { DispatchQueue.main.async { self.windowBottom = windowBottom } }
    }

    /// The pager's spring, run by Core Animation for the pages and the bar.
    static let springDuration: TimeInterval = 0.38
    static let springBounce: CGFloat = 0.1

    /// `progress` 0: new chat (bar out to the left with the list), 1: list in (bar in place).
    /// `fade` (Reduce Motion): the bar stays in place and fades with the list instead.
    /// The bar's content moves by `sublayerTransform`, which UIKit never sets: its own show and hide
    /// (a chat pushed and popped) reset the view's transform and alpha, never this.
    func apply(_ progress: CGFloat, width: CGFloat, fade: Bool, animated: Bool) {
        active = true
        last = (progress, width, fade)
        guard let bar else { return }
        Self.shift(bar.layer, to: fade ? 0 : -(1 - progress) * width, animated: animated && !fade)
        let alpha: CGFloat = fade ? progress : 1
        let changes = { for v in bar.subviews { v.alpha = alpha } }
        if animated && fade { UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState], animations: changes) } else { changes() }
        bar.isUserInteractionEnabled = progress >= 1
        bar.accessibilityElementsHidden = progress < 1
    }

    /// Moves what `layer` holds to `x`, with the pager's spring or at once. The two pages move by it too
    /// (MobileChatsPagerMotion.swift).
    static func shift(_ layer: CALayer, to x: CGFloat, animated: Bool) {
        let key = "fd.pager.shift"
        let to = CATransform3DMakeTranslation(x, 0, 0)
        let from = layer.presentation()?.sublayerTransform ?? layer.sublayerTransform
        layer.removeAnimation(forKey: key)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.sublayerTransform = to
        CATransaction.commit()
        guard animated, !CATransform3DEqualToTransform(from, to) else { return }
        // Starts from where the bar is drawn now, so a slide turned around mid-way stays continuous.
        let a = spring("sublayerTransform")
        a.fromValue = NSValue(caTransform3D: from)
        a.toValue = NSValue(caTransform3D: to)
        layer.add(a, forKey: key)
    }

    static func spring(_ keyPath: String) -> CASpringAnimation {
        let a = CASpringAnimation(perceptualDuration: springDuration, bounce: springBounce)
        a.keyPath = keyPath
        a.duration = a.settlingDuration
        return a
    }

    /// Another tab, or the pager gone: the bar as UIKit left it.
    func release() {
        active = false
        guard let bar else { return }
        Self.shift(bar.layer, to: 0, animated: false)
        for v in bar.subviews { v.alpha = 1 }
        bar.isUserInteractionEnabled = true
        bar.accessibilityElementsHidden = false
    }
}

/// Finds the tab bar of the enclosing UITabBarController, from inside the Chats tab.
struct MobilePagerTabBarLink: UIViewRepresentable {
    let motion: MobilePagerTabBar

    func makeUIView(context: Context) -> LinkView {
        let v = LinkView()
        v.motion = motion
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        return v
    }

    func updateUIView(_ view: LinkView, context: Context) {
        view.motion = motion
        view.link()
    }

    final class LinkView: UIView {
        weak var motion: MobilePagerTabBar?
        private weak var found: UITabBar?
        private var tries = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            link()
        }

        // At launch the view can reach a window before its controllers join the hierarchy: look
        // again at each layout until the bar is found.
        override func layoutSubviews() {
            super.layoutSubviews()
            if found == nil { link() }
        }

        func link() {
            guard let window, let motion else { return }
            guard let bar = Self.tabBar(from: self) ?? Self.tabBar(in: window.rootViewController) else {
                tries += 1
                if tries < 120 { DispatchQueue.main.async { [weak self] in if self?.found == nil { self?.setNeedsLayout() } } }
                return
            }
            found = bar
            motion.attach(bar, windowBottom: window.safeAreaInsets.bottom)
        }

        /// The tab bar controller this view sits in, by the responder chain.
        private static func tabBar(from view: UIView) -> UITabBar? {
            var r: UIResponder? = view
            while let next = r?.next {
                if let tabs = next as? UITabBarController { return tabs.tabBar }
                r = next
            }
            return nil
        }

        /// The first tab bar controller under the window's root (the app has one).
        private static func tabBar(in vc: UIViewController?) -> UITabBar? {
            guard let vc else { return nil }
            if let tabs = vc as? UITabBarController { return tabs.tabBar }
            for child in vc.children { if let bar = tabBar(in: child) { return bar } }
            return nil
        }
    }
}
