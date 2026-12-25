@testable import FondationKit
import Foundation
import Testing

/// Several saved dictations are transcribed in the order they were said (#18).
@MainActor
struct DictationRetryQueueTests {
    private final class Log { var lines: [String] = [] }
    private struct NoAnswer: Error {}
    private let queue = DictationRetryQueue()
    private let log = Log()

    private func add(_ name: String, minutesAgo: Double, id: UUID = UUID(), fails: Bool = false) {
        let log = log
        queue.add(id, recordedAt: Date(timeIntervalSince1970: 100_000 - minutesAgo * 60)) {
            log.lines.append("\(name) starts")
            for _ in 0..<5 { await Task.yield() } // the engine works: another take could start here
            if fails { throw NoAnswer() }
            log.lines.append("\(name) ends")
        }
    }

    private func finish() async throws {
        for _ in 0..<500 where !queue.ids.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        #expect(queue.ids.isEmpty)
    }

    @Test func oneAfterTheOtherTheOldestFirst() async throws {
        add("new", minutesAgo: 1)
        add("old", minutesAgo: 9)
        add("middle", minutesAgo: 5)
        #expect(queue.ids.count == 3)
        try await finish()
        #expect(log.lines == ["old starts", "old ends", "middle starts", "middle ends", "new starts", "new ends"])
    }

    @Test func aTakeThatFailsDoesNotStopTheNextOnes() async throws {
        add("old", minutesAgo: 9, fails: true)
        add("new", minutesAgo: 1)
        try await finish()
        #expect(log.lines == ["old starts", "new starts", "new ends"])
        add("later", minutesAgo: 0) // the line starts again
        try await finish()
        #expect(log.lines.last == "later ends")
    }

    @Test func aTakeAskedTwiceIsTranscribedOnce() async throws {
        let id = UUID()
        add("take", minutesAgo: 1, id: id)
        add("take", minutesAgo: 1, id: id)
        try await finish()
        #expect(log.lines == ["take starts", "take ends"])
    }
}
