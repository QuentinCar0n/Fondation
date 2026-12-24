import FondationKit
import Foundation

// Saved takes on the iPhone and the iPad (#18): which ones the person sees, which ones are transcribed again and
// when, and the draft that gets the words. Rules only, so that a test can ask them: MSDictationLive does the work.

enum MSSavedTakes {
    /// Tries without a tap before a take waits for the person. The journal counts them.
    static let maxAttempts = DictationRecording.maxAttempts

    /// The list "Saved dictations". `away`: the take in progress, and those whose words are between two places (their
    /// draft has not taken them yet, or the host does not have their message yet). One that a draft holds stays in the
    /// list while it misses words.
    static func listed(_ takes: [DictationRecording], away: Set<UUID>, held: Set<UUID>) -> [DictationRecording] {
        takes.filter { $0.seconds > 0.3 && !away.contains($0.id) && !(held.contains($0.id) && isWhole($0)) }
    }

    /// What the banner speaks of: not a take that becomes text right now, nor one where nothing was heard (a tap by
    /// mistake), nor `said`, those that the composer on screen speaks of itself. All are in the list.
    static func offered(_ saved: [DictationRecording], transcribing: Set<UUID>, said: Set<UUID> = [],
                        silent: (DictationRecording) -> Bool = { $0.heardNothing }) -> [DictationRecording] {
        saved.filter { !transcribing.contains($0.id) && !said.contains($0.id) && !silent($0) }
    }

    /// The words of the banner. One that waits for the connection did not fail (`calm`), and the failed ones go first.
    static func banner(_ offered: [DictationRecording], waits: (DictationRecording) -> Bool) -> (text: String, calm: Bool)? {
        let ready = offered.filter { $0.state == .transcribed }, failed = offered.filter { $0.state != .transcribed && !waits($0) }
        func count(_ n: Int, _ rest: String) -> String { n == 1 ? "1 dictation \(rest)" : "\(n) dictations \(rest)" }
        if !failed.isEmpty { return (count(failed.count, failed.allSatisfy { $0.lastError == "partial" } ? "partly transcribed" : "not transcribed"), false) }
        let waiting = offered.count - ready.count
        if waiting > 0 { return (count(waiting, waiting == 1 ? "waits for the connection" : "wait for the connection"), true) }
        return ready.isEmpty ? nil : (count(ready.count, "ready to add"), true)
    }

    /// Whoever holds this take has all its words: they are never given a second time.
    static func isWhole(_ take: DictationRecording) -> Bool {
        guard take.state != .transcribed else { return !take.hasNewWords }
        return take.pieces?.contains { $0.state == .missing } == false // nil: an old version saved it, with no list
    }

    /// Takes to transcribe without a tap. `planned` is the plan of the journal. It leaves out a take that an earlier run
    /// gave to a draft, because that draft can be gone: one that a draft still holds is added here. `busy`: the take in
    /// progress, and those that become text right now.
    static func toRetry(_ takes: [DictationRecording], planned: [UUID], held: Set<UUID>, busy: Set<UUID>) -> Set<UUID> {
        Set(takes.filter { t in
            planned.contains(t.id)
                || (held.contains(t.id) && t.state == .failed && !t.missingPieces.isEmpty && t.attempts < maxAttempts)
        }.map(\.id)).subtracting(busy)
    }

    /// The draft that gets the words found: the one that holds the take, which is not always the draft it was made for.
    /// Nothing can join a message that left: its chat gets the words in its next one.
    static func target(of take: DictationRecording, held: [String: [UUID]], onTheirWay: Set<UUID>) -> String? {
        guard !onTheirWay.contains(take.id) else { return take.originKey }
        return held.first { $0.value.contains(take.id) }?.key ?? take.originKey
    }

    /// The chat of a take no longer exists: this app does not know it (`known`: listed, on screen, or being created), and
    /// the host says so. In doubt it exists: no answer, another error, or a person with several Macs (`elsewhere`), where
    /// the chat can be on one that is not connected now.
    static func isGone(known: Bool, elsewhere: Bool, answer: (status: Int, body: String)?) -> Bool {
        guard !known, !elsewhere, let answer else { return false }
        return answer.status == 404 && answer.body.contains("thread not found") // any error of this route is a 404
    }
}

extension DictationRecording {
    /// A retry found words after a draft took the first ones, and that draft does not have them: the app was killed in
    /// between, or the chat was not opened since.
    var hasNewWords: Bool { state == .transcribed && (deliveredAt ?? .distantPast) < (transcribedAt ?? .distantPast) }
}

/// When the takes that miss words are transcribed again without a tap (#18). Each reason gives one try, so an engine
/// that keeps failing is left alone until the next one.
struct MSDictationRetryClock {
    /// The Mac has better engines than this device: a return waits for it this long.
    static let patience: TimeInterval = 8
    /// An engine that has just missed words gets this long to recover.
    static let rest: TimeInterval = 4

    private var connected = false
    private var returns: Int
    private var all: Date?
    private var single: [UUID: Date] = [:]

    /// `returns`: `NetworkReturn.count` now.
    init(returns: Int) { self.returns = returns }

    /// The two links of this device, to the Mac and to the network: the return of one of them is a reason. True then.
    mutating func links(connected: Bool, returns: Int, now: Date) -> Bool {
        let back = (connected && !self.connected) || returns != self.returns
        if back { returned(now: now) }
        self.connected = connected
        self.returns = returns
        return back
    }

    /// A link is back, or the app starts.
    mutating func returned(now: Date) { all = now.addingTimeInterval(Self.patience) }

    /// A take ended while its engine could be reached.
    mutating func ended(_ id: UUID, now: Date) { single[id] = now.addingTimeInterval(Self.rest) }

    /// Its engine could not be reached while this device had its links.
    mutating func unreachable(_ id: UUID, wait: TimeInterval, now: Date) { single[id] = now.addingTimeInterval(wait) }

    /// Their turn has come, but their words are between two places: tried as soon as they arrive.
    mutating func postpone(_ ids: Set<UUID>, now: Date) { for id in ids { single[id] = now } }

    /// True once per return: the Mac is there, or it was waited for long enough.
    mutating func takesAll(now: Date) -> Bool {
        guard let limit = all, connected || now >= limit else { return false }
        all = nil
        single = [:]
        return true
    }

    /// The takes whose turn has come, each of them once. `away`: their words are between two places.
    mutating func due(now: Date, away: Set<UUID>) -> Set<UUID> {
        let ids = Set(single.filter { $0.value <= now && !away.contains($0.key) }.keys)
        for id in ids { single[id] = nil }
        return ids
    }
}
