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
            SubagentLineageDivider(store: store, thread: page.thread)
            if page.thread.linkOrigin == "workflow" {
                HStack { Spacer(); WorkflowThreadLinkChip(threadId: page.thread.id) }
            }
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
        .task(id: page.thread.id) { await ThreadArrivals.shared.load(threadId: page.thread.id, base: store.baseURL) }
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

    /// Premier bloc après les messages importés d'un fil arrivé d'une autre machine.
    private var arrival: ThreadArrival? {
        guard let a = ThreadArrivals.shared.byThread[threadId], let it = firstItem, it.ordinal > a.afterOrdinal,
              let idx = items.firstIndex(where: { $0.id == it.id }), idx > 0, items[idx - 1].ordinal <= a.afterOrdinal else { return nil }
        return a
    }

    var body: some View {
        if let a = arrival { ThreadMovedDivider(arrival: a) }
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
    /// Section basse du menu + (style Claude) : Connectors, Skills.
    var onConnectors: (() -> Void)? = nil
    var onSkills: (() -> Void)? = nil
    @ViewBuilder let label: () -> Glyph

    @Environment(\.colorScheme) private var scheme
    @State private var open = false
    @UIModeSetting private var uiMode

    private var isLocal: Bool {
        let h = store.baseURL.host ?? ""
        return h == "127.0.0.1" || h == "localhost" || h == "::1"
    }

    var body: some View {
        Button { open.toggle() } label: { label() }
            .buttonStyle(.plain)
            .fixedSize()
            .help(isLocal ? "Attach files or a folder" : "Attach files")
            .accessibilityLabel(isLocal ? "Attach files or a folder" : "Attach files")
            .onAppear { AttachmentUploads.shared.onAttached = onAttached }
            .t3Popover(isPresented: $open, id: "attach", placement: .aboveLeading, gap: 6) { panel }
    }

    /// Panel drawn in the window like the model picker, instead of a system menu.
    private var panel: some View {
        // Symbols match the rest of the app: Connectors "link" and Skills "wand.and.stars" as in Settings.
        VStack(alignment: .leading, spacing: 1) {
            Text("Add to message")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(T3.fgMuted(scheme))
                .padding(.horizontal, 9).padding(.top, 5).padding(.bottom, 3)
            AttachPanelRow(icon: "doc.text", title: "Files…", detail: "Documents, code, PDFs") { run(pickFiles) }
            AttachPanelRow(icon: "photo.on.rectangle.angled", title: "Photos…", detail: "Images and videos") { run(pickPhotos) }
            if isLocal {
                AttachPanelRow(icon: "folder", title: "Folder…", detail: "Reference a folder on this Mac") { run(pickFolder) }
            }
            if onConnectors != nil || onSkills != nil {
                Rectangle().fill(T3.border(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 6)
                if let c = onConnectors {
                    AttachPanelRow(icon: "link", title: "Connectors", detail: "Apps and MCP servers") { run(c) }
                }
                // Skills are advanced (PLAN 2.3); Connectors stay.
                if let sk = onSkills, uiMode == .advanced {
                    AttachPanelRow(icon: "wand.and.stars", title: "Skills", detail: "Reusable instructions") { run(sk) }
                }
            }
        }
        .padding(4)
        .frame(width: 200)
        .t3PopoverChrome(radius: 12)
    }

    private func run(_ action: @escaping () -> Void) {
        open = false
        // Let the popover close before a modal open panel takes the window.
        DispatchQueue.main.async { action() }
    }

    /// "Photos…" : images et vidéos (dossier Images par défaut).
    private func pickPhotos() {
        let urls = MacAttachmentIntake.pickPhotos()
        guard !urls.isEmpty else { return }
        let uploads = AttachmentUploads.shared
        uploads.onAttached = onAttached
        Task { onAttached(await uploads.upload(urls, store: store)) }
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
        /// Part envoyée (0...1), anneau de progression de MacAttachmentChipRow.
        var progress: Double = 0
        var sizeBytes: UInt64 { UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
    var entries: [Entry] = []
    var onAttached: (([AssetRef]) -> Void)?
    /// Pièces déjà dans le brouillon (limite T3 de 100), tenu à jour par MacAttachmentChipRow.
    var draftCount = 0
    /// Avis de limite affiché en ligne sous la rangée de puces.
    var notice: String?
    private var noticeToken = 0

    init() {
        // FONDATION_COMPOSER_ATTACH_FAILED="/p/a.png|/p/b.pdf" : envois en échec de démonstration.
        let raw = ProcessInfo.processInfo.environment["FONDATION_COMPOSER_ATTACH_FAILED"] ?? ""
        entries = raw.split(separator: "|").map { Entry(url: URL(fileURLWithPath: String($0)), failed: true) }
    }

    /// Envoie chaque fichier ; ceux qui échouent restent en entrée `failed` avec Retry upload.
    func upload(_ urls: [URL], store: FondationStoreViewModel) async -> [AssetRef] {
        var refs: [AssetRef] = []
        for url in admit(urls) {
            let entry = Entry(url: url, failed: false)
            entries.append(entry)
            if let ref = await send(entry, store: store) {
                refs.append(ref)
                entries.removeAll { $0.id == entry.id }
            } else if let i = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[i].failed = true
                show("Attachment '\(entry.name)' failed to upload.")
            }
        }
        return refs
    }

    /// Avis en ligne sous les puces, effacé après 6 s.
    private func show(_ m: String) {
        noticeToken += 1
        let token = noticeToken
        notice = m
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            if noticeToken == token { withAnimation { notice = nil } }
        }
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
        let id = entry.id
        let ref = await store.uploadAttachment(filename: entry.name, mime: entry.mime, data: data) { p in
            Task { @MainActor in AttachmentUploads.shared.setProgress(id, p) }
        }
        // Retirée pendant l'envoi : la pièce n'entre pas dans le brouillon.
        guard let ref, entries.contains(where: { $0.id == id }) else { return nil }
        MacAttachmentMedia.shared.promote(entryKey: "upload:\(id.uuidString)", ref: ref, url: entry.url)
        return ref
    }

    private func setProgress(_ id: UUID, _ p: Double) {
        guard let i = entries.firstIndex(where: { $0.id == id }), !entries[i].failed else { return }
        entries[i].progress = min(max(p, entries[i].progress), 1)
    }

    /// Limites T3 (FondationKit AttachmentLimits) : garde ce qui tient, avis doux pour le reste.
    private func admit(_ urls: [URL]) -> [URL] {
        let candidates = urls.map { u in
            AttachmentLimits.Candidate(filename: u.lastPathComponent, mime: AttachmentLimits.mime(for: u.lastPathComponent),
                                       bytes: (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        let v = AttachmentLimits.check(candidates, existingCount: draftCount + entries.count)
        if let m = AttachmentLimits.message(v.rejections) {
            noticeToken += 1
            let token = noticeToken
            notice = m
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                if noticeToken == token { withAnimation { notice = nil } }
            }
        }
        return v.accepted.map { urls[$0] }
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
                            .help("Attach the interrupted file again or remove it")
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

/// One row of the composer attach panel: neutral icon tile and a single-line title, like a native menu.
/// The detail line is the hover tooltip, so rows never clip.
private struct AttachPanelRow: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let title: String
    let detail: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let dark = scheme == .dark
        let tile = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(T3.fg(scheme).opacity(dark ? 0.92 : 0.78))
                    .frame(width: 22, height: 22)
                    .background(T3.fg(scheme).opacity(hover ? (dark ? 0.10 : 0.07) : (dark ? 0.07 : 0.045)), in: tile)
                    .overlay(tile.strokeBorder(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.04), lineWidth: 1))
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(T3.fg(scheme))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5)
            .frame(height: 30)
            .background(hover ? T3.fg(scheme).opacity(dark ? 0.07 : 0.05) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(detail)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
}
