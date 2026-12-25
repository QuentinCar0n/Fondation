import AVFoundation
import SwiftUI

/// Who may be heard (#29): one sound or video of the conversations at a time, never over the text the
/// app reads aloud, and a dictation goes before everything.
@MainActor
public enum MediaPlayback {
    /// The app shows why a sound or a video does not start.
    public static var onRefused: ((String) -> Void)?

    /// A sound or a video plays, or waits for its bytes.
    public static var active: Bool { MediaAudioPlayer.shared.active || MediaVideoStage.shared.active }

    public static func pauseAll() {
        MediaAudioPlayer.shared.pause()
        MediaVideoStage.shared.pause()
    }

    /// The app reads a text aloud, and it is heard.
    static var reading: Bool { VoiceController.active.map { $0.isSpeaking && !$0.isPaused } == true }

    /// The headphones and the keyboard ask for silence: the text read aloud stops too.
    static func silence() {
        pauseAll()
        VoiceController.active?.pause()
    }

    /// The player outside of the conversations that started last.
    private static weak var other: AVPlayer?

    /// Calls `pause` when another player than `mine` starts in the app: a file, the video of a pull request.
    static func whenAnotherPlays(_ mine: @escaping @MainActor () -> AVPlayer?, pause: @escaping @MainActor () -> Void) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: AVPlayer.rateDidChangeNotification, object: nil, queue: .main) { @Sendable note in
            let box = UncheckedBox(note.object as? AVPlayer)
            MainActor.assumeIsolated {
                guard let player = box.value, player.rate > 0, player !== mine() else { return }
                other = player
                pause()
            }
        }
    }

    /// True when a dictation holds the microphone: the reason was shown.
    static func refused(_ arbiter: AudioSessionArbiter = .shared) -> Bool {
        guard let reason = arbiter.refusal(for: .mediaPlayback) else { return false }
        onRefused?(reason)
        return true
    }

    /// Takes the audio session with `begin`, then plays. A file that failed or was given up meanwhile
    /// leaves the music of another app alone.
    static func start(_ engine: MediaEngine, end: @MainActor () -> Void = MediaPlayback.rest, begin: @MainActor (_ silent: Bool) async -> Bool) async {
        let silent = await engine.isSilent()
        guard engine.wanted else { return }
        guard await begin(silent) else { return engine.pause() }
        guard engine.wanted else { return end() }
        engine.play()
    }

    /// Something ended: the music of another app goes on, unless this app still uses the audio session.
    static func rest() {
        #if os(iOS)
        Task {
            // Another one may start at once.
            try? await Task.sleep(for: .milliseconds(300))
            guard !active, VoiceController.active?.isSpeaking != true else { return }
            // A file that plays beside the conversation, on iPad.
            if let other, other.rate > 0, other.currentItem != nil { return }
            MediaAudioSession.end()
        }
        #endif
    }
}

extension View {
    /// Pauses `player` when another player starts in the app: only one is heard at a time.
    public func heardAlone(_ player: AVPlayer?) -> some View {
        onReceive(NotificationCenter.default.publisher(for: AVPlayer.rateDidChangeNotification).receive(on: DispatchQueue.main)) { note in
            if let player, let other = note.object as? AVPlayer, other !== player, other.rate > 0 { player.pause() }
        }
    }
}

/// The audio session of the device while a sound or a video plays. Off the main thread: the system can
/// take a while to answer.
enum MediaAudioSession {
    private static let queue = DispatchQueue(label: "fondation.media.session")

    /// False when a dictation took the microphone meanwhile. `silent`: a video without a sound leaves
    /// the music of another app alone.
    static func begin(video: Bool, silent: Bool = false) async -> Bool {
        #if os(iOS)
        await withCheckedContinuation { done in
            queue.async {
                done.resume(returning: AudioSessionArbiter.shared.unlessDictating {
                    do {
                        let session = AVAudioSession.sharedInstance()
                        try session.setCategory(.playback, mode: video ? .moviePlayback : .default, options: silent ? .mixWithOthers : [])
                        if !silent { try session.setActive(true) }
                    } catch { FondationLog.failure(.diagnostics, "media.session", error) }
                })
            }
        }
        #else
        !AudioSessionArbiter.shared.dictationActive
        #endif
    }

    static func end() {
        #if os(iOS)
        queue.async {
            _ = AudioSessionArbiter.shared.unlessDictating {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        #endif
    }
}
