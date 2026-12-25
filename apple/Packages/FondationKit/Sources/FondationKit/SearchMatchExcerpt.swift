import SwiftUI

// Extrait d'un message trouvé par la recherche : « You: » en gris pour un
// message de l'utilisateur, « Agent: » en émeraude pour l'agent, puis le passage avec les mots
// cherchés en gras. Mac et iOS.

public enum SearchMatchText {
    /// Préfixe selon l'auteur, nil si le daemon ne le connaît pas.
    public static func prefix(source: String?) -> String? {
        switch source {
        case "user": "You:"
        case "agent", "assistant": "Agent:"
        default: nil
        }
    }

    /// Plages (sur le passage) des mots de la requête, sans tenir compte de la casse.
    public static func tokenRanges(in text: String, query: String) -> [Range<String.Index>] {
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        var out: [Range<String.Index>] = []
        for t in tokens {
            var from = text.startIndex
            while from < text.endIndex, let r = text.range(of: t, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
                out.append(r)
                from = r.upperBound
            }
        }
        return out.sorted { $0.lowerBound < $1.lowerBound }
    }
}

public struct SearchMatchExcerpt: View {
    let snippet: String
    let source: String?
    let query: String
    @TextSize private var size: CGFloat
    var lineLimit: Int
    @Environment(\.colorScheme) private var scheme

    public init(snippet: String, source: String?, query: String, size: CGFloat = 12, lineLimit: Int = 1) {
        self.snippet = snippet
        self.source = source
        self.query = query
        _size = TextSize(wrappedValue: size)
        self.lineLimit = lineLimit
    }

    public init(hit: SearchHit, query: String, size: CGFloat = 12, lineLimit: Int = 1) {
        self.init(snippet: hit.snippet, source: hit.source, query: query, size: size, lineLimit: lineLimit)
    }

    private var emerald: Color { scheme == .dark ? Color(red: 0.20, green: 0.83, blue: 0.60) : Color(red: 0.02, green: 0.59, blue: 0.41) }

    private var attributed: AttributedString {
        let flat = snippet.replacingOccurrences(of: "\n", with: " ")
        var out = AttributedString()
        if let p = SearchMatchText.prefix(source: source) {
            var head = AttributedString(p + " ")
            head.font = .system(size: size, weight: .medium)
            head.foregroundColor = source == "user" ? FStyle.textMuted(scheme) : emerald
            out += head
        }
        var body = AttributedString(flat)
        body.font = .system(size: size)
        body.foregroundColor = FStyle.textMuted(scheme)
        for r in SearchMatchText.tokenRanges(in: flat, query: query) {
            guard let lo = AttributedString.Index(r.lowerBound, within: body),
                  let hi = AttributedString.Index(r.upperBound, within: body) else { continue }
            body[lo..<hi].font = .system(size: size, weight: .bold)
            body[lo..<hi].foregroundColor = FStyle.text(scheme)
        }
        out += body
        return out
    }

    public var body: some View {
        Text(attributed).lineLimit(lineLimit)
    }
}
