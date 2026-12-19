import Testing
@testable import FondationKit

/// Plan task 3.6: main page ids are the former enum raw values; the Automations page follows
/// its extension.
@MainActor
struct MainPageIdsTests {
    @Test func mainPageIdsAreStable() {
        let mac = ContributionRegistry()
        mac.registerCoreMainPages(.macos)
        let off = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.automations, name: "Automations", enabled: false)])
        #expect(mac.mainPages(.macos, catalog: off).map(\.id) == ["pullRequests", "issues", "usage", "workflows", "health", "bot"])
        let legacy = ExtensionCatalog(sample: [], legacy: true)
        #expect(mac.mainPages(.macos, catalog: legacy).map(\.id) == ["pullRequests", "issues", "usage", "workflows", "health", "bot", "automation"])
        let ios = ContributionRegistry()
        ios.registerCoreMainPages(.ios)
        #expect(ios.mainPages(.ios, catalog: nil).map(\.id) == ["settings", "pullRequests", "issues", "usage"])
    }

    @Test func automationPageHiddenWhenExtensionDisabled() {
        let r = ContributionRegistry()
        let on = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.automations, name: "Automations", enabled: true)])
        let off = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.automations, name: "Automations", enabled: false)])
        #expect(r.showsMainPage("automation", .macos, catalog: on))
        #expect(!r.showsMainPage("automation", .macos, catalog: off))
        #expect(r.showsMainPage("usage", .macos, catalog: off))
    }
}
