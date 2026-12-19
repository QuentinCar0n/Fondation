import Foundation
import Testing
@testable import FondationKit

@Suite struct AccentPaletteTests {
    @Test func legacyIDsResolveToClosestPalette() {
        #expect(AccentPalette.resolve("iris")?.id == "amethyst")
        #expect(AccentPalette.resolve("t3code")?.id == "indigo")
        #expect(AccentPalette.resolve("fondation")?.id == "indigo")
        #expect(AccentPalette.resolve("t3chat")?.id == "rose")
        #expect(AccentPalette.resolve("chat")?.id == "rose")
        #expect(AccentPalette.resolve("grove")?.id == "sage")
        #expect(AccentPalette.resolve("ocean")?.id == "tide")
        #expect(AccentPalette.resolve("ember")?.id == "clay")
        #expect(AccentPalette.resolve("custom:Mine") == nil)
    }

    /// WCAG AA : accent lisible sur les fonds (texte 4.5:1) et texte posé sur l'accent (4.5:1).
    @Test func everyPaletteMeetsWCAGAA() {
        for p in AccentPalette.all {
            #expect(AccentMath.contrast(p.light, 0xFFFFFF) >= 4.5, "\(p.name) light on white")
            #expect(AccentMath.contrast(p.light, 0xF7F7F7) >= 4.5, "\(p.name) light on sidebar")
            #expect(AccentMath.contrast(p.dark, 0x0A0A0A) >= 4.5, "\(p.name) dark on canvas")
            #expect(AccentMath.contrast(p.dark, 0x262624) >= 4.5, "\(p.name) dark on Claude canvas")
            #expect(AccentMath.contrast(p.onAccent(dark: false), p.light) >= 4.5, "\(p.name) text on light accent")
            #expect(AccentMath.contrast(p.onAccent(dark: true), p.dark) >= 4.5, "\(p.name) text on dark accent")
        }
    }

    /// Every theme's label on its accent reaches 4.5:1 once read through `readableOn` (the label
    /// colour of T3.onAccent and of every accent-filled button), light and dark.
    @Test func everyThemeLabelOnAccentMeetsWCAGAA() {
        let themes: [(String, ThemePalette)] = [
            ("claude dark", .claudeDark), ("claude light", .claudeLight), ("codex dark", .codexDark),
            ("codex light", .codexLight), ("t3 dark", .t3Dark), ("t3 light", .t3Light),
        ]
        for (name, p) in themes {
            let label = AccentMath.readableOn(p.accent, preferred: p.onAccent)
            #expect(AccentMath.contrast(label, p.accent) >= 4.5, "\(name)")
        }
        let green = AccentMath.readableOn(ThemePalette.codexGreen, preferred: 0xFFFFFF)
        #expect(AccentMath.contrast(green, ThemePalette.codexGreen) >= 4.5, "codex green")
        // Dark-mode indigo #8EA5FD took white at 2.3:1: it now takes ink.
        #expect(AccentMath.readableOn(0x8EA5FD, preferred: 0xFFFFFF) == AccentMath.ink)
        // A readable theme colour is kept.
        #expect(AccentMath.readableOn(0x4353D6, preferred: 0xFFFFFF) == 0xFFFFFF)
    }

    @Test func storeReadsSelectionAndHalves() {
        let suite = "accent.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        d.set("iris", forKey: AccentStore.baseKey)
        let store = AccentStore(defaults: d)
        #expect(store.lightAccent == AccentPalette.amethyst.light)
        #expect(store.darkAccent == AccentPalette.amethyst.dark)
        d.set("ocean", forKey: AccentStore.darkKey)
        store.reload()
        #expect(store.lightAccent == AccentPalette.amethyst.light)
        #expect(store.darkAccent == AccentPalette.tide.dark)
    }

    @Test func mixIsLinear() {
        #expect(AccentMath.mix(0x000000, 0xFFFFFF, 0) == 0x000000)
        #expect(AccentMath.mix(0x000000, 0xFFFFFF, 1) == 0xFFFFFF)
        #expect(AccentMath.mix(0x000000, 0xFFFFFF, 0.5) == 0x808080)
    }
}
