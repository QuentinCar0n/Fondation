import FondationKit
import SwiftUI
import UIKit

// File d'attente des messages, comme l'app iOS :
// - floating-working-control.tsx : bouton "N queued" (list.number) qui ouvre la file ;
// - ThreadQueueControl.tsx (ThreadQueueSheet) : feuille "Queued", "Send now", Move up / Move down,
//   Edit (rouvre le message dans le composer), Remove (menu et glissement) ;
// - ComposerQueuedEdit.tsx : bandeau "Editing queued message" + Cancel.

/// Bouton "N queued" de la pilule flottante.
struct MobileQueuePill: View {
    let count: Int
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Image(systemName: "list.number").glyphFont(13)
                Text("\(count) queued").textFont(12, weight: .medium).monospacedDigit().lineLimit(1)
            }
            .foregroundStyle(MStyle.fg)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(MStyle.border, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count == 1 ? "Open queue, 1 message" : "Open queue, \(count) messages")
        .accessibilityHint("Opens queued messages to send now, edit, or remove")
    }
}

/// Bandeau du composer pendant l'édition d'un message en attente.
struct MobileQueuedEditBanner: View {
    let saving: Bool
    var attachments: [AssetRef] = []
    /// Brings the file of an attachment from the host.
    var loader: (@MainActor (AssetRef) async -> URL?)?
    var onRemoveAttachment: (AssetRef) -> Void = { _ in }
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty {
                // ComposerQueuedEdit : pièces jointes du message en attente, chacune avec "Remove <nom>".
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments, id: \.hashBlake3) { file in
                            MobileQueuedAttachmentChip(file: file, loader: loader, disabled: saving) {
                                onRemoveAttachment(file)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6) // a scroll view takes no touch out of its frame: 44 pt for the cross
                }
                .padding(.vertical, -6)
            }
            header
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil").glyphFont(12).foregroundStyle(MStyle.muted)
            Text("Editing queued message")
                .textFont(12).foregroundStyle(MStyle.muted).textLines(1, large: 3)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Cancel", action: onCancel)
                .textFont(14, weight: .medium)
                .foregroundStyle(MStyle.fg)
                .disabled(saving)
                .accessibilityLabel("Cancel editing queued message")
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

/// Pastille d'une pièce jointe du message en cours d'édition.
struct MobileQueuedAttachmentChip: View {
    let file: AssetRef
    let loader: (@MainActor (AssetRef) async -> URL?)?
    let disabled: Bool
    let onRemove: () -> Void

    private var isImage: Bool { file.mime.hasPrefix("image/") }
    private var name: String { W4RawAudio.displayName(filename: file.filename, mime: file.mime) }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if isImage {
                    AttachmentThumb(file, loader: loader)
                } else {
                    Image(systemName: "doc").glyphFont(12).foregroundStyle(MStyle.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(MStyle.groupedCard)
                }
            }
            .frame(width: 24, height: 24)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            Text(name).textFont(12).foregroundStyle(MStyle.fg).textLines(1, large: 3) // [w4] « Audio »
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill").glyphFont(14).foregroundStyle(MStyle.muted)
                    .frame(minWidth: 18, minHeight: 18)
            }
            .iconTouch(18)
            .disabled(disabled)
            .accessibilityLabel("Remove \(name)")
        }
        .padding(.vertical, 4).padding(.leading, 4).padding(.trailing, 8)
        .frame(maxWidth: 180, alignment: .leading)
        .background(MStyle.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(MStyle.border, lineWidth: 1))
    }
}

/// Message en cours d'édition : thread, message, texte d'origine, pièces jointes gardées.
struct MobileQueuedEdit: Equatable {
    let threadId: String
    let runId: String
    let originalText: String
    var attachments: [AssetRef] = []
    let originalAttachmentCount: Int

    init(threadId: String, runId: String, originalText: String, attachments: [AssetRef] = []) {
        self.threadId = threadId
        self.runId = runId
        self.originalText = originalText
        self.attachments = attachments
        self.originalAttachmentCount = attachments.count
    }

    /// Liste à envoyer au daemon : nil si aucune pièce jointe n'a été retirée.
    var keptAttachments: [AssetRef]? { attachments.count == originalAttachmentCount ? nil : attachments }
}

/// Feuille "Queued" (ThreadQueueSheet).
struct MobileThreadQueueSheet: View {
    @Environment(\.dismiss) private var dismiss
    let store: FondationStoreViewModel
    let threadId: String
    let editingRunId: String?
    let onEdit: (QueuedTurnDTO) -> Void
    @State private var queue: TurnQueueDTO?
    @State private var busyRunId: String?
    @State private var failure: (title: String, message: String)?
    @State private var hadRuns = false
    @State private var resuming = false

    private var runs: [QueuedTurnDTO] { queue?.queued ?? [] }
    private var canSend: Bool { (queue?.canSendNow ?? false) || (queue?.canPromoteToSteer ?? false) }

    var body: some View {
        NavigationStack {
            List {
                if queue?.isHeld == true && !runs.isEmpty {
                    // ThreadQueueSheet : file en pause (arrêt, échec ou limite d'usage) + "Resume queue".
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Queue paused").textFont(14).foregroundStyle(MStyle.muted)
                        Button { resume() } label: {
                            Text("Resume queue").textFont(15, weight: .semibold)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(MStyle.primary, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .disabled(resuming || busyRunId != nil)
                        .opacity(resuming || busyRunId != nil ? 0.5 : 1)
                    }
                    .padding(.vertical, 4)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if queue == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity).padding(.top, 24)
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                } else if runs.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "tray").glyphFont(28).foregroundStyle(MStyle.muted).accessibilityHidden(true)
                        Text("Queue is clear").textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                        Text("Messages you send while the agent works wait here, then go out one by one.")
                            .textFont(14).foregroundStyle(MStyle.muted).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 24).padding(.horizontal, 24)
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                ForEach(Array(runs.enumerated()), id: \.element.runId) { index, run in
                    row(run, index: index)
                        .listRowBackground(MStyle.card)
                        .listRowSeparatorTint(MStyle.border)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) { act(run, "remove") } label: {
                                Label("Remove", systemImage: "trash")
                            }
                            .accessibilityLabel("Remove queued message")
                            .disabled(busyRunId != nil)
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(MStyle.card)
            .navigationTitle("Queued")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(MStyle.card)
        .task(id: TurnQueueChanges.shared.revision(threadId)) { await reload() } // edited or moved on another device (#16)
        // "Send now" depends on what the turn does.
        .onChange(of: store.shell?.activeThreads.first { $0.id == threadId }?.runState.kind) { Task { await reload() } }
        .alert(failure?.title ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure?.message ?? "") }
    }

    private func title(_ run: QueuedTurnDTO) -> String {
        Self.title(run)
    }

    static func title(_ run: QueuedTurnDTO) -> String {
        let t = QueuedTurnDTO.shownText(run.text)
        if !t.isEmpty { return t }
        return run.attachments.isEmpty ? "Queued message" : "Attachments"
    }

    private func row(_ run: QueuedTurnDTO, index: Int) -> some View {
        let editing = editingRunId == run.runId
        let canEdit = busyRunId == nil && !editing
        let sendable = busyRunId == nil && canSend && !editing && run.sendNowBlocked == nil
        let moves = TurnQueueMoves.moves(runs, index: index)
        return HStack(spacing: 10) {
            HStack(spacing: 0) { editButton(run, index: index, editing: editing, canEdit: canEdit, sendable: sendable, moves: moves) }
                // Menu (appui long) autour de la ligne : "Actions for queued message N".
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Actions for queued message \(index + 1)")
            sendNowButton(run, index: index, sendable: sendable)
        }
    }

    private func editButton(_ run: QueuedTurnDTO, index: Int, editing: Bool, canEdit: Bool, sendable: Bool, moves: [TurnQueueMoves.Move]) -> some View {
            Button { act(run, "edit") } label: {
                HStack(spacing: 10) {
                    thumbnails(run)
                    VStack(alignment: .leading, spacing: 2) {
                        if let sender = run.sender?.presentation {
                            // Qui a mis le message en file, comme dans le fil.
                            HStack(spacing: 4) {
                                if let icon = sender.icon { Image(systemName: icon).glyphFont(11, weight: .medium) }
                                Text(sender.label).textFont(11, weight: .medium).lineLimit(1)
                            }
                            .foregroundStyle(MStyle.muted)
                        }
                        Text(title(run))
                            .textFont(14)
                            .foregroundStyle(editing ? MStyle.muted : MStyle.fg)
                            .lineLimit(1)
                        QueuedFollowUpLabel(threadId: threadId, runId: run.runId, blocked: run.sendNowBlocked)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if editing {
                        Text("EDITING").textFont(11).tracking(0.6).foregroundStyle(MStyle.primary)
                    }
                }
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canEdit)
            .accessibilityLabel(rowLabel(run))
            .accessibilityHint(canEdit ? "Opens this message in the composer for editing" : "")
            .contextMenu {
                if canSend, run.sendNowBlocked == nil {
                    Button { act(run, "steer") } label: { Label("Send now", systemImage: "arrow.up") }
                        .disabled(!sendable)
                }
                ForEach(moves, id: \.id) { m in
                    Button { move(run, m) } label: {
                        Label(m.title, systemImage: m.id == "moveUp" ? "chevron.up" : "chevron.down")
                    }
                    .disabled(busyRunId != nil || !m.enabled)
                }
                Button { act(run, "edit") } label: { Label("Edit", systemImage: "pencil") }
                    .disabled(!canEdit)
                Button(role: .destructive) { act(run, "remove") } label: { Label("Remove", systemImage: "trash") }
                    .disabled(busyRunId != nil)
            }
    }

    @ViewBuilder private func sendNowButton(_ run: QueuedTurnDTO, index: Int, sendable: Bool) -> some View {
            if canSend, run.sendNowBlocked == nil {
                // Hors de la zone d'édition, pour qu'un appui à côté n'ouvre pas l'éditeur.
                Button { act(run, "steer") } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up").glyphFont(13, weight: .semibold)
                        Text("Send now").textFont(14, weight: .medium)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 36)
                    .background(MStyle.primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!sendable)
                .opacity(sendable ? 1 : 0.4)
                .accessibilityLabel("Send now, queued message \(index + 1)")
            }
    }

    private func rowLabel(_ run: QueuedTurnDTO) -> String {
        if let sender = run.sender?.presentation { return "\(sender.label), \(title(run))" }
        return title(run)
    }

    /// 3 vignettes d'image au plus, puis "+N" (ou "N" sans image).
    @ViewBuilder private func thumbnails(_ run: QueuedTurnDTO) -> some View {
        let images = run.attachments.filter { $0.mime.hasPrefix("image/") }
        let shown = Array(images.prefix(3))
        let overflow = run.attachments.count - shown.count
        if !run.attachments.isEmpty {
            HStack(spacing: 4) {
                ForEach(shown, id: \.hashBlake3) { file in
                    AttachmentThumb(file, loader: { await store.downloadAssetForPreview($0) })
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .accessibilityLabel("Open \(file.filename)")
                }
                if overflow > 0 {
                    Text(shown.isEmpty ? "\(overflow)" : "+\(overflow)")
                        .textFont(11).monospacedDigit().foregroundStyle(MStyle.muted)
                        .frame(minWidth: 24, minHeight: 24).padding(.horizontal, 2)
                        .background(MStyle.groupedCard, in: RoundedRectangle(cornerRadius: 4))
                }
            }
        }
    }

    private func resume() {
        guard !resuming, busyRunId == nil else { return }
        resuming = true
        Task {
            let error = await store.resumeTurnQueue(threadId: threadId)
            resuming = false
            // Une limite d'usage garde la file en pause jusqu'au Resume thread du composer.
            if let error { failure = ("Could not resume queue", error) }
            await reload()
        }
    }

    private func reload() async {
        queue = await store.loadTurnQueue(threadId: threadId)
        if !runs.isEmpty { hadRuns = true }
        // La feuille se ferme quand la file se vide après avoir eu des messages.
        else if hadRuns { dismiss() }
    }

    private func move(_ run: QueuedTurnDTO, _ m: TurnQueueMoves.Move) {
        guard busyRunId == nil, m.enabled else { return }
        busyRunId = run.runId
        Haptics.select()
        Task {
            let ok = await store.moveQueuedTurn(threadId: threadId, runId: run.runId, beforeRunId: m.beforeRunId)
            busyRunId = nil
            if !ok { failure = ("Could not save the queued message", "Try again.") }
            await reload()
        }
    }

    private func act(_ run: QueuedTurnDTO, _ action: String) {
        guard busyRunId == nil else { return }
        if action == "edit" {
            Haptics.select()
            onEdit(run)
            dismiss()
            return
        }
        busyRunId = run.runId
        Haptics.select()
        Task {
            let ok = action == "remove"
                ? await store.removeQueuedTurn(threadId: threadId, runId: run.runId)
                : await store.sendQueuedTurnNow(threadId: threadId, runId: run.runId)
            busyRunId = nil
            if !ok && action != "remove" { failure = ("Could not send queued message", "Try again.") }
            await reload()
        }
    }
}
