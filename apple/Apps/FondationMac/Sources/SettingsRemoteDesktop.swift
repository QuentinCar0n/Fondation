import AppKit
import FondationKit
import SwiftUI
import FondationJumpspace

// Réglages « Remote desktop » (spec 2026-12-16-remote-desktop-design.md, section 8), posés dans
// la page Devices : interrupteur (PUT /api/desktop/settings), demandes en attente en tête
// (Always allow / Allow once / Deny, comme la notification), une liste simple des appareils
// (icône, nom départagé, date d'ajout, dernière connexion, « Ask every time », Remove), état du
// helper et de ses permissions, sessions en cours et « Stop all ».
//
// Appareils appairés (spec 2026-12-17-trusted-device-biometric-design.md) : ils se connectent
// après Face ID ou Touch ID sur l'appareil, sans clic ici. Remove oublie aussi leur clé de
// présence (`DELETE /api/presence/{device_id}`).

/// Settings > Extensions > Jumpspace (plan task 5.5): the same settings as the Devices page, while
/// the extension is on.
struct JumpspaceSettingsPage: View {
    @Bindable var store: FondationStoreViewModel
    @State private var catalog = ExtensionCatalog.shared

    var body: some View {
        if Jumpspace.isEnabled(catalog) {
            RemoteDesktopSettingsSection(store: store)
        } else {
            SSection("Jumpspace", subtitle: "Control this Mac from Fondation on your iPhone and iPad.") {
                SRow("Jumpspace is off", "Turn it on in Extensions above.")
            }
        }
    }
}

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
                 subtitle: "Control this Mac from Fondation on your iPhone and iPad. Paired devices connect after Face ID or Touch ID on the device.",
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
                    }).ignoringHelperInput(), label: "Allow remote control")
                    .disabled(saving)
                }
                if let error { SRow("Could not change remote desktop", error) }
                ForEach(s.requests) { r in
                    RemoteDesktopDeviceRow(symbol: r.symbol, title: r.title, detail: RemoteDesktopRequests.detail(r),
                                           highlight: true) {
                        HStack(spacing: 6) {
                            SSmallButton(ApprovalVerb.notNow.title(), destructive: true) { guarded { await answer(r, .deny) } }
                            SSmallButton("Allow once") { guarded { await answer(r, .allowOnce) } }
                            if r.canAlways {
                                SSmallButton("Always allow", prominent: true) { guarded { await answer(r, .always) } }
                            }
                        }
                        .disabled(saving)
                    }
                }
                if s.devices.isEmpty {
                    SRow("Devices", enabled
                         ? "None yet. Open Remote desktop on your iPhone or iPad and confirm with Face ID or Touch ID there."
                         : "Turn on remote control, then open Remote desktop on your iPhone or iPad.")
                } else {
                    let names = DesktopDevice.displayNames(s.devices)
                    ForEach(s.devices) { d in
                        RemoteDesktopDeviceRow(symbol: d.symbol, title: names[d.id] ?? d.name, detail: deviceDetail(d)) {
                            HStack(spacing: 10) {
                                HStack(spacing: 6) {
                                    SMuted("Ask every time")
                                    SSwitch(isOn: Binding(get: { d.ask }, set: { v in
                                        Task {
                                            // Ne plus demander pour cet appareil vaut « Always allow » : Touch ID d'abord.
                                            if !v, !(await OwnerAuthentication.confirm(reason: "let \(d.name) control this Mac without asking")) { return }
                                            await apply(deviceAsk: (d.id, v))
                                        }
                                    }).ignoringHelperInput(), label: "Ask every time for \(d.name)")
                                }
                                SSmallButton("Remove", destructive: true) {
                                    guarded {
                                        await apply(revoke: d.id)
                                        await store.forgetPresenceKey(deviceId: d.id)
                                    }
                                }
                            }
                            .disabled(saving)
                        }
                    }
                }
                SRow("Ask for local network connections", askEachTime
                     ? "Viewers on this Mac or the local network wait for an answer here, like a new device."
                     : "Viewers on this Mac or the local network with Fondation's API token connect without asking.") {
                    SSwitch(isOn: Binding(get: { askEachTime }, set: { v in
                        askEachTime = v
                        Task { await apply(askEachTime: v) }
                    }).ignoringHelperInput(), label: "Ask for local network connections")
                    .disabled(saving || !enabled)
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
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(FStyle.added)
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

    /// « Added Dec 17 · Last connected 2 hours ago ».
    private func deviceDetail(_ d: DesktopDevice) -> String {
        var parts: [String] = []
        if d.addedMs > 0 { parts.append("Added \(DesktopDevice.shortDate(d.addedMs))") }
        if d.lastMs > 0 {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full
            let at = Date(timeIntervalSince1970: TimeInterval(d.lastMs) / 1000)
            parts.append("Last connected " + f.localizedString(for: at, relativeTo: Date()))
        } else {
            parts.append("Never connected")
        }
        parts.append(d.ask ? "Asks on this Mac each time" : "Connects without asking")
        return parts.joined(separator: " · ")
    }

    /// Action d'un bouton de consentement : un clic du helper ou d'une session de bureau à distance
    /// (marqueurs FOND, FDSK) ne fait rien.
    private func guarded(_ work: @escaping @MainActor () async -> Void) {
        guard !HelperEventGuard.ignoresCurrentEvent() else { return }
        Task { await work() }
    }

    private func answer(_ r: DesktopRequest, _ decision: DesktopDecision) async {
        saving = true
        defer { saving = false }
        // Through the notice: banner, inbox and system notification close with it. Always allow
        // asks for Touch ID first (NoticeCenter.confirmOwner), on the notice or the fallback.
        await NoticeCenter.shared.answer(AppNoticeID.remoteDesktop(r.id), action: RemoteDesktopRequests.action(decision),
                                         kind: .remoteDesktopConsent) {
            _ = await store.answerDesktopRequest(r.id, decision, replace: nil)
        }
        try? await Task.sleep(for: .milliseconds(300))
        status = await store.desktopStatus() ?? status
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
                       revoke: String? = nil, deviceAsk: (String, Bool)? = nil) async {
        saving = true
        defer { saving = false }
        switch await store.updateDesktopSettings(enabled: e, askEachTime: a, revokeDevice: revoke,
                                                 deviceAsk: deviceAsk.map { (id: $0.0, ask: $0.1) }) {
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

/// Ligne d'appareil ou de demande : icône de la plateforme, titre, détail, actions à droite.
/// Mêmes marges que `SRow`. `highlight` : demande en attente, fond teinté.
private struct RemoteDesktopDeviceRow<Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    let symbol: String
    let title: String
    let detail: String
    var highlight = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(highlight ? Color.accentColor : SettingsColors.muted(scheme))
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                SRowTitle(text: title)
                if !detail.isEmpty {
                    SText(text: detail, size: 13.5, lineHeight: 19).foregroundStyle(SettingsColors.muted(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 560, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing().environment(\.sInRow, true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(highlight ? Color.accentColor.opacity(0.08) : Color.clear)
        .accessibilityElement(children: .contain)
    }
}
