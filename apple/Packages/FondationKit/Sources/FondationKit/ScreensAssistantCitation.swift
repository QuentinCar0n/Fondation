import Foundation
import SwiftUI

// [ios-screens] T3 packages/shared/src/assistantCitations.ts + native/SelectableMarkdownText.tsx :
// une citation d'une réponse part dans le message comme lien
// `[Assistant quote](fondation-citation://v1/<env>/<fil>/<message>?text=…&start=…&end=…&prefix=…&suffix=…&comment=…)`.
// Le démon remplace le lien par le texte cité pour le fournisseur (screens_extras.rs). Dans le fil, le
// lien devient une puce (aperçu de 64 caractères, assistantCitationLabel) ; toucher ouvre la feuille
// Quote, l'appui long ouvre le menu "Assistant quote" : "Open quote", "Copy quote".

public struct AssistantCitation: Equatable, Sendable {
    public var environmentId: String
    public var threadId: String
    public var messageId: String
    public var text: String
    public var start: Int
    public var end: Int
    public var prefix: String
    public var suffix: String
    public var comment: String?

    public init(environmentId: String, threadId: String, messageId: String, text: String, start: Int = 0, end: Int? = nil,
                prefix: String = "", suffix: String = "", comment: String? = nil) {
        self.environmentId = environmentId; self.threadId = threadId; self.messageId = messageId
        self.text = text; self.start = start; self.end = end ?? (start + text.count)
        self.prefix = prefix; self.suffix = suffix
        let c = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.comment = (c?.isEmpty ?? true) ? nil : c
    }

    static let scheme = "fondation-citation"
    static let linkPrefix = "[Assistant quote](\(scheme)://v1/"

    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// formatAssistantCitationHref
    public var href: String {
        let path = [environmentId, threadId, messageId].map(Self.enc).joined(separator: "/")
        var q = [("text", text), ("start", String(start)), ("end", String(end)), ("prefix", prefix), ("suffix", suffix)]
        if let comment { q.append(("comment", comment)) }
        return "\(Self.scheme)://v1/\(path)?" + q.map { "\($0.0)=\(Self.enc($0.1))" }.joined(separator: "&")
    }

    /// serializeAssistantCitation
    public var serialized: String { "[Assistant quote](\(href))" }

    /// assistantCitationLabel : commentaire ou texte, espaces réduits, 64 caractères au plus.
    public var label: String {
        let raw = (comment?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? text
        let preview = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return preview.count <= 64 ? preview : String(preview.prefix(64)) + "…"
    }

    /// parseAssistantCitationHref
    public static func parse(href: String) -> AssistantCitation? {
        guard href.hasPrefix("\(scheme)://v1/"), let comps = URLComponents(string: href) else { return nil }
        let parts = String(href.dropFirst("\(scheme)://v1/".count)).split(separator: "?", maxSplits: 1).first?
            .split(separator: "/", omittingEmptySubsequences: false).map { String($0).removingPercentEncoding ?? String($0) } ?? []
        guard parts.count == 3 else { return nil }
        func v(_ k: String) -> String? { comps.queryItems?.first { $0.name == k }?.value }
        guard let text = v("text"), let start = Int(v("start") ?? ""), let end = Int(v("end") ?? "") else { return nil }
        return AssistantCitation(environmentId: parts[0], threadId: parts[1], messageId: parts[2], text: text, start: start, end: end,
                                 prefix: v("prefix") ?? "", suffix: v("suffix") ?? "", comment: v("comment"))
    }

    /// collectAssistantCitations : citations du texte et texte sans les liens.
    public static func collect(_ text: String) -> (citations: [AssistantCitation], rest: String) {
        guard text.contains(linkPrefix) else { return ([], text) }
        var out: [AssistantCitation] = []
        var rest = ""
        var cursor = text.startIndex
        while let r = text.range(of: linkPrefix, range: cursor..<text.endIndex) {
            let hrefStart = text.index(r.lowerBound, offsetBy: "[Assistant quote](".count)
            guard let close = text.range(of: ")", range: hrefStart..<text.endIndex) else { break }
            rest += text[cursor..<r.lowerBound]
            if let c = parse(href: String(text[hrefStart..<close.lowerBound])) { out.append(c) }
            else { rest += text[r.lowerBound..<close.upperBound] }
            cursor = close.upperBound
        }
        rest += text[cursor...]
        return (out, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public extension Notification.Name {
    /// object: AssistantCitation. Ouvre la feuille Quote d'une citation envoyée.
    static let fondationOpenAssistantCitation = Notification.Name("fondation.openAssistantCitation")
}

/// Puce d'une citation dans un message envoyé.
struct AssistantCitationChip: View {
    let citation: AssistantCitation

    var body: some View {
        Button {
            NotificationCenter.default.post(name: .fondationOpenAssistantCitation, object: citation)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "text.quote").font(.system(size: 11, weight: .semibold))
                Text(citation.label).font(.system(size: 13)).lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Assistant quote, \(citation.label)")
        .contextMenu {
            Section("Assistant quote") {
                Button { NotificationCenter.default.post(name: .fondationOpenAssistantCitation, object: citation) } label: {
                    Label("Open quote", systemImage: "arrow.up.right")
                }
                Button { fondationCopyToPasteboard(citation.text) } label: { Label("Copy quote", systemImage: "doc.on.doc") }
            }
        }
    }
}
