import Foundation
import Testing
@testable import FondationKit

/// Récents du sélecteur de modèle, communs au Mac et à l'iPhone.
@MainActor
struct ModelRecentsTests {
    private func defaults() -> UserDefaults {
        let name = "ModelRecentsTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func pushKeepsOrderWithoutDuplicatesAndCaps() {
        var list: [String] = []
        for id in ["a", "b", "c", "a"] { list = ModelRecents.pushed(id, into: list) }
        #expect(list == ["a", "c", "b"])
        for i in 0..<20 { list = ModelRecents.pushed("m\(i)", into: list) }
        #expect(list.count == ModelRecents.limit)
        #expect(list.first == "m19")
    }

    @Test func visibleSkipsFavoritesAndMissingModels() {
        let r = ModelRecents(defaults: defaults())
        r.record("opencode-acp|azure/kimi-k3")
        r.record("claude-opus-5-5")
        r.record("gone")
        r.record("gpt-6-luna")
        let shown = r.visible(available: ["claude-opus-5-5", "gpt-6-luna", "opencode-acp|azure/kimi-k3"], excluding: ["gpt-6-luna"])
        #expect(shown == ["claude-opus-5-5", "opencode-acp|azure/kimi-k3"])
    }

    @Test func legacyMobileListIsTakenOnce() {
        let d = defaults()
        d.set("x,y", forKey: ModelRecents.legacyMobileKey)
        #expect(ModelRecents(defaults: d).ids == ["x", "y"])
        let r = ModelRecents(defaults: d)
        r.record("z")
        #expect(ModelRecents(defaults: d).ids == ["z", "x", "y"])
    }
}
