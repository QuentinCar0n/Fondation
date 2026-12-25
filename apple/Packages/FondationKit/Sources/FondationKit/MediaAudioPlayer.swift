import AVFoundation
import MediaPlayer
import Observation

/// The one player of the sounds of the conversations (#29). It lives outside the chat, so a sound goes
/// on when the person leaves the chat or the app, with the controls of the lock screen, the Control
/// Center and the keyboard.
@MainActor @Observable
public final class MediaAudioPlayer {
    public static let shared = MediaAudioPlayer()

    typealias Phase = MediaEngine.State

    /// The sound in the player.
    private(set) var file: MediaFile?
    private(set) var phase = Phase.paused
    /// Seconds.
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    /// Where the other sounds were left, for as long as the app runs.
    private var left: [String: Double] = [:]
    /// Of the sounds that came without a length, once they were opened.
    private var lengths: [String: Double] = [:]

    @ObservationIgnored private let cache: MediaFileCache
    /// In tests: no sound, nothing on the lock screen.
    @ObservationIgnored private let quiet: Bool
    @ObservationIgnored private let arbiter: AudioSessionArbiter
    @ObservationIgnored private var engine: MediaEngine?
    @ObservationIgnored private var tokens: [any NSObjectProtocol] = []
    /// Playing when a call came.
    @ObservationIgnored private var interrupted = false

    init(cache: MediaFileCache = .shared, quiet: Bool = false, arbiter: AudioSessionArbiter = .shared) {
        self.cache = cache
        self.quiet = quiet
        self.arbiter = arbiter
        tokens = [on(AudioSessionArbiter.dictationBegan, from: arbiter) { me, _ in me.pause() }]
        if !quiet { tokens.append(MediaPlayback.whenAnotherPlays { [weak self] in self?.engine?.player } pause: { [weak self] in self?.pause() }) }
        #if os(iOS)
        followCalls()
        #endif
    }

    // MARK: State of one sound

    var active: Bool { phase == .playing || phase == .loading }
    func phase(of f: MediaFile) -> Phase { file?.id == f.id ? phase : .paused }
    func position(of f: MediaFile) -> Double { file?.id == f.id ? position : left[f.id] ?? 0 }
    /// The length of the item stays on the card when the sound opens: the decoder often finds some
    /// hundredths less, and 1:00 became 0:59. A length that was wrong is corrected.
    func duration(of f: MediaFile) -> Double {
        let real = file?.id == f.id && duration > 0 ? duration : lengths[f.id] ?? 0
        return f.seconds > 0 && (real == 0 || abs(real - f.seconds) < 1) ? f.seconds : real
    }

    // MARK: Controls

    func toggle(_ f: MediaFile) {
        switch phase(of: f) {
        case .playing, .loading: pause()
        case .paused, .ended, .failed: play(f)
        }
    }

    func play(_ f: MediaFile, at start: Double? = nil) {
        guard !MediaPlayback.refused(arbiter) else { return }
        VoiceController.active?.pause()
        MediaVideoStage.shared.pause()
        interrupted = false
        // The host can have another address since.
        if file?.place != f.place { open(f, at: start ?? position(of: f)) } else if let start { seek(f, to: start) }
        guard let engine else { return }
        engine.prepare()
        Task {
            await MediaPlayback.start(engine) { silent in
                if quiet { return true }
                return await MediaAudioSession.begin(video: false, silent: silent)
            }
        }
    }

    /// What the person did during a call counts, not the call.
    func pause() {
        interrupted = false
        engine?.pause()
    }

    func seek(_ f: MediaFile, to seconds: Double) {
        if file?.id == f.id, let engine {
            engine.seek(to: seconds)
            return publish()
        }
        let length = duration(of: f)
        left[f.id] = max(0, length > 0 ? min(seconds, length) : seconds)
    }

    /// Leaves the player, and keeps the position.
    func stop() {
        guard engine != nil else { return }
        release()
        publish()
        MediaPlayback.rest()
    }

    private func open(_ f: MediaFile, at start: Double) {
        release()
        let new = MediaEngine(f, at: start, cache: cache)
        if quiet { new.player.volume = 0 }
        (engine, file, phase, position, duration) = (new, f, .paused, new.position, new.duration)
        new.onChange = { [weak self] in self?.follow() }
    }

    private func release() {
        if let file {
            left[file.id] = position > 0 ? position : nil
            if duration > 0 { lengths[file.id] = duration }
        }
        engine?.close()
        (engine, file, phase, position, duration, interrupted) = (nil, nil, .paused, 0, 0, false)
    }

    private func follow() {
        guard let engine, let id = file?.id else { return }
        if position != engine.position { position = engine.position }
        let told = (phase, duration)
        if duration != engine.duration { duration = engine.duration }
        if phase != engine.state { phase = engine.state }
        if phase == .ended {
            stop()
            left[id] = nil
        } else if told != (phase, duration) {
            publish()
            if case .failed = phase { MediaPlayback.rest() }
        }
    }

    private func on(_ name: Notification.Name, from sender: AnyObject? = nil,
                    _ body: @escaping @MainActor (MediaAudioPlayer, Notification) -> Void) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: name, object: sender, queue: .main) { @Sendable [weak self] note in
            let box = UncheckedBox(note)
            MainActor.assumeIsolated { if let self { body(self, box.value) } }
        }
    }

    // MARK: Calls

    #if os(iOS)
    /// A call or another app takes the sound: it goes on afterwards when the system recommends it.
    /// The notifications of iOS 27 replace the old one, both together would pause twice.
    private func followCalls() {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            tokens.append(on(AVAudioSession.didBecomeInactiveNotification) { me, note in
                let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                if context?.source == .system { me.callBegan() } // not our own deactivation
            })
            tokens.append(on(AVAudioSession.resumptionRecommendationNotification) { me, note in
                let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                me.callEnded(resume: context?.recommendation == .shouldResume)
            })
            return
        }
        #endif
        tokens.append(on(AVAudioSession.interruptionNotification) { me, note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw == AVAudioSession.InterruptionType.began.rawValue { return me.callBegan() }
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            me.callEnded(resume: options.contains(.shouldResume))
        })
    }

    private func callBegan() {
        guard let engine else { return }
        // The system may have stopped the player just before it says why.
        interrupted = engine.wanted || engine.stoppedAt.map { .now - $0 < .seconds(3) } == true
        engine.pause()
    }

    private func callEnded(resume: Bool) {
        guard interrupted, let file else { return }
        interrupted = false
        if resume { play(file) }
    }
    #endif

    // MARK: Lock screen, Control Center, keyboard

    @ObservationIgnored private var commands = false

    private func publish() {
        guard !quiet else { return }
        let center = MPNowPlayingInfoCenter.default()
        guard let file else {
            center.nowPlayingInfo = nil
            #if os(macOS)
            center.playbackState = .stopped
            #endif
            return listen(false)
        }
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: file.title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: phase == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        #if os(macOS)
        center.playbackState = phase == .playing ? .playing : .paused
        #endif
        listen(true)
    }

    private func listen(_ yes: Bool) {
        guard yes != commands else { return }
        commands = yes
        let c = MPRemoteCommandCenter.shared()
        c.skipForwardCommand.preferredIntervals = [15]
        c.skipBackwardCommand.preferredIntervals = [15]
        let all: [(MPRemoteCommand, @MainActor @Sendable (MediaAudioPlayer, MediaFile, Double) -> Void)] = [
            // A video and the text read aloud have no place of their own on the lock screen: the headphones
            // pause them here.
            (c.playCommand, { me, f, _ in if !MediaVideoStage.shared.active { me.play(f) } }),
            (c.pauseCommand, { _, _, _ in MediaPlayback.silence() }),
            (c.togglePlayPauseCommand, { me, f, _ in
                if MediaVideoStage.shared.active || MediaPlayback.reading { MediaPlayback.silence() } else { me.toggle(f) }
            }),
            (c.skipForwardCommand, { me, f, _ in me.seek(f, to: me.position + 15) }),
            (c.skipBackwardCommand, { me, f, _ in me.seek(f, to: me.position - 15) }),
            (c.changePlaybackPositionCommand, { me, f, t in me.seek(f, to: t) }),
        ]
        for (command, action) in all {
            command.removeTarget(nil)
            command.isEnabled = yes
            guard yes else { continue }
            // The system promises no thread.
            command.addTarget { @Sendable [weak self] event in
                let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime ?? 0
                Task { @MainActor in
                    if let self, let file = self.file { action(self, file, time) }
                }
                return .success
            }
        }
    }
}
