import Foundation
import Testing
@testable import FondationKit

/// Several Claude and Codex accounts: the list the daemon serves, the label of a thread's
/// account, and the accounts a limited thread can continue on.
struct ProviderAccountListTests {
    private let list = """
    [{"id":"main-claude","provider":"claude","label":"Main","color":null,"kind":"main","config_dir":"/Users/q/.claude",
      "shared":[],"instance_id":"claude-default","created_at_ms":0,"last_used_at_ms":null,"signed_in":true,"plan":"Max",
      "limited_until_ms":null,"usage":[],"same_account_as":null,"problems":[]},
     {"id":"acc_x","provider":"claude","label":"Work","color":"#3b82f6","kind":"managed",
      "config_dir":"/Users/q/.fondation/userdata/accounts/acc_x","shared":["instructions","memory","mcp","skills","settings"],
      "instance_id":"acc_x","created_at_ms":1,"last_used_at_ms":null,"signed_in":true,"plan":"Max",
      "limited_until_ms":null,"usage":[{"id":"five_hour","label":"Session","used_percent":42.0,"window_minutes":300,"resets_at_ms":2}],
      "same_account_as":null,"problems":[{"item":"skills","path":"skills","issue":"real_file_kept"}]},
     {"id":"claude-augura","provider":"claude","label":"Augura","kind":"external","config_dir":"~/.claude-augura",
      "shared":[],"instance_id":"claude-augura","created_at_ms":2,"signed_in":false}]
    """

    private func accounts() throws -> [ProviderAccount] {
        try JSONDecoder().decode([ProviderAccount].self, from: Data(list.utf8))
    }

    private func account(_ id: String, provider: String = "claude", signedIn: Bool = true, limitedUntil: Int64? = nil, created: Int64) -> ProviderAccount {
        let json = """
        {"id":"\(id)","provider":"\(provider)","label":"\(id)","kind":"managed","instance_id":"\(id)",
         "created_at_ms":\(created),"signed_in":\(signedIn),"limited_until_ms":\(limitedUntil.map(String.init) ?? "null")}
        """
        return try! JSONDecoder().decode(ProviderAccount.self, from: Data(json.utf8))
    }

    @Test func decodesMainManagedAndExternal() throws {
        let a = try accounts()
        #expect(a.map(\.kind) == ["main", "managed", "external"])
        #expect(a[0].isMain && !a[0].isManaged)
        #expect(a[1].problems == [ProviderAccountProblem(item: "skills", path: "skills", issue: "real_file_kept")])
        #expect(a[1].usage.first?.usedPercent == 42.0)
        #expect(a[2].usage.isEmpty && a[2].problems.isEmpty && !a[2].signedIn)
    }

    @Test func deletedAccountLabel() {
        #expect(ProviderAccountLookup.label(instanceId: "acc_gone", providers: []) == "Deleted account")
        #expect(ProviderAccountLookup.label(instanceId: "claude-default", providers: []) == "claude-default")
        #expect(ProviderAccountLookup.isDeleted(instanceId: "acc_gone", providers: []))
    }

    @Test func badgeShowsOnlyWithSeveralAccountsOfTheProvider() throws {
        let a = try accounts()
        #expect(ProviderAccountLookup.showsBadge(instanceId: "acc_x", accounts: a, providers: []) == true)
        let single = [a[0]]
        #expect(ProviderAccountLookup.showsBadge(instanceId: "claude-default", accounts: single, providers: []) == false)
    }

    @Test func continueOptionsSkipLimitedSignedOutAndOtherProvider() {
        let now = Date(timeIntervalSince1970: 1000)
        let all = [
            account("from", created: 0),
            account("limited", limitedUntil: 2_000_000, created: 1),
            account("expired", limitedUntil: 500_000, created: 5),
            account("out", signedIn: false, created: 2),
            account("cx", provider: "codex", created: 3),
            account("ok", created: 4),
        ]
        #expect(ContinueOptions.accounts(threadInstance: "from", accounts: all, now: now).map(\.id) == ["ok", "expired"])
        #expect(ContinueOptions.accounts(threadInstance: "unknown", accounts: all, now: now).isEmpty)
    }

    @Test func limitedAccountHeaderNamesItsResetTime() {
        let now = Date(timeIntervalSince1970: 1000)
        let all = [account("a", limitedUntil: 2_000_000, created: 0), account("b", limitedUntil: 500_000, created: 1)]
        let title = ProviderAccountLookup.limitedTitle("Work", instanceId: "a", accounts: all, now: now)
        #expect(title?.hasPrefix("Work · Limited until ") == true)
        #expect(ProviderAccountLookup.limitedTitle("Home", instanceId: "b", accounts: all, now: now) == nil)
        #expect(ProviderAccountLookup.limitedTitle("X", instanceId: "none", accounts: all, now: now) == nil)
    }

    @MainActor @Test func pickersReadTheStoreListWithoutAStore() throws {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7482")!)
        store.providerAccounts = try accounts()
        #expect(ProviderAccountBook.shared.accounts.map(\.id) == ["main-claude", "acc_x", "claude-augura"])
        store.providerAccounts = []
        #expect(ProviderAccountBook.shared.accounts.isEmpty)
    }

    @Test func bannerOffersOnlyWhenNotWaiting() {
        #expect(ContinueOptions.showsOffers(limitAction: "wait") == false)
        #expect(ContinueOptions.showsOffers(limitAction: "switch") == true)
        #expect(ContinueOptions.showsOffers(limitAction: "offer") == true)
    }

    @Test func quotedEnvAssignmentIsAccepted() {
        #expect(ProviderRecipesQuoting.isEnvAssignment("CLAUDE_CONFIG_DIR='/a b/acc_1'"))
        #expect(ProviderRecipesQuoting.isEnvAssignment("CLAUDE_CONFIG_DIR=/a/acc_1"))
        #expect(ProviderRecipesQuoting.isEnvAssignment("CODEX_HOME='/it'\\''s/x'"))
        #expect(!ProviderRecipesQuoting.isEnvAssignment("CLAUDE_CONFIG_DIR=/a b"))
        #expect(!ProviderRecipesQuoting.isEnvAssignment("CLAUDE_CONFIG_DIR='/a b"))
        #expect(!ProviderRecipesQuoting.isEnvAssignment("--flag"))
    }

    @Test func settingsWithoutLimitActionReadOffer() throws {
        let minimal = """
        {"keep_awake_while_working":true,"stream_reasoning":true,"auto_capture_checkpoints":true,
         "require_device_approval":false,"worktree_cleanup_after_days":14,"preferred_editor":"cursor",
         "theme":"system","translucent_sidebar":true,"default_provider_instance_id":"claude-default",
         "default_runtime_mode":"auto"}
        """
        var s = try JSONDecoder().decode(ServerSettings.self, from: Data(minimal.utf8))
        #expect(s.limitAction == "offer")
        s.limitAction = "wait"
        let back = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any]
        #expect(back?["account_limit_action"] as? String == "wait")
    }
}
