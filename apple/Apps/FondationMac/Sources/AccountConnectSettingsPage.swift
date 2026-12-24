import AppKit
import FondationKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings > Connections > Fondation Connect: the account, this machine on the relay, the
/// devices of the account and the machines waiting to join.
struct AccountConnectSettingsPage: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    @State private var auth = AccountAuthorization()
    @State private var email = ""
    @State private var code = ""
    @State private var daemon: [String: Any] = [:]
    @State private var relayBusy = false
    @State private var confirmDeregister: AccountHostRecord?
    // [connect] LAN-off confirm, repair in progress.
    @State private var confirmLanOff = false
    @State private var keepReachable = KeepReachableAgent.isInstalled
    @State private var agentBusy = false
    @State private var agentError: String?
    @State private var linking = false
    @UIModeSetting private var uiMode

    private var keepReachableDetail: String {
        if let agentError { return agentError }
        if agentBusy { return "Handing the daemon over to the background agent…" }
        guard KeepReachableAgent.isAvailable else { return "Available in the installed Fondation app." }
        // The switch acts at once, without a confirmation: its restart stays on the row.
        return keepReachable ? "Changing this restarts the daemon." : "Turning this on restarts the daemon."
    }

    private var keepReachableInfo: String {
        keepReachable
            ? "The daemon runs in the background and starts at login: your other devices reach this Mac, and can open Fondation, even when the app is closed. Changing this restarts the daemon."
            : "Your other devices reach this Mac only while Fondation is open. Turning this on restarts the daemon."
    }

    private var daemonStatus: String { daemon["status"] as? String ?? "unlinked" }
    private var daemonEnabled: Bool { daemon["enabled"] as? Bool ?? false }
    private var relayState: String { daemon["relay"] as? String ?? "offline" }
    private var thisHostID: String { daemon["host_id"] as? String ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            accountSection
            // [ui-mode] Simple: profile, sign-in methods and Sign out. Connect, relay, machines are advanced.
            if account.isSignedIn && account.isApproved && uiMode == .advanced {
                environmentSection
                hostRequestsSection
                machinesSection
            }
            if account.isSignedIn && account.profile != nil {
                HStack {
                    Spacer()
                    Button("Sign out") { Task { await account.signOut() } }
                        .buttonStyle(.plain)
                        .settingsFont(12, .medium)
                        .foregroundStyle(SettingsColors.muted(scheme))
                        .accessibilityIdentifier("account.signOut")
                    Spacer()
                }
            }
        }
        .sheet(isPresented: $linking) { MacAccountLinkSheet(account: account) }
        .task {
            await account.reload()
            await refreshDaemon()
        }
        .task(id: account.isApproved) {
            // Polls host requests every 10 s; same cadence here while the page is open.
            while account.isApproved && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                await account.reload()
                await refreshDaemon()
            }
        }
        .confirmationDialog("Deregister server?", isPresented: Binding(get: { confirmDeregister != nil }, set: { if !$0 { confirmDeregister = nil } }), titleVisibility: .visible) {
            Button("Deregister", role: .destructive) {
                if let h = confirmDeregister { Task { await account.deregister(h) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(confirmDeregister?.name ?? "This server") will no longer be reachable through Fondation Connect. Its access will be revoked, any managed tunnel will be removed, and a host space will become available. It keeps working on its own network.")
        }
        .confirmationDialog("Turn off LAN connections?", isPresented: $confirmLanOff, titleVisibility: .visible) {
            Button("Turn off", role: .destructive) {
                Task { await AccountStore.setDaemonDirect(daemon: store.baseURL, enabled: false); await refreshDaemon() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Devices connected over your local network will disconnect. Existing tunnels, such as Fondation Connect or Tailscale HTTPS, keep working.")
        }
    }

    /// Captures de preuve (Debug) : `FONDATION_SETTINGS_ACCOUNT_UNAVAILABLE=1` montre l'état indisponible.
    private static var previewUnavailable: AccountUnavailableReason? {
        #if DEBUG
        ProcessInfo.processInfo.environment["FONDATION_SETTINGS_ACCOUNT_UNAVAILABLE"] == "1" ? .unreadableIdentity : nil
        #else
        nil
        #endif
    }

    private func refreshDaemon() async {
        daemon = await AccountStore.daemonCloudStatus(daemon: store.baseURL) ?? [:]
    }

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        let signedOut = !account.isSignedIn && account.unavailable == nil
        SSection(uiMode == .advanced ? "Fondation Connect" : "Account",
                 subtitle: signedOut ? "Chats stay end-to-end encrypted: the relay only sees sealed traffic." : "",
                 info: signedOut ? "Reach this Mac and your other machines from anywhere. Chats stay end-to-end encrypted: the relay only sees sealed traffic." : "") {
            if let error = account.errorMessage, account.unavailable == nil {
                SRow("Something went wrong", error) {
                    SSmallButton("Dismiss") { account.errorMessage = nil }
                }
            }
            if let why = account.unavailable ?? Self.previewUnavailable {
                // Trousseau illisible : la session est gardée, jamais « Sign in » ici.
                MacAccountUnavailableRow(account: account, why: why)
            } else if !account.isSignedIn {
                signIn
            } else if !account.isApproved {
                SRow("Waiting for approval", "Approve this device on a device already signed in to your Fondation account. " + ApprovalCode.waitingHint) {
                    HStack(spacing: 8) {
                        codeText(account.approvalCode)
                        SSmallButton("Refresh") { Task { await account.reload() } }
                        SSmallButton("Sign out") { Task { await account.signOut() } }
                    }
                }
            } else if let p = account.profile {
                MacAccountHeaderRow(account: account, profile: p)
                SStackRow("Sign-in methods") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(p.identities) { id in
                            HStack(spacing: 8) {
                                AccountProviderIcon(id.provider, size: 16).foregroundStyle(SettingsColors.strong(scheme))
                                Text(AccountProviderStyle.name(id.provider)).settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                                // The e-mail method does not repeat the header address; Apple and
                                // GitHub always name the connected Apple ID or GitHub account.
                                if let detail = AccountProviderStyle.detail(id, accountEmail: p.email) {
                                    SMuted(detail).lineLimit(1).truncationMode(.middle)
                                        .help(AccountProviderStyle.note(id) ?? detail)
                                }
                                Spacer()
                                SMuted("Connected")
                                if p.identities.count > 1 {
                                    SSmallButton("Remove", destructive: true) { Task { await account.unlink(id) } }
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("account.method.\(id.provider)")
                        }
                        HStack(spacing: 8) {
                            if account.providers.apple && !AccountProviderStyle.isLinked("apple", in: p) {
                                SSmallButton("Link Apple", icon: "apple.logo") {
                                    Task { await account.linkApple { try await auth.signInWithApple() } }
                                }
                                .accessibilityIdentifier("account.linkApple")
                            }
                            SSmallButton("Add passkey", icon: "person.badge.key") { Task { await account.addPasskey { try await auth.registerPasskey(options: $0) } } }
                            if account.providers.github && !AccountProviderStyle.isLinked("github", in: p) {
                                SSmallButton("Link GitHub", icon: AccountProviderStyle.iconToken("github")) {
                                    Task {
                                        guard let u = await account.linkGitHubURL(), let back = try? await auth.webSignIn(u) else { return }
                                        await account.handle(url: back)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var signIn: some View {
        SRow("Sign in", "Makes this environment available to your other devices.") {
            EmptyView()
        }
        if let pending = account.emailPendingAddress {
            SRow("Check your e-mail", "Open the link sent to \(pending), or type the code.", info: "We sent a sign-in link and an 8-digit code to \(pending). Open the link on this Mac or type the code.") {
                HStack(spacing: 8) {
                    STextField(placeholder: "12345678", text: $code, width: 120, mono: true) { verify() }
                    SButton("Sign in", prominent: true) { verify() }
                    SSmallButton("Use another address") { account.emailPendingAddress = nil; code = "" }
                }
            }
        } else {
            SRow("Continue with e-mail", info: "No password: you get a link and a code.") {
                HStack(spacing: 8) {
                    STextField(placeholder: "you@example.com", text: $email, width: 220) { sendLink() }
                    SButton("Send link", prominent: true) { sendLink() }
                }
            }
        }
        SStackRow("Other methods", info: "Your devices keep their own keys; signing in never moves them.") {
            HStack(spacing: 8) {
                if account.providers.apple {
                    // Apple's own button (HIG): its mark and wording, not a custom one.
                    AccountAppleSignInButton(.signIn) { result in
                        Task { await account.signInWithApple { try result.get() } }
                    }
                    .frame(width: 180, height: 28)
                }
                SButton("Sign in with passkey", systemImage: AccountProviderStyle.iconToken("passkey")) {
                    Task { await account.signInWithPasskey { try await auth.assertPasskey(options: $0) } }
                }
                if account.providers.github {
                    SButton("Sign in with GitHub", systemImage: AccountProviderStyle.iconToken("github")) {
                        Task {
                            guard let back = try? await auth.webSignIn(account.beginGitHubSignIn()) else { return }
                            await account.handle(url: back)
                        }
                    }
                }
            }
        }
    }

    private func sendLink() {
        let e = email.trimmingCharacters(in: .whitespaces)
        guard e.contains("@") else { return }
        Task { await account.startEmail(e) }
    }

    private func verify() {
        let c = code.filter(\.isNumber)
        guard c.count == 8 else { return }
        Task { await account.verifyEmail(code: c); code = "" }
    }

    // MARK: This environment

    // [connect] Connection states, with the step that fixes each one.
    private enum ConnectState { case unreadable, unlinked, pending, revoked, outOfSync, off, online, preparing, unreachable }

    private var connectState: ConnectState {
        if daemon.isEmpty { return .unreadable }
        let onAccount = account.hosts.contains { $0.id == thisHostID }
        let accountKnown = account.hostsLoadError == nil && account.hostLimit != nil
        switch daemonStatus {
        case "revoked": return .revoked
        case "pending": return .pending
        case "linked":
            if accountKnown && !onAccount { return .outOfSync }
            guard daemonEnabled else { return .off }
            switch relayState {
            case "online": return .online
            case "connecting": return .preparing
            default: return .unreachable
            }
        default: return accountKnown && onAccount ? .outOfSync : .unlinked
        }
    }

    private var relayDetail: String {
        switch connectState {
        case .unreadable: return "Could not read Fondation Connect link state."
        case .unlinked: return ""
        case .pending: return "Waiting for approval on one of your devices."
        case .revoked: return "It's no longer on your Fondation Connect account."
        case .outOfSync: return "Out of sync: other devices cannot reach this environment."
        case .off: return "Fondation Connect is off for this environment."
        case .online: return "Available to your other devices. Relay online"
        case .preparing: return "Preparing Fondation Connect…"
        case .unreachable:
            return "Other devices cannot reach this environment" + ((daemon["last_error"] as? String).map { ": \($0)." } ?? ".")
        }
    }

    /// What the switch does in this state and how to repair it, for the page's info button.
    private var relayInfo: String {
        let host = store.shell?.environment.name ?? "this Mac"
        return switch connectState {
        case .unlinked: "Sign in to make this environment available to your other devices through Fondation Connect."
        case .off: "Fondation Connect is off for this environment. It stays on your Fondation Connect account and keeps its host space. Deregister it in Registered servers to free it."
        case .unreadable: "Could not read Fondation Connect link state. On \(host), check Settings > Fondation Connect or run `fondationd connect status`."
        case .revoked: "It's no longer on your Fondation Connect account. Turn Fondation Connect on to add it again."
        case .outOfSync: "Fondation Connect is out of sync: this environment and your account disagree, so other devices cannot reach it. Turn Fondation Connect on to repair it."
        case .online: "This environment is available to your other devices through Fondation Connect."
        case .unreachable: "Fondation Connect is on, but other devices cannot reach this environment. On \(host), check Settings > Fondation Connect or run `fondationd connect status`."
        case .pending, .preparing: ""
        }
    }

    /// One-click repair: enroll again when the account and the daemon disagree, else restart the relay.
    private func repairConnect() async {
        relayBusy = true
        if connectState == .outOfSync || connectState == .revoked || daemonStatus != "linked" {
            await account.enrollLocalDaemon(daemon: store.baseURL)
        } else {
            await AccountStore.setDaemonRelay(daemon: store.baseURL, enabled: false)
            await AccountStore.setDaemonRelay(daemon: store.baseURL, enabled: true)
        }
        await refreshDaemon()
        relayBusy = false
    }

    private var webhooks: [String: Any] { daemon["webhooks"] as? [String: Any] ?? [:] }

    private var webhooksDetail: String {
        guard let base = webhooks["relay_base"] as? String else {
            return "Hosted webhooks get a public URL once Fondation Connect reaches the relay."
        }
        var out = "Webhook tasks are reachable at \(base)/<token>."
        if let held = webhooks["held_on_relay"] as? Int, held > 0 { out += " \(held) held on the relay now." }
        if let n = webhooks["delivered"] as? Int, n > 0 { out += " \(n) delivered through the relay." }
        return out
    }

    private var webhooksInfo: String {
        guard let base = webhooks["relay_base"] as? String else { return "" }
        return "Webhook tasks are reachable at \(base)/<token>. While this Mac is offline the relay keeps them sealed for 24 hours and replays them in order once it is back."
    }

    @ViewBuilder private var environmentSection: some View {
        SSection(store.shell?.environment.name ?? "This Mac") {
            SRow("Enable Fondation Connect", relayDetail, info: relayInfo) {
                SSwitch(isOn: Binding(get: { daemonStatus == "linked" && daemonEnabled }, set: { on in
                    Task {
                        relayBusy = true
                        if on && daemonStatus != "linked" {
                            await account.enrollLocalDaemon(daemon: store.baseURL)
                        } else {
                            await AccountStore.setDaemonRelay(daemon: store.baseURL, enabled: on)
                        }
                        await refreshDaemon()
                        relayBusy = false
                    }
                }), label: "Enable Fondation Connect")
                .disabled(relayBusy)
            }
            if connectState == .pending {
                if let code = ApprovalCode.printed(daemon["code_v2"]) {
                    SRow("Approval code", ApprovalCode.waitingHint) { codeText(code) }
                } else {
                    SRow("Approval code", "This Mac's server is an older version. Update Fondation to see the code.") { EmptyView() }
                }
            }
            if [.outOfSync, .unreachable, .revoked, .unreadable].contains(connectState) && daemon["host_id"] != nil {
                SRow(connectState == .unreachable ? "Retry Fondation Connect" : "Repair Fondation Connect",
                     info: connectState == .unreachable ? "Reconnects this environment to the relay." : "Links this environment to your account again with a new certificate.") {
                    SSmallButton(connectState == .unreachable ? "Retry" : "Repair", prominent: true) { Task { await repairConnect() } }
                        .disabled(relayBusy)
                }
            }
            SRow("Allow LAN connections", info: "Your approved devices on this network (or your tailnet) connect straight to this Mac, faster than the relay, and fall back to the relay elsewhere. Same end-to-end encryption and device certificates as the relay.") {
                SSwitch(isOn: Binding(get: { daemon["direct_enabled"] as? Bool ?? true }, set: { on in
                    if !on { confirmLanOff = true; return }
                    Task {
                        await AccountStore.setDaemonDirect(daemon: store.baseURL, enabled: on)
                        await refreshDaemon()
                    }
                }), label: "Allow LAN connections")
                .disabled(daemonStatus != "linked")
            }
            SRow("Keep reachable when Fondation is closed", keepReachableDetail, info: keepReachableInfo) {
                SSwitch(isOn: Binding(get: { keepReachable }, set: { on in
                    Task {
                        agentBusy = true
                        agentError = nil
                        if on {
                            agentError = await KeepReachableAgent.install(port: store.baseURL.port ?? DaemonSupervisor.preferredPort)
                        } else {
                            await KeepReachableAgent.uninstall()
                        }
                        keepReachable = KeepReachableAgent.isInstalled
                        agentBusy = false
                        await refreshDaemon()
                    }
                }), label: "Keep reachable when Fondation is closed")
                .disabled(agentBusy || !KeepReachableAgent.isAvailable)
            }
            if daemonStatus == "linked" {
                SRow("Webhooks while offline", webhooksDetail, info: webhooksInfo)
            }
            // « Require approval for new Fondation Connect devices » n'est plus montré : un appareil
            // vérifié et approuvé sur le compte se connecte sans clic ici (spec
            // 2026-12-17-trusted-device-biometric-design.md, 3.3). Le réglage reste stocké.
        }
    }

    // MARK: Machines waiting to join

    @ViewBuilder private var hostRequestsSection: some View {
        if !account.hostRequests.isEmpty {
            SSection("Machines waiting to join") {
                ForEach(account.hostRequests) { h in
                    SStackRow(h.name, "Reported: \(h.os) \(h.arch), Fondation \(h.version)" + (h.requestedIP.map { " · Seen from \($0)" } ?? "") + " · Requested \(h.createdAt.formatted(.relative(presentation: .named)))") {
                        HStack(spacing: 12) {
                            if let code = h.approvalCode {
                                codeText(code, size: 15)
                                SMuted(ApprovalCode.machineHint)
                            } else {
                                SMuted(h.approvalProblem ?? "")
                            }
                            Spacer()
                            SSmallButton("Reject", destructive: true) {
                                guard !HelperEventGuard.ignoresCurrentEvent() else { return }
                                Task { await account.rejectHostRequest(h) }
                            }
                            SSmallButton("Add machine", prominent: true) {
                                guard !HelperEventGuard.ignoresCurrentEvent() else { return }
                                Task {
                                    guard await OwnerAuthentication.confirm(reason: "add \(h.name) to your Fondation account") else { return }
                                    await account.approveHostRequest(h)
                                }
                            }
                            .disabled(h.approvalCode == nil)
                        }
                    }
                }
            }
        }
    }

    private func codeText(_ code: String, size: CGFloat = 13) -> some View {
        ApprovalCodeText(code).textFont(size, weight: .semibold, design: .monospaced)
            .foregroundStyle(SettingsColors.strong(scheme)).textSelection(.enabled)
    }

    // MARK: Machines (registered servers and app installs, merged)

    @ViewBuilder private var machinesSection: some View {
        SSection("Computers", accessory: { hostCounter }) {
            if let notice = account.connectNotice {
                SRow(notice) { SSmallButton("Dismiss") { account.connectNotice = nil } }
            }
            if let err = account.hostsLoadError {
                SRow("Could not load machines", err) {
                    SSmallButton("Retry") { Task { await account.reload() } }
                }
            }
            ForEach(AccountMachines.merge(hosts: account.hosts, devices: account.devices)) { m in
                SRow(m.name, m.detail(phase: m.host.flatMap { account.tunnelPhases[$0.id] })) {
                    machineActions(m)
                }
                .titleExtra {
                    if m.isCurrent || m.host?.id == thisHostID {
                        Text(m.isCurrent ? "This device" : "This Mac")
                            .settingsFont(10.5, .medium)
                            .foregroundStyle(SettingsColors.muted(scheme))
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(SettingsColors.strong(scheme).opacity(0.07), in: Capsule())
                    }
                }
                .titleIcon(Self.lucide(m.symbol))
            }
            SRow("Link a machine…") {
                SSmallButton("Link…") { linking = true }
                    .disabled(account.hostSpacesLeft == 0)
            }
            .titleIcon("plus")
        }
    }

    /// Lucide name of a machine symbol (SRow icons are Lucide).
    static func lucide(_ symbol: String) -> String {
        switch symbol {
        case "iphone": "smartphone"
        case "ipad": "tablet"
        case "laptopcomputer": "laptop"
        case "server.rack": "server"
        default: "monitor"
        }
    }

    /// "1 of 10", quiet, next to the section title.
    @ViewBuilder private var hostCounter: some View {
        if let limit = account.hostLimit {
            let used = account.hostsUsed ?? account.hosts.count
            Text("\(used) of \(limit)")
                .settingsFont(11.5).monospacedDigit()
                .foregroundStyle(used >= limit ? Color.orange : SettingsColors.muted(scheme))
                .help(used >= limit ? "All host spaces are in use. Deregister a server to link another machine." : "Host spaces used")
                .accessibilityLabel("\(used) of \(limit) host spaces used")
        }
    }

    @ViewBuilder private func machineActions(_ m: AccountMachine) -> some View {
        if let d = m.device, m.isPending {
            HStack(spacing: 8) {
                if let code = d.approvalCode { codeText(code) }
                // [notices] Answered through the notice center: banner, bell and notification follow.
                SSmallButton(ApprovalVerb.notNow.title(), destructive: true) {
                    guard !HelperEventGuard.ignoresCurrentEvent() else { return }
                    Task { await NoticeCenter.shared.answer(d.approvalNoticeID, action: AppNoticeAction.deny.id) { await account.deny(d) } }
                }
                SSmallButton(ApprovalVerb.allow.title(), prominent: true) {
                    // Helper or remote desktop click: nothing. Otherwise Touch ID first (NoticeCenter.confirmOwner).
                    guard !HelperEventGuard.ignoresCurrentEvent() else { return }
                    Task {
                        await NoticeCenter.shared.answer(d.approvalNoticeID, action: AppNoticeAction.approve.id,
                                                         kind: .deviceApproval) { await account.approve(d) }
                    }
                }
                .disabled(d.approvalCode == nil)
            }
        } else {
            let canRevoke = m.device.map { !$0.isCurrent && $0.id != account.profile?.rootDeviceID } ?? false
            if m.host != nil || canRevoke {
                Menu {
                    if let h = m.host {
                        Text(account.verify(host: h) ? "Certificate verified" : "Certificate does not verify")
                        Button("Deregister server…", role: .destructive) { confirmDeregister = h }
                    }
                    if canRevoke, let d = m.device {
                        Button("Revoke app access", role: .destructive) { Task { await account.revoke(d) } }
                    }
                } label: {
                    Image(systemName: "ellipsis").glyphFont(13, weight: .medium)
                        .foregroundStyle(SettingsColors.muted(scheme))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Actions for \(m.name)")
            }
        }
    }
}

// MARK: - Account header (photo, name, root key)

/// Top of the Fondation Connect card: the photo (drop an image on it, or "Change Photo…"),
/// one line of name or e-mail, and the root key, copied on click.
struct MacAccountHeaderRow: View {
    @Environment(\.colorScheme) private var scheme
    let account: AccountStore
    let profile: AccountProfile
    @State private var cropping: MacCropImage?
    @State private var dropTargeted = false
    @State private var copied = false

    private var title: String {
        if !profile.displayName.isEmpty { return profile.displayName }
        return profile.email.isEmpty ? "Signed in" : profile.email
    }

    var body: some View {
        HStack(spacing: 14) {
            AccountAvatarView(store: account, size: 56)
                .overlay {
                    if account.avatarBusy {
                        Circle().fill(.black.opacity(0.35))
                        ProgressView().controlSize(.small)
                    } else if dropTargeted {
                        Circle().strokeBorder(FStyle.accentAuto, lineWidth: 2.5)
                    }
                }
                .onDrop(of: [.image, .fileURL], isTargeted: $dropTargeted) { providers in
                    loadDropped(providers)
                    return true
                }
                .onTapGesture { choosePhoto() }
                .help("Drop an image here or click to choose a photo")
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(account.avatarImage == nil ? "Add profile photo" : "Change profile photo")
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .settingsFont(15, .semibold)
                    .foregroundStyle(SettingsColors.strong(scheme))
                    .lineLimit(1).truncationMode(.middle)
                if !profile.displayName.isEmpty && !profile.email.isEmpty {
                    Text(profile.email).settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                        .lineLimit(1).truncationMode(.middle)
                }
                if !profile.rootFingerprint.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(profile.rootFingerprint, forType: .string)
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copied ? "checkmark" : "key.horizontal").glyphFont(9, weight: .semibold)
                            Text(copied ? "Copied" : profile.rootFingerprint).textFont(11, design: .monospaced)
                        }
                        .foregroundStyle(copied ? Color.green : SettingsColors.muted(scheme))
                    }
                    .buttonStyle(.plain)
                    .help("Root key. Click to copy.")
                    .accessibilityLabel("Root key \(profile.rootFingerprint), copy")
                }
                if let err = account.avatarError {
                    Text(err).settingsFont(11.5).foregroundStyle(.red)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if account.avatarImage != nil {
                    SSmallButton("Remove", destructive: true) { Task { await account.removeAvatar() } }
                }
                SSmallButton("Change Photo…") { choosePhoto() }
            }
            .disabled(account.avatarBusy)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .sheet(item: $cropping) { item in
            AvatarCropView(image: item.image, viewport: 300, onCancel: { cropping = nil }) { jpeg in
                cropping = nil
                Task { await account.setAvatar(jpeg: jpeg) }
            }
        }
    }

    private func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .webP, .image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a photo for your Fondation account"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(try? Data(contentsOf: url))
    }

    private func loadDropped(_ providers: [NSItemProvider]) {
        guard let p = providers.first else { return }
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = p.loadDataRepresentation(for: .fileURL) { data, _ in
                let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                let bytes = url.flatMap { try? Data(contentsOf: $0) }
                Task { @MainActor in open(bytes) }
            }
        } else {
            _ = p.loadDataRepresentation(for: .image) { data, _ in
                Task { @MainActor in open(data) }
            }
        }
    }

    private func open(_ data: Data?) {
        guard let data, let img = AvatarImageIO.load(data) else {
            account.avatarError = "This file is not an image Fondation can open."
            return
        }
        account.avatarError = nil
        cropping = MacCropImage(image: img)
    }
}

struct MacCropImage: Identifiable {
    let id = UUID()
    let image: CGImage
}

// MARK: - Link a machine (sheet)

/// `fondationd connect link` shows a code on the machine; it is typed here.
struct MacAccountLinkSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    let account: AccountStore
    @State private var code = ""
    @State private var candidate: AccountHostRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Link a machine").settingsFont(15, .semibold).foregroundStyle(SettingsColors.strong(scheme))
            // The code is checked before the choice, so this line says it at that moment.
            Text(candidate == nil ? "Type the code that `fondationd connect link` shows on the machine." : "Link it only if the code matches.")
                .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if let h = candidate {
                VStack(alignment: .leading, spacing: 4) {
                    Text(h.name).settingsFont(13, .medium).foregroundStyle(SettingsColors.strong(scheme))
                    Text("\(h.os) \(h.arch) · Fondation \(h.version)" + (h.requestedIP.map { " · \($0)" } ?? ""))
                        .settingsFont(12).foregroundStyle(SettingsColors.muted(scheme))
                    if let shown = h.approvalCode {
                        ApprovalCodeText(shown).textFont(13, weight: .semibold, design: .monospaced)
                            .foregroundStyle(SettingsColors.strong(scheme))
                    }
                }
            } else {
                STextField(placeholder: ApprovalCode.placeholder, text: $code, width: nil, mono: true) { find() }
            }
            if let err = account.failureAlert?.message ?? account.errorMessage {
                Text(err).settingsFont(12).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                SSmallButton("Cancel") { dismiss() }
                if let h = candidate {
                    SSmallButton("Link machine", prominent: true) {
                        guard !HelperEventGuard.ignoresCurrentEvent() else { return }
                        Task {
                            guard await OwnerAuthentication.confirm(reason: "add \(h.name) to your Fondation account") else { return }
                            if await account.approveLinkCode(h, typed: code) { dismiss() }
                        }
                    }
                    .disabled(account.busy || account.hostSpacesLeft == 0)
                } else {
                    SSmallButton("Find", prominent: true) { find() }
                        .disabled(code.filter { $0.isLetter || $0.isNumber }.count < 8)
                }
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func find() { Task { candidate = await account.lookupLinkCode(code) } }
}

/// Compte indisponible (Trousseau verrouillé, accès refusé, signature sans le droit au Trousseau) :
/// dernier profil connu estompé, badge « Unavailable », raison, « Try again » et, seulement quand
/// la cause ne peut pas disparaître seule, « Start over... » avec confirmation. Rien n'est effacé ici.
struct MacAccountUnavailableRow: View {
    @Environment(\.colorScheme) private var scheme
    let account: AccountStore
    let why: AccountUnavailableReason
    @State private var retrying = false
    @State private var confirmStartOver = false

    private var name: String {
        let p = account.cachedProfile
        let display = p?.displayName.trimmingCharacters(in: .whitespaces) ?? ""
        if !display.isEmpty { return display }
        return p?.email.isEmpty == false ? p!.email : "Account unavailable"
    }

    private var initials: String {
        guard let p = account.cachedProfile else { return "" }
        return FStyle.monogram(p.displayName.isEmpty ? p.email : p.displayName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(SettingsColors.fillStrong(scheme))
                    if let img = account.cachedAvatarImage {
                        Image(decorative: img, scale: 1).resizable().interpolation(.high).scaledToFill().clipShape(Circle())
                    } else if initials.isEmpty {
                        Image(systemName: "person.fill").glyphFont(18, weight: .medium)
                    } else {
                        Text(initials).textFont(18, weight: .semibold)
                    }
                }
                .foregroundStyle(SettingsColors.strong(scheme))
                .frame(width: 56, height: 56)
                .opacity(0.5)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(name).settingsFont(15, .semibold).foregroundStyle(SettingsColors.strong(scheme).opacity(0.55))
                            .lineLimit(1).truncationMode(.middle)
                        SBadge("Unavailable")
                    }
                    if let email = account.cachedProfile?.email, !email.isEmpty, email != name {
                        Text(email).settingsFont(12).foregroundStyle(SettingsColors.muted(scheme).opacity(0.7))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }
            Text(why.explanation).settingsFont(13).foregroundStyle(SettingsColors.muted(scheme))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                SButton(retrying ? "Checking..." : "Try again") {
                    retrying = true
                    Task { _ = await account.retryUnavailable(); retrying = false }
                }
                .disabled(retrying)
                if why.allowsStartOver {
                    SButton("Start over...") { confirmStartOver = true }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Account unavailable")
        .confirmationDialog("Start over on this Mac?", isPresented: $confirmStartOver) {
            Button("Start over", role: .destructive) { _ = account.startOver() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This Mac gets a new identity and you sign in again. It then needs approval from one of your other devices.")
        }
    }
}
