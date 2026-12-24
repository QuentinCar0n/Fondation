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

    #if DEBUG
    /// The bench asks for Reduce Motion for one launch: `-FONDATION_REDUCE_MOTION 1`, or the same name in the environment
    /// (Mac). The setting of a shared simulator, or of this Mac, stays as it is.
    static let bench = UserDefaults.standard.bool(forKey: "FONDATION_REDUCE_MOTION") || ProcessInfo.processInfo.environment["FONDATION_REDUCE_MOTION"] == "1"
    #endif

    /// True when the system asks for reduced motion.
    public static var reduced: Bool {
        #if DEBUG
        if bench { return true }
        #endif
        #if os(iOS)
        // Read on the main thread (UIKit); curves built elsewhere keep their motion.
        return Thread.isMainThread ? MainActor.assumeIsolated { UIAccessibility.isReduceMotionEnabled } : false
        #elseif os(macOS)
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        return false
        #endif
    }
}

extension View {
    /// At the root of each app: the views that read Reduce Motion from their environment follow the bench too. Nothing in Release.
    @ViewBuilder public func benchReduceMotion() -> some View {
        #if DEBUG
        if FMotion.bench { environment(\._accessibilityReduceMotion, true) } else { self }
        #else
        self
        #endif
    }
}
