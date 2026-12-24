import FondationKit
import SwiftUI

/// A command the daemon refused or never got (an approval, an answer, a stop) says so in the window, as the
/// iPhone does (#16). An answer keeps its card to try again; anything else offers it here.
struct MacActionFailureToast: ViewModifier {
    let store: FondationStoreViewModel

    func body(content: Content) -> some View {
        content.onChange(of: store.actionFailure?.id) { _, id in
            guard id != nil, let f = store.actionFailure else { return }
            let retry = f.canRetry && f.requestId == nil
            ToastCenter.shared.show(.error, f.title, description: f.message,
                                    action: retry ? .init(title: "Try again") { Task { await store.retryFailedAction() } } : nil, duration: 10)
            if !retry { store.dismissActionFailure() }
        }
    }
}

/// What the person sent while dictating, in a chat left before the words were final (#16).
@MainActor
enum MacSendAfterDictation {
    /// Stops the take and waits for its last words (the slowest engine gives up after 20 s).
    static func end(_ dictation: DictationController) async {
        dictation.stop()
        for _ in 0..<250 where dictation.isRecording || dictation.isBusy { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// The message, addressed at the click, leaves with the draft the take has filled. Without an address (a new
    /// chat, a command, an answer) the words stay in that draft, and the app says so.
    static func finish(_ key: String, message: OutboxMessage?, store: FondationStoreViewModel, cx: ComposerExtras) {
        guard let draft = ComposerDraftStore.shared.draft(key), draft.hasContent else { return }
        guard var m = message, !draft.text.hasPrefix("/") else {
            NoticeCenter.shared.post(AppNotice(id: "sent-after-dictation", kind: .info, title: "Message kept as a draft"))
            return
        }
        m.text = cx.applyParkedQuotes(of: key, to: draft.text)
        m.attachments = draft.attachments.isEmpty ? nil : draft.attachments
        // As on screen: "/clear" typed before it holds for this message, not during a turn.
        let working = store.shell?.activeThreads.first { $0.id == key }?.runState.isWorking == true
        let compact: @MainActor () async -> Void = { await cx.compactFirstIfNeeded(store: store, threadId: key) }
        MacMessageSend.send(m, store: store, from: key, prepare: working ? nil : compact)
        ComposerDraftStore.shared.save(key, .init(text: ""))
    }

    /// The chat was left before its message could go. It goes once its files are there; when one failed since, it
    /// stays a draft. If the person comes back first, `next` goes on from the composer, with the `keys` of its
    /// Return (#25). `onScreen`: nil while a chat takes the place of another, nothing can be read or sent then.
    static func away(_ key: String, keys: NSEvent.ModifierFlags?, message: OutboxMessage?, files: DraftUploadQueue.Wait?,
                     store: FondationStoreViewModel, cx: ComposerExtras, onScreen: () -> Bool?, next: () -> Void) async {
        cx.goingOn.insert(key)
        while onScreen() == nil || (onScreen() == false && files?.holds == true) { try? await Task.sleep(for: .milliseconds(100)) }
        cx.goingOn.remove(key)
        let failed = files?.lost == true
        guard onScreen() == true else { return finish(key, message: failed ? nil : message, store: store, cx: cx) }
        guard !failed, cx.heldText == nil else { return } // sent again by the person already
        cx.keepKeys(keys)
        next()
        cx.releaseKeys()
    }
}

/// Commands of the composer about the chat itself.
@MainActor
enum MacThreadCommand {
    static let all = ["/compact", "/fork", "/settle"]

    static func run(_ command: String, on tid: String, store: FondationStoreViewModel) {
        Task {
            switch command {
            case "/compact": await store.compactThread(tid)
            case "/fork": await store.forkThread(tid)
            default: await store.settleThread(tid, settled: true)
            }
        }
    }

    /// Why the host refused a message whose text is back in the field.
    static func tell(_ r: RejectedMessage) {
        if !r.reason.isEmpty { ToastCenter.shared.show(.error, "Message not sent", description: r.reason) }
    }

    /// "/side <question>". Not taken by the host: the command goes back to its chat, with the reason (#16) and the
    /// audio of its words, kept until then (#18). False: no chat to ask about, the command stays in the field.
    static func side(_ question: String, typed: String, from draft: String, store: FondationStoreViewModel) -> Bool {
        guard let project = store.activeProject?.id, let parent = store.selectedThreadId else { return false }
        let m = SideChatMessage(text: question, files: [], parent: parent, project: project, provider: "claude-default", new: true)
        let takes = DictationDraftTakes.shared, words = takes.setAside(draft)
        Task {
            let back = await store.sendSideChat(m)
            takes.settle(words, delivered: back == nil, backTo: parent)
            if let back { MessageOutbox.shared.reject(parent, RejectedMessage(text: typed, reason: back.failure ?? "")) }
        }
        return true
    }

    /// The other way to send during a turn: ⌘ Return, or ⌘ ⇧ Return when ⌘ Return already sends.
    /// `held`: the keys of its Return, for a message that waited before it left (#25).
    static func alternate(_ sendShortcut: String, held: NSEvent.ModifierFlags? = nil) -> Bool {
        let flags = held ?? NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        return sendShortcut == "cmdEnter" ? flags.contains([.command, .shift]) : flags.contains(.command)
    }
}
