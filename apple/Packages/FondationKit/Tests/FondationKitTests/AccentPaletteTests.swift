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
