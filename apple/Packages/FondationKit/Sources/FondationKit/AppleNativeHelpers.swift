import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Security
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Native Apple Read Aloud (`AVSpeechSynthesizer`) controller.
/// État de la barre ReadAloudBar : texte lu, pause, vitesse, "Jump to current".
@Observable
@MainActor
public final class VoiceController {
    /// Dernier contrôleur créé (lu par les boutons "Read aloud" / "Stop reading" de la timeline).
    public static weak var active: VoiceController?
    /// Affichage d'une erreur de lecture hébergée (toast de l'app).
    public static var onError: ((String) -> Void)?
    private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var finishObserver: SpeechFinishObserver?
    /// Lecture retardée par le réglage de test FONDATION_READALOUD_DELAY (captures de « Cancel speech generation »).
    @ObservationIgnored private var pendingSpeech: UUID?
    public var isSpeaking = false
    /// Texte en cours de lecture (nil : barre masquée).
    public var currentText: String?
    public var isPaused = false
    /// "Read-aloud speed" : 0.5 à 2.
    public var speed: Double = 1
    /// Incrémenté par "Jump to current" : la timeline défile jusqu'au message lu.
    public var jumpRequest = 0
    /// "Preparing to read" : entre speak() et le premier mot prononcé.
    public var preparing = false
    /// Vrai quand le message lu est hors de l'écran ("Jump to current" remplace l'état).
    public var awayFromCurrent = false
    /// Échec de la lecture hébergée (clé absente, refus du fournisseur), pour un toast.
    public var lastError: String?
    /// Lecture hébergée (HostedSpeech) : audio MP3 joué ici.
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var playerObserver: HostedPlayerObserver?
    @ObservationIgnored private var hostedTask: Task<Void, Never>?
    @ObservationIgnored private let arbiter: AudioSessionArbiter
    @ObservationIgnored private var dictation: (any NSObjectProtocol)?

    public init(arbiter: AudioSessionArbiter = .shared) {
        self.arbiter = arbiter
        let obs = SpeechFinishObserver()
        synthesizer.delegate = obs
        finishObserver = obs
        obs.onFinish = { [weak self] in
            Task { @MainActor in self?.finished() }
        }
        obs.onStart = { [weak self] in
            Task { @MainActor in self?.preparing = false }
        }
        if let v = UserDefaults.standard.object(forKey: "pref.readAloud.speed") as? Double { speed = v }
        VoiceController.active = self
        // Dictation wins (#19): the voice would end up in the recording.
        dictation = NotificationCenter.default.addObserver(forName: AudioSessionArbiter.dictationBegan, object: arbiter, queue: .main) { @Sendable [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        }
    }

    /// True when a dictation holds the microphone: the reason was shown.
    private func refused() -> Bool {
        guard let reason = arbiter.refusal(for: .readAloud) else { return false }
        lastError = reason
        VoiceController.onError?(reason)
        return true
    }

    /// Un clic sur "Read aloud" lit le message, un second ("Stop reading") arrête.
    public func speak(_ text: String) {
        if currentText == text, synthesizer.isSpeaking || isPaused {
            stop()
            return
        }
        // Dictation wins (#19): reading aloud during a take would end up in the recording, or stop it.
        if refused() { return }
        MediaPlayback.pauseAll()
        synthesizer.stopSpeaking(at: .immediate)
        Self.setCategory()
        if HostedSpeech.isSelected { speakHosted(text); return }
        // Settings > Voice > Read aloud : Skip code blocks, voix choisie.
        let d = UserDefaults.standard
        let skip = d.object(forKey: "pref.readAloud.skipCode") as? Bool ?? true
        let utterance = AVSpeechUtterance(string: skip ? Self.withoutCodeBlocks(text) : text)
        if let v = d.string(forKey: "pref.readAloud.voice"), !v.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: v) {
            utterance.voice = voice
        }
        utterance.rate = Float(Double(AVSpeechUtteranceDefaultSpeechRate) * speed)
            .clamped(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceMaximumSpeechRate)
        currentText = text
        isPaused = false
        isSpeaking = true
        preparing = true
        // Réglage de test : -FONDATION_READALOUD_DELAY <secondes> retarde le premier mot (génération lente).
        let delay = d.double(forKey: "FONDATION_READALOUD_DELAY")
        if delay > 0 {
            let token = UUID()
            pendingSpeech = token
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.pendingSpeech == token, self.isSpeaking else { return }
                self.pendingSpeech = nil
                self.synthesizer.speak(utterance)
            }
        } else {
            synthesizer.speak(utterance)
        }
    }

    /// The setting "Background playback", before each reading: a sound, a video or a dictation leaves its
    /// own category behind, and the voice would go on behind the lock screen (#29). Off, it is the category
    /// of an app that never chose one.
    public static func setCategory() {
        #if os(iOS)
        let background = UserDefaults.standard.bool(forKey: "pref.readAloud.background")
        // During a dictation the session stays the dictation's (#19).
        _ = AudioSessionArbiter.shared.unlessDictating {
            try? AVAudioSession.sharedInstance().setCategory(background ? .playback : .soloAmbient, mode: background ? .spokenAudio : .default)
        }
        #endif
    }

    /// Fournisseur hébergé (Settings > Voice > Read aloud > OpenAI) : synthèse puis lecture du MP3.
    private func speakHosted(_ text: String) {
        stopHosted()
        let skip = UserDefaults.standard.object(forKey: "pref.readAloud.skipCode") as? Bool ?? true
        let input = skip ? Self.withoutCodeBlocks(text) : text
        currentText = text
        isPaused = false
        isSpeaking = true
        preparing = true
        lastError = nil
        let rate = speed
        hostedTask = Task { [weak self] in
            do {
                let audio = try await HostedSpeech.synthesize(input, speed: rate)
                guard let self, !Task.isCancelled, self.currentText == text else { return }
                let p = try AVAudioPlayer(data: audio)
                let obs = HostedPlayerObserver { [weak self] in Task { @MainActor in self?.finishedHosted() } }
                p.delegate = obs
                self.playerObserver = obs
                self.player = p
                self.preparing = false
                p.enableRate = true
                if !self.isPaused { p.play() } // paused while the voice was on its way
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.lastError = error.localizedDescription
                VoiceController.onError?(error.localizedDescription)
                self.stop()
            }
        }
    }

    private func stopHosted() {
        hostedTask?.cancel()
        hostedTask = nil
        player?.stop()
        player = nil
        playerObserver = nil
    }

    private func finishedHosted() {
        player = nil
        isSpeaking = false
        isPaused = false
        currentText = nil
    }

    public func pause() {
        if let p = player {
            guard p.isPlaying else { return }
            p.pause()
            isPaused = true
            return
        }
        if hostedTask != nil, preparing, !synthesizer.isSpeaking { isPaused = true; return }
        guard synthesizer.isSpeaking, !isPaused else { return }
        synthesizer.pauseSpeaking(at: .word)
        isPaused = true
    }

    public func resume() {
        guard isPaused, !refused() else { return }
        MediaPlayback.pauseAll()
        Self.setCategory()
        if let p = player { p.play(); isPaused = false; return }
        synthesizer.continueSpeaking()
        isPaused = false
    }

    /// Nouvelle vitesse : reprend la lecture du même texte au nouveau débit.
    public func setSpeed(_ value: Double) {
        speed = value
        // MP3 hébergé déjà synthétisé : la vitesse change à la lecture, sans nouvelle requête.
        if let p = player { p.rate = Float(value); return }
        if let t = currentText {
            synthesizer.stopSpeaking(at: .immediate)
            currentText = nil
            speak(t)
        }
    }

    public func jumpToCurrent() { jumpRequest += 1 }

    /// Retire les blocs ```... ```.
    public static func withoutCodeBlocks(_ text: String) -> String {
        var out: [Substring] = []
        var inFence = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inFence.toggle(); continue }
            if !inFence { out.append(line) }
        }
        return out.joined(separator: "\n")
    }

    public func stop() {
        stopHosted()
        synthesizer.stopSpeaking(at: .immediate)
        pendingSpeech = nil
        preparing = false
        isSpeaking = false
        isPaused = false
        currentText = nil
    }

    private func finished() {
        guard !synthesizer.isSpeaking else { return }
        isSpeaking = false
        isPaused = false
        currentText = nil
    }
}

/// Fin de lecture d'un MP3 hébergé.
private final class HostedPlayerObserver: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let onFinish: () -> Void
    init(_ onFinish: @escaping () -> Void) { self.onFinish = onFinish }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { onFinish() }
}

private final class SpeechFinishObserver: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onFinish: (() -> Void)?
    var onStart: (() -> Void)?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { onFinish?() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) { onStart?() }
}

private extension Float {
    func clamped(_ lo: Float, _ hi: Float) -> Float { Swift.min(Swift.max(self, lo), hi) }
}

/// Native Apple Keychain wrapper for host pairing tokens and user secrets.
public enum KeychainVault {
    private static let service = "com.ultra.fondation.vault"

    public static func save(key: String, value: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        SecItemAdd(add as CFDictionary, nil)
    }

    public static func load(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

/// Native CoreImage QR code renderer for instant Mac <-> iPhone pairing.
public struct QRCodeView: View {
    public let payload: String

    public init(payload: String) {
        self.payload = payload
    }

    public var body: some View {
        if let cgImage = generateQR(from: payload) {
            Image(cgImage, scale: 1.0, label: Text("QR code"))
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(10)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            Image(systemName: "qrcode")
                .glyphFont(48)
                .foregroundStyle(.secondary)
        }
    }

    private func generateQR(from string: String) -> CGImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return context.createCGImage(scaled, from: scaled.extent)
    }
}
