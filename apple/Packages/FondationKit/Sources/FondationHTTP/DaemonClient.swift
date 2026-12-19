import Foundation

// The one HTTP gateway to a Fondation daemon (audit ARC3).
//
// Every request to a daemon (the local one on this Mac, a paired Mac, a peer) goes through
// `DaemonClient.shared`, so it carries the right credential, the same timeouts and the same
// error handling. The credential comes from the registered `DaemonRequestAuthorizer`
// (FondationKit's `LocalDaemonAuth`): the API token for the local daemon, the client token
// (`fct_`) for a paired one, nothing for any other host. Calls to external hosts (GitHub,
// Apple, model providers, downloads) keep their own session and are listed in
// `scripts/daemon-http-allowlist.txt`; `scripts/check-daemon-http.sh` refuses any other
// `URLSession.shared` in the apps and in this package.

/// Adds a daemon credential to a request (FondationKit's `LocalDaemonAuth`).
public protocol DaemonRequestAuthorizer: AnyObject, Sendable {
    /// Sets `Authorization` when `request` goes to a daemon this device holds a token for.
    func authorize(_ request: inout URLRequest)
    /// A daemon answered 401 to `url`: reads the credential again and says whether one retry
    /// may succeed. A refused client token is not retried (the Mac removed this device).
    func retryAfterUnauthorized(_ url: URL) -> Bool
}

/// Why a daemon request failed, with a message a screen can show as it is.
public enum DaemonRequestError: Error, LocalizedError, Equatable {
    /// No answer: the daemon is not running, the network is down, or the request timed out.
    case unreachable(String)
    /// 401 after the credential was read again.
    case unauthorized
    /// Any other answer outside 200..<300, with the daemon's `error` text when it gave one.
    case status(Int, String?)

    public var errorDescription: String? {
        switch self {
        case .unreachable(let why): return "Could not reach the server (\(why))."
        case .unauthorized: return "The server refused this app's credentials. Pair this device again or restart Fondation."
        case .status(let code, let message): return message ?? "The server answered HTTP \(code)."
        }
    }
}

public final class DaemonClient: @unchecked Sendable {
    public static let shared = DaemonClient()

    /// Timeout of a request that did not choose one (URLRequest's own default is 60 s).
    public static let defaultTimeout: TimeInterval = 15
    private static let requestDefaultTimeout: TimeInterval = 60

    private let lock = NSLock()
    /// Guarded by `lock`.
    private var authorizer: (any DaemonRequestAuthorizer)?
    /// The session of every request that does not bring its own. Its own timeout is long: the
    /// request's `timeoutInterval` (15 s unless the caller chose one) is what limits a request.
    public let session: URLSession

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 600
        session = URLSession(configuration: cfg)
    }

    /// Installs the credential source (FondationKit does it when `LocalDaemonAuth.shared` is
    /// first used).
    public func setAuthorizer(_ authorizer: (any DaemonRequestAuthorizer)?) {
        lock.withLock { self.authorizer = authorizer }
    }

    private var currentAuthorizer: (any DaemonRequestAuthorizer)? { lock.withLock { authorizer } }

    /// `request` with the daemon credential and the default timeout, for a task the caller
    /// creates itself (download with progress, WebSocket on its own session). A read that did
    /// not choose a timeout gets `defaultTimeout` (the store's); a write keeps URLRequest's 60 s,
    /// since the daemon may run the action (git, install, clone) before it answers.
    public func authorized(_ request: URLRequest) -> URLRequest {
        var r = request
        let read = ["GET", "HEAD"].contains(r.httpMethod?.uppercased() ?? "GET")
        if read, r.timeoutInterval == Self.requestDefaultTimeout { r.timeoutInterval = Self.defaultTimeout }
        currentAuthorizer?.authorize(&r)
        return r
    }

    /// Same as `authorized(_:)` without touching the timeout (WebSockets, long polls).
    public func withCredential(_ request: URLRequest) -> URLRequest {
        var r = request
        currentAuthorizer?.authorize(&r)
        return r
    }

    /// Sends `request` with the credential; a 401 reads the credential again and retries once.
    /// Transport errors are thrown as they are (`URLError`); HTTP statuses are returned.
    public func data(for request: URLRequest, via other: URLSession? = nil,
                     delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (Data, URLResponse) {
        let s = other ?? session
        let first = try await Self.logged(request) { try await s.data(for: authorized(request), delegate: delegate) }
        guard Self.status(first.1) == 401, let url = request.url,
              currentAuthorizer?.retryAfterUnauthorized(url) == true else { return first }
        return try await Self.logged(request) { try await s.data(for: authorized(request), delegate: delegate) }
    }

    public func data(from url: URL, via other: URLSession? = nil) async throws -> (Data, URLResponse) {
        try await data(for: URLRequest(url: url), via: other)
    }

    /// Upload with the credential (no retry: the body may be large).
    public func upload(for request: URLRequest, from body: Data, via other: URLSession? = nil,
                       delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (Data, URLResponse) {
        try await Self.logged(request) { try await (other ?? session).upload(for: authorized(request), from: body, delegate: delegate) }
    }

    /// Streamed answer with the credential.
    public func bytes(for request: URLRequest, via other: URLSession? = nil) async throws -> (URLSession.AsyncBytes, URLResponse) {
        try await Self.logged(request) { try await (other ?? session).bytes(for: authorized(request)) }
    }

    /// Download to a temporary file with the credential. The caller moves or deletes the file.
    public func download(from url: URL, via other: URLSession? = nil) async throws -> (URL, URLResponse) {
        try await Self.logged(URLRequest(url: url)) { try await (other ?? session).download(for: authorized(URLRequest(url: url))) }
    }

    /// WebSocket to a daemon, with the credential on the upgrade request.
    public func webSocketTask(with url: URL, via other: URLSession? = nil) -> URLSessionWebSocketTask {
        (other ?? session).webSocketTask(with: withCredential(URLRequest(url: url)))
    }

    /// Like `data(for:)`, but any answer outside 200..<300 and any transport failure is thrown
    /// as a `DaemonRequestError`, for callers that show the reason.
    public func checkedData(for request: URLRequest, via other: URLSession? = nil) async throws(DaemonRequestError) -> Data {
        let answer: (Data, URLResponse)
        do { answer = try await data(for: request, via: other) } catch { throw Self.describe(error) }
        let code = Self.status(answer.1)
        if (200..<300).contains(code) { return answer.0 }
        if code == 401 { throw .unauthorized }
        throw .status(code, Self.errorText(answer.0))
    }

    /// Status and body, for the many `(Int, Data)` helpers. A transport failure is status 0 with
    /// `{"error": "<why>"}` as the body, so a caller that shows the body's error shows the reason
    /// instead of an empty message.
    public func statusAndData(for request: URLRequest, via other: URLSession? = nil) async -> (Int, Data) {
        do {
            let (data, resp) = try await data(for: request, via: other)
            return (Self.status(resp), data)
        } catch {
            return (0, Self.errorBody(error))
        }
    }

    // MARK: Logging (audit REL3)

    /// Runs one transport call and logs, under `network`, a transport failure or a 5xx/401
    /// answer: callers that swallow the result with `try?` still leave a trace. The path is
    /// logged with its ids masked and without the query (`logPath`).
    public static func logged<R>(_ request: URLRequest,
                                 isolation: isolated (any Actor)? = #isolation,
                                 _ call: () async throws -> (R, URLResponse)) async throws -> (R, URLResponse) {
        let method = request.httpMethod?.uppercased() ?? "GET"
        do {
            let answer = try await call()
            let code = status(answer.1)
            if code >= 500 || code == 401 {
                FondationLog.problem(.network, "\(method) \(logPath(request.url))", "HTTP \(code)")
            }
            return answer
        } catch {
            FondationLog.failure(.network, "\(method) \(logPath(request.url))", error)
            throw error
        }
    }

    /// The URL path with every segment that may be an id (digits, long, or not plain words)
    /// replaced by `:id`, without host, query or fragment: `/api/threads/:id/messages`.
    public static func logPath(_ url: URL?) -> String {
        guard let url else { return "?" }
        let segments = url.path.split(separator: "/").map { seg -> String in
            let plain = seg.count <= 32 && seg.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "-" || $0 == "_" || $0 == ".") }
            return plain ? String(seg) : ":id"
        }
        return "/" + segments.joined(separator: "/")
    }

    /// `{"error": "<why>"}` for a thrown error.
    public static func errorBody(_ error: any Error) -> Data {
        let text = describe(error).errorDescription ?? "Could not reach the server."
        return (try? JSONSerialization.data(withJSONObject: ["error": text])) ?? Data()
    }

    /// HTTP status of `response`, 0 when it is not HTTP.
    public static func status(_ response: URLResponse) -> Int { (response as? HTTPURLResponse)?.statusCode ?? 0 }

    /// A thrown error as a `DaemonRequestError`.
    public static func describe(_ error: any Error) -> DaemonRequestError {
        if let e = error as? DaemonRequestError { return e }
        if let e = error as? URLError {
            switch e.code {
            case .timedOut: return .unreachable("timed out")
            case .cannotConnectToHost, .cannotFindHost: return .unreachable("Fondation is not running")
            case .notConnectedToInternet, .networkConnectionLost: return .unreachable("no network")
            default: return .unreachable(e.localizedDescription)
            }
        }
        return .unreachable(error.localizedDescription)
    }

    /// The daemon's `{"error": "..."}` text, else the body as text when it is short.
    public static func errorText(_ body: Data) -> String? {
        if let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let e = o["error"] as? String ?? o["message"] as? String, !e.isEmpty { return e }
        guard let s = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty, s.count <= 300 else { return nil }
        return s
    }
}
