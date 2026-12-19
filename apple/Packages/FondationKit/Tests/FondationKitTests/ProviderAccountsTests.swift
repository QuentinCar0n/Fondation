import Foundation
import Testing
@testable import FondationKit

/// Deux comptes Claude (T3 « Claude accounts ») : l'id nu reste sur `claude-default`, la clé
/// qualifiée envoie sur l'autre compte avec son `provider_instance_id`.
struct ProviderAccountsTests {
    private let twoClaude = """
    [{"instance_id":"claude-augura","label":"Pro","driver_kind":"claude","available":true,"version":null,
      "default_model":"claude-sonnet-4-6","models":[{"id":"claude-sonnet-4-6","label":"Sonnet","context_window":1,"supports_reasoning":true}],
      "accent_color":"#05980c","badge_text":"PR","font_design":"rounded","config_dir":"~/.claude-augura"},
     {"instance_id":"claude-default","label":"Perso","driver_kind":"claude","available":true,"version":null,
      "default_model":"claude-sonnet-4-6","models":[{"id":"claude-sonnet-4-6","label":"Sonnet","context_window":1,"supports_reasoning":true}],
      "badge_text":"PE","config_dir":"~/.claude"}]
    """

    private func providers() throws -> [ProviderInstanceStatus] {
        try JSONDecoder().decode([ProviderInstanceStatus].self, from: Data(twoClaude.utf8))
    }

    @Test func bareIdStaysOnPrimaryAccount() throws {
        let p = try providers()
        #expect(ComposerSendTarget.provider(of: "claude-sonnet-4-6", in: p) == "claude-default")
        #expect(ComposerSendTarget.key(instance: "claude-default", model: "claude-sonnet-4-6", providers: p) == "claude-sonnet-4-6")
        #expect(ComposerSendTarget.key(instance: "claude-augura", model: "claude-sonnet-4-6", providers: p) == "claude-augura|claude-sonnet-4-6")
    }

    @Test func qualifiedPickSendsToThatAccount() throws {
        let p = try providers()
        let draft = ComposerSendTarget.resolve(threadProvider: nil, pickedModel: "claude-augura|claude-sonnet-4-6",
                                               pickedExplicitly: true, providers: p, draftProvider: "claude-default")
        #expect(draft == .init(provider: "claude-augura", model: "claude-sonnet-4-6"))
        let plan = MobileComposerSend.plan(threadId: nil, threadProvider: nil, preferredModel: "claude-augura|claude-sonnet-4-6",
                                           pickedFor: nil, projectDefaultProvider: nil, providers: p)
        #expect(plan == .init(provider: "claude-augura", model: "claude-sonnet-4-6"))
        let inThread = ComposerSendTarget.resolve(threadProvider: "claude-default", pickedModel: "claude-augura|claude-sonnet-4-6",
                                                  pickedExplicitly: true, providers: p, draftProvider: "claude-default")
        #expect(inThread == .init(provider: "claude-augura", model: "claude-sonnet-4-6"))
    }

    @Test func threadOnSecondAccountShowsItsQualifiedModel() throws {
        let p = try providers()
        let shown = ComposerSendTarget.displayModel(picked: nil, pickedExplicitly: false, threadProvider: "claude-augura",
                                                    threadModel: "claude-sonnet-4-6", providers: p)
        #expect(shown == "claude-augura|claude-sonnet-4-6")
    }

    @Test func appearanceDecodesAndBadges() throws {
        let p = try providers()
        let pro = try #require(p.first { $0.instanceId == "claude-augura" })
        #expect(pro.appearance.accentColor == "#05980c")
        #expect(pro.appearance.showsBadge)
        #expect(pro.appearance.badgeText(for: pro.label) == "PR")
        #expect(pro.appearance.swiftUIDesign == .rounded)
        #expect(pro.configDir == "~/.claude-augura")
        #expect(!(p.first { $0.instanceId == "claude-default" }!.appearance.showsBadge))
        #expect(ProviderAppearance.initials("Claude Augura") == "CA")
        #expect(ProviderAppearance.initials("Perso") == "PE")
    }

    @Test func configKeepsOneConfigDirAndAppearance() throws {
        var c = ProviderInstanceConfig(instanceId: "claude-x", label: "X", driverKind: "claude", binaryPath: nil,
                                       args: ["--v", "CLAUDE_CONFIG_DIR=~/.old"], defaultModel: nil, enabled: true)
        c.claudeConfigDir = "~/.claude-x"
        #expect(c.args == ["CLAUDE_CONFIG_DIR=~/.claude-x", "--v"])
        c.claudeConfigDir = "~/.claude"
        #expect(c.args == ["--v"])
        c.appearance = ProviderAppearance(accentColor: "#05980c", badgeLabel: "PRO", fontDesign: "serif", fontWeight: "bold")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any]
        #expect(json?["accent_color"] as? String == "#05980c")
        #expect(json?["font_weight"] as? String == "bold")
        let back = try JSONDecoder().decode(ProviderInstanceConfig.self, from: JSONEncoder().encode(c))
        #expect(back == c)
    }
}
