import CoreGraphics
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The Fondation account as the apps see it: session, profile, devices, machines and the
/// relay tunnels. Shared by the Mac settings page and the iOS account screens.
@MainActor
@Observable
public final class AccountStore {
    /// The shared store. Reading it the first time touches the Keychain (device keys, session),
    /// which can block on a macOS authorization prompt: screens call `loadShared()` first so that
    /// read happens off the main thread, and show a loading state until `isSharedLoaded`.
    public static var shared: AccountStore {
        if let s = sharedStore { return s }
        let s = AccountStore()
        sharedStore = s
        return s
    }
    private static var sharedStore: AccountStore?
    public static var isSharedLoaded: Bool { sharedStore != nil }

    /// Builds the shared store with its Keychain reads done on a background thread.
    public static func loadShared() async -> AccountStore {
        if let s = sharedStore { return s }
        let secrets = AccountKeychain.system, account = keychainAccount
        let launch = await Task.detached(priority: .userInitiated) {
            readSecrets(secrets, account: account)
        }.value
        if let s = sharedStore { return s }
        let s = AccountStore(serviceURL: configuredServiceURL, launch: launch, secrets: secrets)
        sharedStore = s
        return s
    }

    /// The account service. Order: environment (tests, local proof), saved setting, built-in.
    public static let builtInServiceURL = "https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io"
    public static var configuredServiceURL: URL {
        if let env = ProcessInfo.processInfo.environment["FONDATION_ACCOUNT_URL"], let u = URL(string: env) { return u }
        if let saved = UserDefaults.standard.string(forKey: "fondation.account.url"), let u = URL(string: saved) { return u }
        return URL(string: builtInServiceURL)!
    }

    public private(set) var serviceURL: URL
    public private(set) var session: AccountSession?
    public private(set) var profile: AccountProfile?
    public private(set) var devices: [AccountDeviceRecord] = []
    public private(set) var hosts: [AccountHostRecord] = []
    public private(set) var hostRequests: [AccountHostRecord] = []
    // [connect] Host spaces of the account, and why the list is missing.
    public private(set) var hostLimit: Int?
    public private(set) var hostsUsed: Int?
    public private(set) var hostsLoadError: String?
    /// Last outcome of a machine action, shown under the list ("access was revoked ...").
    public var connectNotice: String?
    public private(set) var tunnelPhases: [String: AccountRelayTunnel.Phase] = [:]
    /// Path carrying each tunnel (LAN direct or relay), observable for the connection status.
    public private(set) var tunnelLinks: [String: AccountRelayTunnel.LinkKind] = [:]
    public private(set) var providers = AccountProviders.assumed
    /// Profile image of the account (the service's 512 px JPEG), decoded; nil shows initials.
    public private(set) var avatarImage: CGImage?
    /// Etag of `avatarImage`: the image is fetched again only when the profile names another.
    public private(set) var avatarETag: String?
    /// An upload or removal of the profile image is running.
    public private(set) var avatarBusy = false
    /// Last profile image error, shown under the photo controls.
    public var avatarError: String?
    /// Disk cache of the profile image (tests point it at a temporary folder).
    public var avatarCache = AccountAvatarCache()
    public var busy = false
    public var errorMessage: String?
    public var emailPendingAddress: String?
    /// Échec d'une action sur une machine, en alerte titrée.
    public var failureAlert: AccountFailureAlert?
    /// Machines ajoutées qui ne se sont pas encore connectées au relais.
    public private(set) var awaitingHosts: [AccountHostRecord] = []

    /// This device's identity. While `unavailable` is set these are throwaway keys that are
    /// never saved and never used: sign-in and every account call are refused until recovery.
    public private(set) var keys: AccountDeviceKeys
    public var deviceName: String
    public var platform: String
    private var tunnels: [String: AccountRelayTunnel] = [:]
    private var refreshTask: Task<AccountSession?, Never>?

    /// Set when the Keychain could not be read (locked, access denied, a build without the
    /// keychain entitlement...). Not "signed out": the stored session and identity are kept,
    /// nothing is written or deleted, and the store retries on app activation and on a backoff.
    public private(set) var unavailable: AccountUnavailableReason?
    /// Last known profile (disk cache) shown dimmed while the account is unavailable.
    public private(set) var cachedProfile: AccountProfile?
    public private(set) var cachedAvatarImage: CGImage?
    /// A recheck of the Keychain is running.
    public private(set) var rechecking = false

    @ObservationIgnored private var approvals = ApprovalMemory()
    @ObservationIgnored private let secrets: any AccountSecretStore
    @ObservationIgnored private let snapshotFolder: URL?
    @ObservationIgnored private let autoRetry: Bool
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var activationObservers: [NSObjectProtocol] = []

    nonisolated private static let sessionService = "fondation.account.session"
    private static var keychainAccount: String { AccountKeychain.currentAccount }

    /// Ad-hoc or unsigned build: the account lives in process memory only and is gone at quit.
    public var isEphemeralBuild: Bool { secrets.isEphemeral(account: Self.keychainAccount) }

    /// What the Keychain held at launch, read off the main thread by `loadShared`.
    struct LaunchSecrets: Sendable {
        var keys: AccountDeviceKeys.Load
        /// nil when the keys could not be read (the session is not looked at then).
        var session: AccountKeychain.Lookup?
    }

    /// Reads the device keys, then the session. Creates keys only when none exist.
    nonisolated static func readSecrets(_ secrets: any AccountSecretStore, account: String) -> LaunchSecrets {
        let keys = AccountDeviceKeys.load(secrets: secrets, account: account)
        guard case .ready = keys else { return LaunchSecrets(keys: keys, session: nil) }
        // The one login keychain prompt is shared with the keys: when it is spent, a session
        // left in the login keychain comes back as `abandoned`, never as "signed out".
        return LaunchSecrets(keys: keys, session: secrets.load(service: sessionService, account: account, allowOneTimePrompt: true))
    }

    public convenience init(serviceURL: URL = AccountStore.configuredServiceURL) {
        let secrets = AccountKeychain.system
        self.init(serviceURL: serviceURL, launch: Self.readSecrets(secrets, account: Self.keychainAccount), secrets: secrets)
    }

    /// `sessionData`: a saved session the caller already has (tests).
    convenience init(serviceURL: URL = AccountStore.configuredServiceURL, keys: AccountDeviceKeys, sessionData: Data?) {
        self.init(serviceURL: serviceURL,
                  launch: LaunchSecrets(keys: .ready(keys), session: sessionData.map { .found($0) } ?? .notFound),
                  secrets: AccountKeychain.system, autoRetry: false)
    }

    /// `snapshotFolder`: where the profile cache lives (nil: Application Support, tests pass a
    /// temporary folder). `autoRetry`: recheck an unavailable Keychain on activation and on a
    /// backoff (tests drive `retryUnavailable()` themselves).
    init(serviceURL: URL, launch: LaunchSecrets, secrets: any AccountSecretStore,
         snapshotFolder: URL? = nil, autoRetry: Bool = true) {
        self.serviceURL = serviceURL
        self.secrets = secrets
        self.snapshotFolder = snapshotFolder
        self.autoRetry = autoRetry
        if case .ready(let k) = launch.keys { self.keys = k } else { self.keys = AccountDeviceKeys(noise: .init(), signing: .init()) }
        #if os(iOS)
        self.platform = "ios"
        self.deviceName = LocalDeviceName.current
        #else
        self.platform = "macos"
        self.deviceName = Host.current().localizedName ?? "Mac"
        #endif
        apply(launch)
        if autoRetry { observeActivation() }
    }

    // MARK: Session cache

    /// What the account looked like at the last successful refresh (profile, devices, machines),
    /// kept on disk so every screen opens with the real name, photo and machines instead of a
    /// generic "Signed in" while the service answers. Tokens stay in the Keychain, never here.
    private struct Snapshot: Codable {
        var deviceID: String
        var serviceURL: String
        var profile: AccountProfile
        var devices: [AccountDeviceRecord]
        var hosts: [AccountHostRecord]
        var hostLimit: Int?
        var hostsUsed: Int?
    }

    private var snapshotURL: URL {
        let folder = snapshotFolder ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent("FondationAccount", isDirectory: true)
        return folder.appendingPathComponent("session-cache-\(Self.keychainAccount).json")
    }

    private func readSnapshot() -> Snapshot? {
        guard let d = try? Data(contentsOf: snapshotURL),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: d),
              snap.serviceURL == serviceURL.absoluteString else { return nil }
        return snap
    }

    private func restoreSnapshot() {
        guard let snap = readSnapshot(), snap.deviceID == keys.deviceID else { return }
        profile = snap.profile
        devices = snap.devices
        hosts = snap.hosts
        hostLimit = snap.hostLimit
        hostsUsed = snap.hostsUsed
        if let info = snap.profile.avatar, let cached = avatarCache.load(account: snap.profile.id, etag: info.etag),
           let img = AvatarImageIO.load(cached, maxSide: 512) {
            avatarImage = img
            avatarETag = info.etag
        }
    }

    private func saveSnapshot() {
        guard let p = profile else { return }
        let snap = Snapshot(deviceID: keys.deviceID, serviceURL: serviceURL.absoluteString, profile: p,
                            devices: devices, hosts: hosts, hostLimit: hostLimit, hostsUsed: hostsUsed)
        if let d = try? JSONEncoder().encode(snap) {
            let url = snapshotURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func clearSnapshot() { try? FileManager.default.removeItem(at: snapshotURL) }

    public var api: AccountAPI { AccountAPI(base: serviceURL) }
    public var isSignedIn: Bool { session != nil }
    public var isApproved: Bool { (profile?.device.status ?? session?.deviceStatus) == "approved" }
    /// The code of this device's own keys, whatever the service answers.
    public var approvalCode: String { keys.approvalCode }
    public var pendingDevices: [AccountDeviceRecord] { devices.filter { $0.status == "pending" } }
    public var activeDevices: [AccountDeviceRecord] { devices.filter { $0.status == "approved" } }

    public func setServiceURL(_ url: URL) {
        guard url != serviceURL else { return }
        signOutLocally()
        serviceURL = url
        UserDefaults.standard.set(url.absoluteString, forKey: "fondation.account.url")
    }

    // MARK: Session

    private func store(_ s: AccountSession?) {
        // The stored session could not be read: it is never overwritten nor deleted from here.
        guard unavailable == nil else { return }
        session = s
        if let s, let data = try? JSONEncoder().encode(s) {
            _ = secrets.write(data, service: Self.sessionService, account: Self.keychainAccount)
        } else {
            secrets.delete(service: Self.sessionService, account: Self.keychainAccount)
        }
    }

    /// A valid access token, refreshed once if needed (concurrent callers share the refresh).
    /// Only a refresh the service refuses (401) signs this device out. A network error, a
    /// timeout or a request cut by a suspension keeps the session: the caller retries later.
    /// `force` refreshes even when the token looks valid (the service just refused it).
    public func accessToken(force: Bool = false) async -> String? {
        guard let s = session else { return nil }
        if !force && !s.accessExpired { return s.accessToken }
        if let t = refreshTask { return (await t.value)?.accessToken }
        let api = self.api
        let task = Task<AccountSession?, Never> { [weak self] in
            do {
                let fresh = try await api.refresh(s.refreshToken)
                await self?.storeRefreshed(fresh, replacing: s)
                return fresh
            } catch let e as AccountAPIError where e.status == 401 {
                await self?.refreshRefused(s)
                return nil
            } catch {
                AccountRelayTunnel.appendDiagnostic("[account] refresh failed, session kept: \(error.localizedDescription)")
                return nil
            }
        }
        refreshTask = task
        let fresh = await task.value
        refreshTask = nil
        return fresh?.accessToken
    }

    private func storeRefreshed(_ fresh: AccountSession, replacing old: AccountSession) {
        // A sign-out or a new sign-in during the refresh wins over this result.
        guard session?.refreshToken == old.refreshToken else { return }
        store(fresh)
    }

    private func refreshRefused(_ old: AccountSession) {
        guard session?.refreshToken == old.refreshToken else { return }
        AccountRelayTunnel.appendDiagnostic("[account] refresh refused (401): signing out locally")
        signOutLocally()
    }

    private func authed(_ method: String, _ path: String, body: Any? = nil) async throws -> Data {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        guard let token = await accessToken() else { throw AccountAPIError(status: 401, code: "signed_out", message: "Sign in again.") }
        do {
            return try await api.send(method, path, json: payload, token: token)
        } catch let e as AccountAPIError where e.status == 401 {
            // The access token was refused (expired early, clock skew, rotated session):
            // refresh once and retry. Only a refused refresh signs out (see accessToken).
            AccountRelayTunnel.appendDiagnostic("[account] \(method) \(path) 401: refreshing and retrying once")
            guard let fresh = await accessToken(force: true), fresh != token else { throw e }
            return try await api.send(method, path, json: payload, token: fresh)
        }
    }

    private func run(_ work: () async throws -> Void) async {
        // No sign-in nor account call with throwaway keys while the Keychain is unreadable.
        if let why = unavailable { errorMessage = why.explanation; return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do { try await work() } catch is CancellationError {
            // A view went away mid-request (Waiting -> Profile): not an error, the next view reloads.
        } catch let e as URLError where e.code == .cancelled {
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "The account service is unreachable."
        }
    }

    private func finishSignIn(_ s: AccountSession) async {
        store(s)
        emailPendingAddress = nil
        AccountPendingSignIn.clear()
        await reload()
    }

    // MARK: Sign-in methods

    public func startEmail(_ email: String) async {
        await run {
            try await api.emailStart(email)
            emailPendingAddress = email.trimmingCharacters(in: .whitespaces)
            // The magic link (`fondation://auth/email?token=`) is only accepted while this is pending.
            AccountPendingSignIn.begin(.email)
        }
    }

    public func verifyEmail(code: String) async {
        guard let email = emailPendingAddress else { return }
        await run { await finishSignIn(try await api.emailVerify(email: email, code: code, keys: keys, name: deviceName, platform: platform)) }
    }

    public func verifyEmail(token: String) async {
        await run { await finishSignIn(try await api.emailVerify(token: token, keys: keys, name: deviceName, platform: platform)) }
    }

    public func signInWithApple(identityToken: String, rawNonce: String, fullName: String) async {
        await run { await finishSignIn(try await api.apple(identityToken: identityToken, nonce: rawNonce, fullName: fullName, keys: keys, name: deviceName, platform: platform)) }
    }

    public func exchangeLoginCode(_ code: String) async {
        await run { await finishSignIn(try await api.exchange(code: code, keys: keys, name: deviceName, platform: platform)) }
    }

    public func signInWithPasskey(_ assert: @MainActor (_ options: [String: Any]) async throws -> [String: Any]) async {
        await run {
            let begin = try await api.passkeyLoginBegin()
            let credential = try await assert(begin.options)
            await finishSignIn(try await api.passkeyLoginFinish(sessionID: begin.session, credential: credential, keys: keys, name: deviceName, platform: platform))
        }
    }

    /// GitHub sign-in start page, recorded as a pending sign-in first: the
    /// `fondation://auth/github?code=` that comes back is only exchanged while it is pending,
    /// and only when it carries back this attempt's nonce (`app_state`, echoed as `state`).
    public func beginGitHubSignIn() -> URL {
        let pending = AccountPendingSignIn(kind: .github)
        AccountPendingSignIn.save(pending)
        guard var c = URLComponents(url: api.githubStartURL, resolvingAgainstBaseURL: false) else { return api.githubStartURL }
        c.queryItems = [URLQueryItem(name: "app_state", value: pending.nonce)]
        return c.url ?? api.githubStartURL
    }

    /// Handles `fondation://auth/email?token=` and `fondation://auth/github?code=`.
    /// Such a URL can come from anywhere (a link in Mail, Safari, a Markdown link in a thread):
    /// it only signs in when this app started that sign-in (`AccountPendingSignIn`, not expired)
    /// and no session is active, so a link cannot swap the session for another account.
    @discardableResult
    public func handle(url: URL) async -> Bool {
        switch Self.authLinkAction(url: url, pending: AccountPendingSignIn.current(), signedIn: isSignedIn) {
        case .notAuth: return false
        case .ignore: return true
        case .verifyEmail(let t):
            AccountPendingSignIn.clear()
            await verifyEmail(token: t)
        case .exchangeGitHub(let c):
            AccountPendingSignIn.clear()
            await exchangeLoginCode(c)
        case .linked:
            AccountPendingSignIn.clear()
            await reload()
        case .gitHubError(let e):
            AccountPendingSignIn.clear()
            errorMessage = e == "already_linked" ? "This GitHub account belongs to another Fondation account." : "GitHub sign-in did not finish."
        }
        return true
    }

    public enum AuthLinkAction: Equatable, Sendable {
        /// Not a `fondation://auth/...` URL.
        case notAuth
        /// An auth URL this app did not ask for (or a session is active): nothing happens.
        case ignore
        case verifyEmail(String)
        case exchangeGitHub(String)
        case linked
        case gitHubError(String)
    }

    /// Pure decision for `handle(url:)`, tested on its own.
    public nonisolated static func authLinkAction(url: URL, pending: AccountPendingSignIn?, signedIn: Bool,
                                                  now: Date = Date()) -> AuthLinkAction {
        guard url.scheme?.lowercased() == "fondation", url.host?.lowercased() == "auth" else { return .notAuth }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let q = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let live = pending.flatMap { $0.isExpired(now: now) ? nil : $0 }
        switch url.path {
        case "/email":
            guard let t = q["token"], !t.isEmpty, !signedIn, live?.kind == .email else { return .ignore }
            return .verifyEmail(t)
        case "/github":
            if let c = q["code"] {
                // The nonce must come back: a link carrying someone else's code (their own
                // GitHub sign-in) would otherwise sign this app into their account.
                guard !c.isEmpty, !signedIn, let live, live.kind == .github, q["state"] == live.nonce else { return .ignore }
                return .exchangeGitHub(c)
            }
            if q["linked"] != nil {
                guard signedIn, live?.kind == .githubLink else { return .ignore }
                return .linked
            }
            if let e = q["error"] {
                guard live?.kind == .github || live?.kind == .githubLink else { return .ignore }
                return .gitHubError(e)
            }
            return .ignore
        default:
            return .ignore
        }
    }

    public func signOut() async {
        if let token = session?.accessToken { _ = try? await api.send("POST", "v1/auth/logout", body: [String: Any](), token: token) }
        signOutLocally()
    }

    // MARK: Push to mobile (account service push.go)

    /// This install's device id in the account, while signed in and approved: the machine
    /// names it when it asks the service to notify this phone.
    public var pushDeviceID: String? { isApproved ? session?.deviceID : nil }

    /// Sends this install's APNs token. Returns the service's `push_configured`, nil on failure.
    public func registerPushToken(_ hex: String, sandbox: Bool) async -> Bool? {
        guard unavailable == nil, isSignedIn,
              let data = await FondationLog.attempt(.notifications, "push_token.register", {
                  try await authed("POST", "v1/devices/push-token", body: ["token": hex, "sandbox": sandbox])
              }),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return o["push_configured"] as? Bool
    }

    /// Removes this install's APNs token from the service (notifications turned off).
    public func unregisterPushToken() async -> Bool {
        guard unavailable == nil, isSignedIn else { return false }
        return await FondationLog.attempt(.notifications, "push_token.unregister") { try await authed("DELETE", "v1/devices/push-token") } != nil
    }

    /// Push token of the Live Activity of a thread; nil removes it (the activity ended).
    public func registerActivityToken(threadID: String, hex: String?, sandbox: Bool) async -> Bool {
        guard unavailable == nil, isSignedIn else { return false }
        let body: [String: Any] = ["thread_id": threadID, "token": hex ?? "", "sandbox": sandbox]
        return await FondationLog.attempt(.notifications, "activity_token.register") { try await authed("POST", "v1/devices/activity-token", body: body) } != nil
    }

    public func signOutLocally() {
        // Nothing to sign out of while the Keychain is unreadable; the saved session, cache and
        // machines stay for when it can be read again.
        guard unavailable == nil else { return }
        Self.saveVerifiedHosts([])
        clearSnapshot()
        for t in tunnels.values { t.stop() }
        tunnels = [:]
        tunnelPhases = [:]
        tunnelLinks = [:]
        store(nil)
        profile = nil
        devices = []
        hosts = []
        hostRequests = []
        awaitingHosts = []
        approvals = ApprovalMemory()
        avatarImage = nil
        avatarETag = nil
        avatarError = nil
        avatarCache.removeAll()
    }

    // MARK: Keychain unavailable

    /// The keys could not be read at launch (as opposed to the session): `startOver` then needs
    /// a new identity.
    @ObservationIgnored private var keysUnreadable = false

    /// Takes in what the Keychain returned. Only "not found" means signed out; any failure
    /// marks the account unavailable and keeps every stored item untouched.
    private func apply(_ launch: LaunchSecrets) {
        guard case .ready(let k) = launch.keys else {
            if case .unavailable(let why) = launch.keys { markUnavailable(why, keysUnreadable: true) }
            return
        }
        switch launch.session ?? .notFound {
        case .failed(let status):
            keys = k // the real identity, kept for `startOver`; unused while unavailable
            markUnavailable(AccountUnavailableReason(status: status), keysUnreadable: false)
        case .abandoned:
            keys = k
            markUnavailable(.loginKeychainPromptDenied, keysUnreadable: false)
        case .notFound:
            recovered(keys: k)
        case .found(let data):
            recovered(keys: k)
            // A session saved for another identity (the keys were replaced on purpose) is stale.
            if let s = try? JSONDecoder().decode(AccountSession.self, from: data), s.deviceID == k.deviceID {
                session = s
                restoreSnapshot()
            }
        }
    }

    private func markUnavailable(_ why: AccountUnavailableReason, keysUnreadable: Bool) {
        AccountKeychain.log.error("account_unavailable reason=\(why.shortLabel, privacy: .public) status=\(why.status.map(String.init) ?? "none", privacy: .public)")
        unavailable = why
        self.keysUnreadable = keysUnreadable
        if cachedProfile == nil, let snap = readSnapshot() {
            cachedProfile = snap.profile
            if let info = snap.profile.avatar, let data = avatarCache.load(account: snap.profile.id, etag: info.etag) {
                cachedAvatarImage = AvatarImageIO.load(data, maxSide: 512)
            }
        }
        if autoRetry { scheduleRetry() }
    }

    private func recovered(keys k: AccountDeviceKeys) {
        let wasUnavailable = unavailable != nil
        keys = k
        unavailable = nil
        keysUnreadable = false
        cachedProfile = nil
        cachedAvatarImage = nil
        retryTask?.cancel()
        retryTask = nil
        if wasUnavailable { AccountKeychain.log.notice("account_available_again") }
    }

    /// Reads the Keychain again (off the main thread). Returns true when the account is
    /// readable again (signed in or signed out). Never writes over or deletes a stored item.
    @discardableResult
    public func retryUnavailable() async -> Bool {
        guard unavailable != nil else { return true }
        guard !rechecking else { return false }
        rechecking = true
        defer { rechecking = false }
        let secrets = self.secrets, account = Self.keychainAccount
        let launch = await Task.detached(priority: .userInitiated) { Self.readSecrets(secrets, account: account) }.value
        guard unavailable != nil else { return true }
        apply(launch)
        guard unavailable == nil else { return false }
        if session != nil { Task { await reload() } }
        return true
    }

    /// The user gives up on the unreadable stored items: a new identity when the keys were
    /// unreadable, then a normal signed-out state. Offered only when the cause cannot go away
    /// by itself (`allowsStartOver`); the old items are overwritten only by a later sign-in.
    @discardableResult
    public func startOver() -> Bool {
        guard let why = unavailable, why.allowsStartOver else { return false }
        if keysUnreadable {
            guard let fresh = AccountDeviceKeys.replace(secrets: secrets, account: Self.keychainAccount) else {
                errorMessage = AccountUnavailableReason.cannotSaveIdentity.explanation
                return false
            }
            recovered(keys: fresh)
        } else {
            recovered(keys: keys)
        }
        errorMessage = nil
        return true
    }

    /// Backoff while unavailable: 2 s, 5 s, 15 s, 30 s, then every minute.
    private func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self] in
            for delay in [2, 5, 15, 30] + Array(repeating: 60, count: 10_000) {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.unavailable != nil else { return }
                if await self.retryUnavailable() { return }
            }
        }
    }

    /// The app comes to the front (or iOS unlocks its protected data): recheck at once.
    private func observeActivation() {
        #if canImport(UIKit)
        let names = [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification]
        #elseif canImport(AppKit)
        let names = [NSApplication.didBecomeActiveNotification]
        #else
        let names: [Notification.Name] = []
        #endif
        for name in names {
            activationObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.unavailable != nil else { return }
                    await self.retryUnavailable()
                }
            })
        }
    }

    // MARK: Profile, devices, machines

    /// Asks the service which sign-in buttons to show. Failure keeps the cautious default.
    public func loadProviders() async {
        if let p = try? await api.providers() { providers = p }
    }

    public func reload() async {
        await loadProviders()
        guard session != nil else { return }
        #if DEBUG
        // Test, Debug seulement : -FONDATION_TEST_ACCOUNT_PROFILE_DELAY_MS <ms> retarde la lecture du
        // profil pour capturer l'état « Checking » de la rangée Fondation Account.
        if profile == nil, let ms = Int(UserDefaults.standard.string(forKey: "FONDATION_TEST_ACCOUNT_PROFILE_DELAY_MS") ?? ""), ms > 0 {
            try? await Task.sleep(for: .milliseconds(ms))
        }
        #endif
        // "Compare the new code" stays on screen until the person answers or nothing waits.
        let asked = [ApprovalCode.deviceChanged, ApprovalCode.machineChanged].first { $0 == errorMessage }
        await run {
            let p = try api.decode(AccountProfile.self, try await authed("GET", "v1/account"))
            try pinRoot(p)
            profile = p
            await syncAvatar(p)
            let devs = try JSONSerialization.jsonObject(with: try await authed("GET", "v1/devices")) as? [String: Any]
            devices = try api.decode([AccountDeviceRecord].self, JSONSerialization.data(withJSONObject: devs?["devices"] ?? []))
            noteWaiting()
            await syncOwnDeviceName(p.device.id)
            // Cache the identity as soon as it is known: a device waiting for approval, or a
            // machines list that fails to load, must not leave the next launch without a name.
            saveSnapshot()
            guard p.device.status == "approved" else { hosts = []; hostRequests = []; return }
            do {
                let raw = try await authed("GET", "v1/hosts")
                hosts = try decodeList("hosts", raw)
                let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
                hostLimit = obj?["host_limit"] as? Int
                hostsUsed = obj?["hosts_used"] as? Int
                hostsLoadError = nil
            } catch {
                hostsLoadError = Self.connectMessage(error, fallback: "Could not load Fondation Connect environments.")
                throw error
            }
            pruneVerifiedHosts()
            saveSnapshot()
            hostRequests = try decodeList("requests", try await authed("GET", "v1/host-requests"))
            noteWaiting()
            // Une machine ajoutée attend tant qu'elle n'est pas en ligne sur le relais.
            awaitingHosts.removeAll { a in hosts.contains { $0.id == a.id && $0.online } || hostRequests.contains { $0.id == a.id } }
        }
        if errorMessage == nil, let asked, !pendingDevices.isEmpty || !hostRequests.isEmpty { errorMessage = asked }
    }

    private func decodeList(_ key: String, _ data: Data) throws -> [AccountHostRecord] {
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try api.decode([AccountHostRecord].self, JSONSerialization.data(withJSONObject: obj?[key] ?? []))
    }

    /// Trust on first use of the account root, then refuse a different one: a compromised
    /// service cannot swap the root to slip in its own devices or machines.
    private func pinRoot(_ p: AccountProfile) throws {
        guard !p.rootFingerprint.isEmpty else { return }
        let key = "fondation.account.root.\(p.id)"
        if let pinned = UserDefaults.standard.string(forKey: key) {
            if pinned != p.rootFingerprint {
                throw AccountAPIError(status: 0, code: "root_changed", message: "This account's root device changed. Sign out and check your devices.")
            }
        } else {
            UserDefaults.standard.set(p.rootFingerprint, forKey: key)
        }
    }

    // MARK: Profile image

    /// Initials shown when the account has no image.
    public var avatarInitials: String {
        AccountAvatarInitials.from(name: profile?.displayName ?? "", email: profile?.email ?? "")
    }

    /// Brings the image in line with the profile: cache hit by etag, else one download.
    /// A failed download keeps the image shown and retries on the next reload.
    func syncAvatar(_ p: AccountProfile) async {
        guard let info = p.avatar else {
            avatarImage = nil
            avatarETag = nil
            avatarCache.purge(account: p.id, keeping: nil)
            return
        }
        guard info.etag != avatarETag || avatarImage == nil else { return }
        if let cached = avatarCache.load(account: p.id, etag: info.etag), let img = AvatarImageIO.load(cached, maxSide: 512) {
            avatarImage = img
            avatarETag = info.etag
            return
        }
        guard let token = await accessToken() else { return }
        do {
            let (data, _) = try await api.sendRaw("GET", "v1/account/avatar",
                                                  query: [URLQueryItem(name: "size", value: "512"), URLQueryItem(name: "v", value: info.etag)],
                                                  token: token)
            guard let img = AvatarImageIO.load(data, maxSide: 512) else { return }
            // The profile may have moved on during the download.
            guard profile?.avatar?.etag == info.etag else { return }
            avatarCache.save(data, account: p.id, etag: info.etag)
            avatarImage = img
            avatarETag = info.etag
        } catch {
            AccountRelayTunnel.appendDiagnostic("[account] avatar download failed: \(error.localizedDescription)")
        }
    }

    /// Uploads a new profile image (a square JPEG from the crop view) and shows it at once.
    @discardableResult
    public func setAvatar(jpeg: Data) async -> Bool {
        avatarBusy = true
        avatarError = nil
        defer { avatarBusy = false }
        do {
            let data = try await authedRaw("PUT", "v1/account/avatar", body: jpeg, contentType: "image/jpeg")
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let info = try api.decode(AccountAvatarInfo.self, JSONSerialization.data(withJSONObject: obj?["avatar"] ?? [:]))
            profile?.avatar = info
            avatarETag = nil
            if let p = profile { await syncAvatar(p) }
            return true
        } catch {
            avatarError = (error as? LocalizedError)?.errorDescription ?? "The photo could not be saved."
            return false
        }
    }

    /// Removes the profile image; the initials come back on every device.
    public func removeAvatar() async {
        avatarBusy = true
        avatarError = nil
        defer { avatarBusy = false }
        do {
            _ = try await authedRaw("DELETE", "v1/account/avatar", body: nil, contentType: nil)
            profile?.avatar = nil
            if let p = profile { await syncAvatar(p) }
        } catch {
            avatarError = (error as? LocalizedError)?.errorDescription ?? "The photo could not be removed."
        }
    }

    private func authedRaw(_ method: String, _ path: String, body: Data?, contentType: String?) async throws -> Data {
        guard let token = await accessToken() else { throw AccountAPIError(status: 401, code: "signed_out", message: "Sign in again.") }
        do {
            return try await api.sendRaw(method, path, body: body, contentType: contentType, token: token).0
        } catch let e as AccountAPIError where e.status == 401 {
            guard let fresh = await accessToken(force: true), fresh != token else { throw e }
            return try await api.sendRaw(method, path, body: body, contentType: contentType, token: fresh).0
        }
    }

    #if DEBUG
    /// Tests only: sets the profile without the service.
    func setProfileForTesting(_ p: AccountProfile?) { profile = p }
    #endif

    public func rename(_ name: String) async {
        await run { _ = try await authed("PATCH", "v1/account", body: ["display_name": name]) }
        await reload()
    }

    /// Reads only the device list (cheap poll for approval notices). Errors are ignored: the
    /// next full `reload` reports them.
    /// Le serveur garde le nom donné à la première connexion (un iPad enregistré sous « iPhone »).
    /// Quand le nom local diffère, l'app le renvoie (`POST v1/devices/name`) : la liste du compte et
    /// le Mac (bureau à distance) montrent alors le bon nom. Un échec garde l'ancien nom, sans erreur.
    private func syncOwnDeviceName(_ id: String) async {
        let local = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !local.isEmpty, let i = devices.firstIndex(where: { $0.id == id }),
              devices[i].name != local,
              (try? await authed("POST", "v1/devices/name", body: ["name": local])) != nil else { return }
        devices[i].name = local
    }

    public func refreshDevices() async {
        guard session != nil,
              let raw = try? await authed("GET", "v1/devices"),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: obj["devices"] ?? []),
              let list = try? api.decode([AccountDeviceRecord].self, data) else { return }
        devices = list
        noteWaiting()
    }

    private func noteWaiting() {
        for d in pendingDevices { approvals.note(d.candidate) }
        for h in hostRequests { approvals.note(h.candidate) }
    }

    /// The keys to sign, or nil with `errorMessage` set: the request has no code, or its keys
    /// changed since the person read the code.
    private func keysToSign(read: Result<ApprovalCandidate, ApprovalCandidate.Problem>,
                            latest: Result<ApprovalCandidate, ApprovalCandidate.Problem>?, changed: String) -> ApprovalCandidate? {
        switch approvals.decide(read: read, latest: latest) {
        case .sign(let c): return c
        case .changed: errorMessage = changed
        case .refused(let p): errorMessage = p.text
        }
        return nil
    }

    /// `d`: the record whose code was on screen.
    public func approve(_ d: AccountDeviceRecord) async {
        guard let c = keysToSign(read: d.candidate, latest: devices.first { $0.id == d.id }?.candidate,
                                 changed: ApprovalCode.deviceChanged) else { return }
        let sig = keys.sign(AccountCerts.deviceCert(id: c.id, noise: c.noise, sign: c.sign, issuer: keys.deviceID))
        await run { _ = try await authed("POST", "v1/devices/\(d.id)/approve", body: ["cert_sig": AccountB64.encode(sig)]) }
        let failure = errorMessage
        await reload()
        guard let failure else { return }
        // Refused because the keys changed on the way: ask again. Any other refusal says why.
        let latest = pendingDevices.first { $0.id == d.id }?.candidate
        if keysToSign(read: d.candidate, latest: latest, changed: ApprovalCode.deviceChanged) != nil { errorMessage = failure }
    }

    public func deny(_ d: AccountDeviceRecord) async {
        await run { _ = try await authed("POST", "v1/devices/\(d.id)/deny", body: [String: Any]()) }
        await reload()
    }

    public func revoke(_ d: AccountDeviceRecord) async {
        let at = Int64(Date().timeIntervalSince1970)
        let sig = keys.sign(AccountCerts.revocation(target: d.id, issuer: keys.deviceID, at: at))
        await run { _ = try await authed("POST", "v1/devices/\(d.id)/revoke", body: ["revocation_sig": AccountB64.encode(sig), "at": at]) }
        await reload()
    }

    public func approveHostRequest(_ h: AccountHostRecord) async {
        guard let c = keysToSign(read: h.candidate, latest: hostRequests.first { $0.id == h.id }?.candidate,
                                 changed: ApprovalCode.machineChanged) else { return }
        let sig = keys.sign(AccountCerts.hostCert(id: c.id, noise: c.noise, sign: c.sign, issuer: keys.deviceID))
        if await attempt(failureTitle: "Could not add machine", fallback: "Try again in a moment.", {
            _ = try await authed("POST", "v1/host-requests/\(h.id)/approve", body: ["cert_sig": AccountB64.encode(sig)])
        }) {
            awaitingHosts.removeAll { $0.id == h.id }
            awaitingHosts.append(h)
        }
        await reload()
    }

    public func rejectHostRequest(_ h: AccountHostRecord) async {
        _ = await attempt(failureTitle: "Could not reject machine", fallback: "Try again in a moment.", {
            _ = try await authed("POST", "v1/host-requests/\(h.id)/reject", body: [String: Any]())
        })
        await reload()
    }

    public func deregister(_ h: AccountHostRecord) async {
        tunnels.removeValue(forKey: h.id)?.stop()
        tunnelPhases[h.id] = nil
        tunnelLinks[h.id] = nil
        if await attempt(failureTitle: "Could not deregister server", fallback: "Could not deregister the server.", {
            _ = try await authed("DELETE", "v1/hosts/\(h.id)")
        }) {
            connectNotice = "\(h.name): Fondation Connect access was revoked, any tunnel to it was closed, and a host space is now available."
        }
        await reload()
    }

    /// Action dont l'échec s'affiche en alerte titrée, avec le Trace ID du service quand il existe.
    private func attempt(failureTitle: String, fallback: String, _ work: () async throws -> Void) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            try await work()
            return true
        } catch is CancellationError {
            return false
        } catch {
            failureAlert = AccountFailureAlert(title: failureTitle, error: error, fallback: fallback)
            return false
        }
    }

    // MARK: [connect] Link code (fondationd connect link)

    /// Messages for Connect errors: a 403 names the permission, the rest keep the service text.
    public static func connectMessage(_ error: Error, fallback: String) -> String {
        if let e = error as? AccountAPIError {
            if e.status == 403 && e.code == "not_authorized" {
                return "Your session does not have permission to manage Fondation Connect access."
            }
            return e.errorDescription ?? fallback
        }
        return fallback
    }

    /// Spaces left for machines, nil when the service does not say.
    public var hostSpacesLeft: Int? {
        guard let limit = hostLimit else { return nil }
        return max(0, limit - (hostsUsed ?? hosts.count))
    }

    /// The machine waiting with a code shown by `fondationd connect link`. Its keys must hash to
    /// the code, as for a host request, so the service cannot swap in another machine.
    public func lookupLinkCode(_ raw: String) async -> AccountHostRecord? {
        let code: String
        switch ApprovalCode.typed(raw) {
        case .code(let c): code = c
        case .short: errorMessage = ApprovalCode.olderMachine; return nil
        case .incomplete: errorMessage = ApprovalCode.enterCode; return nil
        }
        var found: AccountHostRecord?
        await run {
            let h = try api.decode(AccountHostRecord.self, try await authed("GET", "v1/host-links/\(code)"))
            guard h.approvalCode == code else {
                throw AccountAPIError(status: 0, code: "key_mismatch", message: ApprovalCode.wrongMachine)
            }
            found = h
        }
        return found
    }

    /// Signs the machine's certificate and adds it to the account in one of its host spaces.
    /// `typed`: what the person typed. The machine's keys must still give that code.
    public func approveLinkCode(_ h: AccountHostRecord, typed: String) async -> Bool {
        guard let me = session?.deviceID else { return false }
        guard case .code(let code) = ApprovalCode.typed(typed), case .success(let c) = h.candidate, c.code == code else {
            errorMessage = ApprovalCode.wrongMachine
            return false
        }
        let sig = keys.sign(AccountCerts.hostCert(id: c.id, noise: c.noise, sign: c.sign, issuer: me))
        await run { _ = try await authed("POST", "v1/host-links/\(code)/approve", body: ["cert_sig": AccountB64.encode(sig)]) }
        let failure = errorMessage
        if failure == nil { connectNotice = "\(h.name) is linked. It connects to Fondation Connect within a few seconds." }
        await reload()
        if let failure { errorMessage = failure }
        return failure == nil
    }

    /// Adds a passkey to the signed-in account (`register` shows the system sheet).
    public func addPasskey(_ register: @MainActor (_ options: [String: Any]) async throws -> [String: Any]) async {
        await run {
            let begin = try JSONSerialization.jsonObject(with: try await authed("POST", "v1/account/passkeys/begin", body: [String: Any]())) as? [String: Any] ?? [:]
            let credential = try await register(begin["options"] as? [String: Any] ?? [:])
            _ = try await authed("POST", "v1/account/passkeys/finish", body: [
                "session_id": begin["session_id"] as? String ?? "", "credential": credential, "name": deviceName,
            ])
        }
        await reload()
    }

    public func linkGitHubURL() async -> URL? {
        guard let d = try? await authed("POST", "v1/account/link/github", body: [String: Any]()),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: String],
              let s = obj["authorize_url"], let u = URL(string: s) else { return nil }
        AccountPendingSignIn.begin(.githubLink)
        return u
    }

    /// Sign in with Apple on this device: `authorize` shows Apple's sheet. Lands in the account
    /// that Apple ID already belongs to (this device then waits for approval) or creates one.
    public func signInWithApple(_ authorize: @MainActor () async throws -> AccountAuthorization.AppleResult) async {
        guard let r = await appleAuthorization(authorize) else { return }
        await signInWithApple(identityToken: r.identityToken, rawNonce: r.rawNonce, fullName: r.fullName)
    }

    /// Links the Apple ID to the signed-in account (Account > Link Apple). The service checks
    /// the identity token against Apple's keys (issuer, audience, expiry, nonce) and keeps the
    /// address of the first authorization: Apple may leave it out of later ones.
    public func linkApple(_ authorize: @MainActor () async throws -> AccountAuthorization.AppleResult) async {
        guard let r = await appleAuthorization(authorize) else { return }
        await run {
            do {
                _ = try await authed("POST", "v1/account/link/apple", body: ["identity_token": r.identityToken, "nonce": r.rawNonce])
            } catch let e as AccountAPIError where e.code == "identity_taken" {
                throw AccountAPIError(status: e.status, code: e.code, message: "This Apple ID already signs in to another Fondation account. Remove it there first, then link it here.")
            }
        }
        let failure = errorMessage
        await reload()
        if let failure { errorMessage = failure }
    }

    /// Runs Apple's sheet. A cancel is silent; any other failure becomes the error line.
    private func appleAuthorization(_ authorize: @MainActor () async throws -> AccountAuthorization.AppleResult) async -> AccountAuthorization.AppleResult? {
        errorMessage = nil
        do { return try await authorize() } catch {
            errorMessage = AccountAuthorization.appleErrorMessage(error)
            return nil
        }
    }

    public func unlink(_ identity: AccountIdentity) async {
        await run { _ = try await authed("DELETE", "v1/account/identities/\(identity.id)") }
        await reload()
    }

    // MARK: Chain of trust

    /// True when the machine's certificate chains back to the pinned account root.
    public func verify(host h: AccountHostRecord) -> Bool {
        guard let p = profile, !p.rootDeviceID.isEmpty, let issuer = h.issuer,
              let noise = AccountB64.decode(h.noisePub), let sign = AccountB64.decode(h.signPub),
              let sig = h.certSig.flatMap(AccountB64.decode), AccountCerts.hostID(signPub: sign) == h.id else { return false }
        var chain: [String: AccountCerts.ChainDevice] = [:]
        for d in devices where d.status == "approved" {
            guard let n = AccountB64.decode(d.noisePub), let s = AccountB64.decode(d.signPub),
                  let i = d.issuer, let c = d.certSig.flatMap(AccountB64.decode) else { continue }
            chain[d.id] = .init(id: d.id, noise: n, sign: s, issuer: i, certSig: c)
        }
        guard let root = chain[p.rootDeviceID], AccountCerts.rootFingerprint(root.sign) == p.rootFingerprint,
              let issuerDev = chain[issuer],
              AccountCerts.verify(signPub: issuerDev.sign, message: AccountCerts.hostCert(id: h.id, noise: noise, sign: sign, issuer: issuer), signature: sig)
        else { return false }
        return AccountCerts.verifyChain(chain, id: issuer, root: p.rootDeviceID)
    }

    // MARK: This machine (Mac next to its daemon)

    /// Adds the local daemon to the account in one step, then hands it the account root over
    /// the local connection so it can pin it.
    public func enrollLocalDaemon(daemon: URL) async {
        await run {
            guard let me = session?.deviceID, let root = devices.first(where: { $0.id == profile?.rootDeviceID }) else {
                throw AccountAPIError(status: 0, code: "not_ready", message: "Sign in on an approved device first.")
            }
            var comps = URLComponents(url: daemon.appendingPathComponent("api/cloud/identity"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [URLQueryItem(name: "purpose", value: "enroll"), URLQueryItem(name: "bound", value: me)]
            let (idData, _) = try await DaemonClient.shared.data(from: comps.url!)
            guard let ident = try JSONSerialization.jsonObject(with: idData) as? [String: Any],
                  let hid = ident["host_id"] as? String,
                  let noise = (ident["noise_pub"] as? String).flatMap(AccountB64.decode),
                  let sign = (ident["sign_pub"] as? String).flatMap(AccountB64.decode),
                  AccountCerts.hostID(signPub: sign) == hid else {
                throw AccountAPIError(status: 0, code: "daemon", message: "This Mac's server did not answer.")
            }
            var body = ident
            body.removeValue(forKey: "host_id")
            body.removeValue(forKey: "code")
            body.removeValue(forKey: "code_v2")
            body["cert_sig"] = AccountB64.encode(keys.sign(AccountCerts.hostCert(id: hid, noise: noise, sign: sign, issuer: me)))
            let enrolled = try JSONSerialization.jsonObject(with: try await authed("POST", "v1/hosts/enroll", body: body)) as? [String: Any]
            guard let token = enrolled?["host_token"] as? String else { throw AccountAPIError(status: 0, code: "enroll", message: "The machine could not be added.") }
            var link = URLRequest(url: daemon.appendingPathComponent("api/cloud/link"))
            link.httpMethod = "POST"
            link.setValue("application/json", forHTTPHeaderField: "Content-Type")
            LocalDaemonAuth.shared.authorize(&link) // the daemon links only with its API token
            link.httpBody = try JSONSerialization.data(withJSONObject: [
                "account_url": serviceURL.absoluteString, "host_token": token,
                "root_device_id": root.id, "root_sign_pub": root.signPub,
            ])
            let (_, resp) = try await DaemonClient.shared.data(for: link)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw AccountAPIError(status: 0, code: "link", message: "This Mac's server could not reach the relay.")
            }
        }
        await reload()
    }

    public static func daemonCloudStatus(daemon: URL) async -> [String: Any]? {
        guard let (d, r) = try? await DaemonClient.shared.data(from: daemon.appendingPathComponent("api/cloud/status")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    /// "Allow LAN connections": approved devices reach this daemon directly on the network.
    public static func setDaemonDirect(daemon: URL, enabled: Bool) async {
        var req = URLRequest(url: daemon.appendingPathComponent("api/cloud/direct"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["enabled": enabled])
        _ = try? await DaemonClient.shared.data(for: req)
    }

    public static func setDaemonRelay(daemon: URL, enabled: Bool) async {
        var req = URLRequest(url: daemon.appendingPathComponent("api/cloud/enabled"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["enabled": enabled])
        _ = try? await DaemonClient.shared.data(for: req)
    }

    // MARK: Relay tunnels (remote machines)

    /// Opens (or reuses) the end-to-end tunnel to a machine and returns the loopback URL the
    /// app can use as that machine's address. Refuses machines whose chain does not verify.
    public func openTunnel(to h: AccountHostRecord) throws -> URL {
        if let t = tunnels[h.id] {
            if t.phase != .online && t.phase != .connecting { t.reconnect() }
            return t.localBaseURL
        }
        guard verify(host: h), let noise = AccountB64.decode(h.noisePub) else {
            throw AccountAPIError(status: 0, code: "untrusted", message: "This machine's certificate does not chain to your account. Deregister it.")
        }
        rememberVerified(h)
        return try startTunnel(to: h, noise: noise)
    }

    /// Cold launch: reopens the tunnel to a machine verified in an earlier session, before the
    /// account round trips (profile, devices, hosts) finish. Without it the app polled the saved
    /// loopback address with no listener behind it and showed "Failed to connect to 127.0.0.1".
    /// `reload()` then re-checks the machine and closes the tunnel if it left the account.
    @discardableResult
    public func openCachedTunnel(port: Int) -> URL? {
        guard session != nil,
              let h = Self.verifiedHosts().first(where: { Int(AccountRelayTunnel.preferredPort(for: $0.id)) == port })
        else { return nil }
        if let t = tunnels[h.id] { return t.localBaseURL }
        guard let noise = AccountB64.decode(h.noisePub) else { return nil }
        return try? startTunnel(to: h, noise: noise)
    }

    /// The account machine behind a loopback tunnel port, from the live list or the cache.
    public func relayHost(port: Int) -> AccountHostRecord? {
        let match: (AccountHostRecord) -> Bool = { Int(AccountRelayTunnel.preferredPort(for: $0.id)) == port }
        return hosts.first(where: match) ?? Self.verifiedHosts().first(where: match)
    }

    /// Tunnel state for a loopback port: nil when the port is not an account machine. A known
    /// machine with no tunnel yet (cold launch, account still loading) counts as connecting.
    public func relayPhase(port: Int) -> AccountRelayTunnel.Phase? {
        guard session != nil, let h = relayHost(port: port) else { return nil }
        if let t = tunnels[h.id] { return tunnelPhases[h.id] ?? t.phase }
        return .connecting
    }

    private static let verifiedHostsKey = "fondation.account.verifiedHosts.v1"

    private static func verifiedHosts() -> [AccountHostRecord] {
        guard let d = UserDefaults.standard.data(forKey: verifiedHostsKey) else { return [] }
        return (try? JSONDecoder().decode([AccountHostRecord].self, from: d)) ?? []
    }

    private static func saveVerifiedHosts(_ list: [AccountHostRecord]) {
        if list.isEmpty { UserDefaults.standard.removeObject(forKey: verifiedHostsKey); return }
        if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: verifiedHostsKey) }
    }

    private func rememberVerified(_ h: AccountHostRecord) {
        var list = Self.verifiedHosts().filter { $0.id != h.id }
        list.append(h)
        Self.saveVerifiedHosts(list)
    }

    /// After a host list refresh: forget machines that left the account or no longer verify,
    /// and close a tunnel opened from the cache for one of them.
    private func pruneVerifiedHosts() {
        let cached = Self.verifiedHosts()
        let kept = cached.filter { c in hosts.first(where: { $0.id == c.id }).map { verify(host: $0) && $0.noisePub == c.noisePub } ?? false }
        for gone in cached where !kept.contains(where: { $0.id == gone.id }) { closeTunnel(hostID: gone.id) }
        if kept.count != cached.count { Self.saveVerifiedHosts(kept) }
    }

    private func startTunnel(to h: AccountHostRecord, noise: Data) throws -> URL {
        let t = AccountRelayTunnel(
            target: .init(relayBase: serviceURL, hostID: h.id, hostNoisePub: noise, hostName: h.name),
            keys: keys,
            accessToken: { await AccountStore.shared.accessTokenOrNil() }
        )
        let id = h.id
        t.onState { phase, link in
            Task { @MainActor in
                AccountStore.shared.tunnelPhases[id] = phase
                AccountStore.shared.tunnelLinks[id] = link
            }
        }
        try t.start()
        tunnels[h.id] = t
        return t.localBaseURL
    }

    nonisolated func accessTokenOrNil() async -> String? { await accessToken() }

    /// True when a tunnel to this machine is open (in any phase) in this process.
    public func hasTunnel(hostID: String) -> Bool { tunnels[hostID] != nil }

    /// Loopback address of the tunnel to this machine, when one is open in this process.
    public func tunnelBaseURL(hostID: String) -> URL? { tunnels[hostID]?.localBaseURL }

    /// Which path carries the tunnel to this machine (relay or LAN direct).
    public func tunnelLink(hostID: String) -> AccountRelayTunnel.LinkKind { tunnelLinks[hostID] ?? tunnels[hostID]?.linkKind ?? .none }

    /// The app is back in the foreground: every tunnel re-checks its listener and relay socket.
    public func resumeTunnels() {
        for t in tunnels.values { t.resume() }
    }

    /// The app is going to the background: tunnels note when, so `resumeTunnels` knows how long
    /// iOS kept them suspended (a long suspension can cost the loopback listener).
    public func suspendTunnels() {
        for t in tunnels.values { t.suspend() }
    }

    /// The app could not reach the tunnel behind loopback `port` (`AccountRelayTunnel.repair`).
    /// `reconnect`: Retry pressed, open a new link too. False when no tunnel serves that port.
    @discardableResult
    public func repairTunnel(port: Int, reconnect: Bool) -> Bool {
        guard let t = tunnels.values.first(where: { Int($0.port) == port }) else { return false }
        t.repair(reconnect: reconnect)
        return true
    }

    public func closeTunnel(hostID: String) {
        tunnels.removeValue(forKey: hostID)?.stop()
        tunnelPhases[hostID] = nil
        tunnelLinks[hostID] = nil
    }
}

/// Name this device gives itself on the account and on the Mac: the simulator's name, else the
/// system name ("iPad" or "iPhone" without the user-assigned name entitlement), else the kind
/// of device. A Mac uses its computer name.
public enum LocalDeviceName {
    @MainActor public static var current: String {
        #if os(iOS)
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"], !sim.isEmpty { return sim }
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }
}
