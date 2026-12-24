import FondationSpeech
import Foundation

// Saved dictations (#18): which ones the composer offers, and the draft that gets the words a retry finds.

extension DictationDraftTakes {
    /// The draft or the message that holds this take has all its words: added again, they would show twice.
    public func holdsAll(of take: DictationRecording) -> Bool {
        guard ids.contains(take.id), take.missingPieces.isEmpty else { return false }
        // A retry can find the last words and the app end before the draft gets them.
        return take.state != .transcribed || (take.deliveredAt ?? .distantPast) >= (take.transcribedAt ?? .distantPast)
    }

    /// The takes that need the person, oldest first: their words are in no draft, or the draft misses some. Not those on
    /// their way to the host, nor `current`, the take in progress, nor a take where nothing was heard.
    public func toOffer(except current: UUID? = nil) -> [DictationRecording] {
        let away = onTheirWay
        return journal.pending().filter {
            $0.id != current && $0.seconds > 0.3 && !$0.heardNothing && !away.contains($0.id) && !holdsAll(of: $0)
        }
    }

    /// The draft that gets the words found: the one that holds the take, else the one it was made for. Nothing can join
    /// a message that left.
    public func draftKey(of take: DictationRecording) -> String? {
        guard !onTheirWay.contains(take.id) else { return take.originKey }
        return held.first { $0.value.contains(take.id) }?.key ?? take.originKey
    }

    /// The chat of a take no longer exists: this app does not know it, and its host says so. In doubt it exists (settled,
    /// not loaded yet, no answer).
    public nonisolated static func chatIsGone(known: Bool, status: Int, body: String) -> Bool {
        !known && status == 404 && body.contains("thread not found") // every error of this route is a 404
    }
}

extension ComposerDraftStore {
    /// The field that shows the draft `key` went from `old` to `new`: true when the person cleared it, and the audio of
    /// its words can go. Sent, put aside, or replaced by the text of another draft (a chat change, a queued edit that
    /// closes), a text took its own takes along, and `key` holds nothing here any more. A text of blanks is no draft
    /// (`hasContent`): the audio goes with the last word, whatever is left around it.
    public func wasCleared(_ key: String, from old: String, to new: String) -> Bool {
        func blank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }
        return blank(new) && !blank(old) && draft(key).map { !blank($0.text) } == true
    }
}
