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
    /// progress go together. The live words are not in the kept text: the take writes them again.
    @MainActor static func moveDraft(from old: String?, to new: String?, text: String, files: [AssetRef]) {
        let a = draft(old), b = draft(new), voice = MSGlobalVoice.shared
        guard a != b else { return }
        var kept = text
        if let live = voice.live[a], !live.isEmpty, kept.hasSuffix(live) { kept = String(kept.dropLast(live.count)).trimmingCharacters(in: .whitespaces) }
        if !kept.isEmpty {
            MobilePendingTasks.shared.saveDraft(projectId: old, text: "")
            MobilePendingTasks.shared.saveDraft(projectId: new, text: kept)
        }
        ComposerDraftStore.shared.save(a, .init(text: ""))
        if !files.isEmpty { ComposerDraftStore.shared.save(b, .init(text: "", attachments: files)) }
        DictationDraftTakes.shared.move(from: a, to: b)
        if voice.ownerKey == a { voice.ownerKey = b }
        if let live = voice.live.removeValue(forKey: a) { voice.live[b] = live }
        if let waiting = voice.pending.removeValue(forKey: a) { voice.pending[b, default: []].append(contentsOf: waiting) }
    }

    /// The recording bar shows in one place only: the composer the take writes to.
    static func showsBar(key: String, owner: String?, recording: Bool) -> Bool { recording && owner == key }
}
