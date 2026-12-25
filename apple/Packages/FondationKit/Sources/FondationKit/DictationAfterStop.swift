import FondationSpeech
import Foundation

/// What the composer of a chat says of its dictations once they ended (#18), the same rule on the iPhone, the iPad and
/// the Mac. A take that only misses the connection did not fail: its line stays the one of the recording, with nothing
/// to tap. Only a take that an engine refused asks for a tap.
public enum DictationAfterStop: Equatable, Sendable {
    case waits
    case transcribing(DictationRecording)
    case failed(DictationRecording)

    /// `takes`: those of this chat that miss words. The most serious one speaks, the last recorded first. One where the
    /// engine heard no word is not of them: its audio stays among the saved dictations.
    public static func of(_ takes: [DictationRecording], held: Set<UUID> = [], transcribing: Set<UUID> = [], connected: Bool) -> Self? {
        let open = takes.filter { $0.state != .transcribed && !$0.heardNothing && $0.lastError != "no-speech" }
            .map { (take: $0, waits: $0.waits(held: held, transcribing: transcribing, connected: connected)) }
        if let busy = open.last(where: { !$0.waits && transcribing.contains($0.take.id) }) { return .transcribing(busy.take) }
        if let failed = open.last(where: { !$0.waits && $0.take.state == .failed }) { return .failed(failed.take) }
        return open.contains { $0.waits } ? .waits : nil
    }
}

extension DictationRecording {
    /// Only the connection is missing: no engine refused this take, or the app closed before any of them was asked.
    public func waits(held: Set<UUID>, transcribing: Set<UUID>, connected: Bool) -> Bool {
        waitsForConnection(held: held.contains(id)) || (state == .stopped && !connected && !transcribing.contains(id))
    }

    /// "Dictation 0:12 not transcribed"
    public func savedTitle(busy: Bool = false) -> String {
        if busy { return "Transcribing \(clock)" }
        guard state == .failed else { return "Dictation \(clock) recovered" }
        return "Dictation \(clock) \(lastError == "partial" ? "partly" : "not") transcribed"
    }
}
