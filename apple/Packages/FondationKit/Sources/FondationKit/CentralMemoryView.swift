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
    @Environment(\.colorScheme) private var scheme
    @State private var editing: CentralMemoryEditTarget?
    @State private var historyOf: CentralMemory?
    @State private var confirmDelete: CentralMemory?
    @State private var searchTask: Task<Void, Never>?

    public init(model: CentralMemoryModel, baseURL: URL, projects: [Project], compact: Bool = false) {
        self.model = model
        self.baseURL = baseURL
        self.projects = projects
        self.compact = compact
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: compact ? 22 : 16, style: .continuous) }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 18 : 16) {
            header
            if model.unavailable {
                CentralMemoryCard(title: nil, compact: compact) {
                    CentralMemoryRow(compact: compact) {
                        Text("The memory store is not available on this Mac yet. Update Fondation to use it.")
                            .font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                    }
                }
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
        .task { await model.load(baseURL) }
        .sheet(item: $editing) { target in
            CentralMemoryEditor(model: model, target: target, projects: projects)
        }
        .sheet(item: $historyOf) { m in
            CentralMemoryHistorySheet(model: model, memory: m)
        }
        .confirmationDialog("Delete this memory?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { m in
            Button("Delete", role: .destructive) { Task { await model.delete(m) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Agents stop reading it on their next turn. This cannot be undone.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("central-memory")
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
                    .accessibilityIdentifier("central-memory-add")
            }
            if model.tab == .memories {
                searchField
            }
            if let e = model.error {
                Text(e).font(.system(size: 12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
            CentralMemoryField(prompt: "Search memories", text: $model.query)
                .font(.system(size: 14))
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
                        .font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            ForEach(groups, id: \.scope) { g in
                CentralMemoryCard(title: model.scopeLabel(g.scope), compact: compact) {
                    ForEach(Array(g.items.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { CentralMemoryDivider() }
                        memoryRow(m)
                    }
                }
            }
        }
    }

    private func memoryRow(_ m: CentralMemory) -> some View {
        CentralMemoryRow(compact: compact) {
            VStack(alignment: .leading, spacing: 4) {
                Text(m.text).font(.system(size: 14)).foregroundStyle(FStyle.text(scheme))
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
                Divider()
                Button(role: .destructive) { confirmDelete = m } label: { Label("Delete", systemImage: "trash") }
            }
            .frame(width: compact ? 44 : 28, height: compact ? 44 : 28)
            .accessibilityLabel("Memory actions")
        }
        .accessibilityIdentifier("central-memory-row")
    }

    private func metaLine(_ m: CentralMemory) -> some View {
        HStack(spacing: 6) {
            if m.pinned {
                Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(FStyle.textMuted(scheme))
                    .accessibilityLabel("Pinned")
            }
            let parts = [CentralMemoryModel.sourceLabel(m.source), m.subject].filter { !$0.isEmpty }
            Text(parts.joined(separator: " · ")).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
        }
    }

    @ViewBuilder private var pendingList: some View {
        if model.pending.isEmpty {
            CentralMemoryCard(title: nil, compact: compact) {
                CentralMemoryRow(compact: compact) {
                    Text("Nothing to review. What agents learn in chats waits here until you approve it.")
                        .font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            CentralMemoryCard(title: nil, compact: compact) {
                ForEach(Array(model.pending.enumerated()), id: \.element.id) { i, m in
                    if i > 0 { CentralMemoryDivider() }
                    CentralMemoryRow(compact: compact) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(m.text).font(.system(size: 14)).foregroundStyle(FStyle.text(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                            Text([model.scopeLabel(m.scope), CentralMemoryModel.sourceLabel(m.source)].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                        }
                        Spacer(minLength: 6)
                        CentralMemoryIconButton(icon: "xmark", label: "Decline") { Task { await model.reject(m) } }
                            .accessibilityIdentifier("central-memory-reject")
                        CentralMemoryIconButton(icon: "checkmark", label: "Approve", prominent: true) { Task { await model.approve(m) } }
                            .accessibilityIdentifier("central-memory-approve")
                    }
                }
            }
        }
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
