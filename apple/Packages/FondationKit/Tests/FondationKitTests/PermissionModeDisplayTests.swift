import Testing
@testable import FondationKit

/// THR-3: the composer shield chip shows the mode that is sent, never another one.
struct PermissionModeDisplayTests {
    @Test func eachOfTheFourModesKeepsItsRawValue() {
        #expect(PermissionModeDisplay.all.map(\.mode) == RuntimeModes.all)
        for mode in RuntimeModes.all { #expect(PermissionModeDisplay(mode).mode == mode) }
    }

    @Test func onlyFullAccessIsAWarning() {
        #expect(PermissionModeDisplay.all.filter(\.isWarning).map(\.mode) == [RuntimeModes.fullAccess])
        #expect(PermissionModeDisplay(RuntimeModes.fullAccess).systemImage == "exclamationmark.shield.fill")
    }

    @Test func anUnknownModeReadsAsSupervised() {
        let d = PermissionModeDisplay("root")
        #expect(d.mode == RuntimeModes.supervised)
        #expect(d.chipTitle == "Ask first")
        #expect(d.systemImage == "checkmark.shield")
    }

    @Test func autoAcceptEditsIsNotShownAsAuto() {
        #expect(PermissionModeDisplay(RuntimeModes.autoAcceptEdits).title == "Auto-accept edits")
    }
}
