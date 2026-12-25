import Foundation

/// A queued message being edited has its own entry in the draft store (#16). The composer has one field for
/// both: sharing the chat's entry, an edit erased the unsent draft of the chat, and a chat opened during the
/// edit wrote its text over the queued message.
extension ComposerDraftStore {
    public static func editKey(_ runId: String) -> String { "queued:\(runId)" }

    /// What the field of `chat` holds: the queued message edited in this chat, else the draft of the chat.
    public static func composerKey(chat: String, editing: (threadId: String, runId: String)?) -> String {
        guard let editing, editing.threadId == chat else { return chat }
        return editKey(editing.runId)
    }

    /// What the field shows for the edit of a queued message: the edit so far (one cut by a kill too), else
    /// the words of the message, whose artifact becomes the chip of the edit.
    public func editText(_ runId: String, original: String) -> String {
        let key = Self.editKey(runId)
        return draft(key)?.text ?? artifacts.take(original, for: key)
    }

    /// The edit is saved or cancelled: nothing of it stays.
    public func dropEdit(_ runId: String) {
        save(Self.editKey(runId), Draft(text: ""))
        artifacts.set(nil, for: Self.editKey(runId))
    }

    /// The edit cannot be saved any more (its message started, or the host did not take it): the words go to
    /// the draft of the chat, before what it holds. False when nothing was changed.
    @discardableResult
    public func giveBackEdit(_ runId: String, original: String, to chat: String) -> Bool {
        let edited = draft(Self.editKey(runId))?.text ?? "", artifact = artifacts.reference(Self.editKey(runId))
        dropEdit(runId)
        let words = ArtifactReference.takeOut(original).words
        let same = edited.trimmingCharacters(in: .whitespacesAndNewlines) == words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !same, !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let artifact { artifacts.set(artifact, for: chat) }
        edit(chat) { [edited, $0].filter { !$0.isEmpty }.joined(separator: "\n\n") }
        return true
    }
}
