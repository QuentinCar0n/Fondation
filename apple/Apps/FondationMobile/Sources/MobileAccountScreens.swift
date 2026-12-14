import FondationKit
import SwiftUI

// Fondation Account on iOS, T3 Connect parity (SPEC docs/account/SPEC.md 1.1).
// Settings row "Fondation Account", sign-in, profile page (T3ConnectProfilePage), Machines
// waiting to join (HostRequestsSection), Registered servers, the "Approve this device?" alert
// and the Fondation Connect section of Environments (CloudEnvironmentRows).

// MARK: - Settings row value

@MainActor
enum MobileAccountPresentation {
    static func settingsValue(_ a: AccountStore) -> String {
        guard a.isSignedIn else { return "Sign in" }
        guard let p = a.profile else { return "Checking" }
        return p.email.isEmpty ? "Signed in" : p.email
    }

    static func hostStatus(_ h: AccountHostRecord, phase: AccountRelayTunnel.Phase?) -> String {
        switch phase {
        case .online?: return "Connected · Relay online"
        case .connecting?: return "Available · Checking relay status..."
        case .approvalRequired(let code, let host)?: return "Approve this device on \(host). It shows code \(code)."
        case .failed(let m)?: return m
        default: return h.online ? "Available · Relay online" : "Relay is offline."
        }
    }
}

// MARK: - Screen

struct MobileAccountScreen: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared

    var body: some View {
        Group {
            if !account.isSignedIn {
                MobileAccountSignIn()
            } else if !account.isApproved {
                MobileAccountWaiting()
            } else {
                MobileAccountProfile(store: store)
            }
        }
        .navigationTitle("Fondation Account")
        .navigationBarTitleDisplayMode(.inline)
        .task { await account.reload() }
    }
}

// MARK: - Sign-in

struct MobileAccountSignIn: View {
    @State private var account = AccountStore.shared
    @State private var auth = AccountAuthorization()
    @State private var email = ""
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        MSPage(spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Sign in once to connect to all your computers.")
                    .font(.system(size: 22, weight: .semibold)).foregroundStyle(T3M.fg)
                Text("Your threads stay end-to-end encrypted between this iPhone and your machines. The relay only sees sealed traffic.")
                    .font(MSType.footnote).foregroundStyle(T3M.muted)
            }
            .padding(.horizontal, 7)
            if let error = account.errorMessage {
                Text(error).font(MSType.footnote).foregroundStyle(T3M.danger).padding(.horizontal, 7)
                    .accessibilityIdentifier("account.error")
            }
            MSSection("E-mail") {
                if let pending = account.emailPendingAddress {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("We sent a link and an 8-digit code to \(pending).").font(MSType.footnote).foregroundStyle(T3M.muted)
                        TextField("12345678", text: $code)
                            .keyboardType(.numberPad).textContentType(.oneTimeCode)
                            .font(.system(size: 22, weight: .semibold, design: .monospaced))
                            .focused($focused)
                            .accessibilityIdentifier("account.code")
                    }
                    .padding(14)
                    MSSeparator()
                    MSTextButton(label: "Sign in", disabled: code.filter(\.isNumber).count != 8 || account.busy, fullWidth: true) {
                        Task { await account.verifyEmail(code: code.filter(\.isNumber)); code = "" }
                    }
                    MSSeparator()
                    MSTextButton(label: "Use another address", fullWidth: true) { account.emailPendingAddress = nil; code = "" }
                } else {
                    TextField("you@example.com", text: $email)
                        .keyboardType(.emailAddress).textContentType(.emailAddress)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(MSType.body).padding(14)
                        .focused($focused)
                        .accessibilityIdentifier("account.email")
                    MSSeparator()
                    MSTextButton(label: "Continue with e-mail", disabled: !email.contains("@") || account.busy, fullWidth: true) {
                        Task { await account.startEmail(email) }
                    }
                }
            }
            MSSection("Other methods", footer: "This iPhone keeps its own keys. Signing in never moves them off the device.") {
                MSActionRow(icon: "apple.logo", label: "Sign in with Apple", chevron: false) {
                    Task {
                        guard let r = try? await auth.signInWithApple() else { return }
                        await account.signInWithApple(identityToken: r.identityToken, rawNonce: r.rawNonce, fullName: r.fullName)
                    }
                }
                MSActionRow(icon: "person.badge.key", label: "Sign in with passkey", separated: true, chevron: false) {
                    Task { await account.signInWithPasskey { try await auth.assertPasskey(options: $0) } }
                }
                if account.providers.github {
                    MSActionRow(icon: "chevron.left.forwardslash.chevron.right", label: "Sign in with GitHub", separated: true, chevron: false) {
                        Task {
                            guard let back = try? await auth.webSignIn(account.api.githubStartURL) else { return }
                            await account.handle(url: back)
                        }
                    }
                }
            }
            if account.busy { ProgressView().frame(maxWidth: .infinity) }
        }
    }
}

struct MobileAccountWaiting: View {
    @State private var account = AccountStore.shared

    var body: some View {
        MSPage(spacing: 20) {
            MSSection("Waiting for approval", footer: "Open Settings > Fondation Connect on your Mac, or Fondation Account on another device, and approve this iPhone.") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Approve this device on a device already signed in. It shows code:")
                        .font(MSType.footnote).foregroundStyle(T3M.muted)
                    Text(account.approvalCode)
                        .font(.system(size: 28, weight: .semibold, design: .monospaced)).foregroundStyle(T3M.fg)
                        .accessibilityIdentifier("account.approvalCode")
                }
                .padding(14)
                MSSeparator()
                MSTextButton(label: "Check again", fullWidth: true) { Task { await account.reload() } }
                MSSeparator()
                MSTextButton(label: "Sign out", fullWidth: true) { Task { await account.signOut() } }
            }
        }
        .task {
            while !account.isApproved && account.isSignedIn && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                await account.reload()
            }
        }
    }
}

// MARK: - Profile (T3ConnectProfilePage)

struct MobileAccountProfile: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    @State private var deregistering: AccountHostRecord?
    @State private var revoking: AccountDeviceRecord?

    var body: some View {
        MSPage(spacing: 20) {
            if let error = account.errorMessage {
                Text(error).font(MSType.footnote).foregroundStyle(T3M.danger).padding(.horizontal, 7)
            }
            if let p = account.profile {
                MSSection("Account") {
                    MSRowLayout(icon: "person.crop.circle", label: p.displayName.isEmpty ? (p.email.isEmpty ? "Signed in" : p.email) : p.displayName,
                                description: p.email.isEmpty ? nil : p.email, detail: p.rootFingerprint)
                    ForEach(p.identities) { id in
                        MSSeparator()
                        MSRowLayout(icon: icon(id.provider), label: name(id.provider), detail: id.label)
                    }
                }
            }
            MobileAccountHostRequests()
            MSSection("Registered servers", footer: "Connections on this device are managed in Settings.") {
                if account.hosts.isEmpty {
                    MSRowLayout(label: "No servers registered", description: "Link a server from its local Settings to reach it through Fondation Connect.")
                }
                ForEach(Array(account.hosts.enumerated()), id: \.element.id) { i, h in
                    if i > 0 { MSSeparator() }
                    MSRowLayout(icon: "desktopcomputer", label: h.name,
                                description: "Linked \(h.approvedAt?.formatted(date: .abbreviated, time: .omitted) ?? "") · Managed tunnel") {
                        Menu {
                            Button("Connect") { MobileAccountConnect.connect(h, store: store) }
                            Button("Deregister", role: .destructive) { deregistering = h }
                        } label: {
                            Image(systemName: "ellipsis").font(.system(size: 17)).foregroundStyle(T3M.muted).frame(width: 32, height: 32)
                        }
                        .accessibilityLabel("Actions for \(h.name)")
                    }
                }
            }
            MSSection("Fondation Connect devices") {
                ForEach(Array(account.devices.filter { $0.status != "revoked" && $0.status != "denied" }.enumerated()), id: \.element.id) { i, d in
                    if i > 0 { MSSeparator() }
                    MSRowLayout(icon: d.platform == "ios" ? "iphone" : "laptopcomputer",
                                label: d.name + (d.isCurrent ? " (This device)" : ""),
                                description: d.status == "pending" ? "Waiting for approval · code \(d.approvalCode)" : nil) {
                        if d.status == "pending" {
                            Button("Approve") { Task { await account.approve(d) } }.font(.system(size: 15, weight: .medium))
                        } else if !d.isCurrent && d.id != account.profile?.rootDeviceID {
                            Button("Revoke") { revoking = d }.font(.system(size: 15)).foregroundStyle(T3M.danger)
                        }
                    }
                }
            }
            MSSection {
                MSActionRow(icon: "rectangle.portrait.and.arrow.right", label: "Sign out", danger: true, chevron: false) {
                    Task { await account.signOut() }
                }
            }
        }
        .refreshable { await account.reload() }
        .task { await account.reload() }
        .alert("Deregister server?", isPresented: Binding(get: { deregistering != nil }, set: { if !$0 { deregistering = nil } }), presenting: deregistering) { h in
            Button("Cancel", role: .cancel) {}
            Button("Deregister", role: .destructive) { Task { await account.deregister(h) } }
        } message: { h in
            Text("\(h.name) will no longer be reachable through Fondation Connect.")
        }
        .alert("Revoke this device?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), presenting: revoking) { d in
            Button("Cancel", role: .cancel) {}
            Button("Revoke", role: .destructive) { Task { await account.revoke(d) } }
        } message: { d in
            Text("\(d.name) has to be approved again before it can connect.")
        }
    }

    private func icon(_ p: String) -> String {
        switch p { case "apple": "apple.logo"; case "passkey": "person.badge.key"; case "github": "chevron.left.forwardslash.chevron.right"; default: "envelope" }
    }

    private func name(_ p: String) -> String {
        switch p { case "email": "E-mail"; case "apple": "Apple"; case "github": "GitHub"; case "passkey": "Passkey"; default: p.capitalized }
    }
}

// MARK: - Machines waiting to join (HostRequestsSection)

struct MobileAccountHostRequests: View {
    @State private var account = AccountStore.shared

    var body: some View {
        if !account.hostRequests.isEmpty {
            MSSection("Machines waiting to join") {
                ForEach(Array(account.hostRequests.enumerated()), id: \.element.id) { i, h in
                    if i > 0 { MSSeparator() }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(h.name).font(MSType.body).foregroundStyle(T3M.fg)
                        Text("Reported: \(h.os) \(h.arch), Fondation \(h.version)").font(MSType.footnote).foregroundStyle(T3M.muted)
                        if let ip = h.requestedIP { Text("Seen from \(ip)").font(MSType.footnote).foregroundStyle(T3M.muted) }
                        Text("Requested \(h.createdAt.formatted(.relative(presentation: .named)))").font(MSType.footnote).foregroundStyle(T3M.muted)
                        Text(h.code).font(.system(size: 22, weight: .semibold, design: .monospaced)).foregroundStyle(T3M.fg)
                        Text("Add it only if the machine shows this code.").font(MSType.footnote).foregroundStyle(T3M.muted)
                        HStack {
                            Button("Reject") { Task { await account.rejectHostRequest(h) } }.foregroundStyle(T3M.danger)
                            Spacer()
                            Button("Add machine") { Task { await account.approveHostRequest(h) } }.fontWeight(.semibold)
                        }
                        .font(.system(size: 16))
                        .padding(.top, 4)
                    }
                    .padding(14)
                }
            }
        }
    }
}

// MARK: - Connecting through the relay

@MainActor
enum MobileAccountConnect {
    /// Opens the end-to-end tunnel and points the app at its loopback address. The daemon is
    /// never contacted directly: every byte goes through the relay, sealed with Noise.
    static func connect(_ h: AccountHostRecord, store: FondationStoreViewModel) {
        do {
            let url = try AccountStore.shared.openTunnel(to: h)
            MobileEnvironmentStore.shared.add(url: url.absoluteString, label: h.name)
            store.reconnect(to: url)
        } catch {
            AccountStore.shared.errorMessage = (error as? LocalizedError)?.errorDescription ?? "Could not connect."
        }
    }

    /// After a relaunch the saved loopback address has no tunnel yet: reopen it.
    static func restore(store: FondationStoreViewModel) async {
        let account = AccountStore.shared
        guard account.isSignedIn else { return }
        await account.reload()
        guard store.baseURL.host == "127.0.0.1", let port = store.baseURL.port else { return }
        if let h = account.hosts.first(where: { Int(AccountRelayTunnel.preferredPort(for: $0.id)) == port }) {
            connect(h, store: store)
        }
    }
}

/// Fondation Connect section of Environments (CloudEnvironmentRows).
struct MobileAccountEnvironmentsSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fondation Connect").font(MSType.footnoteMedium).foregroundStyle(T3M.muted).padding(.horizontal, 7)
            VStack(spacing: 0) {
                if !account.isSignedIn {
                    NavigationLink { MobileAccountScreen(store: store) } label: {
                        MSRowLayout(icon: "globe", label: "Sign in to Fondation Connect", description: "Reach your machines from anywhere.") { MSChevron() }
                    }
                    .buttonStyle(MSPressStyle())
                } else if account.profile == nil {
                    MSRowLayout(label: "Loading linked cloud environments.")
                } else if account.hosts.isEmpty {
                    MSRowLayout(label: "No additional linked cloud environments.")
                }
                ForEach(Array(account.hosts.enumerated()), id: \.element.id) { i, h in
                    if i > 0 { MSSeparator() }
                    Button { MobileAccountConnect.connect(h, store: store) } label: {
                        MSRowLayout(icon: "globe", label: h.name, description: MobileAccountPresentation.hostStatus(h, phase: account.tunnelPhases[h.id])) {
                            if account.tunnelPhases[h.id] == .online { Image(systemName: "checkmark").foregroundStyle(T3M.emerald) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MSPressStyle())
                    .accessibilityIdentifier("account.host.\(h.name)")
                }
            }
            .background(T3M.groupedCard)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .task { if account.isSignedIn { await account.reload() } }
    }
}

// MARK: - App-wide: deep links, tunnel restore, "Approve this device?"

struct MobileAccountRootModifier: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    @State private var asking: AccountDeviceRecord?
    @State private var answered: Set<String> = []

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in Task { await account.handle(url: url) } }
            .task {
                await MobileAccountConnect.restore(store: store)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    guard account.isSignedIn && account.isApproved else { continue }
                    await account.reload()
                    if asking == nil, let d = account.pendingDevices.first(where: { !answered.contains($0.id) }) { asking = d }
                }
            }
            .alert("Approve this device?", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { d in
                Button("Deny", role: .destructive) { answered.insert(d.id); Task { await account.deny(d) } }
                Button("Approve") { answered.insert(d.id); Task { await account.approve(d) } }
            } message: { d in
                Text("\(d.name) wants to join your Fondation account. It shows code \(d.approvalCode). Approve it only if that code matches.")
            }
    }
}

extension View {
    func mobileAccountRoot(store: FondationStoreViewModel) -> some View { modifier(MobileAccountRootModifier(store: store)) }
}
