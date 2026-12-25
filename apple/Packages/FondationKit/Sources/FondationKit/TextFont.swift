import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// A font given by its size at the default text size. It follows the person's text size:
/// Dynamic Type on the iPhone and iPad (up to the largest accessibility size, or the limit set by
/// `.dynamicTypeSize(...)`), Settings > Appearance > Text size on the Mac.
///
/// Use `.textFont(13)` instead of `.font(.system(size: 13))`: a size written with `.system(size:)`
/// never grows. `scripts/check-text-sizes.sh` refuses new ones.
public struct TextFont: Equatable, Sendable {
    public enum Growth: Sendable {
        /// Text a person reads: no limit.
        case text
        /// A symbol or initials drawn in a box of a fixed size: stops before it leaves the box.
        case glyph
    }

    private enum Kind: Equatable, Sendable {
        case size(CGFloat, Font.Weight, Font.Design?)
        case style(Font.TextStyle, Font.Weight?, Font.Design?)
        case native(Font)
    }

    private let kind: Kind
    private let growth: Growth
    private var tabularDigits = false

    public init(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design? = nil, growth: Growth = .text) {
        kind = .size(size, weight, design)
        self.growth = growth
    }

    private init(kind: Kind, growth: Growth = .text) {
        self.kind = kind
        self.growth = growth
    }

    /// Same as `init`, for a choice between two fonts: `.textFont(large ? .scaled(15) : .scaled(13))`.
    public static func scaled(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design? = nil) -> TextFont {
        TextFont(size, weight: weight, design: design)
    }

    /// A system text style that follows the person's text size on every platform: as the system draws it
    /// on the iPhone and iPad, scaled by the Text size setting on the Mac, where the system styles stay
    /// at one size.
    public static func style(_ style: Font.TextStyle, weight: Font.Weight? = nil, design: Font.Design? = nil) -> TextFont {
        TextFont(kind: .style(style, weight, design))
    }

    /// The size of a system text style for a symbol in a filled shape: stops before it leaves the shape.
    static func glyph(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> TextFont {
        TextFont(kind: .style(style, weight, nil), growth: .glyph)
    }

    /// Digits of one width, so a changing value never jitters.
    public func monospacedDigit() -> TextFont {
        var f = self
        f.tabularDigits = true
        return f
    }

    /// A font that already follows the text size.
    public static func native(_ font: Font) -> TextFont { TextFont(kind: .native(font)) }

    /// `points` maps the size at the default text size to the size on screen.
    func font(monoName: String?, points: (CGFloat, Growth) -> CGFloat) -> Font {
        let font = plainFont(monoName: monoName, points: points)
        return tabularDigits ? font.monospacedDigit() : font
    }

    private func plainFont(monoName: String?, points: (CGFloat, Growth) -> CGFloat) -> Font {
        switch kind {
        case .native(let font): return font
        case .style(let style, let weight, let design):
            #if os(macOS)
            return .system(size: points(TextGrowth.macSize(style), growth), weight: weight ?? (style == .headline ? .bold : .regular), design: design)
            #else
            if growth == .glyph {
                return .system(size: points(TextGrowth.iosSize(style), growth), weight: weight ?? (style == .headline ? .semibold : .regular), design: design)
            }
            return .system(style, design: design, weight: weight)
            #endif
        case .size(let size, let weight, let design):
            let grown = points(size, growth)
            if design == .monospaced, let monoName { return .custom(monoName, fixedSize: grown).weight(weight) }
            return .system(size: grown, weight: weight, design: design)
        }
    }
}

/// How a size grows with the person's text size.
public enum TextGrowth {
    /// A glyph in a fixed box stops here.
    static let glyphLimit: CGFloat = 1.4

    #if canImport(UIKit)
    /// Large titles grow less than body text, as the system text styles do: at the largest size a
    /// 34 pt title is 60 pt, and a 17 pt body 53 pt.
    static func style(for size: CGFloat) -> UIFont.TextStyle {
        switch size {
        case 31...: .largeTitle
        case 25..<31: .title1
        case 21..<25: .title2
        case 19..<21: .title3
        default: .body
        }
    }

    /// `category` nil: the text size of the app.
    public static func points(_ size: CGFloat, growth: TextFont.Growth = .text, category: UIContentSizeCategory? = nil) -> CGFloat {
        let traits = category.map { UITraitCollection(preferredContentSizeCategory: $0) }
        let grown = max(UIFontMetrics(forTextStyle: style(for: size)).scaledValue(for: size, compatibleWith: traits), size * 0.9)
        return growth == .glyph ? min(grown, size * glyphLimit) : grown
    }
    #endif

    /// Points of a system text style on the Mac, the same at every setting of the system.
    static func macSize(_ style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 26
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .callout: 12
        case .subheadline: 11
        case .footnote, .caption, .caption2: 10
        default: 13 // headline, body
        }
    }

    /// Points of a system text style on the iPhone and iPad at the default text size.
    static func iosSize(_ style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 34
        case .title: 28
        case .title2: 22
        case .title3: 20
        case .callout: 16
        case .subheadline: 15
        case .footnote: 13
        case .caption: 12
        case .caption2: 11
        default: 17 // headline, body
        }
    }

    /// Mac: `scale` is the Text size setting over its default. Text of 10 pt or more never goes
    /// under 10 pt; smaller text keeps its size.
    public static func points(_ size: CGFloat, macScale scale: CGFloat) -> CGFloat {
        guard scale != 1 else { return size }
        return max((size * scale * 2).rounded() / 2, min(size, 10))
    }
}

private struct TextFontModifier: ViewModifier {
    let font: TextFont
    #if canImport(UIKit)
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.markdownTextStyle) private var textStyle
    #else
    @Environment(\.appFonts) private var appFonts
    #endif

    func body(content: Content) -> some View {
        #if canImport(UIKit)
        let category = UIContentSizeCategory(typeSize)
        content.font(font.font(monoName: textStyle.monoName) { TextGrowth.points($0, growth: $1, category: category) })
        #else
        let scale = appFonts.textScale
        content.font(font.font(monoName: nil) { size, _ in TextGrowth.points(size, macScale: scale) })
        #endif
    }
}

/// Maps a size at the default text size to the size on screen, for what is not a font modifier:
/// Markdown, attributed strings, a height that follows a line of text.
public struct TextPoints: DynamicProperty {
    #if canImport(UIKit)
    @Environment(\.dynamicTypeSize) private var typeSize
    #else
    @Environment(\.appFonts) private var appFonts
    #endif

    public init() {}

    public func callAsFunction(_ size: CGFloat) -> CGFloat {
        #if canImport(UIKit)
        TextGrowth.points(size, category: UIContentSizeCategory(typeSize))
        #else
        TextGrowth.points(size, macScale: appFonts.textScale)
        #endif
    }
}

/// A size that follows the person's text size: `@TextSize private var titleSize: CGFloat = 14`.
@propertyWrapper
public struct TextSize: DynamicProperty {
    private let base: CGFloat
    private var points = TextPoints()

    public init(wrappedValue: CGFloat) { base = wrappedValue }

    public var wrappedValue: CGFloat { points(base) }
}

extension View {
    /// Text or symbols of `size` points at the default text size. Grows with the person's text size.
    public func textFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design? = nil) -> some View {
        modifier(TextFontModifier(font: TextFont(size, weight: weight, design: design)))
    }

    public func textFont(_ font: TextFont) -> some View { modifier(TextFontModifier(font: font)) }

    /// A symbol or initials in a box of a fixed size: grows with the text, and stops before it
    /// leaves the box.
    public func glyphFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design? = nil) -> some View {
        modifier(TextFontModifier(font: TextFont(size, weight: weight, design: design, growth: .glyph)))
    }

    /// Same, at the size of a system text style.
    public func glyphFont(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> some View {
        modifier(TextFontModifier(font: .glyph(style, weight: weight)))
    }

    /// The column of a symbol that grows with the text without a limit: `width` points at the default
    /// text size, wider with the text, so the symbol never reaches the words beside it.
    public func glyphColumn(_ width: CGFloat) -> some View { modifier(GlyphColumn(width: width)) }
}

private struct GlyphColumn: ViewModifier {
    @TextSize var width: CGFloat

    init(width: CGFloat) { _width = TextSize(wrappedValue: width) }

    func body(content: Content) -> some View { content.frame(width: width) }
}

/// What a row does at the accessibility text sizes: lines that wrap instead of ending in "…", and a
/// height that follows them.
private struct WrappingLines: ViewModifier {
    let usual: Int
    let large: Int?
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.lineLimit(typeSize.isAccessibilitySize ? large : usual)
    }
}

private struct TextRowHeight: ViewModifier {
    let height: CGFloat
    let fixed: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        let large = typeSize.isAccessibilitySize
        content
            .padding(.vertical, large ? 10 : 0)
            .frame(height: fixed && !large ? height : nil)
            .frame(minHeight: height)
    }
}

extension View {
    /// `usual` lines at the usual text sizes, `large` at the accessibility ones (nil: as many as needed).
    public func textLines(_ usual: Int, large: Int? = nil) -> some View {
        modifier(WrappingLines(usual: usual, large: large))
    }

    /// Height of a row of text: at least `height`, with room above and below at the accessibility
    /// text sizes. `fixed`: exactly `height` at the usual sizes.
    public func textRow(height: CGFloat, fixed: Bool = false) -> some View {
        modifier(TextRowHeight(height: height, fixed: fixed))
    }
}

/// A bar of menus and buttons that scrolls sideways at the accessibility text sizes instead of
/// being cut at its edge.
struct ScrollsAtLargeText: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        if typeSize.isAccessibilitySize {
            ScrollView(.horizontal) { content }.scrollIndicators(.hidden)
        } else {
            content
        }
    }
}

/// Side by side at the usual text sizes, one under the other at the accessibility ones.
public struct TextStack<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(spacing: CGFloat, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
            : AnyLayout(HStackLayout(spacing: spacing))
        layout { content }
    }
}
