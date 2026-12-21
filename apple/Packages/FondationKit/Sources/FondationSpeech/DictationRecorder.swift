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
    func resume()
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
/// Après `maxRestarts` relances sans tampon, `onInterrupted` prévient la session (jamais d'arrêt muet).
final class DictationRecorder: DictationAudioSource, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "fondation.dictation.recorder")
    private let lock = NSLock()
    private var _inputFormat: AVAudioFormat?
    private var observers: [NSObjectProtocol] = []
    private var buffersCB: Buffers?
    private var samplesCB: Samples?
    private var active = false
    private var paused = false
    /// Paused with the Pause button: an interruption that ends never resumes it on its own.
    private var userPaused = false
    private var lastAudio = Date()
    private var restarts = 0
    private var stalledRestarts = 0
    private var watchdog: DispatchSourceTimer?
    let stallSeconds: Double
    let maxRestarts: Int
    /// Appelé quand le micro s'arrête de lui-même et ne repart pas (micro débranché, plus aucun son).
    var onInterrupted: (@Sendable (String) -> Void)?
    /// Pause (appel, Siri) et reprise : état visible pendant la dictée.
    var onPause: (@Sendable (_ paused: Bool, _ reason: String) -> Void)?

    init(stallSeconds: Double = 1.2, maxRestarts: Int = 3) {
        self.stallSeconds = stallSeconds; self.maxRestarts = maxRestarts
    }

    var inputFormat: AVAudioFormat? { lock.withLock { _inputFormat } }
    var name: String {
        let f = inputFormat.map { "\(Int($0.sampleRate))Hz/\($0.channelCount)ch" } ?? "?"
        return "mic(\(f),restarts=\(lock.withLock { restarts }))"
    }

    func prepareSession() throws {
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .spokenAudio, options: [.duckOthers, .allowBluetoothHFP, .defaultToSpeaker])
        try s.setActive(true, options: .notifyOthersOnDeactivation)
        MicrophonePreference.apply(to: s) // Settings > Voice > Microphones: first connected one in the user's order
        #endif
    }

    func start(buffers: @escaping Buffers, samples: @escaping Samples) throws -> AVAudioFormat {
        try prepareSession()
        lock.withLock { buffersCB = buffers; samplesCB = samples; active = true; lastAudio = Date() }
        let format = try install()
        observe()
        startWatchdog()
        return format
    }

    /// (Ré)installe le tap avec le format actuel de l'entrée et démarre le moteur.
    @discardableResult
    private func install() throws -> AVAudioFormat {
        if engine.isRunning { engine.stop() }
        #if os(macOS)
        MacMicrophoneOrder.apply(to: engine) // Settings > Voice > Microphones: first connected one in the user's order
        #endif
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CloudSpeechError.unavailable(-1) }
        let down = DictationDownsampler(from: format)
        let (buffers, samples) = lock.withLock { (buffersCB, samplesCB) }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buf, _ in
            if let self { self.lock.withLock { self.lastAudio = Date(); self.stalledRestarts = 0 } }
            buffers?(buf)
            if let (arr, level) = down.convert(buf) { samples?(arr, level) }
        }
        lock.withLock { _inputFormat = format; lastAudio = Date() }
        engine.prepare()
        try engine.start()
        return format
    }

    /// Relance le micro sur la file du micro. `stalled` : relance du chien de garde (comptée à part).
    private func restart(stalled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let go = self.lock.withLock { () -> Bool in
                guard self.active, !self.paused else { return false }
                self.restarts += 1
                if stalled { self.stalledRestarts += 1 }
                return true
            }
            guard go else { return }
            if stalled, self.lock.withLock({ self.stalledRestarts }) > self.maxRestarts {
                self.lock.withLock { self.active = false }
                self.onInterrupted?("Microphone stopped sending audio")
                return
            }
            do { try self.install() } catch {
                self.lock.withLock { self.active = false }
                self.onInterrupted?("Microphone unavailable")
            }
        }
    }

    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.25, repeating: 0.25)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let stalled = self.lock.withLock { self.active && !self.paused && Date().timeIntervalSince(self.lastAudio) > self.stallSeconds }
            if stalled {
                self.lock.withLock { self.lastAudio = Date() }
                self.restart(stalled: true)
            }
        }
        lock.withLock { watchdog = t }
        t.resume()
    }

    private func observe() {
        let nc = NotificationCenter.default
        // Changement d'appareil ou de format : le moteur est réinstallé, la dictée continue.
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.restart(stalled: false)
        })
        #if os(iOS)
        // Call, Siri: visible pause. When it ends, recording resumes on its own if iOS recommends it
        // (owner decision, #19), unless the user had paused; else it stays paused with Resume.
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
            guard let self else { return }
            self.queue.async { try? self.prepareSession(); self.restart(stalled: false) }
        })
        #endif
    }

    #if os(iOS)
    private func interruptionBegan() {
        let already = lock.withLock { () -> Bool in let was = paused; paused = true; return was }
        if !already { onPause?(true, "Paused by a call or another app") }
    }

    private func interruptionEnded(shouldResume: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let (live, byUser) = self.lock.withLock { (self.active, self.userPaused) }
            guard live, !byUser else { return }
            guard shouldResume else { self.onPause?(true, "Paused. Tap Resume"); return }
            do {
                try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
                self.lock.withLock { self.paused = false; self.lastAudio = Date() }
                try self.install()
                self.onPause?(false, "Resumed")
            } catch {
                // Reactivation refused (often from the background): the take stays paused, visible, audio kept.
                self.onPause?(true, "Paused. Tap Resume")
            }
        }
    }
    #endif

    /// Reprise demandée par l'utilisateur après une pause que le système n'a pas levée.
    func resume() {
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try self.prepareSession()
                self.lock.withLock { self.paused = false; self.userPaused = false; self.lastAudio = Date() }
                try self.install()
                self.onPause?(false, "Resumed")
            } catch {
                self.onPause?(true, "Tap to resume recording")
            }
        }
    }

    /// Pause demandée par l'utilisateur (bouton Pause de la Live Activity).
    func pause() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.paused = true; self.userPaused = true }
            self.engine.pause()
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
        queue.sync {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
        }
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
