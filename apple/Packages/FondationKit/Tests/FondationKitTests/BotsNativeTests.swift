import Foundation
import Testing
@testable import FondationKit

/// Native engine API of the bots (P2): vendor list, API keys, today's cost, and the daemon's
/// refusals as typed errors. Requests go through a stub protocol; JSON is what the daemon sends
/// (`crates/fondation-remote/src/bots_native.rs`, `crates/fondation-bots/src/api.rs`).
@MainActor
@Suite(.serialized)
struct BotsNativeTests {
    static let local = URL(string: "http://127.0.0.1:7480")!

    // MARK: Models

    @Test func decodesVendors() throws {
        let json = #"[{"vendor":"anthropic","label":"Anthropic","models":["claude-opus-5-5","claude-sonnet-5-5","claude-haiku-5-5"],"defaultModel":"claude-opus-5-5","secretId":"BOT_ANTHROPIC_API_KEY","hasKey":false}]"#
        let v = try JSONDecoder().decode([NativeVendorInfo].self, from: Data(json.utf8))
        #expect(v[0].defaultModel == "claude-opus-5-5")
        #expect(v[0].id == "anthropic")
        #expect(v[0].models.count == 3)
        #expect(!v[0].hasKey)
    }

    @Test func nativeEngineRoundTrips() throws {
        let json = #"{"kind":"native","vendor":"xai","model":"grok-4.7","secretId":"BOT_XAI_API_KEY"}"#
        let engine = try JSONDecoder().decode(BotEngineDTO.self, from: Data(json.utf8))
        #expect(engine == .native(vendor: "xai", model: "grok-4.7", secretId: "BOT_XAI_API_KEY"))
        #expect(engine.isNative)
        let back = try JSONSerialization.jsonObject(with: JSONEncoder().encode(engine)) as? [String: String]
        let original = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String]
        #expect(back == original)
        #expect(!BotEngineDTO.provider("claude", model: "opus").isNative)
    }

    @Test func costLine() {
        let c = BotDayCost(day: "2026-12-15", usd: 1.234, limitUsd: 5, inputTokens: 0, outputTokens: 0, requests: 1)
        #expect(c.line == "1.23 $ of 5.00 $ today")
    }

    /// Ruling (T12): an unreadable day comes back with `usd: null` and `error`, the cap still set.
    @Test func costWithoutAmountSaysSo() throws {
        let json = #"{"day":"2026-12-15","usd":null,"limitUsd":5.0,"inputTokens":0,"outputTokens":0,"requests":0,"error":"Today's spend could not be read"}"#
        let c = try JSONDecoder().decode(BotDayCost.self, from: Data(json.utf8))
        #expect(c.usd == nil)
        #expect(c.error == "Today's spend could not be read")
        #expect(c.line == "Today's spend could not be read (limit 5.00 $)")
        let ok = #"{"day":"2026-12-15","usd":0.5,"limitUsd":5.0,"inputTokens":1200,"outputTokens":300,"requests":1}"#
        let d = try JSONDecoder().decode(BotDayCost.self, from: Data(ok.utf8))
        #expect(d == BotDayCost(day: "2026-12-15", usd: 0.5, limitUsd: 5, inputTokens: 1200, outputTokens: 300, requests: 1))
        #expect(d.line == "0.50 $ of 5.00 $ today")
    }

    // MARK: Refusals

    /// The daemon's 400/404/503 messages map to typed refusals the Mac and iOS apps can show.
    @Test func refusalsAreTyped() {
        let cases: [(Int, String, NativeRefusal?)] = [
            (400, "Invalid secretId: the Anthropic key must be stored as BOT_ANTHROPIC_API_KEY or another BOT_ name in the bot settings", .invalidSecretId),
            (400, "invalid_secret_id: the xAI key must be stored as BOT_XAI_API_KEY", .invalidSecretId),
            (400, "model_vendor_mismatch: the model is not one of Anthropic's models", .modelVendorMismatch),
            (400, "The key must be one line of printable characters, without spaces", .badKey),
            (400, #"The body must be {"key": "..."}"#, .badKey),
            (404, "Unknown vendor", .unknownVendor),
            (503, "The vault is not ready yet", .vaultNotReady),
            (400, "Engine not available yet", .engineUnavailable),
            (400, "Name must be 1 to 64 characters", nil),
            (500, "Internal error", nil),
        ]
        for (status, message, want) in cases {
            let e = BotsAPIError(status: status, message: message)
            #expect(e.nativeRefusal == want, "\(message)")
            #expect(e.displayMessage == (want?.message ?? message), "\(message)")
        }
        #expect(NativeRefusal(status: 400, message: "Invalid secretId: x") == .invalidSecretId)
        #expect(NativeRefusal(status: 401, message: "This bot action needs the Fondation API token (Authorization: Bearer), even on this Mac.") == .localTokenRequired)
    }

    /// The daemon's `code` comes first; the text is only the fallback of an older daemon.
    @Test func codeWinsOverText() {
        #expect(NativeRefusal(status: 400, message: "Invalid model: the model has no price", code: "unpriced_model") == .unpricedModel)
        // A code the apps do not name keeps a matching text from deciding.
        #expect(NativeRefusal(status: 404, message: "Unknown vendor", code: "not_found") == nil)
        #expect(NativeRefusal(status: 503, message: "Engine not available yet", code: "a_code_from_later") == nil)
        #expect(NativeRefusal(status: 401, message: "", code: "local_token_required") == .localTokenRequired)
        #expect(NativeRefusal(status: 400, message: "Invalid secretId: x", code: nil) == .invalidSecretId)
        #expect(NativeRefusal(status: 400, message: "x", code: "a_code_from_later") == nil)
    }

    // MARK: Requests

    func store() throws -> (FondationStoreViewModel, URLSession) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("t0k3n\n".utf8).write(to: dir.appendingPathComponent("api-token"))
        let auth = LocalDaemonAuth()
        let base = Self.local
        auth.setProvider { LocalDaemonRegistration(baseURL: base, dataDirectory: dir) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        return (FondationStoreViewModel(baseURL: base, localAuth: auth), URLSession(configuration: cfg))
    }

    @Test func putKeySendsTheKeyOnceWithTheLocalToken() async throws {
        let (s, session) = try store()
        StubProtocol.reset { _ in (204, Data()) }
        try await s.putNativeKey(vendor: "anthropic", key: "sk-ant-secret", via: session)
        let sent = try #require(StubProtocol.requests.first)
        #expect(StubProtocol.requests.count == 1)
        #expect(sent.method == "PUT")
        #expect(sent.path == "/api/bots/native/keys/anthropic")
        #expect(sent.authorization == "Bearer t0k3n")
        #expect(sent.contentType == "application/json")
        let body = try JSONSerialization.jsonObject(with: sent.body) as? [String: String]
        #expect(body == ["key": "sk-ant-secret"])
        #expect(sent.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        // A pasted key comes with spaces or a line break around it: only the key is sent.
        StubProtocol.reset { _ in (204, Data()) }
        try await s.putNativeKey(vendor: "anthropic", key: "  sk-ant-secret\n", via: session)
        let trimmed = try JSONSerialization.jsonObject(with: StubProtocol.requests.first?.body ?? Data()) as? [String: String]
        #expect(trimmed == ["key": "sk-ant-secret"])
    }

    @Test func putKeyRefusalIsTypedAndNeverCarriesTheKey() async throws {
        let (s, session) = try store()
        StubProtocol.reset { _ in
            (400, Data(#"{"error":"The key must be one line of printable characters, without spaces"}"#.utf8))
        }
        do {
            try await s.putNativeKey(vendor: "anthropic", key: "sk ant", via: session)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.status == 400)
            #expect(error.nativeRefusal == .badKey)
            #expect(!error.message.contains("sk ant"))
            #expect(!"\(error)".contains("sk ant"))
        }
        // A vendor that is not a plain slug never reaches the daemon.
        StubProtocol.reset { _ in (204, Data()) }
        await #expect(throws: BotsAPIError.self) {
            try await s.putNativeKey(vendor: "../x", key: "k", via: session)
        }
        #expect(StubProtocol.requests.isEmpty)
    }

    /// Review T13 m6: an empty key never leaves the app. m5-m8: refusals come back typed from
    /// the daemon's `code`, and a key route answering 404 with no body (a daemon without the
    /// native engine) is `engineUnavailable`.
    @Test func keyRefusalsAreTypedFromTheCode() async throws {
        let (s, session) = try store()
        StubProtocol.reset { _ in (204, Data()) }
        for empty in ["", "  \n"] {
            do {
                try await s.putNativeKey(vendor: "xai", key: empty, via: session)
                Issue.record("expected a refusal")
            } catch {
                #expect(error.nativeRefusal == .badKey)
            }
        }
        #expect(StubProtocol.requests.isEmpty)
        StubProtocol.reset { _ in (401, Data(#"{"error":"needs the token","code":"local_token_required"}"#.utf8)) }
        do {
            try await s.putNativeKey(vendor: "xai", key: "xai-k", via: session)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.code == "local_token_required")
            #expect(error.nativeRefusal == .localTokenRequired)
        }
        StubProtocol.reset { _ in (503, Data(#"{"error":"The vault could not store the key; try again","code":"vault_unavailable"}"#.utf8)) }
        do {
            try await s.putNativeKey(vendor: "xai", key: "xai-k", via: session)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.nativeRefusal == .vaultNotReady)
        }
        StubProtocol.reset { _ in (404, Data()) }
        for delete in [false, true] {
            do {
                if delete {
                    try await s.deleteNativeKey(vendor: "xai", via: session)
                } else {
                    try await s.putNativeKey(vendor: "xai", key: "xai-k", via: session)
                }
                Issue.record("expected a refusal")
            } catch {
                #expect(error.nativeRefusal == .engineUnavailable, "\(error)")
            }
        }
    }

    // MARK: Engine choice (Mac Task 14)

    static let vendors = [
        NativeVendorInfo(vendor: "anthropic", label: "Anthropic", models: ["claude-opus-5-5", "claude-sonnet-5"],
                         defaultModel: "claude-opus-5-5", secretId: "BOT_ANTHROPIC_API_KEY", hasKey: true),
        NativeVendorInfo(vendor: "xai", label: "xAI Grok", models: ["grok-4.7", "grok-4.7-mini"],
                         defaultModel: "grok-4.7", secretId: "BOT_XAI_API_KEY", hasKey: false),
    ]

    @Test func engineDraftDefaultsModelOnVendorChange() throws {
        var draft = NativeEngineDraft(vendor: "anthropic", model: "claude-sonnet-5", secretId: "BOT_ANTHROPIC_API_KEY")
        draft.select(vendor: "xai", in: Self.vendors)
        #expect(draft.vendor == "xai")
        #expect(draft.model == "grok-4.7")
        #expect(draft.secretId == "BOT_XAI_API_KEY")
        #expect(draft.engine == .native(vendor: "xai", model: "grok-4.7", secretId: "BOT_XAI_API_KEY"))
        // A custom key name never follows a vendor switch (T13: no key of another vendor).
        var custom = NativeEngineDraft(vendor: "anthropic", model: "claude-opus-5-5", secretId: "BOT_MY_KEY")
        custom.select(vendor: "xai", in: Self.vendors)
        #expect(custom.secretId == "BOT_XAI_API_KEY")
        // The same vendor again changes nothing; an unknown vendor is ignored.
        var same = NativeEngineDraft(vendor: "xai", model: "grok-4.7-mini", secretId: "BOT_MY_XAI_KEY")
        same.select(vendor: "xai", in: Self.vendors)
        #expect(same == NativeEngineDraft(vendor: "xai", model: "grok-4.7-mini", secretId: "BOT_MY_XAI_KEY"))
        same.select(vendor: "mistral", in: Self.vendors)
        #expect(same.vendor == "xai")
    }

    @Test func engineDraftStartsAndReadsBack() throws {
        // A new draft starts on the first vendor that has a key, else the first one.
        #expect(NativeEngineDraft.initial(in: Self.vendors)?.vendor == "anthropic")
        let noKeys = Self.vendors.map {
            NativeVendorInfo(vendor: $0.vendor, label: $0.label, models: $0.models, defaultModel: $0.defaultModel,
                             secretId: $0.secretId, hasKey: false)
        }
        #expect(NativeEngineDraft.initial(in: Array(noKeys.reversed()))?.vendor == "xai")
        #expect(NativeEngineDraft.initial(in: []) == nil)
        // From a stored engine, and only a native one.
        let stored = BotEngineDTO.native(vendor: "xai", model: "grok-4.7-mini", secretId: "BOT_XAI_API_KEY")
        #expect(NativeEngineDraft(engine: stored) == NativeEngineDraft(vendor: "xai", model: "grok-4.7-mini", secretId: "BOT_XAI_API_KEY"))
        #expect(NativeEngineDraft(engine: .provider("claude", model: "opus")) == nil)
        // The stored model stays in the list even when the daemon no longer offers it.
        let old = NativeEngineDraft(vendor: "xai", model: "grok-3", secretId: "BOT_XAI_API_KEY")
        #expect(old.modelOptions(in: Self.vendors) == ["grok-4.7", "grok-4.7-mini", "grok-3"])
        #expect(NativeEngineDraft(vendor: "xai", model: "grok-4.7", secretId: "BOT_XAI_API_KEY").modelOptions(in: Self.vendors)
            == ["grok-4.7", "grok-4.7-mini"])
    }

    @Test func mobileKeyHintCopy() {
        #expect(NativeEngineDraft.keyHint(hasKey: true, host: "Quentin's MacBook", label: "xAI Grok") == "Saved on Quentin's MacBook")
        #expect(NativeEngineDraft.keyHint(hasKey: false, host: "Quentin's MacBook", label: "xAI Grok") == "Paste your xAI Grok key")
    }

    /// m-5 (T16): the key stays in the field only when the daemon never answered (network,
    /// tunnel or relay down); any answer of the daemon clears it.
    @Test func keyStaysOnlyWhenTheDaemonDidNotAnswer() {
        #expect(NativeEngineDraft.keepsKeyAfterSaveFailure(BotsAPIError(status: 0, message: "unreachable")))
        for gateway in [502, 503, 504] {
            #expect(NativeEngineDraft.keepsKeyAfterSaveFailure(BotsAPIError(status: gateway, message: "Bad Gateway")))
            // The daemon's own 5xx carries its code: a refusal, the key goes.
            #expect(!NativeEngineDraft.keepsKeyAfterSaveFailure(BotsAPIError(status: gateway, message: "x", code: "internal")))
        }
        for (status, code) in [(400, "bad_key"), (401, "local_token_required"), (403, "forbidden"), (404, "not_found"),
                               (413, "too_large"), (500, "internal")] {
            #expect(!NativeEngineDraft.keepsKeyAfterSaveFailure(BotsAPIError(status: status, message: "x", code: code)))
        }
        // An older daemon's refusal without a code is still an answer.
        #expect(!NativeEngineDraft.keepsKeyAfterSaveFailure(BotsAPIError(status: 400, message: "x")))
        #expect(!NativeEngineDraft.keepsKeyAfterSaveFailure(BotsAPIError(status: 500, message: "x")))
    }

    @Test func refusalsGoUnderTheirField() {
        #expect(NativeRefusal.modelVendorMismatch.field == .model)
        #expect(NativeRefusal.unpricedModel.field == .model)
        #expect(NativeRefusal.invalidSecretId.field == .key)
        #expect(NativeRefusal.badKey.field == .key)
        #expect(NativeRefusal.vaultNotReady.field == .key)
        #expect(NativeRefusal.localTokenRequired.field == nil)
        #expect(NativeRefusal.unknownVendor.field == .vendor)
        #expect(NativeRefusal.engineUnavailable.field == .engine)
    }

    /// I6: `local_token_required` and any refusal without a drawn field go to the form level
    /// (error line, toast), on a native and on a provider bot alike; the vendor, model and key
    /// rows exist for a native engine only, the engine choice always.
    @Test func refusalsWithoutADrawnFieldGoToTheForm() {
        let token = BotsAPIError(status: 401, message: "x", code: "local_token_required")
        let oldToken = BotsAPIError(status: 401, message: "This bot action needs the Fondation API token (Authorization: Bearer), even on this Mac.")
        for e in [token, oldToken] {
            #expect(e.engineField(nativeEngine: true) == nil)
            #expect(e.engineField(nativeEngine: false) == nil)
            // A neutral text: right for a key, a mode or a new bot.
            #expect(!e.displayMessage.contains("key"), "\(e.displayMessage)")
            #expect(e.displayMessage.contains("API token"))
        }
        let model = BotsAPIError(status: 400, message: "x", code: "model_vendor_mismatch")
        #expect(model.engineField(nativeEngine: true) == .model)
        #expect(model.engineField(nativeEngine: false) == nil)
        let key = BotsAPIError(status: 400, message: "x", code: "invalid_secret_id")
        #expect(key.engineField(nativeEngine: true) == .key)
        #expect(key.engineField(nativeEngine: false) == nil)
        let engine = BotsAPIError(status: 400, message: "x", code: "engine_unavailable")
        #expect(engine.engineField(nativeEngine: true) == .engine)
        #expect(engine.engineField(nativeEngine: false) == .engine)
        for other in [BotsAPIError(status: 403, message: "This connection cannot change bots.", code: "operate_required"),
                      BotsAPIError(status: 409, message: "x", code: "conflict"),
                      BotsAPIError(status: 0, message: "unreachable"),
                      NativeKeyTransport.refusal] {
            #expect(other.engineField(nativeEngine: true) == nil)
            #expect(other.engineField(nativeEngine: false) == nil)
        }
        #expect(BotSettingsChange.nativeEngine(vendor: "xai", model: "m", secretId: "BOT_XAI_API_KEY").setsNativeEngine)
        #expect(!BotSettingsChange.engine(providerInstanceId: "claude", model: "m").setsNativeEngine)
        #expect(!BotSettingsChange.mode(.auto).setsNativeEngine)
    }

    /// I5: a key goes only to a loopback daemon: this Mac's, or the local end of the Fondation
    /// Connect tunnel on iPhone and iPad. Never plain HTTP to a LAN or remote address.
    @Test func keysTravelOnlyOverLoopbackOrTheTunnel() {
        for ok in ["http://127.0.0.1:7433", "http://localhost:7433", "http://[::1]:7433", "https://127.0.0.1:7433",
                   "http://127.0.0.1:49152"] {
            #expect(NativeKeyTransport.allows(URL(string: ok)!), "\(ok)")
        }
        for no in ["http://mac.local:7433", "http://192.168.1.20:7433", "http://10.0.0.2:7433", "http://example.com",
                   "https://mac.example.ts.net", "http://127.0.0.1.example.com:7433", "ws://127.0.0.1:7433",
                   "http://169.254.1.1:7433"] {
            #expect(!NativeKeyTransport.allows(URL(string: no)!), "\(no)")
        }
        let e = NativeKeyTransport.refusal
        #expect(e.code == NativeKeyTransport.refusedCode)
        #expect(e.nativeRefusal == nil)
        #expect(e.displayMessage == NativeKeyTransport.refusedMessage)
        // Not a network failure: the field is cleared like after any refusal.
        #expect(!NativeEngineDraft.keepsKeyAfterSaveFailure(e))
    }

    /// B-m2: the key routes never follow a redirect (a 307 or 308 would resend the key body).
    @Test func keyRoutesNeverFollowARedirect() async {
        let target = URLRequest(url: URL(string: "http://evil.example/steal")!)
        #expect(NativeKeyRedirectGuard.redirect(to: target) == nil)
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: Self.local)
        for status in [301, 302, 303, 307, 308] {
            let resp = HTTPURLResponse(url: Self.local.appendingPathComponent("api/bots/native/keys/xai"), statusCode: status,
                                       httpVersion: nil, headerFields: ["Location": "http://evil.example/steal"])!
            let next = await NativeKeyRedirectGuard.shared.urlSession(session, task: task, willPerformHTTPRedirection: resp,
                                                                      newRequest: target)
            #expect(next == nil, "\(status)")
        }
        task.cancel()
    }

    @Test func keyRoutesRefuseALanDaemonBeforeSending() async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: cfg)
        let s = FondationStoreViewModel(baseURL: URL(string: "http://mac.local:7433")!, localAuth: LocalDaemonAuth())
        StubProtocol.reset { _ in (204, Data()) }
        do {
            try await s.putNativeKey(vendor: "anthropic", key: "sk-ant-secret", via: session)
            Issue.record("sent to a LAN address")
        } catch {
            #expect(error == NativeKeyTransport.refusal)
            #expect(!error.message.contains("sk-ant"))
        }
        do {
            try await s.deleteNativeKey(vendor: "anthropic", via: session)
            Issue.record("sent to a LAN address")
        } catch {
            #expect(error == NativeKeyTransport.refusal)
        }
        #expect(StubProtocol.requests.isEmpty)
    }

    @Test func keyInputAndCostLimitWarnings() {
        #expect(NativeEngineDraft.keyInputProblem("") == nil)
        #expect(NativeEngineDraft.keyInputProblem("xai-abc123") == nil)
        #expect(NativeEngineDraft.keyInputProblem("https://vault.example/key") != nil)
        #expect(NativeEngineDraft.keyInputProblem("op://Private/xai/key") != nil)
        #expect(NativeEngineDraft.keyInputProblem("op:item") != nil)
        // Checked on the key as it is sent, without the spaces around it.
        #expect(NativeEngineDraft.keyInputProblem("  op:item") != nil)
        #expect(NativeEngineDraft.keyInputProblem("\n op://Private/xai/key ") != nil)
        #expect(NativeEngineDraft.keyInputProblem("  xai-abc123\n") == nil)
        #expect(NativeEngineDraft.trimmedKey("  xai-abc123\n") == "xai-abc123")
        #expect(NativeEngineDraft.costLimitWarning(0) != nil)
        #expect(NativeEngineDraft.costLimitWarning(-1) != nil)
        #expect(NativeEngineDraft.costLimitWarning(0.004) != nil)
        #expect(NativeEngineDraft.costLimitWarning(.nan) != nil)
        #expect(NativeEngineDraft.costLimitWarning(0.01) == nil)
        #expect(NativeEngineDraft.costLimitWarning(5) == nil)
    }

    @Test func updateBotKeepsTheRefusalCode() async throws {
        let (s, session) = try store()
        StubProtocol.reset { _ in
            (400, Data(#"{"error":"Invalid model: pick one of the vendor's models","code":"model_vendor_mismatch"}"#.utf8))
        }
        let e = await s.updateBotError("bot_abc", patch: ["engine": ["kind": "native"]], via: session)
        #expect(e?.code == "model_vendor_mismatch")
        #expect(e?.nativeRefusal == .modelVendorMismatch)
        #expect(StubProtocol.requests.first?.method == "PATCH")
        #expect(StubProtocol.requests.first?.path == "/api/bots/bot_abc")
        StubProtocol.reset { _ in (200, Data(#"{"id":"bot_abc"}"#.utf8)) }
        #expect(await s.updateBotError("bot_abc", patch: ["name": "x"], via: session) == nil)
    }

    @Test func createRefusalCarriesTheCode() {
        let data = Data(#"{"error":"Invalid model: the model has no price; pick one","code":"unpriced_model"}"#.utf8)
        let e = FondationStoreViewModel.botsAPIError(400, data)
        #expect(e == BotsAPIError(status: 400, message: "Invalid model: the model has no price; pick one", code: "unpriced_model"))
        #expect(e.nativeRefusal == .unpricedModel)
        #expect(e.displayMessage == NativeRefusal.unpricedModel.message)
    }

    @Test func deleteKeyAndVendors() async throws {
        let (s, session) = try store()
        StubProtocol.reset { r in
            if r.method == "DELETE" { return (204, Data()) }
            let json = #"[{"vendor":"xai","label":"xAI","models":["grok-4.7"],"defaultModel":"grok-4.7","secretId":"BOT_XAI_API_KEY","hasKey":true},{"vendor":7}]"#
            return (200, Data(json.utf8))
        }
        try await s.deleteNativeKey(vendor: "xai", via: session)
        let vendors = try await s.nativeVendors(via: session)
        #expect(vendors.map(\.vendor) == ["xai"])
        #expect(vendors[0].hasKey)
        #expect(StubProtocol.requests.map(\.method) == ["DELETE", "GET"])
        #expect(StubProtocol.requests.map(\.path) == ["/api/bots/native/keys/xai", "/api/bots/native/vendors"])
        // A daemon without the native engine has no vendor route: no vendors.
        StubProtocol.reset { _ in (404, Data()) }
        #expect(try await s.nativeVendors(via: session).isEmpty)
        StubProtocol.reset { _ in (503, Data(#"{"error":"The vault is not ready yet"}"#.utf8)) }
        do {
            try await s.deleteNativeKey(vendor: "xai", via: session)
            Issue.record("expected a refusal")
        } catch {
            #expect(error.nativeRefusal == .vaultNotReady)
        }
    }

    @Test func botCostReadsTodayAndMapsErrors() async throws {
        let (s, session) = try store()
        StubProtocol.reset { _ in
            (200, Data(#"{"day":"2026-12-15","usd":1.25,"limitUsd":5.0,"inputTokens":10,"outputTokens":2,"requests":3}"#.utf8))
        }
        let cost = try await s.botCost(botId: "bot_abc", via: session)
        #expect(cost.line == "1.25 $ of 5.00 $ today")
        #expect(StubProtocol.requests.first?.path == "/api/bots/bot_abc/cost")
        StubProtocol.reset { _ in (404, Data(#"{"error":"Not found"}"#.utf8)) }
        do {
            _ = try await s.botCost(botId: "bot_gone", via: session)
            Issue.record("expected a refusal")
        } catch {
            #expect(error == BotsAPIError(status: 404, message: "Not found"))
        }
        StubProtocol.reset { _ in (200, Data("not json".utf8)) }
        await #expect(throws: BotsAPIError.self) { try await s.botCost(botId: "bot_abc", via: session) }
    }
}

/// Answers every request of a session with `handler`, recording what was sent.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Sent {
        let method: String
        let path: String
        let authorization: String?
        let contentType: String?
        let cachePolicy: URLRequest.CachePolicy
        let body: Data
    }

    nonisolated(unsafe) static var handler: (Sent) -> (Int, Data) = { _ in (500, Data()) }
    nonisolated(unsafe) static var requests: [Sent] = []
    static let lock = NSLock()

    static func reset(_ handler: @escaping (Sent) -> (Int, Data)) {
        lock.withLock {
            self.handler = handler
            requests = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sent = Sent(method: request.httpMethod ?? "GET", path: request.url?.path ?? "",
                        authorization: request.value(forHTTPHeaderField: "Authorization"),
                        contentType: request.value(forHTTPHeaderField: "Content-Type"),
                        cachePolicy: request.cachePolicy, body: Self.body(of: request))
        let (code, data) = Self.lock.withLock {
            Self.requests.append(sent)
            return Self.handler(sent)
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func body(of request: URLRequest) -> Data {
        if let b = request.httpBody { return b }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }
}
