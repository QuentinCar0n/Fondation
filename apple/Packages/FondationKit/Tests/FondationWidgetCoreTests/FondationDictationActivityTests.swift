import Foundation
import Testing
@testable import FondationWidgetCore

/// Live Activity of a dictation (#19): what it says once the app is gone, how often its date is sent again, and
/// what it says at the end of a take.
@Suite struct FondationDictationActivityTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func staleDate(_ status: String, pausedAt: Date? = nil, now: Date) -> Date? {
        FondationDictationFreshness.staleDate(status, pausedAt: pausedAt, maxPause: 600, now: now)
    }

    @Test func headlines() {
        #expect(FondationDictationText.headline("starting") == "Starting\u{2026}")
        #expect(FondationDictationText.headline("recording") == "Recording")
        #expect(FondationDictationText.headline("stopped") == "Recording stopped")
    }

    /// No news from the app: nothing looks like a take in progress any more, no time, no buttons.
    @Test func nothingRecordsOnceTheContentIsStale() {
        for s in ["starting", "recording", "warning", "paused", "transcribing", "done", "saved", "stopped"] {
            let shown = FondationDictationText.stale(s).status
            #expect(FondationDictationText.isFinal(shown), "\(s)")
            #expect(!FondationDictationText.isOpen(shown), "\(s)")
        }
        for s in ["recording", "warning", "paused"] {
            #expect(FondationDictationText.stale(s).status == "stopped")
            #expect(FondationDictationText.stale(s).message == "Transcribes when you open Fondation")
        }
        #expect(FondationDictationText.stale("transcribing").status == "saved")
        #expect(FondationDictationText.stale("starting").message == nil) // the microphone gave nothing to transcribe
        #expect(FondationDictationText.stale("done").status == "done")
    }

    @Test func aKillShowsWithinTwentySeconds() {
        for s in ["starting", "recording", "warning", "transcribing"] {
            #expect(staleDate(s, now: t0) == t0.addingTimeInterval(20))
        }
    }

    /// iOS can suspend the app during a pause: one date, just after the end of the longest pause.
    @Test func aPauseKeepsItsDate() {
        let first = staleDate("paused", pausedAt: t0, now: t0)
        #expect(first == t0.addingTimeInterval(620))
        #expect(staleDate("paused", pausedAt: t0, now: t0.addingTimeInterval(300)) == first)
        #expect(!FondationDictationFreshness.mustRenew(first, sent: first))
        // Resumed: back to a date close by, sent at once with the new status.
        #expect(staleDate("recording", now: t0.addingTimeInterval(300)) == t0.addingTimeInterval(320))
    }

    @Test func anEndedTakeNeverGoesStale() {
        for s in ["done", "saved", "stopped"] { #expect(staleDate(s, now: t0) == nil) }
        #expect(!FondationDictationFreshness.mustRenew(nil, sent: t0))
    }

    /// Ten minutes in another app where nothing changes, with a turn of the app every 0.4 s: the date never comes
    /// close, and iOS gets few updates.
    @Test func aTakeWithNoNewsStaysFreshWithFewUpdates() {
        var sent: Date?
        var updates = 0
        var closest = TimeInterval.infinity
        for turn in 0..<1500 {
            let now = t0.addingTimeInterval(Double(turn) * 0.4)
            let date = staleDate("recording", now: now)
            if FondationDictationFreshness.mustRenew(date, sent: sent) {
                sent = date
                updates += 1
            }
            closest = min(closest, sent?.timeIntervalSince(now) ?? 0)
        }
        #expect(closest > 15)
        #expect(updates > 100 && updates <= 151)
    }

    @Test func clockTexts() {
        #expect([0, 83, 623, 3723, -4].map(FondationDictationText.clock) == ["0:00", "1:23", "10:23", "1:02:03", "0:00"])
    }

    @Test func theAppSaysAnEndInOneLine() {
        #expect(FondationDictationText.ended("Microphone unavailable") == "Recording stopped: microphone unavailable")
        #expect(FondationDictationText.ended("Paused for 10 minutes, dictation saved")
            == "Recording stopped: paused for 10 minutes, dictation saved")
    }

    /// An end nobody asked for says why, for ten minutes when the person is in another app.
    @Test func anEndNobodyAskedForSaysWhy() {
        let away = FondationDictationEnd(reason: "Microphone unavailable", empty: false, kept: false, away: true)
        #expect(away.status == "stopped")
        #expect(away.message == "Microphone unavailable")
        #expect(away.stays == 600)
        // In the app, its banner says it too.
        #expect(FondationDictationEnd(reason: "Microphone unavailable", empty: false, kept: true, away: false).stays == 4)
        // A start that failed once the person had left: no audio, but a reason.
        #expect(FondationDictationEnd(reason: "Mic blocked", empty: true, kept: false, away: true) ==
            FondationDictationEnd(reason: "Mic blocked", empty: false, kept: true, away: true))
    }

    @Test func theOtherEndsStayShort() {
        let done = FondationDictationEnd(reason: nil, empty: false, kept: false, away: true)
        #expect(done.status == "done")
        #expect(done.message == nil)
        #expect(done.stays == 4)
        #expect(FondationDictationEnd(reason: nil, empty: false, kept: true, away: true).status == "saved")
        #expect(FondationDictationEnd(reason: nil, empty: true, kept: false, away: true).stays == 0) // cancelled
    }
}
