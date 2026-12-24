import SwiftUI
import FondationKit
import AppKit
import UniformTypeIdentifiers

/// En-tête de la timeline Mac : carte "Worktree setup" (worktree du thread) et puce "Background setup".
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
            ThreadAccountChip(store: store, instanceId: page.thread.providerInstanceId)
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
        case .work(_, let its, _, _), .artifacts(let its): its.first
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

/// Bouton d'ajout (`Aw`) : serveur local -> menu "Attach files or a folder" ▸ "Files…" / "Folder…",
/// sinon simple bouton "Attach files". Sélection multiple comme l'input.
struct ComposerAttachMenu<Glyph: View>: View {
    let store: FondationStoreViewModel
    let onAttached: ([AssetRef]) -> Void
    let onFolder: (String) -> Void
    /// Section basse du menu + (style Claude) : Connectors, Skills.
    var onConnectors: (() -> Void)? = nil
    var onSkills: (() -> Void)? = nil
    /// Composer controls folded into + (UI reference audit 2026-12-19): the resting row keeps
    /// +, model, mic and send. Permissions and compaction are rows of this panel.
    var permission: Binding<PermissionMode>? = nil
    var compaction: (cx: ComposerExtras, tokens: Int)? = nil
    @ViewBuilder let label: () -> Glyph

    @Environment(\.colorScheme) private var scheme
    @State private var open = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "permissions"
    /// Second level of the panel: the Permissions picker in place of the attachment rows.
    @State private var showsPermissions = ProcessInfo.processInfo.environment["FONDATION_OPEN_MENU"] == "permissions"
    @UIModeSetting private var uiMode

    private var isLocal: Bool {
        let h = store.baseURL.host ?? ""
        return h == "127.0.0.1" || h == "localhost" || h == "::1"
    }

    var body: some View {
        HStack(spacing: 4) {
            Button { showsPermissions = false; open.toggle() } label: { label() }
                .buttonStyle(.plain)
                .fixedSize()
                .help(isLocal ? "Attach files or a folder, permissions" : "Attach files, permissions")
                .accessibilityLabel(isLocal ? "Attach files or a folder" : "Attach files")
                .accessibilityHint(permission == nil ? "" : "Also sets permissions")
                // E2E bench (scripts/e2e-user/CONTRACT.md): the raw runtime mode, now behind +.
                .e2eMarker("fd.composer.mode", value: permission?.wrappedValue.rawValue ?? "")
            // A risky mode stays visible as one quiet tag beside + (THR-3); a click opens Permissions.
            if let permission, PermissionModeDisplay(permission.wrappedValue.rawValue).isWarning {
                let d = PermissionModeDisplay(permission.wrappedValue.rawValue)
                Button { showsPermissions = true; open = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: d.systemImage).glyphFont(12, weight: .medium)
                        Text(d.chipTitle).textFont(12, weight: .medium).lineLimit(1)
                    }
                    .foregroundStyle(FTone.warning.color)
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("\(d.title): \(d.detail)")
                .accessibilityLabel(d.accessibilityLabel)
                .e2eMarker("fd.composer.risk", value: d.mode)
            }
        }
        .onAppear { AttachmentUploads.shared.onAttached = onAttached }
        .fPopover(isPresented: $open, id: "attach", placement: .aboveLeading, gap: 6) {
            if showsPermissions, let permission { permissionsPage(permission) } else { panel }
        }
    }

    @ViewBuilder private func permissionsPage(_ permission: Binding<PermissionMode>) -> some View {
        if uiMode == .advanced {
            PermissionsPanel(mode: permission) { open = false }
        } else {
            PermissionModeExplanation(display: PermissionModeDisplay(permission.wrappedValue.rawValue))
        }
    }

    /// Panel drawn in the window like the model picker, instead of a system menu.
    private var panel: some View {
        // Symbols match the rest of the app: Connectors "link" and Skills "wand.and.stars" as in Settings.
        VStack(alignment: .leading, spacing: 1) {
            Text("Add to message")
                .textFont(11, weight: .semibold)
                .foregroundStyle(FStyle.fgMuted(scheme))
                .padding(.horizontal, 9).padding(.top, 5).padding(.bottom, 3)
            AttachPanelRow(icon: "doc.text", title: "Files…", detail: "Documents, code, PDFs") { run(pickFiles) }
            AttachPanelRow(icon: "photo.on.rectangle.angled", title: "Photos…", detail: "Images and videos") { run(pickPhotos) }
            if isLocal {
                AttachPanelRow(icon: "folder", title: "Folder…", detail: "Reference a folder on this Mac") { run(pickFolder) }
            }
            if onConnectors != nil || onSkills != nil {
                Rectangle().fill(FStyle.border(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 6)
                if let c = onConnectors {
                    AttachPanelRow(icon: "link", title: "Connectors", detail: "Apps and MCP servers") { run(c) }
                }
                // Skills are advanced (PLAN 2.3); Connectors stay.
                if let sk = onSkills, uiMode == .advanced {
                    AttachPanelRow(icon: "wand.and.stars", title: "Skills", detail: "Reusable instructions") { run(sk) }
                }
            }
            if permission != nil || (compaction != nil && uiMode == .advanced) {
                Rectangle().fill(FStyle.border(scheme)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 6)
            }
            if let permission {
                let d = PermissionModeDisplay(permission.wrappedValue.rawValue)
                AttachPanelRow(icon: d.systemImage, title: "Permissions", detail: d.detail, trailing: d.chipTitle,
                               chevron: true) { showsPermissions = true }
            }
            // Compaction is advanced (PLAN 2.3), like the old row control.
            if let compaction, uiMode == .advanced {
                let cx = compaction.cx
                let t = ComposerExtras.formatTokens(compaction.tokens)
                AttachPanelRow(icon: "rectangle.compress.vertical", title: "Compact history first",
                               detail: cx.keepFullHistory ? "Next send keeps all \(t) tokens" : "Next send compacts \(t) tokens first",
                               trailing: t, checked: !cx.keepFullHistory) { cx.keepFullHistory.toggle() }
                    .accessibilityValue(cx.keepFullHistory ? "off" : "on")
            }
        }
        .padding(4)
        .frame(width: permission == nil ? 200 : 240)
        .fPopoverChrome(radius: 12)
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

/// Envois en cours ou en échec du composer.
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
        /// The daemon has the file, and the other files of the same pick are still on their way: the chip
        /// stays in the row until all of them join the draft (#25).
        var ref: AssetRef?
        var sizeBytes: UInt64 { UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
    var entries: [Entry] = []
    var onAttached: (([AssetRef]) -> Void)?
    /// Pièces déjà dans le brouillon (limite de 100), tenu à jour par MacAttachmentChipRow.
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
        var sent: Set<UUID> = []
        for url in admit(urls) {
            let entry = Entry(url: url, failed: false)
            // An animated change, not an animated view: the composer around the row grows with it.
            withAnimation(FMotion.spring) { entries.append(entry) }
            if await send(entry, store: store) != nil {
                sent.insert(entry.id)
            } else if let i = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[i].failed = true
                show("Attachment '\(entry.name)' failed to upload.")
            }
        }
        // In one go with the caller, which adds them to the draft: each chip keeps its place and its identity.
        let refs = entries.compactMap { sent.contains($0.id) ? $0.ref : nil }
        entries.removeAll { sent.contains($0.id) }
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
        guard let ref, let i = entries.firstIndex(where: { $0.id == id }) else { return nil }
        entries[i].ref = ref
        MacAttachmentMedia.shared.promote(entryKey: MacAttachmentMedia.uploadKey(id), ref: ref, url: entry.url)
        return ref
    }

    private func setProgress(_ id: UUID, _ p: Double) {
        guard let i = entries.firstIndex(where: { $0.id == id }), !entries[i].failed else { return }
        entries[i].progress = min(max(p, entries[i].progress), 1)
    }

    /// Limites (FondationKit AttachmentLimits) : garde ce qui tient, avis doux pour le reste.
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

/// One row of the composer attach panel: neutral icon tile and a single-line title, like a native menu.
/// The detail line is the hover tooltip, so rows never clip.
private struct AttachPanelRow: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let title: String
    let detail: String
    /// Current value shown at the trailing edge (for example the permission mode).
    var trailing: String? = nil
    /// Opens a second level of the panel.
    var chevron = false
    /// Toggle row: a checkmark when on.
    var checked: Bool? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let dark = scheme == .dark
        let tile = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .symbolRenderingMode(.hierarchical)
                    .glyphFont(12, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme).opacity(dark ? 0.92 : 0.78))
                    .frame(width: 22, height: 22)
                    .background(FStyle.fg(scheme).opacity(hover ? (dark ? 0.10 : 0.07) : (dark ? 0.07 : 0.045)), in: tile)
                    .overlay(tile.strokeBorder(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.04), lineWidth: 1))
                Text(title)
                    .textFont(13)
                    .foregroundStyle(FStyle.fg(scheme))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let trailing {
                    Text(trailing)
                        .textFont(12)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .lineLimit(1)
                        .monospacedDigit()
                }
                if let checked {
                    Image(systemName: "checkmark")
                        .glyphFont(11, weight: .semibold)
                        .foregroundStyle(FStyle.fg(scheme))
                        .opacity(checked ? 1 : 0)
                        .frame(width: 14)
                }
                if chevron {
                    Image(systemName: "chevron.right")
                        .glyphFont(10, weight: .semibold)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                }
            }
            .padding(.horizontal, 5)
            .frame(height: 30)
            .background(hover ? FStyle.fg(scheme).opacity(dark ? 0.07 : 0.05) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(detail)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
}
