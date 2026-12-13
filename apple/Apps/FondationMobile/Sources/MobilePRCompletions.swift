import SwiftUI
import FondationKit

// [ios-pr] T3 PullRequestCompletionSuggestions.tsx + usePullRequestCompletions : suggestions
// `@` (mention) et `#` (issue ou pull request) au-dessus d'un champ de texte de PR.

struct MobilePRCompletion: Identifiable, Equatable {
    var id: String { token }
    /// Texte inséré (`@login` ou `#42`).
    let token: String
    let title: String
    let detail: String?
    /// open | closed | merged, pour une référence.
    let state: String?
}

/// Déclencheur en fin de texte : `@` ou `#` en début de mot, suivi de la requête.
struct MobilePRCompletionTrigger: Equatable {
    let kind: String // mention | reference
    let query: String
    let range: Range<String.Index>

    static func find(in text: String) -> MobilePRCompletionTrigger? {
        guard let start = text.lastIndex(where: { $0 == "@" || $0 == "#" }) else { return nil }
        if start > text.startIndex {
            let before = text[text.index(before: start)]
            guard before.isWhitespace else { return nil }
        }
        let query = String(text[text.index(after: start)...])
        guard !query.contains(where: { $0.isWhitespace }), query.count <= 39 else { return nil }
        return MobilePRCompletionTrigger(kind: text[start] == "@" ? "mention" : "reference", query: query, range: start..<text.endIndex)
    }
}

struct MobilePRCompletionSuggestions: View {
    @Bindable var store: FondationStoreViewModel
    let projectId: String
    @Binding var text: String
    @State private var candidates: [MobilePRCompletion] = []
    @State private var loading = false
    @State private var failed = false

    private static let copy: [String: (label: String, pending: String, failed: String, none: String)] = [
        "mention": ("Mention a user", "Searching users...", "Couldn't search users on the host", "No matching users"),
        "reference": ("Reference an issue or change request", "Searching...", "Couldn't search the host", "No matching issues or change requests"),
    ]

    var body: some View {
        let trigger = MobilePRCompletionTrigger.find(in: text)
        Group {
            if let trigger, let c = Self.copy[trigger.kind] {
                VStack(spacing: 0) {
                    if !candidates.isEmpty {
                        ScrollView {
                            VStack(spacing: 0) {
                                ForEach(Array(candidates.enumerated()), id: \.element.id) { i, item in
                                    Button { insert(item, trigger) } label: { row(item) }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("Insert \(item.token)")
                                    if i < candidates.count - 1 { Divider() }
                                }
                            }
                        }
                        .frame(maxHeight: 180)
                        .accessibilityLabel(c.label)
                    } else {
                        Text(loading ? c.pending : failed ? c.failed : c.none)
                            .font(.system(size: 12)).foregroundStyle(T3M.tertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                    }
                }
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .task(id: "\(trigger.kind)|\(trigger.query)") { await search(trigger) }
            }
        }
    }

    private func row(_ item: MobilePRCompletion) -> some View {
        HStack(spacing: 10) {
            if item.token.hasPrefix("@") {
                Image(systemName: "person.crop.circle.fill").font(.system(size: 18)).foregroundStyle(T3M.muted)
            }
            Text(item.token).font(.system(size: 16, weight: .medium)).foregroundStyle(T3M.fg).lineLimit(1).fixedSize()
            Text(item.title).font(.system(size: item.token.hasPrefix("@") ? 12 : 14)).foregroundStyle(T3M.muted).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let s = item.state {
                Text(s == "merged" ? "Merged" : s == "closed" ? "Closed" : "Open").font(.system(size: 12)).foregroundStyle(T3M.tertiary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func insert(_ item: MobilePRCompletion, _ trigger: MobilePRCompletionTrigger) {
        guard let r = MobilePRCompletionTrigger.find(in: text)?.range else { return }
        text.replaceSubrange(r, with: item.token + " ")
    }

    private func search(_ trigger: MobilePRCompletionTrigger) async {
        loading = true; failed = false
        // Petite pause : la frappe continue n'envoie pas une recherche par caractère.
        try? await Task.sleep(for: .milliseconds(180))
        if Task.isCancelled { return }
        defer { loading = false }
        do {
            if trigger.kind == "mention" {
                let logins = try await store.searchMobilePRAuthors(query: trigger.query)
                candidates = logins.prefix(8).map { MobilePRCompletion(token: "@\($0)", title: $0, detail: nil, state: nil) }
            } else {
                let q = trigger.query.lowercased()
                async let prs = store.fetchMobilePullRequests(state: "all", limit: 50)
                async let issues = store.fetchAllIssues(state: "all", limit: 50)
                let p = (try await prs).items.filter { $0.projectId == projectId }
                    .map { MobilePRCompletion(token: "#\($0.number)", title: $0.title, detail: nil, state: $0.state) }
                let i = ((try? await issues)?.items ?? []).filter { $0.projectId == projectId }
                    .map { MobilePRCompletion(token: "#\($0.issue.number)", title: $0.issue.title, detail: nil, state: $0.issue.state.lowercased()) }
                candidates = Array((p + i).filter { q.isEmpty || $0.token.dropFirst().hasPrefix(q) || $0.title.lowercased().contains(q) }
                    .sorted { (UInt64($0.token.dropFirst()) ?? 0) > (UInt64($1.token.dropFirst()) ?? 0) }.prefix(8))
            }
        } catch {
            if !Task.isCancelled { candidates = []; failed = true }
        }
    }
}
