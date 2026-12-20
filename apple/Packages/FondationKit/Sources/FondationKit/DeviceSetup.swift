import SwiftUI

/// Assistant "Set up devices" (DeviceSetup) : Device hub (Enable device hub),
/// Simulators (Check simulator support), Agent access (Allow agents to control devices),
/// avec Back / Continue / Done. Fondation n'installe rien : le hub est la route
/// /api/devices du démon et la vérification lit la liste simctl.
struct DeviceSetupView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    let onDone: () -> Void

    @State private var agentControl = false
    @State private var step = 0
    @State private var hubState: Phase = .idle
    @State private var simState: Phase = .idle
    @State private var saving = false

    enum Phase: Equatable { case idle, working, ready, failed }

    private static let steps = ["Device hub", "Simulators", "Agent access"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Set up devices").font(.system(size: 16, weight: .semibold)).foregroundStyle(FStyle.textStrong(scheme))
                    Text("Review what runs on this environment before using simulators and emulators.")
                        .font(.system(size: 12.5)).foregroundStyle(FStyle.textMuted(scheme))
                }
                HStack(spacing: 6) {
                    ForEach(Array(Self.steps.enumerated()), id: \.offset) { i, title in
                        Text(title)
                            .font(.system(size: 11.5, weight: i == step ? .semibold : .regular))
                            .foregroundStyle(i == step ? FStyle.textStrong(scheme) : FStyle.textMuted(scheme))
                            .padding(.horizontal, 8).frame(height: 22)
                            .background(i == step ? FStyle.pill(scheme) : .clear, in: Capsule())
                    }
                }
                Group {
                    switch step {
                    case 0: hubStep
                    case 1: simStep
                    default: accessStep
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(FStyle.cardBg(scheme)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(FStyle.cardBorder(scheme), lineWidth: 1))
                HStack(spacing: 8) {
                    if step > 0 {
                        DevOutlineButton(title: "Back", small: true, ghost: true) { step -= 1 }
                    }
                    Spacer()
                    if step < Self.steps.count - 1 {
                        DevOutlineButton(title: "Continue", small: true) { step += 1 }
                            .disabled(!canContinue)
                    } else {
                        DevOutlineButton(title: "Done", small: true) {
                            UserDefaults.standard.set(true, forKey: "pref.devices.setupDone")
                            onDone()
                        }
                    }
                }
            }
            .padding(.horizontal, 26).padding(.top, 28)
        }
        .task {
            if let d = await store.fetchKV("devices.agent_access"), let v = try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed) as? Bool {
                agentControl = v
            } else {
                agentControl = true
            }
        }
    }

    /// Name of the machine running the daemon, as the setup names it.
    static var hostName: String {
        #if os(macOS)
        Host.current().localizedName ?? "This machine"
        #else
        "This machine"
        #endif
    }

    private var canContinue: Bool {
        switch step {
        case 0: hubState == .ready
        case 1: simState == .ready
        default: true
        }
    }

    private func status(_ p: Phase, working: String) -> some View {
        HStack(spacing: 6) {
            switch p {
            case .idle: EmptyView()
            case .working:
                ProgressView().controlSize(.mini)
                Text(working)
            case .ready:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(FStyle.added)
                Text("Ready")
            case .failed:
                Image(systemName: "exclamationmark.circle").foregroundStyle(FStyle.removed)
                Text("Device support could not start.")
            }
        }
        .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
    }

    private var hubStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Device hub").font(.system(size: 13.5, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
            Text("Fondation runs the device hub inside its daemon on This machine. Nothing is installed.")
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            HStack(spacing: 10) {
                if hubState != .ready {
                    DevOutlineButton(title: hubState == .failed ? "Retry" : "Enable device hub", small: true) {
                        hubState = .working
                        Task {
                            await store.refreshDevices()
                            hubState = store.deviceDiscoveryWarning == nil || !store.devices.isEmpty ? .ready : .failed
                        }
                    }
                    .disabled(hubState == .working)
                }
                status(hubState, working: "Starting device hub…")
            }
            if hubState == .ready {
                Text("Device hub is ready.").font(.system(size: 12)).foregroundStyle(FStyle.text(scheme))
            } else if hubState == .failed {
                Text("Check the host connection and network access, then retry. Your device settings are saved.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            }
        }
    }

    private var simStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Simulators").font(.system(size: 13.5, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
            Text("Checks that simctl answers and lists the iOS simulators on This machine. No simulator is started.")
                .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            HStack(spacing: 10) {
                if simState != .ready {
                    DevOutlineButton(title: simState == .failed ? "Check again" : "Check simulator support", small: true) {
                        simState = .working
                        Task {
                            await store.refreshDevices()
                            simState = store.devices.isEmpty ? .failed : .ready
                        }
                    }
                    .disabled(simState == .working)
                }
                status(simState, working: "Checking…")
            }
            if simState == .ready {
                Text("Xcode and iOS Simulator are available on \(Self.hostName).")
                    .font(.system(size: 12)).foregroundStyle(FStyle.text(scheme))
                Text("\(store.devices.count) simulator\(store.devices.count == 1 ? "" : "s") found.")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            }
        }
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Agent access").font(.system(size: 13.5, weight: .medium)).foregroundStyle(FStyle.textStrong(scheme))
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow agents to control devices").font(.system(size: 12.5)).foregroundStyle(FStyle.text(scheme))
                    Text(saving ? "Updating agent access…" : "Agents can open apps, tap and take screenshots on running simulators.")
                        .font(.system(size: 11.5)).foregroundStyle(FStyle.textMuted(scheme))
                    Text("Leave this off to keep manual device controls without giving agents access.")
                        .font(.system(size: 11.5)).foregroundStyle(FStyle.textDim(scheme))
                }
                .accessibilityHidden(true)
                Spacer(minLength: 8)
            Toggle(isOn: Binding(get: { agentControl }, set: { v in
                saving = true
                agentControl = v
                Task {
                    // Lu par le démon avant device_open / device_screenshot / device_close.
                    _ = await store.putKV("devices.agent_access", json: Data(v ? "true".utf8 : "false".utf8))
                    saving = false
                }
            })) { Text("Allow agents to control devices") }
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("Allow agents to control devices")
            }
            if agentControl && !saving {
                // The daemon serves the device tools (fondation-device MCP) as soon as access is on.
                Label("Agent tools are ready.", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(FStyle.textMuted(scheme))
            }
        }
    }
}
