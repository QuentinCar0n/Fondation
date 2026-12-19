#if os(macOS)
import Carbon.HIToolbox
import Testing
@testable import FondationKit

/// Global stop shortcut of the bots (KV `bots.stop_hotkey`), parsed into a Carbon hot key.
struct StopHotkeyTests {
    @Test func parsesDefaultStopHotkey() {
        let h = StopHotkey.parse(StopHotkey.defaultValue)
        #expect(h?.keyCode == UInt32(kVK_ANSI_Period))
        #expect(h?.carbonModifiers == UInt32(controlKey | optionKey | cmdKey))
    }

    @Test func rejectsHotkeyWithoutModifier() { #expect(StopHotkey.parse(".") == nil) }

    @Test func rejectsShiftAsOnlyModifier() { #expect(StopHotkey.parse("shift+a") == nil) }

    /// A global shortcut with one of Control, Option or Command would take an everyday shortcut
    /// (⌘C, ⌘Q, ⌃C) away from every app: two are needed, except on a function key.
    @Test func rejectsSingleModifierOutsideFunctionKeys() {
        #expect(StopHotkey.parse("cmd+c") == nil)
        #expect(StopHotkey.parse("cmd+q") == nil)
        #expect(StopHotkey.parse("ctrl+c") == nil)
        #expect(StopHotkey.parse("option+1") == nil)
        #expect(StopHotkey.parse("shift+cmd+k") == nil)
        #expect(StopHotkey(keyCode: UInt32(kVK_ANSI_W), carbonModifiers: UInt32(cmdKey)) == nil)
        #expect(StopHotkey.parse("ctrl+f5") != nil)
        #expect(StopHotkey.parse("cmd+f12") != nil)
        #expect(StopHotkey.parse("ctrl+cmd+c") != nil)
    }

    @Test func rejectsUnknownKeysAndTokens() {
        #expect(StopHotkey.parse("") == nil)
        #expect(StopHotkey.parse("cmd+") == nil)
        #expect(StopHotkey.parse("cmd+hyper+a") == nil)
        #expect(StopHotkey.parse("cmd+ab") == nil)
        #expect(StopHotkey.parse("cmd+a+b") == nil)
        #expect(StopHotkey.parse("ctrl+cmd") == nil)
    }

    @Test func acceptsAliasesCaseAndSpaces() {
        let h = StopHotkey.parse(" Control + Alt + Command + S ")
        #expect(h?.keyCode == UInt32(kVK_ANSI_S))
        #expect(h?.carbonModifiers == UInt32(controlKey | optionKey | cmdKey))
        #expect(h?.spec == "ctrl+option+cmd+s")
        #expect(StopHotkey.parse("opt+shift+f12")?.keyCode == UInt32(kVK_F12))
        #expect(StopHotkey.parse("ctrl+cmd+escape")?.keyCode == UInt32(kVK_Escape))
        #expect(StopHotkey.parse("ctrl+option+space")?.keyCode == UInt32(kVK_Space))
    }

    @Test func specIsNormalizedAndRoundTrips() {
        let h = StopHotkey.parse("cmd+shift+ctrl+option+1")
        #expect(h?.spec == "ctrl+option+shift+cmd+1")
        #expect(StopHotkey.parse(h?.spec ?? "") == h)
        #expect(StopHotkey.parse(StopHotkey.defaultValue)?.spec == StopHotkey.defaultValue)
    }

    @Test func displayUsesMacGlyphs() {
        #expect(StopHotkey.parse(StopHotkey.defaultValue)?.display == "⌃⌥⌘.")
        #expect(StopHotkey.parse("option+shift+cmd+k")?.display == "⌥⇧⌘K")
        #expect(StopHotkey.parse("ctrl+f5")?.display == "⌃F5")
    }

    @Test func buildsFromRecordedKey() {
        let h = StopHotkey(keyCode: UInt32(kVK_ANSI_Period), carbonModifiers: UInt32(controlKey | optionKey | cmdKey))
        #expect(h?.spec == StopHotkey.defaultValue)
        #expect(StopHotkey(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(shiftKey)) == nil)
        #expect(StopHotkey(keyCode: 0xFFFF, carbonModifiers: UInt32(cmdKey)) == nil)
    }

    @Test func kvValueFallsBackToDefault() {
        #expect(StopHotkey.fromKV(nil)?.spec == StopHotkey.defaultValue)
        #expect(StopHotkey.fromKV(Data("\"cmd+shift+ctrl+s\"".utf8))?.spec == "ctrl+shift+cmd+s")
        #expect(StopHotkey.fromKV(Data("42".utf8))?.spec == StopHotkey.defaultValue)
        #expect(StopHotkey.fromKV(Data("\"nonsense\"".utf8)) == nil)
    }
}
#endif
