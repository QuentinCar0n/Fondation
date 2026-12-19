import Foundation

/// The `<health_summary>` block a chat started from Health carries after the user's question
/// (`HealthModel.chatMessage`). The agent gets the whole message as is; the timeline shows only
/// the question, with this block drawn as a compact attachment (`HealthSummaryChip`).
///
/// The block is plain text in the message (the daemon has no hidden context for a turn), so old
/// messages and new ones are read the same way. A block whose closing tag is missing (a cut
/// message) runs to the end of the text.
public struct HealthSummaryAttachment: Equatable, Sendable {
    /// One `- Label (unit): facts` line of the summary.
    public struct Metric: Equatable, Sendable {
        /// "Steps", "Resting heart rate".
        public var name: String
        /// "steps per day", "bpm"; nil when the line has no unit.
        public var unit: String?
        /// The comma-separated facts: "average 20,069", "low 23", "previous period 13,980 (+43.6%)".
        public var facts: [String]
    }

    /// Lines of the block that are not metric lines (the header, "No data synced yet.").
    public var notes: [String]
    public var metrics: [Metric]
    /// Length of the summarized period, read from "(30 days)" or "last 30 days".
    public var days: Int?
    /// False when the closing tag was missing.
    public var complete: Bool

    static let openTag = "<health_summary"
    static let closeTag = "</health_summary>"

    /// "Health summary · Steps · 30 days"; several metrics are listed up to two, then counted.
    public var title: String {
        var parts = ["Health summary"]
        switch metrics.count {
        case 0: break
        case 1, 2: parts.append(metrics.map(\.name).joined(separator: ", "))
        default: parts.append("\(metrics.count) metrics")
        }
        if let days { parts.append(days == 1 ? "1 day" : "\(days) days") }
        return parts.joined(separator: " · ")
    }

    /// The summary found in `text` (first block only) and the text without it. Without a block,
    /// `(nil, text)` unchanged.
    public static func extract(_ text: String) -> (summary: HealthSummaryAttachment?, rest: String) {
        guard let open = openRange(in: text),
              let tagEnd = text.range(of: ">", range: open.upperBound..<text.endIndex) else { return (nil, text) }
        let close = text.range(of: closeTag, range: tagEnd.upperBound..<text.endIndex)
        let body = text[tagEnd.upperBound..<(close?.lowerBound ?? text.endIndex)]
        let before = text[..<open.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let after = close.map { text[$0.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let rest = [before, after].filter { !$0.isEmpty }.joined(separator: "\n\n")
        var summary = parse(String(body))
        summary.complete = close != nil
        return (summary, rest)
    }

    /// The opening tag, only at the start of a line (a question that quotes the tag mid-sentence
    /// is left alone).
    private static func openRange(in text: String) -> Range<String.Index>? {
        var from = text.startIndex
        while let r = text.range(of: openTag, range: from..<text.endIndex) {
            let atLineStart = r.lowerBound == text.startIndex || text[text.index(before: r.lowerBound)] == "\n"
            let next = r.upperBound < text.endIndex ? text[r.upperBound] : " "
            if atLineStart && (next == " " || next == ">" || next == "\n") { return r }
            from = r.upperBound
        }
        return nil
    }

    static func parse(_ body: String) -> HealthSummaryAttachment {
        var notes: [String] = []
        var metrics: [Metric] = []
        for raw in body.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("- "), let m = metric(String(line.dropFirst(2))) {
                metrics.append(m)
            } else {
                notes.append(line)
            }
        }
        return HealthSummaryAttachment(notes: notes, metrics: metrics, days: days(in: notes), complete: true)
    }

    /// "Steps (steps per day): average 20,069, low 23" → name, unit, facts.
    static func metric(_ line: String) -> Metric? {
        guard let colon = line.range(of: ": ") else { return nil }
        var label = String(line[..<colon.lowerBound])
        var unit: String?
        if label.hasSuffix(")"), let paren = label.range(of: " (", options: .backwards) {
            unit = String(label[paren.upperBound..<label.index(before: label.endIndex)])
            label = String(label[..<paren.lowerBound])
        }
        guard !label.isEmpty else { return nil }
        return Metric(name: label, unit: unit, facts: facts(String(line[colon.upperBound...])))
    }

    /// Splits on ", " (numbers use "," without a space); a fact with its own list
    /// ("stages per night (min): deep 60, rem 90") keeps the rest of the line.
    static func facts(_ text: String) -> [String] {
        var out: [String] = []
        for part in text.components(separatedBy: ", ") {
            let p = part.trimmingCharacters(in: .whitespaces)
            guard !p.isEmpty else { continue }
            if let last = out.last, last.contains(": ") {
                out[out.count - 1] = last + ", " + p
            } else {
                out.append(p)
            }
        }
        return out
    }

    static func days(in notes: [String]) -> Int? {
        for note in notes {
            for pattern in [#"\((\d+) days?\)"#, #"last (\d+) days?"#] {
                if let r = note.range(of: pattern, options: .regularExpression) {
                    let digits = note[r].filter(\.isNumber)
                    if let n = Int(digits) { return n }
                }
            }
        }
        return nil
    }
}
