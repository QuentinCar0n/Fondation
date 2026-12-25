import AppKit
import AVFoundation
import FondationKit
import Observation
import Speech
import SwiftUI

/// Bouton micro du composer branché sur `DictationController`.
/// Clic : bascule (un second clic valide). Maintenu : parler tant que le bouton reste enfoncé.
/// ⌘⇧D bascule, Esc annule. Pendant l'écoute : onde du micro et croix « Cancel dictation ».
/// Clic droit : langue (Auto / Français / English). En cas d'erreur, pill :
/// Dismiss, libellé court, puis "Record again" / "Retry" (Retry transcription) / "Settings" (Open voice settings).
struct DictationMicButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let controller: DictationController
    /// Its last take is of the chat on screen: an error shows there only (#18).
    var isHere = true
    /// Appelé juste avant le début d'une dictée (clic ou ⌘⇧D) : mémorise le texte déjà tapé.
    var onWillStart: (() -> Void)? = nil
    let onText: (String) -> Void
    @AppStorage(Pref.dictationMode) private var mode = "auto"
    @AppStorage(VoicePrefs.language) private var language = "auto"
    @State private var hover = false
    @State private var pressStart: Date?
    @State private var startedByPress = false
    /// Fin du dernier appui souris : le clic du bouton qui suit est déjà traité par le geste.
    @State private var lastPressEnd = Date.distantPast

    var body: some View {
        if isHere, controller.errorCode != nil, !controller.takeIsSaved {
            errorPill
        } else {
            let state = controller.voiceState
            let active = state != .idle
            // A saved take transcribed again has no cross: there is no take in progress to throw away.
            let live = controller.isRecording || controller.isBusy
            // Repos : micro sobre. Dictée : pastille en verre, ✕ à gauche, onde au vrai niveau du micro.
            DictationPillRow(live: live, crossTransition: grow(0.5, .trailing)) {
                Button { controller.cancel() } label: {
                    FIcon(name: .x, size: 11, color: FStyle.fgMuted(scheme))
                        .frame(width: 22, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Cancel dictation (Esc)")
                .accessibilityLabel("Cancel dictation")
            } microphone: {
                micButton
            }
            .padding(.leading, live ? 3 : 0)
            .background {
                if active {
                    DictationPillBackground(state: state, levels: { controller.levels }, tint: FStyle.accent(scheme))
                        .transition(grow(0.85, .trailing))
                }
            }
            .animation(.dictationMorph(reduceMotion: reduceMotion), value: state)
            .modifier(DiscardDictationQuestion(asks: Bindable(controller).asksDiscard,
                                               keep: controller.isRecording ? "Keep recording" : "Keep dictation") { controller.discard() })
        }
    }

    /// Reduce Motion: a part of the pill fades in, nothing grows (#10).
    private func grow(_ scale: CGFloat, _ anchor: UnitPoint = .center) -> AnyTransition {
        reduceMotion ? .opacity : .scale(scale: scale, anchor: anchor).combined(with: .opacity)
    }

    /// Glyphe du bouton : `mic` au repos, onde, respiration ou points pendant la dictée.
    @ViewBuilder private var micFace: some View {
        let state = controller.voiceState
        if state == .idle {
            DictationMicFace(hover: hover).transition(grow(0.6))
        } else {
            // Isolé : seule cette vue suit les niveaux, à la cadence de l'écran.
            DictationVoiceGlyph(state: state, levels: { controller.levels }, tint: FStyle.accent(scheme),
                                bars: 7, barWidth: 2.5, spacing: 2.5, maxHeight: 16)
                .transition(grow(0.6))
        }
    }

    private var micButton: some View {
        Button {
            // Clic souris : déjà traité à l'appui. Raccourci ⌘⇧D ou accessibilité : bascule.
            if Date().timeIntervalSince(lastPressEnd) < 0.35 || DictationHeldKey.repeats(NSApp.currentEvent) { return }
            if !controller.isRecording && !controller.isBusy { onWillStart?() }
            controller.toggle(onText: onText)
        } label: {
            ZStack { micFace }
            .frame(width: controller.voiceState == .idle ? 28 : 44, height: 28)
            .background(controller.voiceState == .idle && hover ? FStyle.fg(scheme).opacity(0.06) : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: hover)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(pressGesture)
        .contextMenu {
            Picker("Dictation language", selection: $language) {
                ForEach(DictationLanguage.allCases, id: \.rawValue) { Text($0.label).tag(MacDictation.localeId($0)) }
            }
            .pickerStyle(.inline)
        }
        .onChange(of: language) { _, v in controller.setLanguage(MacDictation.language(v)) }
        .modifier(MicButtonAccessibility(recording: controller.canStop, value: controller.voiceState.accessibilityValue))
    }

    /// Appui souris sur le micro : démarre à l'appui, s'arrête au relâchement selon le mode.
    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                guard pressStart == nil else { return }
                pressStart = Date()
                if !controller.isRecording && !controller.isBusy {
                    startedByPress = true
                    onWillStart?()
                    controller.start(onText: onText)
                }
            }
            .onEnded { _ in
                let held = pressStart.map { Date().timeIntervalSince($0) } ?? 0
                pressStart = nil
                lastPressEnd = Date()
                if startedByPress {
                    startedByPress = false
                    // Auto : maintenu = parler puis valider au relâchement ; clic court = bascule.
                    if mode == "hold" || (mode == "auto" && held >= 0.4) { controller.stop() }
                } else if controller.canStop {
                    controller.stop()
                }
            }
    }

    private var errorPill: some View {
        let code = controller.errorCode
        let settings = code == "microphone-blocked" || code == "unavailable"
        let action: (label: String, text: String) = settings ? ("Open voice settings", "Settings")
            : code == "transcription-failed" ? ("Retry transcription", "Retry") : ("Record again", "Record again")
        return HStack(spacing: 6) {
            Button { controller.dismissError() } label: {
                FIcon(name: .x, size: 12, color: FStyle.removed)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss voice input error")
            .help("Dismiss (Esc)")
            HStack(spacing: 6) {
                Image(systemName: "mic.slash").glyphFont(11)
                Text(DictationController.shortLabel(code)).lineLimit(1)
            }
            .textFont(13, weight: .medium)
            .foregroundStyle(FStyle.removed)
            .help(controller.errorMessage ?? "Voice input failed")
            .accessibilityElement(children: .combine)
            .accessibilityLabel(controller.errorMessage ?? "Voice input failed")
            Button {
                if DictationHeldKey.repeats(NSApp.currentEvent) { return }
                if settings {
                    controller.dismissError()
                    NotificationCenter.default.post(name: .fondationCommand, object: "settings")
                } else {
                    // "Record again" : nouvelle prise, le texte déjà tapé est repris comme au clic sur le micro.
                    if !controller.canRetryTranscription { onWillStart?() }
                    controller.retry()
                }
            } label: {
                Text(action.text)
                    .textFont(12, weight: .medium)
                    .foregroundStyle(FStyle.fg(scheme))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .overlay(Capsule().strokeBorder(FStyle.newComposerBorder(scheme), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .dictationShortcut()
            .accessibilityLabel(action.label)
        }
        .padding(2)
        .frame(height: 28)
        .background(Capsule().fill(FStyle.removed.opacity(0.06)))
        .overlay(Capsule().strokeBorder(FStyle.removed.opacity(0.24), lineWidth: 1))
        .onExitCommand { controller.dismissError() }
    }
}

/// The microphone at rest.
private struct DictationMicFace: View {
    @Environment(\.colorScheme) private var scheme
    let hover: Bool

    var body: some View {
        Image(systemName: "mic")
            .glyphFont(14, weight: .medium)
            .foregroundStyle(hover ? FStyle.fg(scheme) : FStyle.fgMuted(scheme))
    }
}

/// The microphone of the short bar (`CollapsedComposerBar`): it opens the full composer, where the take starts. On a click
/// and not on the press: the bar is gone when the mouse goes up.
struct ShortBarMicButton: View {
    @Environment(\.colorScheme) private var scheme
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            DictationMicFace(hover: hover)
                .frame(width: 28, height: 28)
                .background(hover ? FStyle.fg(scheme).opacity(0.06) : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .dictationShortcut()
        .help("Dictate (\u{2318}\u{21E7}D)")
        .accessibilityLabel("Start voice input")
    }
}

/// The question before a dictation is thrown away (#18): the one in progress when it is long, and every saved one.
struct DiscardDictationQuestion: ViewModifier {
    @Binding var asks: Bool
    let keep: String
    let discard: () -> Void

    func body(content: Content) -> some View {
        content.alert("Discard this dictation?", isPresented: $asks) {
            Button(keep, role: .cancel) {}
            Button("Discard", role: .destructive, action: discard)
        } message: {
            Text("The recording can\u{2019}t be recovered.")
        }
    }
}

/// Onde du micro : barres arrondies qui suivent les derniers niveaux.
struct DictationWaveform: View {
    let levels: [Float]
    var color: Color
    var bars = 5

    var body: some View {
        let recent = Array(levels.suffix(bars))
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<bars, id: \.self) { i in
                let v = i < recent.count ? CGFloat(recent[i]) : 0
                Capsule().fill(color).frame(width: 2.5, height: max(2.5, 14 * min(1, v)))
            }
        }
        .animation(.linear(duration: 0.08), value: levels)
        .accessibilityHidden(true)
    }
}

/// Aide et accessibilité du bouton micro (séparées : la chaîne entière faisait planter le
/// vérificateur de types en Release).
private struct MicButtonAccessibility: ViewModifier {
    let recording: Bool
    let value: String

    func body(content: Content) -> some View {
        content
            .help(recording ? "Finish dictation (\u{2318}\u{21E7}D) \u{00B7} Esc cancels" : "Dictate (\u{2318}\u{21E7}D) \u{00B7} click to toggle, hold to talk \u{00B7} right-click for language")
            .accessibilityLabel(recording ? "Stop voice input" : "Start voice input")
            .accessibilityValue(value)
            .accessibilityHint(recording ? "Press Escape to cancel" : "Hold to talk, or click to toggle")
    }
}
