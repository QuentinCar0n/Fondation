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

    /// The engine changed the number of words before the correction: the next word is not dropped with them (#18).
    @Test func wordsJoinedByTheEngineSinceDoNotHideTheNextOne() {
        var f = DictationField("")
        var field = f.write("call me to day", over: "")
        field = f.write("Call me today at noon.", over: field.replacingOccurrences(of: "call me", with: "Ring me"))
        #expect(field == "Ring me to day at noon.")
        field = f.write("Call me today at noon, please.", over: field)
        #expect(field == "Ring me to day at noon, please.")
    }

    @Test func wordsSplitByTheEngineSinceAreNotShownTwice() {
        #expect(DictationField.rest(of: "I can not go today", after: "I cannot go") == "today")
        #expect(DictationField.rest(of: "They are there today", after: "they are their") == "today")
        #expect(DictationField.rest(of: "hello world again", after: "hello wor") == "again")
        #expect(DictationField.rest(of: "yes yes yes", after: "yes yes") == "yes")
        #expect(DictationField.rest(of: "one", after: "one two three").isEmpty)
        #expect(DictationField.rest(of: "one two", after: "") == "one two")
    }

    /// Words only the final text has: shown, even if one word comes twice.
    @Test func wordsTheLiveTextMissedAreShown() {
        let rest = DictationField.rest(of: "alpha beta one two three gamma delta", after: "alpha beta gamma")
        #expect(rest.hasPrefix("one two three"))
        #expect(rest.hasSuffix("delta"))
    }

    @Test func aLongTakeIsCompared() {
        let live = (0..<600).map { "word\($0)" }
        var final = live
        final[3] = "Other,"; final.remove(at: 200); final.insert("extra", at: 400)
        #expect(DictationField.rest(of: (final + ["the", "end."]).joined(separator: " "), after: live.joined(separator: " ")) == "the end.")
    }

    @Test func twoCorrectionsInOneTake() {
        var f = DictationField("")
        _ = f.write("a b", over: "")
        #expect(f.write("a b c d", over: "A b") == "A b c d")
        #expect(f.write("a b c d e", over: "A b c D") == "A b c D e")
    }

    /// The words of another take come while this one runs: before its words, and they stay when it goes on (#18).
    @Test func recoveredWordsStayWhileTheTakeGoesOn() {
        var f = DictationField("First.")
        var field = f.write("third", over: "First.")
        field = f.change(field) { $0 + " Second." }
        #expect(field == "First. Second. third")
        field = f.write("Third. (end)", over: field)
        #expect(field == "First. Second. Third. (end)")
        #expect(f.discard(from: field) == "First. Second.")
    }

    @Test func recoveredWordsDoNotBringCorrectedOnesBack() {
        var f = DictationField()
        _ = f.write("hello wor", over: "")
        #expect(f.change("Hi there") { "First. " + $0 } == "First. Hi there")
    }

    @Test func discardLeavesOneSpaceBetweenWhatThePersonTyped() {
        var f = DictationField("Before ")
        let field = f.write("words", over: "Before ")
        #expect(f.discard(from: field + " after") == "Before after")
        #expect(f.write("other words", over: "Before after") == "Before other words after") // the take comes back at its place
    }

    @Test func aFieldOnlyTypedInTakesTheFinalWordsAtItsEnd() {
        var f = DictationField("a ")
        #expect(f.write("", over: "a ") == "a ")
        #expect(f.write("final", over: "a b") == "a b final")
    }
}
