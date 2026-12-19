import Foundation
import Security

// Pairing links and the client token of a paired device (daemon: `local_guard::client_pairing`).
//
// A pairing link (`fondation://pair?env=&endpoint=&pk=#secret=`) carries a one-time ticket. The
// app redeems it once at `<endpoint>/api/pair/exchange` for a token of its own (`fct_...`), kept in
// the Keychain under the endpoint (scheme, host and port), and sends it as `Authorization: Bearer`
// on every request and WebSocket to that endpoint (`LocalDaemonAuth.headerValue`). The daemon
// grants that token the link's scopes only; a 401 means the Mac removed this device.

/// A parsed `fondation://pair?env=&endpoint=&pk=#secret=` link. `nil` from `parse` for anything
/// incomplete (a truncated copy, a missing secret, an endpoint that is not http or https).
public struct PairingLink: Sendable, Equatable {
    public let environmentId: String
    public let endpoint: URL
    public let publicKey: String?
    public let secret: String

    public static let prefix = "fondation://pair?"

    public static func parse(_ raw: String) -> PairingLink? {
        let uri = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard uri.hasPrefix(prefix) else { return nil }
        let parts = uri.dropFirst(prefix.count).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        var query: [String: String] = [:]
        for item in parts[0].split(separator: "&") {
            let kv = item.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
        }
        var secret = String(parts[1])
        if secret.hasPrefix("secret=") { secret.removeFirst("secret=".count) }
        guard let env = query["env"], !env.isEmpty,
              let raw = query["endpoint"], let endpoint = URL(string: raw),
              let scheme = endpoint.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = endpoint.host, !host.isEmpty,
              !secret.isEmpty else { return nil }
        return PairingLink(environmentId: env, endpoint: endpoint, publicKey: query["pk"], secret: secret)
    }
}

/// Where client tokens are kept: the Keychain in the apps, memory in tests.
public protocol ClientTokenStorage: Sendable {
    func load(_ account: String) -> String?
    func save(_ account: String, _ value: String)
    func delete(_ account: String)
}

/// Generic passwords of the Fondation vault (`KeychainVault`'s service).
public struct KeychainClientTokenStorage: ClientTokenStorage {
    public init() {}

    public func load(_ account: String) -> String? {
        if let value = KeychainVault.load(key: account) { return value }
        #if targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: Self.simulatorKey(account))
        #else
        return nil
        #endif
    }

    public func save(_ account: String, _ value: String) {
        KeychainVault.save(key: account, value: value)
        #if targetEnvironment(simulator)
        // An unsigned simulator build (the E2E bench builds with CODE_SIGNING_ALLOWED=NO) has no
        // keychain entitlement: the write fails with errSecMissingEntitlement and the token would
        // be lost at the next launch. Only there, the token goes to the app's defaults instead.
        if KeychainVault.load(key: account) == nil {
            UserDefaults.standard.set(value, forKey: Self.simulatorKey(account))
        }
        #endif
    }

    public func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.ultra.fondation.vault",
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        #if targetEnvironment(simulator)
        UserDefaults.standard.removeObject(forKey: Self.simulatorKey(account))
        #endif
    }

    #if targetEnvironment(simulator)
    private static func simulatorKey(_ account: String) -> String { "fondation.simulator.\(account)" }
    #endif
}

/// Tests and previews.
public final class InMemoryClientTokenStorage: ClientTokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    public init() {}
    public func load(_ account: String) -> String? { lock.withLock { values[account] } }
    public func save(_ account: String, _ value: String) { lock.withLock { values[account] = value } }
    public func delete(_ account: String) { lock.withLock { _ = values.removeValue(forKey: account) } }
}

/// The client tokens this device holds, one per daemon endpoint.
public final class PairedClientTokens: @unchecked Sendable {
    public struct Entry: Codable, Sendable, Equatable {
        public let token: String
        public let clientId: String
        public let label: String
        /// `orchestration:read` form (`AuthScope::as_str`).
        public let scopes: [String]

        public init(token: String, clientId: String, label: String, scopes: [String]) {
            self.token = token
            self.clientId = clientId
            self.label = label
            self.scopes = scopes
        }
    }

    public static let shared = PairedClientTokens(storage: KeychainClientTokenStorage())

    private let storage: ClientTokenStorage
    private let lock = NSLock()
    /// Guarded by `lock`. Keychain reads, including misses, so a request never waits on it twice.
    private var cache: [String: Entry?] = [:]

    public init(storage: ClientTokenStorage) {
        self.storage = storage
    }

    /// `scheme://host:port`, lowercased, default port filled in; nil without a host.
    public static func endpointKey(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" || scheme == "wss" ? 443 : 80)
        let s = scheme == "wss" ? "https" : scheme == "ws" ? "http" : scheme
        return "\(s)://\(host):\(port)"
    }

    private static func account(_ key: String) -> String { "client_token_\(key)" }

    public func entry(for url: URL) -> Entry? {
        guard let key = Self.endpointKey(url) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        let entry = storage.load(Self.account(key))
            .flatMap { text in FondationLog.attempt(.pairing, "client_token.read") { try JSONDecoder().decode(Entry.self, from: Data(text.utf8)) } }
        cache[key] = entry
        return entry
    }

    public func token(for url: URL) -> String? { entry(for: url)?.token }

    /// The scopes the daemon gave this device's token, nil when it holds none for `url`.
    public func scopes(for url: URL) -> Set<String>? { entry(for: url).map { Set($0.scopes) } }

    public func save(_ entry: Entry, for url: URL) {
        guard let key = Self.endpointKey(url),
              let data = FondationLog.attempt(.pairing, "client_token.encode", { try JSONEncoder().encode(entry) }),
              let text = String(data: data, encoding: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        storage.save(Self.account(key), text)
        cache[key] = entry
    }

    /// Forgets the token for `url` (revoked on the Mac). True when there was one.
    @discardableResult
    public func remove(for url: URL) -> Bool {
        guard let key = Self.endpointKey(url) else { return false }
        let had = entry(for: url) != nil
        lock.lock()
        defer { lock.unlock() }
        storage.delete(Self.account(key))
        cache[key] = .some(nil)
        return had
    }
}

/// Redeeming a pairing link's ticket (`POST <endpoint>/api/pair/exchange`).
public enum PairingExchange {
    public enum Failure: Error, Equatable, Sendable {
        /// The daemon refused the ticket (used, expired, unknown): its message.
        case refused(String)
        /// A daemon from before client tokens: connect as before.
        case unsupported
        /// Unreachable, or an answer that is not understood.
        case failed(String)
        /// The Mac asks to approve this device first: call again with this request id.
        case pending(requestId: String, code: String)
    }

    struct Answer: Decodable {
        let token: String
        let client_id: String
        let label: String
        let scopes: [String]
    }

    struct Pending: Decodable {
        let request_id: String
        let verification_code: String
    }

    public static func request(for link: PairingLink, requestId: String? = nil) -> URLRequest {
        var req = URLRequest(url: link.endpoint.appendingPathComponent("api/pair/exchange"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body = ["secret": link.secret]
        if let requestId { body["request_id"] = requestId }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// The daemon's answer as an entry to keep, or why there is none.
    public static func outcome(status: Int, data: Data) -> Result<PairedClientTokens.Entry, Failure> {
        switch status {
        case 200:
            guard let a = FondationLog.attempt(.pairing, "pair.exchange.decode", { try JSONDecoder().decode(Answer.self, from: data) }),
                  a.token.hasPrefix("fct_") else {
                return .failure(.failed("The Mac sent an answer this app does not understand."))
            }
            return .success(.init(token: a.token, clientId: a.client_id, label: a.label, scopes: a.scopes))
        case 202:
            guard let p = FondationLog.attempt(.pairing, "pair.exchange.pending_decode", { try JSONDecoder().decode(Pending.self, from: data) }) else {
                return .failure(.failed("The Mac sent an answer this app does not understand."))
            }
            return .failure(.pending(requestId: p.request_id, code: p.verification_code))
        case 404, 405:
            return .failure(.unsupported)
        case 401, 403:
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            return .failure(.refused(message ?? "This pairing link is invalid, expired or already used. Create a new link on the Mac."))
        default:
            FondationLog.problem(.pairing, "pair.exchange", "HTTP \(status)")
            return .failure(.failed("The Mac answered with HTTP \(status)."))
        }
    }

    /// Sends the exchange on a session without any stored header (a stale token must not ride along).
    public static func exchange(_ link: PairingLink, requestId: String? = nil,
                                perform: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession(configuration: .ephemeral).data(for: $0) })
        async -> Result<PairedClientTokens.Entry, Failure> {
        do {
            let (data, resp) = try await perform(request(for: link, requestId: requestId))
            return outcome(status: (resp as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        } catch {
            return .failure(.failed(FondationErrorText.describe(error)))
        }
    }

    /// `exchange`, waiting while the Mac asks to approve this device: `onPending` gets the code to
    /// show, and the exchange is asked again every `interval` until the Mac answers (the daemon
    /// ends the wait: 403 denied, 401 expired after 5 minutes).
    public static func redeem(_ link: PairingLink, interval: Duration = .seconds(2),
                              onPending: @Sendable (String) async -> Void = { _ in },
                              perform: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession(configuration: .ephemeral).data(for: $0) })
        async -> Result<PairedClientTokens.Entry, Failure> {
        var requestId: String?
        while true {
            let result = await exchange(link, requestId: requestId, perform: perform)
            guard case .failure(.pending(let id, let code)) = result else { return result }
            if requestId == nil { await onPending(code) }
            requestId = id
            do { try await Task.sleep(for: interval) } catch { return .failure(.failed("Pairing was cancelled.")) }
        }
    }
}
