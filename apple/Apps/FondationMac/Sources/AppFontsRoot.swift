import FondationKit
import SwiftUI

/// Settings > Appearance > Text and Typography, read at the window root: the timeline, the composer,
/// diffs and the terminal take `\.appFonts` (FondationKit `AppFonts`), Markdown replies `\.markdownTextStyle`. Each key is watched here so a
/// change in Settings redraws the window at once.
struct AppFontsRoot: ViewModifier {
    @AppStorage(Pref.uiFontSize) private var textSize = 16
    @AppStorage(Pref.monoFontFamily) private var monoFamily = ""
    @AppStorage(Pref.codeFontSize) private var codeSize = 13
    @AppStorage(Pref.separateFonts) private var separate = false
    @AppStorage(Pref.promptFontFamily) private var promptFamily = ""
    @AppStorage(Pref.promptFontSize) private var promptSize = 14
    @AppStorage(Pref.terminalFontFamily) private var terminalFamily = ""
    @AppStorage(Pref.terminalFontSize) private var terminalSize = 12
    @AppStorage(Pref.renderMath) private var renderMath = true

    func body(content: Content) -> some View {
        // The stored values (not the defaults above) decide: a key never set keeps each view's own size.
        let fonts = AppFonts.load()
        _ = (textSize, monoFamily, codeSize, separate, promptFamily, promptSize, terminalFamily, terminalSize, renderMath)
        return content.environment(\.appFonts, fonts).environment(\.markdownTextStyle, fonts.markdownStyle)
    }
}
