import Foundation
import Testing
@testable import FondationKit

/// Saves of the bot Settings tab: one change applied to the bot as the daemon has it now, number
/// fields sent once per commit, and `MEMORY.md` saves guarded by its version.
struct BotSettingsPatchTests {
    static func bot(apps: [String] = ["com.apple.Safari"], folders: [String] = ["/Users/me/Docs"],
                    timeout: Int = 1800, autoResume: Bool = true,
                    turnSecs: Int = 1800, actions: Int = 300, cost: Double = 5.0) throws -> Bot {
        let policy: [String: Any] = ["allowedApps": apps, "allowedFolders": folders,
                                     "approvalTimeoutSecs": timeout, "autoResume": autoResume]
        let limits: [String: Any] = ["maxTurnSecs": turnSecs, "maxActionsPerTurn": actions, "maxCostUsdPerDay": cost]
        let obj: [String: Any] = [
            "id": "bot_1", "name": "Scout", "avatar": "S", "persona": "p",
            "engine": ["kind": "provider", "providerInstanceId": "claude", "model": "opus"],
            "mode": "auto", "workspace": ["kind": "session"],
            "policy": policy, "limits": limits,
            "homeThreadId": "thr_1", "status": "idle", "createdAt": 10, "updatedAt": 20,
        ]
        return try JSONDecoder().decode(Bot.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    // MARK: One change on the fresh bot

    @Test func policyChangeKeepsWhatTheDaemonHasNow() throws {
        // The tab showed apps [Safari]; meanwhile another save added Notes. Adding a folder must
        // not drop Notes.
        let fresh = try Self.bot(apps: ["com.apple.Safari", "com.apple.Notes"], timeout: 600, autoResume: false)
        let body = try #require(BotSettingsPatch.body(applying: .addFolder("/Users/me/Invoices"), to: fresh, home: "/Users/me"))
        let policy = try #require(body["policy"] as? [String: Any])
        #expect(body.count == 1)
        #expect(policy["allowedApps"] as? [String] == ["com.apple.Safari", "com.apple.Notes"])
        #expect(policy["allowedFolders"] as? [String] == ["/Users/me/Docs", "/Users/me/Invoices"])
        #expect(policy["approvalTimeoutSecs"] as? Int == 600)
        #expect(policy["autoResume"] as? Bool == false)
    }

    @Test func limitChangeKeepsTheOtherLimits() throws {
        let fresh = try Self.bot(turnSecs: 900, actions: 50, cost: 2.5)
        let body = try #require(BotSettingsPatch.body(applying: .maxActionsPerTurn(80), to: fresh))
        let limits = try #require(body["limits"] as? [String: Any])
        #expect(body["policy"] == nil)
        #expect(limits["maxActionsPerTurn"] as? Int == 80)
        #expect(limits["maxTurnSecs"] as? Int == 900)
        // A non-whole amount set elsewhere is sent back as it is.
        #expect(limits["maxCostUsdPerDay"] as? Double == 2.5)
    }

    @Test func scalarFieldsSendOnlyThemselves() throws {
        let fresh = try Self.bot()
        #expect(BotSettingsPatch.body(applying: .name("Night Ops"), to: fresh)?["name"] as? String == "Night Ops")
        #expect(BotSettingsPatch.body(applying: .mode(.supervised), to: fresh)?["mode"] as? String == "supervised")
        let engine = BotSettingsPatch.body(applying: .engine(providerInstanceId: "codex", model: "gpt"), to: fresh)?["engine"] as? [String: String]
        #expect(engine == ["kind": "provider", "providerInstanceId": "codex", "model": "gpt"])
    }

    @Test func nativeEngineChangeSendsTheWholeEngine() throws {
        let fresh = try Self.bot()
        let body = try #require(BotSettingsPatch.body(applying: .nativeEngine(vendor: "xai", model: "grok-4.7", secretId: "BOT_XAI_API_KEY"), to: fresh))
        #expect(body.count == 1)
        #expect(body["engine"] as? [String: String] == ["kind": "native", "vendor": "xai", "model": "grok-4.7", "secretId": "BOT_XAI_API_KEY"])
        var native = fresh
        native.engine = .native(vendor: "xai", model: "grok-4.7", secretId: "BOT_XAI_API_KEY")
        #expect(BotSettingsPatch.body(applying: .nativeEngine(vendor: "xai", model: "grok-4.7", secretId: "BOT_XAI_API_KEY"), to: native) == nil)
        #expect(BotSettingsPatch.body(applying: .nativeEngine(vendor: "xai", model: "grok-4.7-mini", secretId: "BOT_XAI_API_KEY"), to: native) != nil)
        // Back to a provider from a native engine is a change too.
        #expect(BotSettingsPatch.body(applying: .engine(providerInstanceId: "claude", model: "opus"), to: native) != nil)
        native.engine = .native(vendor: "xai", model: "grok-4.7-mini", secretId: "BOT_XAI_API_KEY")
        #expect(BotSettingsPatch.confirmation(for: .nativeEngine(vendor: "xai", model: "grok-4.7-mini", secretId: "BOT_XAI_API_KEY"), saved: native)
            == "Engine set to grok-4.7-mini")
    }

    @Test func nothingToSendWhenTheChangeIsAlreadyThere() throws {
        let fresh = try Self.bot()
        #expect(BotSettingsPatch.body(applying: .name("Scout"), to: fresh) == nil)
        #expect(BotSettingsPatch.body(applying: .mode(.auto), to: fresh) == nil)
        #expect(BotSettingsPatch.body(applying: .addApp("com.apple.Safari"), to: fresh) == nil)
        #expect(BotSettingsPatch.body(applying: .removeApp("com.apple.Notes"), to: fresh) == nil)
        #expect(BotSettingsPatch.body(applying: .maxTurnSecs(1800), to: fresh) == nil)
        #expect(BotSettingsPatch.body(applying: .autoResume(true), to: fresh) == nil)
    }

    @Test func folderUnderHomeIsExpandedAndNotAddedTwice() throws {
        let fresh = try Self.bot(folders: ["/Users/me/Docs"])
        #expect(BotSettingsPatch.body(applying: .addFolder("~/Docs/"), to: fresh, home: "/Users/me") == nil)
        let body = try #require(BotSettingsPatch.body(applying: .addFolder("~/Pictures/"), to: fresh, home: "/Users/me"))
        let policy = try #require(body["policy"] as? [String: Any])
        #expect(policy["allowedFolders"] as? [String] == ["/Users/me/Docs", "/Users/me/Pictures"])
        #expect(BotSettingsPatch.normalizedFolder("~", home: "/Users/me") == "/Users/me")
        #expect(BotSettingsPatch.normalizedFolder("/", home: "/Users/me") == "/")
    }

    @Test func confirmationSaysWhatWasStored() throws {
        let saved = try Self.bot(timeout: 90, turnSecs: 600, cost: 2.5)
        #expect(BotSettingsPatch.confirmation(for: .approvalTimeoutSecs(60), saved: saved) == "Approval timeout set to 1.5 min")
        #expect(BotSettingsPatch.confirmation(for: .maxTurnSecs(600), saved: saved) == "Turn duration set to 10 min")
        #expect(BotSettingsPatch.confirmation(for: .maxCostUsdPerDay(3), saved: saved) == "Spending per day set to $2.50")
        #expect(BotSettingsPatch.dollarsText(5) == "5")
    }

    // MARK: Number fields

    @Test func returnThenFocusLossSendsOnce() {
        // Return: the field shows 30, the user typed 45.
        let first = BotNumberDraft.valueToSend(draft: "45", shown: "30", lastSent: nil, range: 1...1440)
        #expect(first == 45)
        // Focus loss right after, before the daemon answered: the same commit is not sent again.
        #expect(BotNumberDraft.valueToSend(draft: "45", shown: "30", lastSent: 45, range: 1...1440) == nil)
        // Once the daemon answered, the field shows 45.
        #expect(BotNumberDraft.valueToSend(draft: "45", shown: "45", lastSent: 45, range: 1...1440) == nil)
    }

    @Test func untouchedNonWholeValueIsNotRewritten() {
        #expect(BotNumberDraft.valueToSend(draft: "2.50", shown: "2.50", lastSent: nil, range: 1...1000) == nil)
        #expect(BotNumberDraft.valueToSend(draft: "1.5", shown: "1.5", lastSent: nil, range: 1...1440) == nil)
        // Typing a whole number over it is a real change.
        #expect(BotNumberDraft.valueToSend(draft: "3", shown: "2.50", lastSent: nil, range: 1...1000) == 3)
    }

    @Test func draftIsClampedAndJunkIgnored() {
        #expect(BotNumberDraft.valueToSend(draft: "0", shown: "5", lastSent: nil, range: 1...1000) == 1)
        #expect(BotNumberDraft.valueToSend(draft: "5000", shown: "5", lastSent: nil, range: 1...1000) == 1000)
        #expect(BotNumberDraft.valueToSend(draft: "abc", shown: "5", lastSent: nil, range: 1...1000) == nil)
        #expect(BotNumberDraft.valueToSend(draft: "1000", shown: "1000", lastSent: nil, range: 1...1000) == nil)
        // Clamped onto the value shown: nothing changes.
        #expect(BotNumberDraft.valueToSend(draft: "9999", shown: "1000", lastSent: nil, range: 1...1000) == nil)
    }

    // MARK: MEMORY.md versions

    @Test func memorySaveResultFollowsTheStatus() {
        let saved = FondationStoreViewModel.memorySaveResult(code: 200, data: Data(), headers: ["ETag": "\"v2\""])
        #expect(saved == .saved(etag: "\"v2\""))
        #expect(FondationStoreViewModel.memorySaveResult(code: 204, data: Data(), headers: [:]) == .saved(etag: nil))
        let body = Data(#"{"error":"MEMORY.md changed since you opened it"}"#.utf8)
        #expect(FondationStoreViewModel.memorySaveResult(code: 409, data: body, headers: [:]) == .conflict)
        #expect(FondationStoreViewModel.memorySaveResult(code: 412, data: Data(), headers: [:]) == .conflict)
        #expect(FondationStoreViewModel.memorySaveResult(code: 500, data: Data(#"{"error":"disk full"}"#.utf8), headers: [:]) == .failed("disk full"))
        #expect(FondationStoreViewModel.memorySaveResult(code: 0, data: Data(), headers: [:]) == .failed("Could not reach the daemon"))
    }

    @Test func memoryEtagMatchesTheDaemon() {
        // Same value as `memory_etag` in crates/fondation-bots (quoted sha256 hex).
        let text = "# Memory\n\n- Receipts go to ~/Documents/Receipts, one folder per month.\n"
            + "- Quentin prefers short replies in Mail, signed \"Q\".\n- Never archive mail from the bank.\n"
        #expect(BotMemoryFile.etag(for: text) == "\"ff4fd92437ca37c8002681f25a47852ff058d652846a68c6eedcbe5dfb9d0aad\"")
        #expect(BotMemoryFile.etag(for: "") == "\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\"")
    }

    @Test func etagIsReadWhateverTheHeaderCase() {
        #expect(FondationStoreViewModel.etag(["Etag": "abc"]) == "abc")
        #expect(FondationStoreViewModel.etag(["etag": "abc"]) == "abc")
        #expect(FondationStoreViewModel.etag(["ETag": ""]) == nil)
        #expect(FondationStoreViewModel.etag([:]) == nil)
    }
}
