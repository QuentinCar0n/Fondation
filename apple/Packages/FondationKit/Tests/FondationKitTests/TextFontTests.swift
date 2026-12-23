import SwiftUI
import Testing
@testable import FondationKit
#if canImport(UIKit)
import UIKit
#endif

/// Sizes follow the person's text size, and nothing moves at the default one.
@MainActor struct TextFontTests {
    @Test func theDefaultTextSizeChangesNothing() {
        for size in [9, 10.5, 12.5, 13, 17, 28] as [CGFloat] {
            #expect(TextGrowth.points(size, macScale: 1) == size)
        }
        #expect(AppFonts().textScale == 1)
    }

    @Test func theMacSettingScalesEverySize() {
        var fonts = AppFonts()
        fonts.textSize = 20
        #expect(TextGrowth.points(12, macScale: fonts.textScale) == 15)
        #expect(TextGrowth.points(13, macScale: fonts.textScale) == 16.5)
        fonts.textSize = 12
        #expect(TextGrowth.points(16, macScale: fonts.textScale) == 12)
    }

    @Test func smallTextStaysReadableOnTheMac() {
        #expect(TextGrowth.points(11, macScale: 0.75) == 10)
        // A 9 pt chevron is not made bigger by a smaller text size.
        #expect(TextGrowth.points(9, macScale: 0.75) == 9)
    }

    #if canImport(UIKit)
    @Test func textGrowsToTheLargestSizeAndGlyphsStop() {
        let largest = UIContentSizeCategory.accessibilityExtraExtraExtraLarge
        #expect(TextGrowth.points(17, category: .large) == 17)
        #expect(TextGrowth.points(17, category: largest) > 17 * 2.5)
        #expect(TextGrowth.points(17, growth: .glyph, category: largest) == 17 * TextGrowth.glyphLimit)
        // A title stays larger than the text under it, without filling the screen.
        #expect(TextGrowth.points(28, category: largest) > TextGrowth.points(17, category: largest))
        #expect(TextGrowth.points(34, category: largest) < 34 * 2)
    }
    #endif
}
