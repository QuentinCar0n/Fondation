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
    /// Words of the take the person has corrected or erased: they are text of the field now, never written again.
    private var settled = 0

    /// `text`: the field when the take starts.
    public init(_ text: String = "") { head = text }

    /// The field with the words of the take, final or not. `field`: what it holds now.
    public mutating func write(_ words: String, over field: String) -> String {
        adopt(field)
        shown = Self.dropping(settled, from: words)
        return text
    }

    /// The field without the words of the take ("Esc discards").
    public mutating func discard(from field: String) -> String {
        adopt(field)
        shown = ""
        return tail.isEmpty && head.hasSuffix(" ") ? String(head.dropLast()) : head + tail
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
            settled += shown.split(whereSeparator: \.isWhitespace).count
            head = field; tail = ""
        }
    }

    /// Two characters of one word: the person changed a word of the take.
    private static func joins(_ a: Character?, _ b: Character?) -> Bool {
        guard let a, let b else { return false }
        return (a.isLetter || a.isNumber) && (b.isLetter || b.isNumber)
    }

    private static func dropping(_ n: Int, from words: String) -> String {
        guard n > 0 else { return words }
        return words.split(whereSeparator: \.isWhitespace).dropFirst(n).joined(separator: " ")
    }
}
