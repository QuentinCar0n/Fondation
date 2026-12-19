import FondationKit
import Testing
@testable import FondationJumpspace

@MainActor
struct JumpspaceContributionsTests {
    @Test func registersSurfaceLaunchersAndStore() {
        let r = ContributionRegistry()
        let stores = ExtensionStores()
        Jumpspace.register(r, stores: stores)
        Jumpspace.register(r, stores: stores) // idempotent
        let on = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.jumpspace, name: "Jumpspace", enabled: true)])
        let off = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.jumpspace, name: "Jumpspace", enabled: false)])
        #expect(r.surfaces(.ios, catalog: on).map(\.id) == ["remote-desktop"])
        #expect(r.surfaces(.ios, catalog: on).allSatisfy { $0.extensionId == "dev.fondation.jumpspace" })
        #expect(r.launchers(.chatsHeader, .ios, catalog: on).map(\.id) == ["remote-desktop-header"])
        #expect(r.launchers(.computersRow, .ios, catalog: on).map(\.id) == ["remote-desktop-computers"])
        #expect(r.surfaces(.ios, catalog: off).isEmpty)
        #expect(r.launchers(.chatsHeader, .ios, catalog: off).isEmpty)
        #expect(r.launchers(.computersRow, .ios, catalog: off).isEmpty)
        #expect(stores.extensionIds == ["dev.fondation.jumpspace"])
    }

    @Test func legacyDaemonKeepsJumpspace() {
        #expect(Jumpspace.isEnabled(ExtensionCatalog(sample: [], legacy: true)))
    }

    @Test func storeSkipsReloadWhenDisabled() async {
        let s = JumpspaceStore()
        let off = ExtensionCatalog(sample: [ExtensionInfo(id: KnownExtension.jumpspace, name: "Jumpspace", enabled: false)])
        #expect(await s.reload(catalog: off) == nil)
        #expect(s.status == nil)
    }
}
