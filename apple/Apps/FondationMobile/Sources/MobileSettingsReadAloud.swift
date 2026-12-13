import SwiftUI
import AVFoundation
import FondationKit

// Lecture à voix haute iOS, sur le modèle de T3 iOS (read-aloud/ReadAloudBar.tsx, ReadAloudButton.tsx,
// ReadAloudMarkdownText.tsx). Moteur natif : VoiceController (AVSpeechSynthesizer, FondationKit).
// Les réglages (vitesse, lecture en arrière-plan, sauter le code, voix) viennent de la page
// Voice > Advanced et sont repris par VoiceController via UserDefaults.

/// Vitesses T3 (READ_ALOUD_SPEEDS).
enum MSReadAloud {
    static let speeds: [Double] = [0.75, 1, 1.25, 1.5, 1.75, 2]
    static func label(_ s: Double) -> String { "\(s.formatted(.number.precision(.fractionLength(0...2))))×" }
}

/// Barre T3 au-dessus du composer : lecture/pause, état, « Jump to current », onde, vitesse, arrêt.
struct MobileReadAloudBar: View {
    @Bindable var voice: VoiceController
    @AppStorage("pref.readAloud.speed") private var storedSpeed = 1.0
    @State private var phase = 0.0

    var body: some View {
        let preparing = voice.isSpeaking && !voice.isPaused && voice.preparing
        HStack(spacing: 0) {
            if preparing {
                ProgressView().controlSize(.small).frame(width: 44, height: 44)
                    .accessibilityLabel("Preparing speech")
                    .accessibilityAddTraits(.updatesFrequently)
            } else {
                barButton(voice.isPaused ? "Resume reading" : "Pause reading", voice.isPaused ? "play.fill" : "pause.fill") {
                    voice.isPaused ? voice.resume() : voice.pause()
                }
            }
            Group {
                if voice.awayFromCurrent {
                    Button { voice.jumpToCurrent() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down").font(.system(size: 12, weight: .semibold))
                            Text("Jump to current").font(.system(size: 14, weight: .medium)).lineLimit(1)
                        }
                        .frame(height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Jump to current")
                } else {
                    Text(preparing ? "Preparing to read" : voice.isPaused ? "Paused" : "Reading aloud")
                        .font(.system(size: 14, weight: .medium)).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            waveform(active: !voice.isPaused && !preparing)
            Menu {
                Section("Playback speed") {
                    ForEach(MSReadAloud.speeds, id: \.self) { s in
                        Button { storedSpeed = s; voice.setSpeed(s) } label: {
                            if s == voice.speed { Label(MSReadAloud.label(s), systemImage: "checkmark") } else { Text(MSReadAloud.label(s)) }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(MSReadAloud.label(voice.speed)).font(.system(size: 14, weight: .medium)).monospacedDigit().foregroundStyle(T3M.muted)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(T3M.muted)
                }
                .frame(width: 68, height: 44, alignment: .trailing)
            }
            .accessibilityLabel("Playback speed: \(MSReadAloud.label(voice.speed))")
            barButton("Stop reading", "stop.fill") { voice.stop() }
        }
        .foregroundStyle(T3M.fg)
        .padding(.horizontal, 4)
        .frame(height: 44)
        .mobileGlassCapsule()
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Read aloud")
        .onAppear { if voice.speed != storedSpeed { voice.speed = storedSpeed } }
        // T3 : sans « Background playback », la lecture s'arrête quand on quitte le fil.
        .onDisappear { if !UserDefaults.standard.bool(forKey: "pref.readAloud.background") { voice.stop() } }
    }

    private func barButton(_ label: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Onde T3 : barres qui bougent pendant la lecture, plates en pause.
    private func waveform(active: Bool) -> some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: !active)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { i in
                    Capsule().fill(T3M.muted)
                        .frame(width: 3, height: active ? 6 + 10 * abs(sin(t * 3 + Double(i) * 0.9)) : 4)
                }
            }
            .frame(width: 28, height: 20)
        }
        .accessibilityHidden(true)
    }
}

