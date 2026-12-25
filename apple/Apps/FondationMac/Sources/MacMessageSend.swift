import FondationKit
import SwiftUI

/// What the Mac composer does with a message (#16): it writes it in the outbox, then empties its field. A new
/// chat opens at once on its message; the outbox creates it and sends the message behind it.
@MainActor
enum MacMessageSend {
    static func send(_ message: OutboxMessage, store: FondationStoreViewModel, from draft: String, select: Bool = true,
                     prepare: (@MainActor () async -> Void)? = nil) {
        let outbox = MessageOutbox.shared
        var m = message
        m.environment = store.outboxEnvironment
        outbox.add(m, from: draft, connected: store.isConnected, prepare: prepare)
        if m.create != nil {
            if select { FirstMessageFlight.shared.arm(runId: m.runId, from: FirstMessageFlight.shared.composer) }
            store.beginThread(for: m, select: select)
        }
        Task { await outbox.run(m.threadId, host: store) }
    }

    /// The host does not have this chat: its messages go back to the new chat's draft, and it closes.
    static func closeUncreated(_ m: OutboxMessage, store: FondationStoreViewModel, edit: Bool) -> Bool {
        guard m.waitsForChat, store.isCreating(m.threadId) else { return false }
        let key = ComposerDraftStore.newThreadKey, outbox = MessageOutbox.shared
        if !edit { outbox.take(m.id) }
        var draft = ComposerDraftStore.shared.draft(key) ?? .init(text: "")
        let back = outbox.messages(for: m.threadId).compactMap { outbox.take($0.id, into: key) }
        draft.text = (back.map(\.text) + [draft.text]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        draft.attachments = back.flatMap { $0.attachments ?? [] } + draft.attachments
        if !back.isEmpty { draft.projectId = m.create?.projectId }
        ComposerDraftStore.shared.save(key, draft)
        AttachmentUploads.shared.queue.move(from: m.threadId, to: key) // a file that failed goes back with it (#25)
        store.dropCreating(m.threadId) // the window goes back to the new chat, which reads that draft
        return true
    }

    // MARK: Around the creation

    /// Worktree choices of a new chat, saved with its message so a relaunch still applies them.
    static func extras(repositories: [String], previous: PreviousWorktreeCandidate?, runsScripts: Bool) -> [String: String]? {
        var x: [String: String] = [:]
        if !repositories.isEmpty { x["repositories"] = repositories.joined(separator: "\n") }
        if let previous { x["worktreePath"] = previous.path; x["worktreeBranch"] = previous.branch; x["worktreeTitle"] = previous.threadTitle }
        if runsScripts { x["scripts"] = "1" }
        return x.isEmpty ? nil : x
    }

    /// Once per run of the app: the steps of the creation, and the chats that still wait to be created.
    static func install(_ store: FondationStoreViewModel) {
        let outbox = MessageOutbox.shared
        outbox.beforeCreate = { [weak store] m in
            guard let store, let c = m.create, let repos = c.extras?["repositories"] else { return }
            _ = await WorktreeRepositoriesAPI.save(base: store.baseURL, projectId: c.projectId, repositories: repos.components(separatedBy: "\n"))
        }
        outbox.afterCreate = { [weak store] m in
            guard let store, let c = m.create, let x = c.extras else { return }
            if let repos = x["repositories"] {
                let root = store.shell?.projects.first { $0.id == c.projectId }?.rootPath
                ThreadRepositories.set(m.threadId, repos.components(separatedBy: "\n").filter { $0 != root })
            }
            if let path = x["worktreePath"], let branch = x["worktreeBranch"] {
                await store.bindWorktree(threadId: m.threadId, to: PreviousWorktreeCandidate(path: path, branch: branch, threadTitle: x["worktreeTitle"] ?? ""))
            }
            if x["scripts"] != nil {
                let scripts = ProjectScriptStore.load(projectId: c.projectId).filter(\.runOnWorktreeCreate)
                Task { await WorktreeLayoutApproval.runWhenReady(store: store, threadId: m.threadId, scripts: scripts) }
            }
        }
        for m in outbox.messages where m.waitsForChat { store.beginThread(for: m, select: false) }
    }
}

/// Sends what waits, whatever the window shows, when the connection comes back and every few seconds
/// while a message waits.
struct MacOutboxFlush: ViewModifier {
    let store: FondationStoreViewModel
    private let outbox = MessageOutbox.shared

    func body(content: Content) -> some View {
        content
            .task { MacMessageSend.install(store) }
            .task(id: "\(store.isConnected)|\(outbox.hasQueued)") { await outbox.keepFlushing(host: store) }
    }
}

/// The messages of the chat that have not left this Mac, one line each above the text field: what they
/// wait for, and Retry, Edit, Delete.
struct MacOutboxLines: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let onEdit: (OutboxMessage) -> Void
    /// The host refused a message for good: the composer takes it back.
    let onRefused: (String) -> Void
    private let outbox = MessageOutbox.shared

    var body: some View {
        let tid = store.selectedThreadId ?? ""
        VStack(spacing: 6) {
            ForEach(outbox.messages(for: tid)) { m in
                MacOutboxLine(message: m, store: store, since: outbox.sendingSince[m.id],
                              onRetry: { Task { await outbox.retry(m.id, host: store) } },
                              onEdit: {
                                  if MacMessageSend.closeUncreated(m, store: store, edit: true) { return }
                                  onEdit(m)
                              },
                              onDelete: { if !MacMessageSend.closeUncreated(m, store: store, edit: false) { outbox.take(m.id) } })
            }
        }
        .onChange(of: outbox.rejected[tid], initial: true) { _, r in if r != nil { onRefused(tid) } }
    }
}

private struct MacOutboxLine: View {
    @Environment(\.colorScheme) private var scheme
    let message: OutboxMessage
    let store: FondationStoreViewModel
    let since: Date?
    let onRetry: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    /// A fast send shows nothing here.
    @State private var late = false

    private var state: MessageSendState { since != nil ? .sending : message.sendState }
    /// The words, and the artifact they are about: never the line the agent reads (#31).
    private var split: (reference: ArtifactReference?, rest: String) { ArtifactReference.extract(message.text) }

    var body: some View {
        VStack(spacing: 0) { // not a Group: with nothing in it yet, its task never ran and the line never came (#16)
            if state != .sending || late {
                HStack(spacing: 8) {
                    Image(systemName: state == .failed ? "exclamationmark.circle.fill" : "clock")
                        .glyphFont(12).foregroundStyle(state == .failed ? FStyle.stop : FStyle.fgMuted(scheme)).accessibilityHidden(true)
                    let split = split
                    if !split.rest.isEmpty || split.reference == nil {
                        Text(split.rest.isEmpty ? "Files" : split.rest)
                            .textFont(13).foregroundStyle(FStyle.fg(scheme)).lineLimit(1).truncationMode(.tail)
                    }
                    if let artifact = split.reference { ArtifactReferenceChip(reference: artifact, store: store).frame(maxWidth: 200, alignment: .leading) }
                    Spacer(minLength: 8)
                    Text(Self.label(state)).textFont(13).lineLimit(1).fixedSize()
                        .foregroundStyle(state == .failed ? FStyle.stop : FStyle.fgMuted(scheme))
                        .help(message.failure ?? "")
                    if state != .sending {
                        Button("Edit", action: onEdit).buttonStyle(.plain).textFont(13).foregroundStyle(FStyle.fgMuted(scheme))
                        Button("Delete", action: onDelete).buttonStyle(.plain).textFont(13).foregroundStyle(FStyle.fgMuted(scheme))
                    }
                    if state == .failed {
                        Button("Retry", action: onRetry).buttonStyle(.plain).textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                    }
                }
                .frame(minHeight: 24)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .transition(.opacity)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("fd.message.outbox")
                .accessibilityValue(state.rawValue)
            }
        }
        .task(id: since) {
            guard since != nil else { late = false; return }
            try? await Task.sleep(for: .seconds(MessageSendState.sendingLabelDelay))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.18)) { late = true } }
        }
    }

    static func label(_ s: MessageSendState) -> String { s == .failed ? "Not sent" : s.footnote }
}
