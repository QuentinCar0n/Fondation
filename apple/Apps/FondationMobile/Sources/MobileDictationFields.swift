import FondationKit
import Foundation

// A dictation and the draft it writes to (#18). Rules only, so that a test can ask them: MSGlobalVoice holds the
// field of the take in progress, MobileShell and MobileDraftKeeper do the rest.

/// The text of a draft while a take writes in it (DictationField). It outlives the view: a composer that goes away and
/// comes back during the take goes on from the same place, and nothing is written twice.
struct MobileDictationField: Equatable {
    private var field = DictationField()
    /// What the composer held, words of the take included, when it was last written or read. nil: it holds none.
    private var shown: String?

    /// `text` with the words of the take, all of them each time. No words: what the person typed.
    mutating func write(_ words: String, over text: String) -> String {
        guard !words.isEmpty else { return leave(text) }
        let new = field.write(words, over: text)
        shown = new
        return new
    }

    /// Words of another take go before those of this one.
    mutating func change(_ text: String, _ edit: (String) -> String) -> String {
        let new = field.change(text, edit)
        if shown != nil { shown = new }
        return new
    }

    /// What the person typed or corrected in `text`: all a draft keeps while the take can still change its words.
    mutating func typed(_ text: String) -> String {
        guard shown != nil else { return text }
        shown = text
        var copy = field
        return copy.discard(from: text)
    }

    /// The words of the take leave the composer. What the person corrected stays theirs.
    mutating func leave(_ text: String) -> String {
        guard shown != nil else { return text }
        shown = nil
        return field.discard(from: text)
    }

    /// The same for a composer that is gone: from what it held last.
    mutating func leave() {
        if let shown { _ = leave(shown) }
    }
}

/// The unsent text and files of a chat, or of the new chat of a project, on this device (#16).
@MainActor
enum MobileKeptDraft {
    /// The text of a new chat has its own place, one draft per project, with its "Draft" row in the list.
    private static func isNew(_ key: String) -> Bool { key.hasPrefix("draft:") }

    static func text(_ key: String) -> String {
        let kept = isNew(key) ? MobilePendingTasks.shared.draftText(projectId: MobileVoiceKey.projectId(ofDraft: key))
            : ComposerDraftStore.shared.draft(key)?.text
        return kept ?? ""
    }

    static func save(_ key: String, text: String, files: [AssetRef]) {
        if isNew(key) { save(key, text: text) }
        ComposerDraftStore.shared.save(key, .init(text: isNew(key) ? "" : text, attachments: files))
    }

    /// Its files stay. On the disk at once: these are the words of a dictation.
    static func save(_ key: String, text: String) {
        guard !isNew(key) else { return MobilePendingTasks.shared.saveDraft(projectId: MobileVoiceKey.projectId(ofDraft: key), text: text) }
        ComposerDraftStore.shared.edit(key) { _ in text }
        ComposerDraftStore.shared.flush()
    }

    /// The field of a composer that takes its draft back, before any word of a take enters it. `again`: it showed this
    /// draft before, which can have changed since (sent, or given back to it): the draft is right. The first time, what
    /// the screen put in the field itself goes after the kept words.
    nonisolated static func restored(field: String, kept: String, again: Bool) -> String {
        if again || field.isEmpty || field == kept { return kept }
        return kept.isEmpty ? field : kept + "\n\n" + field
    }
}
