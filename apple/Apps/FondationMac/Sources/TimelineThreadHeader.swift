import SwiftUI
import FondationKit
import AppKit
import UniformTypeIdentifiers

/// En-tête de la timeline Mac : carte T3 "Worktree setup" (worktree du thread) et puce "Background setup".
/// `FONDATION_JUMP_ORDINAL=<n>` charge une fenêtre autour du message n (crée un trou "Load skipped turns").
struct TimelineThreadHeader: View {
    @Bindable var store: FondationStoreViewModel
    let page: TimelinePage
    let onOpenTerminal: () -> Void
    @State private var jumped = false

    private var snapshot: WorktreeSetupSnapshot? {
        let script = store.shell?.projects.first { $0.id == page.thread.projectId }?.setupScript
        return WorktreeSetupSnapshot.derive(thread: page.thread, setupScript: script,
                                            override: ProcessInfo.processInfo.environment["FONDATION_WORKTREE_SETUP"])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let s = snapshot {
                if s.setupScriptRunning && s.phase == "done" {
                    HStack { Spacer(); BackgroundSetupChip(snapshot: s, onOpenTerminal: onOpenTerminal) }
                }
                WorktreeSetupCard(
                    snapshot: s,
                    onOpenTerminal: onOpenTerminal,
                    onWorkLocally: s.phase == "running" ? { Task { await store.workLocally(threadId: page.thread.id) } } : nil,
                    onCancel: s.phase == "running" ? { Task { await store.cancelRun(threadId: page.thread.id) } } : nil
                )
            }
        }
        .task(id: page.thread.id) {
            guard !jumped, let raw = ProcessInfo.processInfo.environment["FONDATION_JUMP_ORDINAL"],
                  let ord = UInt64(raw) else { return }
            jumped = true
            await store.loadThreadAround(page.thread.id, ordinal: ord)
        }
    }
}

/// Ligne "Load skipped turns" devant le premier item qui suit un trou de la fenêtre chargée.
struct TimelineGapRow: View {
    @Bindable var store: FondationStoreViewModel
    let block: TimelineBlock
    let items: [TurnItem]
    let threadId: String

    private var firstItem: TurnItem? {
        switch block {
        case .item(let i): i
        case .work(_, let its, _, _): its.first
        }
    }

    var body: some View {
        if let it = firstItem, store.timelineGapItemIds.contains(it.id),
           let idx = items.firstIndex(where: { $0.id == it.id }), idx > 0 {
            let after = items[idx - 1].ordinal
            TimelineSkippedTurnsRow(loading: store.loadingSkippedTurns) {
                Task { await store.loadSkippedTurns(threadId, beforeItemId: it.id, after: after, before: it.ordinal) }
            }
        }
    }
}

/// Bouton d'ajout de T3 (`Aw`) : serveur local -> menu "Attach files or a folder" ▸ "Files…" / "Folder…",
/// sinon simple bouton "Attach files". Sélection multiple comme l'input T3.
struct ComposerAttachMenu<Glyph: View>: View {
    let store: FondationStoreViewModel
    let onAttached: ([AssetRef]) -> Void
    let onFolder: (String) -> Void
    @ViewBuilder let label: () -> Glyph

    private var isLocal: Bool {
        let h = store.baseURL.host ?? ""
        return h == "127.0.0.1" || h == "localhost" || h == "::1"
    }

    var body: some View {
        if isLocal {
            Menu {
                Button { pickFiles() } label: { Label("Files…", systemImage: "doc") }
                Button { pickFolder() } label: { Label("Folder…", systemImage: "folder") }
            } label: { label() }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .help("Attach files or a folder")
            .accessibilityLabel("Attach files or a folder")
            .onAppear { AttachmentUploads.shared.onAttached = onAttached }
        } else {
            Button { pickFiles() } label: { label() }
                .buttonStyle(.plain)
                .help("Attach files")
                .accessibilityLabel("Attach files")
                .onAppear { AttachmentUploads.shared.onAttached = onAttached }
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        let uploads = AttachmentUploads.shared
        uploads.onAttached = onAttached
        Task { onAttached(await uploads.upload(urls, store: store)) }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        onFolder(url.path)
    }
}

/// Envois en cours ou en échec du composer (T3 : "Preparing", overlay "Retry upload for <name>").
/// Une pièce n'entre dans `pendingAttachments` qu'une fois envoyée ; les autres vivent ici.
@MainActor
@Observable
final class AttachmentUploads {
    static let shared = AttachmentUploads()
    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        var name: String { url.lastPathComponent }
        var mime: String { UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream" }
        var failed: Bool
    }
    var entries: [Entry] = []
    var onAttached: (([AssetRef]) -> Void)?

    init() {
        // FONDATION_COMPOSER_ATTACH_FAILED="/p/a.png|/p/b.pdf" : envois en échec de démonstration.
        let raw = ProcessInfo.processInfo.environment["FONDATION_COMPOSER_ATTACH_FAILED"] ?? ""
        entries = raw.split(separator: "|").map { Entry(url: URL(fileURLWithPath: String($0)), failed: true) }
    }

    /// Envoie chaque fichier ; ceux qui échouent restent en entrée `failed` avec Retry upload.
    func upload(_ urls: [URL], store: FondationStoreViewModel) async -> [AssetRef] {
        var refs: [AssetRef] = []
        for url in urls {
            let entry = Entry(url: url, failed: false)
            entries.append(entry)
            if let ref = await send(entry, store: store) {
                refs.append(ref)
                entries.removeAll { $0.id == entry.id }
            } else if let i = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[i].failed = true
            }
        }
        return refs
    }

    func retry(_ entry: Entry, store: FondationStoreViewModel) {
        guard let i = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[i].failed = false
        Task {
            if let ref = await send(entry, store: store) {
                entries.removeAll { $0.id == entry.id }
                onAttached?([ref])
            } else if let j = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[j].failed = true
            }
        }
    }

    func remove(_ entry: Entry) { entries.removeAll { $0.id == entry.id } }

    private func send(_ entry: Entry, store: FondationStoreViewModel) async -> AssetRef? {
        guard let data = try? Data(contentsOf: entry.url) else { return nil }
        return await store.uploadAttachment(filename: entry.name, mime: entry.mime, data: data)
    }
}

/// Vignettes et lignes des envois en cours ou en échec, sous la même forme que AttachmentStrip.
struct AttachmentUploadsStrip: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    @State private var uploads = AttachmentUploads.shared

    var body: some View {
        if !uploads.entries.isEmpty {
            HStack(spacing: 8) {
                ForEach(uploads.entries) { e in
                    ZStack(alignment: .bottomLeading) {
                        Group {
                            if e.mime.hasPrefix("image/"), let img = NSImage(contentsOf: e.url) {
                                Image(nsImage: img).resizable().scaledToFill()
                            } else {
                                Color.secondary.opacity(0.12)
                                Image(systemName: "doc").foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.secondary.opacity(0.3)))
                        .accessibilityLabel(e.name)
                        if e.failed {
                            Button { uploads.retry(e, store: store) } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(width: 20, height: 20)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                            .padding(4)
                            .help("Upload failed. Retry upload.")
                            .accessibilityLabel("Retry upload for \(e.name)")
                        } else {
                            Text("Preparing")
                                .font(.system(size: 10))
                                .frame(maxWidth: .infinity)
                                .background(.regularMaterial)
                        }
                    }
                    .frame(width: 64, height: 64)
                    .overlay(alignment: .topTrailing) {
                        Button { uploads.remove(e) } label: {
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                                .frame(width: 18, height: 18).background(Color.black.opacity(0.6), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .padding(4)
                        .accessibilityLabel("Remove \(e.name)")
                    }
                }
            }
        }
    }
}
