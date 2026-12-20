import SwiftUI
import Testing
@testable import FondationKit

@Suite struct FondationThemeTests {
    @Test func legacyDefaultIDReadsAsFondation() {
        #expect(FondationThemeID(rawValue: "t3") == .fondation)
        #expect(FondationThemeID(rawValue: "fondation") == .fondation)
        #expect(FondationThemeID(rawValue: "nope") == nil)
    }

    @Test func defaultThemeKeepsHistoricTokens() {
        let store = FondationThemeStore(defaults: UserDefaults(suiteName: "theme-tests-\(UUID())")!)
        #expect(store.theme == .fondation)
        #expect(store.palette(.dark) == nil)
        #expect(store.palette(.light) == nil)
    }

    @Test func claudeAndCodexHaveBothVariants() {
        let store = FondationThemeStore(defaults: UserDefaults(suiteName: "theme-tests-\(UUID())")!)
        store.theme = .claude
        #expect(store.palette(.dark)?.canvas == 0x262624)
        #expect(store.palette(.light)?.canvas == 0xFAF9F5)
        #expect(store.palette(.dark)?.accent == 0xD97757)
        store.theme = .codex
        #expect(store.palette(.dark)?.accent == 0xFFFFFF)
        store.codexGreen = true
        #expect(store.palette(.dark)?.accent == ThemePalette.codexGreen)
    }

    @Test func syncPayloadRoundTrips() {
        let a = FondationThemeStore(defaults: UserDefaults(suiteName: "theme-tests-\(UUID())")!)
        a.theme = .claude
        a.claudeSerif = false
        let b = FondationThemeStore(defaults: UserDefaults(suiteName: "theme-tests-\(UUID())")!)
        b.apply(a.encoded())
        #expect(b.theme == .claude)
        #expect(b.claudeSerif == false)
        b.apply(Data("{\"theme\":\"unknown\"}".utf8))
        #expect(b.theme == .claude)
    }
}
