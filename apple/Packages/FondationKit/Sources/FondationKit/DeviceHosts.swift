import SwiftUI

/// One device host of Settings > Devices as the daemon lists it (`GET /api/devices/hosts`).
public struct DeviceHostEntry: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    /// `ssh`, `simlock` or `expo`.
    public let kind: String
    public let label: String
    /// `ready` or `unreachable`.
    public let status: String
    public let message: String?
    public let devices: [DeviceInfo]

    public init(id: String, kind: String, label: String, status: String, message: String?, devices: [DeviceInfo]) {
        self.id = id; self.kind = kind; self.label = label; self.status = status; self.message = message; self.devices = devices
    }

    public var reachable: Bool { status == "ready" }

    /// Short name of the host's kind, shown next to its label.
    public var kindTitle: String {
        switch kind {
        case "ssh": return "SSH"
        case "simlock": return "Simlock"
        case "expo": return "Expo"
        default: return kind
        }
    }
}

struct DeviceHostList: Codable { let hosts: [DeviceHostEntry] }

/// Device panel: one section per configured host, under This machine's simulators. A host's
/// devices are listed with their state; an unreachable host says why in one sentence.
struct DeviceHostSections: View {
    @Environment(\.colorScheme) private var scheme
    let hosts: [DeviceHostEntry]
    let onRetry: () -> Void

    var body: some View {
        ForEach(hosts) { h in section(h) }
    }

    private func section(_ h: DeviceHostEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(h.label, systemImage: h.kind == "ssh" ? "server.rack" : "cloud")
                    .font(.system(size: 14)).foregroundStyle(FStyle.text(scheme)).lineLimit(1)
                Text(h.kindTitle).font(.system(size: 11, weight: .medium)).foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.horizontal, 6).frame(height: 18)
                    .background(Capsule().fill(FStyle.pill(scheme)))
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(h.reachable ? FStyle.added : FondationPalette.amber).frame(width: 6, height: 6)
                    Text(h.reachable ? "Connected" : "Unreachable").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                }
                .accessibilityElement(children: .combine)
            }
            if !h.devices.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(h.devices.enumerated()), id: \.element.id) { i, d in
                        if i > 0 { Rectangle().fill(FStyle.divider(scheme)).frame(height: 1) }
                        row(d, host: h)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(FStyle.cardBg(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(FStyle.divider(scheme), lineWidth: 1))
            }
            if let m = h.message {
                HStack(spacing: 8) {
                    Text(m).font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !h.reachable {
                        DevOutlineButton(title: "Retry", small: true) { onRetry() }
                            .accessibilityLabel("Retry \(h.label)")
                    }
                }
            }
        }
        .padding(.top, 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.panel.device.host")
        .accessibilityValue(h.status)
    }

    private func row(_ d: DeviceInfo, host: DeviceHostEntry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "iphone").font(.system(size: 13)).foregroundStyle(FStyle.textMuted(scheme))
                .frame(width: 30, height: 30)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
            VStack(alignment: .leading, spacing: 2) {
                Text(d.name).font(.system(size: 14)).foregroundStyle(FStyle.textStrong(scheme)).lineLimit(1)
                Text("\(host.label) · \(d.runtime) · \(d.state == "Booted" ? "Running" : "Stopped")")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
            }
            Spacer()
            // Not a button: the panel streams and drives this Mac's simulators only, so a remote
            // device says where to see it instead of offering a tap that does nothing.
            Text("View on that Mac").font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme)).lineLimit(1)
        }
        .padding(.horizontal, 14)
        .frame(height: 60)
        .help("Listed from \(host.label). Open it on that Mac: the live screen and input work on this Mac's simulators only.")
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fd.panel.device.hostRow")
    }
}
