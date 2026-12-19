import Foundation

/// The daemon of this device: where it listens and the file holding its API token, by default
/// `api-token` (mode 0600) in the data directory it was given (`--data-dir`).
public struct LocalDaemonRegistration: Sendable, Equatable {
    public let baseURL: URL
    public let tokenFile: URL

    public init(baseURL: URL, dataDirectory: URL) {
        self.init(baseURL: baseURL, tokenFile: dataDirectory.appendingPathComponent(LocalDaemonAuth.tokenFileName))
    }

    public init(baseURL: URL, tokenFile: URL) {
        self.baseURL = baseURL
        self.tokenFile = tokenFile
    }

    // FONDATION_DAEMON_TOKEN_FILE (the token file) or FONDATION_DAEMON_DATA_DIR (its api-token): token of the FONDATION_DAEMON_URL daemon.
    /// The explicit daemon (`FONDATION_DAEMON_URL`) and its token, from `environment`: the token
    /// file first, else the data directory's `api-token`, else nil (nothing is sent).
    public static func explicit(baseURL: URL, environment: [String: String]) -> LocalDaemonRegistration? {
        if let file = environment["FONDATION_DAEMON_TOKEN_FILE"], !file.isEmpty {
            return LocalDaemonRegistration(baseURL: baseURL, tokenFile: URL(fileURLWithPath: file))
        }
        if let dir = environment["FONDATION_DAEMON_DATA_DIR"], !dir.isEmpty {
            return LocalDaemonRegistration(baseURL: baseURL, dataDirectory: URL(fileURLWithPath: dir, isDirectory: true))
        }
        return nil
    }
}

/// API token of the local daemon, sent as `Authorization: Bearer` (final review I11, SEC1):
/// every local write, WebSocket upgrade and private read needs it, even on loopback.
///
/// The token goes only to the registered daemon: a loopback base URL with its host and port.
/// A Fondation Connect tunnel also listens on loopback, on another port, and never gets it; a
/// remote base URL never gets it either. Only the Mac app registers a daemon (iOS has none).
/// The token is never logged and never put in a URL.
///
/// A client token this device got by pairing with a daemon (`PairedClientTokens`) wins over the
/// API token for that exact endpoint, on any host: the daemon then grants the pairing link's
/// scopes only, loopback included.
public final class LocalDaemonAuth: DaemonRequestAuthorizer, @unchecked Sendable {
    /// Also the credential source of `DaemonClient.shared` (installed at first use).
    public static let shared: LocalDaemonAuth = {
        let auth = LocalDaemonAuth()
        DaemonClient.shared.setAuthorizer(auth)
        return auth
    }()
    public static let tokenFileName = "api-token"
    /// Client tokens of paired daemons, by endpoint.
    public let clientTokens: PairedClientTokens

    private let lock = NSLock()
    /// Guarded by `lock`.
    private var provider: (@Sendable () -> LocalDaemonRegistration?)?
    /// Guarded by `lock`. The registration and token last read; nil until read.
    private var cached: (registration: LocalDaemonRegistration, token: String)?

    public init(clientTokens: PairedClientTokens = .shared) {
        self.clientTokens = clientTokens
    }

    /// Where the local daemon is, asked again whenever the token must be (re)read.
    public func setProvider(_ provider: (@Sendable () -> LocalDaemonRegistration?)?) {
        lock.lock()
        self.provider = provider
        cached = nil
        lock.unlock()
    }

    /// `Bearer <token>` for a request to `url`, or nil: not the registered local daemon, or no
    /// token could be read.
    public func headerValue(for url: URL) -> String? {
        if let client = clientTokens.token(for: url) { return "Bearer \(client)" }
        guard Self.isLoopback(url) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let cached, Self.sameEndpoint(cached.registration.baseURL, url) { return "Bearer \(cached.token)" }
        // Not read yet, or the daemon moved (relaunched on another port): read again.
        guard readLocked(), let cached, Self.sameEndpoint(cached.registration.baseURL, url) else { return nil }
        return "Bearer \(cached.token)"
    }

    /// Adds the header when `request` goes to the registered local daemon.
    public func authorize(_ request: inout URLRequest) {
        guard let url = request.url, let value = headerValue(for: url) else { return }
        request.setValue(value, forHTTPHeaderField: "Authorization")
    }

    /// Reads the registration and the token again (after a 401: the daemon may have a new one).
    @discardableResult
    public func reload() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return readLocked()
    }

    /// `DaemonRequestAuthorizer`: a 401 from the local daemon reads its token again and allows one
    /// retry when one was read; a 401 to a client token is final.
    public func retryAfterUnauthorized(_ url: URL) -> Bool {
        clientTokens.token(for: url) == nil && Self.isLoopback(url) && reload() && headerValue(for: url) != nil
    }

    /// Sends `request` with the token when it goes to the local daemon. A 401 from that daemon
    /// reads the token again and retries once; the second answer is returned as it is. A 401 to a
    /// client token is returned at once: the Mac removed this device (see `clientTokenRefused`).
    /// Runs on the caller's actor (`isolation`), so `perform` never crosses one.
    public func send(_ request: URLRequest, isolation: isolated (any Actor)? = #isolation,
                     perform: (URLRequest) async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        var req = request
        authorize(&req)
        let first = try await perform(req)
        guard (first.1 as? HTTPURLResponse)?.statusCode == 401,
              let url = request.url, retryAfterUnauthorized(url) else { return first }
        var again = request
        authorize(&again)
        return try await perform(again)
    }

    // MARK: Pure parts

    public static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    /// Same scheme, port, and loopback host (`localhost`, `127.0.0.1` and `::1` count as one).
    static func sameEndpoint(_ a: URL, _ b: URL) -> Bool {
        guard isLoopback(a), isLoopback(b) else { return false }
        func port(_ u: URL) -> Int { u.port ?? (u.scheme == "https" ? 443 : 80) }
        return (a.scheme ?? "http") == (b.scheme ?? "http") && port(a) == port(b)
    }

    /// The token file's content, trimmed; nil when absent, unreadable or empty.
    static func readToken(at file: URL) -> String? {
        guard let data = try? Data(contentsOf: file),
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// Caller holds `lock`. True when a token was read for a loopback registration.
    private func readLocked() -> Bool {
        guard let registration = provider?(), Self.isLoopback(registration.baseURL),
              let token = Self.readToken(at: registration.tokenFile) else {
            cached = nil
            return false
        }
        cached = (registration, token)
        return true
    }
}

extension FondationStoreViewModel {
    /// Session of the store: the local daemon's token as a default header when the base URL is
    /// that daemon, so every request through `session` carries it.
    static func makeSession(for baseURL: URL, auth: LocalDaemonAuth) -> URLSession {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        if let value = auth.headerValue(for: baseURL) {
            cfg.httpAdditionalHeaders = ["Authorization": value]
        }
        return URLSession(configuration: cfg)
    }

    /// Rebuilds `session` when the header it should carry changed (new base URL, token read for
    /// the first time or again after a 401).
    func applyLocalAuth() {
        let wanted = localAuth.headerValue(for: baseURL)
        let current = session.configuration.httpAdditionalHeaders?["Authorization"] as? String
        guard wanted != current else { return }
        let old = session
        session = Self.makeSession(for: baseURL, auth: localAuth)
        old.finishTasksAndInvalidate()
    }

    /// A request to the daemon through `via` (the store's session by default) with the local
    /// token and one retry after a 401 (see `LocalDaemonAuth.send`).
    public func daemonData(for request: URLRequest, via other: URLSession? = nil) async throws -> (Data, URLResponse) {
        let s = other ?? session
        // Logged like DaemonClient's own requests (REL3): a `try?` caller still leaves a trace.
        let result = try await DaemonClient.logged(request) { try await localAuth.send(request) { try await s.data(for: $0) } }
        applyLocalAuth()
        return result
    }

    /// GET `url` like `daemonData(for:)`, with the store's 15 s read timeout.
    public func daemonData(from url: URL, via other: URLSession? = nil) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        return try await daemonData(for: request, via: other)
    }
}
