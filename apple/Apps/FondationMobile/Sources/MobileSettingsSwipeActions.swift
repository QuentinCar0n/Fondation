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
/// A recording is a file of the app from its first sound (#18). It goes once the host has it, or when the person removes
/// its chip. What a kill, or an upload that never ended, leaves behind is a chip again in the composer of its chat at the
/// next launch.
@MainActor
@Observable
final class W4RawAudio {
    static let shared = W4RawAudio()
    /// Réglage Voice > Raw audio : vide tant que rien n'a été choisi.
    static let key = "fondation.mobile.rawAudio"
    /// Nom des enregistrements joints : la bande du composer les montre comme « Audio ».
    static let filePrefix = "Voice message"

    /// File name of the recording in progress.
    private(set) var current: String?
    var recording: Bool { current != nil }
    private(set) var startedAt: Date?
    var error: String?
    /// File name of each recording that the host does not have yet, with its draft (MobileVoiceKey). On disk.
    private var waiting: [String: String]
    /// Given to an upload queue since the launch: it has their Retry.
    private var given: Set<String> = []
    /// Left by an earlier run.
    @ObservationIgnored private let earlier: Set<String>
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var ending: W4RecorderEnd?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var lease: UUID?
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let defaults: UserDefaults
    static let waitingKey = "fondation.mobile.rawAudio.waiting"

    init(folder: URL = URL.applicationSupportDirectory.appendingPathComponent("RawAudio", isDirectory: true),
         defaults: UserDefaults = .standard) {
        let known = defaults.dictionary(forKey: Self.waitingKey) as? [String: String] ?? [:]
        let left = known.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.key).path) }
        self.folder = folder
        self.defaults = defaults
        waiting = left
        earlier = Set(left.keys)
    }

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

    /// Démarre un enregistrement pour `draft`, ou arrête celui en cours, dont le fichier va au brouillon où il a commencé.
    /// `count` : pièces jointes que le message a déjà.
    func toggle(draft: String, count: Int) {
        if let current { finish(current) } else { start(draft: draft, count: count) }
    }

    private func start(draft: String, count: Int) {
        error = nil
        // rawAudio.ts : refus quand le message a déjà toutes ses pièces jointes. Before a word is said (#18).
        guard count < AttachmentLimits.maxCount else {
            error = "You can attach up to \(AttachmentLimits.maxCount) attachments per message."
            return
        }
        // Bloc appelé sur une file quelconque : `@Sendable` pour qu'il n'hérite pas du main actor (sinon plantage Swift 6).
        AVAudioApplication.requestRecordPermission { @Sendable granted in
            Task { @MainActor in
                guard granted else { self.error = "Turn on microphone access for Fondation in Settings to use voice input."; return }
                self.begin(draft: draft)
            }
        }
    }

    private func begin(draft: String) {
        guard !recording else { return } // a second tap while the permission was read
        if let reason = AudioSessionArbiter.shared.refusal(for: .audioRecorder) { error = reason; return } // dictation wins (#19)
        // The recorder needs the session as much as a dictation: the sound of the conversations stops (#29).
        lease = AudioSessionArbiter.shared.acquireDictation()
        defer { if !recording { release() } }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.duckOthers, .allowBluetoothHFP, .defaultToSpeaker])
            try session.setActive(true)
            MicrophonePreference.apply(to: session)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = newName()
            let r = try AVAudioRecorder(url: file(name), settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ])
            waiting[name] = draft
            save()
            guard r.record() else { done(name); error = "The microphone could not start."; return }
            recorder = r
            follow(name)
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The name of a file is its key: never the one of a recording that waits. AAC in its own stream (`.aac`): cut by a
    /// kill, it still plays, where an `.m4a` without its end does not.
    private func newName() -> String {
        let stamp = Date().formatted(.dateTime.hour().minute().second())
            .replacingOccurrences(of: ":", with: ".").replacingOccurrences(of: "/", with: ".")
        var name = "\(Self.filePrefix) \(stamp).aac", n = 2
        while waiting[name] != nil { name = "\(Self.filePrefix) \(stamp) \(n).aac"; n += 1 }
        return name
    }

    /// The recording `name` runs. What ends it besides its button: a call or another app that takes the microphone, a
    /// dictation that starts (it wins, #19), a recorder that stops by itself (a test has none). What was said until then
    /// is attached (#18).
    func follow(_ name: String) {
        startedAt = Date()
        current = name
        let end: @MainActor @Sendable () -> Void = { [weak self] in self?.finish(name) }
        ending = W4RecorderEnd { Task { @MainActor in end() } }
        recorder?.delegate = ending
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
                let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if raw == AVAudioSession.InterruptionType.began.rawValue { MainActor.assumeIsolated { end() } }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { end() }
            },
            center.addObserver(forName: AudioSessionArbiter.dictationBegan, object: AudioSessionArbiter.shared, queue: .main) { _ in
                MainActor.assumeIsolated { end() }
            },
        ]
    }

    private func release() {
        AudioSessionArbiter.shared.release(lease)
        lease = nil
    }

    /// Closes the recording `name`, whatever ended it. The composer of its draft takes the file (W4RawAudioHandover).
    private func finish(_ name: String) {
        guard name == current else { return }
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        recorder?.stop()
        recorder = nil
        ending = nil
        current = nil
        startedAt = nil
        release()
        // Not when a dictation has just taken the microphone.
        _ = AudioSessionArbiter.shared.unlessDictating {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: file(name).path))?[.size] as? Int
        if size ?? 0 == 0 { done(name); error = "The recording is empty." }
    }

    // MARK: Files

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private func save() { defaults.set(waiting, forKey: Self.waitingKey) }

    /// Recordings to attach to `draft` now, within the room its message has left. One of an earlier run waits for the
    /// host: at launch its upload would only fail.
    func ready(for draft: String, count: Int, connected: Bool) -> [String] {
        let names = waiting.filter { name, key in
            key == draft && name != current && !given.contains(name) && (connected || !earlier.contains(name))
        }.keys.sorted()
        return Array(names.prefix(max(0, AttachmentLimits.maxCount - count)))
    }

    /// The file of a recording, once per launch. Its upload queue says when it is over (`done`).
    func give(_ name: String) -> MobileIncomingFile? {
        guard waiting[name] != nil, name != current, given.insert(name).inserted,
              let data = try? Data(contentsOf: file(name)) else { return nil }
        guard !data.isEmpty else { done(name); return nil }
        return MobileIncomingFile(filename: name, mime: "audio/aac", data: data)
    }

    /// The host has the recording and its draft holds it, or the person removed its chip: its file goes. Another file name
    /// changes nothing.
    func done(_ name: String) {
        guard waiting[name] != nil, name != current else { return }
        ComposerDraftStore.shared.flush() // on the disk first: a kill in between would lose the chip
        waiting[name] = nil
        save()
        try? FileManager.default.removeItem(at: file(name))
    }

    /// The files of a draft follow it: a new chat changes its project, or its first message opens its chat.
    func move(from draft: String, to other: String) {
        let names = waiting.filter { $0.value == draft }.keys
        guard !names.isEmpty else { return }
        for name in names { waiting[name] = other }
        save()
    }
}

/// The recorder stopped by itself: no room left on the disk, encoder error.
private final class W4RecorderEnd: NSObject, AVAudioRecorderDelegate {
    private let ended: @Sendable () -> Void
    init(_ ended: @escaping @Sendable () -> Void) { self.ended = ended }
    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) { ended() }
    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) { ended() }
}

/// Gives the recordings of a draft to its composer: the one that just ended, and what an earlier run left.
struct W4RawAudioHandover: ViewModifier {
    @State private var audio = W4RawAudio.shared
    let draft: String
    let count: Int
    let connected: Bool
    let onFile: (MobileIncomingFile) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: audio.ready(for: draft, count: count, connected: connected), initial: true) { _, names in
            for name in names { if let file = audio.give(name) { onFile(file) } }
        }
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
    let draft: String
    let existingCount: Int

    var body: some View {
        Button { audio.toggle(draft: draft, count: existingCount) } label: {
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
