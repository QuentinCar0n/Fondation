import Foundation

/// What one row of Settings > Extensions shows (Mac and iOS), in plain words.
public struct ExtensionRowModel: Equatable, Sendable, Identifiable {
    public let info: ExtensionInfo
    public var id: String { info.id }

    public init(_ info: ExtensionInfo) { self.info = info }

    /// Accessibility value of the row: "enabled" or "disabled".
    public var stateValue: String { info.enabled ? "enabled" : "disabled" }

    /// The permission list in plain words, in a fixed order.
    public var permissionWords: [String] {
        var out: [String] = []
        let p = info.permissions
        if p.screenCapture { out.append("Record the screen") }
        if p.inputInjection { out.append("Control the mouse and keyboard") }
        let net = Set(p.network)
        switch (net.contains("lan"), net.contains("relay")) {
        case (true, true): out.append("Local network and Connect relay")
        case (true, false): out.append("Local network")
        case (false, true): out.append("Connect relay")
        default: break
        }
        let other = p.network.filter { $0 != "lan" && $0 != "relay" }
        if !other.isEmpty { out.append("Network: " + other.joined(separator: ", ")) }
        return out
    }

    /// One line for the permissions disclosure label.
    public var permissionsSummary: String {
        permissionWords.isEmpty ? "No special permissions" : permissionWords.joined(separator: ", ")
    }

    /// The switch is locked by managed policy.
    public var toggleDisabled: Bool { info.policyLocked }

    /// Why the switch is locked, shown under it.
    public var policyReason: String? {
        switch info.policy {
        case "forced_on": "Kept on by your organization."
        case "forced_off": "Turned off by your organization."
        default: nil
        }
    }

    /// "Stopped after repeated crashes" when the circuit breaker tripped.
    public var stateLine: String? { info.isTripped ? "Stopped after repeated crashes" : nil }

    /// On iPhone: the switch shows when the daemon lets this caller flip it. An extension with
    /// screen or input access may be turned off from the phone but only turned on from the Mac.
    public func phoneCanToggle(on: Bool) -> Bool {
        guard !toggleDisabled else { return false }
        if info.canToggle { return true }
        // Turning off never grants anything: allowed from the phone even through Connect.
        return !on && info.enabled && info.permissions.touchesScreenOrInput
    }

    /// Text in place of the switch on iPhone when it cannot be flipped here.
    public var phoneLockedText: String? {
        if let policyReason { return policyReason }
        if !info.canToggle && !info.enabled && info.permissions.touchesScreenOrInput { return "Turn this on from the Mac." }
        if !info.canToggle && !info.permissions.touchesScreenOrInput { return "Change this on the Mac." }
        return nil
    }
}
