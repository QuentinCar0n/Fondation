import FondationKit
import SwiftUI

/// Dictée en cours sur iPhone (référence app Claude) : annuler, forme d'onde des derniers niveaux, arrêter (le texte
/// reste dans le champ), envoyer (arrête puis envoie dès que le texte est écrit). A pause (a call, Siri, the Pause
/// button of the Live Activity) shows in the same place, at the same height, with "Resume" (#10).
struct MobileDictationRow: View {
    let dictation: MobileDictation
    let sendLabel: String
    let onSend: () -> Void
    @Environment(\.colorScheme) private var scheme

    /// While the engine gets ready the microphone is open already: the bars show its level from the start.
    private var state: DictationVoiceState { dictation.session.isPaused ? .paused : .listening }

    var body: some View {
        HStack(spacing: 6) {
            Button { dictation.cancel() } label: {
                Image(systemName: "xmark").glyphFont(16, weight: .semibold).foregroundStyle(MStyle.fg)
                    .frame(width: 36, height: 36)
                    .background(MStyle.fg.opacity(0.1), in: Circle())
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel dictation")
            level
            if state == .paused { resume.transition(.opacity) }
            Button { MSGlobalVoice.shared.stop() } label: {
                Image(systemName: "stop.fill").glyphFont(13, weight: .semibold).foregroundStyle(MStyle.fg)
                    .frame(width: 36, height: 36)
                    .background(MStyle.fg.opacity(0.1), in: Circle())
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop voice input")
            Button(action: onSend) {
                Image(systemName: "arrow.up").glyphFont(16, weight: .semibold).foregroundStyle(MStyle.onPrimary)
                    .frame(width: 36, height: 36)
                    .background(MStyle.primary, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sendLabel)
        }
        .animation(MobileMotion.fade, value: state)
    }

    /// Onde large au vrai niveau du micro, halo à l'accent du thème (DictationVoiceVisuals). Paused: flat bars.
    private var level: some View {
        HStack(spacing: 8) {
            DictationVoiceGlyph(state: state, levels: { dictation.levels }, tint: FStyle.accent(scheme),
                                bars: state == .paused ? 5 : 29, barWidth: 3, spacing: 3, maxHeight: 24)
            if state == .paused {
                Text("Paused").textFont(14).foregroundStyle(MStyle.muted).lineLimit(1).minimumScaleFactor(0.7)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
        .background { DictationPillBackground(state: state, levels: { dictation.levels }, tint: FStyle.accent(scheme)) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state == .paused ? state.accessibilityValue : dictation.voiceState.accessibilityValue)
    }

    private var resume: some View {
        Button { dictation.resume() } label: {
            Text("Resume")
                .textFont(14, weight: .medium).foregroundStyle(MStyle.fg).lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44, maxHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Resume dictation")
    }
}
