import FondationKit
import SwiftUI

// MARK: - Parties du compositeur

// Structs non génériques à entrées explicites : chacune coupe la profondeur du type de vue du
// compositeur (débordement de pile au lancement sur iPhone quand tout vivait dans un seul `some View`).

/// Haut du compositeur : lecture à voix haute, nouvelle session, citation en réponse.
struct MobileComposerHeader: View {
    let voice: VoiceController
    let showsReadAloud: Bool
    let freshSessionThreadId: String?
    let onDismissFreshSession: (String) -> Void
    let quote: String?
    let onOpenQuote: () -> Void
    let onCancelQuote: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsReadAloud {
                MobileReadAloudBar(voice: voice).padding(.bottom, 6)
            }
            if let tid = freshSessionThreadId {
                MobileFreshSessionBanner { onDismissFreshSession(tid) }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
            }
            if let q = quote { quoteBar(q) }
        }
    }

    private func quoteBar(_ q: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left").glyphFont(11)
            Button(action: onOpenQuote) {
                Text(q.replacingOccurrences(of: "\n", with: " ")).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open quote")
            Spacer(minLength: 4)
            Button(action: onCancelQuote) { FIcon(name: .x, size: 12, color: FStyle.fgMuted(scheme)) }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel reply")
        }
        .textFont(12)
        .foregroundStyle(FStyle.fgMuted(scheme))
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .background(FStyle.pill(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Replying to response")
    }
}

/// Champ du message : grandit jusqu'à 6 lignes sur iPhone, puis défile (8 sur iPad).
struct MobileComposerPromptField: View {
    let placeholder: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let isPad: Bool
    let label: String
    let hint: String
    let onTextChange: (String, String) -> Void
    /// Return pressed on a hardware keyboard with "Return sends" on: sends and returns true, or
    /// returns false (nothing to send) so Return inserts its line break.
    var onReturnSend: (() -> Bool)? = nil
    @AppStorage(MobilePref.enterSends.key) private var enterSends = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TextField(placeholder, text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.body) // the size of a message, on iPad too (#21)
            .foregroundStyle(FStyle.fg(scheme))
            .lineLimit(1...(typeSize.isAccessibilitySize ? 3 : (isPad ? 8 : 6)))
            .focused(focused)
            .frame(minHeight: isPad ? 46 : 26, alignment: .topLeading)
            .padding(.horizontal, isPad ? 16 : 14)
            .padding(.top, isPad ? 14 : 13)
            .padding(.bottom, isPad ? 8 : 2)
            .accessibilityLabel(label)
            .e2eMarker("fd.composer.field", value: text) // E2E contract
            .onAppear { MobileComposerAutocomplete.install() } // suggestions et prédictions du clavier
            .accessibilityHint(hint)
            .onChange(of: text) { old, new in onTextChange(old, new) }
            .dictationAutoScroll(text: text, active: MobileDictation.shared.recording || MobileDictation.shared.preparing) // #20
            // Settings > General > Send with: Return sends, Shift-Return (or Option-Return) inserts a line break.
            // Command-Return stays with the send button's shortcut.
            .onKeyPress(.return, phases: .down) { press in
                guard enterSends, let onReturnSend, press.modifiers.isDisjoint(with: [.shift, .option, .command]) else { return .ignored }
                return onReturnSend() ? .handled : .ignored
            }
            .alert("Pasted text is too large for this message", isPresented: Binding(get: { MobileThreadB1ComposerState.shared.tooLargePaste },
                                                                                  set: { MobileThreadB1ComposerState.shared.tooLargePaste = $0 })) {
                Button("OK", role: .cancel) {}
            } message: { Text("Remove some text or an attachment, then paste again.") } // [threads-B1]
    }
}

/// Bouton + du plateau "Add to message" (MobileAttachmentTray.swift).
/// Also holds what left the resting row (UI reference audit 2026-12-19, item 1): permissions,
/// the thread's devices and browser tabs, and compaction.
struct MobileComposerAttachControl: View {
    let actions: MobileAttachmentTrayActions
    @Binding var open: Bool
    let isPad: Bool
    var extras: AnyView = AnyView(EmptyView())
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        MobileAttachButton(actions: actions, open: $open, extras: extras) {
            if isPad {
                FIcon(name: .attach, size: 16, color: FStyle.fgMuted(scheme)).frame(width: 32, height: 32).contentShape(Rectangle())
            } else {
                Image(systemName: "plus").glyphFont(19, weight: .medium).foregroundStyle(MStyle.fg)
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
        }
    }
}

/// Dictée : Speech (micro), pilule d'erreur à la place du bouton en cas d'échec.
/// Sans dictée disponible (Settings > Voice), après une erreur : engrenage « Voice » (ComposerDictationButton).
struct MobileComposerVoiceControl: View {
    let store: FondationStoreViewModel
    let dictation: MobileDictation
    let isPad: Bool
    /// [w4] Voice > Raw audio : le micro joint un enregistrement.
    let rawAudioMic: Bool
    let rawAudioCount: Int
    @Binding var rawAudioHint: Bool
    @Binding var showVoiceSettings: Bool
    let onRawAudioFile: (MobileIncomingFile) -> Void
    let onOpenSettings: () -> Void
    let onMicTap: () -> Void
    let onStartDictation: () -> Void

    var body: some View {
        if !MSGlobalVoice.isAvailable {
            if let e = dictation.error, e != .noSpeech { MSVoiceSettingsButton(store: store) }
        } else if let err = dictation.error {
            MobileVoiceErrorPill(error: err, onAction: {
                if err.action.text == "Settings" {
                    dictation.dismissError()
                    onOpenSettings()
                } else {
                    MSDictationLive.shared.retryAfterError(record: onStartDictation)
                }
            }, onDismiss: { dictation.dismissError() })
        } else if rawAudioMic {
            W4RawAudioMicButton(existingCount: rawAudioCount, onFile: onRawAudioFile)
        } else {
            Button(action: onMicTap) {
                MobileComposerMicGlyph(dictation: dictation, isPad: isPad)
            }
            .buttonStyle(.plain)
            .disabled(dictation.preparing) // one take at a time, in every chat (#19)
            .accessibilityLabel(dictation.recording ? "Stop voice input" : "Start voice input")
            .accessibilityValue(dictation.voiceState.accessibilityValue)
            .alert("Raw audio", isPresented: $rawAudioHint) {
                Button("Cancel", role: .cancel) {}
                Button("Voice settings") { showVoiceSettings = true }
                Button("Start dictation", action: onStartDictation)
            } message: { Text("This model accepts audio. You can turn on raw audio in Voice settings.") }
            .sheet(isPresented: $showVoiceSettings) { NavigationStack { MobileSettingsVoice(store: store) } }
        }
    }
}

/// Pastille animée du micro, partagée avec le Mac (DictationVoiceVisuals) : onde, préparation, transcription.
struct MobileComposerMicGlyph: View {
    let dictation: MobileDictation
    let isPad: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        glyph
            .frame(width: isPad ? 32 : 44, height: isPad ? 32 : 44)
            .background {
                if dictation.voiceState != .idle {
                    DictationPillBackground(state: dictation.voiceState, levels: { dictation.levels }, tint: FStyle.accent(scheme))
                        .padding(isPad ? 0 : 4)
                }
            }
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var glyph: some View {
        if dictation.voiceState != .idle {
            DictationVoiceGlyph(state: dictation.voiceState, levels: { dictation.levels }, tint: FStyle.accent(scheme),
                                bars: isPad ? 5 : 7, barWidth: isPad ? 2.5 : 3, spacing: 2.5, maxHeight: isPad ? 16 : 18)
        }
        else if isPad { Image(systemName: "mic").glyphFont(14, weight: .medium).foregroundStyle(FStyle.fgMuted(scheme)) }
        else { Image(systemName: "mic").glyphFont(18).foregroundStyle(MStyle.muted) }
    }
}

/// Bouton de fin de rangée : Stop / Queue / Steer pendant un tour, Resume d'une file en pause, sinon Send.
struct MobileComposerSendControl: View {
    let store: FondationStoreViewModel
    let canSend: Bool
    let followUp: MobileFollowUp
    let blockedReason: String?
    /// Brouillon vide (texte, pièces jointes, envois, dictée).
    let draftEmpty: Bool
    let onSend: (MobileFollowUp?) -> Void
    let sendButton: AnyView

    var body: some View {
        if !MobileThreadB2Scopes.shared.canOperateThread {
            // Read-only pairing link (no orchestration:operate): nothing to send or stop.
            EmptyView()
        } else if store.selectedThread?.runState.isWorking == true || (store.selectedThread.map { $0.waitsOnApproval && $0.runState.isAwaitingInput } == true && draftEmpty),
                  let tid = store.selectedThreadId {
            // "Stop agent" brouillon vide, sinon Queue / Steer now (appui long : le choix).
            MobileComposerActionButton(
                working: true, canSend: canSend,
                followUp: followUp,
                onSend: onSend,
                onStop: { Haptics.play(.stop); MobileStopState.shared.request(tid); Task { await store.cancelRun(threadId: tid) } },
                blockedReason: blockedReason // [threads-B1]
            )
        } else if let t = store.selectedThread, (t.queuedTurns ?? 0) > 0, draftEmpty {
            // [w4] File en pause sans tour actif, le bouton reprend le fil (« Resume thread »).
            W4ResumeThreadButton(store: store, threadId: t.id)
        } else {
            sendButton
        }
    }
}
