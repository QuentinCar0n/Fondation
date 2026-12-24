import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The app's animation curves, the same on iOS and the Mac: fast, barely bouncy.
/// Every curve becomes a short fade when Reduce Motion is on. The iOS app calls it `MobileMotion`.
public enum FMotion {
    /// Toggles, content appearing, list insertions.
    public static var snappy: Animation { reduced ? fade : .snappy(duration: 0.28) }
    /// Pills and size changes.
    public static var spring: Animation { reduced ? fade : .spring(duration: 0.3, bounce: 0.12) }
    /// Small bounce of success moments (a check, "Added").
    public static var bounce: Animation { reduced ? fade : .spring(duration: 0.35, bounce: 0.3) }
    /// Panels and drawers sliding in or out.
    public static var panel: Animation { reduced ? fade : .snappy(duration: 0.32) }
    /// One object changing place across a page change (the composer between home and chat, the first message
    /// on its way up): about 0.3 s, it stops at its place without passing it (#26).
    public static var travel: Animation { reduced ? fade : .smooth(duration: 0.32) }
    /// Light fade: tab changes, and every curve under Reduce Motion.
    public static let fade = Animation.easeInOut(duration: 0.18)

    /// A repeating animation (breathing, pulsing), or nil under Reduce Motion: nothing loops then.
    public static func looping(_ animation: Animation) -> Animation? { reduced ? nil : animation }

    /// The animation to use given the view's Reduce Motion environment value.
    public static func pick(_ reduceMotion: Bool, _ animation: Animation = snappy) -> Animation {
        reduceMotion ? fade : animation
    }

    /// True when the system asks for reduced motion.
    public static var reduced: Bool {
        #if os(iOS)
        // Read on the main thread (UIKit); curves built elsewhere keep their motion.
        Thread.isMainThread ? MainActor.assumeIsolated { UIAccessibility.isReduceMotionEnabled } : false
        #elseif os(macOS)
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        false
        #endif
    }
}
