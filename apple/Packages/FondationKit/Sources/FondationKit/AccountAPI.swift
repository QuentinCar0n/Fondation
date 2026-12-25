import Foundation

// Wire models and REST client for the Fondation account service (services/account).

public struct AccountSession: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresIn: Int
    public var accountID: String
    public var deviceID: String
    public var deviceStatus: String
    public var obtainedAt: Date?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", expiresIn = "expires_in"
        case accountID = "account_id", deviceID = "device_id", deviceStatus = "device_status"
        case obtainedAt = "obtained_at"
    }

    public var accessExpired: Bool {
        guard let at = obtainedAt else { return true }
        return Date().timeIntervalSince(at) > Double(max(expiresIn - 60, 30))
    }
}

public struct AccountIdentity: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var provider: String
    public var label: String
    public var email: String?
    public var createdAt: Date
    public var lastUsedAt: Date?
    enum CodingKeys: String, CodingKey {
        case id, provider, label, email, createdAt = "created_at", lastUsedAt = "last_used_at"
    }
}

public struct AccountProviders: Codable, Sendable, Equatable {
    public var email: Bool
    public var apple: Bool
    public var github: Bool
    public var passkey: Bool
    /// Before the service answers: everything but GitHub, which needs server-side setup.
    public static let assumed = AccountProviders(email: true, apple: true, github: false, passkey: true)
}

public struct AccountProfile: Codable, Sendable, Equatable {
    public struct CurrentDevice: Codable, Sendable, Equatable {
        public var id: String
        public var status: String
    }
    public var id: String
    public var displayName: String
    public var email: String
    public var rootDeviceID: String
    public var rootFingerprint: String
    public var identities: [AccountIdentity]
    public var device: CurrentDevice
    /// Profile image, nil when none is set (or the service predates profile images).
    public var avatar: AccountAvatarInfo?
    /// Plan label of the account ("Ultra"), nil when the service sends none.
    public var plan: String?
    enum CodingKeys: String, CodingKey {
        case id, displayName = "display_name", email, rootDeviceID = "root_device_id"
        case rootFingerprint = "root_fingerprint", identities, device, avatar, plan
    }
}

/// The profile image as the account payload names it. `etag` changes with every new image,
/// so caches key on it and every device picks up a change on its next profile load.
public struct AccountAvatarInfo: Codable, Sendable, Equatable {
    public var etag: String
    public var url: String
    public var updatedAt: Date?
    public init(etag: String, url: String, updatedAt: Date? = nil) {
        self.etag = etag
        self.url = url
        self.updatedAt = updatedAt
    }
    enum CodingKeys: String, CodingKey { case etag, url, updatedAt = "updated_at" }
}

public struct AccountDeviceRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var platform: String
    public var noisePub: String
    public var signPub: String
    public var status: String
    public var issuer: String?
    public var certSig: String?
    public var createdAt: Date
    public var approvedAt: Date?
    public var revokedAt: Date?
    public var lastSeenAt: Date?
    public var isCurrent: Bool
    enum CodingKeys: String, CodingKey {
        case id, name, platform, noisePub = "noise_pub", signPub = "sign_pub", status, issuer
        case certSig = "cert_sig", createdAt = "created_at"
        case approvedAt = "approved_at", revokedAt = "revoked_at", lastSeenAt = "last_seen_at", isCurrent = "is_current"
    }
}

public struct AccountHostRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var os: String
    public var arch: String
    public var version: String
    public var noisePub: String
    public var signPub: String
    public var issuer: String?
    public var certSig: String?
    public var online: Bool
    public var requestedIP: String?
    public var createdAt: Date
    public var approvedAt: Date?
    public var lastSeenAt: Date?
    enum CodingKeys: String, CodingKey {
        case id, name, os, arch, version, noisePub = "noise_pub", signPub = "sign_pub", issuer
        case certSig = "cert_sig", online, requestedIP = "requested_ip", createdAt = "created_at"
        case approvedAt = "approved_at", lastSeenAt = "last_seen_at"
    }
}

extension AccountHostRecord {
    /// A machine found by its link code comes without `online`: it is not on the account yet.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        os = try c.decode(String.self, forKey: .os)
        arch = try c.decode(String.self, forKey: .arch)
        version = try c.decode(String.self, forKey: .version)
        noisePub = try c.decode(String.self, forKey: .noisePub)
        signPub = try c.decode(String.self, forKey: .signPub)
        issuer = try c.decodeIfPresent(String.self, forKey: .issuer)
        certSig = try c.decodeIfPresent(String.self, forKey: .certSig)
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        requestedIP = try c.decodeIfPresent(String.self, forKey: .requestedIP)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        approvedAt = try c.decodeIfPresent(Date.self, forKey: .approvedAt)
        lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)
    }
}

public struct AccountAPIError: Error, LocalizedError, Sendable {
    public var status: Int
    public var code: String
    public var message: String
    /// Identifiant de la requête (en-tête `X-Request-Id` du service), pour le support.
    public var traceId: String? = nil
    public var errorDescription: String? { message }
}

public struct AccountAPI: Sendable {
    public var base: URL
    public init(base: URL) { self.base = base }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in
            let s = try dec.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let v = f.date(from: s) { return v }
            f.formatOptions = [.withInternetDateTime]
            if let v = f.date(from: s) { return v }
            throw DecodingError.dataCorrupted(.init(codingPath: dec.codingPath, debugDescription: "date"))
        }
        return d
    }()

    public func send(_ method: String, _ path: String, body: Any? = nil, token: String? = nil) async throws -> Data {
        let payload = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        return try await send(method, path, json: payload, token: token)
    }

    public func send(_ method: String, _ path: String, json: Data?, token: String? = nil) async throws -> Data {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 20
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            req.httpBody = json
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let err = obj["error"] as? [String: Any] ?? obj
            throw AccountAPIError(status: status, code: err["code"] as? String ?? "http_\(status)",
                                  message: err["message"] as? String ?? "The account service is unreachable.",
                                  traceId: (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Request-Id"))
        }
        return data
    }

    public func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try Self.decoder.decode(T.self, from: data) }

    /// Raw request for binary bodies (profile image upload and download). Same error mapping
    /// as `send`. Returns the body and the response headers.
    public func sendRaw(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil,
                        contentType: String? = nil, token: String?) async throws -> (Data, HTTPURLResponse?) {
        var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { comps?.queryItems = query }
        guard let url = comps?.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpBody = body
            if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let err = obj["error"] as? [String: Any] ?? obj
            throw AccountAPIError(status: status, code: err["code"] as? String ?? "http_\(status)",
                                  message: err["message"] as? String ?? "The account service is unreachable.",
                                  traceId: http?.value(forHTTPHeaderField: "X-Request-Id"))
        }
        return (data, http)
    }

    public func session(_ data: Data) throws -> AccountSession {
        var s = try decode(AccountSession.self, data)
        s.obtainedAt = Date()
        return s
    }

    // Sign-in
    /// Which sign-in methods the service offers. GitHub stays hidden until an OAuth App is configured.
    public func providers() async throws -> AccountProviders { try decode(AccountProviders.self, try await send("GET", "v1/auth/providers")) }

    public func emailStart(_ email: String) async throws { _ = try await send("POST", "v1/auth/email/start", body: ["email": email]) }

    public func emailVerify(email: String, code: String, keys: AccountDeviceKeys, name: String, platform: String) async throws -> AccountSession {
        let normalized = email.trimmingCharacters(in: .whitespaces).lowercased()
        let credential = normalized + ":" + code.replacingOccurrences(of: " ", with: "").trimmingCharacters(in: .whitespaces)
        return try session(await send("POST", "v1/auth/email/verify", body: [
            "email": normalized, "code": code, "device": keys.signInPayload(credential: credential, name: name, platform: platform),
        ]))
    }

    public func emailVerify(token: String, keys: AccountDeviceKeys, name: String, platform: String) async throws -> AccountSession {
        try session(await send("POST", "v1/auth/email/verify", body: [
            "token": token, "device": keys.signInPayload(credential: token, name: name, platform: platform),
        ]))
    }

    public func apple(identityToken: String, nonce: String, fullName: String, keys: AccountDeviceKeys, name: String, platform: String) async throws -> AccountSession {
        try session(await send("POST", "v1/auth/apple", body: [
            "identity_token": identityToken, "nonce": nonce, "full_name": fullName,
            "device": keys.signInPayload(credential: identityToken, name: name, platform: platform),
        ]))
    }

    public var githubStartURL: URL { base.appendingPathComponent("v1/auth/github/start") }

    public func exchange(code: String, keys: AccountDeviceKeys, name: String, platform: String) async throws -> AccountSession {
        try session(await send("POST", "v1/auth/exchange", body: [
            "code": code, "device": keys.signInPayload(credential: code, name: name, platform: platform),
        ]))
    }

    public func passkeyLoginBegin() async throws -> (session: String, options: [String: Any]) {
        let obj = try JSONSerialization.jsonObject(with: await send("POST", "v1/auth/passkey/login/begin", body: [String: Any]())) as? [String: Any] ?? [:]
        return (obj["session_id"] as? String ?? "", obj["options"] as? [String: Any] ?? [:])
    }

    public func passkeyLoginFinish(sessionID: String, credential: [String: Any], keys: AccountDeviceKeys, name: String, platform: String) async throws -> AccountSession {
        try session(await send("POST", "v1/auth/passkey/login/finish", body: [
            "session_id": sessionID, "credential": credential,
            "device": keys.signInPayload(credential: sessionID, name: name, platform: platform),
        ]))
    }

    public func refresh(_ refreshToken: String) async throws -> AccountSession {
        try session(await send("POST", "v1/auth/refresh", body: ["refresh_token": refreshToken]))
    }
}

/// Alerte d'échec d'une action Fondation Connect : message du service, ou repli, puis le
/// Trace ID quand le service en renvoie un.
public struct AccountFailureAlert: Sendable, Equatable, Identifiable {
    public var id: String { title + message }
    public let title: String
    public let message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }

    public init(title: String, error: Error, fallback: String) {
        let api = error as? AccountAPIError
        let base = api.map(\.message).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        self.title = title
        self.message = Self.withTrace(base, traceId: api?.traceId)
    }

    public static func withTrace(_ message: String, traceId: String?) -> String {
        guard let traceId, !traceId.isEmpty else { return message }
        return "\(message)\n\nTrace ID: \(traceId)"
    }
}

/// Avis « New device signed in » : appareils approuvés sur le compte
/// depuis la dernière visite, annoncés une fois. Un appareil du compte atteint toutes ses machines.
public enum AccountNewDeviceNotice {
    public static func title(hosts: [String]) -> String {
        hosts.count == 1 ? "New device signed in to \(hosts[0])"
            : "New device signed in to \(hosts.count) environments"
    }

    /// Reformulé : la révocation se fait dans Fondation Account, pas dans « Settings → Access ».
    public static func message(devices: [String], hostCount: Int) -> String {
        let place = hostCount == 1 ? "that computer" : "each computer"
        if devices.count == 1 {
            return "\(devices[0]) connected through Fondation Connect. If this was not you, revoke it in Settings → Fondation Account. It can reach \(place)."
        }
        return "\(devices.count) devices connected through Fondation Connect. If this was not you, revoke them in Settings → Fondation Account. They can reach \(place)."
    }

    /// Appareils approuvés non encore annoncés ; `seen == nil` (premier lancement) : rien à annoncer.
    public static func unseen(_ devices: [AccountDeviceRecord], seen: Set<String>?) -> [AccountDeviceRecord] {
        guard let seen else { return [] }
        return devices.filter { $0.status == "approved" && !$0.isCurrent && !seen.contains($0.id) }
    }
}
