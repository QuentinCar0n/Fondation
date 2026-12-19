import FondationKit
import SwiftUI
import UIKit

// [bots] The solid surfaces of the data visual language on the bot pages of the iPhone (Wave 2 of
// docs/design/2026-12-19-bots-review.md): grouped page, white (or #1C1C1E) cards with a hairline,
// the same layers as Today and Journal. Dynamic colours, so they follow light and dark at once.

enum MobileBotSurface {
    static var page: Color { dynamic(DataSurface.pageHex) }
    static var card: Color { dynamic(DataSurface.cardHex) }
    static var inset: Color { dynamic(DataSurface.insetHex) }

    private static func dynamic(_ hex: @escaping (ColorScheme) -> UInt32) -> Color {
        Color(UIColor { tc in
            let v = hex(tc.userInterfaceStyle == .dark ? .dark : .light)
            return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
}

extension View {
    /// A bot settings page: grouped page behind, solid cards for its `MSSection`s.
    func mobileBotSettingsSurface() -> some View {
        environment(\.msCardFill, MobileBotSurface.card)
            .environment(\.msPageFill, MobileBotSurface.page)
            .background(MobileBotSurface.page.ignoresSafeArea())
    }
}
