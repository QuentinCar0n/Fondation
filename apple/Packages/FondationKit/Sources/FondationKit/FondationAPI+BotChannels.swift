import Foundation

// Channel routes of the bots (P3): a bot's Telegram and iMessage settings, their status and a
// test message (`crates/fondation-bots/src/channels/api.rs`):
//
//   GET    /api/bots/{id}/channels              200 view
//   PUT    /api/bots/{id}/channels/telegram     200 view; 400; 409 token of another bot
//   DELETE /api/bots/{id}/channels/telegram     200 view
//   PUT    /api/bots/{id}/channels/imessage     200 view; 400; 409 sender of another bot
//   DELETE /api/bots/{id}/channels/imessage     200 view
//   POST   /api/bots/{id}/channels/{kind}/test  204; 400; 502 send failed
//
// Every route needs the daemon's API token (`LocalDaemonAuth`, one retry after a 401), the read
// too: the view lists the allowed senders. Refusals are the bots error JSON {"error","code"}
// (`docs/bots/error-codes.json`); the apps decide on `code`, never on the text. The Telegram
// token is a secret: it goes only to a loopback daemon (this Mac's, or the local end of the
// Fondation Connect tunnel), never follows a redirect, and is never logged or put in an error.

/// Health and counters of a channel (`ChannelStatus` of the daemon).
public struct BotChannelStatusDTO: Codable, Sendable, Equatable {
    /// `disabled`, `connecting`, `connected` or `error`.
    public let health: String
    /// Fixed text for people; may change or be reworded.
    public let lastError: String?
    /// Stable code of `lastError` (`statusCodes` in `docs/bots/error-codes.json`): decide on
    /// this, never on the text. Nil with no error, and from a daemon older than the code.
    public let lastErrorCode: String?
    /// Messages from senders not on the list, ignored.
    public let ignoredUnknown: Int
    /// Messages the channel cannot carry (photos, groups...), ignored.
    public let unsupported: Int
    public let lastMessageMs: Int64?

    /// `lastErrorCode` of the iMessage helper missing Full Disk Access.
    public static let fullDiskAccessCode = "full_disk_access"
    /// `lastErrorCode` of a reply that could not be sent.
    public static let replyFailedCode = "reply_failed"
    /// `lastErrorCode` of the iMessage note after the Messages history was recreated.
    public static let historyChangedCode = "history_changed"

    /// Whether the iMessage helper reports Full Disk Access off (decided on the code only).
    public var needsFullDiskAccess: Bool { lastErrorCode == Self.fullDiskAccessCode }

    public init(health: String, lastError: String? = nil, lastErrorCode: String? = nil, ignoredUnknown: Int = 0,
                unsupported: Int = 0, lastMessageMs: Int64? = nil) {
        self.health = health
        self.lastError = lastError
        self.lastErrorCode = lastErrorCode
        self.ignoredUnknown = ignoredUnknown
        self.unsupported = unsupported
        self.lastMessageMs = lastMessageMs
    }
}

/// A Telegram sender not on the list: an id and a first name, never the message. `name` is
/// cleaned for display (`BotChannelText.displayName`) as it is decoded: the UI shows it next to
/// a one-click Allow, so it may not reorder or hide text around it.
public struct UnknownSenderDTO: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = BotChannelText.displayName(name)
    }

    enum CodingKeys: String, CodingKey { case id, name }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  name: (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "")
    }

    /// The Telegram user id to allow, or nil when `id` is not a positive 64-bit number.
    public var userId: Int64? {
        guard let n = Int64(id), n > 0 else { return nil }
        return n
    }
}

public struct TelegramChannelDTO: Codable, Sendable, Equatable {
    public let enabled: Bool
    /// Whether the daemon's vault holds the token; the token itself never comes back.
    public let hasToken: Bool
    public let botUsername: String?
    /// 64-bit: Telegram user ids go beyond 32 bits (up to 52 bits today).
    public let allowedUserIds: [Int64]
    public let status: BotChannelStatusDTO
    public let recentUnknown: [UnknownSenderDTO]

    public init(enabled: Bool, hasToken: Bool, botUsername: String? = nil, allowedUserIds: [Int64] = [],
                status: BotChannelStatusDTO, recentUnknown: [UnknownSenderDTO] = []) {
        self.enabled = enabled
        self.hasToken = hasToken
        self.botUsername = botUsername.map { BotChannelText.clean($0, maxLength: 64) }.flatMap { $0.isEmpty ? nil : $0 }
        self.allowedUserIds = allowedUserIds
        self.status = status
        self.recentUnknown = recentUnknown
    }

    enum CodingKeys: String, CodingKey { case enabled, hasToken, botUsername, allowedUserIds, status, recentUnknown }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: try c.decode(Bool.self, forKey: .enabled),
                  hasToken: (try? c.decodeIfPresent(Bool.self, forKey: .hasToken)) ?? false,
                  botUsername: try? c.decodeIfPresent(String.self, forKey: .botUsername),
                  allowedUserIds: try c.decodeIfPresent([Int64].self, forKey: .allowedUserIds) ?? [],
                  status: try c.decode(BotChannelStatusDTO.self, forKey: .status),
                  recentUnknown: try c.decodeIfPresent([UnknownSenderDTO].self, forKey: .recentUnknown) ?? [])
    }
}

public struct IMessageChannelDTO: Codable, Sendable, Equatable {
    public let enabled: Bool
    /// Normalised handles (phone numbers, email addresses).
    public let allowedHandles: [String]
    public let status: BotChannelStatusDTO

    public init(enabled: Bool, allowedHandles: [String] = [], status: BotChannelStatusDTO) {
        self.enabled = enabled
        self.allowedHandles = allowedHandles
        self.status = status
    }
}

/// `GET /api/bots/{id}/channels`, and the answer of every write: nil for a channel never set up.
public struct BotChannelsDTO: Codable, Sendable, Equatable {
    public let telegram: TelegramChannelDTO?
    public let imessage: IMessageChannelDTO?

    public init(telegram: TelegramChannelDTO? = nil, imessage: IMessageChannelDTO? = nil) {
        self.telegram = telegram
        self.imessage = imessage
    }
}

/// The line a channel shows for its status.
public enum BotChannelHealth {
    /// `error` wins over `enabled`: settings the daemon could not read show both channels off
    /// with the error. A connected channel whose last reply failed shows that failure.
    public static func label(_ s: BotChannelStatusDTO, enabled: Bool) -> (text: String, isError: Bool) {
        let lastError = s.lastError.map { BotChannelText.clean($0, maxLength: 300) }.flatMap { $0.isEmpty ? nil : $0 }
        if s.health == "error" { return (lastError ?? "The channel stopped on an error.", true) }
        guard enabled else { return ("Off", false) }
        switch s.health {
        case "connecting": return ("Connecting…", false)
        case "connected":
            if let lastError {
                // The history note and a message that could not be saved are not reply failures
                // (decided on the code; an older daemon sends none: a reply failure then).
                switch s.lastErrorCode {
                case BotChannelStatusDTO.historyChangedCode: return ("Connected. \(lastError)", false)
                case "channel_failed": return ("Connected. \(lastError)", true)
                default: return ("Connected. Last reply not sent: \(lastError)", true)
                }
            }
            return ("Connected", false)
        default: return ("Off", false)
        }
    }
}

/// A refused or failed channel request. `message` is for people: the daemon's `error` text, or
/// "Could not reach the Mac." when the daemon did not answer. The apps decide on `kind` and
/// `code`, never on the text: `code` is the daemon's (`docs/bots/error-codes.json`), nil when
/// there is none (no answer, a body that is not the bots error JSON, a refusal of the app
/// itself). Never holds the Telegram token.
public struct BotChannelError: Error, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The daemon (or the app, before sending) refused the request; `code` says why.
        case refused
        /// The daemon asks for its API token (`local_token_required`): shown at the form level,
        /// under no field.
        case localTokenRequired
        /// The daemon did not answer: nothing came back, or a gateway status without the
        /// daemon's code (a relay or the tunnel in between).
        case noAnswer
        /// The Telegram token was not sent: the daemon is reached neither over loopback nor
        /// through Fondation Connect (`NativeKeyTransport`).
        case transportRefused
    }

    public let kind: Kind
    public let message: String
    public let code: String?
    /// HTTP status; 0 when no answer came.
    public let status: Int

    public init(kind: Kind = .refused, message: String, code: String? = nil, status: Int = 0) {
        self.kind = kind
        self.message = message
        self.code = code
        self.status = status
    }

    public static let noAnswerMessage = "Could not reach the Mac."
    static let unavailableMessage = "Fondation on the Mac has no bot channels yet. Update it."
    static let transportRefusedMessage =
        "A Telegram token is sent only to the daemon on this Mac or through Fondation Connect, never over the local network. Connect with Fondation Connect, or save the token on the Mac that runs the daemon."

    public static let noAnswer = BotChannelError(kind: .noAnswer, message: noAnswerMessage)
    public static let transportRefused = BotChannelError(kind: .transportRefused, message: transportRefusedMessage)
    public static let localTokenRequired = BotChannelError(kind: .localTokenRequired,
                                                           message: NativeRefusal.localTokenRequired.message,
                                                           code: "local_token_required", status: 401)

    /// True only when the daemon did not answer: the token field keeps what was typed so the
    /// user can try again. After any answer of the daemon (a refusal) the field is cleared.
    public var keepsTypedToken: Bool { kind == .noAnswer }

    /// The request needs the daemon's API token (`local_token_required`).
    public var needsLocalToken: Bool { kind == .localTokenRequired }
}

/// Display cleaning of text a stranger chose (a Telegram first name) or a remote service sent.
public enum BotChannelText {
    /// Without bidi controls and other invisible format characters (they could reorder or hide
    /// the text around the name), control characters and line breaks become one space, runs of
    /// spaces collapse, at most 3 combining marks per character, `maxLength` characters at most.
    /// Empty after cleaning: "Unknown sender".
    public static func displayName(_ raw: String, maxLength: Int = 64) -> String {
        let text = clean(raw, maxLength: maxLength)
        return text.isEmpty ? "Unknown sender" : text
    }

    /// Whether `text` holds something shaped like a Telegram bot token (digits, a colon, then 30
    /// or more letters, digits, `_` or `-`). Such a text is never shown.
    static func mayHoldTelegramToken(_ text: String) -> Bool {
        text.range(of: #"[0-9]{1,20}:[A-Za-z0-9_-]{30,}"#, options: .regularExpression) != nil
    }

    /// `displayName` without the fallback: empty when nothing visible is left.
    public static func clean(_ raw: String, maxLength: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        var marks = 0
        for scalar in raw.unicodeScalars {
            let category = scalar.properties.generalCategory
            switch category {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                pendingSpace = !scalars.isEmpty
                continue
            case .format where scalar.value != 0x200D, .privateUse, .surrogate, .unassigned:
                // Bidi embeddings, overrides and isolates, marks (LRM, RLM, ALM), zero-width
                // characters, BOM, tag characters. The zero-width joiner stays (emoji sequences).
                continue
            case .nonspacingMark, .enclosingMark, .spacingMark:
                marks += 1
                if marks > 3 { continue }
            default:
                marks = 0
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            scalars.append(scalar)
        }
        let text = String(scalars)
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

@MainActor
public extension FondationStoreViewModel {
    /// The bot's channels; nil when the request failed (`botChannels(botId:)` says why).
    func loadBotChannels(botId: String) async -> BotChannelsDTO? {
        try? await botChannels(botId: botId, via: nil).get()
    }

    /// The bot's channels, or why they could not be read.
    func botChannels(botId: String) async -> Result<BotChannelsDTO, BotChannelError> {
        await botChannels(botId: botId, via: nil)
    }

    /// Turns Telegram on or off with its allowed user ids. `token` nil or blank keeps the stored
    /// token; otherwise it is sent once, trimmed, only to a loopback daemon, and kept nowhere.
    func saveTelegramChannel(botId: String, enabled: Bool, token: String?,
                             allowedUserIds: [Int64]) async -> Result<BotChannelsDTO, BotChannelError> {
        await saveTelegramChannel(botId: botId, enabled: enabled, token: token, allowedUserIds: allowedUserIds, via: nil)
    }

    func saveIMessageChannel(botId: String, enabled: Bool,
                             allowedHandles: [String]) async -> Result<BotChannelsDTO, BotChannelError> {
        await saveIMessageChannel(botId: botId, enabled: enabled, allowedHandles: allowedHandles, via: nil)
    }

    /// Turns a channel off (`kind`: `telegram` or `imessage`); its settings and token stay.
    func disableBotChannel(botId: String, kind: String) async -> Result<BotChannelsDTO, BotChannelError> {
        await disableBotChannel(botId: botId, kind: kind, via: nil)
    }

    /// Sends a test message to `to` when it is on the list, else to the first allowed sender.
    /// nil when it was sent.
    func sendBotChannelTest(botId: String, kind: String, to: String?) async -> BotChannelError? {
        await sendBotChannelTest(botId: botId, kind: kind, to: to, via: nil)
    }
}

// `via`: the session to send with (tests); nil is the store's own.
@MainActor
extension FondationStoreViewModel {
    nonisolated static let botChannelKinds: Set<String> = ["telegram", "imessage"]

    func botChannels(botId: String, via session: URLSession?) async -> Result<BotChannelsDTO, BotChannelError> {
        guard Self.isPathSafe(botId) else { return .failure(Self.invalidBotId) }
        return Self.channelsView(await channelRequest("api/bots/\(botId)/channels", via: session))
    }

    func saveTelegramChannel(botId: String, enabled: Bool, token: String?, allowedUserIds: [Int64],
                             via session: URLSession?) async -> Result<BotChannelsDTO, BotChannelError> {
        guard Self.isPathSafe(botId) else { return .failure(Self.invalidBotId) }
        let token = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Before anything else: a token never leaves for a connection that would carry it in clear.
        if !token.isEmpty, !NativeKeyTransport.allows(baseURL) { return .failure(.transportRefused) }
        var fields: [String: Any] = ["enabled": enabled, "allowedUserIds": allowedUserIds.map { NSNumber(value: $0) }]
        if !token.isEmpty { fields["token"] = token }
        // Built here and dropped on return: the body is the only copy of the token in the request.
        guard let body = try? JSONSerialization.data(withJSONObject: fields) else {
            return .failure(BotChannelError(message: "The settings could not be prepared for sending."))
        }
        return Self.channelsView(await channelRequest("api/bots/\(botId)/channels/telegram", method: "PUT",
                                                      body: body, via: session))
    }

    func saveIMessageChannel(botId: String, enabled: Bool, allowedHandles: [String],
                             via session: URLSession?) async -> Result<BotChannelsDTO, BotChannelError> {
        guard Self.isPathSafe(botId) else { return .failure(Self.invalidBotId) }
        let fields: [String: Any] = ["enabled": enabled, "allowedHandles": allowedHandles]
        guard let body = try? JSONSerialization.data(withJSONObject: fields) else {
            return .failure(BotChannelError(message: "The settings could not be prepared for sending."))
        }
        return Self.channelsView(await channelRequest("api/bots/\(botId)/channels/imessage", method: "PUT",
                                                      body: body, via: session))
    }

    func disableBotChannel(botId: String, kind: String,
                           via session: URLSession?) async -> Result<BotChannelsDTO, BotChannelError> {
        guard Self.isPathSafe(botId) else { return .failure(Self.invalidBotId) }
        guard Self.botChannelKinds.contains(kind) else { return .failure(Self.unknownKind) }
        return Self.channelsView(await channelRequest("api/bots/\(botId)/channels/\(kind)", method: "DELETE", via: session))
    }

    func sendBotChannelTest(botId: String, kind: String, to: String?, via session: URLSession?) async -> BotChannelError? {
        guard Self.isPathSafe(botId) else { return Self.invalidBotId }
        guard Self.botChannelKinds.contains(kind) else { return Self.unknownKind }
        var body: Data?
        if let to = to?.trimmingCharacters(in: .whitespacesAndNewlines), !to.isEmpty {
            body = try? JSONSerialization.data(withJSONObject: ["to": to])
        }
        let (code, data) = await channelRequest("api/bots/\(botId)/channels/\(kind)/test", method: "POST", body: body,
                                                via: session)
        return (200..<300).contains(code) ? nil : Self.channelError(code, data)
    }

    nonisolated static let invalidBotId = BotChannelError(message: "Invalid bot id", code: "invalid_bot_id", status: 400)
    nonisolated static let unknownKind = BotChannelError(message: "Unknown channel", code: "not_found", status: 404)

    /// One request to the daemon with its local token; `(0, empty)` when it did not answer.
    /// Never cached, and never follows a redirect (`NativeKeyRedirectGuard`): the Telegram route
    /// carries a token, and a 307 or 308 would send the body on to the new address.
    private func channelRequest(_ path: String, method: String = "GET", body: Data? = nil,
                                via session: URLSession?) async -> (Int, Data) {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = 30
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let s = session ?? self.session
        let answer = try? await localAuth.send(req) { try await s.data(for: $0, delegate: NativeKeyRedirectGuard.shared) }
        applyLocalAuth()
        guard let (data, resp) = answer, let http = resp as? HTTPURLResponse else { return (0, Data()) }
        return (http.statusCode, data)
    }

    /// The view of a 2xx answer, else the refusal.
    nonisolated static func channelsView(_ answer: (Int, Data)) -> Result<BotChannelsDTO, BotChannelError> {
        let (code, data) = answer
        guard (200..<300).contains(code) else { return .failure(channelError(code, data)) }
        guard let view = try? JSONDecoder().decode(BotChannelsDTO.self, from: data) else {
            return .failure(BotChannelError(message: "Unexpected answer from the Mac.", status: code))
        }
        return .success(view)
    }

    /// A failed channel request: no answer (status 0, or 502/503/504 without the daemon's code),
    /// a daemon without the routes (404, no body), the daemon's API token missing, else the
    /// daemon's code and `error` text. A body that is not the bots error JSON is never shown (a
    /// proxy page could echo the request), and a text that looks like it holds a Telegram token
    /// is replaced by a fixed one.
    nonisolated static func channelError(_ status: Int, _ data: Data) -> BotChannelError {
        let code = botsErrorCode(data)
        if status == 0 || ([502, 503, 504].contains(status) && code == nil) { return .noAnswer }
        if status == 404, data.isEmpty {
            return BotChannelError(message: BotChannelError.unavailableMessage, status: status)
        }
        if code == "local_token_required" { return .localTokenRequired }
        var message = "The Mac refused the request (\(status))."
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = obj["error"] as? String, !text.isEmpty {
            let clean = BotChannelText.clean(text, maxLength: 300)
            if !clean.isEmpty, !BotChannelText.mayHoldTelegramToken(clean) { message = clean }
        }
        return BotChannelError(message: message, code: code, status: status)
    }
}
