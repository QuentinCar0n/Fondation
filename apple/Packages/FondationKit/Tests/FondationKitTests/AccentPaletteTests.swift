import Foundation
import Testing
@testable import FondationKit
import FondationWidgetCore

@Suite struct AccentPaletteTests {
    /// Issue #6: Retry on the failure row must stand out from the page in light and dark, whatever
    /// the accent (a near-black accent on the dark page was almost invisible).
    @Test func retryFillStandsOutFromThePageInLightAndDark() {
        let accents: [UInt32] = [0x6B000F, 0x0E0E10, 0x1F1F22, 0xFFFFFF, 0xF2F2F7, 0x4F46E5, 0xDB2777, 0x05980C]
            + AccentPalette.all.flatMap { [$0.dark, $0.light] }
        for dark in [true, false] {
            let page = AccentMath.pageBackground(dark: dark)
            for accent in accents {
                let fill = AccentMath.controlFill(accent, on: page)
                #expect(AccentMath.contrast(fill, page) >= 3, "accent \(String(accent, radix: 16)) dark=\(dark)")
                #expect(AccentMath.contrast(AccentMath.bestOn(fill), fill) >= 4.5, "label on \(String(fill, radix: 16))")
                // "Details" next to Retry is text on the page.
                #expect(AccentMath.contrast(AccentMath.readableOn(page, preferred: accent), page) >= 4.5, "details \(String(accent, radix: 16)) dark=\(dark)")
            }
        }
        // A readable accent is kept as is.
        #expect(AccentMath.controlFill(0x4F46E5, on: 0xFFFFFF) == 0x4F46E5)
    }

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
    /// colour.onAccent and of every accent-filled button), light and dark.
    @Test func everyThemeLabelOnAccentMeetsWCAGAA() {
        let themes: [(String, ThemePalette)] = [
            ("claude dark", .claudeDark), ("claude light", .claudeLight), ("codex dark", .codexDark),
            ("codex light", .codexLight), ("fondation dark", .fondationDark), ("fondation light", .fondationLight),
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

    /// fProminentButton(fill:) fills: plan approve terracotta, browser takeover orange, drive coral.
    /// The label picked by contrast reaches AA on each (white is near 3:1 on all three).
    @Test func fixedFillButtonsPickAReadableLabel() {
        for fill: UInt32 in [0xD97757, 0xFF9500, 0xED734A] {
            #expect(AccentMath.contrast(AccentMath.bestOn(fill), fill) >= 4.5, "\(String(fill, radix: 16))")
        }
    }

    /// The Live Activity Allow button: amber fill, white label in light, ink in dark.
    @Test func needsYouButtonLabelMeetsWCAGAA() {
        #expect(AccentMath.contrast(FStatus.onNeedsYouHexLight, FStatus.needsYouHexLight) >= 4.5)
        #expect(AccentMath.contrast(FStatus.onNeedsYouHexDark, FStatus.needsYouHexDark) >= 4.5)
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
