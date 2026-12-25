import FondationKit
import SwiftUI

/// What the person sent while dictating: it leaves once the words are final, also from a chat left before (#16).
@MainActor
enum MobileSendAfterDictation {
    /// Place of the dictated words in the text of a message made before they are known.
    static let words = "\u{FFFC}"

    /// Ends the take and waits until its words are in the draft: the slowest engine gives up after 20 s.
    static func endOfTake() async {
        let dictation = MobileDictation.shared
        MSGlobalVoice.shared.stop()
        for _ in 0..<250 where dictation.recording || dictation.preparing {
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(150)) // MSGlobalVoiceOwner writes them on the next update
    }

    /// A file the message was sent with did not arrive: it never leaves without one the person saw going with it (#25).
    static func lost(_ sent: Set<UUID>, _ queue: MobileScreensUploadQueue) -> Bool {
        queue.items.contains { sent.contains($0.id) && $0.failed != nil }
    }

    /// Its composer is still on screen, and says why the message stays there.
    static func stays() {
        let reason = String(localized: "Message not sent: an upload failed")
        MobileAttachmentMedia.shared.show(notice: reason)
        AccessibilityNotification.Announcement(reason).post()
    }

    /// The message, addressed at the tap, leaves with the draft and the words of the take, once the files of the chat
    /// still on their way (`sent`: at the tap) are with the daemon. Without an address (a new chat, a command), or when
    /// one of these files failed, all of it stays in that draft, and the app says so.
    static func finish(_ key: String, message: OutboxMessage?, quote: [String] = [], sent: Set<UUID> = [],
                       store: FondationStoreViewModel, voice: MSGlobalVoice = .shared) {
        let queue = MobileScreensUploadQueue.of(key), isNew = key.hasPrefix("draft:"), kept = MobileKeptDraft.text(key)
        voice.letGo(key)
        let text = voice.take(key, into: kept) ?? kept, said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.keep(ComposerDraftStore.shared.draft(key)?.attachments ?? [])
        guard !said.isEmpty || !queue.files.isEmpty || queue.busy else { return }
        MobileKeptDraft.save(key, text: text)
        guard let message, !isNew, !said.hasPrefix("/"), !lost(sent, queue) else {
            NoticeCenter.shared.post(AppNotice(id: "sent-after-dictation:\(UUID())", kind: .info, title: "Message kept as a draft",
                                               threadId: isNew ? nil : key))
            return
        }
        // The chat can be on screen again: its composer is emptied with the draft.
        queue.send(words: text, quote: quote, needsFile: said.isEmpty, empty: { voice.empty(key) }) { files in
            var m = message
            m.text = m.text.replacingOccurrences(of: words, with: said)
            m.attachments = files.isEmpty ? nil : files
            MobileMessageSend.send(m, store: store, from: key, inPlace: true)
        }
    }
}
