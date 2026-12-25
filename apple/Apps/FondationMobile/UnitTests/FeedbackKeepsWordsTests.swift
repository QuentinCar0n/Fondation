import FondationKit
import XCTest
@testable import FondationMobile

/// `/feedback <words>` leaves its composer at once. When it does not reach the provider, the command, the words and
/// the audio of a dictation come back to the draft (#18).
@MainActor
final class FeedbackKeepsWordsTests: XCTestCase {
    private let thread = "thr_test_feedback_\(UUID().uuidString)"
    private let take = UUID()
    private var takes: DictationDraftTakes { .shared }

    override func tearDown() async throws {
        _ = MessageOutbox.shared.takeRejected(thread)
        takes.confirm(thread)
        MobileThreadAComposerState.shared.feedback[thread] = nil
    }

    /// What the composer does: the command leaves, then the field empties.
    private func send(_ words: String, to host: URL) async {
        let sending = MobileThreadAComposerState.shared.sendFeedback(store: FondationStoreViewModel(baseURL: host), threadId: thread,
                                                                     command: "/feedback \(words)", reason: words)
        MSGlobalVoice.shared.fieldCleared(thread)
        await sending.value
    }

    private var status: MobileThreadAFeedbackSubmission.Status? { MobileThreadAComposerState.shared.feedback[thread]?.last?.status }

    func testAFeedbackThatFailsComesBackWithItsDictation() async {
        takes.hold(take, in: thread)
        await send("the words I said", to: URL(string: "http://127.0.0.1:9")!) // nobody answers there
        XCTAssertEqual(status, .failed("The request failed."))
        let back = MessageOutbox.shared.takeRejected(thread)
        XCTAssertEqual(back?.text, "/feedback the words I said")
        XCTAssertEqual(back?.reason, "", "the notice above the composer says why")
        XCTAssertEqual(takes.held[thread], [take])
    }

    func testAFeedbackTheProviderRefusesComesBack() async throws {
        let host = try LoopbackHost(status: 501, answer: "Not available from Fondation yet.")
        defer { host.stop() }
        takes.hold(take, in: thread)
        await send("the words I said", to: try await host.start())
        XCTAssertEqual(status, .failed("Not available from Fondation yet."))
        XCTAssertEqual(MessageOutbox.shared.takeRejected(thread)?.text, "/feedback the words I said")
        XCTAssertEqual(takes.held[thread], [take])
    }

    func testAFeedbackThatArrivedDoesNotComeBack() async throws {
        let host = try LoopbackHost(answer: #"{"feedback_id":"fb_1","vendor":"Replay"}"#)
        defer { host.stop() }
        takes.hold(take, in: thread)
        await send("the words I said", to: try await host.start())
        XCTAssertEqual(status, .sent("fb_1"))
        XCTAssertNil(MessageOutbox.shared.takeRejected(thread))
        XCTAssertFalse(takes.ids.contains(take), "its audio is no longer needed")
    }
}
