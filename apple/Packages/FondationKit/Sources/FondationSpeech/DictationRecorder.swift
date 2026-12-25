import Foundation
@preconcurrency import AVFoundation

/// Source audio d'une dictée : le micro en production, un fichier ou un signal synthétique en test.
/// `buffers` reçoit les tampons natifs (Apple en direct), `samples` l'audio mono 16 kHz et son niveau.
protocol DictationAudioSource: AnyObject, Sendable {
    typealias Buffers = @Sendable (AVAudioPCMBuffer) -> Void
    typealias Samples = @Sendable ([Float], Float) -> Void
    /// Appelé quand la source s'arrête d'elle-même (appel, autre app audio, micro débranché).
    var onInterrupted: (@Sendable (String) -> Void)? { get set }
    /// Pause (appel, Siri, bouton Pause) et reprise, pour un état visible.
    var onPause: (@Sendable (_ paused: Bool, _ reason: String) -> Void)? { get set }
    func pause()
    /// Opens the microphone again after a pause. False when the system refuses: the take stays paused. In both
    /// cases `onPause` says it first.
    func resume() async -> Bool
    /// Nom court pour la ligne de diagnostic.
    var name: String { get }
    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat
    /// Stops the capture. The audio session stays active until `releaseSession` (#19 G1: the app keeps
    /// running in the background while the last segments are transcribed).
    func stop()
    /// Gives the audio session back to other apps, once the text is final.
    func releaseSession()
}

extension DictationAudioSource {
    func releaseSession() {}
}

/// Conversion vers le mono 16 kHz des segments, partagée par le micro et les sources de test.
final class DictationDownsampler: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(dictationSampleRate), channels: 1, interleaved: false)!

    init(from format: AVAudioFormat) { converter = AVAudioConverter(from: format, to: target) }

    /// Audio 16 kHz du tampon et son niveau (RMS). Nil si la conversion échoue.
    func convert(_ buf: AVAudioPCMBuffer) -> ([Float], Float)? {
        guard let conv = converter else { return nil }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * target.sampleRate / buf.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return nil }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        guard err == nil, let ch = out.floatChannelData else { return nil }
        let arr = Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
        return (arr, AudioChunker.rms(arr[...]))
    }
}

/// Micro : tampons natifs (pour Apple en direct) et audio mono 16 kHz avec son niveau (segments, onde).
///
/// Le moteur ne doit jamais rester muet sans que la session le sache. Sur le Mac, une
/// `AVAudioEngineConfigurationChange` arrive souvent juste après le démarrage (changement de format ou
/// d'appareil d'entrée, casque Bluetooth qui passe en mode micro) : le moteur se dit encore en marche mais
/// le tap ne reçoit plus rien. Le micro est donc réinstallé (nouveau format, nouveau tap, redémarrage) à
/// chaque changement, et un chien de garde le relance si aucun tampon n'arrive pendant `stallSeconds`.
/// Un refus du système (`setActive`, tap, moteur) ne termine jamais la prise : elle passe en pause, visible,
/// avec Resume, et le chien de garde réessaie (#19). Après `maxRestarts` relances sans tampon, refus compris,
/// elle reste en pause ; là où l'app ne montre pas de pause (Mac), `onInterrupted` prévient la session
/// (jamais d'arrêt muet).
final class DictationRecorder: DictationAudioSource, @unchecked Sendable {
    private let microphone: any DictationMicrophone
    private let queue = DispatchQueue(label: "fondation.dictation.recorder")
    private let lock = NSLock()
    private var _inputFormat: AVAudioFormat?
    private var observers: [NSObjectProtocol] = []
    private var buffersCB: Buffers?
    private var samplesCB: Samples?
    private var active = false
    private var paused = false { didSet { if paused, !oldValue { pausedAt = now() } } }
    /// Start of the last pause.
    private var pausedAt = Date()
    /// Paused with the Pause button: an interruption that ends never resumes it on its own.
    private var userPaused = false
    /// The microphone refused to open: the watchdog tries again, `maxRestarts` times in all.
    private var refused = false
    private var lastAudio = Date()
    private var restarts = 0
    private var stalledRestarts = 0
    private var watchdog: DispatchSourceTimer?
    let stallSeconds: Double
    let maxRestarts: Int
    /// The app shows a paused take with Resume. The Mac composer does not yet: a take left paused there would
    /// look like it still listens, so a microphone that stays closed ends it, saved.
    let canPause: Bool
    #if os(macOS)
    static let resumeOnScreen = false
    #else
    static let resumeOnScreen = true
    #endif
    /// Clock of the pauses and of the watchdog (tests move it).
    var now: @Sendable () -> Date = { Date() }
    /// Appelé quand le micro s'arrête de lui-même et ne repart pas (micro débranché, plus aucun son), sans pause possible.
    var onInterrupted: (@Sendable (String) -> Void)?
    /// Pause (appel, Siri, refus du micro) et reprise : état visible pendant la dictée.
    var onPause: (@Sendable (_ paused: Bool, _ reason: String) -> Void)?

    init(stallSeconds: Double = 1.2, maxRestarts: Int = 3, microphone: any DictationMicrophone = EngineMicrophone(),
         canPause: Bool = DictationRecorder.resumeOnScreen) {
        self.stallSeconds = stallSeconds; self.maxRestarts = maxRestarts
        self.microphone = microphone; self.canPause = canPause
    }

    var inputFormat: AVAudioFormat? { lock.withLock { _inputFormat } }
    var name: String {
        let f = inputFormat.map { "\(Int($0.sampleRate))Hz/\($0.channelCount)ch" } ?? "?"
        return "mic(\(f),restarts=\(lock.withLock { restarts }))"
    }

    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat {
        lock.withLock { buffersCB = buffers; samplesCB = samples; active = true; lastAudio = now() }
        let format = try open(.full)
        observe()
        startWatchdog()
        return format
    }

    /// Ouvre ou rouvre le micro : nouveau tap au format actuel de l'entrée, moteur démarré.
    @discardableResult
    private func open(_ activation: DictationActivation) throws -> AVAudioFormat {
        let (buffers, samples) = lock.withLock { (buffersCB, samplesCB) }
        return try microphone.open(activation) { format in
            let down = DictationDownsampler(from: format)
            lock.withLock { _inputFormat = format; lastAudio = now() }
            return { [weak self] buf in
                if let self { self.lock.withLock { self.lastAudio = self.now(); self.stalledRestarts = 0 } }
                buffers?(buf)
                if let (arr, level) = down.convert(buf) { samples?(arr, level) }
            }
        }
    }

    /// Relance le micro sur la file du micro. `stalled` : relance du chien de garde (comptée à part). Tant que
    /// le micro refuse de s'ouvrir, seul le chien de garde réessaie : une ouverture peut elle-même changer la route.
    private func restart(stalled: Bool, _ activation: DictationActivation = .kept) {
        queue.async { [weak self] in
            guard let self else { return }
            let again = self.lock.withLock { () -> Bool? in
                let mayOpen = stalled ? !self.paused || self.refused : !self.paused && !self.refused
                guard self.active, mayOpen else { return nil }
                self.restarts += 1
                if stalled { self.stalledRestarts += 1 }
                return self.refused
            }
            guard let again else { return }
            if stalled, self.lock.withLock({ self.stalledRestarts }) > self.maxRestarts {
                self.giveUp()
                return
            }
            do {
                try self.open(again ? .full : activation)
                self.opened()
            } catch { self.refuse(counted: stalled) }
        }
    }

    /// The microphone is open: the end of a pause is said.
    private func opened() {
        let wasPaused = lock.withLock { () -> Bool in
            defer { paused = false; userPaused = false; refused = false }
            return paused
        }
        if wasPaused { onPause?(false, "Resumed") }
    }

    /// The system refused to open the microphone, for one of the `maxRestarts` tries (`counted`: already in the
    /// count). The pause is said at once: without audio, iOS can suspend the app before the next try.
    private func refuse(counted: Bool) {
        let tell = lock.withLock { () -> Bool in
            if !counted { stalledRestarts += 1 }
            refused = true
            lastAudio = now() // the next try waits for its turn
            defer { if canPause { paused = true } }
            return canPause && !paused
        }
        if tell { onPause?(true, "Microphone unavailable. Tap Resume") }
    }

    /// No try left. The take stays open, paused with Resume. Where the app shows no pause, it ends and says why.
    private func giveUp() {
        let (closed, wasPaused) = lock.withLock { () -> (Bool, Bool) in
            defer { refused = false; if canPause { paused = true } else { active = false } }
            return (refused, paused)
        }
        guard canPause else { onInterrupted?(closed ? "Microphone unavailable" : "Microphone stopped sending audio"); return }
        microphone.pause()
        if !wasPaused { onPause?(true, "Microphone stopped. Tap Resume") }
    }

    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        let turn = min(0.25, stallSeconds / 4)
        t.schedule(deadline: .now() + turn, repeating: turn)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let stalled = self.lock.withLock { () -> Bool in
                let silence = self.now().timeIntervalSince(self.lastAudio)
                // Suspended by iOS between two tries: the microphone never opens on its own long after.
                if self.paused, silence > self.stallSeconds + DictationPauseLimit.suspendedSeconds { self.refused = false }
                return self.active && (!self.paused || self.refused) && silence > self.stallSeconds
            }
            if stalled {
                self.lock.withLock { self.lastAudio = self.now() }
                self.restart(stalled: true)
            }
        }
        lock.withLock { watchdog = t }
        t.resume()
    }

    private func observe() {
        let nc = NotificationCenter.default
        // Changement d'appareil ou de format : le moteur est réinstallé, la dictée continue.
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: microphone.engineObject, queue: nil) { [weak self] _ in
            self?.restart(stalled: false)
        })
        #if os(iOS)
        // Call, Siri: visible pause. When it ends, recording resumes on its own if iOS recommends it
        // (owner decision, #19), unless the user had paused; else, or when iOS refuses, it stays paused with Resume.
        // The iOS 27 SDK (Swift 6.4) is needed for these notifications; older Xcode builds use the
        // interruption notification only.
        #if compiler(>=6.4)
        let useLifecycle: Bool
        if #available(iOS 27.0, *) { useLifecycle = true } else { useLifecycle = false }
        #else
        let useLifecycle = false
        #endif
        if useLifecycle {
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
            // iOS 27 life-cycle notifications: they stay in step even when no end event arrives.
            observers.append(nc.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil) { [weak self] n in
                let context = n.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                guard context?.source == .system else { return } // our own deactivation is not a pause
                self?.interruptionBegan()
            })
            observers.append(nc.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: nil) { [weak self] n in
                let context = n.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                self?.interruptionEnded(shouldResume: context?.recommendation == .shouldResume)
            })
            }
            #endif
        } else {
            observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] n in
                guard let self else { return }
                let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if raw == AVAudioSession.InterruptionType.began.rawValue {
                    self.interruptionBegan()
                } else if raw == AVAudioSession.InterruptionType.ended.rawValue {
                    let options = AVAudioSession.InterruptionOptions(rawValue: n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                    self.interruptionEnded(shouldResume: options.contains(.shouldResume))
                }
            })
        }
        // AirPods branchés ou retirés : on continue sur la nouvelle entrée.
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.restart(stalled: false)
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.restart(stalled: false, .full)
        })
        #endif
    }

    /// Called on iOS only, and by the tests. On the microphone queue: never in the middle of an opening.
    func interruptionBegan() {
        queue.async { [weak self] in
            guard let self else { return }
            let tell = self.lock.withLock { () -> Bool in
                // A refusal just before was this same call: iOS says when it ends, no more tries until then.
                defer { self.paused = true; self.refused = false }
                return !self.paused || self.refused
            }
            if tell { self.onPause?(true, "Paused by a call or another app") }
        }
    }

    func interruptionEnded(shouldResume: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let (waits, since) = self.lock.withLock { (self.active && self.paused && !self.userPaused, self.pausedAt) }
            guard waits else { return }
            // iOS can say it long after the call, when the app wakes up: past the limit of a pause, only a tap
            // opens the microphone.
            guard shouldResume, self.now().timeIntervalSince(since) < DictationPauseLimit.seconds else {
                self.onPause?(true, "Paused. Tap Resume")
                return
            }
            self.lock.withLock { self.stalledRestarts = 0 }
            do {
                try self.open(.again)
                self.opened()
            } catch {
                // Reactivation refused (often from the background): the take stays paused, visible, audio kept.
                self.refuse(counted: false)
                self.onPause?(true, "Paused. Tap Resume")
            }
        }
    }

    /// Reprise demandée par l'utilisateur après une pause que le système n'a pas levée.
    func resume() async -> Bool {
        await withCheckedContinuation { answer in
            queue.async { answer.resume(returning: self.reopen()) }
        }
    }

    private func reopen() -> Bool {
        let (live, waits) = lock.withLock { () -> (Bool, Bool) in stalledRestarts = 0; return (active, paused) }
        guard live, waits else { return live } // a try of the watchdog was faster than the tap
        do {
            try open(.full)
            opened()
            return true
        } catch {
            // The person knows it was refused: no try behind their back, the next one is their tap.
            lock.withLock { refused = false }
            onPause?(true, "Microphone unavailable. Tap Resume")
            return false
        }
    }

    /// Pause demandée par l'utilisateur (bouton Pause de la Live Activity).
    func pause() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.paused = true; self.userPaused = true; self.refused = false }
            self.microphone.pause()
            self.onPause?(true, "Paused")
        }
    }

    func stop() {
        let t = lock.withLock { () -> DispatchSourceTimer? in
            active = false; buffersCB = nil; samplesCB = nil
            let t = watchdog; watchdog = nil; return t
        }
        t?.cancel()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        // Sur la file du micro : aucune relance ne peut se glisser après l'arrêt.
        queue.sync { microphone.close() }
    }

    func releaseSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

/// Permission du micro.
public enum DictationPermission {
    public static func microphone() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #else
        return await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }
}
