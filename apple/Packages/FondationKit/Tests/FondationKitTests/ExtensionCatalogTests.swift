import Foundation
import Testing
@testable import FondationKit

/// `ExtensionCatalog` against the `/api/extensions` contract of plan task 2.3, with a fake transport.
@MainActor
struct ExtensionCatalogTests {
    static let listJSON = #"""
    {"extensions":[
     {"id":"dev.fondation.automations","name":"Automations","version":"1.0.0","summary":"Night runs.","tier":"builtin",
      "builtin":true,"removable":false,"enabled":true,"can_toggle":true,"policy":"allowed",
      "permissions":{},"contributes":{"main_page":[{"id":"automations","title":"Automations","platforms":["macos","ios"]}]},"state":"running"},
     {"id":"dev.fondation.jumpspace","name":"Jumpspace","version":"1.0.0","summary":"Control your Mac from your iPhone or iPad.",
      "tier":"builtin","builtin":true,"removable":false,"enabled":false,"can_toggle":false,"policy":"allowed",
      "permissions":{"screen_capture":true,"input_injection":true,"network":["lan","relay"]},
      "contributes":{"surface":[{"id":"remote-desktop","title":"Mac screen","platforms":["ios","ipados"]}],
                     "launcher":[{"id":"remote-desktop-header","title":"Connect to Mac","placement":"chatsHeader","platforms":["ios"]}],
                     "future_kind":[{"id":"x"}]},
      "state":"stopped","extra":1}
    ]}
    """#

    static func reply(_ code: Int, _ body: String) -> (URLRequest) async throws -> (Data, URLResponse) {
        { req in (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!) }
    }

    @Test func decodesExtensionsList() async throws {
        let c = ExtensionCatalog()
        c.send = Self.reply(200, Self.listJSON)
        await c.reload()
        #expect(c.loaded && !c.legacy)
        #expect(c.extensions.map(\.id) == ["dev.fondation.automations", "dev.fondation.jumpspace"])
        let j = try #require(c.info(KnownExtension.jumpspace))
        #expect(j.permissions.screenCapture && j.permissions.inputInjection)
        #expect(j.permissions.network == ["lan", "relay"])
        #expect(j.contributes.surface.map(\.id) == ["remote-desktop"])
        #expect(j.contributes.launcher.first?.placement == "chatsHeader")
        #expect(!j.canToggle && j.state == "stopped")
        #expect(c.info(KnownExtension.automations)?.contributes.mainPage.first?.id == "automations")
        #expect(c.isEnabled(KnownExtension.automations))
        #expect(!c.isEnabled(KnownExtension.jumpspace))
        #expect(c.hasExtensionsPage)
    }

    /// Review focus 2: a daemon without `/api/extensions` keeps today's behaviour.
    @Test func catalogFallsBackToLegacyProbeWithoutExtensionsList() async {
        let c = ExtensionCatalog()
        c.send = Self.reply(404, "")
        await c.reload()
        #expect(c.legacy)
        #expect(c.isEnabled("dev.fondation.jumpspace"))
        #expect(c.isEnabled(KnownExtension.automations))
        #expect(!c.isEnabled("dev.fondation.echo"))
        #expect(!c.hasExtensionsPage)
    }

    /// A daemon that lists extensions but not yet Jumpspace (before its move) still shows it.
    @Test func unlistedBundledExtensionStaysPresent() async {
        let c = ExtensionCatalog()
        c.send = Self.reply(200, #"{"extensions":[]}"#)
        await c.reload()
        #expect(!c.legacy)
        #expect(c.isEnabled(KnownExtension.jumpspace))
        #expect(!c.isEnabled("dev.fondation.echo"))
    }

    @Test func resetsOnEnvironmentSwitch() async {
        let c = ExtensionCatalog()
        let a = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7481")!)
        let b = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7482")!)
        c.api = a
        c.apply([ExtensionInfo(id: KnownExtension.jumpspace, name: "Jumpspace", enabled: false)])
        #expect(!c.isEnabled(KnownExtension.jumpspace))
        c.api = b
        #expect(c.extensions.isEmpty && !c.loaded && !c.legacy)
        #expect(c.isEnabled(KnownExtension.jumpspace))
    }

    @Test func setEnabledSurfaces403AsMacOnly() async {
        let c = ExtensionCatalog()
        c.send = Self.reply(403, #"{"error":"extension_toggle_mac_only"}"#)
        await #expect(throws: ExtensionToggleError.macOnly) { try await c.setEnabled(KnownExtension.jumpspace, true) }
        c.send = Self.reply(409, #"{"error":"extension_policy"}"#)
        await #expect(throws: ExtensionToggleError.policy) { try await c.setEnabled(KnownExtension.jumpspace, false) }
    }

    @Test func setEnabledAppliesTheAnswer() async throws {
        let c = ExtensionCatalog()
        c.apply([ExtensionInfo(id: KnownExtension.automations, name: "Automations", enabled: true)])
        var sent: URLRequest?
        c.send = { req in
            sent = req
            let body = #"{"id":"dev.fondation.automations","name":"Automations","enabled":false,"can_toggle":true}"#
            return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        try await c.setEnabled(KnownExtension.automations, false)
        #expect(sent?.httpMethod == "PUT")
        #expect(sent?.url?.path == "/api/extensions/dev.fondation.automations")
        let body = try #require(sent?.httpBody)
        #expect((try JSONSerialization.jsonObject(with: body) as? [String: Bool]) == ["enabled": false])
        #expect(!c.isEnabled(KnownExtension.automations))
    }

    /// The entry the daemon of commit 27ea5e1a sends for Automations (every permission key present).
    @Test func decodesDaemonEntryWithEveryPermission() throws {
        let json = #"""
        {"extensions":[{"id":"dev.fondation.automations","name":"Automations","version":"1.0.0",
         "summary":"Scheduled runs.","tier":"builtin","builtin":true,"removable":false,"enabled":true,
         "can_toggle":true,"policy":"allowed",
         "permissions":{"screen_capture":false,"input_injection":false,"network":[],"filesystem":["~/Notes"],
                        "processes":true,"agent_tools":true},
         "contributes":{"surface":[],"settings":[],"main_page":[{"id":"automations","title":"Automations",
                        "platforms":["macos","ios"]}],"launcher":[],"notice":[]},"state":"running"}]}
        """#
        let e = try #require(ExtensionCatalog.decodeList(Data(json.utf8))?.first)
        #expect(e.permissions.filesystem == ["~/Notes"] && e.permissions.processes && e.permissions.agentTools)
        #expect(!e.permissions.touchesScreenOrInput)
        #expect(e.builtin && !e.removable && e.canToggle)
    }

    /// `EnvironmentDescriptor.extensions` gained `enabled` and `builtin`; an older daemon sends neither.
    @Test func descriptorReadsEnabledAndBuiltin() throws {
        let new = try JSONDecoder().decode(ExtensionDescriptor.self, from: Data(#"{"id":"a","version":"1","enabled":false,"builtin":true}"#.utf8))
        #expect(new.enabled == false && new.builtin == true)
        let old = try JSONDecoder().decode(ExtensionDescriptor.self, from: Data(#"{"id":"a","version":"1"}"#.utf8))
        #expect(old.enabled == nil && old.builtin == nil)
    }
}
