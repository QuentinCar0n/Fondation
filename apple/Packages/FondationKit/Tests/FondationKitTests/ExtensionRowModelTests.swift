import Testing
@testable import FondationKit

struct ExtensionRowModelTests {
    static let jumpspace = ExtensionInfo(
        id: KnownExtension.jumpspace, name: "Jumpspace", summary: "Control your Mac from your iPhone or iPad.",
        enabled: true, canToggle: false,
        permissions: ExtensionPermissions(screenCapture: true, inputInjection: true, network: ["lan", "relay"]))

    @Test func permissionWordsForJumpspaceManifest() {
        let row = ExtensionRowModel(Self.jumpspace)
        #expect(row.permissionWords == ["Record the screen", "Control the mouse and keyboard", "Local network and Connect relay"])
        #expect(row.stateValue == "enabled")
        #expect(ExtensionRowModel(ExtensionInfo(id: "a", name: "A")).permissionsSummary == "No special permissions")
    }

    @Test func toggleDisabledWhenPolicyForces() {
        var info = ExtensionInfo(id: KnownExtension.automations, name: "Automations", policy: "forced_off")
        #expect(ExtensionRowModel(info).toggleDisabled)
        #expect(ExtensionRowModel(info).policyReason == "Turned off by your organization.")
        info.policy = "allowed"
        #expect(!ExtensionRowModel(info).toggleDisabled)
        #expect(ExtensionRowModel(info).policyReason == nil)
    }

    @Test func trippedStateLine() {
        let info = ExtensionInfo(id: "x", name: "X", state: "tripped")
        #expect(ExtensionRowModel(info).stateLine == "Stopped after repeated crashes")
    }

    /// The iPhone may turn a screen or input extension off, never on, through Connect.
    @Test func phoneDisablesButNeverEnablesScreenExtensions() {
        let on = ExtensionRowModel(Self.jumpspace)
        #expect(on.phoneCanToggle(on: false))
        #expect(!on.phoneCanToggle(on: true))
        var offInfo = Self.jumpspace
        offInfo.enabled = false
        let off = ExtensionRowModel(offInfo)
        #expect(!off.phoneCanToggle(on: true))
        #expect(off.phoneLockedText == "Turn this on from the Mac.")
        var direct = Self.jumpspace
        direct.canToggle = true
        #expect(ExtensionRowModel(direct).phoneCanToggle(on: true))
    }
}
