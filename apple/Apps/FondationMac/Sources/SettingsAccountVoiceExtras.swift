import SwiftUI
import AVFoundation
import Speech

// ── Email du compte provider, masqué par défaut (T3 « Toggle account email visibility ») ──

/// Lit l'email du compte connecté dans la config locale du CLI, hors du thread principal.
/// Claude : ~/.claude.json `oauthAccount.emailAddress`. Codex : `email` du JWT `tokens.id_token` de auth.json.
enum ProviderAccountEmail {
    nonisolated static func read(driverKind: String, codexHome: String?) async -> String? {
        await Task.detached(priority: .utility) { () -> String? in
            let home = NSHomeDirectory()
            switch driverKind {
            case "claude":
                guard let d = FileManager.default.contents(atPath: home + "/.claude.json"),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let acc = o["oauthAccount"] as? [String: Any] else { return nil }
                return acc["emailAddress"] as? String
            case "codex":
                let dir = codexHome.map { ($0 as NSString).expandingTildeInPath } ?? home + "/.codex"
                guard let d = FileManager.default.contents(atPath: dir + "/auth.json"),
                      let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let tokens = o["tokens"] as? [String: Any],
                      let jwt = tokens["id_token"] as? String else { return nil }
                let parts = jwt.split(separator: ".")
                guard parts.count > 1 else { return nil }
                var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while b64.count % 4 != 0 { b64 += "=" }
                guard let pd = Data(base64Encoded: b64),
                      let claims = try? JSONSerialization.jsonObject(with: pd) as? [String: Any] else { return nil }
                return claims["email"] as? String
            default:
                return nil
            }
        }.value
    }

    /// Masque la partie locale : « j•••••@example.com ».
    static func masked(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return String(repeating: "•", count: 8) }
        let local = email[..<at]
        return String(local.prefix(1)) + String(repeating: "•", count: max(3, local.count - 1)) + email[at...]
    }
}

/// Email masqué avec un bouton œil, comme le composant de révélation de T3.
struct AccountEmailToggle: View {
    let driverKind: String
    var codexHome: String? = nil
    @State private var email: String?
    @State private var revealed = false

    var body: some View {
        // HStack plutôt que Group : un `.task` posé sur une vue vide ne se lance jamais.
        HStack(spacing: 0) {
            Color.clear.frame(width: 0, height: 1)
            if let email {
                HStack(spacing: 4) {
                    Text(verbatim: revealed ? email : ProviderAccountEmail.masked(email))
                        .font(SFont.ui(12.5)).foregroundStyle(.secondary).lineLimit(1)
                    Button { revealed.toggle() } label: {
                        Image(systemName: revealed ? "eye.slash" : "eye").font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Toggle account email visibility")
                    .help(revealed ? "Click to hide email" : "Click to reveal email")
                }
            }
        }
        .task(id: driverKind) { email = await ProviderAccountEmail.read(driverKind: driverKind, codexHome: codexHome) }
    }
}

// ── « Test model » de la transcription (T3 Settings > Voice) ──

/// Enregistre cinq secondes au micro puis les transcrit avec Apple Speech, sur l'appareil.
@MainActor
final class TranscriptionTester: ObservableObject {
    @Published var phase = "idle" // idle | recording | transcribing | done | failed
    @Published var result = ""
    private var recorder: AVAudioRecorder?
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("fondation-transcription-test.m4a")

    func start(locale: String) {
        guard MicTester.hasUsageDescription else { fail("Microphone access is not declared in this build."); return }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                guard granted else { self.fail("Microphone access was denied."); return }
                SFSpeechRecognizer.requestAuthorization { status in
                    Task { @MainActor in
                        guard status == .authorized else { self.fail("Speech recognition was not allowed."); return }
                        self.record(locale: locale)
                    }
                }
            }
        }
    }

    private func record(locale: String) {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1]
        recorder = try? AVAudioRecorder(url: url, settings: settings)
        guard recorder?.record(forDuration: 5) == true else { fail("Could not start recording."); return }
        phase = "recording"
        Task {
            try? await Task.sleep(for: .seconds(5.2))
            self.recorder?.stop()
            self.transcribe(locale: locale)
        }
    }

    private func transcribe(locale: String) {
        phase = "transcribing"
        let rec = locale == "auto" ? SFSpeechRecognizer() : SFSpeechRecognizer(locale: Locale(identifier: locale))
        guard let rec, rec.isAvailable else { fail("Speech recognition is not available for this language."); return }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.requiresOnDeviceRecognition = rec.supportsOnDeviceRecognition
        rec.recognitionTask(with: req) { res, err in
            Task { @MainActor in
                if let res, res.isFinal {
                    self.result = res.bestTranscription.formattedString
                    self.phase = "done"
                } else if err != nil, self.phase == "transcribing" {
                    self.fail("Nothing was transcribed. Try again closer to the microphone.")
                }
            }
        }
    }

    private func fail(_ m: String) { result = m; phase = "failed" }
}

/// Bouton « Test model » et zone de résultat, placés sous « Transcribe with ».
struct TranscriptionTestRow: View {
    @AppStorage(VoicePrefs.language) private var language = "auto"
    @StateObject private var tester = TranscriptionTester()

    var body: some View {
        SRow("Test model", detail) {
            SButton(tester.phase == "recording" ? "Listening…" : tester.phase == "transcribing" ? "Transcribing…" : "Test model",
                    systemImage: "waveform") { tester.start(locale: language) }
                .disabled(tester.phase == "recording" || tester.phase == "transcribing")
        }
    }

    private var detail: String {
        switch tester.phase {
        case "recording": return "Speak for five seconds."
        case "done", "failed": return tester.result.isEmpty ? "No speech detected." : tester.result
        default: return "Say a sentence and see how this model transcribes it. The audio stays on this device."
        }
    }
}
