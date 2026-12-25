import Foundation
import Observation

/// What the side chat's field holds, with the files on their way and the message that waits for them. One per chat,
/// kept outside the panel: closed, or turned to another chat, it loses nothing and the message still leaves (#25).
@MainActor @Observable
final class SideChatDraft {
    var text = "" { didSet { if text != oldValue { waiting = nil } } } // the person edits: it no longer leaves by itself
    var files: [AssetRef] = []
    private(set) var uploading = 0
    /// Sent while files were on their way: it leaves with them.
    private(set) var waiting: SideChatMessage?
    /// Not taken by the host: its text is back in the field (#16).
    private(set) var unsent: SideChatMessage?

    private static var byChat: [String: SideChatDraft] = [:]

    static func of(_ chat: String?) -> SideChatDraft {
        if let known = byChat[chat ?? ""] { return known }
        let draft = SideChatDraft()
        byChat[chat ?? ""] = draft
        return draft
    }

    func upload(_ urls: [URL], _ store: FondationStoreViewModel) async {
        uploading += 1
        for url in urls {
            if let ref = await store.uploadFile(url) { files = files.addingFiles([ref]); continue }
            waiting = nil // the message does not leave without it
            NoticeCenter.shared.post(AppNotice(id: "side-chat-upload", kind: .info, title: "\(url.lastPathComponent) failed to upload"))
        }
        uploading -= 1
        if uploading == 0, let waiting { leave(waiting, store) }
    }

    var canSend: Bool {
        waiting == nil && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty || uploading > 0)
    }

    /// `followUp`: what the person chose for this message ("Ask each time", #11).
    func send(_ store: FondationStoreViewModel, followUp: String? = nil) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines), side = store.sideChatThreadId
        guard canSend else { return }
        var m = SideChatMessage(text: words, files: files, parent: store.selectedThreadId, project: store.activeProject?.id,
                                provider: store.settings?.defaultProviderInstanceId ?? "claude-default", new: side == nil, followUp: followUp)
        // The side chat of the tap: the one on screen can be another by the time it leaves.
        if let side { m.message = m.message.addressed(to: side) }
        if uploading > 0 { waiting = m } else { leave(m, store) }
    }

    private func leave(_ message: SideChatMessage, _ store: FondationStoreViewModel) {
        var m = message
        let words = m.message.text, sent = files, last = unsent
        m.message.attachments = sent.isEmpty ? nil : sent
        if m.message.create == nil { m.message.route = store.outboxRoute(m.message) }
        text = ""; files = []; waiting = nil; unsent = nil
        Task {
            guard let back = await store.sendSideChat(m, last: last) else { return }
            text = [words, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
            files = sent + files.filter { !sent.contains($0) }
            unsent = back
        }
    }
}
