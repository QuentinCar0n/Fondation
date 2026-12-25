import FondationKit
import Foundation

/// Which draft a composer is, for dictation: the thread its screen was made for, else the thread open in
/// it, else the new chat of its project. The home never answers with the thread the store still holds from
/// the last chat: its words went to that chat, and its recording bar was missing (issue #10).
enum MobileVoiceKey {
    static func key(embeddedThreadId: String?, openThreadId: String?, projectId: String?) -> String {
        embeddedThreadId ?? openThreadId ?? draft(projectId)
    }

    /// The new chat of a project (nil: no project picked).
    static func draft(_ projectId: String?) -> String { "draft:\(projectId ?? "")" }

    /// The project of a new chat's draft key; nil for "Just chat".
    static func projectId(ofDraft key: String) -> String? {
        let pid = String(key.dropFirst("draft:".count))
        return pid.isEmpty ? nil : pid
    }

    /// Another project is picked for a new chat (#16): its text, its files, its dictations and the take in
    /// progress go together. Answers the text without the words of the take: they come back when the composer shows
    /// the draft of `new` (MSGlobalVoice.show). An empty one takes the text that project kept.
    @MainActor static func moveDraft(from old: String?, to new: String?, text: String, files: [AssetRef], by composer: UUID,
                                     voice: MSGlobalVoice = .shared) -> String {
        let a = draft(old), b = draft(new)
        guard a != b else { return text }
        let kept = voice.leave(a, text, by: composer) ?? text
        if !kept.isEmpty {
            MobilePendingTasks.shared.saveDraft(projectId: old, text: "")
            MobilePendingTasks.shared.saveDraft(projectId: new, text: kept)
        }
        ComposerDraftStore.shared.save(a, .init(text: ""))
        if !files.isEmpty { ComposerDraftStore.shared.save(b, .init(text: "", attachments: files)) }
        DictationDraftTakes.shared.move(from: a, to: b)
        voice.move(from: a, to: b)
        return kept.isEmpty ? MobileKeptDraft.text(b) : kept
    }

    /// The recording bar shows in one place only: the composer the take writes to.
    static func showsBar(key: String, owner: String?, recording: Bool) -> Bool { recording && owner == key }

    /// The take listens from the tap on: the microphone opens before the engine is ready (#18). Stopped by then, it
    /// becomes text.
    static func listens(_ phase: DictationSession.Phase, stopAsked: Bool) -> Bool {
        phase == .recording || phase == .preparing && !stopAsked
    }
}
