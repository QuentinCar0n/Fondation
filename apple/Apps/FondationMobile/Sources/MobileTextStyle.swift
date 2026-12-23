import FondationKit
import SwiftUI

/// Font, Monospace font, Code font size and Render math (Settings > Appearance) applied to the app:
/// the font design to every text that does not pick its own, the reply text style to the Markdown view
/// of the timeline (`markdownTextStyle`), and the monospace font to `Font.scaled(design: .monospaced)`.
enum MobileTextStyle {
    /// Monospace font chosen in Settings, nil for SF Mono. Read by `Font.scaled`; written on the main
    /// actor only, when the root applies the settings.
    nonisolated(unsafe) private(set) static var monoName: String?

    @MainActor static func update(_ style: MarkdownTextStyle) {
        if monoName != style.monoName { monoName = style.monoName }
    }
}

private struct MobileTextStyleModifier: ViewModifier {
    @AppStorage(MobilePref.font.key) private var font = "system"
    @AppStorage(MobilePref.monoFont.key) private var monoFont = "system"
    @AppStorage(MobilePref.renderMath.key) private var renderMath = true
    @AppStorage(MobilePref.codeCustomSize.key) private var codeCustom = false
    @AppStorage(MobilePref.codeFontSize.key) private var codeSize = MobilePref.defaultCodeFontSize

    private var style: MarkdownTextStyle {
        MobilePref.textStyle(font: font, monoFont: monoFont, codeCustomSize: codeCustom, codeFontSize: codeSize,
                             renderMath: renderMath)
    }

    func body(content: Content) -> some View {
        let style = self.style
        MobileTextStyle.update(style)
        return content
            // Nil for the system font: `.default` also replaces the monospaced design of code.
            .fontDesign(style.design == .system ? nil : style.fontDesign)
            .environment(\.markdownTextStyle, style)
    }
}

extension View {
    /// Applies the text settings of Settings > Appearance below this view.
    func mobileTextStyle() -> some View { modifier(MobileTextStyleModifier()) }
}
