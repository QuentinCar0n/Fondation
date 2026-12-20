import SwiftUI

// Résolution des conflits de merge et de rebase du fil (Mac et iOS).
// Routes : crate fondation-remote, merge_conflicts.rs (git merge-file, ls-files -u, rerere).
// Bloque le commit tant qu'il reste des marqueurs et confie « Resolve conflicts » à un agent ;
// Fondation garde ce bouton (fiche PR) et ajoute ici la résolution à la main.

public struct MergeConflictFile: Codable, Sendable, Hashable, Identifiable {
    public let path: String
    public let kind: String
    public let resolved: Bool
    public var id: String { path }

    /// Libellé court du type de conflit (statuts git de `git status`).
    public var kindLabel: String {
        switch kind {
        case "both-modified": "Both modified"
        case "both-added": "Both added"
        case "deleted-by-us": "Deleted by us"
        case "deleted-by-them": "Deleted by them"
        case "added-by-us": "Added by us"
        case "added-by-them": "Added by them"
        default: "Both deleted"
        }
    }
}

public struct MergeConflictState: Codable, Sendable, Equatable {
    public let operation: String?
    public let oursLabel: String?
    public let theirsLabel: String?
    public let step: Int?
    public let totalSteps: Int?
    public let files: [MergeConflictFile]
    public let unresolved: Int
    public let canContinue: Bool

    enum CodingKeys: String, CodingKey {
        case operation, step, files, unresolved
        case oursLabel = "ours_label", theirsLabel = "theirs_label", totalSteps = "total_steps", canContinue = "can_continue"
    }

    public var inProgress: Bool { operation != nil }

    /// « Merging feature into main », « Rebasing onto main (step 1 of 3) ».
    public var title: String {
        let ours = oursLabel ?? "HEAD"
        let theirs = theirsLabel ?? "the other side"
        switch operation {
        case "merge": return "Merging \(theirs) into \(ours)"
        case "rebase":
            if let step, let totalSteps { return "Rebasing onto \(ours) (step \(step) of \(totalSteps))" }
            return "Rebasing onto \(ours)"
        case "cherry-pick": return "Cherry-picking \(theirs)"
        case "revert": return "Reverting \(theirs)"
        default: return "No merge in progress"
        }
    }
}

public enum MergeConflictSegment: Codable, Sendable, Hashable {
    case common(String)
    case conflict(index: Int, ours: String, base: String, theirs: String)

    enum CodingKeys: String, CodingKey { case kind, text, index, ours, base, theirs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if try c.decode(String.self, forKey: .kind) == "conflict" {
            self = .conflict(index: try c.decode(Int.self, forKey: .index), ours: try c.decode(String.self, forKey: .ours),
                             base: try c.decode(String.self, forKey: .base), theirs: try c.decode(String.self, forKey: .theirs))
        } else {
            self = .common(try c.decode(String.self, forKey: .text))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .common(let t): try c.encode("common", forKey: .kind); try c.encode(t, forKey: .text)
        case let .conflict(i, o, b, t):
            try c.encode("conflict", forKey: .kind); try c.encode(i, forKey: .index)
            try c.encode(o, forKey: .ours); try c.encode(b, forKey: .base); try c.encode(t, forKey: .theirs)
        }
    }
}

public struct MergeConflictFileDetail: Codable, Sendable, Equatable {
    public let path: String
    public let kind: String
    public let resolved: Bool
    public let binary: Bool
    public let base: String?
    public let ours: String?
    public let theirs: String?
    public let working: String?
    public let segments: [MergeConflictSegment]
    public let conflictCount: Int

    enum CodingKeys: String, CodingKey {
        case path, kind, resolved, binary, base, ours, theirs, working, segments
        case conflictCount = "conflict_count"
    }
}

public struct MergeConflictActionResult: Codable, Sendable {
    public let outcome: String
    public let message: String
    public let state: MergeConflictState
}

extension FondationStoreViewModel {
    private func conflictRequest(_ threadId: String, _ suffix: String, method: String = "GET",
                                 query: [URLQueryItem] = [], body: [String: Any]? = nil) async -> (Int, Data) {
        var comps = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)/conflicts\(suffix)"),
                                  resolvingAgainstBaseURL: false)
        if !query.isEmpty { comps?.queryItems = query }
        guard let url = comps?.url else { return (0, Data()) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 90
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return await DaemonClient.shared.statusAndData(for: req)
    }

    private static func message(_ data: Data, fallback: String) -> String {
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? fallback : text
    }

    public func mergeConflictState(threadId: String) async -> MergeConflictState? {
        let (code, data) = await conflictRequest(threadId, "")
        guard code == 200 else { return nil }
        return try? JSONDecoder().decode(MergeConflictState.self, from: data)
    }

    public func mergeConflictFile(threadId: String, path: String) async -> Result<MergeConflictFileDetail, MergeConflictError> {
        let (code, data) = await conflictRequest(threadId, "/file", query: [URLQueryItem(name: "path", value: path)])
        guard code == 200, let d = try? JSONDecoder().decode(MergeConflictFileDetail.self, from: data) else {
            return .failure(MergeConflictError(message: Self.message(data, fallback: "Could not load the conflict.")))
        }
        return .success(d)
    }

    /// `side` ("ours"/"theirs"), `choices` (un par bloc), `content` (édition à la main) ou `markOnly`.
    public func resolveMergeConflict(threadId: String, path: String, side: String? = nil, choices: [String]? = nil,
                                     custom: [Int: String] = [:], content: String? = nil, markOnly: Bool = false,
                                     force: Bool = false) async -> Result<MergeConflictState, MergeConflictError> {
        var body: [String: Any] = ["path": path, "mark_only": markOnly, "force": force]
        if let side { body["side"] = side }
        if let choices { body["choices"] = choices }
        if !custom.isEmpty { body["custom"] = Dictionary(uniqueKeysWithValues: custom.map { (String($0.key), $0.value) }) }
        if let content { body["content"] = content }
        let (code, data) = await conflictRequest(threadId, "/resolve", method: "POST", body: body)
        guard code == 200, let s = try? JSONDecoder().decode(MergeConflictState.self, from: data) else {
            return .failure(MergeConflictError(message: Self.message(data, fallback: "Could not resolve the file.")))
        }
        return .success(s)
    }

    /// `action` : "continue", "abort", ou "start" avec `operation` et `reference`.
    public func mergeConflictAction(threadId: String, _ action: String, operation: String? = nil,
                                    reference: String? = nil) async -> Result<MergeConflictActionResult, MergeConflictError> {
        var body: [String: Any] = [:]
        if let operation { body["operation"] = operation }
        if let reference { body["reference"] = reference }
        let (code, data) = await conflictRequest(threadId, "/\(action)", method: "POST", body: body)
        guard code == 200, let r = try? JSONDecoder().decode(MergeConflictActionResult.self, from: data) else {
            return .failure(MergeConflictError(message: Self.message(data, fallback: "Git refused the action.")))
        }
        if let pid = activeProject?.id { await refreshGit(projectId: pid) }
        await refreshDiff(threadId: threadId)
        return .success(r)
    }
}

public struct MergeConflictError: Error, Sendable { public let message: String }

/// Bandeau en tête du panneau diff quand le worktree du fil a un merge ou un rebase en cours.
public struct MergeConflictBanner: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var state: MergeConflictState?
    @State private var presenting = false

    public init(store: FondationStoreViewModel) { self.store = store }

    private func reload() async {
        guard let tid = store.selectedThreadId else { state = nil; return }
        state = await store.mergeConflictState(threadId: tid)
    }

    public var body: some View {
        Group {
            if let state, state.inProgress {
                HStack(spacing: 8) {
                    Image(systemName: state.unresolved > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(state.unresolved > 0 ? Color.orange : FStyle.added)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(state.title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        Text(state.unresolved == 0 ? "All conflicts resolved"
                             : state.unresolved == 1 ? "1 file with conflicts" : "\(state.unresolved) files with conflicts")
                            .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                    }
                    Spacer(minLength: 4)
                    Button(state.unresolved > 0 ? "Resolve conflicts" : "Review") { presenting = true }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FStyle.pill(scheme).opacity(0.6))
                .accessibilityElement(children: .combine)
            }
        }
        .task(id: store.selectedThreadId) { await reload() }
        .onChange(of: store.currentDiffs.map(\.path)) { _, _ in Task { await reload() } }
        .sheet(isPresented: $presenting, onDismiss: { Task { await reload() } }) {
            if let tid = store.selectedThreadId {
                MergeConflictsView(store: store, threadId: tid)
            }
        }
    }
}

/// Fenêtre de résolution : fichiers à gauche, blocs ours / base / theirs à droite.
public struct MergeConflictsView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var hSize
    @Bindable var store: FondationStoreViewModel
    let threadId: String

    @State private var state: MergeConflictState?
    @State private var selected: String?
    @State private var detail: MergeConflictFileDetail?
    /// Choix par bloc, indexés comme les blocs `conflict`.
    @State private var choices: [Int: String] = [:]
    @State private var custom: [Int: String] = [:]
    @State private var editingBlock: Int?
    @State private var manual = false
    @State private var manualText = ""
    @State private var showBase = false
    @State private var busy = false
    @State private var error: String?
    @State private var confirmAbort = false

    public init(store: FondationStoreViewModel, threadId: String) {
        self.store = store
        self.threadId = threadId
    }

    private var compact: Bool {
        #if os(iOS)
        hSize == .compact
        #else
        false
        #endif
    }

    private var allChosen: Bool {
        guard let detail else { return false }
        return detail.conflictCount > 0 && (0..<detail.conflictCount).allSatisfy { choices[$0] != nil }
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(FStyle.removed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .textSelection(.enabled)
            }
            if let state, !state.inProgress {
                Text("No merge or rebase in progress.")
                    .font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if compact {
                if selected == nil { fileList } else { fileDetail }
            } else {
                HStack(spacing: 0) {
                    fileList.frame(width: 230)
                    Rectangle().fill(FStyle.divider(scheme)).frame(width: 1)
                    fileDetail.frame(maxWidth: .infinity)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 860, minHeight: 560)
        #endif
        .background(FStyle.canvas(scheme))
        .task { await reload() }
        .confirmationDialog("Abort the \(state?.operation ?? "merge")?", isPresented: $confirmAbort) {
            Button("Abort", role: .destructive) { Task { await act("abort") } }
        } message: {
            Text("Git restores the branch as it was before. Resolutions made here are lost.")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if compact && selected != nil {
                Button { selected = nil; detail = nil } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.plain).accessibilityLabel("Back to files")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(state?.title ?? "Merge conflicts").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if let s = state, s.inProgress {
                    Text(s.unresolved == 0 ? "Every file is resolved. Continue to finish."
                         : "\(s.unresolved) of \(s.files.count) files left")
                        .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                }
            }
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            if state?.inProgress == true {
                Button("Abort") { confirmAbort = true }.disabled(busy)
                Button(state?.operation == "merge" ? "Commit merge" : "Continue") { Task { await act("continue") } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || state?.canContinue != true)
            }
            Button("Done") { dismiss() }
        }
        .controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var fileList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(state?.files ?? []) { f in
                    Button { open(f.path) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: f.resolved ? "checkmark.circle.fill" : "exclamationmark.triangle")
                                .foregroundStyle(f.resolved ? FStyle.added : Color.orange)
                                .font(.system(size: 11.5))
                            VStack(alignment: .leading, spacing: 1) {
                                Text((f.path as NSString).lastPathComponent).font(.system(size: 12.5))
                                    .foregroundStyle(FStyle.text(scheme)).lineLimit(1)
                                Text(f.resolved ? "Resolved" : f.kindLabel)
                                    .font(.system(size: 10.5)).foregroundStyle(FStyle.textMuted(scheme))
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(selected == f.path ? FStyle.selectedRow(scheme) : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(f.path), \(f.resolved ? "resolved" : f.kindLabel)")
                    .accessibilityAddTraits(selected == f.path ? .isSelected : [])
                }
            }
            .padding(8)
        }
        .background(FStyle.sidebarOpaque(scheme))
    }

    @ViewBuilder private var fileDetail: some View {
        if let detail {
            VStack(spacing: 0) {
                fileToolbar(detail)
                Rectangle().fill(FStyle.divider(scheme)).frame(height: 1)
                if manual {
                    TextEditor(text: $manualText)
                        .font(.system(size: 12, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                } else if detail.resolved {
                    ScrollView {
                        Text(detail.working ?? "File removed")
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                            .textSelection(.enabled)
                    }
                } else if detail.binary || detail.segments.isEmpty {
                    VStack(spacing: 8) {
                        Text(detail.binary ? "Binary file: keep one side." : "One side deleted this file: keep or delete it.")
                            .font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                        HStack {
                            Button(detail.ours == nil && !detail.binary ? "Delete (ours)" : "Keep ours") { Task { await resolveSide("ours") } }
                            Button(detail.theirs == nil && !detail.binary ? "Delete (theirs)" : "Keep theirs") { Task { await resolveSide("theirs") } }
                        }
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(detail.segments.enumerated()), id: \.offset) { _, seg in
                                segmentView(seg)
                            }
                        }
                        .padding(12)
                    }
                }
            }
        } else if selected != nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text("Select a file to resolve.")
                .font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func fileToolbar(_ d: MergeConflictFileDetail) -> some View {
        HStack(spacing: 8) {
            Text(d.path).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
            if !d.resolved && d.conflictCount > 0 {
                Text(d.conflictCount == 1 ? "1 conflict" : "\(d.conflictCount) conflicts")
                    .font(.system(size: 11)).foregroundStyle(FStyle.textMuted(scheme))
            }
            Spacer(minLength: 4)
            if manual {
                Button("Cancel") { manual = false }
                Button("Save and mark resolved") { Task { await resolve(content: manualText) } }
                    .disabled(busy)
            } else if !d.resolved {
                if !d.segments.isEmpty {
                    Toggle("Base", isOn: $showBase).toggleStyle(.button)
                        .help("Show the common ancestor")
                }
                Menu("Accept all") {
                    Button("Accept all ours (\(state?.oursLabel ?? "HEAD"))") { Task { await resolveSide("ours") } }
                    Button("Accept all theirs (\(state?.theirsLabel ?? "incoming"))") { Task { await resolveSide("theirs") } }
                    if !d.segments.isEmpty {
                        Divider()
                        Button("Ours for every block") { fill("ours") }
                        Button("Theirs for every block") { fill("theirs") }
                        Button("Both for every block") { fill("both") }
                    }
                }
                .fixedSize()
                if !d.binary {
                    Button("Edit") { manualText = d.working ?? ""; manual = true }
                        .help("Edit the file by hand")
                    Button("Mark as resolved") { Task { await resolve(markOnly: true) } }
                        .help("Stage the file as it is on disk; refused while conflict markers remain")
                }
                if !d.segments.isEmpty {
                    Button("Apply") { Task { await applyChoices() } }
                        .disabled(!allChosen || busy)
                        .help(allChosen ? "Write the chosen blocks and stage the file" : "Pick a side for every block")
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder private func segmentView(_ seg: MergeConflictSegment) -> some View {
        switch seg {
        case .common(let text):
            commonView(text)
        case let .conflict(index, ours, base, theirs):
            conflictBlock(index: index, ours: ours, base: base, theirs: theirs)
        }
    }

    /// Texte commun : trois lignes de contexte de chaque côté, le reste replié.
    private func commonView(_ text: String) -> some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let trimmed = lines.last == "" ? Array(lines.dropLast()) : lines
        let shown: [String] = trimmed.count <= 7 ? trimmed : Array(trimmed.prefix(3)) + ["⋯ \(trimmed.count - 6) unchanged lines"] + Array(trimmed.suffix(3))
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, l in
                Text(l.isEmpty ? " " : l).font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(l.hasPrefix("⋯ ") ? FStyle.textDim(scheme) : FStyle.textMuted(scheme))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 6)
    }

    private func conflictBlock(index: Int, ours: String, base: String, theirs: String) -> some View {
        let choice = choices[index]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Conflict \(index + 1)").font(.system(size: 11.5, weight: .semibold))
                if let choice { Text("· \(choiceLabel(choice))").font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme)) }
                Spacer()
                ForEach([("ours", "Ours"), ("theirs", "Theirs"), ("both", "Both")] + (showBase ? [("base", "Base")] : []), id: \.0) { key, label in
                    Button(label) { choices[index] = key; editingBlock = nil }
                        .buttonStyle(.bordered)
                        .tint(choice == key ? FStyle.accent(scheme) : nil)
                        .accessibilityAddTraits(choice == key ? .isSelected : [])
                }
                Button("Edit") {
                    custom[index] = custom[index] ?? ours
                    choices[index] = "custom"
                    editingBlock = index
                }
                .buttonStyle(.bordered)
                .tint(choice == "custom" ? FStyle.accent(scheme) : nil)
            }
            .controlSize(.mini)
            if editingBlock == index {
                TextEditor(text: Binding(get: { custom[index] ?? "" }, set: { custom[index] = $0 }))
                    .font(.system(size: 11.5, design: .monospaced))
                    .frame(minHeight: 80)
                    .scrollContentBackground(.hidden)
                    .background(FStyle.codeBg(scheme), in: RoundedRectangle(cornerRadius: 6))
            }
            let panes = [("Ours", state?.oursLabel, ours, FStyle.added), ("Theirs", state?.theirsLabel, theirs, Color.blue)]
                + (showBase ? [("Base", nil as String?, base, FStyle.textMuted(scheme))] : [])
            let layout = compact ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(alignment: .top, spacing: 6))
            layout {
                ForEach(panes, id: \.0) { title, label, text, tint in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(label.map { "\(title) · \($0)" } ?? title)
                            .font(.system(size: 10.5, weight: .medium)).foregroundStyle(tint).lineLimit(1)
                        Text(text.isEmpty ? "(empty)" : text.hasSuffix("\n") ? String(text.dropLast()) : text)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(text.isEmpty ? FStyle.textDim(scheme) : FStyle.text(scheme))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(choice == title.lowercased() ? tint.opacity(0.7) : FStyle.hairline(scheme)))
                }
            }
        }
        .padding(10)
        .background(FStyle.cardBg(scheme), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(FStyle.cardBorder(scheme)))
    }

    private func choiceLabel(_ c: String) -> String {
        switch c {
        case "ours": "ours"
        case "theirs": "theirs"
        case "both": "ours then theirs"
        case "base": "base"
        default: "edited"
        }
    }

    private func fill(_ key: String) {
        guard let detail else { return }
        for i in 0..<detail.conflictCount { choices[i] = key }
    }

    private func open(_ path: String) {
        selected = path
        detail = nil
        choices = [:]
        custom = [:]
        editingBlock = nil
        manual = false
        error = nil
        Task {
            switch await store.mergeConflictFile(threadId: threadId, path: path) {
            case .success(let d): if selected == path { detail = d }
            case .failure(let e): error = e.message
            }
        }
    }

    private func reload() async {
        state = await store.mergeConflictState(threadId: threadId)
        if selected == nil, !compact, let first = state?.files.first(where: { !$0.resolved }) ?? state?.files.first {
            open(first.path)
        }
    }

    private func after(_ r: Result<MergeConflictState, MergeConflictError>) async {
        busy = false
        switch r {
        case .success(let s):
            state = s
            manual = false
            error = nil
            // Fichier suivant encore en conflit.
            if let next = s.files.first(where: { !$0.resolved }) { open(next.path) } else if let sel = selected { open(sel) }
            await store.refreshDiff(threadId: threadId)
        case .failure(let e):
            error = e.message
        }
    }

    private func resolveSide(_ side: String) async {
        guard let path = selected else { return }
        busy = true
        await after(await store.resolveMergeConflict(threadId: threadId, path: path, side: side))
    }

    private func applyChoices() async {
        guard let path = selected, let detail else { return }
        busy = true
        let list = (0..<detail.conflictCount).map { choices[$0] ?? "ours" }
        await after(await store.resolveMergeConflict(threadId: threadId, path: path, choices: list, custom: custom))
    }

    private func resolve(content: String? = nil, markOnly: Bool = false) async {
        guard let path = selected else { return }
        busy = true
        await after(await store.resolveMergeConflict(threadId: threadId, path: path, content: content, markOnly: markOnly))
    }

    private func act(_ action: String) async {
        busy = true
        let r = await store.mergeConflictAction(threadId: threadId, action)
        busy = false
        switch r {
        case .success(let res):
            state = res.state
            error = nil
            selected = nil
            detail = nil
            if res.outcome == "done" { dismiss() } else { await reload() }
        case .failure(let e):
            error = e.message
        }
    }
}
