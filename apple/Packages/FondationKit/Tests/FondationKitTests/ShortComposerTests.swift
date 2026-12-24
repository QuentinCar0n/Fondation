import Testing
@testable import FondationKit

/// The short bar of a narrow chat on the Mac.
struct ShortComposerTests {
    private func short(_ c: ShortComposer, width: Double = 600, draft: String = "", keepsField: Bool = false, dictating: Bool = false) -> Bool {
        c.isShort(width: width, draft: draft, keepsField: keepsField, dictating: dictating)
    }

    @Test func onlyANarrowColumnWithNothingInTheFieldGetsTheShortBar() {
        let c = ShortComposer()
        #expect(short(c))
        #expect(!short(c, width: 640))
        #expect(!short(c, draft: "two words"))
        #expect(!short(c, keepsField: true))
    }

    /// Without the full field, nothing on screen could stop the take.
    @Test func aDictationKeepsTheFullField() {
        #expect(!short(ShortComposer(), dictating: true))
    }

    @Test func theMicrophoneOpensTheFieldAndStartsOneDictation() {
        var c = ShortComposer()
        c.dictate()
        #expect(!short(c))
        let first = c.takeDictation(), again = c.takeDictation()
        #expect(first)
        #expect(!again, "the field can appear again: the dictation starts once")
        c.changeChat(width: 600)
        #expect(short(c))
    }

    @Test func openingTheFieldByHandStartsNoDictation() {
        var c = ShortComposer()
        c.isOpen = true
        #expect(!short(c))
        let asked = c.takeDictation()
        #expect(!asked)
    }

    @Test func aDictationAskedInOneChatNeverStartsInTheNext() {
        var c = ShortComposer()
        c.dictate()
        c.changeChat(width: 900)
        let asked = c.takeDictation()
        #expect(!asked)
    }
}
