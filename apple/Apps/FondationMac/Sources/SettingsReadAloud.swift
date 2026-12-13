import SwiftUI
import AVFoundation
import FondationKit

/// Lignes Read aloud de T3 quand le fournisseur est « System voices » :
/// Read-aloud voice (recherche), Speed, Skip code blocks, Preview (Play preview / Stop preview).
struct ReadAloudSystemRows: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage("pref.readAloud.voice") private var voiceId = ""
    @AppStorage("pref.readAloud.speed") private var speed = 1.0
    @AppStorage("pref.readAloud.skipCode") private var skipCode = true
    @State private var search = ""
    @StateObject private var preview = ReadAloudPreview()

    private var voices: [AVSpeechSynthesisVoice] {
        let q = search.lowercased()
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.language.lowercased().contains(q) }
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
    }

    var body: some View {
        SStackRow("Voice", "An empty value uses the provider\u{2019}s default voice.") {
            VStack(alignment: .leading, spacing: 8) {
                STextField(placeholder: "Search voices", text: $search, width: nil)
                    .accessibilityLabel("Search voices")
                let list = voices
                if list.isEmpty {
                    Text("No voice matches.").font(SFont.ui(12)).foregroundStyle(SettingsColors.muted(scheme))
                } else {
                    SPicker(value: $voiceId, options: [("", "Default voice")] + list.prefix(200).map { ($0.identifier, "\($0.name) (\($0.language))") },
                            width: 320, label: "Read-aloud voice")
                }
            }
        }
        SRow("Speed", "Playback speed.") {
            HStack(spacing: 10) {
                Text(String(format: "%.2g×", speed)).font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(SettingsColors.strong(scheme)).frame(width: 44)
                SSlider(value: $speed, range: 0.5...2, step: 0.25, label: "Read-aloud speed").frame(width: 148)
            }
        }
        SRow("Skip code blocks", "Read the prose and inline identifiers without narrating fenced code blocks.") {
            SSwitch(isOn: $skipCode, label: "Skip code blocks when reading")
        }
        SRow("Preview", "Play a short sample using the selected speech provider.") {
            SButton(preview.playing ? "Stop preview" : "Play preview") {
                if preview.playing { preview.stop() } else { preview.play(voiceId: voiceId, speed: speed) }
            }
        }
        .onChange(of: speed) { _, v in VoiceController.active?.speed = v }
    }
}

@MainActor
final class ReadAloudPreview: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var playing = false
    private let synth = AVSpeechSynthesizer()

    override init() {
        super.init()
        synth.delegate = self
    }

    func play(voiceId: String, speed: Double) {
        let u = AVSpeechUtterance(string: "This is Fondation. Your agent\u{2019}s response is ready to read aloud.")
        if !voiceId.isEmpty { u.voice = AVSpeechSynthesisVoice(identifier: voiceId) }
        u.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, Float(Double(AVSpeechUtteranceDefaultSpeechRate) * speed)))
        playing = true
        synth.speak(u)
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
        playing = false
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.playing = false }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.playing = false }
    }
}
