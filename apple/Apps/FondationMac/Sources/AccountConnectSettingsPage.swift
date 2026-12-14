import FondationKit
import SwiftUI

/// Settings > Connections > Fondation Connect: the account, this machine on the relay, the
/// devices of the account and the machines waiting to join (T3 Connect equivalent).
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

    private var daemonStatus: String { daemon["status"] as? String ?? "unlinked" }
    private var daemonEnabled: Bool { daemon["enabled"] as? Bool ?? false }
    private var relayState: String { daemon["relay"] as? String ?? "offline" }
    private var thisHostID: String { daemon["host_id"] as? String ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            accountSection
            if account.isSignedIn && account.isApproved {
                environmentSection
                devicesSection
                hostRequestsSection
                serversSection
            }
        }
        .task {
            await account.reload()
            await refreshDaemon()
        }
        .task(id: account.isApproved) {
            // T3 polls host requests every 10 s; same cadence here while the page is open.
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
            Text("\(confirmDeregister?.name ?? "This server") will no longer be reachable through Fondation Connect. It keeps working on its own network.")
        }
    }

    private func refreshDaemon() async {
        daemon = await AccountStore.daemonCloudStatus(daemon: store.baseURL) ?? [:]
    }

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        SSection("Fondation Connect", subtitle: "Reach this Mac and your other machines from anywhere. Threads stay end-to-end encrypted: the relay only sees sealed traffic.") {
            if let error = account.errorMessage {
                SRow("Something went wrong", error) {
                    SSmallButton("Dismiss") { account.errorMessage = nil }
                }
            }
            if !account.isSignedIn {
                signIn
            } else if !account.isApproved {
                SRow("Waiting for approval", "Approve this device on a device already signed in to your Fondation account. It shows code \(account.approvalCode).") {
                    HStack(spacing: 8) {
                        SMuted(account.approvalCode, mono: true)
                        SSmallButton("Refresh") { Task { await account.reload() } }
                        SSmallButton("Sign out") { Task { await account.signOut() } }
                    }
                }
            } else if let p = account.profile {
                SRow(p.displayName.isEmpty ? (p.email.isEmpty ? "Signed in" : p.email) : p.displayName,
                     [p.email, "Root key \(p.rootFingerprint)"].filter { !$0.isEmpty }.joined(separator: " · ")) {
                    SSmallButton("Sign out") { Task { await account.signOut() } }
                }
                SStackRow("Sign-in methods", "Any of these opens the same account.") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(p.identities) { id in
                            HStack {
                                Text(providerName(id.provider)).font(SFont.ui(13, .medium)).foregroundStyle(SettingsColors.strong(scheme))
                                SMuted(id.label)
                                Spacer()
                                if p.identities.count > 1 {
                                    SSmallButton("Remove", destructive: true) { Task { await account.unlink(id) } }
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            SSmallButton("Add passkey") { Task { await account.addPasskey { try await auth.registerPasskey(options: $0) } } }
                            if account.providers.github {
                                SSmallButton("Link GitHub") {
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
        SRow("Sign in", "Sign in to make this environment available to your other devices through Fondation Connect.") {
            EmptyView()
        }
        if let pending = account.emailPendingAddress {
            SRow("Check your e-mail", "We sent a sign-in link and an 8-digit code to \(pending). Open the link on this Mac or type the code.") {
                HStack(spacing: 8) {
                    STextField(placeholder: "12345678", text: $code, width: 120, mono: true) { verify() }
                    SButton("Sign in", prominent: true) { verify() }
                    SSmallButton("Use another address") { account.emailPendingAddress = nil; code = "" }
                }
            }
        } else {
            SRow("Continue with e-mail", "No password: you get a link and a code.") {
                HStack(spacing: 8) {
                    STextField(placeholder: "you@example.com", text: $email, width: 220) { sendLink() }
                    SButton("Send link", prominent: true) { sendLink() }
                }
            }
        }
        SStackRow("Other methods", "Your devices keep their own keys; signing in never moves them.") {
            HStack(spacing: 8) {
                SButton("Sign in with Apple", systemImage: "apple.logo") {
                    Task {
                        guard let r = try? await auth.signInWithApple() else { return }
                        await account.signInWithApple(identityToken: r.identityToken, rawNonce: r.rawNonce, fullName: r.fullName)
                    }
                }
                SButton("Sign in with passkey", systemImage: "person.badge.key") {
                    Task { await account.signInWithPasskey { try await auth.assertPasskey(options: $0) } }
                }
                if account.providers.github {
                    SButton("Sign in with GitHub") {
                        Task {
                            guard let back = try? await auth.webSignIn(account.api.githubStartURL) else { return }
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

    private func providerName(_ p: String) -> String {
        switch p { case "email": "E-mail"; case "apple": "Apple"; case "github": "GitHub"; case "passkey": "Passkey"; default: p.capitalized }
    }

    // MARK: This environment

    private var relayDetail: String {
        if daemonStatus != "linked" { return "Sign in to make this environment available to your other devices through Fondation Connect." }
        guard daemonEnabled else { return "Fondation Connect is off for this environment." }
        switch relayState {
        case "online": return "This environment is available to your other devices through Fondation Connect. Relay online"
        case "connecting": return "Checking relay status…"
        default: return "Relay offline" + ((daemon["last_error"] as? String).map { ". \($0)" } ?? "")
        }
    }

    @ViewBuilder private var environmentSection: some View {
        SSection(store.shell?.environment.name ?? "This Mac") {
            SRow("Enable Fondation Connect", relayDetail) {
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
            SRow("Require approval for new Fondation Connect devices", "Devices that sign in to your Fondation account wait until someone already connected here approves them.") {
                SSwitch(isOn: store.serverBinding(\.requireDeviceApproval, fallback: false), label: "Require approval for new Fondation Connect devices")
            }
        }
    }

    // MARK: Devices

    @ViewBuilder private var devicesSection: some View {
        SSection("Fondation Connect devices") {
            let rows = account.devices.filter { $0.status == "pending" || $0.status == "approved" }
            if rows.isEmpty {
                SRow("No device has connected through Fondation Connect yet.")
            }
            ForEach(rows) { d in
                SRow(d.name + (d.isCurrent ? " (This device)" : ""), deviceDetail(d)) {
                    HStack(spacing: 8) {
                        if d.status == "pending" {
                            SMuted(d.approvalCode, mono: true)
                            SSmallButton("Deny", destructive: true) { Task { await account.deny(d) } }
                            SSmallButton("Approve", prominent: true) { Task { await account.approve(d) } }
                        } else if !d.isCurrent && d.id != account.profile?.rootDeviceID {
                            SConfirmSmall(title: "Revoke", confirmTitle: "Revoke \(d.name)?",
                                          message: "The device has to be approved here before it can connect again.",
                                          confirmLabel: "Revoke") { Task { await account.revoke(d) } }
                        }
                    }
                }
            }
        }
    }

    private func deviceDetail(_ d: AccountDeviceRecord) -> String {
        let platform = d.platform == "ios" ? "iPhone or iPad" : d.platform == "macos" ? "Mac" : d.platform
        if d.status == "pending" { return "Waiting for approval · \(platform). Approve it only if it shows code \(d.approvalCode)." }
        let seen = d.lastSeenAt.map { "Last seen \($0.formatted(.relative(presentation: .named)))" } ?? "Approved"
        return "\(platform) · \(seen)" + (d.id == account.profile?.rootDeviceID ? " · Root device" : "")
    }

    // MARK: Machines waiting to join

    @ViewBuilder private var hostRequestsSection: some View {
        if !account.hostRequests.isEmpty {
            SSection("Machines waiting to join") {
                ForEach(account.hostRequests) { h in
                    SStackRow(h.name, "Reported: \(h.os) \(h.arch), Fondation \(h.version)" + (h.requestedIP.map { " · Seen from \($0)" } ?? "") + " · Requested \(h.createdAt.formatted(.relative(presentation: .named)))") {
                        HStack(spacing: 12) {
                            Text(h.code).font(.system(size: 15, weight: .semibold, design: .monospaced)).foregroundStyle(SettingsColors.strong(scheme))
                            SMuted("Add it only if the machine shows this code.")
                            Spacer()
                            SSmallButton("Reject", destructive: true) { Task { await account.rejectHostRequest(h) } }
                            SSmallButton("Add machine", prominent: true) { Task { await account.approveHostRequest(h) } }
                        }
                    }
                }
            }
        }
    }

    // MARK: Registered servers

    @ViewBuilder private var serversSection: some View {
        SSection("Registered servers") {
            if account.hosts.isEmpty {
                SRow("No servers registered", "Link a server from its local Settings to reach it through Fondation Connect.")
            }
            ForEach(account.hosts) { h in
                SRow(h.name + (h.id == thisHostID ? " (This Mac)" : ""), serverDetail(h)) {
                    SSmallButton("Deregister", destructive: true) { confirmDeregister = h }
                }
            }
        }
    }

    private func serverDetail(_ h: AccountHostRecord) -> String {
        let linked = h.approvedAt.map { "Linked \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "Linked"
        let trust = account.verify(host: h) ? "Certificate verified" : "Certificate does not verify"
        return "\(linked) · \(h.online ? "Relay online" : "Relay offline") · \(trust)"
    }
}
