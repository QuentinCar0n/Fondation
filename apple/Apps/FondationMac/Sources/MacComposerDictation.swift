import FondationKit
import SwiftUI

/// The take in progress and the field it writes in (#16, #18).
extension FondationMacRootView {
    /// A take starts: it writes in the field on screen, and stays with that draft in another chat.
    func dictationWillStart() {
        dictation.baseURL = store.baseURL // moteurs Whisper local et cloud du démon
        dictation.projectId = store.shell?.activeThreads.first { $0.id == store.selectedThreadId }?.projectId ?? draftProject?.id
        dictationField = DictationField(promptText)
        dictationKey = composerKey; dictation.fieldKey = composerKey
        dictation.originKey = draftKey; dictation.originLabel = store.selectedThread?.title ?? "New chat"
        // "Esc discards" : le composer revient au texte d'avant la dictée.
        dictation.onDiscard = { editDraft(dictationKey) { dictationField.discard(from: $0) } }
        // Usage and Welcome cover the window and leave the focus to the composer behind them.
        dictation.escapeWaits = {
            triggers.isOpen || cx.heldText != nil || showSettings || showSearchSheet || showFilePicker || showProjectSearch
                || page == .usage || showWelcome
                || (envCardPeek && showRightPanel) || PendingQuestionModel.shared.otherFocused || ModelPickerJump.shared.isOpen
        }
    }

    /// The microphone of the short bar, once the full composer is on screen.
    func startDictation() {
        guard !dictation.isRecording, !dictation.isBusy else { return }
        dictationWillStart()
        dictation.start(onText: writeDictation)
    }

    /// What was typed since stays (#16).
    func writeDictation(_ text: String) { editDraft(dictationKey) { dictationField.write(text, over: $0) } }

    /// The take in progress, or the last one, is of the chat on screen.
    var dictationIsHere: Bool { dictation.originKey.isEmpty || dictation.originKey == draftKey || dictation.fieldKey == composerKey }

    /// The calm line of this chat (#18): during its take, then after Stop while the audio waits for the connection.
    var dictationTrouble: DictationTrouble? {
        if dictationIsHere, dictation.isRecording || dictation.isBusy { return dictation.session.trouble }
        return MacDictationTakes.shared.waits(chat: draftKey, field: composerKey) ? .connection(saved: true) : nil
    }

    /// Puts a recovered take in the draft `draft`, on screen or not, else in the one on screen. Gives the key of the
    /// draft that has it. In a field where the person speaks, its words stand before those of the take in progress.
    func insertTake(_ take: DictationRecording, in draft: String?) -> String {
        let key = draft ?? composerKey
        let add: (String) -> String = { DictationMerge.insert(take, into: $0) }
        if stash.edit(key, add) { return key }
        let speaking = dictationKey == key && (dictation.isRecording || dictation.isBusy)
        // On this Mac at once: the field is kept a moment later, and not while the person speaks.
        if key == shownDraftKey ?? composerKey { ComposerDraftStore.shared.edit(key, add) }
        editDraft(key) { speaking ? dictationField.change($0, add) : add($0) }
        ComposerDraftStore.shared.flush()
        return key
    }

    /// Saved, cancelled, removed or started: the draft of the chat is back in the field. A take that still writes in
    /// the edit goes on in that draft, with all its words.
    func queuedEditEnded(_ runId: String) {
        let key = ComposerDraftStore.editKey(runId), shown = shownDraftKey == key
        let speaking = dictationKey == key && (dictation.isRecording || dictation.isBusy)
        if speaking, shown {
            promptText = dictationField.discard(from: promptText)
        } else if speaking {
            ComposerDraftStore.shared.edit(key) { dictationField.discard(from: $0) }
        }
        if shown { keepDraft(key) }
        queued.closeEdit(runId)
        if shown { loadDraft(composerKey) }
        guard speaking else { return }
        dictationKey = dictation.originKey
        dictation.fieldKey = dictationKey
        editDraft(dictationKey) {
            dictationField = DictationField($0)
            return dictationField.write(dictation.transcript, over: $0)
        }
    }
}
