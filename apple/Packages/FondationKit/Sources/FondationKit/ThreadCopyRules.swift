import Foundation

/// Règles de texte T3 partagées par le fil et la sidebar (Mac et iOS), testées dans `ThreadCopyRulesTests`.

/// T3 `getThreadErrorBannerMessage` : un JSON `{"error":{"message":"…"}}` se résume à son message.
public enum ThreadErrorMessage {
    public static func collapsed(_ error: String) -> String {
        guard let data = error.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nested = obj["error"] as? [String: Any],
              let message = nested["message"] as? String,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return error }
        return message
    }

    /// T3 `ExpandableText.canExpand` : texte court différent, plus de 180 caractères, ou plusieurs lignes.
    public static func canExpand(text: String, collapsed: String) -> Bool {
        collapsed != text || text.count > 180 || text.contains("\n")
    }
}

/// Aperçu d'un brouillon de la sidebar (T3 `SidebarDraftBlock`) : première ligne du texte, sinon
/// « N attachment(s) ». L'étiquette d'accessibilité de la carte est « <aperçu>, Unsent draft ».
public enum DraftPreview {
    public static func text(prompt: String, attachmentCount: Int) -> String {
        let first = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        if !first.isEmpty { return first }
        if attachmentCount > 0 { return attachmentCount == 1 ? "1 attachment" : "\(attachmentCount) attachments" }
        return "New thread"
    }

    public static func accessibilityLabel(preview: String) -> String { "\(preview), Unsent draft" }
}
