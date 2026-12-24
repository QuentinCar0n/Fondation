@testable import FondationKit
import Testing

/// Text typed while a dictation runs is never wiped (#16).
struct DictationFieldTests {
    @Test func theWordsOfATakeReplaceThemselves() {
        var f = DictationField("Hello")
        var field = f.write("this is", over: "Hello")
        #expect(field == "Hello this is")
        field = f.write("This is a test.", over: field)
        #expect(field == "Hello This is a test.")
        #expect(f.discard(from: field) == "Hello")
    }

    @Test func textTypedBeforeTheFirstWordStays() {
        var f = DictationField("")
        #expect(f.write("spoken", over: "typed since") == "typed since spoken")
    }

    @Test func textTypedAfterTheLiveWordsStaysAfterThem() {
        var f = DictationField("")
        let field = f.write("send it", over: "") + " (tomorrow)"
        #expect(f.write("Send it now.", over: field) == "Send it now. (tomorrow)")
    }

    @Test func textChangedBeforeTheLiveWordsStays() {
        var f = DictationField("Helo")
        _ = f.write("my friend", over: "Helo")
        #expect(f.write("my friends", over: "Hello my friend") == "Hello my friends")
    }

    /// A word corrected inside the live text: the corrected words stay, only the new ones come after.
    @Test func aCorrectionInsideTheLiveWordsStays() {
        var f = DictationField("")
        _ = f.write("call Jon", over: "")
        #expect(f.write("Call Jon today at noon", over: "call John") == "call John today at noon")
    }

    @Test func aLiveWordMadeLongerIsACorrection() {
        var f = DictationField("")
        _ = f.write("call Jon", over: "")
        #expect(f.write("Call Jon today", over: "call Jones") == "call Jones today")
    }

    @Test func anEmptiedFieldDoesNotGetTheOldWordsBack() {
        var f = DictationField("")
        _ = f.write("wrong start", over: "")
        #expect(f.write("wrong start again", over: "") == "again")
    }

    @Test func aFieldOnlyTypedInTakesTheFinalWordsAtItsEnd() {
        var f = DictationField("a ")
        #expect(f.write("", over: "a ") == "a ")
        #expect(f.write("final", over: "a b") == "a b final")
    }
}
