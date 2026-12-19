import SwiftUI
import Testing
@testable import FondationKit

@MainActor
struct ContributionRegistryTests {
    static func surface(_ id: String, ext: String? = nil, platforms: Set<UIPlatform> = [.macos, .ios], order: Int = 0) -> SurfaceDescriptor {
        SurfaceDescriptor(id: id, title: id.capitalized, sfSymbol: "circle", extensionId: ext, platforms: platforms, order: order)
    }

    @Test func disabledExtensionContributionsAreHidden() {
        let r = ContributionRegistry()
        r.register(surface: Self.surface("echo", ext: "dev.fondation.echo"))
        r.register(launcher: LauncherDescriptor(id: "l", title: "L", symbol: "x", placement: .chatsHeader,
                                                extensionId: "dev.fondation.echo", platforms: [.ios]))
        let on = ExtensionCatalog(sample: [ExtensionInfo(id: "dev.fondation.echo", name: "Echo", enabled: true)])
        let off = ExtensionCatalog(sample: [ExtensionInfo(id: "dev.fondation.echo", name: "Echo", enabled: false)])
        #expect(r.surfaces(.macos, catalog: on).map(\.id) == ["echo"])
        #expect(r.surfaces(.macos, catalog: off).isEmpty)
        #expect(r.launchers(.chatsHeader, .ios, catalog: on).map(\.id) == ["l"])
        #expect(r.launchers(.chatsHeader, .ios, catalog: off).isEmpty)
        // Unknown to an older daemon and not a bundled feature: hidden.
        #expect(r.surfaces(.macos, catalog: ExtensionCatalog(sample: [], legacy: true)).isEmpty)
    }

    @Test func coreContributionsAlwaysListed() {
        let r = ContributionRegistry()
        r.register(surface: Self.surface("files"))
        r.register(mainPage: MainPageDescriptor(id: "usage", title: "Usage", symbol: "chart", platforms: [.macos], order: 1))
        let off = ExtensionCatalog(sample: [], legacy: true)
        #expect(r.surfaces(.macos, catalog: off).map(\.id) == ["files"])
        #expect(r.surfaces(.macos, catalog: nil).map(\.id) == ["files"])
        #expect(r.mainPages(.macos, catalog: off).map(\.id) == ["usage"])
    }

    @Test func orderIsStable() {
        let r = ContributionRegistry()
        r.register(surface: Self.surface("c", order: 2))
        r.register(surface: Self.surface("a", order: 1))
        r.register(surface: Self.surface("b", order: 1))
        r.register(surface: Self.surface("d", order: 0))
        #expect(r.surfaces(.macos, catalog: nil).map(\.id) == ["d", "a", "b", "c"])
    }

    @Test func platformFilter() {
        let r = ContributionRegistry()
        r.register(surface: Self.surface("mac", platforms: [.macos]))
        r.register(surface: Self.surface("phone", platforms: [.ios, .ipados]))
        r.register(settingsPage: SettingsPageDescriptor(id: "s", title: "S", symbol: "x", destination: "d", platforms: [.ios], order: 0))
        #expect(r.surfaces(.macos, catalog: nil).map(\.id) == ["mac"])
        #expect(r.surfaces(.ipados, catalog: nil).map(\.id) == ["phone"])
        #expect(r.settingsPages(.macos, catalog: nil).isEmpty)
        #expect(r.settingsPages(.ios, catalog: nil).map(\.id) == ["s"])
    }

    @Test func duplicateIdKeepsFirst() {
        let r = ContributionRegistry()
        r.assertsOnDuplicate = false
        r.register(surface: SurfaceDescriptor(id: "x", title: "First", sfSymbol: "a", platforms: [.macos], order: 0)) { _ in AnyView(Text("first")) }
        r.register(surface: SurfaceDescriptor(id: "x", title: "Second", sfSymbol: "b", platforms: [.macos], order: 0))
        #expect(r.surfaces(.macos, catalog: nil).map(\.title) == ["First"])
        #expect(r.view(surface: "x", SurfaceContext(store: nil)) != nil)
        r.registerIfNeeded(surface: SurfaceDescriptor(id: "x", title: "Third", sfSymbol: "c", platforms: [.macos], order: 0))
        #expect(r.surface(id: "x")?.title == "First")
    }
}
