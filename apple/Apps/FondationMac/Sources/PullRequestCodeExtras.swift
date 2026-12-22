import AppKit
import FondationKit
import SwiftUI

// ── Onglet Code d'une PR, PullRequestCodeTab ──
// Case Viewed par fichier (Changed si le fichier a bougé depuis), portée du diff (All commits / un commit),
// menu Diff options (Hide whitespace changes, Wrap lines, Hide test files, Show file tree,
// Expand all files / Collapse all files) et disposition Stacked / Split.

/// Réglages persistés (diffLayout, wordWrap, diffIgnoreWhitespace).
enum PrCodePrefs {
    static let layout = "activity.pr.code.layout"          // "stacked" | "split"
    static let wrap = "activity.pr.code.wrap"
    static let hideWhitespace = "activity.pr.code.hideWhitespace"
    static let hideTests = "activity.pr.code.hideTests"
    static let fileTree = "activity.pr.code.fileTree"
}

/// Merge method of the pull request pages: Settings > Source control > Default merge method, or
/// with "Last selected" the method picked last in a merge menu on this device.
enum PrMergeMethod {
    static func initial(_ d: UserDefaults = .standard) -> String {
        let setting = d.string(forKey: Pref.mergeMethod) ?? "last"
        if ["squash", "merge", "rebase"].contains(setting) { return setting }
        return d.string(forKey: Pref.lastMergeMethod) ?? "squash"
    }

    static func remember(_ method: String) { UserDefaults.standard.set(method, forKey: Pref.lastMergeMethod) }
}

/// Fichiers de test masqués par "Hide test files".
func prIsTestFile(_ path: String) -> Bool {
    let p = path.lowercased()
    let name = (p as NSString).lastPathComponent
    return p.hasPrefix("test/") || p.hasPrefix("tests/") || p.contains("/test/") || p.contains("/tests/")
        || p.contains("__tests__/") || name.contains(".test.") || name.contains(".spec.")
        || name.hasSuffix("tests.swift") || name.hasSuffix("test.swift") || name.hasPrefix("test_")
}

/// "Viewed" : cases cochées gardées par cet environnement (l'hôte n'en garde pas de trace partagée).
/// Une case devient "Changed" quand le fichier a été poussé depuis (son empreinte +/- a changé).
@MainActor
@Observable
final class PrViewedFiles {
    static let shared = PrViewedFiles()
    private let key = "activity.pr.viewed"
    /// "<projet>#<numéro>" -> chemin -> empreinte au moment du coche
    private var store: [String: [String: String]]

    init() {
        store = (UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]]) ?? [:]
    }

    static func signature(_ f: PrFileStat) -> String { "\(f.additions)/\(f.deletions)" }

    func isViewed(_ pr: String, _ f: PrFileStat) -> Bool { store[pr]?[f.path] != nil }
    func isStale(_ pr: String, _ f: PrFileStat) -> Bool {
        guard let s = store[pr]?[f.path] else { return false }
        return s != Self.signature(f)
    }
    func count(_ pr: String, _ files: [PrFileStat]) -> Int { files.filter { isViewed(pr, $0) && !isStale(pr, $0) }.count }

    func set(_ pr: String, _ f: PrFileStat, viewed: Bool) {
        var m = store[pr] ?? [:]
        m[f.path] = viewed ? Self.signature(f) : nil
        store[pr] = m.isEmpty ? nil : m
        UserDefaults.standard.set(store, forKey: key)
    }
}

/// Diff d'un commit de la PR (portée "commit") : route `GET /api/activity/projects/{pid}/commits/{sha}/diff`.
func prFetchCommitDiff(base: URL, projectId: String, sha: String) async throws -> [DiffFile] {
    let url = base.appendingPathComponent("api/activity/projects/\(projectId)/commits/\(sha)/diff")
    var req = URLRequest(url: url)
    req.timeoutInterval = 90
    let (data, resp) = try await DaemonClient.shared.data(for: req)
    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status) else {
        throw NSError(domain: "pr", code: status, userInfo: [NSLocalizedDescriptionKey: String(data: data, encoding: .utf8) ?? "HTTP \(status)"])
    }
    return try JSONDecoder().decode([DiffFile].self, from: data)
}

/// "Hide whitespace changes" : une paire supprimée / ajoutée qui ne diffère que par les espaces devient une ligne de contexte.
func prHideWhitespace(_ file: DiffFile) -> [DiffHunk] {
    func squash(_ s: String) -> String { s.filter { !$0.isWhitespace } }
    return file.hunks.map { h in
        var out: [DiffLine] = []
        var i = 0
        let ls = h.lines
        while i < ls.count {
            if ls[i].kind.hasPrefix("rem") || ls[i].kind.hasPrefix("del") {
                var j = i
                while j < ls.count, ls[j].kind.hasPrefix("rem") || ls[j].kind.hasPrefix("del") { j += 1 }
                var k = j
                while k < ls.count, ls[k].kind.hasPrefix("add") { k += 1 }
                let removed = Array(ls[i..<j]), added = Array(ls[j..<k])
                if removed.count == added.count, zip(removed, added).allSatisfy({ squash($0.content) == squash($1.content) }) {
                    out += zip(removed, added).map { DiffLine(kind: "context", oldLine: $0.oldLine, newLine: $1.newLine, content: $1.content) }
                } else {
                    out += removed + added
                }
                i = k
            } else {
                out.append(ls[i]); i += 1
            }
        }
        return DiffHunk(header: h.header, lines: out)
    }
}

extension DiffLine {
    init(kind: String, oldLine: UInt32?, newLine: UInt32?, content: String) {
        let json: [String: Any?] = ["kind": kind, "old_line": oldLine, "new_line": newLine, "content": content]
        let data = try! JSONSerialization.data(withJSONObject: json.compactMapValues { $0 })
        self = try! JSONDecoder().decode(DiffLine.self, from: data)
    }
}

extension DiffHunk {
    init(header: String, lines: [DiffLine]) {
        struct Box: Encodable { let header: String; let lines: [DiffLine] }
        let data = try! JSONEncoder().encode(Box(header: header, lines: lines))
        self = try! JSONDecoder().decode(DiffHunk.self, from: data)
    }
}

/// Barre d'outils de l'onglet Code : portée, fichiers de test masqués, Diff options, Stacked / Split.
struct PrCodeToolbar: View {
    @Environment(\.colorScheme) private var scheme
    let scopeTitle: String
    let commits: [ForgeTimelineEntry]
    let hiddenTests: Int
    let viewed: Int
    let total: Int
    let onScope: (ForgeTimelineEntry?) -> Void
    let onExpandAll: () -> Void
    let onCollapseAll: () -> Void
    @AppStorage(PrCodePrefs.layout) private var layout = "stacked"
    @AppStorage(PrCodePrefs.wrap) private var wrap = false
    @AppStorage(PrCodePrefs.hideWhitespace) private var hideWhitespace = false
    @AppStorage(PrCodePrefs.hideTests) private var hideTests = false
    @AppStorage(PrCodePrefs.fileTree) private var fileTree = true

    var body: some View {
        HStack(spacing: 8) {
            if !commits.isEmpty {
                Menu {
                    Button("All commits") { onScope(nil) }
                    Divider()
                    ForEach(commits) { c in
                        Button("\(c.text)  \(c.detail ?? "")") { onScope(c) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(scopeTitle).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(FStyle.pill(scheme), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Diff scope: \(scopeTitle)")
            }
            // « viewed in {app} » quand l'hôte ne garde pas les coches ; ici elles restent sur ce Mac.
            Text("\(viewed)/\(total) viewed in Fondation").font(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
                .help("GitHub's own record of viewed files is not read here, so these ticks are kept by Fondation on this Mac. The host's own web UI will not show them.")
                .help("These ticks are kept here, not on the host")
            if hiddenTests > 0 {
                Text(hiddenTests == 1 ? "1 test file hidden" : "\(hiddenTests) test files hidden")
                    .font(FStyle.small).foregroundStyle(FStyle.textDim(scheme))
            }
            Spacer()
            Picker("Diff layout", selection: $layout) {
                Image(systemName: "rectangle.split.1x2").tag("stacked").help("Stacked diff view").accessibilityLabel("Stacked diff view")
                Image(systemName: "rectangle.split.2x1").tag("split").help("Split diff view").accessibilityLabel("Split diff view")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityLabel("Diff layout")
            Menu {
                Button(hideWhitespace ? "Show whitespace changes" : "Hide whitespace changes") { hideWhitespace.toggle() }
                Button(wrap ? "Disable line wrapping" : "Enable line wrapping") { wrap.toggle() }
                Button(hideTests ? "Show test files" : "Hide test files") { hideTests.toggle() }
                Button(fileTree ? "Hide file tree" : "Show file tree") { fileTree.toggle() }
                Divider()
                Button("Expand all files", action: onExpandAll)
                Button("Collapse all files", action: onCollapseAll)
            } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 12))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Diff options").accessibilityLabel("Diff options")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

/// Case "Viewed" d'une ligne de la liste des fichiers ("Changed" si le fichier a bougé depuis le coche).
struct PrViewedCheckbox: View {
    let pr: String
    let file: PrFileStat
    @Bindable var viewed: PrViewedFiles = .shared
    var body: some View {
        let stale = viewed.isStale(pr, file)
        Toggle("", isOn: Binding(get: { viewed.isViewed(pr, file) && !stale },
                                 set: { viewed.set(pr, file, viewed: $0) }))
            .toggleStyle(.checkbox).labelsHidden().controlSize(.small)
            .help(stale ? "This file has been pushed to since you marked it viewed." : (viewed.isViewed(pr, file) ? "Viewed" : "Viewed"))
            .accessibilityLabel(stale ? "Changed" : "Viewed")
            .accessibilityValue(viewed.isViewed(pr, file) && !stale ? "on" : "off")
    }
}

/// Ligne d'un diff côte à côte (Split) : gauche = ancienne version, droite = nouvelle.
struct PrSplitRow: Identifiable {
    let id: Int
    let left: DiffLine?
    let right: DiffLine?
}

func prSplitRows(_ lines: [DiffLine]) -> [PrSplitRow] {
    var rows: [PrSplitRow] = []
    var i = 0, n = 0
    while i < lines.count {
        let l = lines[i]
        if l.kind.hasPrefix("rem") || l.kind.hasPrefix("del") || l.kind.hasPrefix("add") {
            var rem: [DiffLine] = [], add: [DiffLine] = []
            while i < lines.count, lines[i].kind.hasPrefix("rem") || lines[i].kind.hasPrefix("del") { rem.append(lines[i]); i += 1 }
            while i < lines.count, lines[i].kind.hasPrefix("add") { add.append(lines[i]); i += 1 }
            for k in 0..<max(rem.count, add.count) {
                rows.append(PrSplitRow(id: n, left: k < rem.count ? rem[k] : nil, right: k < add.count ? add[k] : nil)); n += 1
            }
        } else {
            rows.append(PrSplitRow(id: n, left: l, right: l)); n += 1; i += 1
        }
    }
    return rows
}

// ── Commentaires : identifiants, auteur courant, état masqué (filtre "Resolved or dismissed", "Edit comment") ──

struct PrCommentMetaItem: Decodable, Equatable {
    let url: String
    let commentId: UInt64?
    let author: String
    let createdAt: String
    let minimized: Bool
    let reason: String?
    enum CodingKeys: String, CodingKey {
        case url, author, minimized, reason
        case commentId = "comment_id"
        case createdAt = "created_at"
    }
}

struct PrCommentMeta: Decodable, Equatable {
    let viewer: String?
    let comments: [PrCommentMetaItem]

    func item(author: String, createdAt: String) -> PrCommentMetaItem? {
        comments.first { $0.author == author && $0.createdAt == createdAt }
    }
    func item(for c: ForgeComment) -> PrCommentMetaItem? {
        comments.first { ($0.url == (c.url ?? "") && !$0.url.isEmpty) || ($0.author == c.author && $0.createdAt == c.createdAt) }
    }
}

func prFetchCommentMeta(base: URL, projectId: String, number: UInt64) async -> PrCommentMeta? {
    let url = base.appendingPathComponent("api/activity/projects/\(projectId)/prs/\(number)/comment-meta")
    guard let (data, resp) = try? await DaemonClient.shared.data(from: url),
          (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
    return try? JSONDecoder().decode(PrCommentMeta.self, from: data)
}

/// Enregistre un commentaire modifié (le bouton Save vaut confirmation). Renvoie le message d'erreur, ou nil.
func prEditComment(base: URL, projectId: String, id: UInt64, body: String) async -> String? {
    var req = URLRequest(url: base.appendingPathComponent("api/activity/projects/\(projectId)/comments/\(id)/edit"))
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["body": body, "confirmed": true])
    guard let (data, resp) = try? await DaemonClient.shared.data(for: req) else { return "The comment could not be saved" }
    if (resp as? HTTPURLResponse)?.statusCode == 200 { return nil }
    return String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "The comment could not be saved"
}

/// Boutons d'un commentaire (Summary et Timeline) : Add to chat, Edit comment (ses propres commentaires), Open on GitHub.
struct PrCommentActions: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    let body_: String
    let url: String?
    let canEdit: Bool
    let onAddToChat: () -> Void
    let onEdit: () -> Void
    var onFixInThread: (() -> Void)? = nil
    var onReact: ((String) -> Void)? = nil

    var body: some View {
        HStack(spacing: 2) {
            if let onReact { PrReactionButton(onReact: onReact) }
            Button(action: onAddToChat) { Image(systemName: "text.bubble").font(.system(size: 11)).frame(width: 20, height: 20) }
                .buttonStyle(.plain).help("Add to chat").accessibilityLabel("Add to chat")
            if canEdit {
                Button(action: onEdit) { Image(systemName: "pencil").font(.system(size: 11)).frame(width: 20, height: 20) }
                    .buttonStyle(.plain).help("Edit comment").accessibilityLabel("Edit comment")
            }
            if let u = url, let link = URL(string: u) {
                Button { openURL(link) } label: { Image(systemName: "arrow.up.right.square").font(.system(size: 11)).frame(width: 20, height: 20) }
                    .buttonStyle(.plain).help("Open on GitHub").accessibilityLabel("Open comment on host")
            }
            if let onFixInThread {
                Button(action: onFixInThread) { Image(systemName: "wrench.and.screwdriver").font(.system(size: 11)).frame(width: 20, height: 20) }
                    .buttonStyle(.plain).help("Fix in a thread").accessibilityLabel("Fix in a thread")
            }
        }
        .foregroundStyle(FStyle.fgMuted(scheme))
    }
}

/// Éditeur en place d'un commentaire ("Edit comment" : Save / Cancel).
struct PrCommentEditor: View {
    @Environment(\.colorScheme) private var scheme
    @State var text: String
    let saving: Bool
    let onSave: (String) -> Void
    let onCancel: () -> Void
    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextEditor(text: $text)
                .font(.system(size: 12.5)).frame(minHeight: 60, maxHeight: 160)
                .scrollContentBackground(.hidden).padding(6)
                .background(FStyle.pill(scheme), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Edit comment")
            HStack(spacing: 6) {
                Button("Cancel", action: onCancel)
                Button(saving ? "Saving" : "Save") { onSave(text) }.disabled(saving || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
            .controlSize(.small)
        }
    }
}

/// "Add to chat" d'un commentaire de PR : citation ajoutée au composer (gardée si le composer n'est pas affiché).
@MainActor
func prAddCommentToChat(number: UInt64, author: String, body: String) {
    let quoted = body.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
    NotificationCenter.default.post(name: .fondationAddToChat, object: "PR #\(number), \(author):\n\(quoted)")
}

/// Réactions (`vc` : thumbs-up, thumbs-down, laugh, hooray, confused, heart, rocket, eyes).
let prReactions: [(id: String, emoji: String)] = [("thumbs-up", "👍"), ("thumbs-down", "👎"), ("laugh", "😄"), ("hooray", "🎉"),
                                                 ("confused", "😕"), ("heart", "❤️"), ("rocket", "🚀"), ("eyes", "👀")]

/// "Add a reaction" sur un commentaire. Renvoie le message d'erreur, ou nil.
func prReact(base: URL, projectId: String, id: UInt64, reaction: String) async -> String? {
    var req = URLRequest(url: base.appendingPathComponent("api/activity/projects/\(projectId)/comments/\(id)/reactions"))
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["reaction": reaction, "confirmed": true])
    guard let (data, resp) = try? await DaemonClient.shared.data(for: req) else { return "Could not add the reaction" }
    if (resp as? HTTPURLResponse)?.statusCode == 200 { return nil }
    return String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "Could not add the reaction"
}

/// Bouton "Add a reaction" et sa palette de réactions.
struct PrReactionButton: View {
    @Environment(\.colorScheme) private var scheme
    let onReact: (String) -> Void
    @State private var open = false
    var body: some View {
        Button { open.toggle() } label: { Image(systemName: "face.smiling").font(.system(size: 11)).frame(width: 20, height: 20) }
            .buttonStyle(.plain).help("Add a reaction").accessibilityLabel("Add a reaction")
            .popover(isPresented: $open, arrowEdge: .top) {
                HStack(spacing: 2) {
                    ForEach(prReactions, id: \.id) { r in
                        Button { open = false; onReact(r.id) } label: { Text(r.emoji).font(.system(size: 15)).frame(width: 26, height: 26) }
                            .buttonStyle(.plain).accessibilityLabel(r.id)
                    }
                }
                .padding(6)
            }
    }
}
