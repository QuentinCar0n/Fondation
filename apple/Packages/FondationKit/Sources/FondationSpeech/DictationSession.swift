import Foundation
import Observation
import os
@preconcurrency import AVFoundation

public enum DictationError: String, Equatable, Sendable {
    case microphoneBlocked = "microphone-blocked"
    case startFailed = "start-failed"
    case transcriptionFailed = "transcription-failed"
    case noSpeech = "no-speech"
    case unavailable
}

/// Moteurs joignables pour une dictée : le démon (Mac) s'il est connecté.
public struct DictationBackends: Sendable {
    public var environment: EnvironmentSpeechClient?
    /// Vrai sur le Mac : `.local` passe par le démon local, `.mac` n'a pas de sens.
    public var isMac: Bool
    public init(environment: EnvironmentSpeechClient?, isMac: Bool) { self.environment = environment; self.isMac = isMac }
}

/// Dépendances matérielles d'une dictée, remplaçables en test (audio synthétique, autorisations).
struct DictationHardware: Sendable {
    var makeSource: @Sendable () -> any DictationAudioSource
    var microphoneAllowed: @Sendable () async -> Bool
    var speechAuthorized: @Sendable () async -> Bool

    static let live = DictationHardware(makeSource: { DictationRecorder() },
                                        microphoneAllowed: { await DictationPermission.microphone() },
                                        speechAuthorized: { await AppleSpeech.authorize() })
}

/// Compteurs d'une prise, remplis sur le fil audio (diagnostic).
final class DictationTakeStats: @unchecked Sendable {
    private let lock = NSLock()
    private var _buffers = 0
    private var _maxLevel: Float = 0
    private var _interruptions: [String] = []
    private let started = Date()
    private var _lastBuffer: Date?
    private var _lastSignal: Date?
    func buffer() { lock.withLock { _buffers += 1; _lastBuffer = Date() } }
    /// Dernier tampon non nul (le micro capte vraiment).
    var lastSignal: Date? { lock.withLock { _lastSignal } }
    var lastBuffer: Date? { lock.withLock { _lastBuffer } }
    func interrupted(_ reason: String) { lock.withLock { _interruptions.append("\(reason)@\(Int(Date().timeIntervalSince(started) * 1000))ms") } }
    var interruptions: [String] { lock.withLock { _interruptions } }
    /// Durée entre le début de la prise et le dernier tampon reçu (ms), -1 sans tampon.
    var lastBufferMs: Int { lock.withLock { _lastBuffer.map { Int($0.timeIntervalSince(started) * 1000) } ?? -1 } }
    func level(_ l: Float) { lock.withLock { _maxLevel = max(_maxLevel, l); if l > 0 { _lastSignal = Date() } } }
    var buffers: Int { lock.withLock { _buffers } }
    var maxLevel: Float { lock.withLock { _maxLevel } }
}

/// Une dictée : micro, moteur choisi avec ses replis, aperçu en direct, texte final.
///
/// - Apple : transcription en direct, mots partiels affichés au fil de l'eau.
/// - Whisper du Mac, Mac, cloud : l'audio est coupé en segments sur les silences (`AudioChunker`) et
///   chaque segment est transcrit pendant que l'on parle. Apple tourne en parallèle quand il est
///   disponible : ses mots s'affichent tout de suite puis sont remplacés par le texte du moteur
///   choisi, et servent de texte de secours si ce moteur échoue (réseau coupé, Mac injoignable).
@MainActor
@Observable
public final class DictationSession {
    public enum Phase: Equatable, Sendable { case idle, preparing, recording, finishing }

    public private(set) var phase: Phase = .idle
    /// Texte de la dictée en cours (sans le texte déjà présent dans le composer).
    public private(set) var text = ""
    /// Derniers niveaux du micro (0…1), pour l'onde.
    public private(set) var levels: [Float] = Array(repeating: 0, count: 32)
    public private(set) var error: DictationError?
    /// Moteur qui transcrit (nil avant le démarrage).
    public private(set) var engine: DictationEngineKind?
    /// Note courte quand un repli a servi (« Mac unreachable, used Apple on this device »).
    public private(set) var notice: String?
    /// Délai entre la fin de la parole et le texte final (ms).
    public private(set) var lastLatencyMs: Int?
    public private(set) var detectedLanguage: DictationLanguage?

    /// Micro en pause (appel, Siri, bouton Pause) : la dictée continue après la reprise.
    public private(set) var isPaused = false
    /// Start of the current pause (Live Activity clock frozen, auto end after `maxPauseSeconds`).
    public private(set) var pausedSince: Date?
    /// Seconds paused in this take before the current pause (the Live Activity clock skips them).
    public private(set) var pausedTotal: Double = 0
    /// Premier tampon non nul reçu : le micro capte vraiment.
    public private(set) var micConfirmed = false
    /// Alerte immédiate quand le micro ne capte rien (aucun tampon, ou silence numérique) pendant l'écoute.
    public private(set) var micWarning: String?
    /// Début de l'écoute (durée affichée, Live Activity).
    public private(set) var recordingStartedAt: Date?
    /// Dictée en cours dans le journal audio (nil sans journal).
    public private(set) var recordingId: UUID?
    /// Prise de la dernière dictée gardée dans le journal avec son texte (état `transcribed`) : l'app la
    /// retire une fois le texte inséré dans le brouillon (issue #18). Nil sans journal ou sans texte.
    public private(set) var lastTranscribedId: UUID?
    /// Final text of the last take with `[mm:ss]` markers every 30 s, for "Make issues" only (#19).
    public private(set) var lastMarkedText: String?
    /// Segments envoyés au moteur et pas encore revenus (« Transcribing… n segments »).
    public var pendingSegments: Int { max(0, chunkEnds.count - confirmed.count) }

    /// Journal audio : chaque prise est écrite sur le disque au fil de l'eau (iPhone). Nil : pas de journal.
    @ObservationIgnored public var journal: DictationJournal?
    /// Brouillon d'origine de la prochaine prise, gardé dans le journal pour la récupération.
    @ObservationIgnored public var originKey: String?
    @ObservationIgnored public var originLabel: String?
    /// Délai sans signal avant l'alerte micro (s).
    @ObservationIgnored public var micSilenceAlertSeconds: Double = 2.5
    /// A take paused this long ends by itself, saved, so the mic indicator does not linger (owner
    /// decision, #19: 10 minutes).
    @ObservationIgnored public var maxPauseSeconds: Double = 600
    public var isRecording: Bool { phase == .recording }
    public var isBusy: Bool { phase == .preparing || phase == .finishing }

    /// Ligne de diagnostic de la dernière prise (moteur, source, tampons, niveau max, mots).
    public private(set) var lastDiagnostics: String?

    @ObservationIgnored private var recorder: (any DictationAudioSource)?
    /// Stopped microphone whose audio session stays active until the text is final (#19 G1).
    @ObservationIgnored private var stoppedSource: (any DictationAudioSource)?
    /// Lease on the shared audio session (AudioSessionArbiter), from the mic opening to the final text.
    @ObservationIgnored private var lease: UUID?
    @ObservationIgnored var arbiter = AudioSessionArbiter.shared
    @ObservationIgnored private let hardware: DictationHardware
    @ObservationIgnored private var stats = DictationTakeStats()
    @ObservationIgnored private var takes = 0
    @ObservationIgnored private var sourceName = ""
    /// Arrêt du micro survenu pendant la préparation : traité dès que la prise passe en enregistrement.
    @ObservationIgnored private var pendingInterruption: String?
    @ObservationIgnored private var writer: DictationAudioWriter?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var live: AppleLiveTranscriber?
    @ObservationIgnored private var chunker = AudioChunker()
    @ObservationIgnored private var settings = DictationSettings()
    @ObservationIgnored private var order: [DictationEngineKind] = []
    @ObservationIgnored private var transcribers: [DictationEngineKind: any ChunkTranscriber] = [:]
    @ObservationIgnored private var preview: [TimedWord] = []
    @ObservationIgnored private var confirmed: [Int: String] = [:]
    @ObservationIgnored private var chunkEnds: [Int: Double] = [:]
    @ObservationIgnored private var chunkStarts: [Int: Double] = [:]
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var onText: ((String, Bool) -> Void)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var heard = false
    /// Segments avec de la parole qu'aucun moteur n'a transcrits : leur audio doit rester (issue #18).
    @ObservationIgnored private var missedChunks = 0
    @ObservationIgnored private var stickyLanguage: DictationLanguage?
    @ObservationIgnored private var stopRequestedAt: Date?

    public init() { hardware = .live }
    init(hardware: DictationHardware) { self.hardware = hardware }

    /// Diagnostic activé : `UserDefaults` `dictation.diagnostics` ou `FONDATION_DICTATION_DIAGNOSTICS=1`.
    public static var diagnosticsEnabled: Bool {
        UserDefaults.standard.bool(forKey: DictationPrefs.diagnostics)
            || ProcessInfo.processInfo.environment["FONDATION_DICTATION_DIAGNOSTICS"] == "1"
    }

    /// Démarre une dictée. `onText(texte, final)` reçoit le texte complet de la dictée à chaque mise à jour.
    public func start(settings: DictationSettings, backends: DictationBackends, onText: @escaping (String, Bool) -> Void) {
        guard phase == .idle else { return }
        generation += 1
        let gen = generation
        self.settings = settings
        self.onText = onText
        error = nil; notice = nil; text = ""; preview = []; confirmed = [:]; chunkEnds = [:]; chunkStarts = [:]; heard = false; missedChunks = 0
        lastTranscribedId = nil; lastMarkedText = nil
        isPaused = false; pausedSince = nil; pausedTotal = 0; pendingInterruption = nil; micConfirmed = false; micWarning = nil
        recordingStartedAt = nil; recordingId = nil
        chunker = AudioChunker()
        stickyLanguage = settings.language == .auto ? nil : settings.language
        levels = Array(repeating: 0, count: levels.count)
        phase = .preparing
        Task {
            guard await hardware.microphoneAllowed() else { return fail(.microphoneBlocked, gen) }
            let appleAuthorized = await hardware.speechAuthorized()
            guard gen == generation else { return }
            await begin(gen: gen, appleAuthorized: appleAuthorized, backends: backends)
        }
    }

    private func begin(gen: Int, appleAuthorized: Bool, backends: DictationBackends) async {
        // Disponibilités : le démon n'est interrogé que si un moteur en dépend.
        var env: EnvironmentVoiceStatus?
        if settings.engine != .apple || backends.isMac, let client = backends.environment {
            env = await client.status(timeout: 1.5)
        }
        guard gen == generation else { return }
        let deviceKey = CloudSpeechKeychain.key(settings.cloudProvider)
        let vaultKey = env?.cloud[settings.cloudProvider.rawValue] == true
        let availability = DictationAvailability(
            apple: appleAuthorized, network: true,
            mac: env != nil && (settings.macEngine == "apple" ? env?.apple.available == true : env?.localModel == true),
            localModel: env?.localModel == true,
            cloudKey: deviceKey != nil || vaultKey)
        var plan = DictationFallback.order(preferred: settings.engine, availability: availability)
        if backends.isMac { plan.removeAll { $0 == .mac } }
        order = plan
        guard let primary = plan.first else { return fail(.unavailable, gen) }
        engine = primary
        // Whisper du Mac : chargement du modèle pendant que l'on parle.
        if let client = backends.environment, order.contains(.local) || (primary == .mac && settings.macEngine == "whisper") {
            Task.detached { await client.prepare() }
        }
        if primary != settings.engine { notice = "\(settings.engine.label) unavailable, using \(primary.label)" }

        transcribers = [:]
        if let client = backends.environment {
            transcribers[.local] = EnvironmentTranscriber(client: client, kind: .local)
            transcribers[.mac] = EnvironmentTranscriber(client: client, kind: .mac, macEngine: settings.macEngine)
        }
        if let deviceKey {
            transcribers[.cloud] = DirectCloudTranscriber(provider: settings.cloudProvider, model: settings.cloudModel, key: deviceKey)
        } else if vaultKey, let client = backends.environment {
            transcribers[.cloud] = EnvironmentTranscriber(client: client, kind: .cloud, provider: settings.cloudProvider, model: settings.cloudModel)
        }

        let recorder = hardware.makeSource()
        // Journal : ouvert avant le micro, l'audio est écrit dès le premier tampon (même pendant la préparation).
        var writer: DictationAudioWriter?
        if let journal {
            let rec = DictationRecording(originKey: originKey, originLabel: originLabel, language: settings.language)
            writer = try? DictationAudioWriter(journal: journal, recording: rec)
            if writer == nil { notice = "Couldn\u{2019}t save audio to disk" }
            self.writer = writer
            recordingId = writer?.id
        }
        let stats = DictationTakeStats()
        self.stats = stats
        takes += 1
        let vocabulary = DictationBuiltinVocabulary.merged(settings.vocabulary)
        let lastDetected = UserDefaults.standard.string(forKey: DictationPrefs.lastDetected).flatMap(DictationLanguage.init(rawValue:))
        var live: AppleLiveTranscriber?
        if appleAuthorized {
            live = AppleLiveTranscriber(language: settings.language, vocabulary: vocabulary, lastDetected: lastDetected) { [weak self] words, lang in
                Task { @MainActor in self?.receivePreview(words, lang, gen: gen) }
            }
        }
        recorder.onInterrupted = { [weak self] reason in
            stats.interrupted(reason)
            Task { @MainActor in
                guard let self, self.generation == gen else { return }
                switch self.phase {
                case .recording: self.notice = reason; self.stop()
                case .preparing: self.pendingInterruption = reason
                default: break
                }
            }
        }
        recorder.onPause = { [weak self] paused, reason in
            Task { @MainActor in
                guard let self, self.generation == gen, self.phase == .recording || self.phase == .preparing else { return }
                if paused, !self.isPaused {
                    self.pausedSince = Date()
                    self.writer?.markPause() // a new audio part after each pause (#19)
                } else if !paused, let since = self.pausedSince {
                    self.pausedTotal += Date().timeIntervalSince(since)
                    self.pausedSince = nil
                }
                self.isPaused = paused
                self.notice = reason
            }
        }
        if lease == nil { lease = arbiter.acquireDictation() }
        do {
            let liveRef = live
            let writer = writer
            let format = try recorder.start(buffers: { buf in stats.buffer(); liveRef?.append(buf) }, samples: { [weak self] s, level in
                stats.level(level)
                writer?.append(s)
                Task { @MainActor in self?.receiveSamples(s, level, gen: gen) }
            })
            self.recorder = recorder
            sourceName = recorder.name
            if let live {
                do { try await live.start(inputFormat: format); self.live = live }
                catch { self.live = nil; if primary == .apple { recorder.stop(); return fail(.unavailable, gen) } }
            }
        } catch {
            recorder.stop(); recorder.releaseSession()
            return fail(.startFailed, gen)
        }
        guard gen == generation else { recorder.stop(); live?.cancel(); return }
        phase = .recording
        recordingStartedAt = Date()
        startMonitor(gen: gen, stats: stats)
        // Micro perdu pendant la préparation : jamais d'écoute muette, la prise s'arrête et le dit.
        if let reason = pendingInterruption { pendingInterruption = nil; notice = reason; stop() }
    }

    /// Surveille le micro pendant l'écoute : premier signal, puis plus aucun signal pendant `micSilenceAlertSeconds`.
    /// L'alerte est immédiate (jamais découverte à la fin de la dictée) et s'efface quand le son revient.
    private func startMonitor(gen: Int, stats: DictationTakeStats) {
        monitor?.cancel()
        let started = Date()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, gen == self.generation, self.phase == .recording else { return }
                if self.isPaused {
                    self.micWarning = nil
                    // Paused too long (call never ended, forgotten Pause): the take ends, audio and text kept.
                    if let since = self.pausedSince, Date().timeIntervalSince(since) >= self.maxPauseSeconds {
                        self.notice = "Paused for \(Int(self.maxPauseSeconds / 60)) minutes, dictation saved"
                        self.stop()
                        return
                    }
                    continue
                }
                let last = stats.lastSignal
                if last != nil, !self.micConfirmed { self.micConfirmed = true }
                let silentFor = Date().timeIntervalSince(last ?? started)
                let warn = silentFor > (last == nil ? 1.5 : self.micSilenceAlertSeconds)
                let message: String? = !warn ? nil : stats.buffers == 0
                    ? "Microphone isn\u{2019}t sending audio" : "Microphone isn\u{2019}t picking up anything"
                if message != self.micWarning { self.micWarning = message }
            }
        }
    }

    /// Pause demandée par l'utilisateur : le micro s'arrête, la dictée reste ouverte.
    public func pause() { guard phase == .recording, !isPaused else { return }; recorder?.pause() }
    /// Reprise après une pause (bouton, ou interruption que le système n'a pas levée).
    public func resume() { guard phase == .recording, isPaused else { return }; recorder?.resume() }

    // ── Flux ──

    private func receiveSamples(_ s: [Float], _ level: Float, gen: Int) {
        guard gen == generation, phase == .recording else { return }
        levels.removeFirst()
        levels.append(min(1, level * 12))
        if level > 0.015 { heard = true }
        guard engine != .apple else { return }
        for chunk in chunker.append(s) { enqueue(chunk, gen: gen) }
    }

    private func receivePreview(_ words: [TimedWord], _ lang: DictationLanguage, gen: Int) {
        guard gen == generation, phase != .idle else { return }
        preview = words
        if !words.isEmpty { heard = true }
        if engine == .apple { detectedLanguage = lang }
        publish(final: false)
    }

    private func publish(final: Bool) {
        var parts: [String] = []
        var until = 0.0
        var i = 0
        while let t = confirmed[i] { parts.append(t); until = chunkEnds[i] ?? until; i += 1 }
        let raw = engine == .apple ? TranscriptText.join(preview.map(\.text))
            : TranscriptText.display(confirmed: parts, preview: final ? [] : preview, confirmedUntil: until)
        text = raw
        onText?(raw, final)
    }

    /// Transcrit les segments un par un, dans l'ordre (le texte précédent sert de contexte).
    private func enqueue(_ chunk: AudioChunk, gen: Int) {
        chunkEnds[chunk.index] = chunk.end
        chunkStarts[chunk.index] = chunk.start
        let previous = queue
        let settings = self.settings
        queue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let text = await self.transcribe(chunk, settings: settings, gen: gen)
            guard gen == self.generation else { return }
            if text.isEmpty, settings.sends(chunk) { self.missedChunks += 1 }
            self.confirmed[chunk.index] = text
            self.publish(final: false)
        }
    }

    private func transcribe(_ chunk: AudioChunk, settings: DictationSettings, gen: Int) async -> String {
        let vocabulary = DictationBuiltinVocabulary.merged(settings.vocabulary)
        guard settings.sends(chunk) else { return "" }
        let wav = WAVCodec.encode(chunk.samples)
        var i = 0
        var prompt = ""
        while let t = confirmed[i], i < chunk.index { prompt += " " + t; i += 1 }
        let language = stickyLanguage ?? settings.language
        for kind in order where kind != .apple {
            guard let t = transcribers[kind] else { continue }
            do {
                let r = try await t.transcribe(wav: wav, language: language, vocabulary: vocabulary, prompt: prompt)
                guard gen == generation else { return "" }
                if kind != engine { notice = "\(engine?.label ?? "Engine") failed, used \(kind.label)" }
                // Langue retenue dès un segment assez long : évite qu'un mot anglais fasse basculer une dictée française.
                if settings.language == .auto, stickyLanguage == nil, chunk.duration >= 2.5,
                   let l = r.language ?? DictationLanguage.detect(r.text) { stickyLanguage = l; detectedLanguage = l }
                return TranscriptText.finish(r.text, language: stickyLanguage ?? settings.language, vocabulary: vocabulary, removeFillers: settings.removeFillers)
            } catch {
                continue
            }
        }
        // Repli sur l'appareil : mots Apple de ce segment, sinon transcription Apple du segment.
        guard gen == generation else { return "" }
        notice = "\(engine?.label ?? "Engine") unreachable, used Apple on this device"
        let words = TranscriptText.words(preview, from: chunk.start, to: chunk.end + 0.3)
        if !words.isEmpty { return TranscriptText.finish(words, language: language, vocabulary: vocabulary, removeFillers: settings.removeFillers) }
        if let r = try? await AppleFileTranscriber().transcribe(wav: wav, language: language, vocabulary: vocabulary, prompt: "") {
            return TranscriptText.finish(r.text, language: language, vocabulary: vocabulary, removeFillers: settings.removeFillers)
        }
        return ""
    }

    // ── Fin ──

    /// Arrête le micro et attend le texte final.
    public func stop() {
        guard phase == .recording || phase == .preparing else { return }
        let gen = generation
        if phase == .preparing { cancel(); return }
        phase = .finishing
        stopRequestedAt = Date()
        if let r = recorder { sourceName = r.name }
        recorder?.stop()
        stoppedSource = recorder
        recorder = nil
        isPaused = false; pausedSince = nil
        monitor?.cancel(); monitor = nil
        micWarning = nil
        // Audio complet sur le disque avant la transcription, qui peut être lente.
        writer?.close(state: .stopped)
        if engine != .apple, let last = chunker.flush() { enqueue(last, gen: gen) }
        let live = self.live
        let queue = self.queue
        Task {
            let liveResult = await live?.finish()
            guard gen == generation else { return }
            if let liveResult { preview = liveResult.words; if engine == .apple { detectedLanguage = liveResult.language } }
            // Le texte des segments ne doit pas faire attendre plus de 20 s : au-delà, aperçu Apple.
            let done = await withTaskGroup(of: Bool.self) { g -> Bool in
                g.addTask { await queue?.value; return true }
                g.addTask { try? await Task.sleep(for: .seconds(20)); return false }
                let first = await g.next() ?? false
                g.cancelAll()
                return first
            }
            guard gen == generation else { return }
            if !done { notice = "Transcription took too long, kept the live text" }
            finishUp(timedOut: !done)
        }
    }

    private func finishUp(timedOut: Bool) {
        let vocabulary = DictationBuiltinVocabulary.merged(settings.vocabulary)
        var final: String
        if engine == .apple || timedOut {
            final = TranscriptText.finish(TranscriptText.join(preview.map(\.text)), language: detectedLanguage ?? settings.language,
                                          vocabulary: vocabulary, removeFillers: settings.removeFillers)
            if timedOut, engine != .apple {
                var parts: [String] = []; var i = 0; var until = 0.0
                while let t = confirmed[i] { parts.append(t); until = chunkEnds[i] ?? until; i += 1 }
                final = TranscriptText.join(parts + [TranscriptText.words(preview, from: until)])
            }
        } else {
            var parts: [String] = []
            for i in confirmed.keys.sorted() { parts.append(confirmed[i] ?? "") }
            final = TranscriptText.join(parts)
        }
        // No engine gave text, but the live preview heard words: keep them rather than wipe what the
        // user saw in the field (issue #18). The audio stays in the journal for a better pass.
        let fromPreview = final.isEmpty && !preview.isEmpty
        if fromPreview {
            final = TranscriptText.finish(TranscriptText.join(preview.map(\.text)), language: detectedLanguage ?? settings.language,
                                          vocabulary: vocabulary, removeFillers: settings.removeFillers)
        }
        if let at = stopRequestedAt { lastLatencyMs = Int(Date().timeIntervalSince(at) * 1000) }
        lastMarkedText = final.isEmpty ? nil : markedText(serverPieces: engine != .apple && !timedOut && !fromPreview, vocabulary: vocabulary)
        text = final
        live = nil
        queue = nil
        phase = .idle
        let d = UserDefaults.standard
        if let l = detectedLanguage ?? stickyLanguage { d.set(l.rawValue, forKey: DictationPrefs.lastDetected) }
        if let ms = lastLatencyMs { d.set(ms, forKey: DictationPrefs.lastLatencyMs) }
        if let e = engine { d.set(e.rawValue, forKey: DictationPrefs.lastEngine) }
        if final.isEmpty {
            if !heard { error = .noSpeech } else if engine != .apple { error = .transcriptionFailed } else { error = .noSpeech }
        }
        // Journal : l'audio reste tant qu'aucun texte n'est confirmé dans un brouillon (Retry plus tard, Mac
        // revenu en ligne…). Un texte complet attend l'app (`lastTranscribedId`), qui retire la prise une fois
        // le texte inséré ; un texte partiel ou repris de l'aperçu garde l'audio pour un nouvel essai (issue #18).
        if let w = writer {
            let complete = !final.isEmpty && missedChunks == 0 && !fromPreview
            if final.isEmpty {
                let err = error?.rawValue
                w.journal.update(w.id) { $0.state = .failed; $0.attempts += 1; $0.lastError = err }
            } else if complete {
                w.journal.markTranscribed(w.id, text: final)
                lastTranscribedId = w.id
            } else {
                w.journal.update(w.id) { $0.state = .failed; $0.attempts += 1; $0.lastError = "partial"; $0.text = final }
            }
            writer = nil
        }
        let diag = "dictation take=\(takes) engine=\(engine?.rawValue ?? "none") source=\(sourceName) buffers=\(stats.buffers) "
            + "lastBufferMs=\(stats.lastBufferMs) "
            + "interruptions=\(stats.interruptions.isEmpty ? "none" : stats.interruptions.joined(separator: ",")) "
            + "maxLevel=\(String(format: "%.4f", stats.maxLevel)) heard=\(heard) words=\(preview.count) chars=\(final.count) "
            + "latencyMs=\(lastLatencyMs ?? -1) error=\(error?.rawValue ?? "none")"
        lastDiagnostics = diag
        if Self.diagnosticsEnabled { DictationLog.line(diag) }
        releaseAudio()
        onText?(final, true)
        onText = nil
    }

    /// The take's text with `[mm:ss]` markers: segments of the chosen engine with their start, or the live
    /// words grouped by 30 s window.
    private func markedText(serverPieces: Bool, vocabulary: [String]) -> String {
        if serverPieces {
            let pieces = confirmed.keys.sorted().map { TimedWord(text: confirmed[$0] ?? "", start: chunkStarts[$0] ?? 0, end: chunkEnds[$0] ?? 0) }
            return DictationTimestamps.annotate(pieces)
        }
        let language = detectedLanguage ?? settings.language, removeFillers = settings.removeFillers
        return DictationTimestamps.annotate(DictationTimestamps.windows(preview) {
            TranscriptText.finish($0, language: language, vocabulary: vocabulary, removeFillers: removeFillers)
        })
    }

    /// The text is final (or the take is gone): the audio session goes back to other apps and features.
    private func releaseAudio() {
        stoppedSource?.releaseSession(); stoppedSource = nil
        arbiter.release(lease); lease = nil
    }

    /// Abandonne la dictée sans garder de texte.
    public func cancel() {
        generation += 1
        isPaused = false; pausedSince = nil
        monitor?.cancel(); monitor = nil
        micWarning = nil
        // Annulation explicite : l'utilisateur jette la dictée, audio compris.
        if let w = writer { w.close(state: .stopped); w.journal.remove(w.id); writer = nil }
        recordingId = nil
        recorder?.stop(); recorder?.releaseSession(); recorder = nil
        releaseAudio()
        live?.cancel(); live = nil
        queue?.cancel(); queue = nil
        onText = nil
        text = ""
        phase = .idle
    }

    public func dismissError() { error = nil; notice = nil }

    /// Bascule FR / EN / Auto pendant l'écoute : vaut pour les segments suivants (Whisper, Mac, cloud)
    /// et pour la prochaine dictée.
    public func setLanguage(_ language: DictationLanguage) {
        UserDefaults.standard.set(language.rawValue, forKey: DictationPrefs.language)
        guard phase != .idle else { return }
        settings.language = language
        stickyLanguage = language == .auto ? nil : language
    }

    private func fail(_ e: DictationError, _ gen: Int) {
        guard gen == generation else { return }
        recorder?.stop(); recorder?.releaseSession(); recorder = nil
        releaseAudio()
        monitor?.cancel(); monitor = nil
        if let w = writer {
            w.close(state: .failed)
            if w.framesWritten == 0 { w.journal.remove(w.id) } else { w.journal.update(w.id) { $0.lastError = e.rawValue } }
            writer = nil
        }
        live?.cancel(); live = nil
        phase = .idle
        error = e
    }
}

/// Transcription d'une dictée du journal (récupération après un kill, un moteur en échec, le Mac hors ligne).
public enum DictationRecovery {
    public enum Failure: Error, Equatable { case noAudio, noSpeech, allEnginesFailed }

    /// Transcrit l'audio enregistré : moteur choisi puis replis, et Apple sur l'appareil en dernier recours.
    /// En cas d'échec, l'audio reste dans le journal (état `failed`) pour un nouvel essai.
    public static func transcribe(_ id: UUID, journal: DictationJournal, settings: DictationSettings,
                                  backends: DictationBackends) async throws -> String {
        let samples = journal.samples(id)
        guard !samples.isEmpty else { throw Failure.noAudio }
        var chunker = AudioChunker()
        var chunks = chunker.append(samples)
        if let last = chunker.flush() { chunks.append(last) }
        guard chunks.contains(where: settings.sends) else {
            journal.update(id) { $0.state = .failed; $0.attempts += 1; $0.lastError = "no-speech" }
            throw Failure.noSpeech
        }
        var env: EnvironmentVoiceStatus?
        if let client = backends.environment { env = await client.status(timeout: 3) }
        let deviceKey = CloudSpeechKeychain.key(settings.cloudProvider)
        let vaultKey = env?.cloud[settings.cloudProvider.rawValue] == true
        var engines: [any ChunkTranscriber] = []
        if let client = backends.environment, env != nil {
            if !backends.isMac { engines.append(EnvironmentTranscriber(client: client, kind: .mac, macEngine: settings.macEngine)) }
            if env?.localModel == true { engines.append(EnvironmentTranscriber(client: client, kind: .local)) }
        }
        if let deviceKey { engines.append(DirectCloudTranscriber(provider: settings.cloudProvider, model: settings.cloudModel, key: deviceKey)) }
        else if vaultKey, let client = backends.environment {
            engines.append(EnvironmentTranscriber(client: client, kind: .cloud, provider: settings.cloudProvider, model: settings.cloudModel))
        }
        // Le moteur préféré d'abord.
        engines.sort { a, _ in a.kind == settings.engine }
        engines.append(AppleFileTranscriber())
        let vocabulary = DictationBuiltinVocabulary.merged(settings.vocabulary)
        let language = journal.recording(id)?.language ?? settings.language
        var parts: [String] = []
        for chunk in chunks where settings.sends(chunk) {
            let wav = WAVCodec.encode(chunk.samples)
            var text: String?
            for e in engines {
                if let r = try? await e.transcribe(wav: wav, language: language, vocabulary: vocabulary, prompt: parts.joined(separator: " ")) {
                    text = TranscriptText.finish(r.text, language: r.language ?? language, vocabulary: vocabulary, removeFillers: settings.removeFillers)
                    break
                }
            }
            guard let text else {
                journal.update(id) { $0.state = .failed; $0.attempts += 1; $0.lastError = "transcription-failed" }
                throw Failure.allEnginesFailed
            }
            parts.append(text)
        }
        let final = TranscriptText.join(parts)
        guard !final.isEmpty else {
            journal.update(id) { $0.state = .failed; $0.attempts += 1; $0.lastError = "no-speech" }
            throw Failure.noSpeech
        }
        // The text is on disk before anyone delivers it: a kill now loses nothing (#19 G2).
        journal.markTranscribed(id, text: final)
        return final
    }
}

/// Sortie du diagnostic de dictée (console unifiée, catégorie `dictation`).
enum DictationLog {
    private static let log = Logger(subsystem: "com.ultra.fondation", category: "dictation")
    static func line(_ s: String) {
        log.notice("\(s, privacy: .public)")
        #if DEBUG
        print(s)
        #endif
    }
}
