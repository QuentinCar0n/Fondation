import SwiftUI

// Carte de modèle d'artefact T3 (ChatMarkdown `V1`, collapsible `w7`/`T7`) : directive Codex
// `::artifact-template{artifact_kind=document display_name="Board memo" skill_directory=/abs skill_name=artifact-template-board-memo}`.
// "Use template" ajoute au composer la phrase T3 "Create a document using this $artifact-template-… about…".

public struct ArtifactTemplate: Hashable, Sendable {
    public let artifactKind: String
    public let displayName: String
    public let skillDirectory: String
    public let skillName: String

    static let kinds = ["document", "presentation", "spreadsheet", "site", "google-docs", "google-slides",
                        "google-sheets", "image", "email", "slack"]

    /// T3 `v7`.
    public var kindLabel: String {
        switch artifactKind {
        case "document": "Document template"
        case "presentation": "Presentation template"
        case "spreadsheet": "Spreadsheet template"
        case "site": "Site template"
        case "google-docs": "Google Doc template"
        case "google-slides": "Google Slides template"
        case "google-sheets": "Google Sheet template"
        case "image": "Image template"
        case "email": "Email template"
        default: "Slack template"
        }
    }

    /// T3 `T7` (avec `$<skill_name>`).
    public var prompt: String {
        let e = "$\(skillName)"
        switch artifactKind {
        case "document": return "Create a document using this \(e) about…"
        case "presentation": return "Create a presentation using the \(e) template about…"
        case "spreadsheet": return "Create a spreadsheet using this \(e) about…"
        case "site": return "Create a Site using this \(e) about…"
        case "google-docs": return "Create a Google Doc using this \(e) about…"
        case "google-slides": return "Create a Google Slides presentation using this \(e) about…"
        case "google-sheets": return "Create a Google Sheet using this \(e) about…"
        case "image": return "Create an image using this \(e) of…"
        case "email": return "Draft an email using this \(e) about…"
        default: return "Draft a Slack message using this \(e) about…"
        }
    }

    var symbol: String {
        switch artifactKind {
        case "presentation", "google-slides": "rectangle.on.rectangle"
        case "spreadsheet", "google-sheets": "tablecells"
        case "site": "globe"
        case "image": "photo"
        case "email": "envelope"
        case "slack": "number"
        default: "doc.text"
        }
    }

    /// T3 `O7` : ajoute la phrase au brouillon sauf si elle le termine déjà.
    public static func append(_ prompt: String, to draft: String) -> String {
        let trimmed = draft.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        if trimmed.hasSuffix(prompt) {
            let before = trimmed.dropLast(prompt.count)
            if before.isEmpty || before.last!.isWhitespace { return draft }
        }
        return draft + (draft.isEmpty || draft.last!.isWhitespace ? "" : " ") + prompt
    }

    /// T3 `w7` : genre connu, nom non vide, dossier absolu, nom de skill `artifact-template-…`.
    public static func parseDirective(_ line: String) -> ArtifactTemplate? {
        guard line.hasPrefix("::"), let open = line.firstIndex(of: "{"), line.hasSuffix("}") else { return nil }
        let body = line[line.index(after: open)..<line.index(before: line.endIndex)]
        var attrs: [String: String] = [:]
        var i = body.startIndex
        while i < body.endIndex {
            while i < body.endIndex, body[i].isWhitespace { i = body.index(after: i) }
            guard i < body.endIndex else { break }
            let ks = i
            while i < body.endIndex, body[i] != "=", !body[i].isWhitespace { i = body.index(after: i) }
            let key = String(body[ks..<i])
            guard i < body.endIndex, body[i] == "=" else { continue }
            i = body.index(after: i)
            var value = ""
            if i < body.endIndex, body[i] == "\"" {
                i = body.index(after: i)
                let vs = i
                while i < body.endIndex, body[i] != "\"" { i = body.index(after: i) }
                value = String(body[vs..<i])
                if i < body.endIndex { i = body.index(after: i) }
            } else {
                let vs = i
                while i < body.endIndex, !body[i].isWhitespace { i = body.index(after: i) }
                value = String(body[vs..<i])
            }
            attrs[key] = value
        }
        guard let kind = attrs["artifact_kind"], kinds.contains(kind),
              let name = attrs["display_name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
              let dir = attrs["skill_directory"], dir.hasPrefix("/") && !dir.hasPrefix("//") || dir.range(of: "^[A-Za-z]:[\\\\/]", options: .regularExpression) != nil,
              let skill = attrs["skill_name"], skill.hasPrefix("artifact-template-") else { return nil }
        return ArtifactTemplate(artifactKind: kind, displayName: name, skillDirectory: dir, skillName: skill)
    }
}

struct ArtifactTemplateCard: View {
    @Environment(\.colorScheme) private var scheme
    let template: ArtifactTemplate

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: template.symbol)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.03)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FondationPalette.hairline(scheme)))
            VStack(alignment: .leading, spacing: 1) {
                Text(template.displayName).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(template.kindLabel).font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Use template") {
                NotificationCenter.default.post(name: .fondationAddToChat, object: ArtifactTemplate.appendMarker + template.prompt)
            }
            .controlSize(.small)
            // [threads-B2] T3 ThreadFeed.tsx 1440 : libellé d'accessibilité « Use <nom> template ».
            .accessibilityLabel("Use \(template.displayName) template")
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(FondationPalette.surfaceCard(scheme).opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(FondationPalette.hairline(scheme)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(template.displayName) template")
    }
}

public extension ArtifactTemplate {
    /// Préfixe d'un `fondationAddToChat` qui doit suivre la règle T3 `O7` (ajout en fin de brouillon).
    static let appendMarker = "\u{1}append:"
}
