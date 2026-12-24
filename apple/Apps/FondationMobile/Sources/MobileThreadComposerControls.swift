// Boutons de droite du composer iOS, copiés de l'app native :
// ComposerDictationControl.tsx (micro), ComposerToolbar.tsx ComposerActionButton + SendActionButton
// de ThreadComposer.tsx (Send / Queue / Steer now, Stop agent).
import SwiftUI
import UIKit
import FondationKit

/// Micro du composer : "Start dictation", "Stop voice input", "Preparing voice input" (roue).
/// Appui court : bascule (un second appui valide). Appui maintenu : parler tant que le doigt reste posé.
/// Pendant l'écoute : onde du micro (appui = valider), croix « Cancel dictation » et puce de langue
/// (Auto / FR / EN). Le texte partiel s'écrit dans le champ (MSGlobalVoiceOwner).
struct MobileDictationButton: View {
    @Environment(\.colorScheme) private var scheme
    let dictation: MobileDictation
    var disabled = false
    let onText: (String) -> Void
    @AppStorage(DictationPrefs.language) private var language = DictationLanguage.auto.rawValue
    @State private var pressStart: Date?
    @State private var startedByPress = false

    private var busy: Bool { dictation.preparing }
    private var label: String {
        busy ? "Preparing voice input" : (dictation.recording ? "Stop voice input" : "Start dictation")
    }

    var body: some View {
        let state = dictation.voiceState
        let active = state != .idle
        // Même langage que le Mac : pastille en verre, ✕ et langue à gauche, onde au vrai niveau du micro.
        HStack(spacing: 0) {
            if active {
                Button { dictation.cancel() } label: {
                    Image(systemName: "xmark").glyphFont(12, weight: .semibold).foregroundStyle(MStyle.muted)
                        .frame(width: 28, height: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel dictation")
                .transition(.scale(scale: 0.5, anchor: .trailing).combined(with: .opacity))
                if dictation.recording { languageChip.transition(.opacity) }
            }
            mic
        }
        .padding(.leading, active ? 4 : 0)
        .background {
            if active {
                DictationPillBackground(state: state, levels: { dictation.levels }, tint: FStyle.accent(scheme))
                    .padding(.vertical, 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.85, anchor: .trailing)))
            }
        }
        .animation(.dictationMorph, value: state)
    }

    private var mic: some View {
        let state = dictation.voiceState
        return ZStack {
            if state == .idle {
                Image(systemName: "mic").glyphFont(18).foregroundStyle(MStyle.muted)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                // Isolé : seule cette vue suit les niveaux, à la cadence de l'écran (ProMotion compris).
                DictationVoiceGlyph(state: state, levels: { dictation.levels }, tint: FStyle.accent(scheme),
                                    bars: 7, barWidth: 3, spacing: 2.5, maxHeight: 18)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .frame(width: 44, height: 44) // zone de toucher 44 pt, alignée sur le bouton d'envoi
        .contentShape(Rectangle())
        .opacity(!busy && !dictation.recording && disabled ? 0.4 : 1)
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard pressStart == nil else { return }
                pressStart = Date()
                if !dictation.recording && !busy && !disabled {
                    startedByPress = true
                    dictation.start(onText: onText, onPartial: { MSGlobalVoice.shared.setLive($0) })
                    Haptics.tap()
                }
            }
            .onEnded { _ in
                let held = pressStart.map { Date().timeIntervalSince($0) } ?? 0
                pressStart = nil
                if startedByPress {
                    startedByPress = false
                    // Maintenu : on relâche, on envoie. Appui court : l'écoute continue (bascule).
                    if held >= 0.4 { dictation.stop() }
                } else if dictation.recording {
                    dictation.stop()
                }
            })
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(dictation.voiceState.accessibilityValue)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if dictation.recording { dictation.stop() }
            else if !busy && !disabled { dictation.start(onText: onText, onPartial: { MSGlobalVoice.shared.setLive($0) }) }
        }
        .accessibilityAction(named: "Cancel dictation") {
            if busy || dictation.recording { dictation.cancel() }
        }
    }

    private var languageChip: some View {
        Menu {
            Picker("Dictation language", selection: $language) {
                ForEach(DictationLanguage.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
        } label: {
            Text(language == "auto" ? "Auto" : language.uppercased())
                .textFont(11, weight: .semibold).foregroundStyle(MStyle.muted)
                .frame(minWidth: 26, minHeight: 40).contentShape(Rectangle())
        }
        .onChange(of: language) { _, v in dictation.session.setLanguage(DictationLanguage(rawValue: v) ?? .auto) }
        .accessibilityLabel("Dictation language")
    }
}

/// Onde du micro : barres arrondies qui suivent les derniers niveaux.
struct MobileDictationWaveform: View {
    let levels: [Float]
    var color: Color
    var bars = 5

    var body: some View {
        let recent = Array(levels.suffix(bars))
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(0..<bars, id: \.self) { i in
                let v = i < recent.count ? CGFloat(recent[i]) : 0
                Capsule().fill(color).frame(width: 3, height: max(3, 18 * min(1, v)))
            }
        }
        .animation(.linear(duration: 0.08), value: levels)
        .accessibilityHidden(true)
    }
}

/// Suite d'un tour en cours : file d'attente ou réorientation.
/// Envoi pendant un tour, selon le réglage partagé `follow_up_mode` (#11) : `auto` laisse le daemon
/// choisir, `ask` ouvre le menu à chaque envoi, `queue` / `steer` fixent le choix.
enum MobileFollowUp: String {
    case queue, steer, auto, ask
    /// Ancien réglage local, importé une fois dans le réglage partagé et lu par un vieux daemon.
    static let oldSettingKey = "fondation.mobile.followUp"
    var title: String { self == .queue ? "Queue" : "Steer now" }
    /// Libellé du bouton d'envoi : "Queue", "Steer" ou "Send".
    var sendLabel: String { self == .queue ? "Queue" : self == .steer ? "Steer" : "Send" }
    var subtitle: String { self == .queue ? "Run after the current turn" : "Interrupt what the agent is doing" }
    var icon: String { self == .queue ? "list.number" : self == .steer ? "arrow.turn.left.up" : "arrow.up" }
    var other: MobileFollowUp { self == .queue ? .steer : .queue }
    /// Les deux choix du menu, celui du réglage en premier.
    var choices: [MobileFollowUp] { self == .steer ? [.steer, .queue] : [.queue, .steer] }
}

/// What the composer's action button does now, in Simple mode as in Advanced (#11).
enum MobileSendControl: Equatable {
    case saving, stop
    /// "Ask each time": a tap opens Queue and Steer now.
    case choose
    /// A tap follows the setting; a long press picks Queue or Steer now for this message.
    case sendOrChoose
    case send

    static func of(working: Bool, canSend: Bool, saving: Bool, followUp: MobileFollowUp) -> MobileSendControl {
        guard working else { return .send }
        if saving { return .saving }
        guard canSend else { return .stop }
        return followUp == .ask ? .choose : .sendOrChoose
    }

    /// "Ask each time" asks whatever sent the message: the arrow of a dictation and the Return key open the
    /// same two choices as a tap on the button.
    static func asks(working: Bool, picked: MobileFollowUp?, setting: String) -> Bool {
        working && picked == nil && setting == MobileFollowUp.ask.rawValue
    }
}

/// "Choose how to send this message", for a message that did not leave from the button.
struct MobileFollowUpQuestion: ViewModifier {
    @Binding var isPresented: Bool
    let onSend: (MobileFollowUp) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Choose how to send this message", isPresented: $isPresented, titleVisibility: .visible) {
            ForEach(MobileFollowUp.ask.choices, id: \.rawValue) { choice in
                Button(choice.title) { onSend(choice) }
            }
        }
    }
}

/// Bouton d'action du composer : "Stop agent" (danger) quand l'agent travaille et que le brouillon est
/// vide ; sinon envoi. Pendant un tour, l'envoi suit le réglage Follow-up et un appui long ouvre
/// "Choose how to send this message" (Queue / Steer now).
struct MobileComposerActionButton: View {
    let working: Bool
    let canSend: Bool
    let followUp: MobileFollowUp
    let onSend: (MobileFollowUp?) -> Void
    let onStop: () -> Void
    /// [ios-threads] `accessibilityLabel={sendBlockedReason ?? sendLabel}`.
    var blockedReason: String? = nil

    var body: some View {
        control.background {
            // Command-Return, as on the send button of a chat at rest: a menu takes no shortcut of its own.
            if canSend, blockedReason == nil {
                Button("") { onSend(nil) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var control: some View {
        switch MobileSendControl.of(working: working, canSend: canSend, saving: blockedReason == "Saving…", followUp: followUp) {
        case .saving:
            // [threads-B1] A queued edit being saved keeps a disabled send button labelled "Saving…".
            circle(icon: "arrow.up", fill: MStyle.control, tint: MStyle.muted)
                .accessibilityElement().accessibilityLabel(blockedReason ?? "").accessibilityAddTraits(.isButton)
        case .stop:
            Button(action: onStop) {
                circle(icon: "stop.fill", fill: MStyle.dangerSoft, tint: MStyle.danger)
            }
            .buttonStyle(MobileOpacityPress())
            .accessibilityLabel("Stop agent")
            .accessibilityIdentifier("fd.composer.stop") // E2E contract
        case .choose:
            // Ask each time: a tap opens the choice.
            Menu { choiceMenu } label: {
                circle(icon: followUp.icon, fill: MStyle.primary, tint: MStyle.onPrimary)
            }
            .accessibilityLabel(blockedReason ?? "Choose how to send this message")
            .accessibilityIdentifier("fd.composer.send") // E2E contract
        case .sendOrChoose:
            Menu {
                Section("Choose how to send this message") {
                    ForEach(followUp.choices, id: \.rawValue) { action in
                        Button { onSend(action) } label: {
                            Label {
                                Text(action.title)
                                Text(action.subtitle)
                            } icon: {
                                if action == followUp { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            } label: {
                circle(icon: followUp.icon, fill: MStyle.primary, tint: MStyle.onPrimary)
            } primaryAction: {
                onSend(nil)
            }
            .accessibilityLabel(blockedReason ?? followUp.sendLabel)
            .accessibilityHint("Choose how to send this message")
            .accessibilityIdentifier("fd.composer.send") // E2E contract
        case .send:
            Button { onSend(nil) } label: {
                // Accent quand l'envoi est possible ; sinon disque neutre et flèche atténuée (état désactivé net).
                circle(icon: "arrow.up", fill: canSend ? MStyle.primary : MStyle.fg.opacity(0.08),
                       tint: canSend ? MStyle.onPrimary : MStyle.muted.opacity(0.55))
            }
            .buttonStyle(MobileOpacityPress())
            .disabled(!canSend)
            .accessibilityLabel(blockedReason ?? "Send")
            .accessibilityIdentifier("fd.composer.send") // E2E contract
        }
    }

    private var choiceMenu: some View {
        Section("Choose how to send this message") {
            ForEach(followUp.choices, id: \.rawValue) { action in
                Button { onSend(action) } label: {
                    Label { Text(action.title); Text(action.subtitle) } icon: { EmptyView() }
                }
            }
        }
    }

    private func circle(icon: String, fill: Color, tint: Color) -> some View {
        Image(systemName: icon)
            .glyphFont(16, weight: .semibold)
            .foregroundStyle(tint)
            .frame(width: 36, height: 36)
            .background(fill, in: Circle())
            .frame(width: 44, height: 44) // zone de toucher 44 pt, disque concentrique au composer (inset 4)
            .contentShape(Circle())
            .animation(MobileMotion.snappy, value: canSend)
    }
}

struct MobileOpacityPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// ControlPill "Scroll to end", version calme : disque 32 en verre, touche 44, au bord droit.
struct MobileScrollToEndButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .glyphFont(13, weight: .semibold)
                .foregroundStyle(MStyle.fg.opacity(0.8))
                .frame(width: 32, height: 32)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(MStyle.border.opacity(0.6), lineWidth: 0.5))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(MobileOpacityPress())
        .accessibilityLabel("Scroll to end")
    }
}
