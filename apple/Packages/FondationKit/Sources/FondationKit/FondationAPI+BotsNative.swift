import Foundation

// Native engine routes of the bots (P2): the vendors and their API keys
// (`/api/bots/native/vendors`, `/api/bots/native/keys/{vendor}`) and today's cost of a bot
// (`/api/bots/{id}/cost`). Same transport as `FondationAPI+Bots.swift`: the local daemon's
// API token (`LocalDaemonAuth`, one retry after a 401) and `BotsAPIError` for a refusal.

/// A vendor the native engine can call (`GET /api/bots/native/vendors`). `hasKey` says whether
/// its key is stored; the key itself never comes back.
public struct NativeVendorInfo: Codable, Identifiable, Equatable, Sendable {
    public let vendor: String
    public let label: String
    public let models: [String]
    public let defaultModel: String
    /// The vault entry the key is stored under (`BOT_<VENDOR>_API_KEY`).
    public let secretId: String
    public let hasKey: Bool

    public var id: String { vendor }

    public init(vendor: String, label: String, models: [String], defaultModel: String, secretId: String, hasKey: Bool) {
        self.vendor = vendor
        self.label = label
        self.models = models
        self.defaultModel = defaultModel
        self.secretId = secretId
        self.hasKey = hasKey
    }
}

/// Today's spend of a bot (`GET /api/bots/{id}/cost`, local day of the Mac). A provider bot
/// spends 0 here. `usd` is nil, with `error`, when the daemon could not read the day (Ruling
/// T12); `limitUsd` is always the cap as the engine applies it.
public struct BotDayCost: Codable, Equatable, Sendable {
    public let day: String
    public let usd: Double?
    public let limitUsd: Double
    public let inputTokens: Int
    public let outputTokens: Int
    public let requests: Int
    public let error: String?

    public init(day: String, usd: Double?, limitUsd: Double, inputTokens: Int, outputTokens: Int,
                requests: Int, error: String? = nil) {
        self.day = day
        self.usd = usd
        self.limitUsd = limitUsd
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.requests = requests
        self.error = error
    }

    enum CodingKeys: String, CodingKey { case day, usd, limitUsd, inputTokens, outputTokens, requests, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        day = try c.decode(String.self, forKey: .day)
        usd = try c.decodeIfPresent(Double.self, forKey: .usd)
        limitUsd = try c.decode(Double.self, forKey: .limitUsd)
        inputTokens = (try? c.decodeIfPresent(Int.self, forKey: .inputTokens)) ?? 0
        outputTokens = (try? c.decodeIfPresent(Int.self, forKey: .outputTokens)) ?? 0
        requests = (try? c.decodeIfPresent(Int.self, forKey: .requests)) ?? 0
        error = try? c.decodeIfPresent(String.self, forKey: .error)
    }

    /// "1.23 $ of 5.00 $ today", or a line that says the day could not be read.
    public var line: String {
        guard let usd else { return String(format: "Today's spend could not be read (limit %.2f $)", limitUsd) }
        return String(format: "%.2f $ of %.2f $ today", usd, limitUsd)
    }
}

/// A refusal of the native engine routes (key routes, bot create and patch) the apps can name.
/// Decoded from the daemon's stable `code` (`docs/bots/error-codes.json`); the daemon's fixed
/// texts are the fallback of an older daemon. Never matched on anything the user typed.
public enum NativeRefusal: Equatable, Sendable, CaseIterable {
    /// The engine's `secretId` is not a key name this vendor may use (`invalid_secret_id`).
    case invalidSecretId
    /// The model is another vendor's (`model_vendor_mismatch`).
    case modelVendorMismatch
    /// Neither the catalog nor a price row prices the model (`unpriced_model`).
    case unpricedModel
    /// The key is empty, too long or not one line of printable characters (`bad_key`,
    /// `bad_key_body`).
    case badKey
    /// The daemon does not know this vendor (`unknown_vendor`).
    case unknownVendor
    /// The daemon's vault is not ready, or the keychain failed (`vault_unavailable`).
    case vaultNotReady
    /// The daemon cannot run this kind of engine (`engine_unavailable`).
    case engineUnavailable
    /// The request needs the daemon's API token, even on its Mac (`local_token_required`).
    case localTokenRequired

    /// The case of a daemon `code`; nil for a code the apps show as text.
    public init?(code: String) {
        switch code {
        case "invalid_secret_id": self = .invalidSecretId
        case "model_vendor_mismatch": self = .modelVendorMismatch
        case "unpriced_model": self = .unpricedModel
        case "bad_key", "bad_key_body": self = .badKey
        case "unknown_vendor": self = .unknownVendor
        case "vault_unavailable": self = .vaultNotReady
        case "engine_unavailable": self = .engineUnavailable
        case "local_token_required": self = .localTokenRequired
        default: return nil
        }
    }

    // Fixed texts of daemons from before the `code` field (`bots_native.rs`, `api.rs`,
    // `bots_glue.rs`).
    static let badKeyChars = "The key must be one line of printable characters, without spaces"
    static let badKeyBody = #"The body must be {"key": "..."}"#
    static let localTokenText = "This bot action needs the Fondation API token"

    /// The daemon's `code` when it sent one (it decides alone), else its fixed text.
    public init?(status: Int, message: String, code: String?) {
        if let code {
            guard let refusal = NativeRefusal(code: code) else { return nil }
            self = refusal
        } else {
            self.init(status: status, message: message)
        }
    }

    /// From the text alone (an older daemon, or `updateBot`'s message).
    public init?(status: Int, message: String) {
        let m = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if m.hasPrefix("Invalid secretId") || m.hasPrefix("invalid_secret_id") {
            self = .invalidSecretId
        } else if m.hasPrefix("model_vendor_mismatch") {
            self = .modelVendorMismatch
        } else if m.hasPrefix("unpriced_model") {
            self = .unpricedModel
        } else if m == Self.badKeyChars || m == Self.badKeyBody {
            self = .badKey
        } else if status == 404, m == "Unknown vendor" {
            self = .unknownVendor
        } else if m == "The vault is not ready yet" {
            self = .vaultNotReady
        } else if m == "Engine not available yet" {
            self = .engineUnavailable
        } else if m.hasPrefix(Self.localTokenText) {
            self = .localTokenRequired
        } else {
            return nil
        }
    }

    /// What the apps show for it.
    public var message: String {
        switch self {
        case .invalidSecretId: "Store the key under this vendor's BOT_ name."
        case .modelVendorMismatch: "Pick one of the vendor's models."
        case .unpricedModel: "Pick a model from the list, or add its price in the usage settings."
        case .badKey: "Paste the key as one line, without spaces."
        case .unknownVendor: "This daemon does not know this vendor. Update Fondation."
        case .vaultNotReady: "The daemon's key vault is not available right now. Try again in a moment."
        case .engineUnavailable: "This daemon cannot run native bots yet. Update Fondation."
        case .localTokenRequired: "The daemon asks for its API token for this change. Make it from the Fondation app on the Mac that runs the daemon, or through Fondation Connect."
        }
    }
}

/// Where the apps may send a native API key (I5): only to a loopback address. That is the
/// daemon on this Mac, or on iPhone and iPad the local end of the Fondation Connect tunnel
/// (`127.0.0.1`, Noise-encrypted to the Mac). Never plain HTTP to a LAN or remote address, where
/// the key would cross the network in clear before the daemon could refuse it.
public enum NativeKeyTransport {
    /// Client-side code of the refusal; never sent by a daemon.
    public static let refusedCode = "key_transport_refused"
    public static let refusedMessage =
        "API keys are sent only to the daemon on this Mac or through Fondation Connect, never over the local network. Connect with Fondation Connect, or save the key on the Mac that runs the daemon."

    /// Whether a key may be sent to the daemon at `baseURL`.
    public static func allows(_ baseURL: URL) -> Bool {
        guard let scheme = baseURL.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return LocalDaemonAuth.isLoopback(baseURL)
    }

    /// The refusal of a key route on a connection that is not allowed (`allows` false).
    public static var refusal: BotsAPIError {
        BotsAPIError(status: 403, message: refusedMessage, code: refusedCode)
    }
}

public extension BotsAPIError {
    /// The refusal this error names: from the daemon's `code`, else from its text.
    var nativeRefusal: NativeRefusal? { NativeRefusal(status: status, message: message, code: code) }

    /// The engine field a bot editor shows this refusal under, or nil to show it at the form level
    /// (the sheet's error line, the Settings toast). A field only when the editor draws it: the
    /// vendor, model and key rows exist for a native engine only, the engine choice always.
    /// `local_token_required` belongs to no field (I6): the daemon sends it for every guarded bot
    /// write, provider bots included.
    func engineField(nativeEngine: Bool) -> NativeEngineField? {
        guard let field = nativeRefusal?.field else { return nil }
        return nativeEngine || field == .engine ? field : nil
    }

    /// Text for the apps: the refusal's own text, else the daemon's message.
    var displayMessage: String { nativeRefusal?.message ?? message }
}

@MainActor
public extension FondationStoreViewModel {
    /// The vendors of the native engine. Empty from a daemon without it (404).
    func nativeVendors() async throws(BotsAPIError) -> [NativeVendorInfo] {
        try await nativeVendors(via: nil)
    }

    /// Stores `key` as the vendor's API key. The key is sent once in the request body and kept
    /// nowhere else: not logged, not cached, never part of an error. Refused before sending
    /// (`NativeKeyTransport.refusal`) unless the daemon is reached over loopback or Fondation
    /// Connect.
    func putNativeKey(vendor: String, key: String) async throws(BotsAPIError) {
        try await putNativeKey(vendor: vendor, key: key, via: nil)
    }

    func deleteNativeKey(vendor: String) async throws(BotsAPIError) {
        try await deleteNativeKey(vendor: vendor, via: nil)
    }

    /// Today's spend of the bot.
    func botCost(botId: String) async throws(BotsAPIError) -> BotDayCost {
        try await botCost(botId: botId, via: nil)
    }
}

// `via`: the session to send with (tests); nil is the store's own.
@MainActor
extension FondationStoreViewModel {
    func nativeVendors(via session: URLSession?) async throws(BotsAPIError) -> [NativeVendorInfo] {
        let (code, data) = await nativeRequest("api/bots/native/vendors", via: session)
        if code == 404 { return [] }
        try Self.checkNative(code, data)
        guard let list = try? JSONDecoder().decode([Lossy<NativeVendorInfo>].self, from: data) else {
            throw Self.unexpectedAnswer(code)
        }
        return list.compactMap(\.value)
    }

    func putNativeKey(vendor: String, key: String, via session: URLSession?) async throws(BotsAPIError) {
        // Before anything else: a key never leaves for a connection that would carry it in clear.
        guard NativeKeyTransport.allows(baseURL) else { throw NativeKeyTransport.refusal }
        let slug = try Self.vendorSlug(vendor)
        // Only the key is sent, without the spaces a paste brings; an empty key never leaves the
        // app (the daemon refuses both too).
        let key = NativeEngineDraft.trimmedKey(key)
        guard !key.isEmpty else {
            throw BotsAPIError(status: 400, message: "Enter the API key.", code: "bad_key")
        }
        // Built here and dropped on return: the body is the only copy of the key in the request.
        guard let body = try? JSONEncoder().encode(["key": key]) else {
            throw BotsAPIError(status: 0, message: "The key could not be prepared for sending.")
        }
        let (code, data) = await nativeRequest("api/bots/native/keys/\(slug)", method: "PUT", body: body,
                                               via: session, followRedirects: false)
        try Self.checkKeyRoute(code, data)
    }

    func deleteNativeKey(vendor: String, via session: URLSession?) async throws(BotsAPIError) {
        guard NativeKeyTransport.allows(baseURL) else { throw NativeKeyTransport.refusal }
        let slug = try Self.vendorSlug(vendor)
        let (code, data) = await nativeRequest("api/bots/native/keys/\(slug)", method: "DELETE", via: session,
                                               followRedirects: false)
        try Self.checkKeyRoute(code, data)
    }

    func botCost(botId: String, via session: URLSession?) async throws(BotsAPIError) -> BotDayCost {
        guard Self.isPathSafe(botId) else { throw BotsAPIError(status: 400, message: "Invalid bot id", code: "invalid_bot_id") }
        let (code, data) = await nativeRequest("api/bots/\(botId)/cost", via: session)
        try Self.checkNative(code, data)
        guard let cost = try? JSONDecoder().decode(BotDayCost.self, from: data) else { throw Self.unexpectedAnswer(code) }
        return cost
    }

    /// One request to the daemon with its local token; `(0, empty)` when it did not answer.
    /// Never cached: the key routes carry a secret. `followRedirects: false` (the key routes)
    /// answers a redirect with its own status instead of following it (`NativeKeyRedirectGuard`).
    private func nativeRequest(_ path: String, method: String = "GET", body: Data? = nil,
                               via session: URLSession?, followRedirects: Bool = true) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let answer: (Data, URLResponse)?
        if followRedirects {
            answer = try? await daemonData(for: req, via: session)
        } else {
            let s = session ?? self.session
            answer = try? await localAuth.send(req) { try await s.data(for: $0, delegate: NativeKeyRedirectGuard.shared) }
            applyLocalAuth()
        }
        guard let (data, resp) = answer, let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }

    nonisolated static func checkNative(_ code: Int, _ data: Data) throws(BotsAPIError) {
        guard (200..<300).contains(code) else { throw botsAPIError(code, data) }
    }

    /// `checkNative` for the key routes: a 404 with no body is a daemon without them (no
    /// native engine), never an unknown vendor.
    nonisolated static func checkKeyRoute(_ code: Int, _ data: Data) throws(BotsAPIError) {
        if code == 404, data.isEmpty {
            throw BotsAPIError(status: 404, message: "This daemon has no native bot engine.", code: "engine_unavailable")
        }
        try checkNative(code, data)
    }

    nonisolated static func unexpectedAnswer(_ code: Int) -> BotsAPIError {
        BotsAPIError(status: code, message: "Unexpected answer from the daemon")
    }

    /// A vendor slug safe in a path (`anthropic`, `xai`...); anything else is an unknown vendor
    /// and never reaches the daemon.
    nonisolated static func vendorSlug(_ vendor: String) throws(BotsAPIError) -> String {
        guard isPathSafe(vendor) else { throw BotsAPIError(status: 404, message: "Unknown vendor", code: "unknown_vendor") }
        return vendor
    }

    nonisolated static func isPathSafe(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128
            && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}

/// Task delegate of the key routes (B-m2): never follows a redirect, so the key body cannot leave
/// for another address on a 307 or 308 (which keep the method and the body). The request ends
/// with the redirect's own status, a refusal like any other.
final class NativeKeyRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = NativeKeyRedirectGuard()

    /// The redirect a key request follows: none, whatever the target.
    static func redirect(to request: URLRequest) -> URLRequest? { nil }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        Self.redirect(to: request)
    }
}

/// One element of a JSON array that may not decode (skipped).
private struct Lossy<Element: Decodable>: Decodable {
    let value: Element?
    init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
}
