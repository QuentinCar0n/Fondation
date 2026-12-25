import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import Speech

/// Apple sur cet appareil : SpeechAnalyzer / SpeechTranscriber (iOS 26, macOS 26), sinon
/// SFSpeechRecognizer avec reconnaissance locale. Les modèles FR et EN se téléchargent à la demande.
public enum AppleSpeech {
    public enum AssetState: Equatable, Sendable { case installed, downloadable, unsupported }

    /// Nouvelle API utilisable sur cet appareil.
    public static var modernAvailable: Bool {
        if #available(iOS 26, macOS 26, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    /// Autorisation de la reconnaissance vocale (exigée par SFSpeechRecognizer).
    public static func authorize() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .denied, .restricted: return false
        default:
            return await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
        }
    }

    /// The person, or a profile, refused speech recognition. Never asks: a retry in the background has nobody to ask.
    static var refused: Bool {
        #if DEBUG
        if DictationBenchSound.asked != nil { return true } // only the engine of the bench answers
        #endif
        return [.denied, .restricted].contains(SFSpeechRecognizer.authorizationStatus())
    }

    public static func locale(_ l: DictationLanguage) -> Locale { Locale(identifier: l.localeIdentifier ?? "en-US") }

    /// État du modèle de la langue sur l'appareil.
    public static func assetState(_ language: DictationLanguage) async -> AssetState {
        if #available(iOS 26, macOS 26, *), SpeechTranscriber.isAvailable {
            let loc = locale(language)
            guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: loc) else { return .unsupported }
            let installed = await SpeechTranscriber.installedLocales
            if installed.contains(where: { $0.identifier(.bcp47) == supported.identifier(.bcp47) }) { return .installed }
            return .downloadable
        }
        guard let r = SFSpeechRecognizer(locale: locale(language)) else { return .unsupported }
        return r.supportsOnDeviceRecognition ? .installed : .downloadable
    }

    /// Télécharge le modèle de la langue (AssetInventory). Sans effet avant iOS/macOS 26.
    public static func install(_ language: DictationLanguage, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard #available(iOS 26, macOS 26, *), SpeechTranscriber.isAvailable else { return }
        let t = SpeechTranscriber(locale: locale(language), preset: .transcription)
        guard let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) else { return }
        let poll = Task {
            while !Task.isCancelled {
                progress?(req.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { poll.cancel() }
        try await req.downloadAndInstall()
        progress?(1)
    }

    /// Langues prêtes pour Auto : les deux si leurs modèles sont installés.
    static func installedOf(_ langs: [DictationLanguage]) async -> [DictationLanguage] {
        var out: [DictationLanguage] = []
        for l in langs where await assetState(l) == .installed { out.append(l) }
        return out
    }

    // ── Transcription d'un fichier (repli d'un segment, assistant du démon, tests) ──

    public struct FileResult: Sendable { public var text: String; public var language: DictationLanguage; public var confidence: Double }

    /// Transcrit un fichier audio. En Auto avec les deux modèles installés, transcrit en français et en
    /// anglais et garde la version la plus sûre (confiance moyenne des mots, puis détection de langue).
    public static func transcribeFile(_ url: URL, language: DictationLanguage, vocabulary: [String] = [],
                                      lastDetected: DictationLanguage? = nil) async throws -> FileResult {
        if #available(iOS 26, macOS 26, *), SpeechTranscriber.isAvailable {
            var langs: [DictationLanguage]
            if language == .auto {
                langs = await installedOf([.fr, .en])
                if langs.isEmpty { langs = [DictationLanguage.resolve(.auto, lastDetected: lastDetected)] }
            } else { langs = [language] }
            for l in langs where await assetState(l) == .downloadable { try? await install(l) }
            let file = try AVAudioFile(forReading: url)
            var modules: [(DictationLanguage, SpeechTranscriber)] = []
            for l in langs {
                modules.append((l, SpeechTranscriber(locale: locale(l), transcriptionOptions: [], reportingOptions: [],
                                                     attributeOptions: [.transcriptionConfidence, .audioTimeRange])))
            }
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = vocabulary
            let collectors = modules.map { (l, t) in
                Task { () -> (DictationLanguage, String, Double) in
                    var parts: [String] = []
                    var conf: [Double] = []
                    for try await r in t.results {
                        parts.append(String(r.text.characters))
                        for run in r.text.runs { if let c = run.transcriptionConfidence { conf.append(c) } }
                    }
                    let mean = conf.isEmpty ? 0 : conf.reduce(0, +) / Double(conf.count)
                    return (l, TranscriptText.join(parts), mean)
                }
            }
            let analyzer = SpeechAnalyzer(modules: modules.map(\.1))
            try await analyzer.setContext(ctx)
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            var results: [(DictationLanguage, String, Double)] = []
            for c in collectors { if let r = try? await c.value { results.append(r) } }
            guard let best = pickBest(results) else { throw CloudSpeechError.badResponse }
            return FileResult(text: best.1, language: best.0, confidence: best.2)
        }
        // Repli : SFSpeechRecognizer, reconnaissance locale si le modèle est là.
        let lang = DictationLanguage.resolve(language, lastDetected: lastDetected)
        guard let rec = SFSpeechRecognizer(locale: locale(lang)), rec.isAvailable else { throw CloudSpeechError.unavailable(0) }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.requiresOnDeviceRecognition = rec.supportsOnDeviceRecognition
        req.addsPunctuation = true
        req.contextualStrings = vocabulary
        req.shouldReportPartialResults = false
        let text: String = try await withCheckedThrowingContinuation { c in
            let once = OnceFlag()
            rec.recognitionTask(with: req) { res, err in
                if let res, res.isFinal { if once.take() { c.resume(returning: res.bestTranscription.formattedString) } }
                else if let err { if once.take() { c.resume(throwing: err) } }
            }
        }
        return FileResult(text: text, language: lang, confidence: 1)
    }

    /// Choix entre les transcriptions de plusieurs langues : confiance moyenne, départagée par la
    /// probabilité que le texte soit bien dans sa langue.
    static func pickBest(_ results: [(DictationLanguage, String, Double)]) -> (DictationLanguage, String, Double)? {
        results.filter { !$0.1.isEmpty }.max { a, b in
            score(a) < score(b)
        } ?? results.first
    }

    static func score(_ r: (DictationLanguage, String, Double)) -> Double {
        r.2 * 0.75 + r.0.likelihood(of: r.1) * 0.25
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

/// Transcription Apple en direct : reçoit les tampons du micro, rend les mots datés au fil de l'eau.
public final class AppleLiveTranscriber: @unchecked Sendable {
    public typealias Update = @Sendable (_ words: [TimedWord], _ language: DictationLanguage) -> Void

    private let language: DictationLanguage
    private let vocabulary: [String]
    private let lastDetected: DictationLanguage?
    private let onUpdate: Update
    private let lock = NSLock()
    private var impl: LiveImpl?
    /// Audio received while the engine gets ready: replayed as soon as it is, so the first words count (#18).
    private var early: [AVAudioPCMBuffer]? = []
    /// Stands in for the recognizers below (tests), and throws like them when nothing can recognize. Set before `start`.
    var replacement: (@Sendable (@escaping Update) throws -> any LiveImpl)?

    public init(language: DictationLanguage, vocabulary: [String], lastDetected: DictationLanguage?, onUpdate: @escaping Update) {
        self.language = language; self.vocabulary = vocabulary; self.lastDetected = lastDetected; self.onUpdate = onUpdate
    }

    /// Prépare le moteur pour le format du micro. Lève une erreur si Apple n'est pas utilisable.
    public func start(inputFormat: AVAudioFormat) async throws {
        do { try await open(inputFormat: inputFormat) } catch {
            lock.withLock { early = nil }
            throw error
        }
    }

    private func open(inputFormat: AVAudioFormat) async throws {
        var made: LiveImpl? = try replacement?(onUpdate)
        if made == nil, #available(iOS 26, macOS 26, *), AppleSpeech.modernAvailable {
            var langs: [DictationLanguage] = []
            if language == .auto { langs = await AppleSpeech.installedOf([.fr, .en]) }
            if langs.isEmpty {
                let one = DictationLanguage.resolve(language, lastDetected: lastDetected)
                if await AppleSpeech.assetState(one) == .downloadable { try? await AppleSpeech.install(one) }
                if await AppleSpeech.assetState(one) == .installed { langs = [one] }
            }
            if !langs.isEmpty {
                let a = AnalyzerLive(languages: langs, vocabulary: vocabulary, onUpdate: onUpdate)
                try await a.start(inputFormat: inputFormat)
                made = a
            }
        }
        if made == nil {
            let one = DictationLanguage.resolve(language, lastDetected: lastDetected)
            let l = LegacyLive(language: one, vocabulary: vocabulary, onUpdate: onUpdate)
            try l.start(inputFormat: inputFormat)
            made = l
        }
        // Under the lock: a new buffer waits until the early ones are in, the order is kept.
        let cancelled = lock.withLock { () -> Bool in
            guard let waiting = early else { return true }
            for b in waiting { made?.append(b) }
            early = nil
            impl = made
            return false
        }
        if cancelled { made?.cancel() }
    }

    /// Appelé sur le fil audio.
    public func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let i = impl
        if i == nil, early != nil, let copy = buffer.copy() as? AVAudioPCMBuffer { early?.append(copy) }
        lock.unlock()
        i?.append(buffer)
    }

    /// Termine et rend les mots définitifs.
    public func finish() async -> (words: [TimedWord], language: DictationLanguage) {
        let i = lock.withLock { impl }
        return await i?.finish() ?? ([], DictationLanguage.resolve(language, lastDetected: lastDetected))
    }

    /// End of the last recognized word (s, 0 without any) when the recognition stopped before the audio did: its
    /// words say nothing about the rest. Nil while it runs, and when it went to the end.
    public var stoppedAt: Double? {
        let i = lock.withLock { impl }
        return i?.stoppedAt
    }

    public func cancel() {
        lock.lock(); let i = impl; impl = nil; early = nil; lock.unlock()
        i?.cancel()
    }
}

protocol LiveImpl: AnyObject, Sendable {
    func append(_ buffer: AVAudioPCMBuffer)
    func finish() async -> (words: [TimedWord], language: DictationLanguage)
    /// See `AppleLiveTranscriber.stoppedAt`.
    var stoppedAt: Double? { get }
    func cancel()
}

/// Mots datés d'un résultat SpeechAnalyzer.
@available(iOS 26, macOS 26, *)
func timedWords(_ text: AttributedString, fallback range: CMTimeRange) -> (words: [TimedWord], confidence: [Double]) {
    var words: [TimedWord] = []
    var conf: [Double] = []
    for run in text.runs {
        let s = String(text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { continue }
        let r = run.audioTimeRange ?? range
        words.append(TimedWord(text: s, start: r.start.seconds.isFinite ? r.start.seconds : 0,
                               end: r.end.seconds.isFinite ? r.end.seconds : 0))
        if let c = run.transcriptionConfidence { conf.append(c) }
    }
    return (words, conf)
}

@available(iOS 26, macOS 26, *)
final class AnalyzerLive: LiveImpl, @unchecked Sendable {
    private let languages: [DictationLanguage]
    private let vocabulary: [String]
    private let onUpdate: AppleLiveTranscriber.Update
    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    /// Format d'entrée du convertisseur : le micro peut changer de format en cours de dictée.
    private var converterFrom: AVAudioFormat?
    private var format: AVAudioFormat?
    private var collectors: [Task<Void, Never>] = []
    /// Par langue : résultats définitifs (clé = début en secondes) et résultat provisoire.
    private var finals: [DictationLanguage: [Double: ([TimedWord], [Double])]] = [:]
    private var volatile: [DictationLanguage: ([TimedWord], [Double])] = [:]
    private var finishing = false
    /// Languages whose results ended before the audio (error, analysis stopped by the system).
    private var stopped: Set<DictationLanguage> = []

    init(languages: [DictationLanguage], vocabulary: [String], onUpdate: @escaping AppleLiveTranscriber.Update) {
        self.languages = languages; self.vocabulary = vocabulary; self.onUpdate = onUpdate
    }

    func start(inputFormat: AVAudioFormat) async throws {
        let modules = languages.map { l in
            (l, SpeechTranscriber(locale: AppleSpeech.locale(l), transcriptionOptions: [], reportingOptions: [.volatileResults],
                                  attributeOptions: [.audioTimeRange, .transcriptionConfidence]))
        }
        guard let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules.map(\.1), considering: inputFormat) else {
            throw CloudSpeechError.unavailable(0)
        }
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
        let a = SpeechAnalyzer(modules: modules.map(\.1), options: .init(priority: .userInitiated, modelRetention: .whileInUse))
        let ctx = AnalysisContext()
        ctx.contextualStrings[.general] = vocabulary
        try await a.setContext(ctx)
        try await a.prepareToAnalyze(in: best)
        lock.withLock {
            format = best
            converter = inputFormat == best ? nil : AVAudioConverter(from: inputFormat, to: best)
            converterFrom = inputFormat
            continuation = cont
            analyzer = a
        }
        for (l, t) in modules {
            collectors.append(Task { [weak self] in
                var failed = false
                do {
                    for try await r in t.results {
                        self?.receive(l, words: timedWords(r.text, fallback: r.range), final: r.isFinal, start: r.range.start.seconds)
                    }
                } catch { failed = true }
                self?.ended(l, failed: failed)
            })
        }
        try await a.start(inputSequence: stream)
    }

    /// The results of a language ended: normal once `finish` asked for it, too early otherwise.
    func ended(_ l: DictationLanguage, failed: Bool) {
        lock.lock()
        if failed || !finishing { stopped.insert(l) }
        // Nobody listens any more: the audio to come does not pile up in memory.
        let unused = stopped.count == languages.count ? continuation : nil
        if unused != nil { continuation = nil }
        lock.unlock()
        unused?.finish()
    }

    var stoppedAt: Double? {
        lock.withLock { () -> Double? in
            let best = current()
            return stopped.contains(best.language) ? best.words.map(\.end).max() ?? 0 : nil
        }
    }

    func receive(_ l: DictationLanguage, words: ([TimedWord], [Double]), final: Bool, start: Double) {
        lock.lock()
        if final {
            finals[l, default: [:]][start.isFinite ? start : 0] = words
            volatile[l] = nil
        } else {
            volatile[l] = words
        }
        let out = current()
        lock.unlock()
        onUpdate(out.words, out.language)
    }

    /// Mots de la langue la plus sûre (appel sous verrou).
    private func current() -> (words: [TimedWord], language: DictationLanguage) {
        var candidates: [(DictationLanguage, [TimedWord], Double)] = []
        for l in languages {
            let fin = (finals[l] ?? [:]).sorted { $0.key < $1.key }.map(\.value)
            var words = fin.flatMap(\.0)
            var conf = fin.flatMap(\.1)
            if let v = volatile[l] { words += v.0; conf += v.1 }
            let mean = conf.isEmpty ? 0.5 : conf.reduce(0, +) / Double(conf.count)
            candidates.append((l, words, mean))
        }
        let best = AppleSpeech.pickBest(candidates.map { ($0.0, $0.1.map(\.text).joined(separator: " "), $0.2) })
        let lang = best?.0 ?? languages[0]
        return (candidates.first { $0.0 == lang }?.1 ?? [], lang)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if let fmt = format, let from = converterFrom, buffer.format != from {
            converter = buffer.format == fmt ? nil : AVAudioConverter(from: buffer.format, to: fmt)
            converterFrom = buffer.format
        }
        let conv = converter, fmt = format, cont = continuation
        lock.unlock()
        guard let cont else { return }
        if let conv, let fmt {
            let cap = AVAudioFrameCount(Double(buffer.frameLength) * fmt.sampleRate / buffer.format.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if err == nil, out.frameLength > 0 { cont.yield(AnalyzerInput(buffer: out)) }
        } else {
            cont.yield(AnalyzerInput(buffer: buffer))
        }
    }

    func finish() async -> (words: [TimedWord], language: DictationLanguage) {
        let (a, cont) = lock.withLock { () -> (SpeechAnalyzer?, AsyncStream<AnalyzerInput>.Continuation?) in
            let r = (analyzer, continuation); continuation = nil; finishing = true; return r
        }
        cont?.finish()
        do { try await a?.finalizeAndFinishThroughEndOfInput() } catch { lock.withLock { stopped = Set(languages) } }
        for c in collectors { _ = await c.value }
        return lock.withLock { current() }
    }

    func cancel() {
        lock.lock(); let a = analyzer, cont = continuation; continuation = nil; analyzer = nil; lock.unlock()
        cont?.finish()
        for c in collectors { c.cancel() }
        Task { await a?.cancelAndFinishNow() }
    }
}

/// SFSpeechRecognizer en direct, reconnaissance locale quand le modèle est présent. Relance la tâche
/// si elle se termine pendant la dictée (longues dictées), en décalant les horodatages.
final class LegacyLive: LiveImpl, @unchecked Sendable {
    private let language: DictationLanguage
    private let vocabulary: [String]
    private let onUpdate: AppleLiveTranscriber.Update
    private let lock = NSLock()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var done: [TimedWord] = []
    private var partial: [TimedWord] = []
    private var seconds: Double = 0          // audio reçu
    private var segmentStart: Double = 0     // début de la tâche en cours
    private var finishing = false
    private var finished: CheckedContinuation<Void, Never>?
    /// The last task failed and no word came since.
    private var failed = false

    init(language: DictationLanguage, vocabulary: [String], onUpdate: @escaping AppleLiveTranscriber.Update) {
        self.language = language; self.vocabulary = vocabulary; self.onUpdate = onUpdate
    }

    func start(inputFormat: AVAudioFormat) throws {
        guard let r = SFSpeechRecognizer(locale: AppleSpeech.locale(language)), r.isAvailable else { throw CloudSpeechError.unavailable(0) }
        recognizer = r
        lock.lock(); newTask(); lock.unlock()
    }

    /// Sous verrou.
    private func newTask() {
        guard let r = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = r.supportsOnDeviceRecognition
        req.addsPunctuation = true
        req.contextualStrings = vocabulary
        request = req
        segmentStart = seconds
        let base = segmentStart
        task = r.recognitionTask(with: req) { [weak self] res, err in
            self?.handle(res, err, base: base)
        }
    }

    var stoppedAt: Double? { lock.withLock { () -> Double? in failed ? (done + partial).last?.end ?? 0 : nil } }

    /// "No speech detected" ends a task too: it heard the audio.
    private static func heardNothing(_ err: Error) -> Bool {
        let e = err as NSError
        return e.domain == "kAFAssistantErrorDomain" && e.code == 1110
    }

    func handle(_ res: SFSpeechRecognitionResult?, _ err: Error?, base: Double) {
        lock.lock()
        if let res {
            let segs = res.bestTranscription.segments
            let span = max(0.1, seconds - base)
            let timed = segs.allSatisfy { $0.timestamp == 0 && $0.duration == 0 }
            partial = segs.enumerated().map { i, s in
                // Résultats partiels sans horodatage : répartition régulière sur l'audio reçu.
                let st = timed ? base + span * Double(i) / Double(max(1, segs.count)) : base + s.timestamp
                return TimedWord(text: s.substring, start: st, end: timed ? st : base + s.timestamp + s.duration)
            }
            if !partial.isEmpty, let first = partial.first, res.bestTranscription.formattedString.first?.isUppercase == true {
                partial[0] = TimedWord(text: first.text.prefix(1).uppercased() + first.text.dropFirst(), start: first.start, end: first.end)
            }
        }
        if let err, !Self.heardNothing(err) { failed = true } else if !partial.isEmpty { failed = false }
        let isFinal = res?.isFinal ?? false
        if isFinal || err != nil {
            done += partial
            partial = []
            if finishing {
                let c = finished; finished = nil
                lock.unlock()
                c?.resume()
                emit()
                return
            } else if task != nil {
                newTask()
            }
        }
        lock.unlock()
        emit()
    }

    private func emit() {
        lock.lock(); let w = done + partial; lock.unlock()
        onUpdate(w, language)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        seconds += Double(buffer.frameLength) / buffer.format.sampleRate
        let r = request
        lock.unlock()
        r?.append(buffer)
    }

    func finish() async -> (words: [TimedWord], language: DictationLanguage) {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            finishing = true
            finished = c
            let r = request
            lock.unlock()
            r?.endAudio()
            // Garde-fou : certaines versions ne rendent jamais de résultat final.
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self else { return }
                self.lock.lock(); let c = self.finished; self.finished = nil; self.done += self.partial; self.partial = []; self.lock.unlock()
                c?.resume()
            }
        }
        let w = lock.withLock { () -> [TimedWord] in task = nil; return done }
        return (w, language)
    }

    func cancel() {
        lock.lock(); let t = task; task = nil; let c = finished; finished = nil; lock.unlock()
        t?.cancel()
        c?.resume()
    }
}
