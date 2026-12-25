import Foundation

// Pieces of a take (#18). The engines that work on segments can lose some of them (connection cut in the
// middle of a take). The journal keeps, for each segment, its place in the audio and what became of it:
// a retry then sends only the missing segments, and their words go back between the words around them.

/// One segment of a take: where it is in the audio (seconds), and its text.
public struct DictationPiece: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Nothing left to do: text found, or no speech in it.
        case done
        /// No engine answered. Retried without a tap when the connection is back.
        case missing
        /// An engine answered with no words although there was sound: audio kept, retried on request.
        case silent
    }

    public var start: Double
    public var end: Double
    public var text: String
    public var state: State
    /// This text was already given to the draft, when the take ended.
    public var handedOver: Bool

    public init(start: Double, end: Double, text: String = "", state: State, handedOver: Bool = false) {
        self.start = start; self.end = end; self.text = text; self.state = state; self.handedOver = handedOver
    }
}

/// This run of the app. A draft can live in memory only: words given to a draft by an earlier run may be
/// gone with it, so they count as delivered only once the app confirmed they were sent.
enum DictationProcess { static let id = UUID() }

extension DictationRecording {
    /// Segments that no engine has transcribed yet.
    public var missingPieces: [DictationPiece] { (pieces ?? []).filter { $0.state == .missing } }

    /// The words given to the draft are safe: sent, or given by this run of the app.
    var handedTextIsSafe: Bool { sentAt != nil || handedBy == DictationProcess.id }

    /// Tries without a tap before a take waits for the person. The journal counts them, `startAgain` gives them back.
    public static let maxAttempts = 6
    /// A shorter take (seconds) is never tried again without a tap.
    public static let minSeconds = 0.3

    /// Not a failure (#18): its audio is saved, only the connection is missing, and its words come without a tap.
    /// `held`: a draft has its first words.
    public func waitsForConnection(held: Bool = false) -> Bool {
        state == .failed && waits == true && attempts < Self.maxAttempts && seconds > Self.minSeconds && (lastError != "partial" || held || handedTextIsSafe)
    }

    /// Its engine could not be reached while the links of this device held, so no return of a link will tell: seconds
    /// before the next try, longer each time. After the last one (`maxAttempts`) the take waits for the person.
    public static func patience(after attempts: Int) -> TimeInterval { 4 * pow(2, Double(attempts)) }

    /// All the words known for this take, in order.
    public var fullText: String { pieces.map { TranscriptText.join($0.map(\.text)) } ?? text ?? "" }

    /// The words the draft does not have yet. Only these are added after a retry.
    public var textToAdd: String {
        guard let pieces else { return text ?? "" }
        return TranscriptText.join(pieces.filter { !($0.handedOver && handedTextIsSafe) }.map(\.text))
    }
}

extension Array where Element == DictationPiece {
    /// The disk refused the audio after `saved` seconds: the pieces end there, because a later try would find nothing
    /// to read. True when a stretch that nobody transcribed goes with it.
    mutating func cut(at saved: Double) -> Bool {
        var lost = false
        for i in indices where self[i].state != .done && self[i].end > saved {
            if self[i].state == .missing { lost = true }
            if self[i].start < saved { self[i].end = saved } else { self[i].state = .done }
        }
        return lost
    }
}

extension DictationJournal {
    /// The stretches with sound between two moments of a take, as missing pieces: what the live recognizer did
    /// not hear because it stopped early. Read by the minute: a take can be hours long.
    func unheard(_ id: UUID, after start: Double, before end: Double = .infinity) -> [DictationPiece] {
        var chunker = AudioChunker()
        var pieces: [DictationPiece] = []
        func keep(_ chunk: AudioChunk) {
            guard chunk.hasSpeech else { return }
            pieces.append(DictationPiece(start: start + chunk.start, end: start + chunk.end, state: .missing))
        }
        var at = start
        while at < end {
            let audio = samples(id, from: at, to: min(at + 60, end))
            guard !audio.isEmpty else { break }
            for chunk in chunker.append(audio) { keep(chunk) }
            at += 60
        }
        if let last = chunker.flush() { keep(last) }
        return pieces
    }
}

/// Puts the words found by a retry at their place in a draft.
public enum DictationMerge {
    /// `draft` with the words of `take` it does not have yet: next to the nearest words of the same take
    /// that are still in the draft, or at the end when none is left (sent, cleared or rewritten).
    public static func insert(_ take: DictationRecording, into draft: String) -> String {
        // Takes saved before the pieces existed are transcribed again as a whole: the new text replaces the
        // incomplete one.
        if let old = take.replaces, let r = find(old, in: draft, last: true) {
            return draft.replacingCharacters(in: r, with: take.fullText)
        }
        guard let pieces = take.pieces else { return append(take.text ?? "", to: draft) }
        var out = draft
        for i in pieces.indices where !pieces[i].text.isEmpty {
            let p = pieces[i]
            if p.handedOver, take.handedTextIsSafe || find(p.text, in: out, last: true) != nil { continue }
            out = place(i, pieces, in: out)
        }
        return out
    }

    private static func place(_ i: Int, _ pieces: [DictationPiece], in draft: String) -> String {
        for distance in 1..<max(2, pieces.count) {
            if i - distance >= 0, let r = find(pieces[i - distance].text, in: draft, last: true) {
                return insert(pieces[i].text, at: r.upperBound, in: draft)
            }
            if i + distance < pieces.count, let r = find(pieces[i + distance].text, in: draft, last: false) {
                return insert(pieces[i].text, at: r.lowerBound, in: draft)
            }
        }
        return append(pieces[i].text, to: draft)
    }

    private static func append(_ text: String, to draft: String) -> String { insert(text, at: draft.endIndex, in: draft) }

    private static func insert(_ text: String, at index: String.Index, in draft: String) -> String {
        guard !text.isEmpty else { return draft }
        let before = draft[..<index], after = draft[index...]
        let left = before.last.map { $0.isWhitespace ? "" : " " } ?? ""
        let right = after.first.map { $0.isWhitespace ? "" : " " } ?? ""
        return String(before) + left + text + right + String(after)
    }

    /// Range of `text` as whole words, never inside a longer word.
    private static func find(_ text: String, in draft: String, last: Bool) -> Range<String.Index>? {
        guard !text.isEmpty else { return nil }
        func inWord(_ c: Character?) -> Bool { c.map { $0.isLetter || $0.isNumber } ?? false }
        var from = draft.startIndex, found: Range<String.Index>?
        while let r = draft.range(of: text, range: from..<draft.endIndex) {
            let cutsBefore = inWord(text.first) && r.lowerBound > draft.startIndex && inWord(draft[draft.index(before: r.lowerBound)])
            let cutsAfter = inWord(text.last) && r.upperBound < draft.endIndex && inWord(draft[r.upperBound])
            if !cutsBefore, !cutsAfter {
                found = r
                if !last { return r }
            }
            from = draft.index(after: r.lowerBound)
        }
        return found
    }
}
