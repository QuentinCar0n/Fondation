import SwiftUI

// Puce de skill dans un message utilisateur : `$nom` d'un skill connu devient
// une puce ; un clic ouvre la fiche "Skill <nom>" (nom, description, "View instructions").

/// Catalogue des skills par projet, chargé une fois par session d'affichage.
@MainActor
final class SkillMentionCatalog {
    static let shared = SkillMentionCatalog()
    private var tasks: [String: Task<[ComposerCatalogEntry], Never>] = [:]

    func load(store: FondationStoreViewModel, projectId: String) async -> [ComposerCatalogEntry] {
        if let t = tasks[projectId] { return await t.value }
        let t = Task { await store.fetchComposerCatalog(projectId: projectId).skills }
        tasks[projectId] = t
        return await t.value
    }
}

enum SkillMentionText {
    static let scheme = "fondation-skill"

    /// Plages `$nom` dont le nom est un skill connu.
    static func ranges(in text: String, skills: Set<String>) -> [(Range<String.Index>, String)] {
        guard !skills.isEmpty, text.contains("$") else { return [] }
        var out: [(Range<String.Index>, String)] = []
        let pattern = /\$([A-Za-z0-9][A-Za-z0-9:_.\-]*)/
        for m in text.matches(of: pattern) {
            var name = String(m.output.1)
            while name.hasSuffix(".") { name.removeLast() }
            guard skills.contains(name) else { continue }
            let start = m.range.lowerBound
            let end = text.index(start, offsetBy: name.count + 1)
            if start > text.startIndex, !text[text.index(before: start)].isWhitespace { continue }
            out.append((start..<end, name))
        }
        return out
    }

}

/// Texte d'un message utilisateur : `Text` sélectionnable, ou flux de mots et de puces de skill
/// (bouton "Skill <nom>. Show details" qui ouvre la fiche au-dessus de la puce).
struct SkillMentionMessageText: View {
    let text: String
    let skills: [ComposerCatalogEntry]
    let lineLimit: Int?
    let color: Color
    let onViewInstructions: (String) -> Void
    /// Same size as the replies (ReadingMetrics).
    private let messageSize = TimelineMessageSize()
    /// Same space between two lines as the replies.
    private var lineSpacing: CGFloat { messageSize.points * ReadingMetrics.lineSpacing }

    private var ranges: [(Range<String.Index>, String)] {
        SkillMentionText.ranges(in: text, skills: Set(skills.map(\.name)))
    }

    var body: some View {
        let r = ranges
        if r.isEmpty {
            Text(text)
                .font(messageSize.font())
                .lineSpacing(lineSpacing)
                .foregroundStyle(color)
                .lineLimit(lineLimit)
                .textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: lineSpacing) {
                ForEach(Array(lines(r).enumerated()), id: \.offset) { _, line in
                    MentionFlowLayout(spacing: 0, lineSpacing: lineSpacing) {
                        ForEach(Array(line.enumerated()), id: \.offset) { _, token in
                            switch token {
                            case .word(let w):
                                Text(w).font(messageSize.font()).foregroundStyle(color)
                            case .skill(let name):
                                SkillMentionChip(skill: skills.first { $0.name == name }, name: name,
                                                 onViewInstructions: onViewInstructions)
                            }
                        }
                    }
                }
            }
            // Repli (Show full message) : même hauteur que lineLimit lignes de texte, le reste est masqué.
            .frame(maxHeight: lineLimit.map { CGFloat($0) * (messageSize.points * 1.36).rounded() }, alignment: .top)
            .clipped()
            .accessibilityElement(children: .contain)
        }
    }

    enum Token { case word(String), skill(String) }

    /// Lignes de jetons : mots (espace final gardé) et puces.
    private func lines(_ r: [(Range<String.Index>, String)]) -> [[Token]] {
        var tokens: [Token] = []
        var cursor = text.startIndex
        func words(_ s: Substring) {
            var cur = ""
            for ch in s {
                if ch == "\n" { if !cur.isEmpty { tokens.append(.word(cur)) }; cur = ""; tokens.append(.word("\n")) }
                else { cur.append(ch); if ch == " " { tokens.append(.word(cur)); cur = "" } }
            }
            if !cur.isEmpty { tokens.append(.word(cur)) }
        }
        for (range, name) in r {
            words(text[cursor..<range.lowerBound])
            tokens.append(.skill(name))
            cursor = range.upperBound
        }
        words(text[cursor...])
        var out: [[Token]] = [[]]
        for t in tokens {
            if case .word("\n") = t { out.append([]) } else { out[out.count - 1].append(t) }
        }
        return out.map { $0.isEmpty ? [.word(" ")] : $0 }
    }
}

/// Puce de skill : icône, nom ; clic : fiche en popover (côté haut).
struct SkillMentionChip: View {
    let skill: ComposerCatalogEntry?
    let name: String
    let onViewInstructions: (String) -> Void
    @State private var open = false

    private static let accent = Color(red: 0.204, green: 0.420, blue: 0.945)

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: "sparkles").glyphFont(10, weight: .medium)
                Text(skill?.name ?? name).textFont(13, weight: .medium)
            }
            .foregroundStyle(Self.accent)
            .padding(.horizontal, 4)
            .frame(minHeight: 20)
            .background(Self.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Skill \(skill?.name ?? name). Show details")
        .popover(isPresented: $open, arrowEdge: .top) {
            SkillMentionCard(skill: skill, name: name) { path in
                open = false
                onViewInstructions(path)
            }
        }
    }
}

/// Mise en page en flux (retour à la ligne quand la largeur est dépassée).
struct MentionFlowLayout: Layout {
    var spacing: CGFloat = 0
    var lineSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0, width: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > maxW { y += lineH + lineSpacing; x = 0; lineH = 0 }
            x += s.width + spacing
            lineH = max(lineH, s.height)
            width = max(width, x)
        }
        return CGSize(width: min(width, maxW), height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineH: CGFloat = 0
        var line: [(LayoutSubview, CGSize, CGFloat)] = []
        func flush() {
            for (v, s, vx) in line { v.place(at: CGPoint(x: vx, y: y + (lineH - s.height) / 2), proposal: ProposedViewSize(s)) }
            line = []
        }
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { flush(); y += lineH + lineSpacing; x = bounds.minX; lineH = 0 }
            line.append((v, s, x))
            x += s.width + spacing
            lineH = max(lineH, s.height)
        }
        flush()
    }
}

/// Fiche d'un skill : nom, description (ou "No description is available for this skill."), "View instructions".
struct SkillMentionCard: View {
    let skill: ComposerCatalogEntry?
    let name: String
    let onViewInstructions: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(skill?.name ?? name).textFont(13, weight: .medium)
            Text(description).textFont(13).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let path = skill?.path, !path.isEmpty {
                Button("View instructions") { onViewInstructions(path) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .frame(width: 280, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Skill \(skill?.name ?? name)")
    }

    private var description: String {
        let d = skill?.description.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return d.isEmpty ? "No description is available for this skill." : d
    }
}
