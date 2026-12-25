import FondationKit
import PhotosUI
import SwiftUI

// Fondation Account on iOS (SPEC docs/account/SPEC.md, section 1).
// Settings row "Fondation Account", sign-in, profile page, Machines
// waiting to join (HostRequestsSection), Registered servers, the "Approve this device?" alert
// and the Fondation Connect section of Environments (CloudEnvironmentRows).

// MARK: - Settings row value

@MainActor
enum MobileAccountPresentation {
    static func settingsValue(_ a: AccountStore) -> String {
        // Keychain unreadable: the saved session is kept, so never "Sign in" here.
        if a.unavailable != nil { return "Unavailable" }
        #if DEBUG
        if !a.isSignedIn && a.isEphemeralBuild { return "Dev build: not persisted" }
        #endif
        guard a.isSignedIn else { return "Sign in" }
        guard let p = a.profile else { return "Checking" }
        return p.email.isEmpty ? "Signed in" : p.email
    }

    static func hostStatus(_ h: AccountHostRecord, phase: AccountRelayTunnel.Phase?) -> String {
        switch phase {
        case .online?: return "Connected · Relay online"
        case .connecting?: return "Available · Checking relay status..."
        case .approvalRequired(let host)?: return "Approve this device on \(host) if it shows code \(AccountStore.shared.approvalCode). If it shows a shorter code, update Fondation there."
        case .failed(let m)?: return m + " On \(h.name), check Settings > Fondation Connect or run `fondationd connect status`."
        default: return h.online ? "Available · Relay online" : "Relay is offline"
        }
    }

    /// What to do about a machine whose relay is offline, for the page's info button (#14). Nil otherwise.
    static func hostHelp(_ h: AccountHostRecord, phase: AccountRelayTunnel.Phase?) -> String? {
        guard phase == nil || phase == .idle, !h.online else { return nil }
        return "Other devices cannot reach this environment. On \(h.name), check Settings > Fondation Connect or run `fondationd connect status`. It stays on your Fondation Connect account and keeps its host space. Deregister it under Fondation Account → Registered servers to free it."
    }

    // [connect] Saved environments opened through the relay remember their machine, so a machine
    // deregistered elsewhere shows "It's no longer on your Fondation Connect account."
    private static let hostKey = "fondation.mobile.connectHosts"

    static func rememberHost(_ h: AccountHostRecord, url: String) {
        var map = UserDefaults.standard.dictionary(forKey: hostKey) as? [String: String] ?? [:]
        map[url] = h.id
        UserDefaults.standard.set(map, forKey: hostKey)
    }

    /// Saved environments whose machine left the account (deregistered or revoked).
    @MainActor static func orphans(_ hosts: [AccountHostRecord]) -> [MobileSavedEnvironment] {
        let map = UserDefaults.standard.dictionary(forKey: hostKey) as? [String: String] ?? [:]
        let ids = Set(hosts.map(\.id))
        return MobileEnvironmentStore.shared.saved.filter { env in map[env.url].map { !ids.contains($0) } ?? false }
    }
}

// MARK: - Screen

struct MobileAccountScreen: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared

    var body: some View {
        Group {
            if account.unavailable != nil {
                MobileAccountUnavailable()
            } else if !account.isSignedIn {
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

// MARK: - Unavailable

/// The Keychain could not be read (locked before the first unlock, access refused, a build
/// signed without the keychain entitlement). The saved sign-in is kept: the last known profile
/// shows dimmed, with Try again, and Start over only when the cause cannot go away by itself.
struct MobileAccountUnavailable: View {
    @State private var account = AccountStore.shared
    @State private var confirmStartOver = false

    var body: some View {
        MSPage(spacing: 20) {
            if let p = account.cachedProfile {
                HStack(spacing: 12) {
                    AccountAvatarBadge(image: account.cachedAvatarImage,
                                       initials: AccountAvatarInitials.from(name: p.displayName, email: p.email),
                                       seed: p.id, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.displayName.isEmpty ? p.email : p.displayName)
                            .textFont(17, weight: .semibold).foregroundStyle(MStyle.fg)
                        if !p.email.isEmpty && !p.displayName.isEmpty {
                            Text(p.email).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        }
                    }
                }
                .opacity(0.5)
                .padding(.horizontal, MSMetrics.hig.textInset)
                .accessibilityElement(children: .combine)
            }
            VStack(alignment: .leading, spacing: FMetrics.headerSpacing + 1) {
                MSSection("Account unavailable") {
                    MSTextButton(label: account.rechecking ? "Checking..." : "Try again", disabled: account.rechecking, fullWidth: true) {
                        Task { await account.retryUnavailable() }
                    }
                    .accessibilityIdentifier("account.retry")
                    if account.unavailable?.allowsStartOver == true {
                        MSSeparator()
                        MSTextButton(label: "Start over", fullWidth: true) { confirmStartOver = true }
                    }
                }
                // The error in full: a long footer would move behind the info button.
                if let explanation = account.unavailable?.explanation { MSNote(explanation) }
            }
            if let error = account.errorMessage, error != account.unavailable?.explanation {
                Text(error).textFont(MSType.footnote).foregroundStyle(MStyle.danger).padding(.horizontal, MSMetrics.hig.textInset)
            }
        }
        .confirmationDialog("Start over on this iPhone?", isPresented: $confirmStartOver, titleVisibility: .visible) {
            Button("Start over", role: .destructive) { account.startOver() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This iPhone gets a new identity and you sign in again. It then needs approval from one of your other devices.")
        }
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
            Text("One account for all your computers")
                .textFont(15).foregroundStyle(MStyle.muted)
                .padding(.horizontal, MSMetrics.hig.textInset)
            #if DEBUG
            if account.isEphemeralBuild {
                Text("Dev build: account not persisted. This build keeps the account in memory until it quits.")
                    .textFont(MSType.footnote).foregroundStyle(MStyle.warning).padding(.horizontal, MSMetrics.hig.textInset)
            }
            #endif
            if let error = account.errorMessage {
                Text(error).textFont(MSType.footnote).foregroundStyle(MStyle.danger).padding(.horizontal, MSMetrics.hig.textInset)
                    .accessibilityIdentifier("account.error")
            }
            if let pending = account.emailPendingAddress {
                codeEntry(pending)
            } else {
                quickMethods
                emailEntry
            }
            // On the page, not behind an info button: the bar keeps Cancel, the title and Settings.
            MSNote("End-to-end encrypted. Your keys never leave this iPhone.")
            if account.busy { ProgressView().frame(maxWidth: .infinity) }
        }
    }

    /// One tap, nothing to type: Apple, passkey, GitHub, in the same shape and height.
    private var quickMethods: some View {
        VStack(spacing: 12) {
            if account.providers.apple {
                // Apple's own button (HIG): its mark, wording and full-width shape.
                AccountAppleSignInButton(.signIn) { result in
                    Task { await account.signInWithApple { try result.get() } }
                }
                .frame(height: 50)
                .clipShape(Capsule())
            }
            methodButton("passkey", "Sign in with passkey") {
                Task { await account.signInWithPasskey { try await auth.assertPasskey(options: $0) } }
            }
            if account.providers.github {
                methodButton("github", "Sign in with GitHub") {
                    Task {
                        guard let back = try? await auth.webSignIn(account.beginGitHubSignIn()) else { return }
                        await account.handle(url: back)
                    }
                }
            }
        }
        .disabled(account.busy)
    }

    private var emailEntry: some View {
        VStack(alignment: .leading, spacing: 12) {
            MSHeader("Or use your e-mail")
            TextField("you@example.com", text: $email)
                .keyboardType(.emailAddress).textContentType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .textFont(MSType.body)
                .focused($focused)
                .modifier(MobileAccountField())
                .accessibilityLabel("E-mail address") // the placeholder alone left the field unnamed (BT1)
                .accessibilityIdentifier("account.email")
            mainButton("Continue with e-mail", disabled: !email.contains("@") || account.busy) {
                Task { await account.startEmail(email) }
            }
        }
    }

    /// The code is on its way: the only task left on the page. "Use another address" brings the rest back.
    private func codeEntry(_ address: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            MSHeader("Code sent to \(address)")
            TextField("12345678", text: $code)
                .keyboardType(.numberPad).textContentType(.oneTimeCode)
                .textFont(22, weight: .semibold, design: .monospaced)
                .focused($focused)
                .modifier(MobileAccountField())
                .accessibilityLabel("Sign-in code")
                .accessibilityIdentifier("account.code")
            mainButton("Sign in", disabled: code.filter(\.isNumber).count != 8 || account.busy) {
                Task { await account.verifyEmail(code: code.filter(\.isNumber)); code = "" }
            }
            MSTextButton(label: "Use another address", fullWidth: true) { account.emailPendingAddress = nil; code = "" }
        }
    }

    private func methodButton(_ provider: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                AccountProviderIcon(provider, size: 20)
                Text(label).textFont(17, weight: .medium).multilineTextAlignment(.center)
            }
            .foregroundStyle(MStyle.fg)
            .padding(.horizontal, 18).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(MStyle.chip, in: RoundedRectangle(cornerRadius: 25, style: .circular))
            .contentShape(RoundedRectangle(cornerRadius: 25, style: .circular))
        }
        .buttonStyle(.plain)
        .opacity(account.busy ? 0.45 : 1)
    }

    private func mainButton(_ label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).textFont(17, weight: .semibold)
                .frame(maxWidth: .infinity, minHeight: 36) // 50 pt with the padding of the style
        }
        .fAccentProminentButton(glass: false)
        .buttonBorderShape(.capsule)
        .disabled(disabled)
    }
}

/// Text field of the sign-in page: the shape and height of its buttons, with an edge and no fill,
/// so it reads as a place to type.
private struct MobileAccountField: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 16).frame(minHeight: 50)
            .background(MStyle.screen, in: Capsule())
            .overlay(Capsule().strokeBorder(MStyle.border, lineWidth: 1))
    }
}

struct MobileAccountWaiting: View {
    @State private var account = AccountStore.shared

    var body: some View {
        MSPage(spacing: 20) {
            MSSection("Waiting for approval", footer: "Approve this iPhone on a device already signed in. " + ApprovalCode.waitingHint,
                      info: "Open Settings > Fondation Connect on your computer, or Fondation Account on another device, and approve this iPhone. It shows this code.") {
                VStack(alignment: .leading, spacing: 10) {
                    ApprovalCodeText(account.approvalCode)
                        .textFont(28, weight: .semibold, design: .monospaced).foregroundStyle(MStyle.fg)
                        .accessibilityIdentifier("account.approvalCode")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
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

// MARK: - Profile

// Minimal page: centered header (photo, one name line, copyable root key), sign-in methods,
// one "Machines" list (servers and app installs merged), "Link a computer…" in a sheet,
// a quiet host-space counter, and Sign out at the bottom.
struct MobileAccountProfile: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    @State private var deregistering: AccountHostRecord?
    @State private var revoking: AccountDeviceRecord?
    @State private var linking = false
    @State private var auth = AccountAuthorization()

    var body: some View {
        MSPage(spacing: 24) {
            if let error = account.errorMessage {
                Text(error).textFont(MSType.footnote).foregroundStyle(MStyle.danger).padding(.horizontal, MSMetrics.hig.textInset)
            }
            if let p = account.profile {
                MobileAccountHeader(account: account, profile: p)
                    .padding(.top, 4)
                MSSection("Sign-in methods", info: AccountProviderStyle.isLinked("apple", in: p) || !account.providers.apple ? nil
                          : "Link your Apple ID to sign in on a new iPhone, iPad or Mac with Face ID or Touch ID.") {
                    ForEach(Array(p.identities.enumerated()), id: \.element.id) { i, id in
                        if i > 0 { MSSeparator(icon: true) }
                        MSRowLayout(icon: Self.icon(id.provider), label: Self.name(id.provider),
                                    description: AccountProviderStyle.note(id),
                                    detail: Self.identityDetail(id, profile: p))
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("account.method.\(id.provider)")
                    }
                    if account.providers.apple && !AccountProviderStyle.isLinked("apple", in: p) {
                        MSActionRow(icon: AccountProviderStyle.iconToken("apple"), label: "Link Apple", separated: !p.identities.isEmpty,
                                    disabled: account.busy, chevron: false) {
                            Task { await account.linkApple { try await auth.signInWithApple() } }
                        }
                        .accessibilityIdentifier("account.linkApple")
                    }
                }
            }
            // Plan, 3.3 : machines en attente et approbations passent par le centre de notifications ;
            // la liste détaillée reste en mode avancé.
            MobileAccountHostRequests().advancedOnly()
            if let notice = account.connectNotice {
                Text(notice).textFont(MSType.footnote).foregroundStyle(MStyle.muted).padding(.horizontal, MSMetrics.hig.textInset)
                    .onTapGesture { account.connectNotice = nil }
            }
            machines
            Button("Sign out", role: .destructive) { Task { await account.signOut() } }
                .textFont(15, weight: .medium)
                .foregroundStyle(MStyle.danger)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                .accessibilityIdentifier("account.signOut")
        }
        .refreshable { await account.reload() }
        .task { await account.reload() }
        .sheet(isPresented: $linking) { MobileAccountLinkSheet() }
        .alert("Deregister server?", isPresented: Binding(get: { deregistering != nil }, set: { if !$0 { deregistering = nil } }), presenting: deregistering) { h in
            Button("Cancel", role: .cancel) {}
            Button("Deregister", role: .destructive) { Task { await account.deregister(h) } }
        } message: { h in
            Text("\(h.name) will no longer be reachable through Fondation Connect. Its access will be revoked, any managed tunnel will be removed, and a host space will become available.")
        }
        .alert("Revoke this device?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), presenting: revoking) { d in
            Button("Cancel", role: .cancel) {}
            Button("Revoke", role: .destructive) { Task { await account.revoke(d) } }
        } message: { d in
            Text("\(d.name) has to be approved again before it can connect.")
        }
    }

    /// "1 of 10": quiet, in the section title row; amber when every space is used.
    @ViewBuilder private var hostCounter: some View {
        if let limit = account.hostLimit {
            let used = account.hostsUsed ?? account.hosts.count
            Text("\(used) of \(limit)")
                .textFont(MSType.caption).monospacedDigit()
                .foregroundStyle(used >= limit ? MStyle.warning : MStyle.muted)
                .padding(.trailing, MSMetrics.hig.textInset)
                .accessibilityLabel("\(used) of \(limit) host spaces used")
        }
    }

    private var machines: some View {
        let list = AccountMachines.merge(hosts: account.hosts, devices: account.devices)
        return MSSection("Computers", trailing: { hostCounter }) {
            if let err = account.hostsLoadError {
                MSRowLayout(icon: "exclamationmark.triangle", label: "Could not load computers", description: err) {
                    Button("Retry") { Task { await account.reload() } }.textFont(15, weight: .medium)
                }
                MSSeparator(icon: true)
            }
            ForEach(list) { m in
                MobileAccountMachineRow(machine: m, phase: m.host.flatMap { account.tunnelPhases[$0.id] },
                                        isRoot: m.device?.id == account.profile?.rootDeviceID,
                                        connect: { h in MobileAccountConnect.connect(h, store: store) },
                                        approve: { d in
                                            // [notices] Through the notice center: banner, bell and notification follow.
                                            Task { await NoticeCenter.shared.answer(d.approvalNoticeID, action: AppNoticeAction.approve.id) { await account.approve(d) } }
                                        },
                                        deregister: { deregistering = $0 },
                                        revoke: { revoking = $0 })
                MSSeparator(icon: true)
            }
            MSActionRow(icon: "plus", label: "Link a computer…", chevron: false) { linking = true }
                .disabled(account.hostSpacesLeft == 0)
                .accessibilityIdentifier("account.linkMachine")
        }
    }

    static func icon(_ p: String) -> String { AccountProviderStyle.iconToken(p) }

    static func name(_ p: String) -> String { AccountProviderStyle.name(p) }

    /// The connected Apple ID or GitHub account; the e-mail method does not repeat the header.
    static func identityDetail(_ id: AccountIdentity, profile p: AccountProfile) -> String? {
        AccountProviderStyle.detail(id, accountEmail: p.email)
    }
}

/// Centered header: large photo (tap to change), one line of name or e-mail, root key.
struct MobileAccountHeader: View {
    let account: AccountStore
    let profile: AccountProfile
    @State private var copied = false

    private var title: String {
        if !profile.displayName.isEmpty { return profile.displayName }
        return profile.email.isEmpty ? "Signed in" : profile.email
    }

    var body: some View {
        VStack(spacing: 10) {
            MobileAccountPhotoButton(account: account, size: 96)
            VStack(spacing: 3) {
                Text(title)
                    .textFont(22, weight: .semibold)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(MStyle.fg)
                if !profile.displayName.isEmpty && !profile.email.isEmpty {
                    Text(profile.email).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            if !profile.rootFingerprint.isEmpty {
                Button {
                    UIPasteboard.general.string = profile.rootFingerprint
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copied ? "checkmark" : "key.horizontal").glyphFont(10, weight: .semibold)
                        Text(copied ? "Copied" : profile.rootFingerprint)
                            .textFont(12, design: .monospaced)
                    }
                    .foregroundStyle(copied ? MStyle.emerald : MStyle.muted)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(MStyle.groupedCard, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .haptic(.success, trigger: copied) { _, new in new }
                .accessibilityLabel("Root key \(profile.rootFingerprint)")
                .accessibilityHint("Copies the root key")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, MSMetrics.hig.textInset)
    }
}

/// One machine: kind icon, name, "This device" badge, one quiet detail line, "…" menu.
struct MobileAccountMachineRow: View {
    let machine: AccountMachine
    let phase: AccountRelayTunnel.Phase?
    let isRoot: Bool
    let connect: (AccountHostRecord) -> Void
    let approve: (AccountDeviceRecord) -> Void
    let deregister: (AccountHostRecord) -> Void
    let revoke: (AccountDeviceRecord) -> Void

    var body: some View {
        HStack(spacing: MSMetrics.rowIconGap) {
            Image(systemName: machine.symbol)
                .glyphFont(17)
                .foregroundStyle(MStyle.fg)
                .frame(width: MSMetrics.rowIcon, height: MSMetrics.rowIcon)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(machine.name).textFont(MSType.body).foregroundStyle(MStyle.fg).lineLimit(1).truncationMode(.middle)
                    if machine.isCurrent {
                        Text("This device")
                            .textFont(11, weight: .medium)
                            .foregroundStyle(MStyle.muted)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(MStyle.fg.opacity(0.08), in: Capsule())
                    }
                }
                let detail = machine.detail(phase: phase)
                if !detail.isEmpty {
                    Text(detail).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        .lineLimit(machine.isPending ? nil : 1)
                }
                if machine.isPending, let code = machine.device?.approvalCode {
                    ApprovalCodeText(code).textFont(16, weight: .semibold, design: .monospaced).foregroundStyle(MStyle.fg)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let d = machine.device, machine.isPending {
                if d.approvalCode != nil {
                    Button(ApprovalVerb.allow.title()) { approve(d) }.textFont(15, weight: .medium)
                }
            } else if hasActions {
                Menu {
                    if let h = machine.host {
                        Button("Connect", systemImage: "bolt.horizontal") { connect(h) }
                        Button("Deregister server", systemImage: "trash", role: .destructive) { deregister(h) }
                    }
                    if let d = machine.device, !d.isCurrent, !isRoot {
                        Button("Revoke app access", systemImage: "xmark.shield", role: .destructive) { revoke(d) }
                    }
                } label: {
                    Image(systemName: "ellipsis").glyphFont(17).foregroundStyle(MStyle.muted).frame(width: 32, height: 32)
                }
                .accessibilityLabel("Actions for \(machine.name)")
            }
        }
        .padding(.horizontal, MSMetrics.hig.hPad)
        .padding(.vertical, 9)
        .frame(minHeight: MSMetrics.hig.minRowDescribed)
        .accessibilityElement(children: .contain)
    }

    private var hasActions: Bool {
        machine.host != nil || (machine.device.map { !$0.isCurrent && !isRoot } ?? false)
    }
}

/// "Link a computer…": the code field and its explanation, only while linking.
struct MobileAccountLinkSheet: View {
    @State private var account = AccountStore.shared
    @State private var code = ""
    @State private var candidate: AccountHostRecord?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            MSPage(spacing: 16) {
                MSNote("On the computer, run `fondationd connect link`, then type the code it shows. Link it only if the code matches.")
                if let h = candidate {
                    MSSection {
                        MSRowLayout(icon: AccountMachine(host: h, device: nil).symbol, label: h.name,
                                    description: "\(h.os) \(h.arch) · Fondation \(h.version)" + (h.requestedIP.map { " · \($0)" } ?? ""))
                        if let shown = h.approvalCode {
                            ApprovalCodeText(shown).textFont(22, weight: .semibold, design: .monospaced).foregroundStyle(MStyle.fg)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16).padding(.bottom, 12)
                        }
                    }
                    MSTextButton(label: "Link \(h.name)", disabled: account.busy || account.hostSpacesLeft == 0, fullWidth: true) {
                        Task { if await account.approveLinkCode(h, typed: code) { dismiss() } }
                    }
                    .msCard()
                } else {
                    MSSection {
                        // Vertical: a long code goes to a second line instead of out of the field.
                        TextField(ApprovalCode.placeholder, text: $code, axis: .vertical)
                            .textFont(22, weight: .medium, design: .monospaced)
                            .multilineTextAlignment(.center)
                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                            .focused($focused)
                            .submitLabel(.search)
                            .onChange(of: code) { _, now in
                                guard now.contains("\n") else { return }
                                code = now.replacingOccurrences(of: "\n", with: "")
                                find()
                            }
                            .padding(.vertical, 14)
                            .accessibilityLabel("Link code")
                    }
                    MSTextButton(label: "Find computer", disabled: code.trimmingCharacters(in: .whitespaces).count < 8 || account.busy, fullWidth: true, action: find)
                        .msCard()
                }
                if let err = account.failureAlert?.message ?? account.errorMessage {
                    MSNote(err)
                }
            }
            .navigationTitle("Link a computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
    }

    private func find() { Task { candidate = await account.lookupLinkCode(code) } }
}

// MARK: - Machines waiting to join (HostRequestsSection)

struct MobileAccountHostRequests: View {
    @State private var account = AccountStore.shared

    var body: some View {
        if !account.hostRequests.isEmpty || !account.awaitingHosts.isEmpty {
            MSSection("Computers waiting to join") {
                // Une demande acceptée reste listée tant que la machine ne s'est pas connectée.
                ForEach(Array(account.awaitingHosts.enumerated()), id: \.element.id) { i, h in
                    if i > 0 { MSSeparator() }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(h.name).textFont(MSType.body).foregroundStyle(MStyle.fg)
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Waiting for the computer to connect").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .accessibilityElement(children: .combine)
                }
                if !account.awaitingHosts.isEmpty && !account.hostRequests.isEmpty { MSSeparator() }
                ForEach(Array(account.hostRequests.enumerated()), id: \.element.id) { i, h in
                    if i > 0 { MSSeparator() }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(h.name).textFont(MSType.body).foregroundStyle(MStyle.fg)
                        Text("Reported: \(h.os) \(h.arch), Fondation \(h.version)").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        if let ip = h.requestedIP { Text("Seen from \(ip)").textFont(MSType.footnote).foregroundStyle(MStyle.muted) }
                        Text("Requested \(h.createdAt.formatted(.relative(presentation: .named)))").textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        if let code = h.approvalCode {
                            ApprovalCodeText(code).textFont(22, weight: .semibold, design: .monospaced).foregroundStyle(MStyle.fg)
                        }
                        Text(h.approvalProblem ?? ApprovalCode.machineHint).textFont(MSType.footnote).foregroundStyle(MStyle.muted)
                        HStack {
                            Button("Reject") { Task { await account.rejectHostRequest(h) } }.foregroundStyle(MStyle.danger)
                            Spacer()
                            Button("Add computer") { Task { await account.approveHostRequest(h) } }.fontWeight(.semibold)
                                .disabled(h.approvalCode == nil)
                        }
                        .textFont(16)
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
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
            MobileAccountPresentation.rememberHost(h, url: url.absoluteString) // [connect]
            // Already syncing with this machine: restarting the loop would cut a stream that
            // works (and a request the tunnel is holding). Hurry it instead.
            if store.baseURL != url || !store.isSyncing {
                store.reconnect(to: url)
            } else {
                store.kickSync(reason: "connect")
            }
        } catch {
            AccountStore.shared.errorMessage = (error as? LocalizedError)?.errorDescription ?? "Could not connect."
        }
    }

    /// Opens the account's machine on its own once the device is approved: with no machine
    /// in use yet, connect to the first online host (then any host) of the account.
    static func autoConnect(store: FondationStoreViewModel) async {
        let account = AccountStore.shared
        guard account.isSignedIn, account.isApproved, !store.isConnected else { return }
        if store.baseURL.host == "127.0.0.1", let port = store.baseURL.port,
           let current = account.hosts.first(where: { Int(AccountRelayTunnel.preferredPort(for: $0.id)) == port }) {
            // Already pointed at this machine: only reopen the tunnel if this process has none
            // (the tunnel reconnects on its own after a drop).
            if !account.hasTunnel(hostID: current.id) { connect(current, store: store) }
            return
        }
        // A Mac paired directly that does not answer for a moment is still the machine in use (#8).
        guard !MobileReconnectRules.keepsMachineInUse(url: store.baseURL, saved: MobileEnvironmentStore.shared.saved.map(\.url)) else { return }
        guard let h = account.hosts.first(where: { $0.online }) ?? account.hosts.first else { return }
        connect(h, store: store)
    }

    /// After a relaunch the saved loopback address has no tunnel yet: reopen it.
    static func restore(store: FondationStoreViewModel) async {
        let account = AccountStore.shared
        guard account.isSignedIn else { return }
        // Open the tunnel to the machine verified last session at once: the account round
        // trips below take a second or more, and until then 127.0.0.1 has no listener.
        if store.baseURL.host == "127.0.0.1", let port = store.baseURL.port,
           let url = account.openCachedTunnel(port: port), url != store.baseURL {
            store.reconnect(to: url)
        }
        await account.reload()
        guard store.baseURL.host == "127.0.0.1", let port = store.baseURL.port else { return }
        if let h = account.hosts.first(where: { Int(AccountRelayTunnel.preferredPort(for: $0.id)) == port }) {
            connect(h, store: store)
        }
    }
}

/// The environment the app talks to, kept across launches. Without it every cold launch
/// started on the default `127.0.0.1:7433` (nothing listens there on a phone), showed
/// "Failed to connect to 127.0.0.1", and only reached the Mac after the account round trips.
enum MobileActiveEnvironment {
    private static let key = "fondation.mobile.activeEnvironment"

    /// Launch arguments and the environment variable win (tests, agent-device), then the saved one.
    @MainActor static func launchURL() -> URL {
        if let explicit = UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL").flatMap(URL.init(string:)) { return explicit }
        if ProcessInfo.processInfo.environment["FONDATION_DAEMON_URL"] == nil,
           let saved = UserDefaults.standard.string(forKey: key).flatMap(URL.init(string:)) { return saved }
        // Installs from before this key: the Fondation Connect machine used last.
        if ProcessInfo.processInfo.environment["FONDATION_DAEMON_URL"] == nil,
           let map = UserDefaults.standard.dictionary(forKey: "fondation.mobile.connectHosts") as? [String: String],
           map.count == 1, let only = map.keys.first.flatMap(URL.init(string:)) { return only }
        return FondationStoreViewModel.defaultBaseURL
    }

    static func save(_ url: URL) {
        UserDefaults.standard.set(url.absoluteString, forKey: key)
    }

    /// Opens the Fondation Connect tunnel of the saved environment before any view exists, so
    /// its loopback listener is up when the store sends its first request.
    @MainActor static func warmStart(_ url: URL) {
        guard url.host == "127.0.0.1", let port = url.port else { return }
        let account = AccountStore.shared
        guard account.isSignedIn else { return }
        let opened = account.openCachedTunnel(port: port) != nil
        AccountRelayTunnel.appendDiagnostic("[app] warm start tunnel=\(opened)")
    }
}

/// Fondation Connect section of Environments (CloudEnvironmentRows).
struct MobileAccountEnvironmentsSection: View {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Fondation Connect").textFont(MSType.footnoteMedium).foregroundStyle(MStyle.muted).padding(.horizontal, MSMetrics.hig.textInset)
            VStack(spacing: 0) {
                if !account.isSignedIn {
                    NavigationLink { MobileAccountScreen(store: store) } label: {
                        MSRowLayout(icon: "globe", label: "Sign in to Fondation Connect") { MSChevron() }
                            .contentShape(Rectangle()) // the whole row answers, not only its text
                    }
                    .buttonStyle(MSPressStyle())
                } else if let err = account.hostsLoadError {
                    MSRowLayout(icon: "exclamationmark.triangle", label: "Could not load your computers", description: err) {
                        Button("Retry") { Task { await account.reload() } }.textFont(15, weight: .medium)
                    }
                } else if account.profile == nil {
                    MSRowLayout(label: "Loading your computers")
                } else if account.hosts.isEmpty {
                    MSRowLayout(label: "No computers linked to your account")
                }
                ForEach(Array(account.hosts.enumerated()), id: \.element.id) { i, h in
                    if i > 0 { MSSeparator(icon: true) }
                    let status = MobileAccountPresentation.hostStatus(h, phase: account.tunnelPhases[h.id])
                    Button { MobileAccountConnect.connect(h, store: store) } label: {
                        MSRowLayout(icon: "globe", label: h.name, description: status) {
                            if account.tunnelPhases[h.id] == .online { Image(systemName: "checkmark").foregroundStyle(MStyle.emerald) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MSPressStyle())
                    .accessibilityLabel("\(h.name), \(ApprovalCode.spoken(in: status))")
                    .accessibilityIdentifier("account.host.\(h.name)")
                    .pageInfoNote(h.name, MobileAccountPresentation.hostHelp(h, phase: account.tunnelPhases[h.id]))
                    .overlay(alignment: .trailing) {
                        // CloudEnvironmentRows « Manage <environnement> » : fiche du compte.
                        NavigationLink { MobileAccountScreen(store: store) } label: {
                            Image(systemName: "info.circle").glyphFont(17).foregroundStyle(MStyle.muted)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Manage \(h.name)")
                        .padding(.trailing, account.tunnelPhases[h.id] == .online ? 36 : 6)
                    }
                    MobileHostLaunchRow(host: h)
                }
                if account.hostsLoadError == nil && account.profile != nil {
                    ForEach(MobileAccountPresentation.orphans(account.hosts)) { env in
                        MSSeparator(icon: true)
                        NavigationLink { MobileAccountScreen(store: store) } label: {
                            MSRowLayout(icon: "globe", label: env.label, description: "Removed from your account") {
                                Text("Open Fondation Account").textFont(15).foregroundStyle(MStyle.muted)
                            }
                        }
                        .buttonStyle(MSPressStyle())
                        // Appui long pour oublier l'environnement sur cet appareil.
                        .contextMenu {
                            Button("Remove from this device", systemImage: "trash", role: .destructive) {
                                MobileEnvironmentStore.shared.remove(env.id)
                            }
                        }
                        .accessibilityHint("Long press to remove from this device")
                        .accessibilityAction(named: "Remove \(env.label) from this device") {
                            MobileEnvironmentStore.shared.remove(env.id)
                        }
                    }
                }
            }
            .background(MStyle.groupedCard)
            .clipShape(RoundedRectangle(cornerRadius: MSMetrics.hig.radius, style: .continuous))
        }
        .task { if account.isSignedIn { await account.reload() } }
    }
}

// MARK: - App-wide: deep links, tunnel restore, "Approve this device?"

struct MobileAccountRootModifier: ViewModifier {
    @Bindable var store: FondationStoreViewModel
    @State private var account = AccountStore.shared
    /// « New device signed in to <environnement> » : appareils approuvés depuis la dernière visite.
    @State private var newDevices: [AccountDeviceRecord] = []
    private static let seenKey = "fondation.mobile.connectDevicesSeen"
    @Environment(\.scenePhase) private var scenePhase
    /// Live copy of `scenePhase` for the polling loop below (its closure keeps the value it saw).
    @State private var active = true

    func body(content: Content) -> some View {
        content
            .mobileConnectOnboarding(store: store) // [parity-w3] Set up Fondation Connect
            .onOpenURL { url in Task { await account.handle(url: url) } }
            .onChange(of: scenePhase) { _, phase in
                AccountRelayTunnel.appendDiagnostic("[app] scenePhase=\(phase)")
                active = phase == .active
                // The tunnels measure the suspension from here (listener check on resume).
                if phase == .background { account.suspendTunnels() }
                // Back from the background: the relay socket (and maybe the loopback listener)
                // died while iOS suspended the app. Re-check at once instead of waiting for a ping.
                guard phase == .active, account.isSignedIn else { return }
                account.resumeTunnels()
                // Hurry the sync loop; never restart it: an attempt under way may be one the
                // tunnel is about to deliver.
                store.kickSync(reason: "scene active")
            }
            .task {
                await MobileAccountConnect.restore(store: store)
                await MobileAccountConnect.autoConnect(store: store)
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(account.isApproved ? 10 : 3))
                    // In the background nothing shows the result: no account calls, no battery.
                    guard active, account.isSignedIn else { continue }
                    await account.reload()
                    guard account.isApproved else { continue }
                    await MobileAccountConnect.autoConnect(store: store)
                    // [notices] A device waiting for approval is a notice (AppNoticeSources, FondationKit):
                    // banner, bell and notification with Approve / Deny, instead of an alert here.
                    if newDevices.isEmpty { announceNewDevices() }
                }
            }
            .alert(AccountNewDeviceNotice.title(hosts: account.hosts.map(\.name)), isPresented: Binding(get: { !newDevices.isEmpty && !account.hosts.isEmpty }, set: { if !$0 { markSeen() } })) {
                Button("OK") { markSeen() }
            } message: {
                Text(AccountNewDeviceNotice.message(devices: newDevices.map(\.name), hostCount: account.hosts.count))
            }
            .alert(account.failureAlert?.title ?? "", isPresented: Binding(get: { account.failureAlert != nil }, set: { if !$0 { account.failureAlert = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(account.failureAlert?.message ?? "") }
    }

    private func announceNewDevices() {
        let stored = UserDefaults.standard.stringArray(forKey: Self.seenKey).map(Set.init)
        if stored == nil {
            // Premier passage : les appareils déjà là ne sont pas nouveaux.
            UserDefaults.standard.set(account.devices.map(\.id), forKey: Self.seenKey)
            return
        }
        newDevices = AccountNewDeviceNotice.unseen(account.devices, seen: stored)
    }

    private func markSeen() {
        var seen = Set(UserDefaults.standard.stringArray(forKey: Self.seenKey) ?? [])
        seen.formUnion(newDevices.map(\.id))
        UserDefaults.standard.set(Array(seen), forKey: Self.seenKey)
        newDevices = []
    }
}

extension View {
    func mobileAccountRoot(store: FondationStoreViewModel) -> some View { modifier(MobileAccountRootModifier(store: store)) }
}

// MARK: - Profile photo (PhotosPicker or camera, circular crop)

/// The account photo with an edit badge. Tap: choose a photo, take one, or remove it.
struct MobileAccountPhotoButton: View {
    let account: AccountStore
    var size: CGFloat = 96
    @State private var pickerItem: PhotosPickerItem?
    @State private var showPicker = false
    @State private var showCamera = false
    @State private var cropping: MobileCropImage?

    private var cameraAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    var body: some View {
        Menu {
            Button("Choose Photo…", systemImage: "photo.on.rectangle") { showPicker = true }
            if cameraAvailable {
                Button("Take Photo…", systemImage: "camera") { showCamera = true }
            }
            if account.avatarImage != nil {
                Button("Remove Photo", systemImage: "trash", role: .destructive) { Task { await account.removeAvatar() } }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                AccountAvatarView(store: account, size: size)
                    .overlay {
                        if account.avatarBusy {
                            Circle().fill(.black.opacity(0.35))
                            ProgressView().tint(.white)
                        }
                    }
                Image(systemName: "camera.fill")
                    .glyphFont(size * 0.13, weight: .semibold)
                    .foregroundStyle(MStyle.fg)
                    .frame(width: size * 0.32, height: size * 0.32)
                    .background(MStyle.groupedCard, in: Circle())
                    .overlay(Circle().strokeBorder(MStyle.screen, lineWidth: 3))
                    .offset(x: 2, y: 2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(account.avatarImage == nil ? "Add profile photo" : "Change profile photo")
        .accessibilityIdentifier("account.photo")
        .photosPicker(isPresented: $showPicker, selection: $pickerItem, matching: .images, preferredItemEncoding: .current)
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                // Original bytes (HEIC included): ImageIO decodes them, the crop makes a JPEG.
                if let data = try? await item.loadTransferable(type: Data.self), let img = AvatarImageIO.load(data) {
                    cropping = MobileCropImage(image: img)
                } else {
                    account.avatarError = "This photo could not be opened."
                }
                pickerItem = nil
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            MobileAvatarCameraPicker { data in
                showCamera = false
                if let data, let img = AvatarImageIO.load(data) { cropping = MobileCropImage(image: img) }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $cropping) { item in
            NavigationStack {
                AvatarCropView(image: item.image, viewport: 300, onCancel: { cropping = nil }) { jpeg in
                    cropping = nil
                    Task { await account.setAvatar(jpeg: jpeg) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MStyle.screen.ignoresSafeArea())
                .navigationTitle("Move and Scale")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.large])
        }
        .overlay(alignment: .bottom) {
            if let err = account.avatarError {
                Text(err).textFont(MSType.caption).foregroundStyle(MStyle.danger)
                    .fixedSize().offset(y: 22)
                    .onTapGesture { account.avatarError = nil }
            }
        }
    }
}

struct MobileCropImage: Identifiable {
    let id = UUID()
    let image: CGImage
}

/// Camera capture (UIImagePickerController), returns JPEG bytes or nil when cancelled.
struct MobileAvatarCameraPicker: UIViewControllerRepresentable {
    let done: (Data?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let c = UIImagePickerController()
        c.sourceType = .camera
        c.cameraDevice = .front
        c.delegate = context.coordinator
        return c
    }

    func updateUIViewController(_ c: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (Data?) -> Void
        init(done: @escaping (Data?) -> Void) { self.done = done }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.95))
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }
    }
}
