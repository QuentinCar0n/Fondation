import Foundation
import Testing
@testable import FondationKit

/// The IOS-7 reference table (Haptics.swift): each strong moment plays its level.
@MainActor
struct HapticsTests {
    @Test func momentTable() {
        let expected: [Haptics.Moment: Haptics.Level] = [
            .send: .confirm, .stop: .confirm, .swipe: .confirm,
            .approve: .success, .turnDone: .success,
            .decline: .warning, .failure: .error, .switchChoice: .select,
        ]
        for moment in Haptics.Moment.allCases {
            #expect(moment.level == expected[moment], "\(moment)")
        }
    }

    @Test func approvalModes() {
        #expect(Haptics.Moment.approval(mode: "once") == .approve)
        #expect(Haptics.Moment.approval(mode: "session") == .approve)
        #expect(Haptics.Moment.approval(mode: "deny") == .decline)
        #expect(Haptics.Moment.approval(mode: "Decline") == .decline)
    }

    @Test func turnEnd() {
        #expect(Haptics.Moment.turnEnd(from: "running", to: "idle") == .turnDone)
        #expect(Haptics.Moment.turnEnd(from: "awaiting_approval", to: "completed") == .turnDone)
        #expect(Haptics.Moment.turnEnd(from: "running", to: "failed") == .failure)
        // Stopped by the user: the Stop button already gave its haptic.
        #expect(Haptics.Moment.turnEnd(from: "running", to: "interrupted") == nil)
        // Still working, or not a turn end.
        #expect(Haptics.Moment.turnEnd(from: "running", to: "awaiting_approval") == nil)
        #expect(Haptics.Moment.turnEnd(from: "idle", to: "idle") == nil)
    }

    @Test func motionFadesUnderReduceMotion() {
        #expect(FMotion.pick(true, FMotion.bounce) == FMotion.fade)
    }
}
