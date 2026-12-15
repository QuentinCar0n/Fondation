import Foundation
import Testing

@testable import ComputerHelperCore

struct TakeoverTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func ownEventsAreIgnoredByTakeoverDetector() {
        var d = TakeoverDetector()
        #expect(EventMarker.value == 0x464F_4E44)
        let r1 = d.observe(userData: EventMarker.value, at: t0, turnActive: true)
        #expect(!r1)
        #expect(!d.takenOver)
        #expect(d.lastUserEvent == nil)
    }

    @Test func realEventDuringTurnTriggersTakeover() {
        var d = TakeoverDetector()
        let r2 = d.observe(userData: 0, at: t0, turnActive: true)
        #expect(r2)
        #expect(d.takenOver)
        #expect(d.lastUserEvent == t0)
        #expect(d.lastUserEventMs == 1_800_000_000_000)
        // Already taken over: not a new start, time still moves.
        let r3 = d.observe(userData: 7, at: t0 + 5, turnActive: true)
        #expect(!r3)
        #expect(d.lastUserEvent == t0 + 5)
        d.clear()
        #expect(!d.takenOver)
        #expect(d.lastUserEvent == t0 + 5)
    }

    @Test func eventsOutsideTurnAreIgnored() async {
        var d = TakeoverDetector()
        let r4 = d.observe(userData: 0, at: t0, turnActive: false)
        #expect(!r4)
        #expect(!d.takenOver)

        // In the state: no banner, a paused banner or a stop means no active turn.
        let state = HelperState()
        #expect(await !state.observeUserEvent(userData: 0, at: t0))
        await state.setBanner(BannerState(botName: "Ada", phase: .paused))
        #expect(await !state.observeUserEvent(userData: 0, at: t0))
        await state.setBanner(BannerState(botName: "Ada", phase: .running))
        await state.setStopped(true)
        #expect(await !state.observeUserEvent(userData: 0, at: t0))
        #expect(await !state.takeover.takenOver)
        // Idle time still follows the user while no turn runs.
        #expect(await state.takeover.lastUserEvent == t0)
    }

    @Test func autoResumeAfter120sIdle() {
        var d = TakeoverDetector()
        #expect(d.shouldAutoResume(now: t0))
        _ = d.observe(userData: 0, at: t0, turnActive: true)
        #expect(!d.shouldAutoResume(now: t0 + 119))
        #expect(d.shouldAutoResume(now: t0 + 120))
        #expect(!d.shouldAutoResume(now: t0 + 30, after: 60))
    }
}
