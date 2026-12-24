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

    #if os(macOS)
    /// Health, the bots and the Welcome window use system styles, which macOS keeps at one size (#21).
    @Test func theSystemStylesFollowTheMacSetting() {
        func font(_ f: TextFont, _ scale: CGFloat) -> Font {
            f.font(monoName: nil) { size, _ in TextGrowth.points(size, macScale: scale) }
        }
        #expect(font(.style(.body), 1) == .system(size: 13, weight: .regular))
        #expect(font(.style(.body), 1.25) == .system(size: 16.5, weight: .regular))
        #expect(font(.style(.footnote), 1.25) == .system(size: 12.5, weight: .regular))
        #expect(font(.style(.headline), 1.25) == .system(size: 16.5, weight: .bold))
        #expect(font(.style(.title2, weight: .semibold), 1.25) == .system(size: 21.5, weight: .semibold))
        #expect(font(DataType.caption, 1.25) != font(DataType.caption, 1))
    }

    /// "Add account", the size picker, Cancel: 13 points at the default Text size, as the system draws
    /// them, and as large as the text beside them at the others (#21).
    @Test func theNativeControlsFollowTheMacSetting() {
        for size in [ControlSize.mini, .small, .regular, .large] {
            #expect(ControlTextSize.points(size, scale: 1) == nil)
        }
        #expect(ControlTextSize.points(.regular, scale: 1.25) == TextGrowth.points(13, macScale: 1.25))
        #expect(ControlTextSize.points(.large, scale: 1.25) == 16.5)
        #expect(ControlTextSize.points(.small, scale: 1.25) == 14)
        #expect(ControlTextSize.points(.small, scale: 0.75) == 10)
    }

    /// A menu opened at another Text size, then at the default one again.
    @Test func theMenusFollowTheMacSettingAndGoBack() {
        let menu = NSMenu()
        let usual = menu.font.pointSize
        MenuTextSize.apply(to: menu, scale: 1)
        #expect(menu.font.pointSize == usual)
        MenuTextSize.apply(to: menu, scale: 1.25)
        MenuTextSize.apply(to: menu, scale: 1.25) // opened twice, grown once
        #expect(menu.font.pointSize == TextGrowth.points(usual, macScale: 1.25))
        MenuTextSize.apply(to: menu, scale: 1)
        #expect(menu.font.pointSize == usual)
    }

    /// As the native segmented control: equal segments, or each its own width when they do not fit.
    @Test func theSegmentsShareTheWidthOfTheWidestWhenTheyFit() {
        #expect(SegmentWidths.fit([53, 85, 89], in: nil) == [89, 89, 89])
        #expect(SegmentWidths.fit([53, 85, 89], in: 267) == [89, 89, 89])
        #expect(SegmentWidths.fit([128, 158], in: 280) == [128, 158])
        #expect(SegmentWidths.fit([], in: 100).isEmpty)
    }

    @Test func theArrowKeysStopAtTheEndsOfTheSegments() {
        #expect(SegmentWidths.neighbour(of: "b", in: ["a", "b", "c"], step: 1) == "c")
        #expect(SegmentWidths.neighbour(of: "a", in: ["a", "b", "c"], step: -1) == nil)
        #expect(SegmentWidths.neighbour(of: "c", in: ["a", "b", "c"], step: 1) == nil)
        #expect(SegmentWidths.neighbour(of: "x", in: ["a", "b", "c"], step: 1) == nil)
    }

    /// The sizes in the table are those of the system, so nothing jumps when the setting leaves its default.
    @Test func theControlSizesAreThoseOfTheSystem() {
        let sizes: [(ControlSize, NSControl.ControlSize)] = [(.mini, .mini), (.small, .small), (.regular, .regular), (.large, .large)]
        for (size, native) in sizes {
            #expect(ControlTextSize.points(size) == NSFont.systemFontSize(for: native), "\(size)")
        }
    }

    /// The table of sizes is the one macOS draws, so nothing moves at the default Text size.
    @Test func theStyleSizesAreThoseOfTheSystem() {
        let styles: [(Font.TextStyle, NSFont.TextStyle)] = [
            (.largeTitle, .largeTitle), (.title, .title1), (.title2, .title2), (.title3, .title3), (.headline, .headline),
            (.subheadline, .subheadline), (.body, .body), (.callout, .callout), (.footnote, .footnote),
            (.caption, .caption1), (.caption2, .caption2),
        ]
        for (style, native) in styles {
            #expect(TextGrowth.macSize(style) == NSFont.preferredFont(forTextStyle: native).pointSize, "\(style)")
        }
    }
    #endif

    /// One value for the replies and your own messages, on the iPhone, the iPad and the Mac (#21).
    @Test func messagesHaveMoreSpaceThanBefore() {
        #expect(ReadingMetrics.lineSpacing == 0.5)
        #expect(ReadingMetrics.timelineGap == 24)
        // Two messages stay further apart than two lines of one message.
        #expect(ReadingMetrics.timelineGap > ReadingMetrics.mobileMessage * ReadingMetrics.lineSpacing)
    }

    @Test func sidebarTitlesTakeTwoLinesAtALargeTextSize() {
        var fonts = AppFonts()
        #expect(!fonts.wrapsListTitles)
        fonts.textSize = 18
        #expect(fonts.wrapsListTitles)
    }

    #if os(macOS)
    @Test func repliesTakeTheSharedLineSpacing() throws {
        let text = MarkdownInlineAttributed.make("Two lines", size: 20)
        let style = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.lineSpacing == 20 * ReadingMetrics.lineSpacing)
    }
    #endif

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
