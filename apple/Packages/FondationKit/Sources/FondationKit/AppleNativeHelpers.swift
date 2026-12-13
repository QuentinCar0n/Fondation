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
/// État de la barre T3 ReadAloudBar : texte lu, pause, vitesse, "Jump to current".
@Observable
@MainActor
public final class VoiceController {
    /// Dernier contrôleur créé (lu par les boutons "Read aloud" / "Stop reading" de la timeline).
    public static weak var active: VoiceController?
    private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var finishObserver: SpeechFinishObserver?
    /// Lecture retardée par le réglage de test FONDATION_READALOUD_DELAY (captures de « Cancel speech generation »).
    @ObservationIgnored private var pendingSpeech: UUID?
    public var isSpeaking = false
    /// Texte en cours de lecture (nil : barre masquée).
    public var currentText: String?
    public var isPaused = false
    /// T3 "Read-aloud speed" : 0.5 à 2.
    public var speed: Double = 1
    /// Incrémenté par "Jump to current" : la timeline défile jusqu'au message lu.
    public var jumpRequest = 0
    /// T3 "Preparing to read" : entre speak() et le premier mot prononcé.
    public var preparing = false
    /// T3 : vrai quand le message lu est hors de l'écran ("Jump to current" remplace l'état).
    public var awayFromCurrent = false

    public init() {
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
    }

    /// T3 : un clic sur "Read aloud" lit le message, un second ("Stop reading") arrête.
    public func speak(_ text: String) {
        if currentText == text, synthesizer.isSpeaking || isPaused {
            stop()
            return
        }
        synthesizer.stopSpeaking(at: .immediate)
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

    public func pause() {
        guard synthesizer.isSpeaking, !isPaused else { return }
        synthesizer.pauseSpeaking(at: .word)
        isPaused = true
    }

    public func resume() {
        guard isPaused else { return }
        synthesizer.continueSpeaking()
        isPaused = false
    }

    /// Nouvelle vitesse : reprend la lecture du même texte au nouveau débit.
    public func setSpeed(_ value: Double) {
        speed = value
        if let t = currentText {
            synthesizer.stopSpeaking(at: .immediate)
            currentText = nil
            speak(t)
        }
    }

    public func jumpToCurrent() { jumpRequest += 1 }

    /// Retire les blocs ``` ... ``` (T3 « Skip code blocks when reading »).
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
            Image(decorative: cgImage, scale: 1.0)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(10)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            Image(systemName: "qrcode")
                .font(.system(size: 48))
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
