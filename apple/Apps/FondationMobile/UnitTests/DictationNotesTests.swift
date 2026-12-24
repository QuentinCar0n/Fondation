import FondationKit
import SwiftUI
import XCTest
@testable import FondationMobile
@testable import FondationSpeech

/// What the composer says of a dictation, during the take and after Stop (#18, MobileDictationNotes.swift), and what the
/// banner over the app says of the same take elsewhere.
@MainActor
final class DictationNotesTests: XCTestCase {
    private let calm = MobileDictationNote.trouble(.connection(saved: true))

    private func take(_ state: DictationRecording.State = .failed, waits: Bool = false, error: String = "transcription-failed") -> DictationRecording {
        var t = DictationRecording(originKey: "thr_a", originLabel: "A", language: .en)
        t.state = state; t.waits = waits; t.lastError = error; t.attempts = 1; t.seconds = 12
        return t
    }

    /// From the cut to the words: one line, the same one, with no step where it says something else or nothing.
    func testTheCalmLineStaysAfterStop() {
        var last = MobileDictationNote.Last(phase: .recording, trouble: .connection(saved: true))
        XCTAssertEqual(MobileDictationNote.of(last, after: nil), calm)
        last.phase = .finishing
        XCTAssertEqual(MobileDictationNote.of(last, after: nil), calm)
        last = .init(endedWaiting: true, error: .transcriptionFailed, isRead: false)
        XCTAssertEqual(MobileDictationNote.of(last, after: nil), calm)
        last = .init(error: .transcriptionFailed)
        XCTAssertEqual(MobileDictationNote.of(last, after: .waits), calm)
        XCTAssertEqual(MobileDictationNote.of(nil, after: .waits), calm, "its chat, after a new take somewhere else")
        XCTAssertNil(MobileDictationNote.of(nil, after: nil), "another chat, and the home")
    }

    func testARealFailureKeepsItsLengthAndRetry() {
        let failed = take()
        XCTAssertEqual(MobileDictationNote.of(.init(error: .transcriptionFailed), after: .failed(failed)), .failed(failed))
        XCTAssertNil(MobileDictationNote.of(.init(error: .transcriptionFailed, isRead: false), after: nil), "the list says it in a moment")
        XCTAssertEqual(MobileDictationNote.of(.init(error: .transcriptionFailed), after: nil), .error(.transcriptionFailed), "no audio was kept")
        XCTAssertEqual(MobileDictationNote.of(.init(error: .microphoneBlocked), after: .waits), .error(.microphoneBlocked))
        XCTAssertNil(MobileDictationNote.of(.init(phase: .recording), after: .failed(failed)), "a new take has the composer")
    }

    /// One message for one cut: the chip under the header leaves it to this line, and to no other one.
    func testOnlyTheLineAboutTheConnectionReplacesTheChip() {
        XCTAssertTrue(calm.saysConnection)
        XCTAssertTrue(MobileDictationNote.trouble(.connection(saved: false)).saysConnection)
        for other in [MobileDictationNote.trouble(.engine), .trouble(.storage(full: true)), .failed(take()), .error(.noSpeech)] {
            XCTAssertFalse(other.saysConnection)
        }
    }

    func testTheBannerSaysThatATakeWaits() {
        let a = take(waits: true), b = take(waits: true), failed = take(), part = take(error: "partial"), ready = take(.transcribed)
        func banner(_ takes: [DictationRecording]) -> String? { MSSavedTakes.banner(takes) { $0.waitsForConnection() }?.text }
        XCTAssertEqual(banner([a]), "1 dictation waits for the connection")
        XCTAssertEqual(banner([a, b]), "2 dictations wait for the connection")
        XCTAssertEqual(MSSavedTakes.banner([a]) { $0.waitsForConnection() }?.calm, true)
        XCTAssertEqual(banner([a, failed]), "1 dictation not transcribed", "the one that needs the person")
        XCTAssertEqual(banner([part]), "1 dictation partly transcribed")
        XCTAssertEqual(banner([ready, ready]), "2 dictations ready to add")
        XCTAssertNil(banner([]))
        XCTAssertEqual(MSSavedTakes.offered([a, failed], transcribing: [], said: [a.id]), [failed])
    }

    /// The line never makes the composer wider, and its words are whole at the largest text of a narrow iPhone.
    func testTheFailedLineFitsANarrowIPhone() {
        func size(_ text: DynamicTypeSize, width: CGFloat) -> CGSize {
            let line = MobileDictationNoteLine(note: .failed(take()), onSettings: {}, onRecord: {}).environment(\.dynamicTypeSize, text)
            return UIHostingController(rootView: line).sizeThatFits(in: CGSize(width: width, height: 2000))
        }
        for text in [DynamicTypeSize.large, .accessibility1, .accessibility5] {
            XCTAssertLessThanOrEqual(size(text, width: 288).width, 288, "\(text)")
        }
        XCTAssertEqual(size(.large, width: 370).height, 44, accuracy: 1, "one row when there is room")
        XCTAssertGreaterThan(size(.accessibility5, width: 288).height, 80, "the words first, then the buttons")
    }
}
