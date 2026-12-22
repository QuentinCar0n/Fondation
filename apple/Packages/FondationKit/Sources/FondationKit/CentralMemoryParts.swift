import SwiftUI

// Pièces de la section Memories (#15) : cartes, rangées, bouton rond Liquid Glass de 44 pt,
// réglages (injection, budget, extraction, modèle, import), éditeur et historique.

struct CentralMemoryCard<Content: View>: View {
    let title: String?
    /// Stays under the card.
    var footer: String?
    /// Explains the card: behind the page's info button, or under the card where there is none.
    var info: String?
    let compact: Bool
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pageInfoHosted) private var infoHosted

    init(title: String?, footer: String? = nil, info: String? = nil, compact: Bool, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.info = info
        self.compact = compact
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 22 : 16, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title).font(.system(size: compact ? 13 : 12, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .policySurface(shape, fallback: FStyle.cardBg(scheme), border: FStyle.cardBorder(scheme))
            if let under = footer ?? (infoHosted ? nil : info) {
                Text(under).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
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
                .font(.system(size: 15, weight: .semibold))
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

// MARK: - Réglages, modèle et import

struct CentralMemorySettingsCards: View {
    @Bindable var model: CentralMemoryModel
    let compact: Bool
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
                        Text("Memory budget").font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                        Text("\(model.config.budgetTokens) tokens per message at most")
                            .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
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
            }
            modelCard
            importCard
        }
    }

    private func toggle(_ title: String, _ detail: String, _ b: Binding<Bool>, id: String) -> some View {
        CentralMemoryRow(compact: compact) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                if !infoHosted {
                    Text(detail).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).fixedSize(horizontal: false, vertical: true)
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
                        .font(.system(size: 13)).foregroundStyle(FStyle.text(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    if let p = model.phase.progress {
                        CentralMemoryProgress(value: p)
                    }
                }
                Spacer(minLength: 8)
                if model.phase.canDownload {
                    Button("Download") { Task { await model.downloadModel() } }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .centralMemoryGlass(Capsule(style: .continuous), interactive: true)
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
                                .font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                        } else if p.total == 0 {
                            Text("Everything is already imported.").font(.system(size: 13)).foregroundStyle(FStyle.text(scheme))
                        } else {
                            Text("\(p.total) new memor\(p.total == 1 ? "y" : "ies") found")
                                .font(.system(size: 13, weight: .medium)).foregroundStyle(FStyle.text(scheme))
                            Text(p.byOrigin.sorted { $0.key < $1.key }
                                .map { "\(CentralMemoryImportPreview.origin($0.key)) \($0.value)" }.joined(separator: " · "))
                                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("Bring in what your agents already know.").font(.system(size: 13)).foregroundStyle(FStyle.text(scheme))
                    }
                }
                Spacer(minLength: 8)
                if model.importing {
                    ProgressView().controlSize(.small)
                } else if let p = model.importPreview, p.added == 0, p.total > 0 {
                    pill("Import") { Task { await model.applyImport() } }.accessibilityIdentifier("central-memory-import-apply")
                } else {
                    pill("Check") { Task { await model.previewImport() } }.accessibilityIdentifier("central-memory-import-check")
                }
            }
        }
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 14).frame(minHeight: 44)
            .centralMemoryGlass(Capsule(style: .continuous), interactive: true)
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

    private var isNew: Bool { if case .new = target { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(isNew ? "New memory" : "Edit memory").font(.system(size: 17, weight: .semibold))
                Spacer()
                CentralMemoryIconButton(icon: "xmark", label: "Cancel") { dismiss() }
                CentralMemoryIconButton(icon: "checkmark", label: "Save", prominent: true) { save() }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("central-memory-save")
            }
            TextEditor(text: $text)
                .font(.system(size: 15))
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
            Text("A newer memory on the same subject replaces the older one. Health data is never kept by agents.")
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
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
        Task {
            switch target {
            case .new: await model.add(text: t, scope: scope, pinned: pinned)
            case .edit(let m): await model.edit(m, text: t)
            }
        }
        dismiss()
    }
}

// MARK: - Historique

struct CentralMemoryHistorySheet: View {
    @Bindable var model: CentralMemoryModel
    let memory: CentralMemory
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("History").font(.system(size: 17, weight: .semibold))
                Spacer()
                CentralMemoryIconButton(icon: "xmark", label: "Close") { dismiss() }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.history.isEmpty ? [memory] : model.history) { m in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(m.text).font(.system(size: 14)).foregroundStyle(m.isHistory ? FStyle.textMuted(scheme) : FStyle.text(scheme))
                                .strikethrough(m.isHistory)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(Self.when(m)).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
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
        .task { await model.loadHistory(memory) }
    }

    static func when(_ m: CentralMemory) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        let from = f.string(from: Date(timeIntervalSince1970: TimeInterval(m.validFrom) / 1000))
        if let to = m.validTo {
            return "\(from) to \(f.string(from: Date(timeIntervalSince1970: TimeInterval(to) / 1000)))"
        }
        return "Since \(from) · \(CentralMemoryModel.sourceLabel(m.source))"
    }
}
