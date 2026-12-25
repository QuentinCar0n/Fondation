import Foundation

/// Mot reconnu en direct, avec sa position dans la dictée (secondes). Sert d'aperçu immédiat pendant
/// qu'un moteur plus précis transcrit le segment, et de texte de secours si ce moteur échoue.
public struct TimedWord: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }
}

public enum TranscriptText {
    /// Texte des mots qui commencent dans [from, to).
    public static func words(_ words: [TimedWord], from: Double, to: Double = .infinity) -> String {
        join(words.filter { $0.start >= from - 0.05 && $0.start < to - 0.05 }.map(\.text))
    }

    /// Assemble des morceaux en évitant les espaces doubles et l'espace avant la ponctuation.
    public static func join(_ parts: [String]) -> String {
        var out = ""
        for raw in parts {
            let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { continue }
            if out.isEmpty { out = p; continue }
            let first = p.first!
            if ",.;:!?)…".contains(first) && !p.hasPrefix("...") { out += p } else { out += " " + p }
        }
        return out
    }

    /// Texte affiché : segments confirmés, puis l'aperçu en direct de l'audio pas encore confirmé.
    public static func display(confirmed: [String], preview: [TimedWord], confirmedUntil: Double) -> String {
        join(confirmed + [words(preview, from: confirmedUntil)])
    }

    /// The live words that a stretch too quiet to be sent can show. `end`: its end. `next`: what the engine wrote of the
    /// stretch after it. Two kinds of words stay out, because they would show twice: one across `end` that also begins
    /// `next`, and one without a length. The older recognizer guesses where its words are until the end of the take, so
    /// that one can belong to the stretch before.
    static func quiet(_ words: [TimedWord], until end: Double, next: String?) -> [TimedWord] {
        let first = next?.split(separator: " ").first.map { bare(String($0)) }
        return words.filter { $0.end > $0.start && !($0.end > end && bare($0.text) == first) }
    }

    /// Letters and digits only: the same words compare equal whatever their case and punctuation.
    private static func bare(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    // ── Nettoyage ──

    private static let fillers: [DictationLanguage: [String]] = [
        .en: ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "hmm", "hm", "mmm"],
        .fr: ["euh", "euhh", "heu", "hum", "hmm", "hm", "bah euh", "ben euh", "mmm"],
    ]

    /// Retire les mots de remplissage (« euh », « um »). Les deux langues en Auto.
    public static func removeFillers(_ text: String, language: DictationLanguage) -> String {
        let list = language == .auto ? (fillers[.en]! + fillers[.fr]!) : (fillers[language] ?? [])
        var out = text
        for f in list.sorted(by: { $0.count > $1.count }) {
            let pattern = "(?i)(^|[\\s,])" + NSRegularExpression.escapedPattern(for: f) + "[,.…]*(?=\\s|$|[,.!?])"
            out = out.replacingOccurrences(of: pattern, with: "$1", options: .regularExpression)
        }
        out = out.replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: "\\s+([,.!?])", with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: "^[,\\s]+", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: ",\\s*([,.!?])", with: "$1", options: .regularExpression)
        return capitalizeFirst(out.trimmingCharacters(in: .whitespaces))
    }

    /// Remet la casse du vocabulaire (« swift ui » → « SwiftUI », « x code » → « Xcode »).
    public static func applyVocabulary(_ text: String, _ vocabulary: [String]) -> String {
        var out = text
        for term in vocabulary where term.count >= 2 {
            // Accepte le terme écrit avec ou sans espaces internes (« swift ui », « Swift UI », « swiftui »).
            let letters = term.replacingOccurrences(of: " ", with: "")
            guard letters.count >= 2 else { continue }
            let body = letters.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "[\\s-]?")
            let pattern = "(?i)(?<![\\p{L}\\p{N}])" + body + "(?![\\p{L}\\p{N}])"
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            // Terme en minuscules (« workspace ») : seules les formes coupées (« work space ») sont corrigées,
            // la casse d'origine (« Cargo » en début de phrase) est gardée.
            let lowercaseTerm = term == term.lowercased()
            let ns = out as NSString
            var result = ""
            var last = 0
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
                let found = ns.substring(with: m.range)
                let keep = lowercaseTerm && !found.contains(where: { $0 == " " || $0 == "-" })
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + (keep ? found : term)
                last = m.range.location + m.range.length
            }
            out = result + ns.substring(from: last)
        }
        return out
    }

    /// Phrases que Whisper invente sur du silence ou du bruit (sous-titres de vidéos d'entraînement).
    private static let hallucinations = [
        "sous-titres réalisés par la communauté d'amara.org", "sous-titrage st' 501", "merci d'avoir regardé",
        "merci d'avoir regardé cette vidéo", "thanks for watching", "thank you for watching", "thank you.",
        "sous-titrage société radio-canada", "[musique]", "[music]", "(musique)", "[blank_audio]", "[silence]",
    ]

    public static func isHallucination(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!? "))
        if t.isEmpty { return true }
        return hallucinations.contains { t == $0.trimmingCharacters(in: CharacterSet(charactersIn: ".!? ")) } || (t.hasPrefix("sous-titres") && t.contains("amara"))
    }

    public static func capitalizeFirst(_ s: String) -> String {
        guard let f = s.first, f.isLowercase else { return s }
        return f.uppercased() + s.dropFirst()
    }

    /// Nettoyage final d'un segment : ponctuation seule, remplissage, vocabulaire, majuscule initiale.
    public static func finish(_ text: String, language: DictationLanguage, vocabulary: [String], removeFillers: Bool) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.trimmingCharacters(in: CharacterSet(charactersIn: ".!? ")).isEmpty { return "" }
        t = applyVocabulary(t, vocabulary)
        if removeFillers { t = Self.removeFillers(t, language: language) }
        return capitalizeFirst(t)
    }

    /// Texte final de la réponse d'un moteur. Une phrase que Whisper ou le cloud invente est retirée, sauf si les mots
    /// en direct du même segment (`live`) disent la même chose : quelqu'un a pu dire « Thank you ». Apple n'en invente pas.
    static func finish(_ answer: ChunkTranscript, live: String = "", language: DictationLanguage, vocabulary: [String], removeFillers: Bool) -> String {
        if answer.engine != "apple", isHallucination(answer.text), bare(answer.text) != bare(live) { return "" }
        return finish(answer.text, language: language, vocabulary: vocabulary, removeFillers: removeFillers)
    }
}
