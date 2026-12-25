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

    /// The system ends a placeholder in "…" after one line. At the accessibility text sizes one line
    /// holds about 12 letters, so the words are drawn under the empty field and wrap (#21).
    private var wrapsPlaceholder: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if wrapsPlaceholder, text.isEmpty {
                Text(ThreadStatusLine.largeTextPlaceholder(placeholder))
                    .font(.body)
                    .foregroundStyle(Color(uiColor: .placeholderText))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { focused.wrappedValue = true }
                    .padding(.horizontal, isPad ? 16 : 14)
                    .padding(.top, isPad ? 14 : 13)
                    .padding(.bottom, isPad ? 8 : 2)
                    .accessibilityHidden(true) // the field says it as its hint
            }
            field
        }
    }

    private var field: some View {
        TextField(wrapsPlaceholder ? "" : placeholder, text: $text, axis: .vertical)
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
            .accessibilityHint(hint.isEmpty && wrapsPlaceholder && text.isEmpty ? placeholder : hint)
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
                Image(systemName: "plus").glyphFont(17, weight: .medium).foregroundStyle(MStyle.fg)
                    .mobileComposerDisc()
            }
        }
    }
}

extension View {
    /// The resting controls of the iPhone composer (+, microphone) sit on the send button's own 36 pt disc,
    /// in a quieter fill, inside a 44 pt target: the row reads as one set.
    func mobileComposerDisc() -> some View {
        frame(width: 36, height: 36)
            .background(MStyle.fg.opacity(0.06), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Circle())
    }

    /// The model's name, on a capsule of the same height and fill as the discs around it.
    func mobileComposerCapsule() -> some View {
        padding(.horizontal, 12).frame(minHeight: 36)
            .background(MStyle.fg.opacity(0.06), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Capsule())
    }
}

/// Dictée : Speech (micro). What failed is said on the line above the row (MobileDictationNotes.swift).
/// Sans dictée disponible (Settings > Voice), après une erreur : engrenage « Voice » (ComposerDictationButton).
struct MobileComposerVoiceControl: View {
    let store: FondationStoreViewModel
    let dictation: MobileDictation
    let isPad: Bool
    /// MobileVoiceKey of the composer.
    var draft = ""
    /// [w4] Voice > Raw audio : le micro joint un enregistrement.
    let rawAudioMic: Bool
    let rawAudioCount: Int
    @Binding var rawAudioHint: Bool
    @Binding var showVoiceSettings: Bool
    let onRawAudioFile: (MobileIncomingFile) -> Void
    let onMicTap: () -> Void
    let onStartDictation: () -> Void

    /// A take in progress comes first, in every chat: its microphone shows it and stops it (#10).
    static func showsRawAudio(_ rawAudioMic: Bool, _ state: DictationVoiceState) -> Bool { rawAudioMic && state == .idle }

    /// iPad: the pause and its "Resume" show in the composer the take writes to. The iPhone has its recording row.
    static func showsPause(isPad: Bool, _ state: DictationVoiceState, draft: String, owner: String?) -> Bool {
        isPad && state == .paused && (draft.isEmpty || owner == draft)
    }

    private var paused: Bool {
        Self.showsPause(isPad: isPad, dictation.voiceState, draft: draft, owner: MSGlobalVoice.shared.ownerKey)
    }

    var body: some View {
        control.modifier(W4RawAudioHandover(draft: draft, count: rawAudioCount, connected: store.isConnected, onFile: onRawAudioFile))
    }

    @ViewBuilder
    private var control: some View {
        if !MSGlobalVoice.isAvailable {
            if let e = dictation.error, e != .noSpeech { MSVoiceSettingsButton(store: store) }
        } else if Self.showsRawAudio(rawAudioMic, dictation.voiceState) {
            W4RawAudioMicButton(draft: draft, existingCount: rawAudioCount)
        } else {
            Button(action: onMicTap) {
                MobileComposerMicGlyph(dictation: dictation, isPad: isPad, pill: !paused)
            }
            .buttonStyle(.plain)
            .disabled(dictation.voiceState == .transcribing) // one take at a time, in every chat (#19)
            .accessibilityLabel(dictation.voiceState.stops ? "Stop voice input" : "Start voice input")
            .accessibilityValue(dictation.voiceState.accessibilityValue)
            .alert("Raw audio", isPresented: $rawAudioHint) {
                Button("Cancel", role: .cancel) {}
                Button("Voice settings") { showVoiceSettings = true }
                Button("Start dictation", action: onStartDictation)
            } message: { Text("This model accepts audio. You can turn on raw audio in Voice settings.") }
            .sheet(isPresented: $showVoiceSettings) { NavigationStack { MobileSettingsVoice(store: store) } }
            .modifier(MobileComposerPausePill(dictation: dictation, paused: paused))
        }
    }
}

extension DictationVoiceState {
    /// What the microphone of a composer shows of a take. Paused (a call, Siri, the Pause button), it is not listening.
    init(_ phase: DictationSession.Phase, paused: Bool) {
        switch phase {
        case .idle: self = .idle
        case .preparing: self = .preparing
        case .recording: self = paused ? .paused : .listening
        case .finishing: self = .transcribing
        }
    }

    /// A tap on the microphone ends the take, also while its engine gets ready (#18).
    var stops: Bool { self == .preparing || self == .listening || self == .paused }
}

/// The microphone of the iPad during a pause: its pill grows to say so and to hold "Resume" (#10).
private struct MobileComposerPausePill: ViewModifier {
    let dictation: MobileDictation
    let paused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        HStack(spacing: 0) {
            content
            if paused {
                HStack(spacing: 0) {
                    Text("Paused").textFont(14).foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.leading, 4)
                        .accessibilityHidden(true) // the value of the microphone says it
                    Button { dictation.resume() } label: {
                        Text("Resume").textFont(14, weight: .medium).foregroundStyle(FStyle.fg(scheme))
                            .padding(.horizontal, 12)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Resume dictation")
                    .padding(.vertical, -6) // a target of 44 pt in a row of 32 pt: the composer keeps its height
                }
                .lineLimit(1)
                .fixedSize()
                .transition(.opacity)
            }
        }
        .background { if paused { DictationPillBackground(state: .paused, levels: { [] }, tint: FStyle.accent(scheme)) } }
        .animation(.dictationMorph(reduceMotion: reduceMotion), value: paused)
    }
}

/// Pastille animée du micro, partagée avec le Mac (DictationVoiceVisuals) : onde, préparation, transcription.
struct MobileComposerMicGlyph: View {
    let dictation: MobileDictation
    let isPad: Bool
    /// Its own background, unless it sits in a larger pill.
    var pill = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        glyph
            .frame(width: isPad ? 32 : 44, height: isPad ? 32 : 44)
            .background {
                if pill, dictation.voiceState != .idle {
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
        else { Image(systemName: "mic").glyphFont(16).foregroundStyle(MStyle.fg.opacity(0.75)).mobileComposerDisc() }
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
