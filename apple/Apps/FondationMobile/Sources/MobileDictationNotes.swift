import FondationKit
import FondationSpeech
import SwiftUI

// What the composer of a chat says of its dictations (#18), on a line of its own above the row of buttons: the row and the
// composer keep their size. Another chat and the home say nothing there, the banner over the title does.

enum MobileDictationNote: Equatable {
    /// Calm, with nothing to tap: during the take, and after Stop while its audio waits for the connection.
    case trouble(DictationTrouble)
    case transcribing(DictationRecording)
    case failed(DictationRecording)
    /// The take gave no audio to try again: no microphone, nothing heard.
    case error(MobileVoiceError)

    /// The connection is what it speaks of: the chip under the header would say it a second time.
    var saysConnection: Bool { if case .trouble(let trouble) = self { trouble.isConnection } else { false } }

    /// The take in progress, or the last one, as its own composer sees it.
    struct Last {
        var phase = DictationSession.Phase.idle
        var trouble: DictationTrouble?
        /// It has just ended and waits for the connection: the saved takes do not say it yet.
        var endedWaiting = false
        var error: MobileVoiceError?
        /// The saved takes were read since it ended.
        var isRead = true
    }

    /// `last`: nil in another chat than its own. `after`: the saved takes of this chat.
    static func of(_ last: Last?, after: DictationAfterStop?) -> Self? {
        if let last, last.phase != .idle { return last.trouble.map(Self.trouble) }
        if last?.endedWaiting == true { return .trouble(.connection(saved: true)) }
        if let error = last?.error, error != .transcriptionFailed { return .error(error) }
        switch after {
        case .waits: return .trouble(.connection(saved: true))
        case .transcribing(let take): return .transcribing(take)
        case .failed(let take): return .failed(take)
        case nil: return last?.isRead == true ? last?.error.map(Self.error) : nil
        }
    }

    /// The composer of the draft `key` now.
    @MainActor static func now(_ key: String, _ store: FondationStoreViewModel) -> Self? {
        let dictation = MobileDictation.shared, session = dictation.session, voice = MSGlobalVoice.shared, live = MSDictationLive.shared
        let error = dictation.error
        let own = voice.ownerKey == key || (voice.ownerKey == nil && error != nil)
        let last = own ? Last(phase: session.phase, trouble: session.trouble, endedWaiting: session.endedWaiting, error: error,
                              isRead: session.recordingId == nil || live.readTake == session.recordingId) : nil
        return of(last, after: live.after(key, connected: store.isConnected))
    }

    /// The page with this composer leaves the connection to it. `threadId` nil: the new chat on screen.
    @MainActor static func saysConnection(threadId: String?, _ store: FondationStoreViewModel) -> Bool {
        guard let key = threadId ?? MSGlobalVoice.shared.onScreen.first(where: { $0.hasPrefix("draft:") }) else { return false }
        return now(key, store)?.saysConnection == true
    }
}

struct MobileDictationNoteLine: View {
    @Environment(\.colorScheme) private var scheme
    let note: MobileDictationNote?
    let onSettings: () -> Void
    let onRecord: () -> Void

    var body: some View {
        switch note {
        case .trouble(let trouble): DictationConnectionLine(trouble).padding(.horizontal, 16).padding(.bottom, 6)
        case .transcribing(let take):
            HStack(spacing: 8) {
                Text(take.savedTitle(busy: true)).textFont(13).foregroundStyle(FStyle.fgMuted(scheme))
                Spacer(minLength: 8)
                ProgressView().controlSize(.small)
            }
            .padding(.horizontal, 16).padding(.bottom, 6)
            .accessibilityElement(children: .combine)
            .transition(.opacity)
        case .failed(let take):
            failure(take.savedTitle(), action: MobileVoiceError.transcriptionFailed.action, onAction: { MSDictationLive.shared.transcribe(take.id) }) {
                MSDictationLive.shared.hide(take.id)
            }
        case .error(let error):
            if MSGlobalVoice.isAvailable { // else the button of the Voice settings is in the row
                failure(error.shortLabel, action: error.action, onAction: {
                    if error.action.text == "Settings" {
                        MobileDictation.shared.dismissError()
                        onSettings()
                    } else {
                        MSDictationLive.shared.retryAfterError(record: onRecord)
                    }
                }) { MobileDictation.shared.dismissError() }
            }
        case nil: EmptyView()
        }
    }

    /// One row. Too narrow for it, large text included: the words first, with the whole width, then the buttons.
    private func failure(_ words: String, action: (label: String, text: String), onAction: @escaping () -> Void,
                         onDismiss: @escaping () -> Void) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                said(words).lineLimit(1).fixedSize()
                Spacer(minLength: 8)
                buttons(action, onAction, onDismiss)
            }
            VStack(alignment: .leading, spacing: 0) {
                said(words).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    buttons(action, onAction, onDismiss)
                    Spacer(minLength: 0)
                }
                .padding(.leading, -12) // the word of the button stands under the first one
            }
        }
        .padding(.leading, 16).padding(.trailing, 4)
        .accessibilityElement(children: .contain)
        .transition(.opacity)
    }

    private func said(_ words: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle").glyphFont(12).foregroundStyle(FTone.danger.color).accessibilityHidden(true)
            Text(words).textFont(13).foregroundStyle(FStyle.fg(scheme))
        }
    }

    @ViewBuilder private func buttons(_ action: (label: String, text: String), _ onAction: @escaping () -> Void,
                                      _ onDismiss: @escaping () -> Void) -> some View {
        Button(action: onAction) {
            Text(action.text).textFont(13, weight: .medium).foregroundStyle(FStyle.fg(scheme)).lineLimit(1).fixedSize()
                .padding(.horizontal, 12)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action.label)
        Button(action: onDismiss) {
            Image(systemName: "xmark").glyphFont(12).foregroundStyle(FStyle.fgMuted(scheme))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss voice input error")
    }
}
