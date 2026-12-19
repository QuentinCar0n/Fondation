import Testing
@testable import FondationKit

/// The Mac's New tab launcher and its ⌥⌘ shortcuts: Device follows "Use devices" in both modes.
struct PanelSurfaceOfferTests {
    private enum S: Equatable { case diff, files, terminal, browser, pullRequest, device, subagents }
    private let order: [S] = [.diff, .files, .terminal, .browser, .pullRequest, .device, .subagents]
    private func advanced(_ s: S) -> Bool { s == .pullRequest || s == .device || s == .subagents }

    private func offered(advanced mode: Bool, hub: Bool) -> [S] {
        PanelSurfaceOffer.offered(order: order, advancedMode: mode, isAdvanced: advanced, device: .device, deviceHub: hub)
    }

    @Test func simpleModeListsDeviceWhenDevicesAreOn() {
        #expect(offered(advanced: false, hub: true) == [.diff, .files, .terminal, .browser, .device])
    }

    @Test func simpleModeHidesDeviceWhenDevicesAreOff() {
        #expect(offered(advanced: false, hub: false) == [.diff, .files, .terminal, .browser])
    }

    @Test func advancedModeKeepsTheDisplayOrder() {
        #expect(offered(advanced: true, hub: true) == order)
    }

    @Test func advancedModeHidesDeviceWhenDevicesAreOff() {
        #expect(offered(advanced: true, hub: false) == [.diff, .files, .terminal, .browser, .pullRequest, .subagents])
    }
}

/// Device panel banners: one short sentence, never a raw simctl dump.
struct DeviceErrorTextTests {
    @Test func unreachableServer() {
        #expect(DeviceErrorText.readable("The device host is unreachable.").hasPrefix("Can't reach the Fondation server"))
    }

    @Test func alreadyBooted() {
        let raw = """
        An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):
        Unable to boot device in current state: Booted
        """
        #expect(DeviceErrorText.readable(raw) == "This device is already running.")
    }

    @Test func invalidDevice() {
        #expect(DeviceErrorText.readable("Invalid device: 1234") == "This device is no longer available. Refresh devices.")
    }

    @Test func missingXcode() {
        #expect(DeviceErrorText.readable("xcrun: error: unable to find utility \"simctl\", not a developer tool").contains("Install Xcode"))
    }

    @Test func keepsTheUsefulLineOfAnUnknownError() {
        let raw = """
        An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=60):
        Simulator device failed to complete the requested operation. Underlying error: Operation timed out
        """
        #expect(DeviceErrorText.readable(raw) == "Simulator device failed to complete the requested operation.")
    }

    @Test func cutsLongText() {
        let out = DeviceErrorText.readable(String(repeating: "x", count: 400))
        #expect(out.count == DeviceErrorText.limit)
        #expect(out.hasSuffix("…"))
    }

    @Test func emptyText() {
        #expect(DeviceErrorText.readable("  \n") == "The device action failed. Try again.")
    }
}
