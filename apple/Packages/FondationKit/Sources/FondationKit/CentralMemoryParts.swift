import SwiftUI
import UniformTypeIdentifiers

// Pièces de la section Memories (#15) : cartes, rangées, bouton rond Liquid Glass de 44 pt,
// réglages (injection, budget, extraction, modèle, import), éditeur et historique.

struct CentralMemoryCard<Content: View>: View {
    let title: String?
    /// Stays under the card.
    var footer: String?
    /// Explains the card: behind the page's info button, or under the card where there is none.
    var info: String?
    /// The menu of a card of one project, bot or chat: forget all of it.
    var forget: (() -> Void)?
    let compact: Bool
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pageInfoHosted) private var infoHosted

    init(title: String?, footer: String? = nil, info: String? = nil, forget: (() -> Void)? = nil,
         compact: Bool, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.info = info
        self.forget = forget
        self.compact = compact
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 22 : 16, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                HStack(spacing: 8) {
                    Text(title).textFont(compact ? 13 : 12, weight: .medium).foregroundStyle(FStyle.textMuted(scheme))
                    if let forget {
                        Spacer(minLength: 0)
                        CentralMemoryMenu {
                            Button(role: .destructive, action: forget) { Label("Forget everything", systemImage: "trash") }
                        }
                        .frame(width: compact ? 44 : 28, height: compact ? 44 : 28)
                        .accessibilityLabel("Actions for \(title)")
                        .accessibilityIdentifier("central-memory-scope-menu")
                    }
                }
                .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .policySurface(shape, fallback: FStyle.cardBg(scheme), border: FStyle.cardBorder(scheme))
            if let under = footer ?? (infoHosted ? nil : info) {
                Text(under).textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            }
        }
        .pageInfoSection(title ?? "", infoHosted ? info : nil)
    }
}

struct CentralMemoryRow<Content: View>: View {
    let compact: Bool
    @ViewBuilder let content: Content

    init(compact: Bool, @ViewBuilder content: () -> Content) {
        self.compact = compact
        self.content = content()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) { content }
            .padding(.horizontal, 14).padding(.vertical, compact ? 12 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CentralMemoryDivider: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Rectangle().fill(FStyle.cardBorder(scheme).opacity(0.6)).frame(height: 0.5).padding(.leading, 14)
    }
}

/// Bouton rond Liquid Glass de 44 pt.
struct CentralMemoryIconButton: View {
    let icon: String
    let label: String
    var prominent = false
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .glyphFont(15, weight: .semibold)
                .foregroundStyle(prominent ? FStyle.canvas(scheme) : FStyle.fg(scheme))
                .frame(width: 44, height: 44)
                .background(prominent ? FStyle.fg(scheme) : Color.clear, in: Circle())
                .centralMemoryGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

struct CentralMemoryPill: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .textFont(13, weight: .semibold)
            .padding(.horizontal, 14).frame(minHeight: 44)
            .centralMemoryGlass(Capsule(style: .continuous), interactive: true)
    }
}

/// The memories as the daemon exports them.
struct CentralMemoryExport: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

// MARK: - Réglages, modèle et import

struct CentralMemorySettingsCards: View {
    @Bindable var model: CentralMemoryModel
    let compact: Bool
    @State private var exported: CentralMemoryExport?
    @State private var saving = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pageInfoHosted) private var infoHosted

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 18 : 16) {
            CentralMemoryCard(title: "How agents use memory",
                              footer: "Health data is never remembered. Lines that look like a secret are left out.",
                              compact: compact) {
                toggle("Give memories to agents", "Pinned memories and the best matches go before each message, for Claude, Codex and other agents.",
                       Binding(get: { model.config.inject }, set: { v in Task { await model.update(["inject": v]) } }),
                       id: "central-memory-inject")
                CentralMemoryDivider()
                CentralMemoryRow(compact: compact) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Memory budget").textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                        Text("\(model.config.budgetTokens) tokens per message at most")
                            .textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                    }
                    Spacer(minLength: 8)
                    if !ConversationMemorySettingsView.offscreen {
                        Stepper("", value: Binding(get: { model.config.budgetTokens },
                                                   set: { v in Task { await model.update(["budgetTokens": v]) } }),
                                in: 500...4000, step: 250)
                            .labelsHidden()
                            .accessibilityIdentifier("central-memory-budget")
                    }
                }
                CentralMemoryDivider()
                toggle("Learn from chats", "After a turn, new facts and preferences are proposed in Pending. Nothing is kept without your approval.",
                       Binding(get: { model.config.extract }, set: { v in Task { await model.update(["extract": v]) } }),
                       id: "central-memory-extract")
                if model.config.extract, let why = model.learningProblem {
                    CentralMemoryDivider()
                    CentralMemoryRow(compact: compact) {
                        Text("Nothing was learned lately. \(why)")
                            .textFont(12).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("central-memory-learning-problem")
                }
            }
            modelCard
            importCard
            exportCard
        }
        .fileExporter(isPresented: $saving, document: exported, contentType: .json, defaultFilename: "Fondation memories") { _ in exported = nil }
    }

    private func toggle(_ title: String, _ detail: String, _ b: Binding<Bool>, id: String) -> some View {
        CentralMemoryRow(compact: compact) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                if !infoHosted {
                    Text(detail).textFont(12).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            CentralMemorySwitch(isOn: b).accessibilityIdentifier(id)
        }
        .pageInfoNote(title, infoHosted ? detail : nil)
    }

    private var modelCard: some View {
        CentralMemoryCard(title: "Search by meaning", compact: compact) {
            CentralMemoryRow(compact: compact) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.phase.line(totalBytes: model.modelBytes))
                        .textFont(13).foregroundStyle(FStyle.text(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    if let p = model.phase.progress {
                        CentralMemoryProgress(value: p)
                    }
                }
                Spacer(minLength: 8)
                if model.phase.canDownload {
                    CentralMemoryPill(title: "Download") { Task { await model.downloadModel() } }
                        .accessibilityIdentifier("central-memory-download")
                }
            }
        }
    }

    private var importCard: some View {
        CentralMemoryCard(title: "Import",
                          info: "Reads Claude Code memory, CLAUDE.md, AGENTS.md, project and bot MEMORY.md. These files are never changed.",
                          compact: compact) {
            CentralMemoryRow(compact: compact) {
                VStack(alignment: .leading, spacing: 4) {
                    if let p = model.importPreview {
                        if p.added > 0 {
                            Text("\(p.added) memor\(p.added == 1 ? "y" : "ies") imported.")
                                .textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                        } else if p.total == 0 {
                            Text("Everything is already imported.").textFont(13).foregroundStyle(FStyle.text(scheme))
                        } else {
                            Text("\(p.total) new memor\(p.total == 1 ? "y" : "ies") found")
                                .textFont(13, weight: .medium).foregroundStyle(FStyle.text(scheme))
                            Text(p.byOrigin.sorted { $0.key < $1.key }
                                .map { "\(CentralMemoryImportPreview.origin($0.key)) \($0.value)" }.joined(separator: " · "))
                                .textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let left = p.leftOut {
                            Text(left).textFont(12).foregroundStyle(FStyle.textMuted(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("central-memory-import-left-out")
                        }
                    } else {
                        Text("Bring in what your agents already know.").textFont(13).foregroundStyle(FStyle.text(scheme))
                    }
                }
                Spacer(minLength: 8)
                if model.importing {
                    ProgressView().controlSize(.small)
                } else if let p = model.importPreview, p.added == 0, p.total > 0 {
                    CentralMemoryPill(title: "Import") { Task { await model.applyImport() } }.accessibilityIdentifier("central-memory-import-apply")
                } else {
                    CentralMemoryPill(title: "Check") { Task { await model.previewImport() } }.accessibilityIdentifier("central-memory-import-check")
                }
            }
        }
    }

    private var exportCard: some View {
        CentralMemoryCard(title: "Export", info: "A readable copy of every memory, not encrypted.", compact: compact) {
            CentralMemoryRow(compact: compact) {
                Text("Save every memory to a file").textFont(13).foregroundStyle(FStyle.text(scheme))
                Spacer(minLength: 8)
                CentralMemoryPill(title: "Export") {
                    Task {
                        guard let d = await model.export() else { return }
                        exported = CentralMemoryExport(data: d)
                        saving = true
                    }
                }
                .accessibilityIdentifier("central-memory-export")
            }
        }
    }
}

// MARK: - Éditeur

struct CentralMemoryEditor: View {
    @Bindable var model: CentralMemoryModel
    let target: CentralMemoryEditTarget
    let projects: [Project]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var text = ""
    @State private var scope = "user"
    @State private var pinned = false
    @State private var saving = false
    @State private var failure: String?

    private var isNew: Bool { if case .new = target { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(isNew ? "New memory" : "Edit memory").textFont(17, weight: .semibold)
                Spacer()
                CentralMemoryIconButton(icon: "xmark", label: "Cancel") { dismiss() }
                CentralMemoryIconButton(icon: "checkmark", label: "Save", prominent: true) { save() }
                    .disabled(saving || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("central-memory-save")
            }
            TextEditor(text: $text)
                .textFont(15)
                .scrollContentBackground(.hidden)
                .padding(10)
                .frame(minHeight: 120)
                .background(FStyle.codeBg(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityIdentifier("central-memory-text")
            if isNew {
                Picker("Applies to", selection: $scope) {
                    Text("Every chat").tag("user")
                    ForEach(projects, id: \.id) { p in Text(p.name).tag("project:\(p.id)") }
                }
                Toggle("Always give to agents (pin)", isOn: $pinned)
            }
            if let failure {
                Text(failure).textFont(12).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("central-memory-refusal")
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 460, height: 340)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .onAppear {
            if case .edit(let m) = target { text = m.text }
        }
    }

    private func save() {
        let t = text
        saving = true
        Task {
            // The text stays on screen until the Mac has it.
            failure = switch target {
            case .new: await model.add(text: t, scope: scope, pinned: pinned)
            case .edit(let m): await model.edit(m, text: t)
            }
            saving = false
            if failure == nil { dismiss() }
        }
    }
}

// MARK: - Historique

struct CentralMemoryHistorySheet: View {
    @Bindable var model: CentralMemoryModel
    let memory: CentralMemory
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var confirmDelete: CentralMemory?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("History").textFont(17, weight: .semibold)
                Spacer()
                CentralMemoryIconButton(icon: "xmark", label: "Close") { dismiss() }
                    .accessibilityIdentifier("central-memory-close")
            }
            if let e = model.error { Text(e).textFont(12).foregroundStyle(.red) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.history.isEmpty ? [memory] : model.history) { m in
                        CentralMemoryHistoryRow(model: model, memory: m) { confirmDelete = m }
                    }
                }
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 460, height: 360)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .centralMemoryDeletion($confirmDelete, model)
        .task { await model.loadHistory(memory) }
    }

    nonisolated static func when(_ m: CentralMemory, from origin: String = "") -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        if m.isHidden, let at = m.hiddenAt {
            return "Hidden since \(f.string(from: Date(timeIntervalSince1970: TimeInterval(at) / 1000)))"
        }
        let from = f.string(from: Date(timeIntervalSince1970: TimeInterval(m.validFrom) / 1000))
        if let to = m.validTo {
            return "\(from) to \(f.string(from: Date(timeIntervalSince1970: TimeInterval(to) / 1000)))"
        }
        return ["Since \(from)", origin].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// One version of a memory: past (struck through), hidden or in use. The first two can be used again or deleted.
private struct CentralMemoryHistoryRow: View {
    let model: CentralMemoryModel
    let memory: CentralMemory
    let delete: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(memory.text).textFont(14)
                    .foregroundStyle(memory.isHistory || memory.isHidden ? FStyle.textMuted(scheme) : FStyle.text(scheme))
                    .strikethrough(memory.isHistory)
                    .fixedSize(horizontal: false, vertical: true)
                if let newer = model.newer[memory.id] {
                    Text("Replaced by: \(newer)").textFont(13).foregroundStyle(FStyle.textMuted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(CentralMemoryHistorySheet.when(memory, from: model.sourceLabel(memory.source))).textFont(12).foregroundStyle(FStyle.textMuted(scheme))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if memory.isHidden || (memory.isHistory && memory.status == "active") {
                CentralMemoryMenu {
                    Button { Task { await model.useAgain(memory) } } label: { Label("Use again", systemImage: "arrow.uturn.backward") }
                    Divider()
                    Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
                }
                .frame(width: 44, height: 44)
                .accessibilityLabel("Memory actions")
                .accessibilityIdentifier("central-memory-unused-actions")
            }
        }
    }
}

/// The memories agents no longer get: each can be used again or deleted.
struct CentralMemoryUnusedSheet: View {
    enum Kind: String, CaseIterable, Identifiable {
        /// Not used for 90 days.
        case hidden
        /// Replaced, or marked no longer true.
        case past
        var id: Self { self }
        var title: String { self == .hidden ? "Hidden memories" : "Past memories" }
        func count(_ n: Int) -> String { n == 1 ? "1 \(rawValue) memory" : "\(n) \(rawValue) memories" }
        @MainActor func list(_ model: CentralMemoryModel) -> [CentralMemory] { self == .hidden ? model.hidden : model.past }
    }

    @Bindable var model: CentralMemoryModel
    let kind: Kind
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var confirmDelete: CentralMemory?

    var body: some View {
        let list = kind.list(model)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(kind.title).textFont(17, weight: .semibold)
                Spacer()
                CentralMemoryIconButton(icon: "xmark", label: "Close") { dismiss() }
                    .accessibilityIdentifier("central-memory-close")
            }
            if let e = model.error { Text(e).textFont(12).foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(list) { m in
                        CentralMemoryHistoryRow(model: model, memory: m) { confirmDelete = m }
                    }
                }
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 460, height: 360)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .centralMemoryDeletion($confirmDelete, model)
        .onChange(of: list.isEmpty) { _, empty in if empty { dismiss() } }
    }
}
