import Foundation
import Testing
@testable import FondationJumpspace

/// Guided remote desktop setup on the Mac: unknown, missing, ready and stale states.
struct HelperPermissionSetupTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    @Test func unknownUntilTheHelperAnswers() {
        var s = HelperPermissionSetup()
        #expect(s.summary(now: t0) == .checking)
        #expect(s.state(.screenRecording, now: t0) == .unknown)
        s.update(running: false, screenRecording: nil, accessibility: nil, now: t0)
        #expect(s.summary(now: at(5)) == .checking)
        #expect(s.state(.accessibility, now: at(5)) == .unknown)
        // Never "Known once the helper is running": past the timeout the page says it plainly.
        #expect(s.summary(now: at(HelperPermissionSetup.helperTimeout)) == .helperOff)
        #expect(s.summary(now: at(HelperPermissionSetup.helperTimeout)).title == "Fondation Computer Helper is not responding")
    }

    @Test func aDaemonThatDoesNotReportAPermissionIsStillChecking() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: true, accessibility: nil, now: t0)
        #expect(s.summary(now: t0) == .checking)
        #expect(s.state(.accessibility, now: t0) == .unknown)
    }

    @Test func countsWhatIsLeftThenReady() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: false, accessibility: false, now: t0)
        #expect(s.summary(now: t0) == .left(2))
        #expect(s.summary(now: t0).title == "2 permissions left")
        #expect(s.next(now: t0) == .screenRecording)
        s.update(running: true, screenRecording: true, accessibility: false, now: at(1))
        #expect(s.summary(now: at(1)).title == "1 permission left")
        #expect(s.next(now: at(1)) == .accessibility)
        s.update(running: true, screenRecording: true, accessibility: true, now: at(2))
        #expect(s.summary(now: at(2)) == .ready)
        #expect(s.summary(now: at(2)).title == "Remote desktop is ready")
        #expect(s.next(now: at(2)) == nil)
    }

    @Test func helperStoppingForgetsThePermissions() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: true, accessibility: true, now: t0)
        s.update(running: false, screenRecording: nil, accessibility: nil, now: at(1))
        #expect(s.state(.screenRecording, now: at(1)) == .unknown)
        #expect(s.summary(now: at(1)) == .checking)
    }

    @Test func accessibilityStaysOffAfterComingBackIsStale() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: true, accessibility: false, now: t0)
        s.asked(.accessibility, at: t0)
        #expect(s.state(.accessibility, now: at(3)) == .missing)
        s.returned(at: at(10))
        #expect(s.state(.accessibility, now: at(12)) == .missing)
        #expect(s.state(.accessibility, now: at(10 + HelperPermissionSetup.staleDelay)) == .stale)
        #expect(s.hasStale(now: at(20)))
        // Stale still counts as left.
        #expect(s.summary(now: at(20)) == .left(1))
        // Turning it off and on again works: the row ticks green and the stale mark goes.
        s.update(running: true, screenRecording: true, accessibility: true, now: at(21))
        #expect(s.state(.accessibility, now: at(21)) == .granted)
        #expect(!s.hasStale(now: at(21)))
        #expect(s.askedAt[.accessibility] == nil)
    }

    @Test func staleWithoutAReturnAfterTheFallback() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: true, accessibility: false, now: t0)
        s.asked(.accessibility, at: t0)
        #expect(s.state(.accessibility, now: at(HelperPermissionSetup.staleFallback - 1)) == .missing)
        #expect(s.state(.accessibility, now: at(HelperPermissionSetup.staleFallback)) == .stale)
    }

    @Test func screenRecordingRelaunchesTheHelperBeforeCallingItStale() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: false, accessibility: true, now: t0)
        #expect(!s.needsRelaunch(now: t0))
        s.asked(.screenRecording, at: t0)
        s.returned(at: at(10))
        #expect(!s.needsRelaunch(now: at(11)))
        #expect(s.needsRelaunch(now: at(10 + HelperPermissionSetup.relaunchDelay)))
        // Not stale before the relaunch, however long.
        #expect(s.state(.screenRecording, now: at(100)) == .missing)
        s.relaunched(.screenRecording, at: at(12))
        #expect(!s.needsRelaunch(now: at(13)))
        // The relaunch: off for a moment, then back.
        s.update(running: false, screenRecording: nil, accessibility: nil, now: at(12.5))
        #expect(s.state(.screenRecording, now: at(12.5)) == .unknown)
        s.update(running: true, screenRecording: false, accessibility: true, now: at(14))
        #expect(s.state(.screenRecording, now: at(14)) == .missing)
        #expect(s.state(.screenRecording, now: at(12 + HelperPermissionSetup.staleDelay)) == .stale)
    }

    @Test func screenRecordingGrantedAfterTheRelaunchIsReady() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: false, accessibility: true, now: t0)
        s.asked(.screenRecording, at: t0)
        s.returned(at: at(5))
        s.relaunched(.screenRecording, at: at(8))
        s.update(running: true, screenRecording: true, accessibility: true, now: at(10))
        #expect(s.summary(now: at(10)) == .ready)
        #expect(!s.needsRelaunch(now: at(30)))
    }

    @Test func askingAgainResetsTheStaleClock() {
        var s = HelperPermissionSetup()
        s.update(running: true, screenRecording: true, accessibility: false, now: t0)
        s.asked(.accessibility, at: t0)
        s.returned(at: at(1))
        #expect(s.state(.accessibility, now: at(30)) == .stale)
        s.asked(.accessibility, at: at(30))
        #expect(s.state(.accessibility, now: at(31)) == .missing)
    }

    @Test func permissionLinksAndHelperKinds() {
        #expect(HelperSetupPermission.screenRecording.settingsURL?.absoluteString
            == "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        #expect(HelperSetupPermission.accessibility.settingsURL?.absoluteString
            == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        #expect(HelperSetupPermission.allCases.map(\.helperArgument) == ["screen-recording", "accessibility"])
    }
}
