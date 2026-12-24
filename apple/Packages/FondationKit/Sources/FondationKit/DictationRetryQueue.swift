import Foundation
import Observation

/// Saved dictations to transcribe, one after the other, the oldest first (#18). All at once, they shared the engine and
/// the connection, and their words reached the draft in any order.
@MainActor
@Observable
public final class DictationRetryQueue {
    /// Takes in line, the one at work included.
    public private(set) var ids: Set<UUID> = []
    @ObservationIgnored private var line: [(id: UUID, recordedAt: Date, work: @MainActor () async throws -> Void)] = []
    @ObservationIgnored private var working = false

    public init() {}

    /// A take already in line is not added twice. One whose `work` fails does not stop the next ones.
    public func add(_ id: UUID, recordedAt: Date, _ work: @escaping @MainActor () async throws -> Void) {
        guard ids.insert(id).inserted else { return }
        line.append((id: id, recordedAt: recordedAt, work: work))
        guard !working else { return }
        working = true
        Task { await run() }
    }

    private func run() async {
        while let i = line.indices.min(by: { line[$0].recordedAt < line[$1].recordedAt }) {
            let next = line.remove(at: i)
            try? await next.work()
            ids.remove(next.id)
        }
        working = false
    }
}
