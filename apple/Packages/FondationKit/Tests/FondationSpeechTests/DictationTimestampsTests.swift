import Testing
@testable import FondationSpeech

/// "Make issues" copy of a take (#19): `[mm:ss]` markers every 30 s, never in the draft text.
struct DictationTimestampsTests {
    @Test func markersOpenEachWindowWithWords() {
        let pieces = [TimedWord(text: "The login button", start: 1, end: 3),
                      TimedWord(text: "does nothing.", start: 4, end: 6),
                      TimedWord(text: "Settings crash", start: 65, end: 67),   // nothing said from 0:30 to 1:00
                      TimedWord(text: "on open.", start: 70, end: 72),
                      TimedWord(text: "  ", start: 95, end: 96)]                  // blank piece: no marker
        #expect(DictationTimestamps.annotate(pieces) == "[00:00] The login button does nothing. [01:00] Settings crash on open.")
    }

    @Test func liveWordsAreGroupedAndCleanedPerWindow() {
        let words = [TimedWord(text: "first", start: 2, end: 2.4), TimedWord(text: "bug", start: 2.5, end: 2.8),
                     TimedWord(text: "second", start: 31, end: 31.5), TimedWord(text: "bug", start: 31.6, end: 32)]
        let groups = DictationTimestamps.windows(words) { $0.uppercased() }
        #expect(groups.map(\.text) == ["FIRST BUG", "SECOND BUG"])
        #expect(DictationTimestamps.annotate(groups) == "[00:00] FIRST BUG [00:30] SECOND BUG")
    }

    @Test func longRecordingsKeepMinutes() {
        #expect(DictationTimestamps.marker(0) == "[00:00]")
        #expect(DictationTimestamps.marker(754.9) == "[12:34]")
    }

    @Test func promptAsksForDraftsFirst() {
        let p = DictationTimestamps.makeIssuesPrompt("[00:00] It crashes.")
        #expect(p.contains("one per problem"))
        #expect(p.contains("drafts first"))
        #expect(p.hasSuffix("[00:00] It crashes."))
    }
}
