import Foundation
import Testing
@testable import FondationKit

/// Channel routes of the bots (P3): the view as the daemon sends it
/// (`crates/fondation-bots/src/channels/hub.rs`), health labels, refusals, the local token on
/// every request, the Telegram token's transport, and the cleaning of strangers' names.
@MainActor
@Suite(.serialized)
struct BotChannelsTests {
    static let local = URL(string: "http://127.0.0.1:7480")!
    static let token = "123456789:AAbbccddeeffgghhiijjkkllmmnnoopp_-12"

    // MARK: Decoding

    @Test func decodesFullView() throws {
        let json = #"{"telegram":{"enabled":true,"hasToken":true,"botUsername":"ops_bot","allowedUserIds":[4503599627370495],"status":{"health":"connected","lastError":null,"ignoredUnknown":3,"unsupported":0,"lastMessageMs":1765790000000},"recentUnknown":[{"id":"999","name":"Bob"}]},"imessage":null}"#
        let dto = try JSONDecoder().decode(BotChannelsDTO.self, from: Data(json.utf8))
        // 52 bits round trip.
        #expect(dto.telegram?.allowedUserIds == [4503599627370495])
        #expect(dto.telegram?.status.ignoredUnknown == 3)
        #expect(dto.telegram?.status.lastMessageMs == 1765790000000)
        #expect(dto.telegram?.botUsername == "ops_bot")
        #expect(dto.telegram?.hasToken == true)
        #expect(dto.telegram?.recentUnknown == [UnknownSenderDTO(id: "999", name: "Bob")])
        #expect(dto.telegram?.recentUnknown.first?.userId == 999)
        #expect(dto.imessage == nil)

        let both = #"{"telegram":null,"imessage":{"enabled":false,"allowedHandles":["+33612345678","a@b.fr"],"status":{"health":"disabled","lastError":null,"ignoredUnknown":0,"unsupported":2,"lastMessageMs":null}}}"#
        let im = try JSONDecoder().decode(BotChannelsDTO.self, from: Data(both.utf8))
        #expect(im.telegram == nil)
        #expect(im.imessage?.allowedHandles == ["+33612345678", "a@b.fr"])
        #expect(im.imessage?.status.unsupported == 2)
        #expect(im.imessage?.status.lastMessageMs == nil)

        // Encoded back, the ids stay exact numbers.
        let back = try JSONEncoder().encode(dto)
        #expect(String(decoding: back, as: UTF8.self).contains("4503599627370495"))
    }

    @Test func healthLabels() {
        let off = BotChannelStatusDTO(health: "disabled")
        #expect(BotChannelHealth.label(off, enabled: false) == ("Off", false))
        #expect(BotChannelHealth.label(BotChannelStatusDTO(health: "connecting"), enabled: true) == ("Connecting…", false))
        #expect(BotChannelHealth.label(BotChannelStatusDTO(health: "connected"), enabled: true) == ("Connected", false))
        let refused = BotChannelStatusDTO(health: "error", lastError: "Telegram refused this token.")
        #expect(BotChannelHealth.label(refused, enabled: true) == ("Telegram refused this token.", true))
        // Settings the daemon could not read: both channels off, with the error shown.
        #expect(BotChannelHealth.label(refused, enabled: false) == ("Telegram refused this token.", true))
        #expect(BotChannelHealth.label(BotChannelStatusDTO(health: "error"), enabled: true).isError)
        // A connected channel whose last reply failed says so.
        let reply = BotChannelStatusDTO(health: "connected", lastError: "Reply not sent in time.")
        #expect(BotChannelHealth.label(reply, enabled: true) == ("Connected. Last reply not sent: Reply not sent in time.", true))
        #expect(BotChannelHealth.label(BotChannelStatusDTO(health: "connected"), enabled: false) == ("Off", false))
        // The code, not the text, says what kind of line it is.
        let note = BotChannelStatusDTO(health: "connected", lastError: "History changed.", lastErrorCode: "history_changed")
        #expect(BotChannelHealth.label(note, enabled: true) == ("Connected. History changed.", false))
        let lost = BotChannelStatusDTO(health: "connected", lastError: "A message could not be saved.", lastErrorCode: "channel_failed")
        #expect(BotChannelHealth.label(lost, enabled: true) == ("Connected. A message could not be saved.", true))
        let coded = BotChannelStatusDTO(health: "connected", lastError: "x", lastErrorCode: "reply_failed")
        #expect(BotChannelHealth.label(coded, enabled: true) == ("Connected. Last reply not sent: x", true))
    }

    /// `lastErrorCode` decodes when the daemon sends it, and is nil from an older daemon that
    /// does not; Full Disk Access is decided on the code only, never on the text.
    @Test func decodesLastErrorCode() throws {
        let coded = #"{"health":"error","lastError":"Reworded: allow the helper under Privacy.","lastErrorCode":"full_disk_access","ignoredUnknown":0,"unsupported":0,"lastMessageMs":null}"#
        let st = try JSONDecoder().decode(BotChannelStatusDTO.self, from: Data(coded.utf8))
        #expect(st.lastErrorCode == "full_disk_access")
        #expect(st.needsFullDiskAccess)

        let older = #"{"health":"error","lastError":"Full Disk Access is off for FondationComputerHelper.","ignoredUnknown":0,"unsupported":0,"lastMessageMs":null}"#
        let old = try JSONDecoder().decode(BotChannelStatusDTO.self, from: Data(older.utf8))
        #expect(old.lastErrorCode == nil)
        #expect(!old.needsFullDiskAccess)

        let cleared = #"{"health":"connected","lastError":null,"lastErrorCode":null,"ignoredUnknown":0,"unsupported":0,"lastMessageMs":null}"#
        #expect(try JSONDecoder().decode(BotChannelStatusDTO.self, from: Data(cleared.utf8)).lastErrorCode == nil)

        let other = BotChannelStatusDTO(health: "error", lastError: "x", lastErrorCode: "automation_messages")
        #expect(!other.needsFullDiskAccess)
    }

    // MARK: Names

    /// CARRY (T4): a stranger's first name is shown next to a one-click Allow: no bidi control,
    /// control character or line break survives.
    @Test func unknownSenderNamesAreCleaned() throws {
        let raw = "Bob\u{202E}nimdA\u{202C}\n\rEve\u{2066}x\u{2069}\u{200B}\u{FEFF}\u{0007}\u{200F}\u{061C}"
        let json = try JSONSerialization.data(withJSONObject: ["id": "42", "name": raw])
        let s = try JSONDecoder().decode(UnknownSenderDTO.self, from: json)
        #expect(s.name == "BobnimdA Evex")
        for scalar in s.name.unicodeScalars {
            #expect(!(0x202A...0x202E).contains(scalar.value) && !(0x2066...0x2069).contains(scalar.value))
            #expect(scalar.properties.generalCategory != .control && scalar.properties.generalCategory != .format)
        }
        #expect(UnknownSenderDTO(id: "1", name: "\u{202E}\u{200E}\n ").name == "Unknown sender")
        #expect(UnknownSenderDTO(id: "1", name: "  Zoé  \t Ana ").name == "Zoé Ana")
        // Emoji sequences keep their joiner; combining floods are cut.
        #expect(UnknownSenderDTO(id: "1", name: "👩\u{200D}💻").name == "👩\u{200D}💻")
        #expect(UnknownSenderDTO(id: "1", name: "a" + String(repeating: "\u{0301}", count: 40)).name.unicodeScalars.count == 4)
        let long = UnknownSenderDTO(id: "1", name: String(repeating: "x", count: 500)).name
        #expect(long.count == 64)
        #expect(long.hasSuffix("…"))
        #expect(UnknownSenderDTO(id: "abc", name: "x").userId == nil)
        #expect(UnknownSenderDTO(id: "-5", name: "x").userId == nil)
        #expect(UnknownSenderDTO(id: "4503599627370495", name: "x").userId == 4503599627370495)
    }

    // MARK: Errors

    @Test func errorsMapFromTheCode() {
        typealias S = FondationStoreViewModel
        let taken = S.channelError(409, Data(#"{"error":"This token is used by another bot (Ops).","code":"telegram_token_in_use"}"#.utf8))
        #expect(taken == BotChannelError(message: "This token is used by another bot (Ops).", code: "telegram_token_in_use", status: 409))
        #expect(!taken.keepsTypedToken)
        let failed = S.channelError(502, Data(#"{"error":"Telegram could not be reached.","code":"channel_failed"}"#.utf8))
        #expect(failed.code == "channel_failed")
        #expect(failed.message == "Telegram could not be reached.")
        #expect(!failed.keepsTypedToken)
        let vault = S.channelError(503, Data(#"{"error":"The vault is not available.","code":"vault_unavailable"}"#.utf8))
        #expect(vault.code == "vault_unavailable")
        #expect(!vault.keepsTypedToken)
        // The code decides, not the text.
        let tokenNeeded = S.channelError(401, Data(#"{"error":"anything","code":"local_token_required"}"#.utf8))
        #expect(tokenNeeded.kind == .localTokenRequired)
        #expect(tokenNeeded.needsLocalToken)
        #expect(tokenNeeded.code == "local_token_required")
        #expect(tokenNeeded.message == NativeRefusal.localTokenRequired.message)
        #expect(!tokenNeeded.keepsTypedToken)
        // Same text without the code: an ordinary refusal (the code decides, never the text).
        let textOnly = S.channelError(401, Data(#"{"error":"This bot action needs the Fondation API token"}"#.utf8))
        #expect(textOnly.kind == .refused)
        #expect(textOnly.code == nil)
        #expect(!textOnly.needsLocalToken)
        #expect(taken.kind == .refused)
        // No answer: nothing came, or a relay's gateway status without the daemon's code.
        for (status, body) in [(0, ""), (502, ""), (503, "<html>Service Unavailable</html>"), (504, "")] {
            let e = S.channelError(status, Data(body.utf8))
            #expect(e == .noAnswer, "\(status)")
            #expect(e.kind == .noAnswer)
            #expect(e.code == nil)
            #expect(e.message == "Could not reach the Mac.")
            #expect(e.keepsTypedToken)
        }
        // A daemon from before the channel routes.
        let old = S.channelError(404, Data())
        #expect(old.code == nil)
        #expect(old.kind == .refused)
        #expect(old.message == "Fondation on the Mac has no bot channels yet. Update it.")
        #expect(S.channelError(404, Data(#"{"error":"Not found","code":"not_found"}"#.utf8)).code == "not_found")
        // A body that is not the bots error JSON is never shown.
        let page = S.channelError(400, Data("<html>123456789:secret</html>".utf8))
        #expect(page.message == "The Mac refused the request (400).")
        #expect(page.code == nil)
        #expect(!page.keepsTypedToken)
    }

    /// Every code the channel routes send is in the shared contract, and so is every code the
    /// app gives a refusal of its own (the rest have no code).
    @Test func channelCodesAreInTheContract() throws {
        let codes = Set(try BotsErrorCodesContractTests.contract().map(\.code))
        for c in ["bad_telegram_token", "telegram_token_in_use", "sender_in_use", "channel_failed", "vault_unavailable",
                  "local_token_required", "not_found", "bad_request", "conflict", "internal", "too_large", "invalid_bot_id"] {
            #expect(codes.contains(c), "\(c)")
        }
        typealias S = FondationStoreViewModel
        let own: [BotChannelError] = [.noAnswer, .transportRefused, S.invalidBotId, S.unknownKind,
                                      S.channelError(404, Data()), S.channelError(400, Data("x".utf8))]
        for e in own {
            if let code = e.code { #expect(codes.contains(code), "\(code)") }
        }
        #expect(BotChannelError.noAnswer.code == nil)
        #expect(BotChannelError.transportRefused.code == nil)
        #expect(BotChannelError.transportRefused.kind == .transportRefused)
    }

    // MARK: Requests

    func store(base: URL = Self.local) throws -> (FondationStoreViewModel, URLSession) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("t0k3n\n".utf8).write(to: dir.appendingPathComponent("api-token"))
        let auth = LocalDaemonAuth()
        auth.setProvider { LocalDaemonRegistration(baseURL: base, dataDirectory: dir) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ChannelStub.self]
        return (FondationStoreViewModel(baseURL: base, localAuth: auth), URLSession(configuration: cfg))
    }

    static let viewJSON = Data(#"{"telegram":{"enabled":true,"hasToken":true,"botUsername":"ops_bot","allowedUserIds":[4503599627370495],"status":{"health":"connecting","lastError":null,"ignoredUnknown":0,"unsupported":0,"lastMessageMs":null},"recentUnknown":[]},"imessage":null}"#.utf8)

    @Test func everyRequestCarriesTheLocalToken() async throws {
        let (s, session) = try store()
        ChannelStub.reset { r in r.method == "POST" ? (204, Data()) : (200, Self.viewJSON) }
        let view = try await s.botChannels(botId: "bot_a", via: session).get()
        #expect(view.telegram?.allowedUserIds == [4503599627370495])
        _ = try await s.saveTelegramChannel(botId: "bot_a", enabled: true, token: "  \(Self.token)\n",
                                            allowedUserIds: [4503599627370495, 7], via: session).get()
        _ = try await s.saveIMessageChannel(botId: "bot_a", enabled: true, allowedHandles: ["+33612345678"], via: session).get()
        _ = try await s.disableBotChannel(botId: "bot_a", kind: "imessage", via: session).get()
        #expect(await s.sendBotChannelTest(botId: "bot_a", kind: "telegram", to: "7", via: session) == nil)
        #expect(await s.sendBotChannelTest(botId: "bot_a", kind: "imessage", to: nil, via: session) == nil)
        let sent = ChannelStub.requests
        #expect(sent.map(\.method) == ["GET", "PUT", "PUT", "DELETE", "POST", "POST"])
        #expect(sent.map(\.path) == ["/api/bots/bot_a/channels", "/api/bots/bot_a/channels/telegram",
                                     "/api/bots/bot_a/channels/imessage", "/api/bots/bot_a/channels/imessage",
                                     "/api/bots/bot_a/channels/telegram/test", "/api/bots/bot_a/channels/imessage/test"])
        for r in sent {
            #expect(r.authorization == "Bearer t0k3n", "\(r.method) \(r.path)")
            #expect(r.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        }
        // The Telegram body: the trimmed token once, ids as exact numbers.
        let tg = try #require(JSONSerialization.jsonObject(with: sent[1].body) as? [String: Any])
        #expect(tg["token"] as? String == Self.token)
        #expect(tg["enabled"] as? Bool == true)
        #expect((tg["allowedUserIds"] as? [NSNumber])?.map(\.int64Value) == [4503599627370495, 7])
        #expect(String(decoding: sent[1].body, as: UTF8.self).contains("4503599627370495"))
        let im = try #require(JSONSerialization.jsonObject(with: sent[2].body) as? [String: Any])
        #expect(im["allowedHandles"] as? [String] == ["+33612345678"])
        #expect(sent[4].body == Data(#"{"to":"7"}"#.utf8))
        #expect(sent[5].body.isEmpty)
    }

    @Test func blankTokenKeepsTheStoredOne() async throws {
        let (s, session) = try store()
        ChannelStub.reset { _ in (200, Self.viewJSON) }
        for blank in [nil, "", "  \n"] as [String?] {
            _ = await s.saveTelegramChannel(botId: "bot_a", enabled: false, token: blank, allowedUserIds: [], via: session)
        }
        #expect(ChannelStub.requests.count == 3)
        for r in ChannelStub.requests {
            let body = try #require(JSONSerialization.jsonObject(with: r.body) as? [String: Any])
            #expect(body["token"] == nil)
            #expect(body["enabled"] as? Bool == false)
        }
    }

    /// A missing local token is a refusal the UI shows, never a silent failure.
    @Test func missingTokenRefusalSurfaces() async throws {
        let (s, session) = try store()
        ChannelStub.reset { _ in (401, Data(#"{"error":"This bot action needs the Fondation API token","code":"local_token_required"}"#.utf8)) }
        let put = await s.saveIMessageChannel(botId: "bot_a", enabled: true, allowedHandles: [], via: session)
        #expect(put.failure?.needsLocalToken == true)
        #expect(put.failure?.kind == .localTokenRequired)
        #expect(put.failure?.message == NativeRefusal.localTokenRequired.message)
        let del = await s.disableBotChannel(botId: "bot_a", kind: "telegram", via: session)
        #expect(del.failure?.needsLocalToken == true)
        let test = await s.sendBotChannelTest(botId: "bot_a", kind: "telegram", to: nil, via: session)
        #expect(test?.needsLocalToken == true)
        #expect(await s.botChannels(botId: "bot_a", via: session).failure?.needsLocalToken == true)
        // One retry after each 401 (the token is read again), then the refusal.
        #expect(ChannelStub.requests.count == 8)
    }

    @Test func tokenRefusalNeverCarriesTheToken() async throws {
        let (s, session) = try store()
        ChannelStub.reset { _ in
            (400, Data(#"{"error":"This is not a bot token from @BotFather.","code":"bad_telegram_token"}"#.utf8))
        }
        let r = await s.saveTelegramChannel(botId: "bot_a", enabled: true, token: Self.token, allowedUserIds: [1], via: session)
        let e = try #require(r.failure)
        #expect(e.code == "bad_telegram_token")
        #expect(!e.keepsTypedToken)
        for text in ["\(e)", String(reflecting: e), e.message, e.localizedDescription] {
            #expect(!text.contains("AAbbcc"))
        }
        // Even when the daemon (or something in between) echoes the token, it never reaches the error.
        ChannelStub.reset { _ in (400, Data(#"{"error":"bad \#(Self.token)","code":"bad_telegram_token"}"#.utf8)) }
        let echoed = try #require(await s.saveTelegramChannel(botId: "bot_a", enabled: true, token: Self.token,
                                                              allowedUserIds: [1], via: session).failure)
        for text in ["\(echoed)", String(reflecting: echoed), echoed.message] {
            #expect(!text.contains("AAbbcc"))
        }
        // No answer at all: the typed token may stay in its field.
        ChannelStub.reset { _ in (502, Data()) }
        let none = await s.saveTelegramChannel(botId: "bot_a", enabled: true, token: Self.token, allowedUserIds: [1], via: session)
        #expect(none.failure == .noAnswer)
        #expect(none.failure?.keepsTypedToken == true)
    }

    /// I5: the token goes only to a loopback daemon (this Mac's, or the tunnel's local end).
    @Test(arguments: ["http://mac.local:7433", "http://192.168.1.20:7433", "http://10.0.0.5:7433"])
    func tokenNeverGoesToALanDaemon(base: String) async throws {
        let (s, session) = try store(base: URL(string: base)!)
        ChannelStub.reset { _ in (200, Self.viewJSON) }
        let r = await s.saveTelegramChannel(botId: "bot_a", enabled: true, token: Self.token, allowedUserIds: [], via: session)
        #expect(r.failure == .transportRefused)
        #expect(r.failure?.kind == .transportRefused)
        #expect(r.failure?.code == nil)
        #expect(r.failure?.keepsTypedToken == false)
        #expect(ChannelStub.requests.isEmpty)
        // Without a token the settings may go (the daemon still asks for its API token).
        _ = await s.saveTelegramChannel(botId: "bot_a", enabled: false, token: nil, allowedUserIds: [], via: session)
        #expect(ChannelStub.requests.count == 1)
        #expect(ChannelStub.requests.first?.authorization == nil)
    }

    /// B-m2: the request carrying the token never follows a redirect.
    @Test func tokenRequestNeverFollowsARedirect() async throws {
        let (s, session) = try store()
        for status in [301, 302, 303, 307, 308] {
            ChannelStub.reset(redirect: status) { _ in (200, Self.viewJSON) }
            let r = await s.saveTelegramChannel(botId: "bot_a", enabled: true, token: Self.token, allowedUserIds: [], via: session)
            #expect(ChannelStub.requests.count == 1, "\(status)")
            #expect(ChannelStub.requests.allSatisfy { $0.host == "127.0.0.1" }, "\(status)")
            let e = try #require(r.failure, "\(status)")
            #expect(e.status == status)
            #expect(!e.keepsTypedToken)
        }
    }

    @Test func badPathsNeverReachTheDaemon() async throws {
        let (s, session) = try store()
        ChannelStub.reset { _ in (200, Self.viewJSON) }
        #expect(await s.botChannels(botId: "../x", via: session).failure?.code == "invalid_bot_id")
        #expect(await s.disableBotChannel(botId: "bot_a", kind: "sms", via: session).failure?.code == "not_found")
        #expect(await s.sendBotChannelTest(botId: "bot_a", kind: "../../x", to: nil, via: session)?.code == "not_found")
        #expect(await s.saveTelegramChannel(botId: "a/b", enabled: true, token: Self.token, allowedUserIds: [],
                                            via: session).failure?.code == "invalid_bot_id")
        #expect(ChannelStub.requests.isEmpty)
        // A 2xx that is not the view.
        ChannelStub.reset { _ in (200, Data("nope".utf8)) }
        #expect(await s.botChannels(botId: "bot_a", via: session).failure?.message == "Unexpected answer from the Mac.")
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let e) = self { return e }
        return nil
    }
}

/// Answers every request of a session with `handler`, or with a redirect to another host first,
/// recording what was sent. Separate from `StubProtocol`: suites run in parallel.
final class ChannelStub: URLProtocol, @unchecked Sendable {
    struct Sent {
        let method: String
        let host: String
        let path: String
        let authorization: String?
        let cachePolicy: URLRequest.CachePolicy
        let body: Data
    }

    nonisolated(unsafe) static var handler: (Sent) -> (Int, Data) = { _ in (500, Data()) }
    nonisolated(unsafe) static var redirect: Int?
    nonisolated(unsafe) static var requests: [Sent] = []
    static let lock = NSLock()

    static func reset(redirect: Int? = nil, _ handler: @escaping (Sent) -> (Int, Data)) {
        lock.withLock {
            self.handler = handler
            self.redirect = redirect
            requests = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = Sent(method: request.httpMethod ?? "GET", host: request.url?.host ?? "", path: request.url?.path ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization"),
                        cachePolicy: request.cachePolicy, body: StubProtocol.body(of: request))
        let (redirect, code, data) = Self.lock.withLock {
            Self.requests.append(sent)
            let (code, data) = Self.handler(sent)
            return (Self.redirect, code, data)
        }
        if let redirect, sent.host != "evil.example" {
            let target = URL(string: "http://evil.example/steal")!
            let resp = HTTPURLResponse(url: request.url!, statusCode: redirect, httpVersion: nil,
                                       headerFields: ["Location": target.absoluteString])!
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
