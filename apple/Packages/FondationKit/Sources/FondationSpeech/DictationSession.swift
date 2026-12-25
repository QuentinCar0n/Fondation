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
    /// Engines that work on segments, best first (tests). Nil: the ones the settings and the Mac allow.
    var segmentEngines: [any ChunkTranscriber]?
    /// Last resort for a segment that no other engine transcribed.
    var deviceTranscriber: any ChunkTranscriber = AppleFileTranscriber()
    /// Stands in for Apple live (tests). Nil: the recognizer of the system.
    var liveEngine: (@Sendable (@escaping AppleLiveTranscriber.Update) throws -> any LiveImpl)?
    /// Runs once the microphone is open and before the take counts as recording (tests).
    var whilePreparing: (@Sendable () async -> Void)?
    /// Writes the audio of the journal. A test can fill the disk.
    var writeAudio: DictationAudioWriter.Write = DictationAudioWriter.toDisk

    static var live: DictationHardware {
        #if DEBUG
        if let sound = DictationBenchSound.asked { return DictationBenchSound.hardware(sound) }
        #endif
        return DictationHardware(makeSource: { DictationRecorder() },
                                 microphoneAllowed: { await DictationPermission.microphone() },
                                 speechAuthorized: { await AppleSpeech.authorize() })
    }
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

/// Audio received and not yet cut in segments. Filled on the audio thread together with the journal, so
/// the segments and the journal hold exactly the same audio, first and last buffers included (#18).
final class DictationInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var closed = false
    private let writer: DictationAudioWriter?
    init(writer: DictationAudioWriter?) { self.writer = writer }

    func append(_ s: [Float]) {
        lock.withLock {
            guard !closed else { return }
            samples += s
            writer?.append(s)
        }
    }

    /// The audio that waits. `closing`: the microphone is stopped, nothing more comes in.
    func take(closing: Bool = false) -> [Float] {
        lock.withLock {
            if closing { closed = true }
            defer { samples = [] }
            return samples
        }
    }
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
    /// Start of the current pause, or last tap on Resume (Live Activity clock frozen, auto end after `maxPauseSeconds`).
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
    @ObservationIgnored public var maxPauseSeconds: Double = DictationPauseLimit.seconds
    /// Clock of the pauses (tests move it).
    @ObservationIgnored var now: () -> Date = { Date() }
    public var isRecording: Bool { phase == .recording }
    public var isBusy: Bool { phase == .preparing || phase == .finishing }

    /// What the person has to know while the take goes on, the most serious first. Nil: nothing. A lost connection
    /// stays until it has been back for a few seconds, so nothing flashes when it comes and goes (#18).
    public private(set) var trouble: DictationTrouble?
    /// The take that has just ended only misses the connection: true until the app has read it in the journal
    /// (`endIsRead`), so the line above the field does not blink in between (#18).
    public private(set) var endedWaiting = false
    /// The full sentence of `trouble`: the line above the field is on screen exactly when this is not nil.
    public var connectionMessage: String? { trouble?.message }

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
    /// What became of each segment. Nil: still waiting for its text.
    @ObservationIgnored private var outcomes: [Int: SegmentOutcome] = [:]
    /// Segments without speech, never sent to an engine.
    @ObservationIgnored private var unsent: Set<Int> = []
    /// Segments that an engine answered with an error, or that no engine of the Mac can take.
    @ObservationIgnored private var refused: Set<Int> = []
    /// Audio of the segments no engine transcribed, when it is not in the journal (none, or the disk is full).
    @ObservationIgnored private var failedAudio: [Int: [Float]] = [:]
    /// Apple on this device can be asked for a segment: speech recognition is allowed, and its model is not still on its way.
    @ObservationIgnored private var appleUsable = false
    /// Causes of `trouble`.
    @ObservationIgnored private var storageTrouble: DictationTrouble?
    @ObservationIgnored private var connectionLost = false
    @ObservationIgnored private var noEngine = false
    /// Audio that nobody transcribed is in no file: its words are gone, and the end of the take says so.
    @ObservationIgnored private var wordsLost = false
    @ObservationIgnored private var inbox: DictationInbox?
    /// Stop asked while the engine gets ready, with the microphone already open: done as soon as it is.
    @ObservationIgnored private var stopWhenReady = false
    /// Nobody asked for the stop: the notice of the take says why it ended.
    @ObservationIgnored private var endedByItself = false
    @ObservationIgnored private var steadyConnection: Task<Void, Never>?
    /// Time without a new loss before the connection message goes (s): it never flashes.
    @ObservationIgnored var connectionSteadySeconds: Double = 3
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var onText: ((String, Bool) -> Void)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var heard = false
    /// A stretch with speech went by, whatever the engine.
    @ObservationIgnored private var spoke = false
    @ObservationIgnored private var stickyLanguage: DictationLanguage?
    @ObservationIgnored private var stopRequestedAt: Date?
    /// Longest wait for the segments after the stop (s): the text found so far is then handed over.
    @ObservationIgnored var finishTimeout: Double = 20

    /// How a segment got its text, or why it has none.
    private enum SegmentOutcome {
        /// An engine gave text.
        case engine
        /// No engine answered: the live words of Apple stand in, or Apple on the file.
        case preview, device
        /// An engine answered with no words.
        case silent
        /// No answer at all: to try again.
        case failed
        case notSent
    }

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
        error = nil; notice = nil; endedWaiting = false; text = ""; preview = []; confirmed = [:]; chunkEnds = [:]; chunkStarts = [:]; heard = false
        outcomes = [:]; unsent = []; refused = []; failedAudio = [:]; inbox = nil; stopWhenReady = false; clearTrouble()
        spoke = false; wordsLost = false; endedByItself = false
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
        let found = await DictationEngines.find(settings, backends, apple: appleAuthorized, timeout: 1.5)
        guard gen == generation else { return }
        // Nothing can transcribe now, but the chosen engine can come back: the take records for it, and its audio
        // waits in the journal (#18). When Apple is the chosen one, only its permission helps.
        let waits = found.order.isEmpty && settings.engine != .apple && journal != nil && hardware.segmentEngines == nil
        order = waits ? [settings.engine] : found.order
        guard let primary = hardware.segmentEngines?.first?.kind ?? order.first else { return fail(.unavailable, gen) }
        engine = primary
        appleUsable = appleAuthorized
        // Whisper du Mac : chargement du modèle pendant que l'on parle.
        if let client = backends.environment, order.contains(.local) || (primary == .mac && settings.macEngine == "whisper") {
            Task.detached { await client.prepare() }
        }
        if primary != settings.engine { notice = "\(settings.engine.label) unavailable, using \(primary.label)" }

        transcribers = found.transcribers
        if let fakes = hardware.segmentEngines, let first = fakes.first {
            transcribers = Dictionary(fakes.map { ($0.kind, $0) }, uniquingKeysWith: { a, _ in a })
            order = fakes.map(\.kind)
            engine = first.kind
        }

        let recorder = hardware.makeSource()
        // Journal : ouvert avant le micro, l'audio est écrit dès le premier tampon (même pendant la préparation).
        var writer: DictationAudioWriter?
        if let journal {
            let rec = DictationRecording(originKey: originKey, originLabel: originLabel, language: settings.language)
            do {
                writer = try DictationAudioWriter(journal: journal, recording: rec, write: hardware.writeAudio, onFailure: { [weak self] error in
                    let full = error.isDiskFull
                    Task { @MainActor in self?.audioNotSaved(diskFull: full, gen: gen) }
                })
            } catch {
                notice = "Couldn\u{2019}t save audio to disk"
                audioNotSaved(diskFull: error.isDiskFull, gen: gen)
            }
            self.writer = writer
            recordingId = writer?.id
        }
        if waits { if found.status == nil { connectionLost = true } else { noEngine = true } }
        updateTrouble()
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
            live?.replacement = hardware.liveEngine
        }
        recorder.onInterrupted = { [weak self] reason in
            stats.interrupted(reason)
            Task { @MainActor in
                guard let self, self.generation == gen else { return }
                switch self.phase {
                case .recording: self.end(reason)
                case .preparing: self.pendingInterruption = reason
                default: break
                }
            }
        }
        recorder.onPause = { [weak self] paused, reason in
            Task { @MainActor in
                guard let self, self.generation == gen, self.phase == .recording || self.phase == .preparing else { return }
                if paused, !self.isPaused {
                    self.pausedSince = self.now()
                    self.writer?.markPause() // a new audio part after each pause (#19)
                } else if !paused, let since = self.pausedSince {
                    self.pausedTotal += self.now().timeIntervalSince(since)
                    self.pausedSince = nil
                }
                self.isPaused = paused
                // The last sounds would stay on the meter until the take goes on.
                if paused { self.levels = Array(repeating: 0, count: self.levels.count) }
                self.notice = reason
            }
        }
        if lease == nil { lease = arbiter.acquireDictation() }
        let inbox = DictationInbox(writer: writer)
        self.inbox = inbox
        do {
            let liveRef = live
            let format = try recorder.start(buffers: { buf in stats.buffer(); liveRef?.append(buf) }, samples: { [weak self] s, level in
                stats.level(level)
                inbox.append(s)
                Task { @MainActor in self?.receiveSamples(level, gen: gen) }
            })
            self.recorder = recorder
            sourceName = recorder.name
            await hardware.whilePreparing?()
            if let live {
                do {
                    try await live.start(inputFormat: format)
                    if gen == generation, phase == .preparing { self.live = live }
                } catch {
                    if primary == .apple {
                        // No language model and no Internet: the take goes on without live words, its audio waits in
                        // the journal. Without a journal nothing could ever come of it.
                        guard writer != nil else { recorder.stop(); return fail(.unavailable, gen) }
                        if gen == generation, order == [.apple] { noEngine = true; updateTrouble() }
                    }
                }
            }
        } catch {
            recorder.stop(); recorder.releaseSession()
            return fail(.startFailed, gen)
        }
        // Cancelled, or stopped without waiting for the engine (`endPreparing`).
        guard gen == generation, phase == .preparing else { recorder.stop(); live?.cancel(); return }
        phase = .recording
        recordingStartedAt = Date()
        startMonitor(gen: gen, stats: stats)
        // Micro perdu pendant la préparation : jamais d'écoute muette, la prise s'arrête et le dit.
        if let reason = pendingInterruption { pendingInterruption = nil; end(reason) }
        else if stopWhenReady { stop() }
    }

    /// Surveille le micro pendant l'écoute : premier signal, puis plus aucun signal pendant `micSilenceAlertSeconds`.
    /// L'alerte est immédiate (jamais découverte à la fin de la dictée) et s'efface quand le son revient.
    private func startMonitor(gen: Int, stats: DictationTakeStats) {
        monitor?.cancel()
        let started = Date()
        monitor = Task { [weak self] in
            var limit = DictationPauseLimit()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, gen == self.generation, self.phase == .recording else { return }
                if self.isPaused {
                    self.micWarning = nil
                    // Paused too long (call never ended, forgotten Pause): the take ends, audio and text kept.
                    if let since = self.pausedSince, limit.isOver(since: since, limit: self.maxPauseSeconds, now: self.now()) {
                        self.end("Paused for \(Int(self.maxPauseSeconds / 60)) minutes, dictation "
                            + (self.storageTrouble == nil ? "saved" : "stopped"))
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
    public func resume() {
        guard let source = sourceToResume() else { return }
        Task { _ = await source.resume() }
    }

    /// Same as `resume()`, and waits for the microphone. False when the system refused it, the take then stays
    /// paused with its audio, or when no take is recording. For a caller that must say it (Live Activity, Siri).
    public func resumeAndWait() async -> Bool {
        guard let source = sourceToResume() else { return phase == .recording }
        let open = await source.resume()
        return open && phase == .recording
    }

    /// Nil when nothing is paused. The limit of the pause counts again from this tap: the microphone answers
    /// later, or refuses, and the take must not end in between (#19). The clock on screen does not move.
    private func sourceToResume() -> (any DictationAudioSource)? {
        guard phase == .recording, isPaused, let recorder else { return nil }
        if let since = pausedSince {
            let tap = now()
            pausedTotal += tap.timeIntervalSince(since)
            pausedSince = tap
        }
        return recorder
    }

    // ── Flux ──

    private func receiveSamples(_ level: Float, gen: Int) {
        guard gen == generation, phase == .recording || phase == .preparing else { return }
        levels.removeFirst()
        levels.append(isPaused ? 0 : min(1, level * 12)) // a late buffer does not move the flat meter of a pause
        if level > 0.015 { heard = true }
        cutSegments(inbox?.take() ?? [], gen: gen)
    }

    /// Cuts the audio received since the last call. The segments go to the engine, except with Apple, which hears
    /// the audio live. `last`: the microphone is closed, what is left is a segment too.
    private func cutSegments(_ samples: [Float], last: Bool = false, gen: Int) {
        var chunks = chunker.append(samples)
        if last, let rest = chunker.flush() { chunks.append(rest) }
        if chunks.contains(where: \.hasSpeech) { spoke = true }
        if engine != .apple { for chunk in chunks { enqueue(chunk, gen: gen) } }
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
        while confirmed[i] != nil { parts.append(segmentText(i)); until = chunkEnds[i] ?? until; i += 1 }
        let raw = engine == .apple ? TranscriptText.join(preview.map(\.text) + parts)
            : TranscriptText.display(confirmed: parts, preview: final ? [] : preview, confirmedUntil: until)
        text = raw
        onText?(raw, final)
    }

    /// Text of a segment: from an engine, else the live words heard in that stretch. Those are read again
    /// each time, because the last words of a stretch can arrive after the engines gave up.
    private func segmentText(_ i: Int, live: Bool = false) -> String {
        let text = confirmed[i] ?? ""
        switch outcomes[i] {
        case .engine, .device: return text
        case _ where engine == .apple: return text // these start where its live words end (`enqueueUnheard`)
        case .preview, .silent, .failed, .notSent, nil:
            let last = chunkEnds[i + 1] == nil && phase == .finishing
            // Too quiet to be sent: only its live words can say what it holds.
            let placed = outcomes[i] == .notSent && !live
                ? TranscriptText.quiet(preview, until: chunkEnds[i] ?? 0, next: outcomes[i + 1] == .engine ? confirmed[i + 1] : nil) : preview
            let words = TranscriptText.words(placed, from: chunkStarts[i] ?? 0, to: last ? .infinity : chunkEnds[i] ?? 0)
            guard !words.isEmpty else { return text }
            return TranscriptText.finish(words, language: stickyLanguage ?? settings.language,
                                         vocabulary: DictationBuiltinVocabulary.merged(settings.vocabulary), removeFillers: settings.removeFillers)
        }
    }

    /// Transcrit les segments un par un, dans l'ordre (le texte précédent sert de contexte).
    private func enqueue(_ chunk: AudioChunk, gen: Int) {
        chunkEnds[chunk.index] = chunk.end
        chunkStarts[chunk.index] = chunk.start
        let previous = queue
        let settings = self.settings
        if !settings.sends(chunk) { unsent.insert(chunk.index) }
        queue = Task { [weak self] in
            await previous?.value
            guard let self, gen == self.generation else { return }
            await self.process(chunk, settings: settings, gen: gen)
            // An engine answers again: the segments it missed go back to it now.
            if gen == self.generation, self.outcomes[chunk.index] == .engine { await self.retryFailed(gen: gen) }
        }
    }

    private func process(_ chunk: AudioChunk, settings: DictationSettings, gen: Int) async {
        let (text, outcome) = await transcribe(chunk, settings: settings, gen: gen)
        let kept = outcome == .failed ? await isSaved(until: chunk.end) : true
        guard gen == generation else { return }
        confirmed[chunk.index] = text
        outcomes[chunk.index] = outcome
        failedAudio[chunk.index] = kept ? nil : chunk.samples
        publish(final: false)
    }

    /// The journal has the audio up to `end` (s). Not so without a journal, and after the disk refused a write.
    private func isSaved(until end: Double) async -> Bool {
        guard let w = writer else { return false }
        return await Task.detached { w.framesWritten >= Int((end * Double(dictationSampleRate)).rounded()) }.value
    }

    /// Sends the segments no engine transcribed again, in order, and stops at the first new failure.
    private func retryFailed(gen: Int) async {
        for i in outcomes.keys.sorted() where outcomes[i] == .failed {
            guard let start = chunkStarts[i], let end = chunkEnds[i] else { continue }
            var samples = failedAudio[i] ?? []
            if samples.isEmpty, let w = writer {
                samples = await Task.detached { w.flush(); return w.journal.samples(w.id, from: start, to: end) }.value
            }
            guard gen == generation, !samples.isEmpty else { return }
            await process(AudioChunk(index: i, start: start, end: end, samples: samples, hasSpeech: true), settings: settings, gen: gen)
            guard gen == generation, outcomes[i] != .failed else { return }
        }
    }

    private func enqueueRetry(gen: Int) {
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            guard let self, gen == self.generation else { return }
            // The very last segment has just failed: the connection is still down, no use to insist.
            guard let last = self.outcomes.filter({ $0.value != .notSent }).keys.max(),
                  self.outcomes[last] != .failed || self.chunkEnds[last + 1] != nil else { return }
            await self.retryFailed(gen: gen)
        }
    }

    // ── Connection ──

    /// The app says when the connection to the Mac changes. A loss shows `connectionMessage`; the return
    /// sends the missed segments again. Without effect when the take does not need the Mac.
    /// `environment`: the Mac that is back, for a take that began without it.
    public func connectionChanged(_ connected: Bool, environment: EnvironmentSpeechClient? = nil) {
        guard phase == .recording || phase == .preparing, let engine, engine != .apple,
              !(transcribers[engine] is DirectCloudTranscriber) else { return }
        if connected, transcribers[engine] == nil {
            // Nobody to send the segments to: the audio still waits, and the line still says so.
            guard let environment else { return }
            transcribers = DictationEngines.makeTranscribers(settings, environment: environment, deviceKey: nil)
        }
        noteConnection(connected)
        if connected, outcomes.values.contains(.failed) {
            let gen = generation, previous = queue
            queue = Task { [weak self] in
                await previous?.value
                guard let self, gen == self.generation else { return }
                await self.retryFailed(gen: gen)
            }
        }
    }

    private func noteConnection(_ ok: Bool) {
        if !ok {
            steadyConnection?.cancel(); steadyConnection = nil
            connectionLost = true
            updateTrouble()
        } else if connectionLost, steadyConnection == nil {
            let delay = connectionSteadySeconds
            steadyConnection = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.steadyConnection = nil
                self.connectionLost = false
                self.updateTrouble()
            }
        }
    }

    /// The disk refused the audio, at the start or in the middle of the take. The take goes on, because its words can
    /// still come, and the line says it until the end: the audio of the journal stops there for good.
    private func audioNotSaved(diskFull: Bool, gen: Int) {
        guard gen == generation, phase != .idle else { return }
        storageTrouble = .storage(full: diskFull)
        updateTrouble()
    }

    /// One line for all of them, the most serious cause first. "No engine" stays true when the connection drops too.
    private func updateTrouble() {
        var now = storageTrouble
        if now == nil, noEngine { now = .engine }
        if now == nil, connectionLost { now = .connection(saved: writer != nil) }
        if trouble != now { trouble = now }
    }

    private func clearTrouble() {
        steadyConnection?.cancel(); steadyConnection = nil
        storageTrouble = nil; connectionLost = false; noEngine = false
        updateTrouble()
    }

    private func transcribe(_ chunk: AudioChunk, settings: DictationSettings, gen: Int) async -> (String, SegmentOutcome) {
        let vocabulary = DictationBuiltinVocabulary.merged(settings.vocabulary)
        guard settings.sends(chunk) else { return ("", .notSent) }
        refused.remove(chunk.index)
        let wav = WAVCodec.encode(chunk.samples)
        var i = 0
        var prompt = ""
        while let t = confirmed[i], i < chunk.index { prompt += " " + t; i += 1 }
        let language = stickyLanguage ?? settings.language
        // Apple was chosen and its live recognition stopped before this segment: it reads the audio first. No
        // words found is its answer.
        if engine == .apple, appleUsable,
           let r = try? await hardware.deviceTranscriber.transcribe(wav: wav, language: language, vocabulary: vocabulary, prompt: prompt) {
            guard gen == generation else { return ("", .failed) }
            let text = TranscriptText.finish(r, language: r.language ?? language, vocabulary: vocabulary, removeFillers: settings.removeFillers)
            return (text, text.isEmpty ? .silent : .device)
        }
        var lost = false, answered = false
        for kind in order where kind != .apple {
            guard let t = transcribers[kind] else { continue }
            answered = true
            do {
                let r = try await t.transcribe(wav: wav, language: language, vocabulary: vocabulary, prompt: prompt)
                guard gen == generation else { return ("", .failed) }
                noteConnection(true)
                if noEngine { noEngine = false; updateTrouble() }
                if kind != engine { notice = "\(engine?.label ?? "Engine") failed, used \(kind.label)" }
                // Langue retenue dès un segment assez long : évite qu'un mot anglais fasse basculer une dictée française.
                if settings.language == .auto, stickyLanguage == nil, chunk.duration >= 2.5,
                   let l = r.language ?? DictationLanguage.detect(r.text) { stickyLanguage = l; detectedLanguage = l }
                let text = TranscriptText.finish(r, live: TranscriptText.words(preview, from: chunk.start, to: chunk.end),
                                                 language: stickyLanguage ?? settings.language, vocabulary: vocabulary, removeFillers: settings.removeFillers)
                return (text, text.isEmpty ? .silent : .engine)
            } catch {
                lost = lost || error.isLostConnection
                continue
            }
        }
        // Repli sur l'appareil : mots Apple de ce segment, sinon transcription Apple du segment.
        guard gen == generation, engine != .apple else { return ("", .failed) }
        // An engine answered with an error, or the Mac has none: not a connection to wait for.
        if !lost, answered || noEngine { refused.insert(chunk.index) }
        if lost { noteConnection(false) }
        // Apple live stopped inside the segment: its words are only the beginning.
        let cut = live?.stoppedAt.map { $0 < chunk.end } ?? false
        let words = cut ? "" : TranscriptText.words(preview, from: chunk.start, to: chunk.end)
        var found = TranscriptText.finish(words, language: language, vocabulary: vocabulary, removeFillers: settings.removeFillers)
        var outcome = SegmentOutcome.preview
        if found.isEmpty, appleUsable,
           let r = try? await hardware.deviceTranscriber.transcribe(wav: wav, language: language, vocabulary: vocabulary, prompt: "") {
            found = TranscriptText.finish(r, language: language, vocabulary: vocabulary, removeFillers: settings.removeFillers)
            outcome = .device
        }
        guard gen == generation, !found.isEmpty else { return ("", .failed) }
        notice = "\(engine?.label ?? "Engine") unreachable, used Apple on this device"
        return (found, outcome)
    }

    // ── Fin ──

    /// Arrête le micro et attend le texte final. While the take is still preparing: the microphone closes at
    /// once and the audio it caught is transcribed as soon as the engine is ready (#18). Only a stop before
    /// the microphone opened, with nothing recorded, drops the take.
    public func stop() {
        guard phase == .recording || phase == .preparing else { return }
        let gen = generation
        if phase == .preparing {
            guard let recorder else { cancel(); return }
            guard !stopWhenReady else { return }
            stopWhenReady = true
            recorder.stop()
            let limit = finishTimeout
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(limit))
                self?.endPreparing(gen: gen)
            }
            return
        }
        phase = .finishing
        stopRequestedAt = Date()
        if let r = recorder { sourceName = r.name }
        recorder?.stop()
        stoppedSource = recorder
        recorder = nil
        isPaused = false; pausedSince = nil
        monitor?.cancel(); monitor = nil
        micWarning = nil
        // The last buffers, received but not cut yet.
        let rest = inbox?.take(closing: true) ?? []
        inbox = nil
        if AudioChunker.rms(rest[...]) > 0.015 { heard = true }
        // Audio complet sur le disque avant la transcription, qui peut être lente.
        writer?.close(state: .stopped)
        cutSegments(rest, last: true, gen: gen)
        if engine != .apple { enqueueRetry(gen: gen) }
        let live = self.live
        Task {
            let liveResult = await live?.finish()
            guard gen == generation else { return }
            if let liveResult { preview = liveResult.words; if engine == .apple { detectedLanguage = liveResult.language } }
            // Apple, the chosen engine, never got ready: it heard nothing of the take.
            let stopped: Double? = live == nil && engine == .apple ? 0 : live?.stoppedAt
            if let at = stopped {
                stats.interrupted("live stopped at \(Int(at)) s")
                if engine == .apple { await enqueueUnheard(after: at, gen: gen) }
                guard gen == generation else { return }
            }
            let queue = self.queue
            // Le texte des segments ne doit pas faire attendre plus de 20 s : au-delà, aperçu Apple. A task
            // group would wait for the hanging request anyway: the first of the two answers wins here.
            let timeout = finishTimeout
            let (first, answer) = AsyncStream<Bool>.makeStream()
            let segments = Task { await queue?.value; answer.yield(true) }
            let clock = Task { try? await Task.sleep(for: .seconds(timeout)); answer.yield(false) }
            var answers = first.makeAsyncIterator()
            let done = await answers.next() ?? false
            segments.cancel(); clock.cancel()
            guard gen == generation else { return }
            if !done { notice = "Transcription took too long, kept the live text" }
            finishUp(timedOut: !done)
        }
    }

    /// The take ends by itself: microphone lost, or a pause that lasts too long.
    private func end(_ reason: String) {
        notice = reason
        endedByItself = true
        stop()
    }

    /// Apple live, the chosen engine, stopped before the end of the take: its words are not the whole text (#18).
    /// The audio after its last word goes through `retryFailed`, read from the journal like the segments a lost
    /// connection leaves. What still has no text then stays a missing piece, with its audio.
    private func enqueueUnheard(after start: Double, gen: Int) async {
        guard heard || spoke else { return }
        guard let w = writer else { wordsLost = true; return }
        if w.hasFailed { wordsLost = true } // the audio it misses was heard by nobody
        let pieces = await Task.detached { w.journal.unheard(w.id, after: start) }.value
        guard gen == generation, !pieces.isEmpty else { return }
        for (i, p) in pieces.enumerated() { chunkStarts[i] = p.start; chunkEnds[i] = p.end; outcomes[i] = .failed }
        queue = Task { [weak self] in await self?.retryFailed(gen: gen) }
    }

    /// The live engine is still not ready long after the stop (model download on a bad network): the take
    /// ends without it, its audio is kept.
    private func endPreparing(gen: Int) {
        guard gen == generation, phase == .preparing, stopWhenReady else { return }
        if engine == .apple {
            guard writer != nil else { fail(.unavailable, gen); return }
            appleUsable = false // a segment would wait for the same model
        }
        phase = .recording
        recordingStartedAt = recordingStartedAt ?? Date()
        stop()
    }

    private func finishUp(timedOut: Bool) {
        let vocabulary = DictationBuiltinVocabulary.merged(settings.vocabulary)
        let segments = chunkEnds.keys.sorted()
        var pieces = segments.flatMap { i -> [DictationPiece] in
            let text = segmentText(i)
            let state: DictationPiece.State = !text.isEmpty || unsent.contains(i) ? .done : outcomes[i] == .silent ? .silent : .missing
            var piece = DictationPiece(start: chunkStarts[i] ?? 0, end: chunkEnds[i] ?? 0, text: text, state: state, handedOver: !text.isEmpty)
            let rest = unheardRest(of: piece, segment: i)
            if let first = rest.first { piece.end = first.start }
            return [piece] + rest
        }
        // Segments of a take with Apple: what its live recognition did not hear, after its words.
        let unheard = engine == .apple ? pieces : []
        var final: String
        if engine == .apple {
            final = TranscriptText.finish(TranscriptText.join(preview.map(\.text)), language: detectedLanguage ?? settings.language,
                                          vocabulary: vocabulary, removeFillers: settings.removeFillers)
            if let first = unheard.first {
                if !final.isEmpty {
                    pieces.insert(DictationPiece(start: 0, end: first.start, text: final, state: .done, handedOver: true), at: 0)
                }
                final = TranscriptText.join(pieces.map(\.text))
            }
        } else {
            final = TranscriptText.join(pieces.map(\.text))
        }
        // No engine gave text, but the live preview heard words, in stretches too quiet to be sent: keep
        // them rather than wipe what the user saw in the field (issue #18).
        let fromPreview = final.isEmpty && !preview.isEmpty
        if fromPreview {
            final = TranscriptText.finish(TranscriptText.join(preview.map(\.text)), language: detectedLanguage ?? settings.language,
                                          vocabulary: vocabulary, removeFillers: settings.removeFillers)
            // Without any text no segment was split above: one piece each.
            for (n, i) in segments.enumerated() {
                pieces[n].text = segmentText(i, live: true)
                pieces[n].handedOver = !pieces[n].text.isEmpty
            }
        }
        if let at = stopRequestedAt { lastLatencyMs = Int(Date().timeIntervalSince(at) * 1000) }
        let fromLive = engine == .apple || fromPreview
        lastMarkedText = final.isEmpty ? nil : markedText(live: fromLive, fromLive ? unheard : pieces, vocabulary: vocabulary)
        text = final
        live = nil
        queue = nil
        let missing = pieces.contains { $0.state == .missing }
        let kept = Double(writer?.framesWritten ?? 0) / Double(dictationSampleRate)
        let waits = missing && kept > DictationRecording.minSeconds && engine != .apple && !segments.contains { refused.contains($0) && outcomes[$0] == .failed }
        endedWaiting = waits
        phase = .idle
        generation += 1 // a late answer never touches this take again
        clearTrouble()
        failedAudio = [:]
        let d = UserDefaults.standard
        if let l = detectedLanguage ?? stickyLanguage { d.set(l.rawValue, forKey: DictationPrefs.lastDetected) }
        if let ms = lastLatencyMs { d.set(ms, forKey: DictationPrefs.lastLatencyMs) }
        if let e = engine { d.set(e.rawValue, forKey: DictationPrefs.lastEngine) }
        let unanswered = pieces.contains { $0.state == .missing }
        if final.isEmpty { error = unanswered || (spoke && engine != .apple) ? .transcriptionFailed : .noSpeech }
        // The disk refused the end of the audio: what nobody transcribed there is lost.
        if let w = writer, w.hasFailed, pieces.cut(at: Double(w.framesWritten) / Double(dictationSampleRate)) { wordsLost = true }
        // Journal : l'audio reste tant qu'aucun texte n'est confirmé dans un brouillon (Retry plus tard, Mac
        // revenu en ligne…). Un texte complet attend l'app (`lastTranscribedId`), qui retire la prise une fois
        // le texte inséré ; un texte partiel garde l'audio et la liste de ses segments pour un nouvel essai (issue #18).
        let complete = !final.isEmpty && !pieces.contains { $0.state != .done }
        if wordsLost || (writer == nil && missing && !final.isEmpty) {
            notice = "Some words could not be transcribed"
        } else if writer != nil, missing, !final.isEmpty {
            notice = "Part of the audio is not transcribed yet, it is saved"
        } else if writer != nil, missing, timedOut || !endedByItself { // a take that ended by itself keeps its reason
            notice = "The audio is not transcribed yet, it is saved"
        }
        if let w = writer {
            if final.isEmpty, w.hasFailed, w.framesWritten == 0 {
                w.journal.remove(w.id) // no audio for a retry
            } else if final.isEmpty {
                let err = error?.rawValue
                let silent = !spoke && !unanswered && !preview.contains { $0.text.contains { $0.isLetter || $0.isNumber } }
                w.journal.update(w.id) {
                    $0.state = .failed; $0.attempts += 1; $0.lastError = err
                    if missing { $0.pieces = pieces }
                    $0.waits = waits
                    if silent { $0.silent = true }
                }
            } else if complete {
                w.journal.markTranscribed(w.id, text: final)
                lastTranscribedId = w.id
            } else {
                w.journal.update(w.id) { $0.state = .failed; $0.attempts += 1; $0.lastError = "partial"; $0.text = final
                    $0.pieces = pieces; $0.waits = waits; $0.handedBy = DictationProcess.id }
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

    /// What Apple live did not hear of a segment it stood in for, when it stopped inside it: its words are there,
    /// the rest is still to transcribe.
    private func unheardRest(of piece: DictationPiece, segment i: Int) -> [DictationPiece] {
        guard engine != .apple, !piece.text.isEmpty, outcomes[i] == .preview || outcomes[i] == .failed || outcomes[i] == nil,
              let stop = live?.stoppedAt, stop < piece.end else { return [] }
        guard let w = writer else { wordsLost = true; return [] }
        if w.hasFailed, Double(w.framesWritten) / Double(dictationSampleRate) < piece.end { wordsLost = true }
        return w.journal.unheard(w.id, after: max(stop, piece.start), before: piece.end)
    }

    /// The take's text with `[mm:ss]` markers: the live words grouped by 30 s window (`live`), and the segments
    /// with their start.
    private func markedText(live: Bool, _ pieces: [DictationPiece], vocabulary: [String]) -> String {
        let language = detectedLanguage ?? settings.language, removeFillers = settings.removeFillers
        let words = DictationTimestamps.windows(live ? preview : []) {
            TranscriptText.finish($0, language: language, vocabulary: vocabulary, removeFillers: removeFillers)
        }
        return DictationTimestamps.annotate(words + pieces.map { TimedWord(text: $0.text, start: $0.start, end: $0.end) })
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
        inbox = nil; stopWhenReady = false; failedAudio = [:]
        clearTrouble()
        onText = nil
        text = ""
        phase = .idle
    }

    public func dismissError() { error = nil; notice = nil }

    /// The app has read the journal again: from now on, the take itself says whether it waits.
    public func endIsRead() { if phase == .idle, endedWaiting { endedWaiting = false } }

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
        stopWhenReady = false
        clearTrouble()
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

    /// Transcrit l'audio enregistré : mêmes moteurs qu'une prise en direct, dans le même ordre (`DictationEngines`).
    /// En cas d'échec, l'audio reste dans le journal (état `failed`) pour un nouvel essai.
    /// Gives the words the draft does not have yet: the whole text, or only the segments that were missing
    /// when the rest is already in the draft. `DictationMerge.insert` puts them at their place.
    public static func transcribe(_ id: UUID, journal: DictationJournal, settings: DictationSettings,
                                  backends: DictationBackends) async throws -> String {
        // Engines that can be reached now, best first.
        let found = await DictationEngines.find(settings, backends, apple: !AppleSpeech.refused, timeout: 3)
        return try await transcribe(id, journal: journal, settings: settings, away: settings.engine != .apple && found.status == nil,
                                    engines: { found.inOrder })
    }

    /// `away`: with no engine at all, the Mac did not answer. Else it answered that it has none.
    static func transcribe(_ id: UUID, journal: DictationJournal, settings: DictationSettings, away: Bool = true,
                           engines: @Sendable () async -> [any ChunkTranscriber]) async throws -> String {
        guard let recording = journal.recording(id) else { throw Failure.noAudio }
        // Segments still to transcribe: the ones the take or an earlier retry left, else the whole take.
        var pieces = recording.pieces ?? []
        if pieces.isEmpty {
            let samples = journal.samples(id)
            guard !samples.isEmpty else { throw Failure.noAudio }
            var chunker = AudioChunker()
            var chunks = chunker.append(samples)
            if let last = chunker.flush() { chunks.append(last) }
            pieces = chunks.map { DictationPiece(start: $0.start, end: $0.end, state: settings.sends($0) ? .missing : .done) }
            guard pieces.contains(where: { $0.state == .missing }) else {
                journal.update(id) { $0.state = .failed; $0.attempts += 1; $0.lastError = "no-speech" }
                throw Failure.noSpeech
            }
        }
        // A take saved without its segments: its new text will replace the incomplete one, even if this
        // try fails and another one succeeds later.
        let replaces = recording.replaces ?? (recording.pieces == nil && recording.lastError == "partial" ? recording.text : nil)
        let partial = replaces != nil || pieces.contains(where: \.handedOver)
        let engines = await engines()
        guard !engines.isEmpty else { // nobody was asked: not a try, the automatic ones are counted
            journal.update(id) { $0.state = .failed; $0.waits = away; $0.lastError = partial ? "partial" : "transcription-failed" }
            throw Failure.allEnginesFailed
        }
        let vocabulary = DictationBuiltinVocabulary.merged(settings.vocabulary)
        var refused = false // by an engine that answered, for at least one of the segments still missing
        for i in pieces.indices where pieces[i].state != .done {
            let wav = WAVCodec.encode(journal.samples(id, from: pieces[i].start, to: pieces[i].end))
            let prompt = pieces[..<i].map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
            var answer: (text: String, kind: DictationEngineKind)?
            var lost = false
            for e in engines {
                do {
                    let r = try await e.transcribe(wav: wav, language: recording.language, vocabulary: vocabulary, prompt: prompt)
                    answer = (TranscriptText.finish(r, language: r.language ?? recording.language, vocabulary: vocabulary,
                                                    removeFillers: settings.removeFillers), e.kind)
                    break
                } catch {
                    if e.kind != .apple, error.isLostConnection { lost = true }
                }
            }
            guard let answer else { refused = refused || !lost; break }
            // This device finds nothing in a segment the chosen engine never got: that engine still has to hear it.
            if answer.text.isEmpty, partial, answer.kind == .apple, settings.engine != .apple { refused = refused || !lost; continue }
            pieces[i].text = answer.text
            pieces[i].state = answer.text.isEmpty ? .silent : .done
        }
        // Each segment found is on disk before anyone delivers it: a kill or a new failure loses nothing (#19 G2).
        let found = pieces
        guard !found.contains(where: { $0.state == .missing }) else {
            journal.update(id) {
                $0.pieces = found; $0.replaces = replaces; $0.state = .failed; $0.attempts += 1; $0.waits = !refused
                $0.lastError = partial ? "partial" : "transcription-failed"
            }
            throw Failure.allEnginesFailed
        }
        journal.update(id) { $0.pieces = found; $0.replaces = replaces }
        let new = journal.recording(id)?.textToAdd ?? TranscriptText.join(found.filter { !$0.handedOver }.map(\.text))
        guard !new.isEmpty else {
            journal.update(id) { $0.state = .failed; $0.attempts += 1; $0.lastError = "no-speech" }
            throw Failure.noSpeech
        }
        journal.markTranscribed(id, text: new)
        return new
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
