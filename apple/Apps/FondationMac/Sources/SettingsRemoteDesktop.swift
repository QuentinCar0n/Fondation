import AppKit
import FondationKit
import SwiftUI

// Réglages « Remote desktop » (spec 2026-12-16-remote-desktop-design.md, section 8), posés dans
// la page Devices : interrupteur (PUT /api/desktop/settings), demande à chaque connexion,
// appareils autorisés par Fondation Connect et demandes en attente, état du helper et de ses
// permissions (boutons vers Réglages Système), sessions en cours et « Stop all ».

struct RemoteDesktopSettingsSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var status: DesktopStatus?
    @State private var loaded = false
    @State private var enabled = false
    @State private var askEachTime = true
    @State private var saving = false
    @State private var error: String?
    @State private var stopping = false

    var body: some View {
        SSection("Remote desktop",
                 subtitle: "See and control this Mac from Fondation on your iPhone and iPad, on the same network or through Fondation Connect.",
                 accessory: {
                     if let s = status, !s.sessions.isEmpty {
                         SSmallButton(stopping ? "Stopping…" : "Stop all", destructive: true) { Task { await stopAll() } }
                             .disabled(stopping)
                     }
                 }) {
            if !loaded {
                HStack(spacing: 8) { ProgressView().controlSize(.small); SMuted("Loading remote desktop…") }
                    .padding(.vertical, 12)
            } else if let s = status {
                SRow("Allow remote control", "Fondation on your other devices can show this Mac's screen and drive the pointer and keyboard.") {
                    SSwitch(isOn: Binding(get: { enabled }, set: { v in
                        enabled = v
                        Task { await apply(enabled: v) }
                    }), label: "Allow remote control")
                    .disabled(saving)
                }
                SRow("Ask on connect", askEachTime
                     ? "Each new session waits for Allow on this Mac (30 seconds, no answer declines)."
                     : "Approved devices connect without asking. Anyone with an approved device can control this Mac.") {
                    SSwitch(isOn: Binding(get: { askEachTime }, set: { v in
                        askEachTime = v
                        Task { await apply(askEachTime: v) }
                    }), label: "Ask on connect")
                    .disabled(saving || !enabled)
                }
                if let error { SRow("Could not change remote desktop", error) }
                ForEach(s.requests) { d in
                    SRow(d.name, "Asked to control this Mac through Fondation Connect.") {
                        SButton("Allow") { Task { await apply(allow: d) } }
                            .disabled(saving)
                    }
                }
                if s.devices.isEmpty {
                    SRow("Allowed devices", "None yet. A device that tries to connect through Fondation Connect shows up here to allow.")
                } else {
                    ForEach(s.devices) { d in
                        SRow(d.name, "Allowed through Fondation Connect.") {
                            SSmallButton("Remove", destructive: true) { Task { await apply(revoke: d.id) } }
                                .disabled(saving)
                        }
                    }
                }
                SRow("Computer helper", helperDetail(s.helper)) {
                    HStack(spacing: 6) {
                        SStatusDot(ok: s.helper == "connected" || s.helper == "not_running")
                        SMuted(helperLabel(s.helper))
                    }
                }
                permissionRow("Screen Recording", granted: s.permissions?.screenRecording, pane: "Privacy_ScreenCapture",
                              detail: "Lets the helper capture the screen for remote viewers.")
                permissionRow("Accessibility", granted: s.permissions?.accessibility, pane: "Privacy_Accessibility",
                              detail: "Lets the helper move the pointer and type for remote viewers.")
                if s.sessions.isEmpty {
                    SRow("Active sessions", "No device is connected.")
                } else {
                    ForEach(s.sessions) { session in
                        SRow(session.device, "\(session.viaLabel) · \(since(session.sinceMs))") {
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(T3.added)
                                .accessibilityLabel("Connected")
                        }
                    }
                }
            } else {
                SRow("Remote desktop is unavailable", "This version of Fondation's daemon does not offer remote desktop.")
            }
        }
        .task {
            // Sessions et permissions changent sans nous : relecture toutes les 3 s tant que la page est ouverte.
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func permissionRow(_ title: String, granted: Bool?, pane: String, detail: String) -> some View {
        SRow(title, granted == nil ? "\(detail) Known once the helper is running." : detail) {
            HStack(spacing: 8) {
                if let granted {
                    SStatusDot(ok: granted)
                    SMuted(granted ? "Granted" : "Not granted")
                }
                SButton("Open System Settings") {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                        NSWorkspace.shared.open(u)
                    }
                }
            }
        }
    }

    private func helperLabel(_ h: String) -> String {
        switch h {
        case "connected": "Running"
        case "not_running": "Starts on demand"
        default: "Unavailable"
        }
    }

    private func helperDetail(_ h: String) -> String {
        switch h {
        case "connected": "FondationComputerHelper is capturing for remote desktop."
        case "not_running": "FondationComputerHelper opens when a device connects."
        default: "FondationComputerHelper could not be reached. Reinstall Fondation if this persists."
        }
    }

    private func since(_ ms: Int64) -> String {
        guard ms > 0 else { return "connected" }
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return "connected " + f.localizedString(for: d, relativeTo: Date())
    }

    private func load() async {
        let s = await store.desktopStatus()
        status = s
        loaded = true
        if let s, !saving {
            enabled = s.enabled
            askEachTime = s.askEachTime
        }
    }

    private func apply(enabled e: Bool? = nil, askEachTime a: Bool? = nil,
                       allow: DesktopDevice? = nil, revoke: String? = nil) async {
        saving = true
        defer { saving = false }
        switch await store.updateDesktopSettings(enabled: e, askEachTime: a, allowDevice: allow, revokeDevice: revoke) {
        case .success(let s):
            error = nil
            enabled = s.enabled
            askEachTime = s.askEachTime
        case .failure(let f):
            error = f.message
            if let st = status {
                enabled = st.enabled
                askEachTime = st.askEachTime
            }
        }
        status = await store.desktopStatus() ?? status
    }

    private func stopAll() async {
        stopping = true
        defer { stopping = false }
        if !(await store.stopDesktopSessions()) { error = "Could not stop the sessions." }
        status = await store.desktopStatus() ?? status
    }
}
