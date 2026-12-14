import Foundation

// Wire models and REST client for the Fondation account service (services/account).

public struct AccountSession: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresIn: Int
    public var accountID: String
    public var deviceID: String
    public var deviceStatus: String
    public var approvalCode: String?
    public var obtainedAt: Date?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", refreshToken = "refresh_token", expiresIn = "expires_in"
        case accountID = "account_id", deviceID = "device_id", deviceStatus = "device_status"
        case approvalCode = "approval_code", obtainedAt = "obtained_at"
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
        public var approvalCode: String
        enum CodingKeys: String, CodingKey { case id, status, approvalCode = "approval_code" }
    }
    public var id: String
    public var displayName: String
    public var email: String
    public var rootDeviceID: String
    public var rootFingerprint: String
    public var identities: [AccountIdentity]
    public var device: CurrentDevice
    enum CodingKeys: String, CodingKey {
        case id, displayName = "display_name", email, rootDeviceID = "root_device_id"
        case rootFingerprint = "root_fingerprint", identities, device
    }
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
    public var approvalCode: String
    public var createdAt: Date
    public var approvedAt: Date?
    public var revokedAt: Date?
    public var lastSeenAt: Date?
    public var isCurrent: Bool
    enum CodingKeys: String, CodingKey {
        case id, name, platform, noisePub = "noise_pub", signPub = "sign_pub", status, issuer
        case certSig = "cert_sig", approvalCode = "approval_code", createdAt = "created_at"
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
    public var code: String
    public var online: Bool
    public var requestedIP: String?
    public var createdAt: Date
    public var approvedAt: Date?
    public var lastSeenAt: Date?
    enum CodingKeys: String, CodingKey {
        case id, name, os, arch, version, noisePub = "noise_pub", signPub = "sign_pub", issuer
        case certSig = "cert_sig", code, online, requestedIP = "requested_ip", createdAt = "created_at"
        case approvedAt = "approved_at", lastSeenAt = "last_seen_at"
    }
}

public struct AccountAPIError: Error, LocalizedError, Sendable {
    public var status: Int
    public var code: String
    public var message: String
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
                                  message: err["message"] as? String ?? "The account service is unreachable.")
        }
        return data
    }

    public func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { try Self.decoder.decode(T.self, from: data) }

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
