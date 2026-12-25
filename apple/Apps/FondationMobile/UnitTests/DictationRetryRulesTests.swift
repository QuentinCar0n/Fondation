import FondationKit
import XCTest
@testable import FondationMobile
@testable import FondationSpeech

/// Saved dictations on the iPhone and the iPad (#18): which ones the person sees, which ones are tried again and when,
/// and the draft that gets their words (MobileDictationRetries.swift).
@MainActor
final class DictationRetryRulesTests: XCTestCase {
    private let one = DictationPiece(start: 0, end: 1, text: "One.", state: .done, handedOver: true)
    private let gap = DictationPiece(start: 1, end: 2, state: .missing)
    private let start = Date()

    private func take(_ state: DictationRecording.State, _ pieces: [DictationPiece]? = nil, error: String? = nil, attempts: Int = 1) -> DictationRecording {
        var t = DictationRecording(originKey: "thr_a", originLabel: "A", language: .en)
        t.state = state; t.pieces = pieces; t.lastError = error; t.attempts = attempts; t.seconds = 2
        return t
    }

    // MARK: The list

    func testATakeStaysInTheListWhileItsDraftMissesWords() {
        let partial = take(.failed, [one, gap], error: "partial"), whole = take(.transcribed, [one]), failed = take(.failed, error: "transcription-failed")
        var short = take(.failed, error: "transcription-failed")
        short.seconds = 0.2
        func listed(away: Set<UUID> = [], held: Set<UUID> = []) -> [UUID] {
            MSSavedTakes.listed([partial, whole, failed, short], away: away, held: held).map(\.id)
        }
        XCTAssertEqual(listed(), [partial.id, whole.id, failed.id])
        XCTAssertEqual(listed(held: [partial.id, whole.id]), [partial.id, failed.id], "the draft has all the words of the second one")
        XCTAssertEqual(listed(away: [partial.id], held: [partial.id]), [whole.id, failed.id], "in progress, or on its way to the host")
    }

    func testWordsFoundSinceTheDraftTookTheTakeAreStillToGive() {
        var found = take(.transcribed, [one, DictationPiece(start: 1, end: 2, text: "Two.", state: .done)])
        found.deliveredAt = start
        found.transcribedAt = start.addingTimeInterval(60)
        XCTAssertFalse(MSSavedTakes.isWhole(found))
        found.deliveredAt = start.addingTimeInterval(60)
        XCTAssertTrue(MSSavedTakes.isWhole(found))
        XCTAssertFalse(MSSavedTakes.isWhole(take(.failed, error: "partial")), "an old version kept no list of what is missing")
    }

    func testTheBannerLeavesOutASilentTakeAndTheOneAtWork() {
        let a = take(.failed), busy = take(.failed), silent = take(.failed, error: "no-speech")
        XCTAssertEqual(MSSavedTakes.offered([a, busy, silent], transcribing: [busy.id], silent: { $0.id == silent.id }).map(\.id), [a.id])
    }

    // MARK: Which takes, and for whom

    /// The journal leaves out what an earlier run gave to a draft, because that draft can be gone. This one is there.
    func testATakeThatADraftStillHoldsIsTriedAgain() {
        let held = take(.failed, [one, gap], error: "partial"), whole = take(.failed, [one], error: "partial")
        let tired = take(.failed, [one, gap], error: "partial", attempts: MSSavedTakes.maxAttempts)
        let alone = take(.failed, [one, gap], error: "partial"), planned = take(.stopped)
        func ids(busy: Set<UUID> = []) -> Set<UUID> {
            MSSavedTakes.toRetry([held, whole, tired, alone, planned], planned: [planned.id], held: [held.id, whole.id, tired.id], busy: busy)
        }
        XCTAssertEqual(ids(), [held.id, planned.id])
        XCTAssertEqual(ids(busy: [planned.id]), [held.id])
    }

    func testTheWordsFollowTheDraftThatHoldsTheTake() {
        let t = take(.failed, [one, gap], error: "partial")
        XCTAssertEqual(MSSavedTakes.target(of: t, held: ["draft:p": [t.id]], onTheirWay: []), "draft:p")
        XCTAssertEqual(MSSavedTakes.target(of: t, held: ["thr_b": [UUID()]], onTheirWay: []), "thr_a")
        XCTAssertEqual(MSSavedTakes.target(of: t, held: ["message:run_1": [t.id]], onTheirWay: [t.id]), "thr_a", "nothing joins a message that left")
        var lost = t
        lost.originKey = nil
        XCTAssertNil(MSSavedTakes.target(of: lost, held: [:], onTheirWay: []))
    }

    func testAChatIsGoneOnlyWhenItsHostSaysSo() {
        let deleted = (status: 404, body: #"{"error":"thread not found"}"#)
        XCTAssertTrue(MSSavedTakes.isGone(known: false, elsewhere: false, answer: deleted))
        XCTAssertFalse(MSSavedTakes.isGone(known: true, elsewhere: false, answer: deleted), "listed, on screen or being created")
        XCTAssertFalse(MSSavedTakes.isGone(known: false, elsewhere: true, answer: deleted), "another Mac can have it")
        XCTAssertFalse(MSSavedTakes.isGone(known: false, elsewhere: false, answer: nil))
        XCTAssertFalse(MSSavedTakes.isGone(known: false, elsewhere: false, answer: (status: 0, body: "")), "no answer")
        XCTAssertFalse(MSSavedTakes.isGone(known: false, elsewhere: false, answer: (status: 404, body: #"{"error":"store is busy"}"#)))
        XCTAssertFalse(MSSavedTakes.isGone(known: false, elsewhere: false, answer: (status: 200, body: "thread not found")))
    }

    // MARK: When

    func testAReturnIsOneTryForAllAndWaitsForTheMac() {
        var clock = MSDictationRetryClock(returns: 3)
        XCTAssertFalse(clock.takesAll(now: start), "no reason yet")
        clock.returned(now: start) // the app starts
        XCTAssertFalse(clock.takesAll(now: start.addingTimeInterval(MSDictationRetryClock.patience - 1)), "the Mac has better engines")
        XCTAssertTrue(clock.takesAll(now: start.addingTimeInterval(MSDictationRetryClock.patience)), "it is not there")
        XCTAssertFalse(clock.takesAll(now: start.addingTimeInterval(600)), "one try")

        XCTAssertTrue(clock.links(connected: true, returns: 3, now: start.addingTimeInterval(601)))
        XCTAssertTrue(clock.takesAll(now: start.addingTimeInterval(601)), "the Mac is there")
        XCTAssertFalse(clock.links(connected: true, returns: 3, now: start.addingTimeInterval(602)))
        XCTAssertFalse(clock.links(connected: false, returns: 3, now: start.addingTimeInterval(603)), "a loss is no reason")
        XCTAssertFalse(clock.takesAll(now: start.addingTimeInterval(1200)))

        XCTAssertTrue(clock.links(connected: false, returns: 4, now: start.addingTimeInterval(1201)), "the network of the device")
        XCTAssertTrue(clock.takesAll(now: start.addingTimeInterval(1201 + MSDictationRetryClock.patience)))
    }

    func testATakeThatEndsWithoutAllItsWordsIsTriedOnce() {
        var clock = MSDictationRetryClock(returns: 0)
        let id = UUID(), rest = MSDictationRetryClock.rest
        clock.ended(id, now: start)
        XCTAssertEqual(clock.due(now: start.addingTimeInterval(rest - 1), away: []), [])
        XCTAssertEqual(clock.due(now: start.addingTimeInterval(rest), away: [id]), [], "on its way to the host")
        XCTAssertEqual(clock.due(now: start.addingTimeInterval(rest + 60), away: []), [id])
        XCTAssertEqual(clock.due(now: start.addingTimeInterval(rest + 120), away: []), [], "one try")
    }
}
