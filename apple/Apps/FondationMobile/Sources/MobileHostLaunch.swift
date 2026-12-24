import FondationKit
import SwiftUI

/// Under a Fondation Connect machine: "Start Fondation on <Mac>" when the machine does not
/// answer, "Open Fondation on <Mac>" when its daemon answers but the app is closed, with live
/// progress (reaching the Mac, opening the app, waiting for it). See `HostLaunchFlow`.
struct MobileHostLaunchRow: View {
    let host: AccountHostRecord
    @State private var flow = HostLaunchFlow()
    @State private var account = AccountStore.shared

    private var phase: AccountRelayTunnel.Phase? { account.tunnelPhases[host.id] }
    private var online: Bool { phase == .online }

    var body: some View {
        VStack(spacing: 0) { // not a Group: an empty one never runs its .task
            if flow.step != .idle {
                MSSeparator()
                progressRow
            } else if !online && !host.online {
                MSSeparator()
                actionRow("Start Fondation on \(host.name)", "Wakes the connection and opens Fondation. Needs \"Keep reachable when Fondation is closed\" on the Mac.", icon: "power")
            } else if online && flow.appRunning == false {
                MSSeparator()
                actionRow("Open Fondation on \(host.name)", "The Mac is reachable but the app is closed.", icon: "macwindow")
            }
        }
        .task(id: online) { if online { await flow.refresh(host: host) } }
    }

    private func actionRow(_ label: String, _ detail: String, icon: String) -> some View {
        Button { flow.start(host: host) } label: {
            MSRowLayout(icon: icon, label: label) { MSChevron() }
                .contentShape(Rectangle())
        }
        .buttonStyle(MSPressStyle())
        .accessibilityHint(detail)
        .accessibilityIdentifier("account.host.start.\(host.name)")
    }

    private var progressRow: some View {
        let (label, detail): (String, String) = {
            switch flow.step {
            case .reaching: return ("Reaching \(host.name)…", "\(flow.elapsed) s")
            case .opening: return ("Opening Fondation…", "")
            case .waitingForApp: return ("Waiting for Fondation…", "\(flow.elapsed) s")
            case .done: return ("Fondation is open on \(host.name)", "")
            case .unreachable: return ("\(host.name) does not answer", "Asleep or off. Turn on Keep reachable on the Mac.")
            case .failed(let m): return ("Could not start Fondation", m)
            case .idle: return ("", "")
            }
        }()
        return MSRowLayout(icon: flow.isRunning ? nil : (flow.step == .done ? "checkmark.circle" : "exclamationmark.triangle"), label: label, description: detail.isEmpty ? nil : detail) {
            if flow.isRunning {
                ProgressView().controlSize(.small)
            } else {
                Button("OK") { flow.cancel() }.textFont(MSType.body)
            }
        }
        .accessibilityIdentifier("account.host.launch.progress")
    }
}
