import FondationKit
import Foundation

/// What the person sent while dictating, in a chat left before the words were final (#16).
@MainActor
enum MobileSendAfterDictation {
    /// Place of the dictated words in the text of a message made before they are known.
    static let words = "\u{FFFC}"

    /// The words of the take reached no composer: its screen is gone.
    static func left(_ key: String) -> Bool { MSGlobalVoice.shared.pending[key] != nil }

    /// The message, addressed at the tap, leaves with the draft and the words of the take. Without an address
    /// (a new chat, a command) the words stay in that draft, and the app says so.
    static func finish(_ key: String, message: OutboxMessage?, store: FondationStoreViewModel) {
        let drafts = ComposerDraftStore.shared, isNew = key.hasPrefix("draft:"), project = MobileVoiceKey.projectId(ofDraft: key)
        let typed = (isNew ? MobilePendingTasks.shared.draftText(projectId: project) : drafts.draft(key)?.text) ?? ""
        let files = drafts.draft(key)?.attachments ?? []
        let text = MSGlobalVoice.shared.take(key, into: typed) ?? typed
        guard !text.isEmpty || !files.isEmpty else { return }
        guard var m = message, !isNew, !text.hasPrefix("/") else {
            if isNew { MobilePendingTasks.shared.saveDraft(projectId: project, text: text) } else { drafts.save(key, .init(text: text, attachments: files)) }
            NoticeCenter.shared.post(AppNotice(id: "sent-after-dictation", kind: .info, title: "Message kept as a draft"))
            return
        }
        m.text = m.text.replacingOccurrences(of: words, with: text)
        m.attachments = files.isEmpty ? nil : files
        MobileMessageSend.send(m, store: store, from: key, inPlace: true)
        drafts.save(key, .init(text: ""))
    }
}
