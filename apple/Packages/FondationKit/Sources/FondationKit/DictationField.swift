import Foundation

/// The text field a dictation writes to, while the person can type in it (#16). Each update of a take gives
/// all its words again: they take the place of the last ones, and what the person typed before, after or
/// inside them stays. One rule for the iPhone, the iPad and the Mac.
public struct DictationField: Equatable, Sendable {
    /// Text of the field before and after the words of the take.
    private var head: String
    private var tail = ""
    /// Words of the take in the field, as last written.
    private var shown = ""
    /// The take as last given, and as it was when the person corrected or erased its words: those are text of the
    /// field now, never written again.
    private var take = ""
    private var settled = ""

    /// `text`: the field when the take starts.
    public init(_ text: String = "") { head = text }

    /// The field with the words of the take, final or not. `field`: what it holds now.
    public mutating func write(_ words: String, over field: String) -> String {
        adopt(field)
        if !words.isEmpty { take = words }
        shown = Self.rest(of: words, after: settled)
        return text
    }

    /// Words that come from elsewhere while the take runs (another take, transcribed at last): `edit` puts them in
    /// the text that stands before the words of this take (#18).
    public mutating func change(_ field: String, _ edit: (String) -> String) -> String {
        adopt(field)
        head = edit(head)
        return text
    }

    /// The field without the words of the take ("Esc discards").
    public mutating func discard(from field: String) -> String {
        adopt(field)
        shown = ""
        // The space written before the words goes with them, here too: the place of the words stays known.
        if tail.isEmpty || tail.first?.isWhitespace == true, head.hasSuffix(" ") { head.removeLast() }
        return head + tail
    }

    private var text: String {
        guard !shown.isEmpty else { return head + tail }
        return head + (head.isEmpty || head.last?.isWhitespace == true ? "" : " ") + shown + tail
    }

    private mutating func adopt(_ field: String) {
        guard field != text else { return }
        let before = String(text.dropLast(shown.count + tail.count))
        if shown.isEmpty {
            head = field; tail = ""
        } else if field.hasPrefix(before + shown), let r = field.index(field.startIndex, offsetBy: before.count + shown.count, limitedBy: field.endIndex),
                  !Self.joins(shown.last, field[r...].first) {
            head = before; tail = String(field[r...])
        } else if let r = field.range(of: shown, options: .backwards),
                  !Self.joins(field[..<r.lowerBound].last, shown.first), !Self.joins(shown.last, field[r.upperBound...].first) {
            head = String(field[..<r.lowerBound]); tail = String(field[r.upperBound...])
        } else {
            settled = take
            shown = ""
            head = field; tail = ""
        }
    }

    /// Two characters of one word: the person changed a word of the take.
    private static func joins(_ a: Character?, _ b: Character?) -> Bool {
        guard let a, let b else { return false }
        return (a.isLetter || a.isNumber) && (b.isLetter || b.isNumber)
    }

    /// The words of `take` that come after those of `earlier`. The engine may have changed some of these since ("to
    /// day" is "today" now): both texts are compared word by word. In doubt a word shows twice, it is never lost.
    static func rest(of take: String, after earlier: String) -> String {
        let a = words(earlier), b = words(take), count = covered(a.map(\.key), in: b.map(\.key))
        guard count > 0 else { return take }
        return String(take[b[count - 1].end...].drop(while: \.isWhitespace))
    }

    /// Words without case, accents and punctuation, and where each one ends.
    private static func words(_ s: String) -> [(key: String, end: String.Index)] {
        var out: [(key: String, end: String.Index)] = []
        for w in s.split(whereSeparator: \.isWhitespace) {
            let key = w.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
            if !key.isEmpty { out.append((key, w.endIndex)) } else if !out.isEmpty { out[out.count - 1].end = w.endIndex }
        }
        return out
    }

    /// How many words at the start of `b` say what `a` says: the start of `b` that is the least different from `a`,
    /// the longest one when two are as close. Both come from the same audio, so only near lengths are compared.
    private static func covered(_ a: [String], in b: [String], within band: Int = 64) -> Int {
        let same = zip(a, b).prefix(while: { $0 == $1 }).count
        let x = Array(a[same...]), y = Array(b[same...]), far = Int.max / 2
        var row = (0...y.count).map { $0 <= band ? $0 : far }, before = row
        for i in x.indices {
            let low = max(0, i + 1 - band), high = min(y.count, i + 1 + band)
            guard low <= high else { return b.count }
            var next = Array(repeating: far, count: y.count + 1)
            for j in low...high {
                next[j] = row[j] + 1
                guard j > 0 else { continue }
                let change = x[i] == y[j - 1] ? 0 : alike(x[i], y[j - 1]) ? 1 : 2
                next[j] = min(next[j], next[j - 1] + 1, row[j - 1] + change)
                if i > 0, x[i - 1] + x[i] == y[j - 1] { next[j] = min(next[j], before[j - 1]) } // "to day", "today"
                if j > 1, x[i] == y[j - 2] + y[j - 1] { next[j] = min(next[j], row[j - 2]) } // "cannot", "can not"
            }
            before = row
            row = next
        }
        var best = 0
        for j in row.indices where row[j] <= row[best] { best = j }
        return same + best
    }

    /// The same word heard a little differently: "wor" and "world", "their" and "there".
    private static func alike(_ a: String, _ b: String) -> Bool {
        zip(a, b).prefix(while: { $0 == $1 }).count * 2 >= max(a.count, b.count)
    }
}
