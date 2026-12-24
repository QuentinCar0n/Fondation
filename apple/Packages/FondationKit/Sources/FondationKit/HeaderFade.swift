import SwiftUI

/// The page passes under the round buttons and fades out: opaque at the top of the screen, dense behind the
/// buttons, clear a little below them. The same steps as the header of the iPhone pages (MobileHeaderFade).
/// Lay it over the bar, `tail` points longer than the bar.
struct HeaderFade: View {
    static let tail: CGFloat = 36
    let ground: Color

    var body: some View {
        GeometryReader { room in
            let end = max(0, room.size.height - Self.tail) / max(room.size.height, 1)
            LinearGradient(stops: [.init(color: ground, location: 0),
                                   .init(color: ground.opacity(0.94), location: end * 0.55),
                                   .init(color: ground.opacity(0.78), location: end),
                                   .init(color: ground.opacity(0.3), location: end + (1 - end) * 0.5),
                                   .init(color: ground.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
