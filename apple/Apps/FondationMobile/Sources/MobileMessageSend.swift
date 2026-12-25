import FondationKit
import SwiftUI

/// What the composer does with a message (#16): it writes it in the outbox, then empties its field. A new
/// chat opens at once on its message; the outbox creates it and sends the message behind it.
@MainActor
enum MobileMessageSend {
    /// `draft`: key of the composer the message comes from. `inPlace`: the screen follows the store by itself
    /// (no navigation stack under it), or stays where it is. `select` false: the store keeps the chat it shows,
    /// the screen that opens the new one selects it (a message that waited for its uploads, #25).
    static func send(_ message: OutboxMessage, store: FondationStoreViewModel, from draft: String, inPlace: Bool,
                     select: Bool = true, prepare: (@MainActor () async -> Void)? = nil) {
        let outbox = MessageOutbox.shared
        var m = message
        if m.environment == nil { m.environment = store.outboxEnvironment }
        let project = draft.hasPrefix("draft:") ? MobileVoiceKey.projectId(ofDraft: draft) : nil
        if draft.hasPrefix("draft:"), let id = MobilePendingTasks.shared.draftId(projectId: project) { m.draftIds = [id] }
        outbox.add(m, from: draft, connected: store.isConnected, prepare: prepare)
        if m.create != nil {
            FirstMessageFlight.shared.arm(runId: m.runId)
            store.beginThread(for: m, select: select)
            // The kept draft goes here, not when the field empties: the store shows the new chat by then, and
            // a composer that saves under the open chat left it, words and files, for its next visit (#16).
            ComposerDraftStore.shared.save(draft, .init(text: ""))
            if draft.hasPrefix("draft:") { MobilePendingTasks.shared.saveDraft(projectId: project, text: "") }
            if !inPlace { NotificationCenter.default.post(name: .mobileReplaceThread, object: m.threadId, userInfo: ["instant": true]) }
        }
        Task { await outbox.run(m.threadId, host: store) }
    }

    /// "Edit" or "Delete" on the first message of a chat the Mac does not have: the chat goes with it. Edit
    /// gives the words and files back to the new chat of the same project. False: the chat exists, the
    /// message is the caller's to handle.
    static func closeUncreated(_ m: OutboxMessage, store: FondationStoreViewModel, edit: Bool) -> Bool {
        guard m.waitsForChat, store.isCreating(m.threadId) else { return false }
        let pid = m.create.flatMap { $0.projectId == Project.noProjectId ? nil : $0.projectId }
        let draft = MobileVoiceKey.draft(pid)
        // Messages typed after it had no chat to go to either: their words follow.
        let all = MessageOutbox.shared.messages(for: m.threadId).filter { edit || $0.id != m.id }
        if !edit { _ = MessageOutbox.shared.take(m.id) }
        var words: [String] = [], files: [AssetRef] = []
        for one in all {
            guard let taken = MessageOutbox.shared.take(one.id, into: draft) else { continue }
            words.append(taken.text)
            files += taken.attachments ?? []
        }
        // Its composer goes too, with a message that waits for its files or words not sent yet (#25).
        let chat = MobileScreensUploadQueue.of(m.threadId)
        if let unsent = chat.release() ?? ComposerDraftStore.shared.draft(m.threadId)?.text { words.append(unsent) }
        store.dropCreating(m.threadId)
        guard !words.isEmpty || !chat.items.isEmpty else {
            NotificationCenter.default.post(name: Notification.Name("fondation.command"), object: "compose")
            return true
        }
        let old = MobilePendingTasks.shared.draftText(projectId: pid) ?? ""
        MobilePendingTasks.shared.saveDraft(projectId: pid, text: (words + [old]).filter { !$0.isEmpty }.joined(separator: "\n\n"))
        let kept = ComposerDraftStore.shared.draft(draft)?.attachments ?? [], back = MobileScreensUploadQueue.of(draft)
        back.keep(files + kept) // one chip per file, in a composer already open too (#25)
        chat.move(to: back)
        ComposerDraftStore.shared.save(m.threadId, .init(text: ""))
        NotificationCenter.default.post(name: .mobileScreensProjectAdded, object: pid) // opens the new chat of the project
        return true
    }
}

/// Keeps what the composer holds on this device, per chat (#16). The text of a new chat stays in
/// MobilePendingTasks, one draft per project, with its "Draft" row in the list; its files are here.
struct MobileDraftKeeper: ViewModifier {
    /// MobileVoiceKey of the composer, or the queued message being edited.
    let key: String
    /// The draft whose dictated words the field shows, and which composer this is (MSGlobalVoice).
    let voiceKey: String
    let composer: UUID
    let text: String
    let attachments: [AssetRef]
    /// The composer keeps nothing (the new chat of the web shell).
    let paused: Bool
    @State private var voice = MSGlobalVoice.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: text) { _, _ in save() }
            .onChange(of: attachments) { _, _ in save() }
            .onChange(of: scenePhase) { _, phase in if phase != .active { save(); ComposerDraftStore.shared.flush() } }
            .onDisappear { ComposerDraftStore.shared.flush() }
    }

    /// While the person speaks, the field shows words that can still change: the draft keeps the rest (#18).
    private func save() {
        guard !paused, let typed = voice.typed(text, in: voiceKey, by: composer) else { return }
        MobileKeptDraft.save(key, text: typed, files: attachments)
    }
}
