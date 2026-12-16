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
        #expect(StopHotkey.parse("cmd+escape")?.keyCode == UInt32(kVK_Escape))
        #expect(StopHotkey.parse("ctrl+space")?.keyCode == UInt32(kVK_Space))
    }

    @Test func specIsNormalizedAndRoundTrips() {
        let h = StopHotkey.parse("cmd+shift+ctrl+option+1")
        #expect(h?.spec == "ctrl+option+shift+cmd+1")
        #expect(StopHotkey.parse(h?.spec ?? "") == h)
        #expect(StopHotkey.parse(StopHotkey.defaultValue)?.spec == StopHotkey.defaultValue)
    }

    @Test func displayUsesMacGlyphs() {
        #expect(StopHotkey.parse(StopHotkey.defaultValue)?.display == "⌃⌥⌘.")
        #expect(StopHotkey.parse("shift+cmd+k")?.display == "⇧⌘K")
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
        #expect(StopHotkey.fromKV(Data("\"cmd+shift+s\"".utf8))?.spec == "shift+cmd+s")
        #expect(StopHotkey.fromKV(Data("42".utf8))?.spec == StopHotkey.defaultValue)
        #expect(StopHotkey.fromKV(Data("\"nonsense\"".utf8)) == nil)
    }
}
#endif
