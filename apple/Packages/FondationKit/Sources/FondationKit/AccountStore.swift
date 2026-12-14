import Foundation
import Observation

/// The Fondation account as the apps see it: session, profile, devices, machines and the
/// relay tunnels. Shared by the Mac settings page and the iOS account screens.
@MainActor
@Observable
public final class AccountStore {
    public static let shared = AccountStore()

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
    public private(set) var tunnelPhases: [String: AccountRelayTunnel.Phase] = [:]
    public private(set) var providers = AccountProviders.assumed
    public var busy = false
    public var errorMessage: String?
    public var emailPendingAddress: String?

    public let keys: AccountDeviceKeys
    public var deviceName: String
    public var platform: String
    private var tunnels: [String: AccountRelayTunnel] = [:]
    private var refreshTask: Task<AccountSession?, Never>?

    private static let sessionService = "fondation.account.session"
    private static var keychainAccount: String { ProcessInfo.processInfo.environment["FONDATION_ACCOUNT_KEYS_ACCOUNT"] ?? "default" }

    public init(serviceURL: URL = AccountStore.configuredServiceURL, keys: AccountDeviceKeys = AccountDeviceKeys.loadOrCreate()) {
        self.serviceURL = serviceURL
        self.keys = keys
        #if os(iOS)
        self.platform = "ios"
        self.deviceName = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "iPhone"
        #else
        self.platform = "macos"
        self.deviceName = Host.current().localizedName ?? "Mac"
        #endif
        if let data = AccountKeychain.read(service: Self.sessionService, account: Self.keychainAccount),
           let s = try? JSONDecoder().decode(AccountSession.self, from: data), s.deviceID == keys.deviceID {
            session = s
        }
    }

    public var api: AccountAPI { AccountAPI(base: serviceURL) }
    public var isSignedIn: Bool { session != nil }
    public var isApproved: Bool { (profile?.device.status ?? session?.deviceStatus) == "approved" }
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
        session = s
        if let s, let data = try? JSONEncoder().encode(s) {
            _ = AccountKeychain.write(data, service: Self.sessionService, account: Self.keychainAccount)
        } else {
            AccountKeychain.delete(service: Self.sessionService, account: Self.keychainAccount)
        }
    }

    /// A valid access token, refreshed once if needed (concurrent callers share the refresh).
    public func accessToken() async -> String? {
        guard let s = session else { return nil }
        if !s.accessExpired { return s.accessToken }
        if let t = refreshTask { return await t.value?.accessToken }
        let api = self.api
        let task = Task<AccountSession?, Never> { try? await api.refresh(s.refreshToken) }
        refreshTask = task
        let fresh = await task.value
        refreshTask = nil
        if let fresh { store(fresh) } else { signOutLocally() }
        return fresh?.accessToken
    }

    private func authed(_ method: String, _ path: String, body: Any? = nil) async throws -> Data {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        guard let token = await accessToken() else { throw AccountAPIError(status: 401, code: "signed_out", message: "Sign in again.") }
        do {
            return try await api.send(method, path, json: payload, token: token)
        } catch let e as AccountAPIError where e.status == 401 {
            signOutLocally()
            throw e
        }
    }

    private func run(_ work: () async throws -> Void) async {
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
        await reload()
    }

    // MARK: Sign-in methods

    public func startEmail(_ email: String) async {
        await run {
            try await api.emailStart(email)
            emailPendingAddress = email.trimmingCharacters(in: .whitespaces)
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

    /// Handles `fondation://auth/email?token=` and `fondation://auth/github?code=`.
    @discardableResult
    public func handle(url: URL) async -> Bool {
        guard url.scheme == "fondation", url.host == "auth",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        let q = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        switch url.path {
        case "/email": if let t = q["token"] { await verifyEmail(token: t) }
        case "/github":
            if let c = q["code"] { await exchangeLoginCode(c) }
            else if q["linked"] != nil { await reload() }
            else if let e = q["error"] { errorMessage = e == "already_linked" ? "This GitHub account belongs to another Fondation account." : "GitHub sign-in did not finish." }
        default: return false
        }
        return true
    }

    public func signOut() async {
        if let token = session?.accessToken { _ = try? await api.send("POST", "v1/auth/logout", body: [String: Any](), token: token) }
        signOutLocally()
    }

    public func signOutLocally() {
        for t in tunnels.values { t.stop() }
        tunnels = [:]
        tunnelPhases = [:]
        store(nil)
        profile = nil
        devices = []
        hosts = []
        hostRequests = []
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
        await run {
            let p = try api.decode(AccountProfile.self, try await authed("GET", "v1/account"))
            try pinRoot(p)
            profile = p
            let devs = try JSONSerialization.jsonObject(with: try await authed("GET", "v1/devices")) as? [String: Any]
            devices = try api.decode([AccountDeviceRecord].self, JSONSerialization.data(withJSONObject: devs?["devices"] ?? []))
            guard p.device.status == "approved" else { hosts = []; hostRequests = []; return }
            hosts = try decodeList("hosts", try await authed("GET", "v1/hosts"))
            hostRequests = try decodeList("requests", try await authed("GET", "v1/host-requests"))
        }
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

    public func rename(_ name: String) async {
        await run { _ = try await authed("PATCH", "v1/account", body: ["display_name": name]) }
        await reload()
    }

    public func approve(_ d: AccountDeviceRecord) async {
        guard let noise = AccountB64.decode(d.noisePub), let sign = AccountB64.decode(d.signPub),
              AccountCerts.deviceID(signPub: sign) == d.id else { errorMessage = "This device's keys do not match. Deny it."; return }
        let sig = keys.sign(AccountCerts.deviceCert(id: d.id, noise: noise, sign: sign, issuer: keys.deviceID))
        await run { _ = try await authed("POST", "v1/devices/\(d.id)/approve", body: ["cert_sig": AccountB64.encode(sig)]) }
        await reload()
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
        guard let noise = AccountB64.decode(h.noisePub), let sign = AccountB64.decode(h.signPub),
              AccountCerts.hostID(signPub: sign) == h.id,
              AccountCerts.approvalCode(signPub: sign, noisePub: noise) == h.code else {
            errorMessage = "This request's key does not match. Reject it."
            return
        }
        let sig = keys.sign(AccountCerts.hostCert(id: h.id, noise: noise, sign: sign, issuer: keys.deviceID))
        await run { _ = try await authed("POST", "v1/host-requests/\(h.id)/approve", body: ["cert_sig": AccountB64.encode(sig)]) }
        await reload()
    }

    public func rejectHostRequest(_ h: AccountHostRecord) async {
        await run { _ = try await authed("POST", "v1/host-requests/\(h.id)/reject", body: [String: Any]()) }
        await reload()
    }

    public func deregister(_ h: AccountHostRecord) async {
        tunnels.removeValue(forKey: h.id)?.stop()
        tunnelPhases[h.id] = nil
        await run { _ = try await authed("DELETE", "v1/hosts/\(h.id)") }
        await reload()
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
              let s = obj["authorize_url"] else { return nil }
        return URL(string: s)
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
            let (idData, _) = try await URLSession.shared.data(from: comps.url!)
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
            body["cert_sig"] = AccountB64.encode(keys.sign(AccountCerts.hostCert(id: hid, noise: noise, sign: sign, issuer: me)))
            let enrolled = try JSONSerialization.jsonObject(with: try await authed("POST", "v1/hosts/enroll", body: body)) as? [String: Any]
            guard let token = enrolled?["host_token"] as? String else { throw AccountAPIError(status: 0, code: "enroll", message: "The machine could not be added.") }
            var link = URLRequest(url: daemon.appendingPathComponent("api/cloud/link"))
            link.httpMethod = "POST"
            link.setValue("application/json", forHTTPHeaderField: "Content-Type")
            link.httpBody = try JSONSerialization.data(withJSONObject: [
                "account_url": serviceURL.absoluteString, "host_token": token,
                "root_device_id": root.id, "root_sign_pub": root.signPub,
            ])
            let (_, resp) = try await URLSession.shared.data(for: link)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                throw AccountAPIError(status: 0, code: "link", message: "This Mac's server could not reach the relay.")
            }
        }
        await reload()
    }

    public static func daemonCloudStatus(daemon: URL) async -> [String: Any]? {
        guard let (d, r) = try? await URLSession.shared.data(from: daemon.appendingPathComponent("api/cloud/status")),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    public static func setDaemonRelay(daemon: URL, enabled: Bool) async {
        var req = URLRequest(url: daemon.appendingPathComponent("api/cloud/enabled"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["enabled": enabled])
        _ = try? await URLSession.shared.data(for: req)
    }

    // MARK: Relay tunnels (remote machines)

    /// Opens (or reuses) the end-to-end tunnel to a machine and returns the loopback URL the
    /// app can use as that machine's address. Refuses machines whose chain does not verify.
    public func openTunnel(to h: AccountHostRecord) throws -> URL {
        if let t = tunnels[h.id] {
            if case .failed = t.phase { t.reconnect() }
            if case .approvalRequired = t.phase { t.reconnect() }
            return t.localBaseURL
        }
        guard verify(host: h), let noise = AccountB64.decode(h.noisePub) else {
            throw AccountAPIError(status: 0, code: "untrusted", message: "This machine's certificate does not chain to your account. Deregister it.")
        }
        let t = AccountRelayTunnel(
            target: .init(relayBase: serviceURL, hostID: h.id, hostNoisePub: noise, hostName: h.name),
            keys: keys,
            accessToken: { await AccountStore.shared.accessTokenOrNil() }
        )
        let id = h.id
        t.onPhase { phase in Task { @MainActor in AccountStore.shared.tunnelPhases[id] = phase } }
        try t.start()
        tunnels[h.id] = t
        return t.localBaseURL
    }

    nonisolated func accessTokenOrNil() async -> String? { await accessToken() }

    public func closeTunnel(hostID: String) {
        tunnels.removeValue(forKey: hostID)?.stop()
        tunnelPhases[hostID] = nil
    }
}
