import Foundation

/// One line of the account's "Machines" list. A Mac that runs both fondationd (a registered
/// host) and the Fondation app (an account device) appears once, with both records.
public struct AccountMachine: Identifiable, Equatable, Sendable {
    public var host: AccountHostRecord?
    public var device: AccountDeviceRecord?

    public init(host: AccountHostRecord?, device: AccountDeviceRecord?) {
        self.host = host
        self.device = device
    }

    public var id: String { host?.id ?? device?.id ?? "" }
    public var name: String { host?.name ?? device?.name ?? "" }
    public var isCurrent: Bool { device?.isCurrent ?? false }
    public var isPending: Bool { device?.status == "pending" }

    /// SF Symbol for the kind of machine.
    public var symbol: String {
        if let d = device {
            switch d.platform {
            // iPads registered as "ios" before the platform split: told apart by name.
            case "ios": return d.name.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone"
            case "ipados": return "ipad"
            case "macos": return "laptopcomputer"
            default: break
            }
        }
        let os = (host?.os ?? "").lowercased()
        if os.contains("mac") || os.contains("darwin") { return "laptopcomputer" }
        if os.contains("linux") { return "server.rack" }
        return "desktopcomputer"
    }

    /// Short secondary line: connection state of a host, then when it was linked or seen.
    public func detail(phase: AccountRelayTunnel.Phase?, now: Date = Date()) -> String {
        if let d = device, d.status == "pending" { return "Waiting for approval · code \(d.approvalCode)" }
        var parts: [String] = []
        if let h = host {
            switch phase {
            case .online?: parts.append("Connected")
            case .connecting?: parts.append("Connecting")
            case .failed?: parts.append("Tunnel error")
            default: parts.append(h.online ? "Online" : "Offline")
            }
            if let at = h.approvedAt { parts.append("Linked \(at.formatted(date: .abbreviated, time: .omitted))") }
        } else if let d = device {
            if let seen = d.lastSeenAt {
                parts.append("Seen \(seen.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
            } else if let at = d.approvedAt {
                parts.append("Approved \(at.formatted(date: .abbreviated, time: .omitted))")
            }
        }
        return parts.joined(separator: " · ")
    }
}

public enum AccountMachines {
    /// Hosts and live devices as one list. A device pairs with the host of the same name
    /// (the Mac app and its fondationd). This device first, then by name.
    public static func merge(hosts: [AccountHostRecord], devices: [AccountDeviceRecord]) -> [AccountMachine] {
        var free = devices.filter { $0.status != "revoked" && $0.status != "denied" }
        var out: [AccountMachine] = []
        for h in hosts {
            let key = normalize(h.name)
            if let i = free.firstIndex(where: { $0.platform != "ios" && normalize($0.name) == key }) {
                out.append(AccountMachine(host: h, device: free.remove(at: i)))
            } else {
                out.append(AccountMachine(host: h, device: nil))
            }
        }
        out += free.map { AccountMachine(host: nil, device: $0) }
        return out.sorted { a, b in
            if a.isCurrent != b.isCurrent { return a.isCurrent }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
