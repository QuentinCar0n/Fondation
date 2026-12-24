import Foundation

// Journal audio des dictées : aucune parole perdue.
//
// Chaque dictée a son dossier `<racine>/<id>/` :
// - `manifest.json` : origine (brouillon), état, langue, texte confirmé. Réécrit de façon atomique.
// - `part-0000.pcm`, `part-0001.pcm`… : audio mono 16 kHz en PCM 16 bits little-endian, sans en-tête.
//   Chaque tampon du micro est ajouté au fichier dès qu'il arrive : si l'app est tuée, tout ce qui a été
//   écrit reste lisible (un fichier PCM brut n'a pas d'en-tête à finaliser). Un nouveau morceau commence
//   toutes les `partSeconds` secondes, et le précédent est alors forcé sur le disque.
//
// L'audio n'est supprimé qu'après un texte confirmé (inséré dans le brouillon) ou sur demande explicite.

/// Une dictée enregistrée sur le disque.
public struct DictationRecording: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        /// Micro ouvert, ou app tuée pendant l'enregistrement.
        case recording
        /// Micro fermé, transcription en cours ou à faire.
        case stopped
        /// Transcription essayée sans texte : à relancer.
        case failed
        /// Texte prêt (`text`), pas encore confirmé dans un brouillon : l'audio reste jusque-là (issue #18).
        case transcribed
    }

    public var id: UUID
    public var createdAt: Date
    public var updatedAt: Date
    /// Brouillon qui reçoit le texte (id de fil ou `draft:<projet>`), et son titre.
    public var originKey: String?
    public var originLabel: String?
    public var language: DictationLanguage
    public var state: State
    public var attempts: Int
    public var lastError: String?
    /// Durée de l'audio écrit (s), mise à jour à chaque morceau et à la fermeture.
    public var seconds: Double
    /// Texte de la prise (état `transcribed`, ou partiel avec `lastError` = "partial").
    public var text: String?
    /// Text ready (state `transcribed`), and handed to a draft (#19). Old manifests decode them as nil.
    public var transcribedAt: Date?
    public var deliveredAt: Date?
    /// Every pause of the take (call, Siri, Pause button): each one starts a new audio part (#19).
    public var pausedAt: [Date]?
    /// Segments of a take that some engines missed, or that a retry has begun (#18). Nil in old manifests
    /// and in takes transcribed in one go.
    public var pieces: [DictationPiece]?
    /// Run of the app that gave the first words to a draft, and when the message holding them was sent.
    public var handedBy: UUID?
    public var sentAt: Date?
    /// Incomplete text that `text` replaces: take saved without `pieces`, transcribed again as a whole.
    public var replaces: String?
    /// True when the take ended with no live word, no stretch with speech and nothing left to transcribe. Nil in old
    /// manifests, and when the app was killed before the end.
    public var silent: Bool?
    /// True when the words it misses wait for the connection only: no engine refused the audio (#18). Nil in old
    /// manifests: a tap then.
    public var waits: Bool?

    /// Nothing at all was heard: a take started by mistake.
    public var heardNothing: Bool { silent == true }

    public init(id: UUID = UUID(), createdAt: Date = .now, originKey: String?, originLabel: String?, language: DictationLanguage) {
        self.id = id; self.createdAt = createdAt; self.updatedAt = createdAt
        self.originKey = originKey; self.originLabel = originLabel; self.language = language
        self.state = .recording; self.attempts = 0; self.lastError = nil; self.seconds = 0
    }
}

/// Takes to handle after a launch or a reconnection, oldest first (`DictationJournal.recoveryPlan`).
public struct DictationRecoveryPlan: Equatable, Sendable {
    public var transcribe: [UUID] = []
    public var ready: [UUID] = []
    public init(transcribe: [UUID] = [], ready: [UUID] = []) { self.transcribe = transcribe; self.ready = ready }
}

/// Lecture et gestion des dictées du journal.
public struct DictationJournal: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }

    /// Dossier par défaut : Application Support de l'app, sous-dossier `Dictations`.
    public static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Dictations", isDirectory: true)
    }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func manifestURL(_ id: UUID) -> URL { folder(id).appendingPathComponent("manifest.json") }

    /// Dictées qui attendent un texte confirmé, les plus anciennes d'abord.
    public func pending() -> [DictationRecording] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var out: [DictationRecording] = []
        for d in dirs {
            guard let data = try? Data(contentsOf: d.appendingPathComponent("manifest.json")),
                  var r = try? Self.decoder.decode(DictationRecording.self, from: data) else { continue }
            // Durée réelle d'après les morceaux (l'app a pu être tuée avant la mise à jour du manifeste).
            r.seconds = Double(partURLs(r.id).reduce(0) { $0 + ((try? fm.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0) }) / 2 / Double(dictationSampleRate)
            // The words to add depend on what the draft still holds (a kill empties an iPhone draft).
            if r.state == .transcribed, r.pieces != nil { r.text = r.textToAdd }
            out.append(r)
        }
        return out.sorted { $0.createdAt < $1.createdAt }
    }

    public func recording(_ id: UUID) -> DictationRecording? { pending().first { $0.id == id } }

    /// At launch, no take can still be recording: one left `recording` was cut by a kill. It becomes
    /// `stopped` (audio kept, to transcribe). Returns the takes sealed this way (#19).
    @discardableResult
    public func sealInterrupted(except current: UUID? = nil) -> [UUID] {
        var sealed: [UUID] = []
        for r in pending() where r.state == .recording && r.id != current {
            let seconds = r.seconds
            update(r.id) { $0.state = .stopped; $0.seconds = seconds; $0.lastError = $0.lastError ?? "interrupted" }
            sealed.append(r.id)
        }
        return sealed
    }

    /// The text of a take is ready: kept in the manifest with its audio until a draft has it (#18, #19).
    public func markTranscribed(_ id: UUID, text: String) {
        update(id) { $0.state = .transcribed; $0.text = text; $0.transcribedAt = .now; $0.lastError = nil; $0.silent = nil }
    }

    /// What to do with the journal at launch or when the Mac comes back (#19):
    /// - `transcribe`: audio never transcribed (killed while recording, stopped then killed, or the
    ///   process ran out of background time) and failed takes still worth an automatic retry;
    /// - `ready`: text already written, waiting for a draft. Never put in a draft on its own (the draft
    ///   may already hold it), shown as "text ready" instead.
    /// A partial take already put its words in the draft. Only its missing segments are retried, so it is
    /// planned like a failed take. Two exceptions stay on request, because the retry gives text the draft
    /// may already hold: a take saved without its segments, and one whose draft may be gone with a kill.
    public func recoveryPlan(excluding: Set<UUID> = [], maxAttempts: Int = DictationRecording.maxAttempts, minSeconds: Double = DictationRecording.minSeconds) -> DictationRecoveryPlan {
        var plan = DictationRecoveryPlan()
        for r in pending() where !excluding.contains(r.id) && r.seconds > minSeconds {
            switch r.state {
            case .recording, .stopped: plan.transcribe.append(r.id)
            case .failed where r.lastError == "partial":
                if !r.missingPieces.isEmpty, r.handedTextIsSafe, r.attempts < maxAttempts { plan.transcribe.append(r.id) }
            case .failed where r.lastError != "no-speech" && r.attempts < maxAttempts:
                plan.transcribe.append(r.id)
            case .transcribed where !(r.text ?? "").isEmpty: plan.ready.append(r.id)
            default: break
            }
        }
        return plan
    }

    /// A link is back, the app or the chat opens (#18): the takes that only miss the connection have all their tries
    /// again, so none of them stays behind a line that nothing moves. One that an engine refused keeps its count.
    @discardableResult
    public func startAgain(_ wanted: (DictationRecording) -> Bool = { _ in true }) -> Set<UUID> {
        let takes = pending().filter { $0.state == .failed && $0.waits == true && wanted($0) }
        for t in takes where t.attempts > 0 { update(t.id) { $0.attempts = 0 } }
        return Set(takes.map(\.id))
    }

    /// A try failed, `attempts` is the count before it: seconds before the next one, nil when there is none to plan.
    /// `linked`: this device has its connection, so no return of it will tell when to ask. Such a try counts even if no
    /// engine could be found, else the take would wait without an end.
    public func nextTry(_ id: UUID, after attempts: Int, linked: Bool, held: Bool = false) -> TimeInterval? {
        guard let failed = recording(id), failed.waitsForConnection(held: held) else { return nil }
        if failed.attempts == attempts {
            guard linked else { return nil }
            update(id) { $0.attempts += 1 }
        }
        guard let now = recording(id), now.waitsForConnection(held: held) else { return nil }
        return DictationRecording.patience(after: now.attempts)
    }

    func partURLs(_ id: UUID) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder(id).path)) ?? []
        return names.filter { $0.hasPrefix("part-") && $0.hasSuffix(".pcm") }.sorted().map { folder(id).appendingPathComponent($0) }
    }

    /// Tout l'audio de la dictée, mono 16 kHz.
    public func samples(_ id: UUID) -> [Float] { samples(id, frames: 0..<Int.max) }

    /// Audio between two moments of the take (seconds): only that stretch is read from the disk.
    public func samples(_ id: UUID, from: Double, to: Double) -> [Float] {
        let rate = Double(dictationSampleRate)
        let first = max(0, Int((from * rate).rounded()))
        return samples(id, frames: first..<max(first, Int((to * rate).rounded())))
    }

    private func samples(_ id: UUID, frames: Range<Int>) -> [Float] {
        var out: [Float] = []
        var offset = 0
        for u in partURLs(id) {
            guard offset < frames.upperBound else { break }
            let count = ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0) / 2
            let wanted = frames.clamped(to: offset..<(offset + count))
            let skip = wanted.lowerBound - offset
            offset += count
            guard !wanted.isEmpty, let h = try? FileHandle(forReadingFrom: u) else { continue }
            defer { try? h.close() }
            guard (try? h.seek(toOffset: UInt64(skip * 2))) != nil, let d = try? h.read(upToCount: wanted.count * 2) else { continue }
            out.reserveCapacity(out.count + d.count / 2)
            d.withUnsafeBytes { raw in
                let n = raw.count / 2
                for i in 0..<n {
                    let v = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                    out.append(Float(v) / 32767)
                }
            }
        }
        return out
    }

    /// Met à jour le manifeste (écriture atomique).
    public func update(_ id: UUID, _ change: (inout DictationRecording) -> Void) {
        guard let data = try? Data(contentsOf: manifestURL(id)), var r = try? Self.decoder.decode(DictationRecording.self, from: data) else { return }
        change(&r)
        r.updatedAt = .now
        write(r)
    }

    func write(_ r: DictationRecording) { try? save(r) }

    /// Throws when the disk refuses the manifest.
    func save(_ r: DictationRecording) throws {
        try FileManager.default.createDirectory(at: folder(r.id), withIntermediateDirectories: true)
        try Self.encoder.encode(r).write(to: manifestURL(r.id), options: .atomic)
    }

    /// The message that held the words of this take was sent, or its field was cleared. A complete take goes, also
    /// when an engine found no word in one of its segments (a noise); one with segments still to transcribe keeps its
    /// audio, and later gives only the words found since.
    public func confirmSent(_ id: UUID) {
        guard let r = recording(id) else { return }
        let complete = r.pieces.map { !$0.isEmpty && r.missingPieces.isEmpty } ?? false
        // Words found while the message with the first ones was on its way: they wait here until a draft has them.
        let foundSince = r.state == .transcribed && r.pieces != nil && r.deliveredAt.map { $0 < (r.transcribedAt ?? .distantPast) } == true
        if (r.state == .transcribed || complete) && !foundSince { remove(id) } else { update(id) { $0.sentAt = .now } }
    }

    /// Supprime la dictée et son audio : texte confirmé, ou suppression demandée.
    public func remove(_ id: UUID) { try? FileManager.default.removeItem(at: folder(id)) }

    /// Removes the takes that heard nothing (`heardNothing`) and are older than `age` seconds. For the launch of the app.
    public func removeSilent(olderThan age: TimeInterval) {
        let limit = Date().addingTimeInterval(-age)
        for r in pending() where r.heardNothing && r.createdAt < limit { remove(r.id) }
    }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
}

/// Écrit l'audio d'une dictée au fil de l'eau. Appelé depuis le fil audio : tout passe par une file série.
///
/// The first write that the disk refuses is the last one (#18): nothing is written or counted after it, because the
/// stretches of a take are found by their place in the files. A hole would shift every later one.
final class DictationAudioWriter: @unchecked Sendable {
    /// Adds the bytes at the end of the open part (tests make it fail).
    typealias Write = @Sendable (FileHandle, Data) throws -> Void
    static let toDisk: Write = { try $0.write(contentsOf: $1) }

    let journal: DictationJournal
    let id: UUID
    private let queue = DispatchQueue(label: "fondation.dictation.journal")
    private let partFrames: Int
    private var handle: FileHandle?
    private var part = -1
    private var framesInPart = 0
    private var frames = 0
    private var closed = false
    /// The current part is forced to disk at most every `syncSeconds` (power loss, OS crash: #19 G10).
    private let syncSeconds: Double
    private var lastSync = Date()
    private let write: Write
    /// Told once, on the queue of the writer, with the first error.
    private let onFailure: (@Sendable (any Error) -> Void)?
    private var failed = false
    /// Room given back to a full disk, so that the manifest can still say what became of the take: without it, words
    /// already in a draft would be transcribed and offered again.
    private var spare: URL { journal.folder(id).appendingPathComponent("spare") }

    /// Throws when the take can't be saved at all, and leaves nothing behind.
    init(journal: DictationJournal, recording: DictationRecording, partSeconds: Double = 10, syncSeconds: Double = 2,
         write: @escaping Write = DictationAudioWriter.toDisk, onFailure: (@Sendable (any Error) -> Void)? = nil) throws {
        self.journal = journal
        self.id = recording.id
        self.syncSeconds = syncSeconds
        self.partFrames = max(1600, Int(partSeconds * Double(dictationSampleRate)))
        self.write = write
        self.onFailure = onFailure
        do {
            try journal.save(recording)
            try queue.sync { try openNextPart() }
        } catch {
            journal.remove(id)
            throw error
        }
        try? Data(count: 64 * 1024).write(to: spare)
    }

    private func openNextPart() throws {
        if let h = handle { try? h.synchronize(); try? h.close() }
        handle = nil
        part += 1
        framesInPart = 0
        let url = journal.folder(id).appendingPathComponent(String(format: "part-%04d.pcm", part))
        try Data().write(to: url)
        handle = try FileHandle(forWritingTo: url)
        lastSync = Date()
    }

    /// Does one write, unless an earlier one failed. False when the audio stops here.
    @discardableResult
    private func attempt(_ step: () throws -> Void) -> Bool {
        guard !failed else { return false }
        do { try step(); return true } catch {
            failed = true
            // A buffer can be written in part: the file ends where the count does.
            try? handle?.truncate(atOffset: UInt64(framesInPart * 2))
            try? FileManager.default.removeItem(at: spare)
            onFailure?(error)
            return false
        }
    }

    /// A pause (call, Siri, Pause button): the next audio goes to a new part, so the parts follow the
    /// real timeline, and the pause is kept in the manifest (#19).
    func markPause() {
        queue.async { [self] in
            guard !closed else { return }
            if framesInPart > 0 { attempt { try openNextPart() } }
            let seconds = Double(frames) / Double(dictationSampleRate)
            journal.update(id) { $0.pausedAt = ($0.pausedAt ?? []) + [.now]; $0.seconds = seconds }
        }
    }

    /// Ajoute de l'audio mono 16 kHz. Jamais bloquant pour le fil audio.
    func append(_ samples: [Float]) {
        queue.async { [self] in
            guard !closed, !samples.isEmpty else { return }
            var rest = samples[...]
            while !rest.isEmpty {
                if framesInPart >= partFrames {
                    guard attempt({ try openNextPart() }) else { return }
                    let seconds = Double(frames) / Double(dictationSampleRate)
                    journal.update(id) { $0.seconds = seconds }
                }
                let n = min(rest.count, partFrames - framesInPart)
                var data = Data(count: n * 2)
                data.withUnsafeMutableBytes { raw in
                    for (i, s) in rest.prefix(n).enumerated() {
                        let v = Int16(max(-1, min(1, s)) * 32767)
                        raw.storeBytes(of: v.littleEndian, toByteOffset: i * 2, as: Int16.self)
                    }
                }
                guard attempt({ if let handle { try write(handle, data) } }) else { return }
                if Date().timeIntervalSince(lastSync) >= syncSeconds { try? handle?.synchronize(); lastSync = Date() }
                framesInPart += n
                frames += n
                rest = rest.dropFirst(n)
            }
        }
    }

    /// Ferme le dernier morceau (forcé sur le disque) et passe la dictée à `state`.
    func close(state: DictationRecording.State) {
        queue.sync {
            guard !closed else { return }
            closed = true
            if let h = handle { try? h.synchronize(); try? h.close() }
            handle = nil
            try? FileManager.default.removeItem(at: spare)
            let seconds = Double(frames) / Double(dictationSampleRate)
            journal.update(id) { $0.state = state; $0.seconds = seconds }
        }
    }

    /// Attend que tout l'audio reçu soit écrit (tests, fin de prise).
    func flush() { queue.sync {} }

    var framesWritten: Int { queue.sync { frames } }
    /// The disk refused a write: the end of the take is in no file.
    var hasFailed: Bool { queue.sync { failed } }
}
