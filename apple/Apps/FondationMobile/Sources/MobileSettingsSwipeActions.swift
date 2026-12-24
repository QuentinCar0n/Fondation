import AVFoundation
import FondationKit
import SwiftUI
import UIKit

// Vague 4E iOS : réglages et comportements qui manquaient.
// - Labs : avertissement « Labs features are not stable » avant la première ouverture (SettingsLabsRouteScreen,
//   préférence labsWarningAccepted).
// - Thread rows : « Swipe actions » (Full swipe, Second button, Reset swipe actions), lus par la liste des fils
//.
// - Chat : « Opening threads » > « Open threads at your last message », lu par
//   le fil à son ouverture.
// - Voice : « Raw audio » : le micro du composer joint un enregistrement au lieu de le
//   transcrire quand le modèle accepte l'audio.

// MARK: - Labs

/// SettingsLabsRouteScreen, premier passage : trois points d'avertissement, puis « I understand ».
struct W4LabsWarning: View {
    let onAccept: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 36) {
                    VStack(spacing: 20) {
                        Image(systemName: "flask").glyphFont(44).foregroundStyle(MStyle.warning)
                            .accessibilityHidden(true)
                        Text("Labs features are not stable")
                            .textFont(24, weight: .bold).foregroundStyle(MStyle.fg)
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                    }
                    VStack(alignment: .leading, spacing: 24) {
                        point("hammer", "Still being built", "Features here can change or go away in any update.")
                        point("exclamationmark.triangle", "Things can break", "Some act on your chats and machines, so expect rough edges.")
                        point("slider.horizontal.3", "You stay in control", "Turn on only what you want to try. You can turn any of them off here later.")
                    }
                }
                .padding(.horizontal, 32).padding(.top, 32).padding(.bottom, 24)
            }
            Button(action: onAccept) {
                Text("I understand").textFont(17, weight: .semibold).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(MStyle.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 24)
        }
        .background(MStyle.screen.ignoresSafeArea())
    }

    private func point(_ icon: String, _ title: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: icon).glyphFont(22).foregroundStyle(MStyle.fg).frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                Text(body).textFont(15).foregroundStyle(MStyle.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Swipe actions

/// Actions possibles des deux boutons de balayage d'un fil actif.
enum W4ThreadSwipe: String, CaseIterable, Identifiable {
    case settle, pin
    case copyThread = "copy-thread"
    case markUnread = "mark-unread"
    case snooze

    var id: String { rawValue }
    static let fullKey = "fondation.mobile.threadSwipeFull"
    static let secondaryKey = "fondation.mobile.threadSwipeSecondary"
    static let defaultFull: W4ThreadSwipe = .settle
    static let defaultSecondary: W4ThreadSwipe = .snooze

    /// Nom dans les réglages.
    var label: String {
        switch self {
        case .settle: "Settle"
        case .pin: "Pin"
        case .copyThread: "Copy chat"
        case .markUnread: "Mark unread"
        case .snooze: "Snooze"
        }
    }

    static var full: W4ThreadSwipe {
        W4ThreadSwipe(rawValue: UserDefaults.standard.string(forKey: fullKey) ?? "") ?? defaultFull
    }

    /// Le second bouton ne répète jamais le premier.
    static var secondary: W4ThreadSwipe {
        let s = W4ThreadSwipe(rawValue: UserDefaults.standard.string(forKey: secondaryKey) ?? "") ?? defaultSecondary
        if s != full { return s }
        return allCases.first { $0 != full } ?? defaultSecondary
    }
}

/// Section « Swipe actions » de Thread rows.
struct W4SwipeActionsSection: View {
    @AppStorage(W4ThreadSwipe.fullKey) private var fullRaw = W4ThreadSwipe.defaultFull.rawValue
    @AppStorage(W4ThreadSwipe.secondaryKey) private var secondaryRaw = W4ThreadSwipe.defaultSecondary.rawValue

    private var full: W4ThreadSwipe { W4ThreadSwipe(rawValue: fullRaw) ?? W4ThreadSwipe.defaultFull }
    private var secondary: W4ThreadSwipe {
        let s = W4ThreadSwipe(rawValue: secondaryRaw) ?? W4ThreadSwipe.defaultSecondary
        return s != full ? s : (W4ThreadSwipe.allCases.first { $0 != full } ?? W4ThreadSwipe.defaultSecondary)
    }
    private var isDefault: Bool { full == W4ThreadSwipe.defaultFull && secondary == W4ThreadSwipe.defaultSecondary }

    var body: some View {
        MSSection("Swipe actions", info: "Swipe right for the first action; a full swipe runs it. Swipe left for Archive and the second action.") {
            row(title: "Full swipe", icon: "arrow.right", value: full, choices: W4ThreadSwipe.allCases) { choice in
                // Choisir l'action du second bouton échange les deux.
                if choice == secondary { secondaryRaw = full.rawValue }
                fullRaw = choice.rawValue
            }
            MSSeparator.row(icon: "ellipsis")
            row(title: "Second button", icon: "ellipsis", value: secondary,
                choices: W4ThreadSwipe.allCases.filter { $0 != full }) { secondaryRaw = $0.rawValue }
            if !isDefault {
                MSSeparator()
                MSTextButton(label: "Reset swipe actions", fullWidth: true) {
                    fullRaw = W4ThreadSwipe.defaultFull.rawValue
                    secondaryRaw = W4ThreadSwipe.defaultSecondary.rawValue
                }
            }
        }
    }

    private func row(title: String, icon: String, value: W4ThreadSwipe, choices: [W4ThreadSwipe],
                     choose: @escaping (W4ThreadSwipe) -> Void) -> some View {
        Menu {
            Section(title) {
                ForEach(choices) { c in
                    Button { choose(c) } label: {
                        if c == value { Label(c.label, systemImage: "checkmark") } else { Text(c.label) }
                    }
                }
            }
        } label: {
            MSRowLayout(icon: icon, label: title, detail: value.label) { MSChevron() }
                .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityLabel("\(title), \(value.label)")
    }
}

// MARK: - Opening threads

/// À l'ouverture, le dernier message de l'utilisateur en haut de l'écran.
enum W4OpenThreads {
    static let key = "fondation.mobile.openThreadsAtLastUserMessage"
    static var atLastUserMessage: Bool { UserDefaults.standard.bool(forKey: key) }

    /// Ligne du dernier message de l'utilisateur, quand le réglage est actif.
    @MainActor
    static func anchorId(_ blocks: [TimelineBlock]) -> String? {
        guard atLastUserMessage else { return nil }
        for b in blocks.reversed() {
            if case .item(let i) = b, i.kind.type == "user_message" { return b.id }
        }
        return nil
    }
}

// MARK: - Raw audio

/// rawAudio.ts / ComposerDictationControl : enregistrement joint au message au lieu d'une transcription.
@MainActor
@Observable
final class W4RawAudio {
    static let shared = W4RawAudio()
    /// Réglage Voice > Raw audio : vide tant que rien n'a été choisi.
    static let key = "fondation.mobile.rawAudio"
    /// Nom des enregistrements joints : la bande du composer les montre comme « Audio ».
    static let filePrefix = "Voice message"

    private(set) var recording = false
    private(set) var startedAt: Date?
    var error: String?
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var lease: UUID?

    static var preference: String { UserDefaults.standard.string(forKey: key) ?? "" }
    static var enabled: Bool { preference == "on" }

    /// fondationd ne publie pas `supportsAudioInput` dans son catalogue de modèles : les familles qui
    /// acceptent une entrée audio sont reconnues à leur identifiant (Gemini, modèles audio d'OpenAI, Voxtral).
    static func modelAcceptsAudio(_ model: String?) -> Bool {
        guard let m = model?.lowercased(), !m.isEmpty else { return false }
        return m.contains("gemini") || m.contains("-audio") || m.contains("voxtral") || m.contains("gpt-realtime")
    }

    /// Le micro joint un enregistrement (réglage actif et modèle compatible).
    static func handlesMic(model: String?) -> Bool { enabled && modelAcceptsAudio(model) }

    /// Premier appui sur le micro avec un modèle compatible : proposer le réglage une seule fois.
    static func needsHint(model: String?) -> Bool { preference.isEmpty && modelAcceptsAudio(model) }

    static func isVoiceMessage(filename: String, mime: String) -> Bool {
        mime.hasPrefix("audio/") && filename.hasPrefix(filePrefix)
    }

    /// Nom montré dans la bande du composer et la file : « Audio » pour un enregistrement.
    static func displayName(filename: String, mime: String) -> String {
        isVoiceMessage(filename: filename, mime: mime) ? "Audio" : filename
    }

    /// Démarre ou arrête l'enregistrement. À l'arrêt, le fichier part dans `onFile` si la limite le permet.
    func toggle(existingCount: Int, onFile: @escaping (MobileIncomingFile) -> Void) {
        if recording { stop(existingCount: existingCount, onFile: onFile) } else { start() }
    }

    private func start() {
        error = nil
        // Bloc appelé sur une file quelconque : `@Sendable` pour qu'il n'hérite pas du main actor (sinon plantage Swift 6).
        AVAudioApplication.requestRecordPermission { @Sendable granted in
            Task { @MainActor in
                guard granted else { self.error = "Turn on microphone access for Fondation in Settings to use voice input."; return }
                self.begin()
            }
        }
    }

    private func begin() {
        if let reason = AudioSessionArbiter.shared.refusal(for: .audioRecorder) { error = reason; return } // dictation wins (#19)
        // The recorder needs the session as much as a dictation: the sound of the conversations stops (#29).
        lease = AudioSessionArbiter.shared.acquireDictation()
        defer { if !recording { release() } }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.duckOthers, .allowBluetoothHFP, .defaultToSpeaker])
            try session.setActive(true)
            MicrophonePreference.apply(to: session)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("raw-audio-\(UUID().uuidString).m4a")
            let r = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ])
            guard r.record() else { error = "The microphone could not start."; return }
            recorder = r
            fileURL = url
            startedAt = Date()
            recording = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func release() {
        AudioSessionArbiter.shared.release(lease)
        lease = nil
    }

    private func stop(existingCount: Int, onFile: (MobileIncomingFile) -> Void) {
        recorder?.stop()
        recorder = nil
        recording = false
        startedAt = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        release()
        guard let url = fileURL else { return }
        fileURL = nil
        defer { try? FileManager.default.removeItem(at: url) }
        // rawAudio.ts : refus quand le message a déjà toutes ses pièces jointes.
        if existingCount >= AttachmentLimits.maxCount {
            error = "You can attach up to \(AttachmentLimits.maxCount) attachments per message."
            return
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { error = "The recording is empty."; return }
        let stamp = Date().formatted(.dateTime.hour().minute().second())
        onFile(MobileIncomingFile(filename: "\(Self.filePrefix) \(stamp).m4a".replacingOccurrences(of: ":", with: "."),
                                  mime: "audio/mp4", data: data))
    }
}

/// Section « Raw audio » de Settings > Voice.
struct W4RawAudioSection: View {
    @AppStorage(W4RawAudio.key) private var raw = ""

    var body: some View {
        MSSection {
            MSSwitch(label: "Raw audio",
                     hint: "Attach a recording instead of transcribing it when the model supports audio.",
                     isOn: Binding(get: { raw == "on" }, set: { raw = $0 ? "on" : "off" }))
        }
    }
}

/// Bouton micro du composer en mode « Raw audio » : enregistrement, durée, arrêt qui joint le fichier.
struct W4RawAudioMicButton: View {
    @State private var audio = W4RawAudio.shared
    let existingCount: Int
    let onFile: (MobileIncomingFile) -> Void

    var body: some View {
        Button { audio.toggle(existingCount: existingCount, onFile: onFile) } label: {
            Group {
                if audio.recording, let start = audio.startedAt {
                    TimelineView(.periodic(from: start, by: 1)) { ctx in
                        let s = max(0, Int(ctx.date.timeIntervalSince(start)))
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill").glyphFont(11).foregroundStyle(FStyle.stop)
                            Text("\(s / 60):\(String(format: "%02d", s % 60))").textFont(12).monospacedDigit()
                                .foregroundStyle(MStyle.fg)
                        }
                    }
                } else {
                    Image(systemName: "waveform").glyphFont(15, weight: .medium).foregroundStyle(MStyle.muted)
                }
            }
            .frame(minWidth: 32, minHeight: 32)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(audio.recording ? "Stop voice input" : "Raw audio")
        .accessibilityValue(audio.recording ? "Recording" : "")
        .alert("Raw audio", isPresented: Binding(get: { audio.error != nil }, set: { if !$0 { audio.error = nil } })) {
            Button("OK", role: .cancel) { audio.error = nil }
        } message: { Text(audio.error ?? "") }
    }
}
