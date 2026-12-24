import SwiftUI

// Section « Memories » de Réglages > Memory, sur Mac, iPhone et iPad (#15) : liste par portée avec
// recherche, onglet Pending (approuver ou refuser ce que les agents ont appris), ajout, modification,
// épingle, historique, suppression, réglages d'injection et d'extraction, modèle et import.
// La sauvegarde des conversations reste en dessous, sans changement.

public struct CentralMemorySection: View {
    @Bindable var model: CentralMemoryModel
    let baseURL: URL
    let projects: [Project]
    let compact: Bool
    /// Opens the chat a memory comes from.
    let openChat: ((String) -> Void)?
    @Environment(\.colorScheme) private var scheme
    @State private var editing: CentralMemoryEditTarget?
    @State private var historyOf: CentralMemory?
    @State private var unused: CentralMemoryUnusedSheet.Kind?
    @State private var confirmDelete: CentralMemory?
    @State private var confirmForget: String?
    @State private var searchTask: Task<Void, Never>?

    public init(model: CentralMemoryModel, baseURL: URL, projects: [Project], compact: Bool = false,
                openChat: ((String) -> Void)? = nil) {
        self.model = model
        self.baseURL = baseURL
        self.projects = projects
        self.compact = compact
        self.openChat = openChat
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: compact ? 22 : 16, style: .continuous) }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 18 : 16) {
            header
            if let problem = model.problem {
                problemCard(problem)
            } else if !model.loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(24)
            } else {
                switch model.tab {
                case .memories: memoriesList
                case .pending: pendingList
                }
                CentralMemorySettingsCards(model: model, compact: compact)
            }
        }
        .task(id: baseURL) { await model.follow(baseURL) }
        .sheet(item: $editing) { target in
            CentralMemoryEditor(model: model, target: target, projects: projects)
        }
        .sheet(item: $historyOf) { m in
            CentralMemoryHistorySheet(model: model, memory: m)
        }
        .sheet(item: $unused) { CentralMemoryUnusedSheet(model: model, kind: $0) }
        .confirmationDialog("Delete this memory?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { m in
            Button("Delete", role: .destructive) { Task { await model.delete(m) } }
                .accessibilityIdentifier("central-memory-delete-confirm")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Agents stop reading it on their next turn. This cannot be undone.")
        }
        .confirmationDialog("Forget everything here?", isPresented: Binding(get: { confirmForget != nil }, set: { if !$0 { confirmForget = nil } }),
                            titleVisibility: .visible, presenting: confirmForget) { scope in
            Button("Forget everything", role: .destructive) { Task { await model.forget(scope: scope) } }
            Button("Cancel", role: .cancel) {}
        } message: { scope in
            Text("\(model.scopeLabel(scope)): every memory is deleted, the ones to review too. This cannot be undone.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("central-memory")
    }

    private func problemCard(_ problem: CentralMemoryModel.Problem) -> some View {
        CentralMemoryCard(title: nil, compact: compact) {
            CentralMemoryRow(compact: compact) {
                Text(CentralMemoryModel.line(problem))
                    .textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if problem != .outdated, problem != .limited {
                    CentralMemoryPill(title: "Try again") { Task { await model.refresh() } }
                        .accessibilityIdentifier("central-memory-retry")
                }
            }
        }
    }

    // MARK: En-tête

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                CentralMemoryTabs(tab: $model.tab, pendingCount: model.pendingCount)
                    .frame(maxWidth: compact ? .infinity : 300)
                    .accessibilityIdentifier("central-memory-tabs")
                Spacer(minLength: 0)
                CentralMemoryIconButton(icon: "plus", label: "Add a memory") { editing = .new }
                    .disabled(!model.loaded)
                    .accessibilityIdentifier("central-memory-add")
            }
            if model.tab == .memories {
                searchField
            }
            if let e = model.error {
                Text(e).textFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").glyphFont(13).foregroundStyle(FStyle.textMuted(scheme))
            CentralMemoryField(prompt: "Search memories", text: $model.query)
                .textFont(14)
                .autocorrectionDisabled()
                .onChange(of: model.query) { _, _ in
                    searchTask?.cancel()
                    searchTask = Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        await model.refresh()
                    }
                }
                .accessibilityIdentifier("central-memory-search")
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(FStyle.textMuted(scheme))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, compact ? 12 : 9)
        .centralMemoryGlass(Capsule(style: .continuous))
    }

    // MARK: Listes

    @ViewBuilder private var memoriesList: some View {
        let groups = model.grouped
        if groups.isEmpty {
            CentralMemoryCard(title: nil, compact: compact) {
                CentralMemoryRow(compact: compact) {
                    Text(model.query.isEmpty
                         ? "No memories yet. Agents remember facts you approve, and you can add your own with +."
                         : "No memory matches this search.")
                        .textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            ForEach(groups, id: \.scope) { g in
                CentralMemoryCard(title: model.scopeLabel(g.scope),
                                  forget: g.scope == "user" ? nil : { confirmForget = g.scope }, compact: compact) {
                    ForEach(Array(g.items.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { CentralMemoryDivider() }
                        memoryRow(m)
                    }
                }
            }
        }
        if model.hasMore {
            CentralMemoryPill(title: "Show more") { Task { await model.showMore() } }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("central-memory-more")
        }
        let kinds = CentralMemoryUnusedSheet.Kind.allCases.filter { !$0.list(model).isEmpty }
        if !kinds.isEmpty, model.query.isEmpty {
            CentralMemoryCard(title: nil, info: "Agents no longer get them: hidden after 90 days without use, past once replaced or no longer true.",
                              compact: compact) {
                ForEach(kinds) { kind in
                    if kind != kinds.first { CentralMemoryDivider() }
                    unusedRow(kind)
                }
            }
        }
    }

    private func unusedRow(_ kind: CentralMemoryUnusedSheet.Kind) -> some View {
        Button { unused = kind } label: {
            CentralMemoryRow(compact: compact) {
                Text(kind.count(kind.list(model).count))
                    .textFont(14).foregroundStyle(FStyle.text(scheme))
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").glyphFont(11, weight: .semibold).foregroundStyle(FStyle.textMuted(scheme))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("central-memory-\(kind.rawValue)")
    }

    private func memoryRow(_ m: CentralMemory) -> some View {
        CentralMemoryRow(compact: compact) {
            VStack(alignment: .leading, spacing: 4) {
                Text(m.text).textFont(14).foregroundStyle(FStyle.text(scheme))
                    .lineLimit(6).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                metaLine(m)
            }
            Spacer(minLength: 6)
            CentralMemoryMenu {
                Button { editing = .edit(m) } label: { Label("Edit", systemImage: "pencil") }
                Button { Task { await model.setPinned(m, !m.pinned) } } label: {
                    Label(m.pinned ? "Unpin" : "Pin", systemImage: m.pinned ? "pin.slash" : "pin")
                }
                Button { historyOf = m } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                openChatButton(m)
                Divider()
                Button(role: .destructive) { confirmDelete = m } label: { Label("Delete", systemImage: "trash") }
            }
            .frame(width: compact ? 44 : 28, height: compact ? 44 : 28)
            .accessibilityLabel("Memory actions")
        }
        .accessibilityIdentifier("central-memory-row")
    }

    @ViewBuilder private func openChatButton(_ m: CentralMemory) -> some View {
        if let openChat, let id = model.chat(of: m) {
            Button { openChat(id) } label: { Label("Open chat", systemImage: "bubble.left") }
        }
    }

    private func metaLine(_ m: CentralMemory) -> some View {
        HStack(spacing: 6) {
            if m.pinned {
                Image(systemName: "pin.fill").glyphFont(10).foregroundStyle(FStyle.textMuted(scheme))
                    .accessibilityLabel("Pinned")
            }
            let parts = [model.sourceLabel(m.source), m.subject].filter { !$0.isEmpty }
            Text(parts.joined(separator: " · ")).textFont(12).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
        }
    }

    @ViewBuilder private var pendingList: some View {
        if model.pending.isEmpty {
            CentralMemoryCard(title: nil, compact: compact) {
                CentralMemoryRow(compact: compact) {
                    Text("Nothing to review. What agents learn in chats waits here until you approve it.")
                        .textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            CentralMemoryCard(title: nil, compact: compact) {
                ForEach(Array(model.pending.enumerated()), id: \.element.id) { i, m in
                    if i > 0 { CentralMemoryDivider() }
                    CentralMemoryRow(compact: compact) { pendingRow(m) }
                }
            }
        }
    }

    /// On a phone the buttons go under the text, so that the text keeps the width.
    @ViewBuilder private func pendingRow(_ m: CentralMemory) -> some View {
        if compact {
            VStack(alignment: .leading, spacing: 8) {
                pendingText(m)
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    pendingButtons(m)
                }
            }
        } else {
            pendingText(m)
            Spacer(minLength: 6)
            pendingButtons(m)
        }
    }

    private func pendingText(_ m: CentralMemory) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(m.text).textFont(14).foregroundStyle(FStyle.text(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if let old = model.replacedText(m) {
                Text("Replaces: \(old)").textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("central-memory-replaces")
            }
            Text([model.scopeLabel(m.scope), model.sourceLabel(m.source)].filter { !$0.isEmpty }.joined(separator: " · "))
                .textFont(12).foregroundStyle(FStyle.textMuted(scheme))
        }
    }

    @ViewBuilder private func pendingButtons(_ m: CentralMemory) -> some View {
        CentralMemoryMenu {
            Button { editing = .edit(m) } label: { Label("Edit", systemImage: "pencil") }
            openChatButton(m)
        }
        .frame(width: compact ? 44 : 28, height: 44)
        .accessibilityLabel("Memory actions")
        CentralMemoryIconButton(icon: "xmark", label: "Decline") { Task { await model.reject(m) } }
            .accessibilityIdentifier("central-memory-reject")
        CentralMemoryIconButton(icon: "checkmark", label: "Approve", prominent: true) { Task { await model.approve(m) } }
            .accessibilityIdentifier("central-memory-approve")
    }
}

/// Ajout ou modification d'un souvenir.
enum CentralMemoryEditTarget: Identifiable {
    case new
    case edit(CentralMemory)
    var id: String {
        switch self {
        case .new: "new"
        case .edit(let m): m.id
        }
    }
}
