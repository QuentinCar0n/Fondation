@testable import FondationKit
import Testing

/// Esc pressed for something else never throws a dictation away (#18).
struct DictationEscapeTests {
    private func esc(_ state: DictationVoiceState = .listening, _ seconds: Double = 3, focused: Bool = true, open: Bool = false) -> DictationEscape {
        DictationEscape.key(state, seconds: seconds, composerFocused: focused, somethingOpen: open)
    }

    @Test func escInTheComposerCancelsAShortTake() {
        #expect(esc() == .discard)
        #expect(esc(.preparing, 0) == .discard)
        #expect(esc(.paused) == .discard)
    }

    @Test func escForSomethingElseLeavesTheTake() {
        #expect(esc(focused: false) == .pass) // the terminal, the find bar, another window
        #expect(esc(open: true) == .pass) // a menu, a popover, a sheet, the palette, the completion list
        #expect(esc(.listening, 60, focused: false) == .pass)
        #expect(esc(.listening, 60, open: true) == .pass)
    }

    @Test func aLongTakeIsThrownAwayOnlyAfterAQuestion() {
        #expect(esc(.listening, DictationEscape.longTake - 0.1) == .discard)
        #expect(esc(.listening, DictationEscape.longTake) == .ask)
        #expect(esc(.paused, 600) == .ask)
        #expect(DictationEscape.cross(seconds: 2) == .discard)
        #expect(DictationEscape.cross(seconds: 45) == .ask)
    }

    /// The words are on their way to the draft: Esc pressed by habit does not take them back.
    @Test func escDoesNothingAfterTheStop() {
        #expect(esc(.transcribing) == .pass)
        #expect(esc(.transcribing, 60) == .pass)
        #expect(esc(.idle) == .pass)
    }
}
