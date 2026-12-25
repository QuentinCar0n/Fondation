import FondationKit
import SwiftUI

// One header for every iPhone page (owner review 2026-12-20): no bar background, no band, no hard
// edge. The page scrolls under the title and the round buttons and fades out under a vertical
// gradient of the page colour: opaque at the very top under the status bar, still dense behind the
// title so it stays readable, then fully clear a little below the bar. The bottom of the screen gets
// nothing (no frost behind the composer or the tab bar): the floating glass sits on the content.
//
// Landing, full list, thread, Bots, PR / Issues, Usage and Settings all use `mobileFadingHeader()`.
// iOS 26's own scroll edge effect is turned off at the top so the two never stack.

extension View {
    /// The shared fading header (see the top of this file).
    func mobileFadingHeader() -> some View { modifier(MobileFadingHeader()) }
}

struct MobileFadingHeader: ViewModifier {
    /// False for a page under a header of its own (a bot's chat): the fade starts at the top of the
    /// screen, so it would cover that header.
    var fades = true

    func body(content: Content) -> some View {
        Group {
            if #available(iOS 26.0, *) {
                content
                    .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                    .scrollEdgeEffectHidden(true, for: .top)
            } else {
                content.toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            }
        }
        .overlay(alignment: .top) { if fades { MobileHeaderFade() } }
    }
}

/// The gradient itself, from the top of the screen to `fadeTail` points under the bar. Measured
/// in global space, so it is right whether the page extends under the bar or starts below it.
struct MobileHeaderFade: View {
    /// How far below the bar the fade reaches fully clear.
    static let fadeTail: CGFloat = 36

    var body: some View {
        GeometryReader { geo in
            // Bottom of the navigation bar, in screen points: the page's safe area top.
            let barBottom = max(0, geo.frame(in: .global).minY + geo.safeAreaInsets.top)
            let height = barBottom + Self.fadeTail
            let canvas = MStyle.screen
            let barEnd = height > 0 ? barBottom / height : 0.7
            // Opaque under the status bar, dense down to the foot of the title, so no row shows through it,
            // then a short soft tail.
            LinearGradient(stops: [.init(color: canvas, location: 0),
                                   .init(color: canvas.opacity(0.97), location: barEnd * 0.88),
                                   .init(color: canvas.opacity(0.78), location: barEnd),
                                   .init(color: canvas.opacity(0.3), location: barEnd + (1 - barEnd) * 0.5),
                                   .init(color: canvas.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(width: geo.size.width, height: height)
                .offset(y: -barBottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
