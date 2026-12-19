import Testing
@testable import FondationKit

/// SEC3: the composer sends the picked runtime mode as is, never a mode with more access.
struct RuntimeModesTests {
    @Test func keepsEachOfTheFourModes() {
        for mode in ["supervised", "auto_accept_edits", "auto", "full_access"] {
            #expect(RuntimeModes.validated(mode) == mode)
        }
        #expect(RuntimeModes.all == ["supervised", "auto_accept_edits", "auto", "full_access"])
    }

    @Test func autoAcceptEditsIsNotEscalatedToAuto() {
        #expect(RuntimeModes.validated("auto_accept_edits") == RuntimeModes.autoAcceptEdits)
    }

    @Test func anUnknownModeFallsBackToSupervised() {
        for mode in ["", "Auto", "full-access", "approval-required", "root"] {
            #expect(RuntimeModes.validated(mode) == RuntimeModes.supervised)
        }
    }
}
