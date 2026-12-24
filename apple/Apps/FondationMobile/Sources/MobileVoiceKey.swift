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

    /// The recording bar shows in one place only: the composer the take writes to.
    static func showsBar(key: String, owner: String?, recording: Bool) -> Bool { recording && owner == key }
}
